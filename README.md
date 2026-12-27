# vela-ed

`vela-ed` 是面向 **Vela OS** 生态的 Vim 风格模态终端文本编辑器，使用 **Zig** 从零实现，不依赖任何第三方 Zig 包。本仓库保留 Linux 宿主版本（仅通过 libc 调用少量 POSIX 终端/文件接口，在 aarch64、Zig `0.17.0-dev.1099+7db2ef610` 上开发与验证）；**Vela OS 原生无 libc 移植**已集成在 [riscv-vela-os/vela](https://github.com/riscv-vela-os/vela) 仓库的 `user/vela-ed/`，并作为默认命令打包进 Vela 系统镜像。编辑器核心（缓冲区、模式状态机、撤销、渲染）与终端/文件后端保持解耦，两个平台复用同一套核心模块。

## Vela OS 原生移植（已集成）

Vela OS 自带版本位于 [riscv-vela-os/vela](https://github.com/riscv-vela-os/vela) 的 `user/vela-ed/`，构建为默认命令 `vela-ed`（`ReleaseSafe`、stripped、软件浮点 RISC-V 静态 ELF，约 145 KiB，用户栈仅 3 页/12 KiB）：

- **复用核心**：编辑器模型、缓冲区、撤销历史、输入解码、Unicode/宽字符、语法高亮、渲染与 Screen 模块来自本仓库；不链接 libc。
- **Vela 后端**：`file.zig` 使用 Vela 系统调用加载普通文件并以“同目录临时文件 + `rename`”原子保存（`rename` 由内核日志事务保证原子替换；不支持 `fsync`/权限位/元数据恢复，路径上限 127 字节，单文件上限 64 MiB）；`terminal.zig` 用 `TCGETS`/`TCSETS`/`TIOCGWINSZ`/`poll`/`read`/`write` 驱动 PTY raw 模式、备用屏幕、bracketed paste 与窗口尺寸查询。
- **资源适配**：内核不保存用户 FPU 状态，故使用软件浮点目标；渲染器 token/match 临时缓冲移到模块全局以适配 3 页用户栈；`vela_sys.zig` / `vela_alloc.zig` 提供 syscall ABI 与 `sbrk` 空闲链表分配器；panic 处理器尽力恢复终端后退出 99。
- **边界差异**：无 POSIX 信号处理器/`SIGWINCH` 回调（主循环逐帧轮询窗口尺寸、raw 模式下 Ctrl-C 作为按键事件处理）；正常退出与 panic 路径恢复终端，外部强制杀死进程时可能需 `reset`。
- **验证状态**：QEMU 端到端已验证 `--version`、`--help`、打开已有文件、插入文本、`:wq` 经 `rename` 原子保存并用 `cat` 校验内容一致；尚未在 Milk-V Duo 实机验证。

---

## 界面预览

```text
  1 const std = @import("std");
  2
  3 pub fn main() void {
  4     const msg = "Hello, Vela OS!";
  5     // 世界，你好 —— UTF-8 与宽字符对齐
  6     _ = msg;
  7 }
  8 ~
  NORMAL  demo.zig [+]           4:28  50%
  "demo.zig" 42B written
```

状态栏采用 256 色 ANSI：NORMAL 蓝色、INSERT 绿色、VISUAL / V-LINE 橙色、COMMAND / SEARCH 黄色；`[+]` 表示已修改，`[RO]` 表示只读，`[wrap]` 表示自动折行。右侧显示 `行:字节列  百分比`，最后一行是消息/命令/搜索提示行。支持 `:set wrap` 后长行按显示宽度软折行（宽字符不会被拆开）；默认 `nowrap` 使用水平滚动。

## 功能特性

- **模式**：Normal、Insert、Visual（字符）、Visual-Line、Command（`:`）、Search（`/`、`?`），以及 `:help` 全屏帮助页。
- **Unicode 正确性**：UTF-8 逐码点解码/编码；左右移动、删除、退格、词移动、查找、可视选择均不会劈开多字节序列。CJK/全角/Emoji 按 2 格宽显示，组合附加符号按 0 格宽并附着到前一字符；非法 UTF-8 字节按 U+FFFD/`?` 显示并逐字节安全移动，不破坏文件中其余有效序列。
- **显示与视口**：制表符按 `tabstop` 展开；默认行号；垂直滚动、水平滚动；软折行（`:set wrap`）按显示格宽折行；列位置按显示宽度保持（`j`/`k` 经过短行、Tab、中文时仍对齐）；终端过小（< 20×5）时显示最小尺寸提示并隐藏光标。
- **动作与文本对象**：支持计数前缀，支持 `f/F/t/T` 与 `;/,`，支持操作符 + 动作/查找（`dw`、`db`、`de`、`d$`、`d0`、`dfx`、`dtx`、`dFx`、`cw`、`2d2w` 等）；`W/B/E` 大写词移动；`>>`/`<<`、`>motion`、`<motion` 与可视模式缩进。
- **编辑**：`i a I A o O s S C`、`x X r<char> ~`、`dd D yy Y p P J`、`cw`、`cc`、`u` / `Ctrl-r`（支持计数）。单个无名寄存器同时记录字符块/行块属性；`p/P` 支持计数并整体撤销。
- **撤销/重做**：整缓冲区快照式历史，插入会话（从进入 Insert 到 Esc，包括 `o/O/s/S/C/cw/cc` 与可视 `c`）合并为单个撤销步骤；未做任何修改就退出 Insert 不产生历史。基于单调递增的修订号判断 `[+]`，因此撤销/重做经过保存点时状态始终正确；历史上限约 16 MiB（按实际分配容量计），超限淘汰最旧快照。
- **搜索**：`/pattern`、`?pattern` 字面量搜索（非正则），支持回绕；`n`/`N` 同向/反向重复；空搜索重复上次模式；当前缓冲区所有可见匹配高亮（当前匹配橙色、其余黄色）；`E486` 等错误在消息行显示。
- **Ex 命令**：`:w`、`:w!`、`:w [file]`（另存并更新文件名）、`:wq`、`:wq!`、`:q`、`:q!`、`:x`、`:x!`、`:e [file]`、`:e!`、`:<行号>`、`:$`、`:set number|nonumber|number!`、`:set tabstop=N|ts=N`（1..32）、`:set wrap|nowrap|wrap!`、`:help`。修改未保存时 `:q` 报 `E37`，无文件名 `:w` 报 `E32`，只读写入报 `E45`，未知选项/命令报 `E518`/`E492`；写入失败显示 `E514` 且保留 `[+]`。
- **命令行编辑**：命令/搜索提示行支持 UTF-8 输入、Backspace、Delete、左右方向键、Home/End、`Ctrl-W`（删除前一个词）、`Ctrl-U`（清空）、Esc 取消。
- **语法高亮**：`.zig`、`.c`、`.h` 的轻量逐行高亮（注释、字符串、数字、关键字、类型、预处理器、常量/内建），不影响编辑正确性。
- **输入解码**：CSI/SS3 方向键、Home/End、PgUp/PgDn、Insert/Delete、BackTab、带修饰参数的 CSI；30 ms 轮询消歧独立 Esc；UTF-8 跨 `read` 拼接；`Ctrl-a..z` 控制字节；括号粘贴（bracketed paste，`ESC[200~`/`ESC[201~`）。
- **终端健壮性**：libc termios raw 模式、备用屏幕、隐藏/恢复光标、启用/关闭 bracketed paste、关闭/恢复自动换行；每帧先绘制到 `Screen` 单元格缓冲，再一次性写出 ANSI 字节流；`SIGWINCH` + `TIOCGWINSZ` 自动重绘；正常退出、错误返回路径、`SIGINT`/`SIGTERM`/`SIGHUP`/`SIGQUIT`（以及 `SIGABRT`/`SIGSEGV`/`SIGBUS`/`SIGFPE`/`SIGILL` 尽力而为）均恢复终端状态。
- **启动行为**：`vela-ed newfile.txt` 对不存在的文件打开同名的空缓冲区并显示 `[New]`，首次 `:w` 创建文件；`--readonly`/`-R` 只读打开（`:w!` 可覆盖）；stdin/stdout 不是终端时给出错误并以退出码 1 结束，不进入 raw 模式。

## 键位与命令

### 模式切换

| 按键 | 作用 |
| --- | --- |
| `i` / `a` / `I` / `A` | 在光标前 / 后、首个非空白字符前 / 行尾进入 Insert |
| `o` / `O` | 在当前行下方 / 上方新开一行并进入 Insert |
| `s` / `S` / `C` | 删除字符后插入 / 整行修改 / 修改到行尾并进入 Insert |
| `v` / `V` | 进入字符可视 / 行可视模式；可视模式中再按可切换或退出 |
| `:` | 进入 Ex 命令模式 |
| `/` / `?` | 进入向前 / 向后搜索提示 |
| `Esc` / `Ctrl-C` | 取消当前动作、退出 Insert/Visual/提示行；Normal 下清除挂起前缀和消息 |

### 动作（Normal 与 Visual 通用，支持计数）

| 按键 | 作用 |
| --- | --- |
| `h` `j` `k` `l` / 方向键 | 左 / 下 / 上 / 右；`j/k` 保持期望显示列 |
| `0` / `^` / `$` | 行首 / 首个非空白字符 / 行尾（`{count}$` 到下方第 count 行行尾） |
| `w` `W` | 下一个词 / 下一个大词（WORD）开头，可跨行，空行算一个停靠点 |
| `b` `B` | 上一个词 / 大词开头 |
| `e` `E` | 当前或下一个词 / 大词末尾 |
| `gg` / `G` / `{count}G` | 第一行 / 最后一行 / 第 count 行（落在首个非空白字符） |
| `f<char>` `F<char>` | 在当前行向后 / 向前查找字符并跳转 |
| `t<char>` `T<char>` | 向后 / 向前查找字符并停在它之前 / 之后 |
| `;` / `,` | 重复上次 `f/F/t/T` / 反向重复；支持计数 |
| `Home` / `End` | 行首 / 行尾 |
| `PgUp` / `PgDn` | 上 / 下翻页（按文本区高度） |
| `Ctrl-u` / `Ctrl-d` | 上 / 下半页 |
| `Ctrl-b` / `Ctrl-f` | 上 / 下翻页 |

### 编辑（Normal 模式）

| 按键 | 作用 |
| --- | --- |
| `x` / `X` | 删除光标处 / 光标前字符（`{count}x`、`{count}X`），写入寄存器 |
| `r<char>` | 替换光标处 count 个字符（剩余字符不足则不修改） |
| `~` | 切换光标处 count 个 ASCII 字母的大小写并后移 |
| `dd` / `D` | 删除 count 行（行块）/ 删除到行尾（`{count}D` 可跨行） |
| `yy` / `Y` | 复制 count 行到寄存器（行块） |
| `p` / `P` | 在光标后 / 前粘贴寄存器，支持计数；行块按行粘贴，字符块按字节位置粘贴（多行也可） |
| `J` | 连接当前行与下一行（`{count}J` 连接 count 行；去掉下行前导空白，必要时补一个空格） |
| `u` / `Ctrl-r` | 撤销 / 重做（支持计数，例如 `2u`、`3Ctrl-r`） |
| `>>` / `<<` | 当前行缩进 / 反缩进一个 `tabstop`（空格） |
| `>{motion}` / `<{motion}` | 对动作覆盖的行缩进 / 反缩进（如 `>j`、`>G`、`<gg`） |
| `d{motion}` / `y{motion}` / `c{motion}` | 操作符 + 动作/查找，例如 `dw`、`db`、`de`、`d$`、`d0`、`dfx`、`dtx`、`dFx`、`2d2w`、`cw`、`cc`、`yy` |
| `:` | 打开命令行（见下） |

补充：操作符后的动作计数与操作符前计数相乘（`2d2w` = 4 个词）；`dw` 在行末不会误删换行（符合 Vim 常见行为）；`cw` 在非空白字符上等价于 `ce`。词动作把字母/数字/下划线/CJK 等视为词，ASCII 标点视为独立标点类。

### Insert 模式

| 按键 | 作用 |
| --- | --- |
| 可打印 UTF-8 字符 | 在光标处插入（包括中文、Emoji 等） |
| `Enter` | 在光标处拆行 |
| `Backspace` | 删除前一个码点；行首时与上一行合并 |
| `Delete` | 删除后一个码点；行尾时与下一行合并 |
| 方向键 / `Home` / `End` / `PgUp` / `PgDn` | 移动；左右可在行间跨越，`Home` 到行首、`End` 到行尾 |
| `Tab` | 插入空格直到下一个 `tabstop` 列 |
| `Ctrl-W` / `Ctrl-U` | 删除前一个词 / 删除到行首 |
| `Esc` / `Ctrl-C` | 结束插入会话回到 Normal |

### Visual 模式（`v` 字符选择 / `V` 行选择）

| 按键 | 作用 |
| --- | --- |
| 动作键（含计数） | 扩展选区；`o` 交换选区活动端与锚点 |
| `d` / `x` | 删除选区并写入寄存器，回到 Normal |
| `y` | 复制选区到寄存器，回到 Normal |
| `c` | 删除/清空选区并进入 Insert（整个修改是一次撤销步骤） |
| `>` / `<` | 对选区涉及的行缩进 / 反缩进 |
| `v` / `V` | 在字符选择与行选择之间切换，或退出 Visual |
| `Esc` / `Ctrl-C` | 退出 Visual |

### 搜索

| 按键 | 作用 |
| --- | --- |
| `/pattern<Enter>` | 从光标之后向前搜索字面量（到文件尾后回绕）；空模式重复上次搜索 |
| `?pattern<Enter>` | 从光标之前向后搜索（到文件头后回绕） |
| `n` / `N` | 按上次方向重复 / 反方向重复 |
| 提示行内 | 支持 UTF-8 输入、Backspace、Delete、`←`/`→`、Home/End、`Ctrl-W`、`Ctrl-U`；`Esc`/`Ctrl-C` 取消 |

匹配到的可见文本全部高亮；光标所在匹配用橙色背景，其余用黄色背景。匹配按字节字面量比较，区分大小写。

### Ex 命令（`:` 后输入，`Enter` 执行）

| 命令 | 作用 |
| --- | --- |
| `:w` / `:w!` | 原子写回当前文件；`!` 覆盖只读标志或文件无写权限位 |
| `:w <file>` / `:w! <file>` | 另存为 `<file>` 并把当前缓冲区文件名改为 `<file>` |
| `:wq` / `:wq!` | 写入成功后退出（失败则留在编辑器并显示错误） |
| `:q` / `:q!` | 退出；有未保存修改时 `:q` 报 `E37`，`!` 强制放弃修改 |
| `:x` / `:x!` | 未修改直接退出；已修改则写入成功后退出 |
| `:e [file]` / `:e! [file]` | 打开/重新加载文件；有未保存修改且无 `!` 时报 `E37`；无参数时重载当前文件；不存在文件变成 `[New]` 空缓冲区 |
| `:<number>` / `:$` | 跳到第 number 行（1 起，超出则夹到末行）/ 最后一行，光标落在首个非空白字符 |
| `:set number` / `:set nonumber` / `:set number!` | 开 / 关 / 切换行号 |
| `:set tabstop=N` / `:set ts=N` | 设置显示与 Tab 插入的制表宽度，范围 1..32，默认 4 |
| `:set wrap` / `:set nowrap` / `:set wrap!` | 开 / 关 / 切换软折行（默认 `nowrap`） |
| `:set` | 无参数时在消息行显示当前 `number/tabstop/wrap` 设置 |
| `:help`（或 `:h`） | 打开全屏帮助；`j/k`、`PgUp/PgDn`、`Space/b`、`g/G` 滚动；`q`/`Esc` 关闭；`:` 关闭帮助并进入命令行 |

命令词与参数之间可用空格或 Tab 分隔；`:set` 支持一行多个选项（如 `:set number tabstop=8`）。修改已保存后 `[+]` 消失；对已修改缓冲区执行 `:q`、`:e`（无 `!`）会被拒绝。写失败不会清除 `[+]`。

## 构建、运行与测试

环境要求：Linux（aarch64 或其它 Linux 架构）、已安装 Zig `0.17.0-dev.1099+7db2ef610`（或兼容的 0.17 开发版）、Python 3（仅运行 PTY 测试时需要）。构建和运行期不需要网络或第三方包。

```sh
# 构建：生成 zig-out/bin/vela-ed
zig build

# 直接运行
./zig-out/bin/vela-ed [--readonly|-R] [FILE]

# 或通过 build 步骤运行
zig build run -- [FILE]

# 单元测试（91 个测试，全部通过）
zig build test

# 端到端 PTY 测试（先确保已运行 zig build；7 个场景，全部通过）
python3 tools/pty_test.py
python3 tools/pty_test.py --bin ./zig-out/bin/vela-ed
```

PTY 测试仅使用 Python 标准库（`pty`/`select`/`termios` 等），启动真实二进制并通过伪终端发送原始按键，再用内置的极简 ANSI 虚拟终端断言真实屏幕内容：Unicode 插入 + 保存退出、Visual-Line 删除 + 撤销 + 修改保护 + `:q!`、搜索/高亮/`n`/`N`/`?`、SIGWINCH 缩放与过小回退、`SIGTERM`/`SIGINT`/`SIGABRT` 终端恢复、新文件与 Zig 语法高亮、非 TTY 调用。

常用命令：

```sh
./zig-out/bin/vela-ed --help
./zig-out/bin/vela-ed --version
TMPDIR=/tmp ./zig-out/bin/vela-ed --readonly notes.txt
```

## 安全与原子保存

- **原子替换**：`:w` 在目标文件所在目录创建临时文件 `.vela-ed.<pid>.<随机数>.tmp`，以 `O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC` 打开（随机数来自 `arc4random_buf`）。数据全部写入后执行 `fsync`，再 `rename(2)` 覆盖目标；失败时删除临时文件，原文件保持原样。
- **元数据**：目标已存在时，用 `fchmod` 恢复其权限位（`mode & 07777`）；权限不足（无任何写权限位）时 `:w` 返回 `E514`，`:w!` 可强制覆盖。新文件的权限由 `open(..., 0666)` 配合进程 `umask` 决定。重命名后对父目录做一次尽力而为的 `fsync`，提高掉电后的持久性。
- **不会保留**：属主/属组、xattr、ACL、硬链接关系；如果目标是符号链接，`rename` 会用新的普通文件替换**符号链接本身**，而不是写入链接目标。需要保留这些属性时应避免使用原子替换或在外部另做处理。
- **锁与恢复**：没有文件锁、swap 文件、自动保存或崩溃恢复；多个进程同时编辑同一文件时后写入者获胜（last rename wins）。文件上限 64 MiB，超过时报错。
- **只读保护**：`--readonly` 下 `:w`/`:wq`/`:x` 返回 `E45`，必须 `:w!`/`:wq!`/`:x!`；`:q!` 始终可以退出。
- **终端恢复**：正常退出经 `defer` 恢复；`SIGINT`/`SIGTERM`/`SIGHUP`/`SIGQUIT` 的信号处理函数只使用异步信号安全的 `write(2)`/`tcsetattr(2)` 后 `_exit(128+sig)`；`SIGABRT`/`SIGSEGV`/`SIGBUS`/`SIGFPE`/`SIGILL` 也尽力恢复后再退出。若终端被 `SIGKILL` 杀死或运行环境崩溃，任何程序都无法恢复，此时可执行 `reset`。
- **资源上限**：撤销历史默认 16 MiB（仅统计撤销栈，重做栈另有开销）；计数上限 1,000,000；`tabstop` 上限 32。快照按实际容量近似计费，不会无限增长。
- **无网络、无子进程、无 shell 逃逸**：编辑器不执行外部命令，也不读取配置文件；输入全部按数据/按键处理。

## 架构

```text
 终端字节流 ──> input.Decoder ──Key──> editor.Editor ──> Buffer / Undo History / Register / Search
                                             │
                                             ├──> render.draw ──> screen.Screen ──ANSI 字节流(单次 write)──> 终端
                                             │
 文件 <──> file.zig (load / saveAtomic) <────┘
```

| 模块 | 职责 |
| --- | --- |
| `src/unicode.zig` | UTF-8 解码/编码、码点边界、`wcwidth` 风格显示宽度（CJK/Emoji 宽 2、组合符号宽 0）、显示列与字节列互转、`WrapIter` 软折行分段 |
| `src/buffer.zig` | `Line`（`ArrayList(u8)`）与 `Buffer`（`ArrayList(Line)`，至少一行）；行尾 `trailing_newline` 标志；拆行/并合/多行范围删除；加载/序列化字节精确往返 |
| `src/undo.zig` | `Snapshot`（缓冲区深拷贝 + 光标/视口/修订号）与 `History`（撤销/重做栈、新编辑清空重做、容量预算淘汰最旧快照） |
| `src/editor.zig` | 纯模型状态机，不进行终端 I/O：模式、计数/操作符/待定字符状态、动作与查找、寄存器、粘贴、可视选择、搜索、Ex 命令、Insert 会话、修订号 `[+]` 语义、帮助文本；包含大量单元测试 |
| `src/input.zig` | 有状态按键解码器：CSI/SS3/UTF-8/括号粘贴；`flush` 用于把不完整前缀解析为独立 Esc 或 U+FFFD |
| `src/syntax.zig` | 无分配逐行 tokenizer：`.zig`、`.c`、`.h` |
| `src/screen.zig` | 单元格网格（UTF-8、2 格宽字符占位、组合符号附着、覆盖半宽字符时清理相邻单元）与 ANSI 序列化（SGR 256 色、行尾清除、光标定位、光标显隐） |
| `src/render.zig` | 将 Editor 绘制到 Screen：nowrap 水平/垂直滚动、软折行、行号、语法色、Visual 选区、搜索高亮当前/普通匹配、状态栏（徽章/文件名/标记/行:列/百分比）、提示/消息行、帮助页、最小尺寸回退 |
| `src/terminal.zig` | libc/POSIX 终端后端：termios raw 模式、备用屏幕、bracketed paste、信号安装与恢复、`TIOCGWINSZ` 查询、`poll` + `read` 输入 |
| `src/file.zig` | 文件读取（64 MiB 上限、目录/权限错误映射）与原子保存（同目录临时文件 + fsync + 保留权限位 + rename） |
| `src/main.zig` | CLI 解析、TTY 检查、终端生命周期、`defer` 清理、事件循环（30 ms Esc 消歧、信号中断后重查窗口大小、逐帧整体重绘） |
| `src/tests.zig` | 测试根，导入各模块以运行全部 `test` 块 |
| `tools/pty_test.py` | 仅依赖 Python 标准库的端到端 PTY 测试与 ANSI 虚拟终端 |

**为 Vela OS 移植而做的边界设计**：`editor.zig`/`buffer.zig`/`undo.zig`/`unicode.zig`/`syntax.zig` 不引用任何终端或文件 I/O；`screen.zig` 只产出抽象单元格和 ANSI 序列；`render.zig` 只依赖 `Screen` 与 `Editor`。Vela 原生移植即复用这些模块，仅替换 `terminal.zig`、`file.zig`、`main.zig` 与分配器/syscall 层（见上文原生移植小节及 `riscv-vela-os/vela` 的 `user/vela-ed/`）。

## 已知限制

- 搜索仅为**字面量**、区分大小写；不支持正则、`:s` 替换、增量搜索预览、搜索历史（上下键）或 `ignorecase`/`smartcase`。
- 只有单个无名寄存器；不支持命名寄存器、系统剪贴板、标记（marks）、宏、Visual Block（`Ctrl-v`）、多字节计数重复文本（如 `3iabc<Esc>`）或 `gv` 重选。
- 单缓冲区单窗口；`:e` 替换当前缓冲区，`:w file` 同时充当另存并改文件名；没有 buffer 列表、分屏、标签页、文件树或插件/配置系统。
- 撤销为快照式，不记录细粒度差异；重做栈不计入 16 MiB 预算；重载文件（`:e`）清空历史；某些操作（如拼写错误的 `r`、无可撤销变化的命令）可能不产生历史步骤。`o/O` 打开的行的插入会话合并为一步，但 Vim 的 `3o` 等带计数插入命令未实现。
- 动作/操作符的 Vim 边界语义是实用近似：`cw`/`c2w`、`dw`/`d2w`、`d$`、可视选择结束于空行、撤销后的光标位置等与 Vim 并非逐字节一致；`~` 只切换 ASCII 字母大小写；`D` 的计数行为按 `d{count}$` 实现。
- 缩进固定使用 `tabstop` 个空格，不自动跳过/保留语法缩进，不实现 `expandtab`/`shiftwidth`/`autoindent`/`cindent`；反缩进删除一个前导 Tab 或至多 `tabstop` 个空格，空行在行缩进时保持不变。
- 语法高亮为逐行、无跨行状态：C 的 `/* ... */` 只在本行内识别，Zig 多行字符串 `\\` 每行独立着色；不支持其它语言或可配置主题。
- 软折行按单元格而非单词折行；一行的显示宽度恰好是文本区宽度整数倍时，Insert 行尾光标停在最后一个可视行的最后一格（不额外生成空白虚拟行）；位于折行边界的组合附加符号可能丢失；默认 `nowrap`。
- 没有鼠标、真彩色（使用 256 色索引）、代码折叠、拼写检查、自动补全或 LSP。
- 终端要求：stdin/stdout 均为 TTY，兼容 ANSI/VT100 与 256 色；不支持把 stdout 重定向到文件；`SIGTSTP`（外部挂起）未做额外终端保存/恢复；`SIGKILL` 无法恢复终端。
- 超大文件（接近 64 MiB）或超长单行在软折行定位时会逐行扫描，重绘可能变慢；不追求超大工程性能。
- 仅加载普通文件（目录、FIFO、设备、套接字会被拒绝）；原子保存的元数据/符号链接限制见上节；没有文件锁或崩溃恢复；恶意/损坏终端持续发送不完整 CSI 参数序列时，输入缓冲在 64 KiB 上限处丢弃旧前缀而不是无限增长。

## 路线图

**Vela OS 方向（原生移植已集成到 `riscv-vela-os/vela`）**

- [x] 复用核心并替换终端/文件后端：`user/vela-ed/` 已用 Vela PTY 系统调用与 `rename` 原子保存实现无 libc 版本，随系统镜像默认携带。
- [x] 受限环境适配：软件浮点、3 页用户栈、`sbrk` 分配器、大临时缓冲移出栈、panic 恢复终端。
- [ ] 依赖内核能力补齐：文件权限/时间戳元数据恢复（需内核支持）、优雅信号处理/自动重绘订阅（当前逐帧轮询窗口尺寸）。
- [ ] 桌面/终端启动项、文件关联、本地化与 IPC/脚本化编辑接口（需 Vela 系统服务支持）。

**更多 Vim 功能**

1. 正则搜索与 `:s`/范围/`g` 命令、增量搜索、搜索历史、`ignorecase`/`smartcase`。
2. 命名寄存器、系统剪贴板、marks、宏、Visual Block、`gv`、`.` 重复上次修改、计数插入/重复。
3. 多缓冲区/窗口/分屏/标签页、`:bn`/`:b#`、备份/swap/崩溃恢复、文件锁。
4. 撤销树或差异撤销、保存点标记、跨 `:e` 保留历史；更精细的内存预算。
5. 自动缩进与语言感知缩进、可配置 `shiftwidth`/`expandtab`、更完整的词/段落/括号对象、`.velarc` 配置与主题。
6. 多行状态语法高亮、更多语言、真正的按词折行与虚拟行光标的精确 Vim 行为、鼠标支持、真彩色、测试覆盖扩展到随机/属性测试。

## 许可证

MIT License，版权归 `Copyright (c) 2026 Vela contributors` 所有，详见 `LICENSE`。
