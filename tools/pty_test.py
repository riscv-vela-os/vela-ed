#!/usr/bin/env python3
"""End-to-end PTY tests for vela-ed.

Uses only the Python standard library (`pty`, `select`, `termios`, ...).  The
real compiled binary is started on a pseudo-terminal, driven with raw key
bytes, and its ANSI output is replayed into a tiny virtual terminal so tests
can assert on real screen contents (status badge, cursor position in the
status line, messages, fallback screens) instead of brittle raw byte strings.

Usage: python3 tools/pty_test.py [--bin zig-out/bin/vela-ed]
"""

import argparse
import fcntl
import os
import pty
import select
import shutil
import signal
import struct
import sys
import tempfile
import termios
import time
import unicodedata

LEAVE_SEQUENCE = b"\x1b[?2004l\x1b[?7h\x1b[?25h\x1b[0m\x1b[?1049l"
CONT = "\x00"  # continuation cell of a double-width glyph in VirtualTerminal


# ---------------------------------------------------------------------------
# Minimal ANSI virtual terminal (only sequences emitted by vela-ed's Screen)
# ---------------------------------------------------------------------------

class VirtualTerminal:
    def __init__(self, rows, cols):
        self.rows = max(1, rows)
        self.cols = max(1, cols)
        self.grid = [[" "] * self.cols for _ in range(self.rows)]
        self.row = 0
        self.col = 0

    @staticmethod
    def _char_width(ch):
        cp = ord(ch)
        if cp == 0:
            return 0
        if unicodedata.combining(ch):
            return 0
        cat = unicodedata.category(ch)
        if cat in ("Mn", "Me", "Cf"):
            return 0
        if cat in ("Cc",):
            return 0
        if unicodedata.east_asian_width(ch) in ("W", "F"):
            return 2
        return 1

    def _clear_range(self, row, start, end):
        if 0 <= row < self.rows:
            for c in range(max(0, start), min(self.cols, end)):
                self.grid[row][c] = " "

    def _put(self, ch):
        if not (0 <= self.row < self.rows):
            return
        w = self._char_width(ch)
        if w == 0:
            # Combining mark: attach to the previous base cell.
            c = min(self.col, self.cols) - 1
            if c >= 0:
                while c > 0 and self.grid[self.row][c] == CONT:
                    c -= 1
                self.grid[self.row][c] += ch
            return
        if self.col + w > self.cols:
            # The editor never emits glyphs that overflow the right edge.
            return
        row = self.grid[self.row]
        # Clear any wide glyph overlapping the cells we are about to write.
        cells_to_clear = [self.col] if w == 1 else [self.col, self.col + 1]
        for c in cells_to_clear:
            if c >= self.cols:
                continue
            cell = row[c]
            if cell == CONT:
                if c > 0:
                    row[c - 1] = " "
            elif cell not in (" ", "") and self._char_width(cell[0]) == 2:
                if c + 1 < self.cols and row[c + 1] == CONT:
                    row[c + 1] = " "
                    row[c] = " "
        row[self.col] = ch
        if w == 2:
            row[self.col + 1] = CONT
        self.col += w

    def _csi(self, params, final):
        private = params.startswith("?")
        if private:
            return
        parts = params.split(";") if params else []

        def num(i, default=1):
            if i < len(parts) and parts[i].isdigit():
                return int(parts[i])
            return default

        if final in ("H", "f"):
            self.row = num(0, 1) - 1
            self.col = num(1, 1) - 1
            self.row = max(0, min(self.rows - 1, self.row))
            self.col = max(0, min(self.cols - 1, self.col))
        elif final == "K":
            mode = parts[0] if parts else "0"
            if mode == "2":
                self._clear_range(self.row, 0, self.cols)
            elif mode == "0":
                self._clear_range(self.row, self.col, self.cols)
            elif mode == "1":
                self._clear_range(self.row, 0, self.col + 1)
        elif final == "J":
            mode = parts[0] if parts else "0"
            if mode in ("2", "3"):
                for r in range(self.rows):
                    self._clear_range(r, 0, self.cols)
            elif mode == "0":
                self._clear_range(self.row, self.col, self.cols)
                for r in range(self.row + 1, self.rows):
                    self._clear_range(r, 0, self.cols)
        # SGR ('m') and cursor visibility / alt-screen / paste modes are ignored.

    def feed(self, data):
        i = 0
        n = len(data)
        while i < n:
            b = data[i]
            if b == 0x1B:
                if i + 1 < n and data[i + 1] == ord("["):
                    j = i + 2
                    while j < n and not (0x40 <= data[j] <= 0x7E):
                        j += 1
                    if j >= n:
                        break  # incomplete CSI at end of captured output
                    params = data[i + 2 : j].decode("latin1")
                    final = chr(data[j])
                    self._csi(params, final)
                    i = j + 1
                    continue
                i += 1
                continue
            if b == 0x0D:
                self.col = 0
                i += 1
                continue
            if b == 0x0A:
                self.row = min(self.rows - 1, self.row + 1)
                i += 1
                continue
            if b < 0x20:
                i += 1
                continue
            # UTF-8 sequence.
            if b < 0x80:
                need = 1
            elif b >> 5 == 0b110:
                need = 2
            elif b >> 4 == 0b1110:
                need = 3
            elif b >> 3 == 0b11110:
                need = 4
            else:
                i += 1
                continue
            if i + need > n:
                break  # partial UTF-8 chunk; replay will see it once complete
            raw = data[i : i + need]
            try:
                ch = raw.decode("utf-8")
            except UnicodeDecodeError:
                i += 1
                continue
            self._put(ch)
            i += need

    def lines(self):
        out = []
        for row in self.grid:
            s = "".join(c for c in row if c != CONT)
            out.append(s.rstrip())
        return out

    def text(self):
        return "\n".join(self.lines())


# ---------------------------------------------------------------------------
# PTY session helper
# ---------------------------------------------------------------------------

class Session:
    def __init__(self, binary, args, rows=24, cols=80):
        self.binary = binary
        self.rows = rows
        self.cols = cols
        self.raw = bytearray()
        self.status = None
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            try:
                env = dict(os.environ)
                env["TERM"] = "xterm-256color"
                env["LC_ALL"] = "C.UTF-8"
                fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
                os.execve(binary, [binary] + args, env)
            except BaseException:
                os._exit(127)

    def vt(self):
        v = VirtualTerminal(self.rows, self.cols)
        v.feed(bytes(self.raw))
        return v

    def status_line(self, vt=None):
        v = vt or self.vt()
        idx = max(0, self.rows - 2)
        return v.lines()[idx]

    def message_line(self, vt=None):
        v = vt or self.vt()
        return v.lines()[-1]

    def drain(self, wait=0.0):
        """Read all currently available output, optionally waiting up to `wait`."""
        deadline = time.time() + wait
        got = False
        while True:
            timeout = 0.0 if got else max(0.0, deadline - time.time())
            try:
                r, _, _ = select.select([self.fd], [], [], timeout)
            except (OSError, ValueError):
                break
            if not r:
                break
            try:
                chunk = os.read(self.fd, 65536)
            except OSError:
                break
            if not chunk:
                break
            self.raw.extend(chunk)
            got = True
            # After the first chunk, switch to a zero-timeout drain loop.
            deadline = time.time()
        return got

    def _poll_exit(self):
        if self.status is not None:
            return self.status
        try:
            pid, st = os.waitpid(self.pid, os.WNOHANG)
        except ChildProcessError:
            self.status = 0
            return self.status
        if pid == self.pid:
            self.status = os.waitstatus_to_exitcode(st)
        return self.status

    def wait_for(self, predicate, desc, timeout=4.0):
        deadline = time.time() + timeout
        while True:
            self.drain(0.03)
            vt = self.vt()
            try:
                if predicate(vt):
                    return vt
            except Exception:
                pass
            if self._poll_exit() is not None:
                self.drain(0.05)
                vt = self.vt()
                try:
                    if predicate(vt):
                        return vt
                except Exception:
                    pass
                break
            if time.time() >= deadline:
                break
        vt = self.vt()
        raise AssertionError(
            "timed out waiting for: %s (exit=%r)\n--- screen ---\n%s\n--- raw tail ---\n%r"
            % (desc, self.status, vt.text(), bytes(self.raw[-400:]))
        )

    def wait_exit(self, timeout=4.0):
        deadline = time.time() + timeout
        while time.time() < deadline:
            self.drain(0.02)
            if self._poll_exit() is not None:
                self.drain(0.05)
                return self.status
            time.sleep(0.01)
        raise AssertionError(
            "timed out waiting for exit\n--- screen ---\n%s" % self.vt().text()
        )

    def send(self, data):
        if isinstance(data, str):
            data = data.encode("utf-8")
        view = memoryview(data)
        while view:
            n = os.write(self.fd, view)
            view = view[n:]

    def resize(self, rows, cols):
        self.rows, self.cols = rows, cols
        fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
        # The kernel delivers SIGWINCH to the foreground process group when
        # the pty size changes; sending it explicitly as well keeps the test
        # deterministic across kernels/containers.
        try:
            os.kill(self.pid, signal.SIGWINCH)
        except ProcessLookupError:
            pass

    def close(self):
        try:
            if self.fd is not None:
                os.close(self.fd)
        except OSError:
            pass
        self.fd = None
        if self._poll_exit() is None:
            try:
                os.kill(self.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            try:
                os.waitpid(self.pid, 0)
            except ChildProcessError:
                pass
            self.status = -9


def has(text, needle):
    return needle in text


def status_has(vt, needle, rows=None):
    idx = (rows if rows is not None else len(vt.lines())) - 2
    return needle in vt.lines()[idx]


# ---------------------------------------------------------------------------
# Test cases
# ---------------------------------------------------------------------------

def test_insert_utf8_save_quit(binary, tmp):
    path = os.path.join(tmp, "insert.txt")
    with open(path, "wb") as f:
        f.write(b"hello\nworld\n")
    s = Session(binary, [path])
    try:
        s.wait_for(lambda v: status_has(v, "NORMAL") and has(v.text(), "hello"), "startup NORMAL with hello")
        s.send(b"i")
        s.wait_for(lambda v: status_has(v, "INSERT"), "INSERT mode badge")
        s.send("Hello 世界 ".encode("utf-8") + b"from vela-ed")
        name = "Hello 世界 from vela-ed"
        vt = s.wait_for(lambda v: has(v.text(), name) and status_has(v, "INSERT"), "typed UTF-8 text on screen")
        # The status line should show a byte column in Insert mode (1-based):
        # "Hello " is 6 bytes, 世 is 3, 界 is 3, so the cursor is at byte 12 -> col 13 after typing more.
        assert "1:" in s.status_line(vt), "status line missing line:col"
        # Escape must resolve as a standalone ESC after the short poll timeout.
        s.send(b"\x1b")
        s.wait_for(lambda v: status_has(v, "NORMAL") and status_has(v, "[+]"), "NORMAL and modified flag after ESC")
        s.send(b":wq\r")
        code = s.wait_exit()
        assert code == 0, "expected exit code 0, got %r" % (code,)
        expected = (name + "hello\nworld\n").encode("utf-8")
        actual = open(path, "rb").read()
        assert actual == expected, "file mismatch:\nexpected %r\nactual   %r" % (expected, actual)
        raw = bytes(s.raw)
        assert b"\x1b[?1049h" in raw, "alternate screen enter missing"
        assert raw.endswith(LEAVE_SEQUENCE), "terminal restore sequence missing at end: %r" % raw[-80:]
    finally:
        s.close()


def test_visual_delete_undo_modified_guard(binary, tmp):
    path = os.path.join(tmp, "visual.txt")
    original = b"alpha\nbeta\ngamma\ndelta\n"
    with open(path, "wb") as f:
        f.write(original)
    s = Session(binary, [path])
    try:
        s.wait_for(lambda v: status_has(v, "NORMAL") and has(v.text(), "alpha"), "startup")
        s.send(b"V")
        s.wait_for(lambda v: status_has(v, "V-LINE"), "Visual-Line badge")
        s.send(b"j")
        s.wait_for(lambda v: has(v.text(), "alpha") and has(v.text(), "beta"), "extended line selection")
        s.send(b"d")
        vt = s.wait_for(
            lambda v: status_has(v, "NORMAL") and not has(v.text(), "alpha") and has(v.text(), "gamma") and status_has(v, "[+]"),
            "visual-line delete of two lines",
        )
        assert "2 lines deleted" in s.message_line(vt), "delete message missing: %r" % s.message_line(vt)
        s.send(b"u")
        vt = s.wait_for(
            lambda v: has(v.text(), "alpha") and has(v.text(), "beta") and not status_has(v, "[+]") and status_has(v, "NORMAL"),
            "undo restores lines and clears modified flag",
        )
        assert "Undo" in s.message_line(vt)
        # New edit after undo -> modified again, then :q refuses, :q! discards.
        s.send(b"ggx")
        vt = s.wait_for(lambda v: v.lines()[0].startswith("1 lpha") and status_has(v, "[+]"), "ggx deletes first char of first line")
        assert vt.lines()[0].startswith("1 lpha"), "expected lpha on first screen row, got %r" % vt.lines()[0]
        s.send(b":q\r")
        vt = s.wait_for(lambda v: has(s.message_line(v), "E37"), ":q refuses with E37")
        assert "No write since last change" in s.message_line(vt)
        assert s._poll_exit() is None, "editor exited despite unsaved changes"
        assert open(path, "rb").read() == original, "file changed unexpectedly after refused :q"
        s.send(b":q!\r")
        code = s.wait_exit()
        assert code == 0, "expected exit 0 after :q!, got %r" % (code,)
        assert open(path, "rb").read() == original, ":q! must not modify the file"
        assert bytes(s.raw).endswith(LEAVE_SEQUENCE)
    finally:
        s.close()


def test_search_highlight_navigation(binary, tmp):
    path = os.path.join(tmp, "search.txt")
    with open(path, "wb") as f:
        f.write(b"foo bar foo\nbaz foo\nqux\nfoo end\n")
    s = Session(binary, [path])
    try:
        vt = s.wait_for(lambda v: status_has(v, "NORMAL") and has(v.text(), "foo bar foo"), "startup")
        assert "1:1" in s.status_line(vt)
        # "/foox<BS><Enter>" exercises prompt editing; first match after cursor is at 1:9.
        s.send(b"/foox\x7f\r")
        vt = s.wait_for(
            lambda v: status_has(v, "1:9") and status_has(v, "NORMAL") and has(s.message_line(v), ""),
            "forward search to first next match at 1:9",
        )
        # Wait for a frame containing both current-match and other-match highlights.
        s.wait_for(
            lambda v: b"48;5;208" in s.raw and b"48;5;226" in s.raw,
            "search highlight colors (208 current, 226 others)",
        )
        s.send(b"n")
        s.wait_for(lambda v: status_has(v, "2:5"), "n moves to 2:5")
        s.send(b"n")
        vt = s.wait_for(lambda v: status_has(v, "4:1") and status_has(v, "100%"), "n wraps to last line and 100%")
        s.send(b"N")
        s.wait_for(lambda v: status_has(v, "2:5"), "N moves back to 2:5")
        # Backward search and repeat.
        s.send(b"?foo\r")
        s.wait_for(lambda v: status_has(v, "1:9"), "?foo finds previous match at 1:9")
        s.send(b"n")
        s.wait_for(lambda v: status_has(v, "1:1"), "n repeats backward search to 1:1")
        s.send(b"N")
        s.wait_for(lambda v: status_has(v, "1:9"), "N reverses backward search to 1:9")
        # Failing search reports E486 and leaves the cursor in place.
        s.send(b"/zzz\r")
        vt = s.wait_for(lambda v: has(s.message_line(v), "E486"), "search failure message E486")
        assert "Pattern not found: zzz" in s.message_line(vt)
        assert status_has(vt, "1:9"), "cursor moved on failed search: %r" % s.status_line(vt)
        s.send(b":q\r")
        code = s.wait_exit()
        assert code == 0, "expected exit 0, got %r" % (code,)
        assert bytes(s.raw).endswith(LEAVE_SEQUENCE)
    finally:
        s.close()


def test_resize_and_too_small_fallback(binary, tmp):
    path = os.path.join(tmp, "resize.txt")
    with open(path, "wb") as f:
        f.write(b"0123456789abcdefghijklmnopqrstuvwxyz\nsecond line\n")
    s = Session(binary, [path], rows=24, cols=80)
    try:
        s.wait_for(lambda v: status_has(v, "NORMAL", 24) and has(v.text(), "0123456789"), "startup 24x80")
        s.resize(10, 32)
        vt = s.wait_for(
            lambda v: len(v.lines()) == 10 and status_has(v, "NORMAL", 10) and has(v.lines()[0], "0123456789"),
            "redraw after resize to 10x32",
        )
        assert "1:1" in s.status_line(vt), "status line missing after resize: %r" % s.status_line(vt)
        # Too small: minimum-size fallback message, no status bar.
        s.resize(3, 18)
        vt = s.wait_for(
            lambda v: len(v.lines()) == 3 and has(v.lines()[0], "Terminal too small") and not status_has(v, "NORMAL", 3),
            "too-small fallback message",
        )
        assert "too small" in vt.lines()[0], "fallback text unexpected: %r" % vt.lines()[0]
        # Back to a usable size: full UI is restored.
        s.resize(24, 80)
        vt = s.wait_for(
            lambda v: len(v.lines()) == 24 and status_has(v, "NORMAL", 24) and has(v.text(), "second line"),
            "UI restored after growing back to 24x80",
        )
        assert "1:1" in s.status_line(vt)
        s.send(b":q\r")
        code = s.wait_exit()
        assert code == 0, "expected exit 0, got %r" % (code,)
        assert bytes(s.raw).endswith(LEAVE_SEQUENCE)
    finally:
        s.close()


def test_signal_restores_terminal(binary, tmp):
    for sig, expected_code in ((signal.SIGTERM, 143), (signal.SIGINT, 130), (signal.SIGABRT, 134)):
        path = os.path.join(tmp, "signal-%d.txt" % int(sig))
        with open(path, "wb") as f:
            f.write(b"unchanged\n")
        s = Session(binary, [path])
        try:
            s.wait_for(lambda v: status_has(v, "NORMAL") and has(v.text(), "unchanged"), "startup before signal")
            assert b"\x1b[?1049h" in s.raw, "editor did not enter alternate screen"
            os.kill(s.pid, sig)
            code = s.wait_exit()
            assert code == expected_code, "signal %d: expected exit %d, got %r" % (sig, expected_code, code)
            raw = bytes(s.raw)
            assert raw.endswith(LEAVE_SEQUENCE), "signal %d did not restore terminal: %r" % (sig, raw[-100:])
            assert open(path, "rb").read() == b"unchanged\n", "file modified on signal"
        finally:
            s.close()


def test_new_file_zig_syntax_highlighting(binary, tmp):
    path = os.path.join(tmp, "demo.zig")  # does not exist yet
    assert not os.path.exists(path)
    s = Session(binary, [path])
    try:
        vt = s.wait_for(
            lambda v: status_has(v, "NORMAL") and has(v.text(), "demo.zig") and has(v.text(), "[New]"),
            "new buffer named after nonexistent file",
        )
        assert any("~" in line for line in vt.lines()[1:8]), "empty buffer should show tilde rows"
        s.send(b"i")
        s.wait_for(lambda v: status_has(v, "INSERT"), "INSERT for new file")
        code_line = b"const x = 42; // hi"
        s.send(code_line)
        s.wait_for(lambda v: has(v.text(), "const x = 42; // hi"), "typed Zig code visible")
        s.send(b"\x1b")
        vt = s.wait_for(lambda v: status_has(v, "NORMAL") and status_has(v, "[+]"), "NORMAL after typing")
        # Line-level syntax highlighting: keyword 81, number 215, comment 244.
        raw = bytes(s.raw)
        for color, label in ((b"38;5;81", "keyword"), (b"38;5;215", "number"), (b"38;5;244", "comment")):
            assert color in raw, "missing %s highlight SGR %r" % (label, color)
        s.send(b":wq\r")
        exit_code = s.wait_exit()
        assert exit_code == 0, "expected exit 0, got %r" % (exit_code,)
        assert open(path, "rb").read() == code_line, "new file contents mismatch"
        assert bytes(s.raw).endswith(LEAVE_SEQUENCE)
    finally:
        s.close()


def test_non_tty_invocation_fails_cleanly(binary, tmp):
    # Not a PTY test per se, but guards the pre-raw-mode terminal check.
    import subprocess
    path = os.path.join(tmp, "nontty.txt")
    with open(path, "wb") as f:
        f.write(b"x\n")
    proc = subprocess.run(
        [binary, path],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=5,
    )
    assert proc.returncode == 1, "expected exit 1 without a tty, got %r" % proc.returncode
    assert b"terminal" in proc.stderr, "expected tty error message, got %r" % proc.stderr


def main():
    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    default_bin = os.path.join(repo_root, "zig-out", "bin", "vela-ed")
    parser = argparse.ArgumentParser(description="End-to-end PTY tests for vela-ed")
    parser.add_argument("--bin", default=default_bin, help="path to the vela-ed binary")
    args = parser.parse_args()
    binary = os.path.abspath(args.bin)
    if not os.path.isfile(binary):
        print("error: binary not found: %s (run `zig build` first)" % binary, file=sys.stderr)
        return 2

    tmp = tempfile.mkdtemp(prefix="vela-ed-pty-")
    tests = [
        ("insert UTF-8 + Esc + :wq", test_insert_utf8_save_quit),
        ("visual delete + undo + modified guard + :q!", test_visual_delete_undo_modified_guard),
        ("search + highlight + n/N + ?", test_search_highlight_navigation),
        ("resize + too-small fallback", test_resize_and_too_small_fallback),
        ("SIGTERM/SIGINT/SIGABRT terminal restoration", test_signal_restores_terminal),
        ("new file + Zig syntax highlighting + :wq", test_new_file_zig_syntax_highlighting),
        ("non-tty invocation", test_non_tty_invocation_fails_cleanly),
    ]
    failed = 0
    try:
        for name, fn in tests:
            t0 = time.time()
            try:
                fn(binary, tmp)
                print("PASS  %-45s (%.2fs)" % (name, time.time() - t0))
            except Exception as exc:  # noqa: BLE001 - test harness reports all failures
                failed += 1
                print("FAIL  %s\n%s" % (name, exc))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    if failed:
        print("\n%d/%d PTY tests failed" % (failed, len(tests)), file=sys.stderr)
        return 1
    print("\nAll %d PTY tests passed." % len(tests))
    return 0


if __name__ == "__main__":
    sys.exit(main())
