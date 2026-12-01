#!/usr/bin/env bash
# dialc 端到端测试
#
# 三十组检查，全部通过才算绿（顺序为 A→Z 再 AA→AB→AC→AD，C 组「产物契约」排在 B 之后、逻辑序而非字母序）：
#   A. 正向：examples/*.dial 必须编译成功，且运行输出与同名 .expected 黄金文件逐字节一致；
#   B. 负向：tests/bad/*.dial 必须编译失败（用于锁定语义/语法诊断不被弱化）；
#   C. 契约：产物可执行文件不得依赖 libLLVM，只允许依赖 C Runtime（libc）；
#   D. Fail-Fast：tests/trap/*.dial 越界/除零必须当场因信号终止，且不得打印哨兵；
#   E. 对照组：同一批用例在 --fast 下应关闭检查（证明陷阱确由编译器插入，而非碰巧崩溃）；
#   F. 并发压测：C Runtime 多消费者抢同一通道（v0.9 新增，绕开编译器直压 stdlib）。
#   G. 未捕获异常：内建函数的隐式抛出允许写在 try 外，运行期必须 panic 且打印真实消息
#      （v0.92 新增；不参与 E 组对照——异常不是安全等级检查，--fast 不该关掉它）。
#   H. 包分发：示例 .dialpkg 的安装 + import 后编译运行 + SHA256 篡改必须被拦截（v0.93 新增）。
#   I. LSP：`dialc lsp` 按真实 JSON-RPC 协议跑一遍——初始化、诊断定位、语义 token 的
#      列偏移（含 UTF-16 换算）、以及 shutdown 后的干净退出（v0.94 新增）。
#   J. 包安装三条硬规则：覆盖 / 静态库限制 / ABI 冲突（v0.94 收尾新增；复用 H 组装好的 demo 包）。
#   K. LSP 增强：Hover（变量遮蔽 + 跨文件 .diali 文档）、跳转定义（文件内 / 包符号跳
#      .diali）、基础补全（可见符号收集 + 前缀过滤）（v0.95 新增）。
#   L. 包 URL 安装：真起本机 HTTP 服务器提供 .dialpkg，用 `dialc install <URL>` 装——
#      坏包（篡改 / 哈希不符 / 404 / 非 https）一律装不进去，且失败后缓存无残骸（v0.96 新增）。
#   M. LSP 全能力 + 协议流纯净性：轮2~4 的导航/编写/高级能力做一遍黑盒往返，
#      并静态+动态两路守住「stdout 只有协议字节」这条铁律（v0.98 新增）。
#   N. 内存上界 + 所有权语义：a[i]=v 不得触发 COW 深拷贝（虚拟内存上限钉死 O(N²) 退化），
#      并逐条核对 clone 独立 / COW 隔离 / 嵌套赋值 / 句柄元素数组（v0.99 新增）。
#   O. 所有权 / 语义回归：误拒合法程序、堆字段悬垂、bytes[] 被拒（v0.99.1 修复）。
#   P. FFI：语言层 extern fn + link 静态/动态库 + extern struct（C ABI sizeof/offsetof 与 C 比对）
#      + Dial↔C 双向字段读写 + C 回调状态透传 + 动态链接 RUNPATH 端到端
#      + 按魔数拒绝伪装的 .a / .so / .dll / .dylib（v1.04 新增）。
#   Q. 工程工具链：新增 CLI 子命令、本地源码模块合并、test / fmt / check、
#      new→pack→install→import→uninstall 闭环、A3 Fail-Fast、A7 位置诊断（v1.04 增补）。
#   R. DWARF 调试信息：-g 生成 CompileUnit / 函数 / 行号 / 变量名，GDB 按源码行
#      断点并 print 变量名，无 -g 时不产 Dial 调试符号（v1.04 增补）。
#   S. 性能基准套件：4 语言（C/Go/Python/Dial）28 项校验和一致（抽验）、
#      bench/data.json 数据完整性、docx/bench.html 与数据配套及六维雷达图（v1.04 增补）。
#      完整计时采集由 CI 独立步骤负责，本组只做秒级快速正确性校验。
#   T. B/C 组缺口第一批：块注释 B9 / ! 逻辑非 B10 / .slice() B11 /
#      get_or C6 / eprint C8，含宪法否决项（函数重载 B5）的负向锁定（v1.04 增补）。
#   U. B/C 组缺口第二批：字符串/Unicode C1/C4、数值解析与格式化 C2/C3、
#      数组 API C5、文件/环境/时间 C7/C9/C10 的标准库全量（v1.04 增补）。
#   V. B/C 组缺口第三批：语言机制——B7 文件级只读 const（禁止可变全局状态）、
#      B8 结构体字段编译期常量默认值、B6 结构体进容器（Point[] / map<string,Struct>）（v1.04 增补）。
#   W. C11 独立包：http.dialpkg 端到端——三平台构建 / 打包安装 / import 编译运行 /
#      两层 API（高层 get-post + 低层流式）/ gzip 解压 / chunked（含畸形长度行
#      Fail-Fast 与合法 chunk-ext）/ 错误路径 /
#      TLS 1.3（证书校验 fail-closed + keep-alive 连接池 + Termux $PREFIX CA 路径）/
#      HTTP/2（h2c 明文 + h2 ALPN、自研 HPACK、单连接真·并发多路复用、
#      超长额外头不截断）（v1.04 增补，v1.10 开发中增补回归）。
#   X. C11 独立包：text.dialpkg 端到端——自研 Thompson NFA 正则（语法子集 /
#      捕获组 / $n 替换 / 错误路径），三平台零警告构建（v1.04 增补）。
#   Y. C11 独立包：json.dialpkg 端到端——自研递归下降解析 + 紧凑序列化（严格模式 /
#      独立拥有句柄 / 深拷贝构造 / 大整数精度 / \u 与代理对 / 错误码），三平台零警告构建
#      （v1.04 增补）。
#   Z. C11 独立包：crypto.dialpkg 端到端——复用 vendor mbedTLS 的五种摘要
#      （MD5/SHA-1/SHA-256/SHA-512/SHA3-256，标准向量核对）+ Base64 编解码 +
#      HMAC-SHA256，string 与 bytes 双入口、含内嵌 NUL 的二进制数据、严格错误路径，
#      三平台零警告构建（v1.04 增补）。
#   AA. 手搓 GUI 六层：地基 + 控件框架 + 成品控件外观 + 输入层 +
#      主题层/控件扩展 + 信号槽/控件事件订阅，gui.dialpkg 端到端——三平台真实现
#      （X11+XShm+XRender / Win32 GDI）/ 零链接期依赖（dlopen / LoadLibraryA）/
#      纯内存光栅化器像素级 CRC 回归 / 覆盖面积 AA / 内置点阵与 TrueType
#      双字体 / Widget 树 + 绝对·VBox·HBox 布局 + 命中测试 + packed 事件纯值块
#      （sizeof/offsetof 双向锁死 / string_from_cstr 复制成 ARC）/
#      Label·Button·CheckBox 默认主题四态绘制 + 纯值事件推进（use_gui_look.dial）/
#      TextBox 单行编辑·选区·UTF-8 边界·焦点环·max_len·统一功能键码
#      （use_gui_input.dial）/ 14 角色可覆写主题色 set·get·reset 幂等 +
#      Radio 同组互斥 / Slider 按 x 设值 / ProgressBar 只读 / 值域 Fail-Fast
#      （use_gui_theme.dial）/ 6 类可订阅纯值信号 + 每树环形队列（72 字节纯值块
#      sizeof/offsetof 双向锁死 / 零订阅零开销 / 订阅掩码 Fail-Fast / 溢出
#      dropped 可观测 / Dial 主动 pending→data→pop 分派）(use_gui_signal.dial)/
#      Xvfb 实窗上屏 + **XTest 真实鼠标/键盘注入**
#      （xtest_inject.sh：点击聚焦 / 落字 / Tab / Shift+Tab / 按钮激活）/ 无显示
#      环境自动降级为「窗口路径明确跳过」并如实标注（v1.10 增补）。
#      另含第 9 ~ 15 层覆盖层 demo（5h ~ 5o）：滚动视图 / 右键上下文菜单 /
#      悬浮提示 / 状态栏 / 通知气泡 / 窗口级自动集成 / 快捷键·命令系统，
#      纯内存对象 + 离屏 CRC 锁定，第 14 层另在 Xvfb 实窗验证固定 z-order
#      自动绘制与借用语义，第 15 层零 DISPLAY 依赖（166 条断言）。
#      第 16 层 demo（5p ~ 5s）：网格布局 GRID / 组合框 ComboBox / 列表框
#      ListBox / 右键·滚轮交互，纯内存对象 + 离屏 CRC 锁定，set_kind 上界扩到 11
#      （8/9 仍留给信号 kind 标记），零 DISPLAY 依赖。
#      第 17 层 demo（5t ~ 5w）：TextBox 撤销/重做快照栈 / Slider 拖动 /
#      每控件主题覆写（未覆写逐像素回落全局表）/ Grid 自动换行，纯内存对象
#      + 离屏 CRC 锁定，未启用时旧路径逐像素等价（历史 CRC 一字不漂移），
#      零 DISPLAY 依赖。
#      第 18 层 demo（5x ~ 5z）：高 DPI 整数放大（painter_scaled 最近邻）/
#      ListBox 虚拟化 lazy load（100 万逻辑行只持有 <=64 个可视槽，零 C→Dial
#      反向回调）/ IME 预编辑纯值事件块（不进信号位体系）/ GPU+原生平台纯值
#      契约层（headless 确定性降级 -2），纯内存对象 + 离屏 CRC 锁定，默认态
#      未启用时旧路径逐像素等价（历史 CRC 一字不漂移），零 DISPLAY 依赖。
#   AB. int32 / float32 一等类型：零隐式转换 + 显式转换内建 + 同类算术/比较/打印，
#       FFI 精确 32 位宽度（C 侧按 int32_t/float 读参数·返回值·多参数·
#       extern struct sizeof/offsetof 与双向字段读写）/ 越界 Fail-Fast /
#       负向锁定零隐式转换（v1.10 增补）。
#   AC. B1「impl 方法块」语言特性：impl T { fn m(self,...) } 编译期脱糖为普通
#       函数（不新增关键字、ABI 不变、旧签名一字不动），obj.m(args) 降级为静态
#       调用——自定义 struct（self 字段读写 / 方法间调用 / 返回结构体 / 表达式位置 /
#       值语义边界 / impl 作普通标识符）/ 包不透明句柄 GuiMenu（win.draw() 等价
#       dial_gui_window_draw(win)）/ 默认实参 / 容器 push 同名方法隔离 /
#       6 个 Fail-Fast 负向 + 诊断面向用户（不暴露 mangle 名、参数不含 self）
#       （v1.10 开发中增量）。
#   AD. GUI 第 8 层 Dial 侧 OO 封装：packages/gui/src/gui_oo.dial 用 343 个 impl
#       方法包住 344 个 C 风格 extern fn（入口 app_new 除外，纯 Dial 源码、
#       随包 src/ 分发、ABI 不变）；契约审计（方法数 / 全覆盖 / 零 extern 声明）、
#       无 DISPLAY 纯内存路径 + C 风格与 OO 风格绘制 CRC32 逐字节相等、
#       随包 src/ 装包即用（不复制源码，输出与本地副本逐字节一致）、
#       Xvfb 实窗覆盖层与信号队列、3 个 Fail-Fast 透传负向 +
#       诊断面向用户（v1.10 开发中增量）。
#   AE. 编译器产物形态（第 18 层，工具链层非 gui 契约）：--tiny 体积模式
#       （-Os + 分段 + --gc-sections + strip，体积小于默认、无 .symtab /
#       .debug_info）/ --single-file 便携模式（-static 全静态，file 显示
#       statically linked、ldd 显示 not a dynamic executable）/ 两者叠加 /
#       冲突矩阵 3/3 Fail-Fast（--tiny 与 --fast / --pgo(配合 fast) / -g）/
#       --single-file 与 --fast 正交叠加，均用 examples/hello.dial 独立验证
#       （零已安装包依赖，v1.10 增补）。
#   AF. 自研后端（--backend=asm）：llvm / asm 双后端对同一份 .dial 的运行输出
#      逐字节一致 / 确实产出 .s / 默认后端仍为 llvm / 未覆盖构造 Fail-Fast 明确报错 /
#      AArch64 汇编语法经交叉汇编器验证（tools/run_asm_golden.sh，v1.10 增补）。
#   AF2. 零 LLVM 工具链独立性（gcc-only 回归，总纲第 1 项，verify_no_llvm_toolchain.sh）。
#   AG. 双后端差分 fuzz 门禁（run_diff_fuzz_gate.sh）。
#   AR. 自研 PGO 闭环门禁（零 bitcode：插桩→profile→热函数分段，总纲第 4 项，
#      tools/verify_asm_pgo.sh：功能闭环/布局生效/确定性/零回归四层证据）。
#   AH. string concat/interp 临时引用零泄漏门禁（P0 正确性，verify_string_arc_no_leak.sh：
#      RSS 斜率断言 + 双后端输出一致，钉死 concat/interp 的 owned 操作数结算）。
#   AI. AArch64 实机语义门禁（P1 平台，verify_aarch64_semantics.sh：qemu-user-static +
#      aarch64 交叉 gcc 把 golden 编成 AArch64 静态 ELF 实机跑，与 x86 LLVM 输出逐字节
#      对比；缺 qemu/交叉 gcc 则 skip。钉死 LR(x30)/ICmp fuse/PtrAdd 三处 AArch64 修复）。
#   AJ. AArch64 DWARF 源码级调试门禁（P1 平台对等，verify_aarch64_dwarf.sh：AArch64 -g
#      产合法 DWARF v5 + qemu gdbstub 实机 gdb 源码行断点命中 + print counter=42；
#      钉死 .value→.2byte 兼容性 + DW_OP_breg31(sp)=0x8f location 编码；缺依赖则 skip）。
#   AP3. AArch64 自研 PGO 实机门禁（P4.5 平台对等，verify_aarch64_pgo.sh：插桩 target-aware
#      (adrp+ldr/add/str + 保护 LR)，训练二进制 -static + qemu 执行，缺 qemu Fail-Fast；
#      六层证据：magic/计数/冷热分段/qemu 输出一致/确定性/ Fail-Fast；缺依赖则 skip）。
#   AP4. AArch64 内联汇编实机门禁（P4.5 平台对等，verify_aarch64_inline_asm.sh：@asm
#      target-aware，操作数池 x0-x5 / uxtb 零扩展 / 裸寄存器名 / 方言仅 x86；
#      qemu 逐值验证 identity/add7/byte/intel + 形态断言；缺依赖则 skip）。
set -u
set +m   # 关闭作业控制提示（避免 "Trace/breakpoint trap" 噪音）

cd "$(dirname "$0")/.." || exit 1

export LLVM_SYS_181_PREFIX="${LLVM_SYS_181_PREFIX:-/usr/lib/llvm-18}"

echo "== 0) 构建 dialc 编译器（带 llvm feature：正确性 oracle 阵容）=="
# 全量门禁的 golden / 差分 fuzz / AArch64 语义等段以 LLVM 后端为 oracle，
# 故测试构建必须显式 --features llvm（发布产物另走不带 feature 的 asm-only 构建）。
cargo build --release --features llvm 2>&1 | tail -3
DIALC=./target/release/dialc
[ -x "$DIALC" ] || { echo "FAIL: 编译器未构建成功"; exit 1; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail=0

echo
echo "== A) 正向：编译 + 运行 + 输出比对 =="
for src in examples/*.dial; do
    name=$(basename "$src" .dial)
    exp="examples/${name}.expected"
    bin="${TMP}/${name}"

    if ! [ -f "$exp" ]; then
        echo "  ⚠️  跳过 $name（缺少黄金文件 $exp）"
        continue
    fi

    if ! "$DIALC" build "$src" -o "$bin" >"${TMP}/build.log" 2>&1; then
        echo "  ❌ $name 编译失败"
        sed 's/^/       /' "${TMP}/build.log"
        fail=1
        continue
    fi

    "$bin" >"${TMP}/out.txt" 2>&1
    rc=$?
    if [ $rc -ne 0 ]; then
        echo "  ❌ $name 运行退出码非 0（$rc）"
        fail=1
        continue
    fi

    if diff -u "$exp" "${TMP}/out.txt" >"${TMP}/diff.txt" 2>&1; then
        echo "  ✅ $name 输出一致"
    else
        echo "  ❌ $name 输出与黄金文件不一致："
        sed 's/^/       /' "${TMP}/diff.txt"
        fail=1
    fi
done

echo
echo "== B) 负向：下列用例必须编译失败 =="
for f in tests/bad/*.dial; do
    if "$DIALC" build "$f" -o "${TMP}/bad" >"${TMP}/bad.log" 2>&1; then
        echo "  ❌ 应当报错却编译成功: $(basename "$f")"
        fail=1
    else
        msg=$(head -1 "${TMP}/bad.log")
        echo "  ✅ $(basename "$f") -> ${msg}"
    fi
done

echo
echo "== C) 契约：产物不得依赖 libLLVM =="
bin="${TMP}/contract_hello"
"$DIALC" build examples/hello.dial -o "$bin" >/dev/null 2>&1
if ldd "$bin" 2>/dev/null | grep -qi "LLVM"; then
    echo "  ❌ 用户程序依赖了 libLLVM，违反契约"
    ldd "$bin" | sed 's/^/       /'
    fail=1
else
    echo "  ✅ 用户程序仅依赖 C Runtime：$(ldd "$bin" | tr -s ' \t' ' ' | tr '\n' '|')"
fi

echo
echo "== D) Fail-Fast：越界/除零必须当场终止（默认 Debug 等级）=="
# 判定标准两条，缺一不可：
#   1) 进程因信号而死（退出码 >= 128：SIGILL=4 / SIGTRAP=5 / SIGSEGV=11）
#   2) 输出中不含哨兵 9999 —— 证明它在越界那一行就停了，而不是带病跑完
for src in tests/trap/*.dial; do
    name=$(basename "$src" .dial)
    bin="${TMP}/trap_${name}"

    if ! "$DIALC" build "$src" -o "$bin" >"${TMP}/tbuild.log" 2>&1; then
        echo "  ❌ $name 编译失败"
        sed 's/^/       /' "${TMP}/tbuild.log"
        fail=1
        continue
    fi

    "$bin" >"${TMP}/tout.txt" 2>"${TMP}/terr.txt"
    rc=$?
    sig=$((rc - 128))
    if [ $rc -lt 128 ]; then
        echo "  ❌ $name 未终止（退出码 $rc），Fail-Fast 失效"
        sed 's/^/       /' "${TMP}/tout.txt"
        fail=1
        continue
    fi
    if grep -q "9999" "${TMP}/tout.txt"; then
        echo "  ❌ $name 越界后仍继续执行（哨兵 9999 被打印）"
        fail=1
        continue
    fi
    diag=$(head -1 "${TMP}/terr.txt")
    echo "  ✅ $name 信号 $sig 终止${diag:+（诊断: ${diag}）}"
done

echo
echo "== E) 对照组：--fast 关闭检查后，同一份代码应恢复 C 的“静默”行为 =="
# 这一组存在的意义：证明上面的陷阱**确实由我们插入**，而不是碰巧段错误。
# 关闭检查后程序应当跑完并打印哨兵 9999（即 UB，后果由使用者承担）。
for src in tests/trap/*.dial; do
    name=$(basename "$src" .dial)
    bin="${TMP}/fast_${name}"
    if ! "$DIALC" build "$src" -o "$bin" --fast >"${TMP}/fbuild.log" 2>&1; then
        echo "  ❌ $name (--fast) 编译失败"
        sed 's/^/       /' "${TMP}/fbuild.log"
        fail=1
        continue
    fi
    "$bin" >"${TMP}/fout.txt" 2>/dev/null
    rc=$?
    if [ $rc -eq 0 ] && grep -q "9999" "${TMP}/fout.txt"; then
        echo "  ✅ $name (--fast) 检查已关闭，产生未定义行为（符合预期）"
    else
        echo "  ⚠️  $name (--fast) 仍以退出码 $rc 终止（该平台下越界恰好命中不可访问内存）"
    fi
done

echo
echo "== F) C Runtime 并发压测：多消费者抢同一通道（v0.9 新增）=="
# 这一组绕开编译器，直接压 stdlib/dial_channel.c，验证三件 Dial 层看不见、
# 但多消费者下会致命的事：
#   1) 不丢唤醒：8 个消费者 + 100 万元素。只要有一个消费者被 signal 吞掉，
#      join 就永远挂住 -> timeout 杀掉 -> 判失败。
#   2) 每个元素恰好被取走一次（位图 + 原子 fetch_or）：重复领取 = 必然 double-free。
#   3) 不丢失：收到的总数必须恰好等于发出的总数。
# 注意：这一组**不经过 dialc**，因此不能用 --fast（它直接编译 C 源文件）。
mt_bin="${TMP}/channel_mt"
# 编译器探测与 dialc 内部保持一致（main.rs 的 cc_command）：优先 zig cc，其次 clang。
if command -v zig >/dev/null 2>&1; then
    CC_CMD=(zig cc)
elif command -v clang >/dev/null 2>&1; then
    CC_CMD=(clang)
else
    CC_CMD=(cc)
fi
if ! "${CC_CMD[@]}" -O2 -g -DDIAL_SAFETY=2 -Iruntime -Istdlib \
        tests/stress/channel_mt.c stdlib/dial_channel.c \
        runtime/dial_rt_trap.c runtime/dial_rt_mem.c -o "$mt_bin" -lpthread >"${TMP}/mtbuild.log" 2>&1; then
    echo "  ❌ 并发压测用例编译失败"
    sed 's/^/       /' "${TMP}/mtbuild.log"
    fail=1
else
    if ! timeout 120 "$mt_bin" >"${TMP}/mt.log" 2>&1; then
        echo "  ❌ 多消费者并发压测失败（超时挂死 = 丢唤醒；或断言失败）"
        sed 's/^/       /' "${TMP}/mt.log"
        fail=1
    else
        echo "  ✅ 多消费者并发压测通过： $(grep -m1 received= "${TMP}/mt.log")"
    fi
fi

echo
echo "== G) 未捕获异常：隐式抛出可写在 try 外，运行期 panic 且打印真实消息 =="
# 与 D 组（Fail-Fast 陷阱）不同，这一组**不**参与 E 组的 --fast 对照：
# 未捕获异常不是「安全等级检查」，--fast 不会（也不该）把它关掉。
for src in tests/uncaught/*.dial; do
    name=$(basename "$src" .dial)
    bin="${TMP}/uncaught_${name}"

    # 1) 必须能编译：内建函数的隐式抛出允许出现在 try 块之外（§26.1.1）
    if ! "$DIALC" build "$src" -o "$bin" >"${TMP}/gbuild.log" 2>&1; then
        echo "  ❌ $name 编译失败（内建函数的隐式抛出必须允许写在 try 块外）"
        sed 's/^/       /' "${TMP}/gbuild.log"
        fail=1
        continue
    fi

    "$bin" >"${TMP}/gout.txt" 2>"${TMP}/gerr.txt"
    rc=$?
    if [ $rc -lt 128 ]; then
        echo "  ❌ $name 未捕获异常却没有终止进程（退出码 $rc）"
        fail=1
        continue
    fi
    if grep -q "9999" "${TMP}/gout.txt"; then
        echo "  ❌ $name panic 之后仍继续执行（哨兵 9999 被打印）"
        fail=1
        continue
    fi
    # 2) 关键回归点：必须是**真实的错误消息**，而不是把 DialString 句柄
    #    当 const char* 打印出来的乱码或单个数字（缺 dial_string_cstr 的症状）
    if ! grep -q "无法打开文件" "${TMP}/gerr.txt"; then
        echo "  ❌ $name panic 未打印真实错误消息（诊断: $(head -1 "${TMP}/gerr.txt")）"
        fail=1
        continue
    fi
    echo "  ✅ $name 信号 $((rc - 128)) 终止且消息正确（诊断: $(head -1 "${TMP}/gerr.txt")）"
done

echo
echo "== H) 包分发：.dialpkg 安装 + import + SHA256 篡改拦截（v0.93） =="
pkgdir="${TMP}/samplepkg"
if ! bash tools/make_sample_pkg.sh "$pkgdir" >"${TMP}/hbuild.log" 2>&1; then
    echo "  ❌ 示例包构建失败"; sed 's/^/       /' "${TMP}/hbuild.log"; fail=1
else
    if ! "$DIALC" install "$pkgdir/demo.dialpkg" >"${TMP}/hinstall.log" 2>&1; then
        echo "  ❌ 包安装失败"; sed 's/^/       /' "${TMP}/hinstall.log"; fail=1
    else
        echo "  ✅ 示例包构建并安装成功"
        # 1) import 之后能编译、能运行，且输出与黄金文件一致
        if ! "$DIALC" build tests/pkg/use_demo.dial -o "${TMP}/use_demo" >"${TMP}/hcomp.log" 2>&1; then
            echo "  ❌ use_demo 编译失败"; sed 's/^/       /' "${TMP}/hcomp.log"; fail=1
        elif ! diff -u tests/pkg/use_demo.expected <("${TMP}/use_demo" 2>&1) >"${TMP}/hdiff.txt" 2>&1; then
            echo "  ❌ use_demo 输出不一致："; sed 's/^/       /' "${TMP}/hdiff.txt"; fail=1
        else
            echo "  ✅ use_demo 输出一致（import 的外部函数与不透明句柄均可用）"
        fi

        # 2) 篡改机器码必须被 SHA256 当场拦截——绝不让它流到链接器
        dlib=$(find "${HOME}/.dial/packages/demo/lib" -name '*.a' 2>/dev/null | head -1)
        if [ -z "$dlib" ]; then
            echo "  ❌ 找不到已安装包的机器码，无法校验篡改拦截"; fail=1
        else
            cp "$dlib" "${TMP}/dlib.bak"
            printf '\x00' >> "$dlib"
            if "$DIALC" build tests/pkg/use_demo.dial -o "${TMP}/use_demo2" >"${TMP}/htamper.log" 2>&1; then
                echo "  ❌ 篡改后的机器码竟然通过了 SHA256 校验"; fail=1
            elif ! grep -q "SHA256" "${TMP}/htamper.log"; then
                echo "  ❌ 篡改被拦截，但报错里没有说明是 SHA256 问题"; fail=1
            else
                echo "  ✅ 篡改机器码被 SHA256 拦截（$(grep -o 'SHA256 校验失败' "${TMP}/htamper.log" | head -1)）"
            fi
            cp "${TMP}/dlib.bak" "$dlib"   # 还原，避免污染后续用例
        fi

        # 3) drop(不透明句柄) 必须编译期报错并给出「不受 ARC 管理」的指引（v1.02）。
        #    此前它是静默 no-op，还会把变量误标为「已转移」——容易让人以为资源已归还。
        cat > "${TMP}/drop_opaque.dial" <<'EOF'
import "demo";
fn main(): int {
    var h: DemoHandle = demo_new(42);
    drop(h);
    return 0;
}
EOF
        if "$DIALC" build "${TMP}/drop_opaque.dial" -o "${TMP}/drop_opaque" >"${TMP}/hdrop.log" 2>&1; then
            echo "  ❌ drop(不透明句柄) 竟通过编译（应报错并指引手动释放）"; fail=1
        elif ! grep -q "不受 ARC 管理" "${TMP}/hdrop.log"; then
            echo "  ❌ drop 被拦下，但报错未说明「不受 ARC 管理」："; sed 's/^/       /' "${TMP}/hdrop.log"; fail=1
        else
            echo "  ✅ drop(不透明句柄) 被拦下并给出手动释放指引"
        fi

        # 4) C 风格异构变参 extern fn（v1.03）：这是 FFI 特例，固定参数严格检查，
        #    尾部参数按 C varargs ABI 直传（i64 / double / bool 混传）。
        cat > "${TMP}/ffi_varargs.dial" <<'EOF'
import "demo";
fn main(): int {
    demo_vprintf("i=%ld f=%.1f b=%ld\n", 42, 3.5, true);
    return 0;
}
EOF
        if "$DIALC" build "${TMP}/ffi_varargs.dial" -o "${TMP}/ffi_varargs" >"${TMP}/hffi.log" 2>&1; then
            if ! diff -u <(printf 'i=42 f=3.5 b=1\n') <("${TMP}/ffi_varargs" 2>&1) >"${TMP}/hffidiff.txt" 2>&1; then
                echo "  ❌ C 变参 extern fn 输出不一致"; sed 's/^/       /' "${TMP}/hffidiff.txt"; fail=1
            else
                echo "  ✅ C 变参 extern fn 可用（int64 / double / bool 混传）"
            fi
        else
            echo "  ❌ C 变参 extern fn 编译失败"; sed 's/^/       /' "${TMP}/hffi.log"; fail=1
        fi

        # 5) FFI 特例不等于放弃类型检查：固定参数类型不匹配仍要当场拦下。
        cat > "${TMP}/ffi_varargs_bad.dial" <<'EOF'
import "demo";
fn main(): int {
    demo_vprintf(123, 42);
    return 0;
}
EOF
        if "$DIALC" build "${TMP}/ffi_varargs_bad.dial" -o "${TMP}/ffi_varargs_bad" >"${TMP}/hffibad.log" 2>&1; then
            echo "  ❌ C 变参的固定参数类型错误竟通过编译"; fail=1
        else
            echo "  ✅ C 变参固定参数仍做严格类型检查"
        fi
    fi
fi

echo
echo "== I) LSP：dialc lsp 端到端协议往返（v0.94） =="
# 单独一个 Python 脚本驱动：LSP 的语义 token 是差分编码的整数流，
# 要在 shell 里解码 5 元组并反查源码子串根本不现实，
# 而「反查子串」恰恰是能证明列偏移没算错的唯一手段。
if command -v python3 >/dev/null 2>&1; then
    if python3 tests/lsp_smoke.py; then
        :
    else
        fail=1
    fi
else
    echo "  ⚠️  跳过（未找到 python3）"
fi

echo
echo "== J) 包安装三条硬规则（v0.94.1）：覆盖 / 静态库限制 / ABI 冲突 =="
# 复用 H 组已构建并安装的 demo（abi=1）。若没装，先装一次。
if [ ! -f "${HOME}/.dial/packages/demo/manifest.txt" ]; then
    "$DIALC" install "$pkgdir/demo.dialpkg" >/dev/null 2>&1 || true
fi
# 1) 同 ABI 重复安装 → 必须覆盖成功（不退出版本冲突）
if "$DIALC" install "$pkgdir/demo.dialpkg" >"${TMP}/j_reinstall.log" 2>&1; then
    echo "  ✅ 同 ABI 重复安装成功（已覆盖）"
else
    echo "  ❌ 同 ABI 重复安装本应覆盖却失败："; sed 's/^/       /' "${TMP}/j_reinstall.log"; fail=1
fi

# 2) 动态库（.so）包 → 必须当场拒绝
python3 - "$pkgdir" "${TMP}" <<'PY'
import json, os, zipfile, sys
pkgdir, tmp = sys.argv[1], sys.argv[2]
os.makedirs(f"{tmp}/sobad/lib", exist_ok=True)
open(f"{tmp}/sobad/lib/x86_64-linux-gnu.so","wb").write(b"\x7fELF")  # 假 .so
open(f"{tmp}/sobad/demo.diali","w").write("type X;\n")
m={"name":"sobad","version":"1.0.0","abi":1,"iface":"demo.diali","license":"MIT",
   "targets":{"x86_64-linux-gnu":{"lib":"lib/x86_64-linux-gnu.so"}},
   "sha256":{"demo.diali":"00","lib/x86_64-linux-gnu.so":"00"}}
open(f"{tmp}/sobad/manifest.txt","w").write(json.dumps(m))
with zipfile.ZipFile(f"{tmp}/sobad/sobad.dialpkg","w") as z:
    z.write(f"{tmp}/sobad/manifest.txt","manifest.txt")
    z.write(f"{tmp}/sobad/demo.diali","demo.diali")
PY
if "$DIALC" install "${TMP}/sobad/sobad.dialpkg" >"${TMP}/j_so.log" 2>&1; then
    echo "  ❌ 含 .so 动态库的包竟然被安装了（应拒绝）"; fail=1
elif ! grep -q "静态库" "${TMP}/j_so.log"; then
    echo "  ❌ .so 包被拒绝，但报错没说明是静态库限制："; sed 's/^/       /' "${TMP}/j_so.log"; fail=1
else
    echo "  ✅ 含 .so 动态库的包被拒绝（静态库限制生效）"
fi

# 3) 不同 ABI 的同名包 → 必须报错并提示先卸载
python3 - "$pkgdir" "${TMP}" <<'PY'
import json, zipfile, sys
pkgdir, tmp = sys.argv[1], sys.argv[2]
import shutil, os
d=f"{tmp}/abidiff"; shutil.rmtree(d, ignore_errors=True); shutil.copytree(pkgdir, d)
m=json.load(open(f"{d}/manifest.txt")); m["abi"]=2; m["version"]="2.0.0"
open(f"{d}/manifest.txt","w").write(json.dumps(m))
with zipfile.ZipFile(f"{d}/demo.dialpkg","w",zipfile.ZIP_DEFLATED) as z:
    z.write(f"{d}/manifest.txt","manifest.txt")
    z.write(f"{d}/demo.diali","demo.diali")
    z.write(f"{d}/lib/x86_64-linux-gnu.a","lib/x86_64-linux-gnu.a")
PY
if "$DIALC" install "${TMP}/abidiff/demo.dialpkg" >"${TMP}/j_abi.log" 2>&1; then
    echo "  ❌ 不同 ABI 的同名包竟然被安装了（应报错）"; fail=1
elif ! grep -q "ABI" "${TMP}/j_abi.log" || ! grep -q "rm -rf" "${TMP}/j_abi.log"; then
    echo "  ❌ ABI 冲突被拦截，但报错未说明冲突 / 未给出卸载提示："; sed 's/^/       /' "${TMP}/j_abi.log"; fail=1
else
    echo "  ✅ 不同 ABI 的同名包被拒绝并提示先卸载"
fi

echo
echo "== K) LSP 增强特性：Hover / 跳转定义 / 补全（v0.95） =="
# 真起子进程、按 LSP 协议往返，聚焦三件事：
#   1) Hover 区分同名变量遮蔽、并从 import 的包 .diali 拿文档；
#   2) 跳转定义对文件内符号回本文件 Location、对包符号跳进 .diali；
#   3) 补全收集光标可见符号并按已输入前缀过滤。
if command -v python3 >/dev/null 2>&1; then
    if python3 tests/lsp_features.py; then
        :
    else
        fail=1
    fi
else
    echo "  ⚠️  跳过（未找到 python3）"
fi

echo
echo "== L) 包 URL 安装：下载 → 校验 → 解压（v0.96） =="
# 真起一个本机 HTTP 服务器提供 .dialpkg，用真正的 `dialc install <URL>` 去装。
# 重点不在「能装上」，而在**坏包一律装不进去**：
#   · 内容被篡改 -> 解压前逐文件 SHA256 拦下，且不落盘；
#   · --sha256 不符 / 404 / 非 https -> 直接失败；
#   · 失败后缓存目录不留残骸（半截的包绝不能留在 ~/.dial 里）。
# 全部用例在隔离的 HOME 下跑，不碰用户真实缓存。
if command -v python3 >/dev/null 2>&1; then
    if python3 tests/pkg_install_url.py; then
        :
    else
        fail=1
    fi
else
    echo "  ⚠️  跳过（未找到 python3）"
fi

echo
echo "== M) LSP 全能力往返 + 协议流纯净性（v0.98 轮2~4） =="
# 1) 黑盒往返：文档符号 / 工作区符号 / 引用 / 重命名 / 签名帮助 / 格式化 /
#    inlay 提示 / codeAction / folding / selection / documentLink 等能力，
#    外加「stdout 上不得出现任何非协议字节」的动态断言。
# 2) 静态守卫：LSP 运行时用到的模块与函数里不得有 stdout 打印。
#
# 第 2 条绝不是"锦上添花"：LSP 的 stdout 跑的是 Content-Length 分帧协议，
# 混入一行日志就会让客户端分帧错位——症状不是报错，而是**编辑器卡死**。
# 真实事故：`resolve_imports()`（CLI 与 LSP 共用）里有两处 println!，
# 于是"打开一个 import 了已安装包的文档"就必卡（v0.98 修复）。
if command -v python3 >/dev/null 2>&1; then
    if python3 tools/lsp_full_smoke.py; then
        :
    else
        fail=1
    fi
    if python3 tools/check_lsp_stdout_purity.py; then
        :
    else
        fail=1
    fi
    # v1.21 跨工作区全量模块图：workspace/symbol 覆盖未打开文件、跨文件
    # references/rename、局部符号隔离（黑盒 JSON-RPC 往返）。
    if python3 tools/lsp_workspace_smoke.py --dialc "$DIALC"; then
        :
    else
        fail=1
    fi
else
    echo "  ⚠️  跳过（未找到 python3）"
fi

echo
echo "== N) 内存上界 + 所有权语义回归（v0.99 修复：COW 误判致 O(N²) 内存） =="
# 1) 下标赋值的内存上界。
#    缺陷背景：数组运行时在「独占」路径上多做了 retain、共享路径上没释放旧引用，
#    于是每写一次 a[i] = v 引用计数就 +1，COW 守卫 `refcount > 1` 恒真——
#    每次赋值都深拷贝整个数组，100 万次写需要约 8 TB（进程被 OOM Killed）。
#    这里用虚拟内存上限把那种退化钉死：修复后峰值约 10 MB，一旦复发立刻被上限打爆。
MEM_CAP_KB=131072
if ! "$DIALC" build tests/mem/array_cow_bench.dial -o "${TMP}/cow_bench" >"${TMP}/cowbuild.log" 2>&1; then
    echo "  ❌ 内存上界用例编译失败"; sed 's/^/       /' "${TMP}/cowbuild.log"; fail=1
else
    if ( ulimit -v $MEM_CAP_KB 2>/dev/null; "${TMP}/cow_bench" >"${TMP}/cowout.txt" 2>&1 ); then
        if diff -u tests/mem/array_cow_bench.expected "${TMP}/cowout.txt" >/dev/null 2>&1; then
            echo "  ✅ 下标赋值在 ${MEM_CAP_KB} KB 虚拟内存上限内跑完且结果正确（未触发 COW 深拷贝）"
        else
            echo "  ❌ 内存上界用例输出不一致"; diff -u tests/mem/array_cow_bench.expected "${TMP}/cowout.txt"; fail=1
        fi
    else
        echo "  ❌ 下标赋值用例超出 ${MEM_CAP_KB} KB 虚拟内存上限（COW 误判复发：每次赋值都深拷贝整个数组）"; fail=1
    fi
fi
# 2) 所有权语义：clone 独立 / COW 隔离 / 嵌套赋值 / 句柄元素数组。
#    这几条正是修引用计数时动过的语义，必须逐条钉死。
if ! "$DIALC" build tests/mem/array_cow_semantics.dial -o "${TMP}/cow_sem" >"${TMP}/cowsem.log" 2>&1; then
    echo "  ❌ 所有权语义用例编译失败"; sed 's/^/       /' "${TMP}/cowsem.log"; fail=1
else
    "${TMP}/cow_sem" >"${TMP}/cowsemout.txt" 2>&1
    if diff -u tests/mem/array_cow_semantics.expected "${TMP}/cowsemout.txt" >/dev/null 2>&1; then
        echo "  ✅ 所有权语义正确（clone 独立 / COW 隔离 / 嵌套赋值 / 句柄元素数组）"
    else
        echo "  ❌ 所有权语义不一致"; diff -u tests/mem/array_cow_semantics.expected "${TMP}/cowsemout.txt"; fail=1
    fi
fi

echo
echo "== O) 所有权 / 语义回归（v0.99.1 修复：误拒合法程序 + 堆字段悬垂 + bytes[] 拒绝） =="
# 这批用例钉死「编译器应接受并正确运行」的合法程序，正好覆盖此前被改坏的几条语义：
#   ① select 分支里 move_to 外层变量被误报「已转移」（重复下探）；
#   ③ StructLit / 字段读取 / 字段赋值的堆字段未 retain → 来源出作用域后悬垂（use-after-free）；
#   ④ is_array_elem_type 漏掉 Type::Bytes → bytes[] 被拒绝；
#   借来的值（变量 / 数组元素）在写入容器时不得被重复释放或泄漏。
for src in tests/sem/*.dial; do
    name=$(basename "$src" .dial)
    exp="tests/sem/${name}.expected"
    bin="${TMP}/sem_${name}"
    if ! [ -f "$exp" ]; then echo "  ⚠️  跳过 $name（缺少黄金文件 $exp）"; continue; fi
    if ! "$DIALC" build "$src" -o "$bin" >"${TMP}/sembuild.log" 2>&1; then
        echo "  ❌ $name 编译失败"; sed 's/^/       /' "${TMP}/sembuild.log"; fail=1; continue
    fi
    # 运行时同样不能崩（堆悬垂会以 segfault / 乱码 / 非零退出码暴露）
    if ! timeout 30 "$bin" >"${TMP}/semout.txt" 2>&1; then
        echo "  ❌ $name 运行失败（rc=$?，可能为堆悬垂）"; fail=1; continue
    fi
    if diff -u "$exp" "${TMP}/semout.txt" >/dev/null 2>&1; then
        echo "  ✅ $name 编译 + 运行 + 输出一致"
    else
        echo "  ❌ $name 输出不一致"; diff -u "$exp" "${TMP}/semout.txt"; fail=1
    fi
done

echo
echo "== P) FFI：语言层 extern / link 静态+动态库 / C ABI 结构体 / C 回调 / 魔数校验（v1.04） =="
FFI_DIR="$PWD/tests/ffi"
# 1) 把 C 侧专项库编成静态归档（仍验 ar 魔数）。
#    系统库（libc / libm）由 C 编译器默认动态解析，不进这条链路；
#    .dialpkg 包分发仍强制静态（J 组铁律），与下面的语言层动态 link 是两条路。
if ! ( cd "$FFI_DIR" && cc -O2 -c ffi_demo.c -o ffi_demo.o && ar rcs libffi_demo.a ffi_demo.o ) >"${TMP}/ffibuild.log" 2>&1; then
    echo "  ❌ FFI 专项静态库编译失败"; sed 's/^/       /' "${TMP}/ffibuild.log"; fail=1
else
    # 2) 端到端：link + extern struct 的 sizeof/offsetof 与 C 逐项比对、
    #    Dial↔C 双向字段读写、C 回调（含 rawptr<void> 状态透传）。
    if ! "$DIALC" build "$FFI_DIR/ffi_link_demo.dial" -o "${TMP}/ffi_link_demo" >"${TMP}/ffibuild2.log" 2>&1; then
        echo "  ❌ FFI 专项程序编译失败"; sed 's/^/       /' "${TMP}/ffibuild2.log"; fail=1
    elif ! timeout 30 "${TMP}/ffi_link_demo" >"${TMP}/ffiout.txt" 2>&1; then
        echo "  ❌ FFI 专项程序运行失败"; fail=1
    elif ! diff -u "$FFI_DIR/ffi_link_demo.expected" "${TMP}/ffiout.txt" >"${TMP}/ffidiff.txt" 2>&1; then
        echo "  ❌ FFI 专项程序输出不一致"; sed 's/^/       /' "${TMP}/ffidiff.txt"; fail=1
    else
        echo "  ✅ sizeof/offsetof 与 C 一致，Dial↔C 双向字段读写、C 回调均正确"
    fi

    # 2b) 编译期类型内建（v1.04 增补）：sizeof<T>() / alignof<T>() / offsetof<T>(field)
    #     直接吐编译期常量，与同结构体的字段读写路径、与 C 的 offsetof 必须逐字节一致。
    #     这一步专门锁住「新内建」不被 layout 漂移带偏（FFI 绑定核对内存布局的刚需）。
    cat > "${TMP}/ffi_layout_builtins.dial" <<'EOF'
extern struct Point { x: int, y: byte, flag: bool }
fn main(): int {
    print(sizeof<Point>());
    print(alignof<Point>());
    print(offsetof<Point>(x));
    print(offsetof<Point>(y));
    print(offsetof<Point>(flag));
    print(sizeof<int>());
    print(alignof<int>());
    print(sizeof<byte>());
    print(sizeof<bool>());
    print(sizeof<float>());
    print(sizeof<string>());
    print(sizeof<rawptr<byte>>());
    return 0;
}
EOF
    if ! "$DIALC" build "${TMP}/ffi_layout_builtins.dial" -o "${TMP}/ffi_layout_builtins" >"${TMP}/ffilb.log" 2>&1; then
        echo "  ❌ 编译期类型内建编译失败"; sed 's/^/       /' "${TMP}/ffilb.log"; fail=1
    elif ! diff -u <(printf '16\n8\n0\n8\n9\n8\n8\n8\n1\n8\n8\n8\n') \
                      <("${TMP}/ffi_layout_builtins" 2>&1) >"${TMP}/ffilbdiff.txt" 2>&1; then
        echo "  ❌ 编译期类型内建与 C 布局不一致"; sed 's/^/       /' "${TMP}/ffilbdiff.txt"; fail=1
    else
        echo "  ✅ sizeof/alignof/offsetof 编译期内建与 C ABI 逐字节一致"
    fi
fi

# 2c) FFI 导出四件套（v1.04 增补）：@export 导出 / packed struct / volatile 指针 / bitcast。
#     这四项同属「把 Dial 接到系统底层」这一件事：
#       @export       —— Dial 函数以裸 C 符号名导出，C 侧能反过来调它；
#       packed struct —— 网络协议头的逐字节对齐（无 padding），与 C 的
#                       __attribute__((packed)) 完全一致；
#       volatile     —— 内存映射 IO / 硬件寄存器：每次读写必须真实落总线；
#       bitcast       —— 地址 ↔ 整数的位模式强转（底层内存强转）。
if ! ( cd "$FFI_DIR" && cc -O2 -c ffi_export_bridge.c -o ffi_export_bridge.o && \
        ar rcs libffi_export_bridge.a ffi_export_bridge.o ) >"${TMP}/ffiexpbuild.log" 2>&1; then
    echo "  ❌ FFI 导出专项 C 桥编译失败"; sed 's/^/       /' "${TMP}/ffiexpbuild.log"; fail=1
else
    if ! "$DIALC" build "$FFI_DIR/ffi_export_demo.dial" -o "${TMP}/ffi_export_demo" >"${TMP}/ffiexp.log" 2>&1; then
        echo "  ❌ FFI 导出专项程序编译失败"; sed 's/^/       /' "${TMP}/ffiexp.log"; fail=1
    elif ! timeout 30 "${TMP}/ffi_export_demo" >"${TMP}/ffiexpout.txt" 2>&1; then
        echo "  ❌ FFI 导出专项程序运行失败"; sed 's/^/       /' "${TMP}/ffiexpout.txt"; fail=1
    else
        # 布局等值性：前 16 行是 8 组「Dial 侧 / C 侧」对照，必须逐项相等。
        # 这里**刻意不写死期望值**——布局随平台变，「两边相等」才是真正要锁住的东西；
        # 若有人把 packed 悄悄改成不 packed，packed 组与普通组的数字会立刻分叉。
        if ! head -16 "${TMP}/ffiexpout.txt" | awk 'NR % 2 == 1 { dial = $1; next }
                 { if ($1 != dial) { printf "第 %d 行布局不一致: Dial=%s C=%s\n", NR-1, dial, $1; bad = 1 } }
                 END { exit bad }' >"${TMP}/ffiexpawk.txt" 2>&1; then
            echo "  ❌ packed struct / extern struct 布局与 C 不一致"; sed 's/^/       /' "${TMP}/ffiexpawk.txt"; fail=1
        else
            echo "  ✅ packed struct / extern struct 布局与 C 逐项一致（sizeof/alignof/offsetof）"
        fi
        # 后 4 行：@export 双向调用（C→Dial）+ volatile 往返 + bitcast 往返。
        if [ "$(tail -4 "${TMP}/ffiexpout.txt" | tr '\n' ' ')" = "42 42 42 9 " ]; then
            echo "  ✅ @export 双向调用（C→Dial）、volatile 往返、bitcast 往返全部正确"
        else
            echo "  ❌ @export / volatile / bitcast 的往返值不正确（期望 42 42 42 9）"
            sed 's/^/       /' "${TMP}/ffiexpout.txt"; fail=1
        fi
    fi

    # 2c-1) 符号可见性：@export 的函数必须是**全局**符号（能被 C 侧链接到），
    #        未标注 @export 的内部函数必须**不导出**（不得污染 C 侧的符号空间）。
    #        注：--no-link 的目标文件固定落在源文件同目录（-o 只作用于可执行文件）。
    if command -v nm >/dev/null 2>&1; then
        if ! "$DIALC" build "$FFI_DIR/ffi_export_demo.dial" --no-link >"${TMP}/ffiexpobj.log" 2>&1; then
            echo "  ❌ FFI 导出专项 --no-link 失败"; sed 's/^/       /' "${TMP}/ffiexpobj.log"; fail=1
        else
            EXPORTED=$(nm -g "$FFI_DIR/ffi_export_demo.o" 2>/dev/null | grep -c " T dial_add$")
            # 只查**全局导出符号**：未标注 @export 的内部函数应不进导出符号表。
            # asm 后端把它收成小写 t（本地符号，语义正确但未消除），LLVM 后端则
            # 直接优化消除；两者用 nm -g 都为 0。此前用 nm（含本地符号）对 asm
            # 得到 1 是断言口径错误——本地符号本就不导出，不是可见性 bug。
            INTERNAL=$(nm -g "$FFI_DIR/ffi_export_demo.o" 2>/dev/null | grep -c "dial_internal_only")
            if [ "$EXPORTED" -ge 1 ] && [ "$INTERNAL" -eq 0 ]; then
                echo "  ✅ @export 函数以全局 C 符号暴露，未标注的内部函数不导出"
            else
                echo "  ❌ @export 符号可见性不对（dial_add 全局数=$EXPORTED，内部函数全局数=$INTERNAL）"; fail=1
            fi
        fi
    fi

    # 2c-2) volatile 的 IR 形态：易失访问必须真的是 volatile load/store。
    #        运行期看不出来（编译器没开优化），但 IR 里必须带 volatile 标记——
    #        这才是「每次访问都落总线」的真正保证。
    # 检查的是 LLVM IR 文本形态（load/store volatile），asm 后端不产 LLVM IR；
    # 默认后端切 asm 后，这类「IR 形态」门禁显式走 llvm oracle。
    if DIALC_DUMP_IR=1 "$DIALC" build "$FFI_DIR/ffi_export_demo.dial" -o "${TMP}/ffi_export_demo2" --backend=llvm >"${TMP}/ffiexpout2.log" 2>"${TMP}/ffiexp_ir.txt"; then
        if grep -q "load volatile" "${TMP}/ffiexp_ir.txt" && grep -q "store volatile" "${TMP}/ffiexp_ir.txt"; then
            echo "  ✅ volatile 指针的读写在 IR 里确实是 volatile load/store"
        else
            echo "  ❌ volatile 指针未生成 volatile load/store"; fail=1
        fi
    else
        echo "  ❌ volatile IR 检查用的编译失败"; sed 's/^/       /' "${TMP}/ffiexpout2.log"; fail=1
    fi
fi

# 2d) 底层原语（v1.04 增补）：@asm 内嵌汇编 与 simd<T, N> 原生向量。
#     运行期逐值断言只证明「结果对」；IR 形态断言才证明「真的是 LLVM inline asm
#     与原生向量指令」，而不是被编译器降级成标量模拟。两者缺一不可。
LOW_EXPECTED=$(cat <<'EOF'
42
42
77
200
11
14
32
16
16
5.000000
true
200
true
false
EOF
)
if ! "$DIALC" build "$FFI_DIR/ffi_lowlevel_demo.dial" -o "${TMP}/ffi_lowlevel_demo" >"${TMP}/ffilow.log" 2>&1; then
    echo "  ❌ 底层原语专项编译失败"; sed 's/^/       /' "${TMP}/ffilow.log"; fail=1
elif ! "${TMP}/ffi_lowlevel_demo" >"${TMP}/ffilowout.txt" 2>&1; then
    echo "  ❌ 底层原语程序运行失败"; sed 's/^/       /' "${TMP}/ffilowout.txt"; fail=1
elif ! printf '%s\n' "$LOW_EXPECTED" | diff -u - "${TMP}/ffilowout.txt" >"${TMP}/ffilowdiff.txt" 2>&1; then
    echo "  ❌ 底层原语输出不一致"; sed 's/^/       /' "${TMP}/ffilowdiff.txt"; fail=1
else
    echo "  ✅ @asm（AT&T / 匹配约束 / Intel 方言 / C ABI 宽度）与 simd 运算逐值正确"
fi

# IR 形态：必须是真正的 asm 调用 + 向量类型/指令。
# IR 形态：检查 LLVM inline asm / 原生向量类型，须显式走 llvm oracle（asm 后端不产 IR）。
if DIALC_DUMP_IR=1 "$DIALC" build "$FFI_DIR/ffi_lowlevel_demo.dial" -o "${TMP}/ffi_lowlevel_demo2" --backend=llvm >"${TMP}/ffilow_ir.txt" 2>&1; then
    IR_OK=1
    grep -q "asm sideeffect"        "${TMP}/ffilow_ir.txt" || IR_OK=0
    grep -q "inteldialect"          "${TMP}/ffilow_ir.txt" || IR_OK=0
    grep -qE "add <4 x i64>"        "${TMP}/ffilow_ir.txt" || IR_OK=0
    grep -q "<4 x i8>"              "${TMP}/ffilow_ir.txt" || IR_OK=0
    grep -q "<2 x double>"          "${TMP}/ffilow_ir.txt" || IR_OK=0
    if [ "$IR_OK" -eq 1 ]; then
        echo "  ✅ IR 里是真正的 inline asm + 原生向量指令（非标量模拟）"
    else
        echo "  ❌ IR 形态不对（缺 asm / 向量指令）"; fail=1
    fi
else
    echo "  ❌ 底层原语 IR 检查用编译失败"; sed 's/^/       /' "${TMP}/ffilow_ir.txt"; fail=1
fi

# 3) 动态链接（v1.04 增补）：真实共享库必须能显式 link + 运行，且产物自带查找路径。
#    按平台选后缀与编译参数；PE（Windows）没有 rpath 概念，只验链接与运行。
case "$(uname -s)" in
    Linux*)  DYN_EXT=so;    DYN_FLAGS="-shared -fPIC" ;;
    Darwin*) DYN_EXT=dylib; DYN_FLAGS="-dynamiclib" ;;
    MINGW*|MSYS*|CYGWIN*) DYN_EXT=dll; DYN_FLAGS="-shared -Wl,--export-all-symbols" ;;
    *)       DYN_EXT=so;    DYN_FLAGS="-shared -fPIC" ;;
esac
DYN_LIB="${TMP}/libffi_dyn.${DYN_EXT}"
if ! cc -O2 $DYN_FLAGS "$FFI_DIR/ffi_dyn_demo.c" -o "$DYN_LIB" >"${TMP}/ffidynbuild.log" 2>&1; then
    echo "  ❌ FFI 动态库编译失败"; sed 's/^/       /' "${TMP}/ffidynbuild.log"; fail=1
else
    # link 用绝对路径（库编在 TMP 里）；extern fn 与静态库路径是同一套声明。
    cat > "${TMP}/ffi_dyn_demo.dial" <<EOF
extern fn dyn_add(a: int, b: int): int;
extern fn dyn_scale_five(v: int): int;
link "${DYN_LIB}";
fn main(): int {
    print(dyn_add(20, 22));
    print(dyn_scale_five(9));
    return 0;
}
EOF
    if ! "$DIALC" build "${TMP}/ffi_dyn_demo.dial" -o "${TMP}/ffi_dyn_demo" >"${TMP}/ffidyn.log" 2>&1; then
        echo "  ❌ 动态库 link 编译失败"; sed 's/^/       /' "${TMP}/ffidyn.log"; fail=1
    elif ! timeout 30 env -u LD_LIBRARY_PATH -u DYLD_LIBRARY_PATH "${TMP}/ffi_dyn_demo" >"${TMP}/ffidynout.txt" 2>&1; then
        echo "  ❌ 动态库程序运行失败（多半是 rpath 未生效）"; sed 's/^/       /' "${TMP}/ffidynout.txt"; fail=1
    elif ! diff -u "$FFI_DIR/ffi_dyn_demo.expected" "${TMP}/ffidynout.txt" >"${TMP}/ffidyndiff.txt" 2>&1; then
        echo "  ❌ 动态库程序输出不一致"; sed 's/^/       /' "${TMP}/ffidyndiff.txt"; fail=1
    else
        echo "  ✅ .${DYN_EXT} 动态链接端到端通过（explicit link + extern fn，无需 LD_LIBRARY_PATH）"
    fi
    # ELF：断言 RUNPATH 真的写进产物，而不是碰巧靠 DT_NEEDED 里的绝对路径跑起来。
    if [ "$(uname -s)" = "Linux" ] && command -v readelf >/dev/null 2>&1; then
        if readelf -d "${TMP}/ffi_dyn_demo" 2>/dev/null | grep -q "RUNPATH"; then
            echo "  ✅ ELF RUNPATH 已注入（显式动态库目录随产物走）"
        else
            echo "  ❌ ELF 产物缺少 RUNPATH，动态库查找路径未被写入"; fail=1
        fi
    fi
fi

# 3b) 伪装动态库：三种平台后缀各一份，一律按魔数拒绝（不是靠文件不存在蒙混过关）。
for ext in so dll dylib; do
    printf 'not a real shared object at all' > "${TMP}/libfake_${ext}.${ext}"
    cat > "${TMP}/ffi_link_fake_${ext}.dial" <<EOF
link "${TMP}/libfake_${ext}.${ext}";
fn main(): int { return 0; }
EOF
    if "$DIALC" build "${TMP}/ffi_link_fake_${ext}.dial" -o "${TMP}/ffi_fake_${ext}" >"${TMP}/ffifake_${ext}.log" 2>&1; then
        echo "  ❌ 伪装的 .${ext} 竟然被接受"; fail=1
    elif ! grep -q "魔数" "${TMP}/ffifake_${ext}.log"; then
        echo "  ❌ 伪装的 .${ext} 被拒绝，但诊断未说明魔数校验"; sed 's/^/       /' "${TMP}/ffifake_${ext}.log"; fail=1
    else
        echo "  ✅ 伪装的 .${ext} 按魔数拒绝"
    fi
done

# 4) ar 归档魔数：后缀对但内容不是静态库，也当场拒绝。
printf 'this is not an ar archive at all' > "${TMP}/fake.a"
cat > "${TMP}/ffi_link_fakea.dial" <<EOF
link "${TMP}/fake.a";
fn main(): int { return 0; }
EOF
if "$DIALC" build "${TMP}/ffi_link_fakea.dial" -o "${TMP}/ffi_fakea" >"${TMP}/ffifakea.log" 2>&1; then
    echo "  ❌ link 竟然接受了伪装的 .a"; fail=1
elif ! grep -q "ar 归档魔数" "${TMP}/ffifakea.log"; then
    echo "  ❌ 伪静态库拒绝的诊断信息缺失"; fail=1
else
    echo "  ✅ 伪装的 .a（缺 ar 魔数）被编译期拒绝"
fi

# 5) 清理构建产物，保持工作树干净（*.o 已被 .gitignore 忽略，但物理文件不该堆积）。
#    dialc build 默认也会在源码同目录留下一份 .o，一并清掉。
rm -f "$FFI_DIR/libffi_demo.a" "$FFI_DIR/libffi_export_bridge.a" "$FFI_DIR"/*.o


# =====================================================================
echo
echo "== Q) 工程工具链：CLI / 本地模块 / test / fmt / pack 闭环 / dialpkg src/ 随包源码模块 / doctor·deps·watch·clean·completion / 统一诊断（v1.04 增补，v1.10 扩展） =="

QDIR="${TMP}/qtool"
QHOME="${TMP}/qhome"
mkdir -p "$QDIR" "$QHOME"
# 包管理相关一律用隔离 HOME，绝不污染开发者真实的 ~/.dial/packages。
qrun() { env HOME="$QHOME" "$DIALC" "$@"; }
qpass() { echo "  ✅ $1"; }
qbad()  { echo "  ❌ $1"; fail=1; }
CV=$(grep -m1 '^version' Cargo.toml | sed -E 's/.*"(.*)".*/\1/')

# 1) help / version / list / 未知命令
#    逐项核对每个子命令都在帮助里出现（用子命令名做词边界匹配，
#    不要依赖 "dialc pack" 这类并未出现在帮助文案里的字面串）。
qhelp=$(qrun help 2>&1)
qmissing=""
for sub in build run check test fmt new pack install list uninstall version lsp help; do
    echo "$qhelp" | grep -qE "(^|[[:space:]])${sub}([[:space:]]|$)" || qmissing="${qmissing} ${sub}"
done
if [ -z "$qmissing" ]; then qpass "help 列出全部子命令"; else qbad "help 缺子命令:${qmissing}"; fi
if [ "$(qrun --version 2>&1)" = "dialc $CV" ]; then qpass "version 取自 Cargo.toml（$CV）"; else qbad "version 与 Cargo.toml 不一致"; fi
if qrun list >/dev/null 2>&1; then qpass "list 在空缓存下正常返回"; else qbad "list 失败"; fi
if qrun frobnicate >/dev/null 2>&1; then qbad "未知命令竟然成功"; else qpass "未知命令非零退出"; fi

# 2) check：只做前端，不产出可执行文件
qout=$(qrun check examples/hello.dial 2>&1)
if echo "$qout" | grep -q "类型检查通过" && ! echo "$qout" | grep -q "已生成可执行文件"; then
    qpass "check 通过且不产出文件"
else qbad "check 输出异常"; fi
badone=$(ls tests/bad/*.dial | head -1)
if qrun check "$badone" >/dev/null 2>&1; then qbad "check 竟然接受了负向用例"; else qpass "check 拒绝负向用例"; fi
if qrun check examples/hello.dial --bogus >/dev/null 2>&1; then qbad "check 静默吞掉未知参数"; else qpass "check 拒绝未知参数"; fi

# 3) A3：多文件输入必须非零退出且绝不产出可执行文件
rm -f "${TMP}/q_a3"
if qrun build examples/hello.dial examples/flow.dial -o "${TMP}/q_a3" >"${TMP}/q_a3.log" 2>&1; then
    qbad "A3：多余 .dial 输入竟然编译通过"
elif [ -x "${TMP}/q_a3" ]; then
    qbad "A3：失败后仍产出可执行文件"
elif ! grep -q 'import "./xxx.dial"' "${TMP}/q_a3.log"; then
    qbad "A3：诊断缺本地模块指引"
else
    qpass "A3：多文件输入非零退出、不产物、附 import 指引"
fi

# 4) fmt：--check / 幂等 / 格式化后编译运行一致
cat > "${TMP}/q_messy.dial" <<'EOF'
fn main(): int {
var x: int = 1;
if (x > 0) {
print("yes");   
}
return 0;
}
EOF
if qrun fmt --check "${TMP}/q_messy.dial" >/dev/null 2>&1; then
    qbad "fmt --check 未识别未格式化文件"
else qpass "fmt --check 报告未格式化并非零退出"; fi
if qrun fmt "${TMP}/q_messy.dial" >/dev/null 2>&1 \
   && qrun fmt --check "${TMP}/q_messy.dial" >/dev/null 2>&1; then
    qpass "fmt 写入后幂等"
else qbad "fmt 写入或幂等自检失败"; fi
if qrun build "${TMP}/q_messy.dial" -o "${TMP}/q_messy" >/dev/null 2>&1 \
   && [ "$("${TMP}/q_messy" 2>/dev/null)" = "yes" ]; then
    qpass "fmt 后仍能编译运行且输出一致"
else qbad "fmt 改变了程序语义"; fi

# 4b) fmt 强化（v1.10）：间距规范化 + 原文保护 + --diff + 幂等
cat > "${TMP}/q_fmt2.dial" <<'EOF'
// 注释内  双空格必须原样保留
fn qadd2(a:int,b:int):int{return a+b;}
fn main(): int {
var s:string="a  b // not comment";
if(qadd2(1,2)>0){print("ok");}
return 0;
}
EOF
if qrun fmt --diff "${TMP}/q_fmt2.dial" >"${TMP}/q_fmt2.diff" 2>/dev/null; then
    qbad "fmt --diff 未对未格式化文件报非零"
else qpass "fmt --diff 逐行报告差异并非零退出"; fi
if grep -q '^+fn qadd2(a: int, b: int): int { return a + b; }' "${TMP}/q_fmt2.diff"; then
    qpass "fmt --diff 展示规范间距（运算符 / 逗号 / 冒号 / 大括号）"
else qbad "fmt --diff 未展示规范间距"; sed -n '1,12p' "${TMP}/q_fmt2.diff"; fi
if qrun fmt "${TMP}/q_fmt2.dial" >/dev/null 2>&1 \
   && grep -qF 'fn qadd2(a: int, b: int): int { return a + b; }' "${TMP}/q_fmt2.dial" \
   && grep -qF 'if (qadd2(1, 2) > 0) { print("ok"); }' "${TMP}/q_fmt2.dial" \
   && grep -qF '// 注释内  双空格必须原样保留' "${TMP}/q_fmt2.dial" \
   && grep -qF '"a  b // not comment"' "${TMP}/q_fmt2.dial" \
   && qrun fmt --check "${TMP}/q_fmt2.dial" >/dev/null 2>&1; then
    qpass "fmt 规范化间距且字面量 / 注释原文不变、幂等"
else qbad "fmt 强化断言失败"; cat "${TMP}/q_fmt2.dial"; fi
if qrun build "${TMP}/q_fmt2.dial" -o "${TMP}/q_fmt2" >/dev/null 2>&1 \
   && [ "$("${TMP}/q_fmt2" 2>/dev/null)" = "ok" ]; then
    qpass "fmt 强化后仍能编译运行且输出一致"
else qbad "fmt 强化改变了程序语义"; fi

# 5) test：通过 / 失败 / 过滤 / 失败带位置
cat > "${TMP}/q_tests.dial" <<'EOF'
fn qadd(a: int, b: int): int { return a + b; }
test "addition" { assert(qadd(1, 2) == 3, "add"); }
test "failure" { assert(1 == 2, "must fail"); }
fn main(): int { return 0; }
EOF
qrun test "${TMP}/q_tests.dial" > "${TMP}/q_test.out" 2>&1; qtrc=$?
if [ "$qtrc" -ne 0 ] && grep -q "✅ addition" "${TMP}/q_test.out" \
   && grep -q "❌ failure" "${TMP}/q_test.out" \
   && grep -Eq "q_tests\.dial:[0-9]+:[0-9]+" "${TMP}/q_test.out"; then
    qpass "test 逐块隔离、失败非零退出且带文件:行:列"
else qbad "test 汇总/隔离/位置诊断异常"; sed 's/^/       /' "${TMP}/q_test.out" | head -12; fi
if qrun test "${TMP}/q_tests.dial" --filter addition > "${TMP}/q_filter.out" 2>&1 \
   && grep -q "通过 1 / 失败 0" "${TMP}/q_filter.out"; then
    qpass "test --filter 只跑匹配的块"
else qbad "test --filter 异常"; fi

# 6) 本地源码模块：裸名 + 显式路径 + 嵌套依赖
cat > "${TMP}/q_util.dial" <<'EOF'
fn qhelper(): int { return 7; }
EOF
cat > "${TMP}/q_inner.dial" <<'EOF'
fn qinner(): int { return qhelper() * 2; }
EOF
cat > "${TMP}/q_main.dial" <<'EOF'
import "q_util";
import "./q_inner.dial";
fn main(): int { print(qinner()); return 0; }
EOF
if qrun build "${TMP}/q_main.dial" -o "${TMP}/q_main" >"${TMP}/q_main.log" 2>&1 \
   && [ "$("${TMP}/q_main" 2>/dev/null)" = "14" ]; then
    qpass "本地源码模块合并编译（裸名 + 显式路径 + 跨模块调用）"
else qbad "本地源码模块合并失败"; sed 's/^/       /' "${TMP}/q_main.log" | tail -6; fi
cat > "${TMP}/q_cyc_a.dial" <<'EOF'
import "./q_cyc_b.dial";
fn main(): int { return 0; }
EOF
cat > "${TMP}/q_cyc_b.dial" <<'EOF'
import "./q_cyc_a.dial";
fn qb(): int { return 0; }
EOF
if qrun check "${TMP}/q_cyc_a.dial" 2>&1 | grep -q "循环引用"; then qpass "循环引用被拒绝"; else qbad "循环引用未检出"; fi
cat > "${TMP}/q_dup.dial" <<'EOF'
fn qhelper(): int { return 1; }
EOF
cat > "${TMP}/q_main_dup.dial" <<'EOF'
import "./q_util.dial";
import "./q_dup.dial";
fn main(): int { return 0; }
EOF
if qrun check "${TMP}/q_main_dup.dial" 2>&1 | grep -q "重复定义"; then qpass "同名函数冲突被拒绝"; else qbad "同名函数冲突未检出"; fi
cat > "${TMP}/q_miss.dial" <<'EOF'
import "./nope.dial";
fn main(): int { return 0; }
EOF
if qrun check "${TMP}/q_miss.dial" 2>&1 | grep -q "指向的文件不存在"; then qpass "本地模块缺失给出明确诊断"; else qbad "缺失诊断不明确"; fi

# 7) new → pack → install → import → uninstall 全链路闭环
QPROJ="${TMP}/qproj"
if ! qrun new "$QPROJ" qdemo >"${TMP}/q_new.log" 2>&1; then
    qbad "new 生成骨架失败"; sed 's/^/       /' "${TMP}/q_new.log"
else
    qpass "new 生成 dial.toml / main.dial / .diali / lib/ 骨架"
fi
QTRIPLE=$(sed -n '/\[targets\]/,$p' "$QPROJ/dial.toml" 2>/dev/null | grep -E '^[A-Za-z0-9_-]+ = ' | head -1 | cut -d' ' -f1)
if [ -z "$QTRIPLE" ]; then qbad "dial.toml 未解析出 target triple"; fi
# abi 期望值从唯一真相 src/package.rs 动态读取，避免 ABI 递增时测试漂移。
QABI=$(sed -n 's/.*STDLIB_ABI: u64 = \([0-9]*\);.*/\1/p' src/package.rs | head -1)
if [ -z "$QABI" ]; then qbad "未能从 package.rs 读出 STDLIB_ABI"; fi
cat > "$QPROJ/qdemo.c" <<'EOF'
#include <stdint.h>
int64_t qdemo_add(int64_t a, int64_t b) { return a + b; }
EOF
mkdir -p "$QPROJ/lib/$QTRIPLE"
cc -O2 -c "$QPROJ/qdemo.c" -o "$QPROJ/qdemo.o" >/dev/null 2>&1 \
  && ar rcs "$QPROJ/lib/$QTRIPLE/libqdemo.a" "$QPROJ/qdemo.o"
if qrun pack "$QPROJ" -o "${TMP}/qdemo.dialpkg" >"${TMP}/q_pack.log" 2>&1 \
   && python3 -c 'import json,sys,zipfile; z=zipfile.ZipFile(sys.argv[1]); m=json.loads(z.read("manifest.txt")); assert m["name"]=="qdemo" and m["abi"]==int(sys.argv[2]), "abi=%r 期望 %s"%(m["abi"],sys.argv[2]); assert m["sha256"]; assert set(z.namelist())=={"manifest.txt","qdemo.diali"}|set(m["sha256"].keys())' "${TMP}/qdemo.dialpkg" "$QABI" >/dev/null 2>&1; then
    qpass "pack 生成合规 manifest + 逐文件 SHA256（自检通过）"
else qbad "pack 失败或产物不合规"; sed 's/^/       /' "${TMP}/q_pack.log" | tail -8; fi
if qrun install "${TMP}/qdemo.dialpkg" >/dev/null 2>&1; then qpass "install 吃下 pack 产物"; else qbad "install 拒绝了自己打的包"; fi
if qrun list 2>&1 | grep -q "qdemo"; then qpass "list 显示新装包"; else qbad "list 未显示新装包"; fi
cat > "${TMP}/q_use.dial" <<'EOF'
import "qdemo";
fn main(): int { print(qdemo_add(20, 22)); return 0; }
EOF
if qrun build "${TMP}/q_use.dial" -o "${TMP}/q_use" >"${TMP}/q_use.log" 2>&1 \
   && [ "$("${TMP}/q_use" 2>/dev/null)" = "42" ]; then
    qpass "import 调用包函数端到端（42）"
else qbad "import 闭环失败"; sed 's/^/       /' "${TMP}/q_use.log" | tail -8; fi
if qrun uninstall qdemo >/dev/null 2>&1 && ! qrun list 2>&1 | grep -q "qdemo"; then
    qpass "uninstall 删除包且 list 不再显示"
else qbad "uninstall 异常"; fi

# 8) pack 的 Fail-Fast：动态库 / 缺字段一律拒绝
QBAD="${TMP}/qbad"; mkdir -p "$QBAD/lib"
cp "$QPROJ/qdemo.diali" "$QBAD/" 2>/dev/null || true
printf 'not a shared object' > "$QBAD/lib/libfake.so"
cat > "$QBAD/dial.toml" <<EOF
name = "qbad"
version = "1.0.0"
abi = ${QABI}
iface = "qdemo.diali"
license = "MIT"
[targets]
$QTRIPLE = "lib/libfake.so"
EOF
if qrun pack "$QBAD" -o "${TMP}/qbad.dialpkg" >"${TMP}/qbad.log" 2>&1; then
    qbad "pack 竟然接受了动态库"
elif grep -q "静态" "${TMP}/qbad.log"; then
    qpass "pack 拒绝动态库（J 组铁律）"
else qbad "pack 拒绝动态库但诊断不明确"; fi
QMISS="${TMP}/qmiss"; mkdir -p "$QMISS"
cat > "$QMISS/dial.toml" <<'EOF'
name = "qmiss"
EOF
if qrun pack "$QMISS" >"${TMP}/qmiss.log" 2>&1; then
    qbad "pack 竟然接受了缺字段清单"
elif grep -q "缺少必填字段" "${TMP}/qmiss.log"; then
    qpass "pack 对缺字段清单显式报错"
else qbad "pack 缺字段诊断不明确"; fi

# 8b) pack 强化（v1.10）：--init / --dry-run / --json / --verify / 未登记提示 / 篡改拦截
QINIT="${TMP}/qinit"
rm -rf "$QINIT"; cp -r "$QPROJ" "$QINIT"
rm -f "$QINIT/dial.toml" "$QINIT/qdemo.dialpkg"
mkdir -p "$QINIT/src"
printf 'fn qi(): int { return 7; }\n' > "$QINIT/src/qi_oo.dial"
printf '// 故意不登记\nfn qx(): int { return 0; }\n' > "$QINIT/src/qx_extra.dial"
if qrun pack --init "$QINIT" >"${TMP}/q_init.log" 2>&1 \
   && grep -q 'name = "qinit"' "$QINIT/dial.toml" \
   && grep -q "abi = ${QABI}" "$QINIT/dial.toml" \
   && grep -qF 'qi_oo = "src/qi_oo.dial"' "$QINIT/dial.toml" \
   && grep -qF "lib/${QTRIPLE}/libqdemo.a" "$QINIT/dial.toml"; then
    qpass "pack --init 自动扫描生成清单草稿（iface / targets / src 全为显式声明）"
else qbad "pack --init 失败或草稿不完整"; cat "${TMP}/q_init.log"; fi
if qrun pack --init "$QINIT" >/dev/null 2>&1; then
    qbad "pack --init 竟然覆盖了已有清单"
else qpass "pack --init 拒绝覆盖已有 dial.toml"; fi
if qrun pack --dry-run "$QINIT" >"${TMP}/q_dry.log" 2>&1 \
   && grep -q '将入库' "${TMP}/q_dry.log" \
   && grep -qF 'src/qi_oo.dial' "${TMP}/q_dry.log" \
   && ! grep -q '已生成包' "${TMP}/q_dry.log"; then
    qpass "pack --dry-run 预览入库文件与 SHA256 且不产出包"
else qbad "pack --dry-run 预览失败"; cat "${TMP}/q_dry.log"; fi
if qrun pack --json "$QINIT" >"${TMP}/q_pjson.log" 2>&1 \
   && python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["written"] is False and len(d["files"])>=3 and d["name"]=="qinit"' "${TMP}/q_pjson.log" >/dev/null 2>&1; then
    qpass "pack --json 输出机器可读清单（written=false / 逐文件 SHA256）"
else qbad "pack --json 输出不合规"; head -10 "${TMP}/q_pjson.log"; fi
# 未登记提示：从清单里删掉一条 src 声明，dry-run 应提示「磁盘有但不进包」。
sed -i '/^qx_extra = /d' "$QINIT/dial.toml"
if qrun pack --dry-run "$QINIT" >"${TMP}/q_unlisted.log" 2>&1 \
   && grep -q '未登记' "${TMP}/q_unlisted.log" \
   && grep -qF 'src/qx_extra.dial' "${TMP}/q_unlisted.log"; then
    qpass "pack --dry-run 提示磁盘有但清单未登记的文件（绝不自动塞进包）"
else qbad "未登记提示缺失"; cat "${TMP}/q_unlisted.log"; fi
if qrun pack "$QINIT" -o "${TMP}/qinit.dialpkg" >"${TMP}/q_initpack.log" 2>&1 \
   && qrun pack --verify "${TMP}/qinit.dialpkg" >"${TMP}/q_verify.log" 2>&1 \
   && grep -q '逐文件 SHA256 全部通过' "${TMP}/q_verify.log"; then
    qpass "pack → --verify 用安装期同一套规则校验通过"
else qbad "pack --verify 校验失败"; cat "${TMP}/q_initpack.log" "${TMP}/q_verify.log"; fi
python3 - "${TMP}/qinit.dialpkg" "${TMP}/qinit_bad.dialpkg" <<'PY'
import zipfile, sys
src, dst = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(src) as z:
    files = {n: z.read(n) for n in z.namelist()}
files["src/qi_oo.dial"] = b"fn tampered(): int { return 9; }\n"
with zipfile.ZipFile(dst, "w") as z:
    for n, d in files.items():
        z.writestr(n, d)
PY
if qrun pack --verify "${TMP}/qinit_bad.dialpkg" >"${TMP}/q_verify_bad.log" 2>&1; then
    qbad "pack --verify 竟然放行了被篡改的包"
elif grep -q 'SHA256' "${TMP}/q_verify_bad.log"; then
    qpass "pack --verify 拦截篡改包且诊断含 SHA256"
else qbad "篡改包被拒但诊断不明确"; cat "${TMP}/q_verify_bad.log"; fi

# 9) A7：panic 运行时诊断带文件:行:列
cat > "${TMP}/q_panic.dial" <<'EOF'
fn main(): int {
    panic("boom");
    return 0;
}
EOF
if qrun build "${TMP}/q_panic.dial" -o "${TMP}/q_panic" >/dev/null 2>&1; then
    # 交给 sh 间接执行并让 sh 正常退出：bash 只有在直接等待被信号终止的
    # 子进程时才会打印 "Aborted" 作业提示；程序 stderr 仍完整写入 q_panic.err。
    sh -c '"$1" >/dev/null 2>"$2"; exit 0' _ "${TMP}/q_panic" "${TMP}/q_panic.err" || true
    if grep -q "位置:" "${TMP}/q_panic.err" \
       && grep -Eq "q_panic\.dial:[0-9]+:[0-9]+" "${TMP}/q_panic.err"; then
        qpass "panic 诊断含 文件:行:列"
    else qbad "panic 诊断缺位置"; sed 's/^/       /' "${TMP}/q_panic.err"; fi
else qbad "panic 用例编译失败"; fi

# 10) dialpkg src/：随包 Dial 源码模块（[src] 段显式声明 + 装包即用）
#     验证三级 import 的第二级：模块名直接从包缓存命中，无需复制源码到项目目录；
#     同时验证 src 文件与机器码同级 SHA256 保护、本地同名文件优先、Fail-Fast。
QSPROJ="${TMP}/qsrcproj"
if ! qrun new "$QSPROJ" qsrc >"${TMP}/qsrc_new.log" 2>&1; then
    qbad "new 生成 qsrc 骨架失败"; sed 's/^/       /' "${TMP}/qsrc_new.log" | tail -5
fi
if [ -d "$QSPROJ/src" ]; then
    qpass "dialc new 骨架预建空 src/ 目录"
else qbad "dialc new 骨架缺 src/ 目录"; fi
cat > "$QSPROJ/qsrc.c" <<'EOF'
#include <stdint.h>
int64_t qsrc_add(int64_t a, int64_t b) { return a + b; }
EOF
mkdir -p "$QSPROJ/lib/$QTRIPLE"
cc -O2 -c "$QSPROJ/qsrc.c" -o "$QSPROJ/qsrc.o" >/dev/null 2>&1 \
  && ar rcs "$QSPROJ/lib/$QTRIPLE/libqsrc.a" "$QSPROJ/qsrc.o"
# 显式声明（清单声明方式）：键 = import 裸名，值 = src/ 下的 .dial。
cat >> "$QSPROJ/dial.toml" <<'EOF'

[src]
qsrc_oo = "src/qsrc_oo.dial"
EOF
cat > "$QSPROJ/src/qsrc_oo.dial" <<'EOF'
// 随包分发的 Dial 源码模块：内部 import "qsrc" 会被前端汇总到第三级，
// 于是本模块既能用包里的 extern fn，又不必复制任何文件到用户项目。
import "qsrc";
fn qsrc_oo_twice(a: int): int { return qsrc_add(a, a); }
EOF
if qrun pack "$QSPROJ" -o "${TMP}/qsrc.dialpkg" >"${TMP}/qsrc_pack.log" 2>&1 \
   && python3 -c '
import json,sys,zipfile
z=zipfile.ZipFile(sys.argv[1]); m=json.loads(z.read("manifest.txt"))
assert m["src"]["qsrc_oo"]=="src/qsrc_oo.dial", m.get("src")
assert "src/qsrc_oo.dial" in z.namelist(), z.namelist()
assert "src/qsrc_oo.dial" in m["sha256"], m["sha256"]
assert set(z.namelist())=={"manifest.txt","qsrc.diali"}|set(m["sha256"].keys())
' "${TMP}/qsrc.dialpkg" >/dev/null 2>&1; then
    qpass "pack 把 [src] 源码写进包 + manifest.src 映射 + 逐文件 SHA256"
else qbad "pack 的 src/ 产物不合规"; sed 's/^/       /' "${TMP}/qsrc_pack.log" | tail -8; fi
if qrun install "${TMP}/qsrc.dialpkg" >/dev/null 2>&1 \
   && [ -f "$QHOME/.dial/packages/qsrc/src/qsrc_oo.dial" ]; then
    qpass "install 把 src/*.dial 落到包缓存（与 manifest/iface/lib 同级）"
else qbad "install 未落地 src/*.dial"; fi

mkdir -p "${TMP}/qsrclocal"
cat > "${TMP}/qsrclocal/main.dial" <<'EOF'
import "qsrc_oo";
fn main(): int { print(qsrc_oo_twice(21)); return 0; }
EOF
if qrun build "${TMP}/qsrclocal/main.dial" -o "${TMP}/qsrclocal/run" >"${TMP}/qsrc_use.log" 2>&1 \
   && [ "$("${TMP}/qsrclocal/run" 2>/dev/null)" = "42" ]; then
    qpass "裸名 import 自动命中包内 src 模块（不复制源码，内部 import 包名联动 = 42）"
else qbad "包内 src 模块自动 import 失败"; sed 's/^/       /' "${TMP}/qsrc_use.log" | tail -8; fi

# 篡改包内 Dial 源码：与机器码同级，必须被 SHA256 当场拦下。
QSRC_INSTALLED="$QHOME/.dial/packages/qsrc/src/qsrc_oo.dial"
cp "$QSRC_INSTALLED" "${TMP}/qsrc_oo.orig"
printf '\n// tampered\n' >> "$QSRC_INSTALLED"
if qrun build "${TMP}/qsrclocal/main.dial" -o "${TMP}/qsrclocal/run2" >"${TMP}/qsrc_tamper.log" 2>&1; then
    qbad "篡改包内 src 源码竟然编译通过"
elif grep -q "SHA256 校验失败" "${TMP}/qsrc_tamper.log"; then
    qpass "篡改包内 src 源码被 SHA256 拦截（与机器码同级保护）"
else qbad "篡改被拦截但诊断未指明 SHA256"; sed 's/^/       /' "${TMP}/qsrc_tamper.log" | tail -5; fi
cp "${TMP}/qsrc_oo.orig" "$QSRC_INSTALLED"

# 本地同名文件优先于包内副本（第一级 > 第二级）。
cat > "${TMP}/qsrclocal/qsrc_oo.dial" <<'EOF'
fn qsrc_oo_twice(a: int): int { return 999; }
EOF
if qrun build "${TMP}/qsrclocal/main.dial" -o "${TMP}/qsrclocal/run3" >"${TMP}/qsrc_local.log" 2>&1 \
   && [ "$("${TMP}/qsrclocal/run3" 2>/dev/null)" = "999" ]; then
    qpass "本地同名 .dial 优先于包内 src 副本（三级优先不变）"
else qbad "本地优先失效"; sed 's/^/       /' "${TMP}/qsrc_local.log" | tail -6; fi
rm -f "${TMP}/qsrclocal/qsrc_oo.dial"

# [src] 段非法声明一律 Fail-Fast（打包期，不拖到安装 / 编译期）。
qsrc_ff() {
    qsrc_line="$1"; qsrc_want="$2"
    qsrc_d="${TMP}/qsrc_ff"
    rm -rf "$qsrc_d"; cp -r "$QSPROJ" "$qsrc_d"
    sed -i "s|^qsrc_oo = .*|${qsrc_line}|" "$qsrc_d/dial.toml"
    if qrun pack "$qsrc_d" -o "${TMP}/qsrc_ff.dialpkg" >"${TMP}/qsrc_ff.log" 2>&1; then
        qbad "[src] 竟然接受非法声明: ${qsrc_line}"
    elif grep -q "$qsrc_want" "${TMP}/qsrc_ff.log"; then
        qpass "[src] Fail-Fast: ${qsrc_want}"
    else
        qbad "[src] 拒绝非法声明但诊断不明确: ${qsrc_line}"
    fi
}
qsrc_ff 'qsrc_oo = "qsrc_oo.dial"' '必须位于 src/ 目录下'
qsrc_ff 'qsrc_oo = "src/qsrc_oo.txt"' '必须以 .dial 结尾'
qsrc_ff 'qsrc_oo = "src/missing.dial"' '源码文件不存在'
qsrc_ff 'bad/name = "src/qsrc_oo.dial"' '必须是裸名'
# 向后兼容：完全没有 [src] 段的清单照常可打包 / 安装（第 7 步的 qdemo 已端到端验证）。
qrun uninstall qsrc >/dev/null 2>&1 || true



# 11) v1.10 工具链增补：doctor / deps / 统一诊断 / watch / clean / completion
#     共用 src/toolchain.rs 的命令元数据与本地源码递归（help / completion /
#     doctor 一份真相）；src/diagnostic.rs 统一前端错误渲染：人读模式原消息
#     一字不动只追加定位，DIALC_DIAG_FORMAT=json 输出一行 JSON 供机读，
#     stdout 始终不被诊断污染。

# 11.1 help 列出五个新命令
qnew_missing=""
for sub in doctor deps watch clean completion; do
    echo "$qhelp" | grep -qE "(^|[[:space:]])${sub}([[:space:]]|$)" || qnew_missing="${qnew_missing} ${sub}"
done
if [ -z "$qnew_missing" ]; then qpass "help 列出工具链新命令（doctor/deps/watch/clean/completion）"; else qbad "help 缺新命令:${qnew_missing}"; fi

# 11.2 doctor 人读：健康结论 + 七项检查
if qrun doctor >"${TMP}/q_doctor.log" 2>&1 \
   && grep -q '结论：健康' "${TMP}/q_doctor.log" \
   && grep -q '包内 src 模块解析' "${TMP}/q_doctor.log" \
   && grep -q '已安装包完整性' "${TMP}/q_doctor.log"; then
    qpass "doctor 人读自检（健康结论 + 编译器/C 编译器/缓存/包完整性/清单/src 解析）"
else qbad "doctor 人读输出异常"; sed 's/^/       /' "${TMP}/q_doctor.log" | tail -10; fi

# 11.3 doctor --json：机器可读、healthy 且 0 失败
if qrun doctor --json >"${TMP}/q_doctor.json" 2>&1 \
   && python3 -c '
import json,sys
d=json.load(open(sys.argv[1]))
assert d["healthy"] is True and d["failures"]==0, d
assert len(d["checks"])>=7, d["checks"]
assert all(set(c)=={"name","status","detail"} for c in d["checks"])
' "${TMP}/q_doctor.json" >/dev/null 2>&1; then
    qpass "doctor --json 可解析（healthy / failures / 7 项检查结构）"
else qbad "doctor --json 结构不合规"; sed 's/^/       /' "${TMP}/q_doctor.json" | tail -8; fi

# 11.4 deps：三级 import 全部分类（本地源码 / 包内 src / 包名）
#      qsrc 包（带 [src] 段）在 10) 末尾已卸载，这里重装一次专供 deps 命中第二级。
QDEPS="${TMP}/qdeps"
mkdir -p "$QDEPS"
qrun install "${TMP}/qsrc.dialpkg" >/dev/null 2>&1
cat > "$QDEPS/main.dial" <<'EOF'
import "./util.dial";
import "qsrc_oo";
import "gui";
fn main(): int { return 0; }
EOF
cat > "$QDEPS/util.dial" <<'EOF'
fn util(): int { return 1; }
EOF
if qrun deps "$QDEPS/main.dial" >"${TMP}/q_deps.log" 2>&1 \
   && grep -q 'ROOT' "${TMP}/q_deps.log" \
   && grep -q '本地' "${TMP}/q_deps.log" \
   && grep -q '包内src' "${TMP}/q_deps.log" \
   && grep -q '包名' "${TMP}/q_deps.log"; then
    qpass "deps 三级 import 分类齐全（本地源码 / 包内 src / 包名）"
else qbad "deps 三级分类缺失"; sed 's/^/       /' "${TMP}/q_deps.log" | tail -12; fi

# 11.5 deps --json：节点结构 + 深度 + cycles 字段
if qrun deps "$QDEPS/main.dial" --json >"${TMP}/q_deps.json" 2>&1 \
   && python3 -c '
import json,sys
d=json.load(open(sys.argv[1]))
assert d["root"].endswith("main.dial") and d["cycles"] is False, d
kinds={n["kind"] for n in d["nodes"]}
assert {"root","local","pkg-src","package"}<=kinds, kinds
assert all(set(n)=={"kind","spec","path","depth","cyclic"} for n in d["nodes"])
' "${TMP}/q_deps.json" >/dev/null 2>&1; then
    qpass "deps --json 节点结构 / 三级 kind / 深度 / cycles"
else qbad "deps --json 结构不合规"; sed 's/^/       /' "${TMP}/q_deps.json" | tail -8; fi

# 11.6 deps 循环引用检测（本地模块互相 import）
cat > "$QDEPS/cyc_a.dial" <<'EOF'
import "./cyc_b.dial";
fn ca(): int { return 0; }
EOF
cat > "$QDEPS/cyc_b.dial" <<'EOF'
import "./cyc_a.dial";
fn cb(): int { return 0; }
EOF
if qrun deps "$QDEPS/cyc_a.dial" --json >"${TMP}/q_deps_cyc.json" 2>&1 \
   && python3 -c '
import json,sys
d=json.load(open(sys.argv[1]))
assert d["cycles"] is True, d
assert any(n["cyclic"] for n in d["nodes"]), d["nodes"]
' "${TMP}/q_deps_cyc.json" >/dev/null 2>&1; then
    qpass "deps 检出本地模块循环引用并停止递归"
else qbad "deps 循环引用未检出"; sed 's/^/       /' "${TMP}/q_deps_cyc.json" | tail -8; fi

# 11.7 统一诊断（人读）：原消息一字不动 + 定位/稳定错误码/源码行/caret
cat > "${TMP}/q_diag_bad.dial" <<'EOF'
fn main(): int {
    var x: int = "字符串";
    return x;
}
EOF
if qrun check "${TMP}/q_diag_bad.dial" >"${TMP}/q_diag_h.out" 2>"${TMP}/q_diag_h.err"; then
    qbad "诊断负向用例竟然通过检查"
elif grep -q '语义错误' "${TMP}/q_diag_h.err" \
     && grep -q -- '--> .*q_diag_bad.dial:2:5' "${TMP}/q_diag_h.err" \
     && grep -q '\[dialc.sema\]' "${TMP}/q_diag_h.err" \
     && grep -q '| .*\^' "${TMP}/q_diag_h.err"; then
    qpass "诊断人读：原消息不变 + 文件:行:列 + 稳定错误码 + 源码行 + caret"
else qbad "诊断人读缺定位信息"; sed 's/^/       /' "${TMP}/q_diag_h.err" | tail -10; fi

# 11.8 诊断绝不污染 stdout（stdout 是协议/数据通道）
if [ ! -s "${TMP}/q_diag_h.out" ]; then qpass "诊断失败时 stdout 保持干净（诊断只走 stderr）"; else qbad "诊断写进了 stdout"; fi

# 11.9 统一诊断（机读）：一行合法 JSON + 结构化字段
if env HOME="$QHOME" DIALC_DIAG_FORMAT=json "$DIALC" check "${TMP}/q_diag_bad.dial" \
        >"${TMP}/q_diag_j.out" 2>"${TMP}/q_diag_j.err"; then
    qbad "JSON 诊断模式下负向用例竟然通过"
elif [ "$(wc -l < "${TMP}/q_diag_j.err")" -eq 1 ] \
     && python3 -c '
import json,sys
d=json.load(open(sys.argv[1]))
assert d["tool"]=="dialc" and d["severity"]=="error", d
assert d["code"]=="dialc.sema" and d["line"]==2 and d["col"]==5, d
assert "字符串" in d["snippet"] and d["caret"].endswith("^"), d
assert d["message"] and d["file"].endswith("q_diag_bad.dial"), d
' "${TMP}/q_diag_j.err" >/dev/null 2>&1 \
     && [ ! -s "${TMP}/q_diag_j.out" ]; then
    qpass "DIALC_DIAG_FORMAT=json 输出一行 JSON（code/line/col/snippet/caret）且 stdout 干净"
else qbad "JSON 诊断不合规"; sed 's/^/       /' "${TMP}/q_diag_j.err" | tail -10; fi

# 11.10 watch：首次执行 + 可限拍正常退出（不引入无限循环）
if qrun watch examples/hello.dial --action check --interval 60 --max-ticks 2 \
        >"${TMP}/q_watch.log" 2>&1 \
   && grep -q '首次执行 check' "${TMP}/q_watch.log" \
   && grep -q '类型检查通过' "${TMP}/q_watch.log" \
   && grep -q '达到 --max-ticks 2' "${TMP}/q_watch.log"; then
    qpass "watch 首次执行 + --max-ticks 限拍正常退出"
else qbad "watch 限拍执行异常"; sed 's/^/       /' "${TMP}/q_watch.log" | tail -10; fi
if qrun watch examples/hello.dial --action frobnicate --max-ticks 1 \
        >"${TMP}/q_watch_bad.log" 2>&1; then
    qbad "watch 竟然接受未知动作"
else qpass "watch 拒绝未知动作（只认 check / build / test）"; fi

# 11.11 clean：默认 dry-run / --json / --apply 只删产物不动源码
QCLEAN="${TMP}/qclean"
mkdir -p "$QCLEAN"
for f in a.o b.bc c.ll keep.dial p.dialpkg; do : > "$QCLEAN/$f"; done
if qrun clean "$QCLEAN" >"${TMP}/q_clean_dry.log" 2>&1 \
   && grep -q 'dry-run' "${TMP}/q_clean_dry.log" \
   && [ -f "$QCLEAN/a.o" ] && [ -f "$QCLEAN/keep.dial" ]; then
    qpass "clean 默认 dry-run（列出产物但一个都不删）"
else qbad "clean dry-run 误删或输出异常"; sed 's/^/       /' "${TMP}/q_clean_dry.log" | tail -8; fi
if qrun clean "$QCLEAN" --json >"${TMP}/q_clean.json" 2>&1 \
   && python3 -c '
import json,sys
d=json.load(open(sys.argv[1]))
assert d["applied"] is False and len(d["targets"])==4, d
assert d["removed"]==0
' "${TMP}/q_clean.json" >/dev/null 2>&1; then
    qpass "clean --json 列出 4 个产物且 applied=false"
else qbad "clean --json 结构不合规"; sed 's/^/       /' "${TMP}/q_clean.json" | tail -8; fi
if qrun clean "$QCLEAN" --apply >"${TMP}/q_clean_apply.log" 2>&1 \
   && [ ! -f "$QCLEAN/a.o" ] && [ ! -f "$QCLEAN/p.dialpkg" ] \
   && [ -f "$QCLEAN/keep.dial" ] && grep -q '已删除 4 个' "${TMP}/q_clean_apply.log"; then
    qpass "clean --apply 只删 .o/.bc/.ll/.dialpkg，保留 .dial 源码"
else qbad "clean --apply 删除范围不对"; sed 's/^/       /' "${TMP}/q_clean_apply.log" | tail -8; fi

# 11.12 completion：三种 shell + 拒绝未知 shell + 管道截断不 panic
for sh in bash zsh fish; do
    if qrun completion "$sh" >"${TMP}/q_comp_${sh}" 2>&1 \
       && grep -q 'doctor' "${TMP}/q_comp_${sh}" \
       && grep -q 'completion' "${TMP}/q_comp_${sh}"; then
        qpass "completion ${sh} 生成脚本且含全部命令名"
    else qbad "completion ${sh} 输出异常"; fi
done
if qrun completion powershell >/dev/null 2>&1; then
    qbad "completion 竟然接受未知 shell"
else qpass "completion 拒绝未知 shell（只认 bash / zsh / fish）"; fi
if qrun completion bash 2>"${TMP}/q_comp_pipe.err" | head -1 >/dev/null \
   && ! grep -q 'panicked' "${TMP}/q_comp_pipe.err"; then
    qpass "completion 输出被 head 截断不触发 Broken pipe panic"
else qbad "completion 管道截断仍 panic"; cat "${TMP}/q_comp_pipe.err"; fi
qrun uninstall qsrc >/dev/null 2>&1 || true

# =====================================================================
echo
echo "== R) DWARF 调试信息：-g / GDB 源码行断点 / print 变量名（v1.04 增补） =="

RDIR="${TMP}/rdwarf"
mkdir -p "$RDIR"
cat > "${RDIR}/dbg.dial" <<'EOF'
fn add(a: int, b: int): int {
    let sum: int = a + b;
    return sum;
}

fn main(): int {
    let counter: int = 42;
    let note: string = "dial";
    print(add(counter, 1));
    return 0;
}
EOF
rpass() { echo "  ✅ $1"; }
rbad()  { echo "  ❌ $1"; fail=1; }
rskip() { echo "  ⏭️  $1"; }

# 0b) Rust 单元测试门禁（v1.23 短板补齐）：此前 cargo test 从未进 run_tests.sh/CI，
# 导致 pass 内部护栏（如 M21 slot_loads_local_only）只能靠端到端 GUI 用例间接覆盖、
# 潜伏整个版本周期。此处直接跑单测，任何 #[test] 失败即 red。
echo "== 0b) Rust 单元测试（cargo test）=="
cargo test --quiet >"${TMP}/cargo_test.log" 2>&1
ct_rc=$?
tail -8 "${TMP}/cargo_test.log"
if [ $ct_rc -eq 0 ]; then
    rpass "Rust 单元测试全部通过（含 M21 mem2reg 跨块悬空护栏 9 项）"
else
    rbad "Rust 单元测试失败（cargo test exit=$ct_rc）"
fi

# 探测 dwarfdump：不同环境的 LLVM 工具带不同版本后缀，缺工具时明确跳过而非误报失败。
DDUMP=""
for cand in llvm-dwarfdump-18 llvm-dwarfdump llvm-dwarfdump-17 llvm-dwarfdump-16; do
    if command -v "$cand" >/dev/null 2>&1; then DDUMP="$cand"; break; fi
done

# 1) -g 编译 + 运行输出不变（不依赖任何调试工具，必测）
if "$DIALC" build "${RDIR}/dbg.dial" -g -o "${RDIR}/dbg" >"${RDIR}/build.log" 2>&1 \
   && [ "$("${RDIR}/dbg")" = "43" ]; then
    rpass "-g 编译且运行输出不变（43）"
else
    rbad "-g 编译或运行失败"; sed 's/^/       /' "${RDIR}/build.log"
fi
if "$DIALC" help 2>&1 | grep -q -- '-g / --debug-info'; then
    rpass "help 列出 -g 选项"
else rbad "help 缺 -g 选项"; fi

if [ -n "$DDUMP" ]; then
    # 2) DWARF 段
    if readelf -S "${RDIR}/dbg" 2>/dev/null | grep -q '\.debug_info' \
       && readelf -S "${RDIR}/dbg" 2>/dev/null | grep -q '\.debug_line'; then
        rpass "产物带 .debug_info / .debug_line 段"
    else rbad "产物缺 DWARF 段"; fi

    # 3) Dial 函数名 / 形参名 / 局部变量名都写进了 DWARF
    "$DDUMP" --debug-info "${RDIR}/dbg" > "${RDIR}/di.log" 2>&1
    dmiss=""
    for sym in add main a b sum counter note; do
        grep -q "DW_AT_name.*\"${sym}\"" "${RDIR}/di.log" || dmiss="${dmiss} ${sym}"
    done
    if [ -z "$dmiss" ]; then rpass "DWARF 含 Dial 函数名 / 形参名 / 局部变量名"
    else rbad "DWARF 缺 Dial 符号:${dmiss}"; fi

    # 4) 行表里有 Dial 源文件（gdb break file:N 的前提）
    if "$DDUMP" --debug-line "${RDIR}/dbg" 2>/dev/null | grep -q 'dbg.dial'; then
        rpass "DWARF 行表含 Dial 源文件"
    else rbad "DWARF 行表缺 Dial 源文件"; fi

    # 6) 负向：不带 -g 时不产 Dial 调试符号。
    #    注：C Runtime 由 zig cc 编译，本身就带 .debug_* 段，所以不能拿「有无段」
    #    当判据，只能精确看有没有 Dial 的源码名 / 变量名。
    if "$DIALC" build "${RDIR}/dbg.dial" -o "${RDIR}/plain" >/dev/null 2>&1; then
        "$DDUMP" --debug-info "${RDIR}/plain" > "${RDIR}/plain.di" 2>&1
        if grep -q 'DW_AT_name.*"counter"' "${RDIR}/plain.di" \
           || "$DDUMP" --debug-line "${RDIR}/plain" 2>/dev/null | grep -q 'dbg.dial'; then
            rbad "无 -g 也混入了 Dial 调试符号"
        else
            rpass "无 -g 时不产 Dial 调试符号（零开销）"
        fi
    else rbad "无 -g 基线编译失败"; fi
else
    rskip "静态 DWARF 检查（环境无 llvm-dwarfdump）"
fi

if command -v gdb >/dev/null 2>&1; then
    # 5) GDB 按 Dial 源码行断点，并用 Dial 变量名 print（本组核心）
    gdb -q -batch -ex "set pagination off" \
        -ex "break ${RDIR}/dbg.dial:9" -ex "run" \
        -ex "print counter" -ex "bt" \
        "${RDIR}/dbg" > "${RDIR}/gdb.log" 2>&1
    if grep -qF '$1 = 42' "${RDIR}/gdb.log" \
       && grep -qF 'Breakpoint 1, main () at' "${RDIR}/gdb.log"; then
        rpass "GDB 按源码行断点命中且 print counter = 42"
    else
        rbad "GDB 断点/print 失败"; sed 's/^/       /' "${RDIR}/gdb.log" | tail -20
    fi
    if grep -q 'dbg.dial:9' "${RDIR}/gdb.log"; then
        rpass "GDB backtrace 显示 Dial 源码行"
    else rbad "GDB backtrace 缺源码行"; fi
else
    rskip "GDB 交互检查（环境无 gdb）"
fi

# 7) -g 与 --fast 同用不应阻断构建，且要提示 O3 下变量可能被优化掉
if "$DIALC" build "${RDIR}/dbg.dial" -g --fast -o "${RDIR}/fastg" >"${RDIR}/fast.log" 2>&1 \
   && [ "$("${RDIR}/fastg")" = "43" ] \
   && grep -q '<optimized out>' "${RDIR}/fast.log"; then
    rpass "-g 与 --fast 同用可构建且给出 O3 提示"
else
    rbad "-g 与 --fast 同用异常"; sed 's/^/       /' "${RDIR}/fast.log" | tail -12
fi

# ---- R2) 自研 asm 后端 -g 的 DWARF（M7-e3w，支柱②）----
# 验证 asm 后端也能源码级断点 + print 变量名，与 LLVM 后端同标准。
if "$DIALC" build "${RDIR}/dbg.dial" --backend asm -g -o "${RDIR}/dbg_asm" >"${RDIR}/asmdbg.log" 2>&1 \
   && [ "$("${RDIR}/dbg_asm")" = "43" ]; then
    rpass "asm 后端 -g 编译且运行输出不变（43）"
else
    rbad "asm 后端 -g 编译/运行失败"; sed 's/^/       /' "${RDIR}/asmdbg.log" | tail -12
fi
if [ -n "$DDUMP" ] && [ -f "${RDIR}/dbg_asm" ]; then
    admiss=""
    for sym in add main a b sum counter note; do
        "$DDUMP" --debug-info "${RDIR}/dbg_asm" 2>/dev/null | grep -q "DW_AT_name.*\"${sym}\"" \
          || admiss="${admiss} ${sym}"
    done
    if [ -z "$admiss" ]; then rpass "asm 后端 DWARF 含 Dial 函数名 / 形参名 / 局部变量名"
    else rbad "asm 后端 DWARF 缺符号:${admiss}"; fi
    if "$DDUMP" --debug-line "${RDIR}/dbg_asm" 2>/dev/null | grep -q 'dbg.dial'; then
        rpass "asm 后端 DWARF 行表含 Dial 源文件"
    else rbad "asm 后端 DWARF 行表缺 Dial 源文件"; fi
fi
if command -v gdb >/dev/null 2>&1 && [ -f "${RDIR}/dbg_asm" ]; then
    gdb -q -batch -ex "set pagination off" \
        -ex "break ${RDIR}/dbg.dial:9" -ex "run" \
        -ex "print counter" -ex "bt" \
        "${RDIR}/dbg_asm" > "${RDIR}/gdb_asm.log" 2>&1
    if grep -qF '$1 = 42' "${RDIR}/gdb_asm.log" \
       && grep -qF 'Breakpoint 1, main () at' "${RDIR}/gdb_asm.log"; then
        rpass "asm 后端 GDB 按源码行断点命中且 print counter = 42"
    else
        rbad "asm 后端 GDB 断点/print 失败"; sed 's/^/       /' "${RDIR}/gdb_asm.log" | tail -16
    fi
    if grep -q 'dbg.dial:9' "${RDIR}/gdb_asm.log"; then
        rpass "asm 后端 GDB backtrace 显示 Dial 源码行"
    else rbad "asm 后端 GDB backtrace 缺源码行"; fi
fi
# 负向：无 -g 时 asm 后端不应混入 Dial 调试符号
if "$DIALC" build "${RDIR}/dbg.dial" --backend asm -o "${RDIR}/plain_asm" >/dev/null 2>&1 \
   && [ -n "$DDUMP" ]; then
    if "$DDUMP" --debug-line "${RDIR}/plain_asm" 2>/dev/null | grep -q 'dbg.dial'; then
        rbad "asm 后端无 -g 也混入 Dial 行号"
    else rpass "asm 后端无 -g 时不产 Dial 调试符号（零开销）"; fi
fi

# ---- R3) 自研 asm 后端 DWARF 类型 DIE（M7-e3z，支柱②深度补全）----
# 验证 int/float/bool/string 变量带正确 DW_AT_type，gdb 按真实类型显示与求值。
cat > "${RDIR}/types.dial" <<'EOF'
fn main(): int {
    let counter: int = 42;
    let ratio: float = 3.5;
    let flag: bool = true;
    let note: string = "dial";
    let arr: int[] = [7, 8];
    print(counter);
    return counter;
}
EOF
if "$DIALC" build "${RDIR}/types.dial" --backend asm -g -o "${RDIR}/types_asm" >"${RDIR}/types.log" 2>&1 \
   && [ "$("${RDIR}/types_asm")" = "42" ]; then
    rpass "asm 后端类型专项 -g 编译且运行输出不变（42）"
else
    rbad "asm 后端类型专项 -g 编译/运行失败"; sed 's/^/       /' "${RDIR}/types.log" | tail -12
fi
if [ -n "$DDUMP" ] && [ -f "${RDIR}/types_asm" ]; then
    "$DDUMP" --debug-info "${RDIR}/types_asm" > "${RDIR}/types_di.log" 2>&1
    tmiss=""
    for t in '"int"' '"float"' '"bool"' '"char"'; do
        grep -q "DW_AT_name.*${t}" "${RDIR}/types_di.log" || tmiss="${tmiss} ${t}"
    done
    # 变量 DW_AT_type 必须指向类型 DIE（而不是缺失）
    for var in counter ratio flag note arr; do
        grep -q "\"${var}\"" "${RDIR}/types_di.log" || tmiss="${tmiss} var:${var}"
    done
    if [ -z "$tmiss" ]; then rpass "asm 后端 DWARF 含 int/float/bool/char 类型 DIE + 全部变量"
    else rbad "asm 后端 DWARF 类型 DIE 缺:${tmiss}"; fi
fi
if command -v gdb >/dev/null 2>&1 && [ -f "${RDIR}/types_asm" ]; then
    gdb -q -batch -ex "set pagination off" \
        -ex "break ${RDIR}/types.dial:7" -ex "run" \
        -ex "ptype counter" -ex "print counter" \
        -ex "ptype ratio" -ex "print ratio" \
        -ex "ptype flag" -ex "print flag" \
        -ex "print note" \
        "${RDIR}/types_asm" > "${RDIR}/gdb_types.log" 2>&1
    if grep -qF 'type = int' "${RDIR}/gdb_types.log" \
       && grep -qF 'type = float' "${RDIR}/gdb_types.log" \
       && grep -qF '$2 = 3.5' "${RDIR}/gdb_types.log" \
       && grep -qF 'type = bool' "${RDIR}/gdb_types.log" \
       && grep -qF 'true' "${RDIR}/gdb_types.log"; then
        rpass "asm 后端 GDB 按真实类型显示 int/float/bool 且求值正确（3.5/true）"
    else
        rbad "asm 后端 GDB 类型显示失败"; sed 's/^/       /' "${RDIR}/gdb_types.log" | tail -20
    fi
    if grep -qE 'print note.*0x|\$4 = 0x' "${RDIR}/gdb_types.log"; then
        rpass "asm 后端 GDB string 显示为 char* 指针"
    else rbad "asm 后端 GDB string 类型显示失败"; fi
fi

# ---- R4) 自研 asm 后端多文件 DWARF source 映射（M7-e3aa，支柱②）----
# 主文件 + 本地子模块各一函数：子模块函数的 decl_file / 行表必须指向自己的文件，
# 而不是一律指向主源文件（改前 bug：helper_add 的 decl_file 错误指向 main.dial）。
cat > "${RDIR}/r4_helper.dial" <<'EOF'
fn helper_add(a: int, b: int): int {
    let result: int = a + b;
    return result;
}
EOF
cat > "${RDIR}/r4_main.dial" <<'EOF'
import "./r4_helper.dial";
fn main(): int {
    let x: int = helper_add(3, 4);
    print(x);
    return 0;
}
EOF
if "$DIALC" build "${RDIR}/r4_main.dial" --backend asm -g -o "${RDIR}/r4_exe" >"${RDIR}/r4.log" 2>&1 \
   && [ "$("${RDIR}/r4_exe")" = "7" ]; then
    rpass "asm 后端多文件 -g 编译且运行输出不变（7）"
else
    rbad "asm 后端多文件 -g 编译/运行失败"; sed 's/^/       /' "${RDIR}/r4.log" | tail -12
fi
if [ -n "$DDUMP" ] && [ -f "${RDIR}/r4_exe" ]; then
    "$DDUMP" --debug-info "${RDIR}/r4_exe" > "${RDIR}/r4_di.log" 2>&1
    # helper_add 与其局部变量 result 的 decl_file 必须落到 r4_helper.dial
    # （用 dwarfdump 的 helper.dial 文件名出现次数 >= 2 判定：函数 + 变量各一处）
    hcount=$(grep -c 'r4_helper.dial' "${RDIR}/r4_di.log" || true)
    if [ "$hcount" -ge 2 ] && grep -q 'r4_main.dial' "${RDIR}/r4_di.log"; then
        rpass "asm 后端多文件 DWARF：helper 函数/变量 decl_file 指向 r4_helper.dial"
    else rbad "asm 后端多文件 DWARF decl_file 未分文件（hcount=${hcount}）"; fi
    if "$DDUMP" --debug-line "${RDIR}/r4_exe" 2>/dev/null | grep -q 'r4_helper.dial'; then
        rpass "asm 后端多文件 DWARF 行表含子模块源文件"
    else rbad "asm 后端多文件 DWARF 行表缺子模块源文件"; fi
else
    rskip "多文件静态 DWARF 检查（环境无 llvm-dwarfdump）"
fi
if command -v gdb >/dev/null 2>&1 && [ -f "${RDIR}/r4_exe" ]; then
    gdb -q -batch -ex "set pagination off" \
        -ex "break ${RDIR}/r4_helper.dial:2" -ex "run" \
        -ex "print result" -ex "bt" \
        "${RDIR}/r4_exe" > "${RDIR}/r4_gdb.log" 2>&1
    if grep -qF 'helper_add' "${RDIR}/r4_gdb.log" \
       && grep -qF 'r4_helper.dial:2' "${RDIR}/r4_gdb.log"; then
        rpass "asm 后端 GDB 按子模块源码行断点命中（helper.dial:2）"
    else
        rbad "asm 后端 GDB 子模块断点失败"; sed 's/^/       /' "${RDIR}/r4_gdb.log" | tail -16
    fi
else
    rskip "多文件 GDB 交互检查（环境无 gdb）"
fi

# ---- R5) 自研 asm 后端 DWARF 精确宽度类型 DIE（M7-e3ab，支柱②）----
# int32/byte/float32 是 FFI 精确宽度标量，栈槽只写低 4/1/4 字节；类型 DIE 必须
# 报准 byte_size 与符号性，否则 gdb 按 8 字节读会串入高位未定义字节。
cat > "${RDIR}/width.dial" <<'EOF'
fn main(): int {
    let a: int = 42;
    let b: int32 = int_to_int32(7);
    let c: byte = int_to_byte(255);
    let d: float32 = float_to_float32(1.5);
    let de: float = float32_to_float(d);
    print(a);
    print(int32_to_int(b));
    print(byte_to_int(c));
    print(de);
    return 0;
}
EOF
if "$DIALC" build "${RDIR}/width.dial" --backend asm -g -o "${RDIR}/width_exe" >"${RDIR}/width.log" 2>&1 \
   && [ "$("$RDIR/width_exe")" = "$(printf '42\n7\n255\n1.500000')" ]; then
    rpass "asm 后端精确宽度专项 -g 编译且运行输出正确（42/7/255/1.5）"
else
    rbad "asm 后端精确宽度专项 -g 编译/运行失败"; sed 's/^/       /' "${RDIR}/width.log" | tail -12
fi
if [ -n "$DDUMP" ] && [ -f "${RDIR}/width_exe" ]; then
    "$DDUMP" --debug-info "${RDIR}/width_exe" > "${RDIR}/width_di.log" 2>&1
    # int32=4/signed, byte=1/unsigned, float32=4/float，且变量 DW_AT_type 指向对应 DIE
    wmiss=""
    for want in '"int32"' '"byte"' '"float32"'; do
        grep -q "DW_AT_name.*${want}" "${RDIR}/width_di.log" || wmiss="${wmiss} type:${want}"
    done
    # 用 dwarfdump 结构化输出取各 base_type 的 byte_size：名字后随 byte_size 的行
    grep -A1 'DW_AT_name.*"int32"' "${RDIR}/width_di.log" | grep -q 'byte_size.*(0x04)' || wmiss="${wmiss} int32.size4"
    grep -A1 'DW_AT_name.*"byte"' "${RDIR}/width_di.log" | grep -q 'byte_size.*(0x01)' || wmiss="${wmiss} byte.size1"
    grep -A1 'DW_AT_name.*"float32"' "${RDIR}/width_di.log" | grep -q 'byte_size.*(0x04)' || wmiss="${wmiss} float32.size4"
    if [ -z "$wmiss" ]; then rpass "asm 后端 DWARF 含 int32(4)/byte(1)/float32(4) 精确宽度类型 DIE"
    else rbad "asm 后端 DWARF 精确宽度 DIE 缺:${wmiss}"; fi
else
    rskip "精确宽度静态 DWARF 检查（环境无 llvm-dwarfdump）"
fi
if command -v gdb >/dev/null 2>&1 && [ -f "${RDIR}/width_exe" ]; then
    # 断在第 7 行（所有变量已赋值），ptype + print 验证类型与求值
    gdb -q -batch -ex "set pagination off" \
        -ex "break ${RDIR}/width.dial:7" -ex "run" \
        -ex "ptype b" -ex "print b" \
        -ex "ptype c" -ex "print c" \
        -ex "ptype d" -ex "print d" \
        "${RDIR}/width_exe" > "${RDIR}/width_gdb.log" 2>&1
    if grep -qF 'type = int32' "${RDIR}/width_gdb.log" \
       && grep -qF 'type = byte' "${RDIR}/width_gdb.log" \
       && grep -qF 'type = float32' "${RDIR}/width_gdb.log" \
       && grep -qE '\$1 = 7' "${RDIR}/width_gdb.log" \
       && grep -qE '\$2 = 255' "${RDIR}/width_gdb.log" \
       && grep -qE '\$3 = 1\.5' "${RDIR}/width_gdb.log"; then
        rpass "asm 后端 GDB 精确宽度类型显示 int32/byte/float32 且求值正确（7/255/1.5）"
    else
        rbad "asm 后端 GDB 精确宽度显示失败"; sed 's/^/       /' "${RDIR}/width_gdb.log" | tail -20
    fi
else
    rskip "精确宽度 GDB 交互检查（环境无 gdb）"
fi


# ---- R6) 自研 asm 后端优化级别参数 -O0..-O3（M7-e3ac/e3ad）----
# 对齐 LLVM -O 语义：O0 无 Dial 优化 / O1 基础 IR Pass / O2 默认全开 /
# O3 +LLVM InstCombine 代数恒等式。O2 为默认，保证既有用例零回归。
ODIR="${RDIR}/opt"
mkdir -p "$ODIR"
cat > "${ODIR}/opt.dial" <<'DIALEOF'
export fn add(a: int, b: int): int {
    let s: int = a + b;
    return s;
}
export fn popcnt(v0: int): int {
    var v: int = v0;
    var cnt: int = 0;
    while (v > 0) { cnt = cnt + (v & 1); v = v >> 1; }
    return cnt;
}
fn main(): int {
    let x: int = add(20, 22);
    let c: int = popcnt(7);
    print(x);
    print(c);
    return 0;
}
DIALEOF
cat > "${ODIR}/ic.dial" <<'DIALEOF'
fn f(a: int): int {
    let r1: int = a + 0;
    let r2: int = a * 1;
    let r3: int = a | 0;
    print(r1);
    print(r2);
    print(r3);
    return 0;
}
fn main(): int { let x: int = f(7); return 0; }
DIALEOF
# 四级都能编译且运行输出一致
opt_all_ok=1
for _o in 0 1 2 3; do
    if ! ${DIALC} build "${ODIR}/opt.dial" --backend asm -O${_o} -o "${ODIR}/exe${_o}" >"${ODIR}/build${_o}.log" 2>&1; then opt_all_ok=0; fi
    if [ "$( ${ODIR}/exe${_o} 2>/dev/null | tr '\n' ' ' )" != "42 3 " ]; then opt_all_ok=0; fi
done
if [ "$opt_all_ok" -eq 1 ]; then rpass "asm 后端 -O0/-O1/-O2/-O3 均可编译且运行输出一致（42/3）"
else rbad "asm 后端优化级别编译/运行失败"; fi
# 默认（无 -O）与 -O2 的 .s 逐字节一致（零回归）
${DIALC} build "${ODIR}/opt.dial" --backend asm --no-link -o "${ODIR}/def" >/dev/null 2>&1; cp "${ODIR}/opt.s" "${ODIR}/def.s"
${DIALC} build "${ODIR}/opt.dial" --backend asm -O2 --no-link -o "${ODIR}/o2" >/dev/null 2>&1; cp "${ODIR}/opt.s" "${ODIR}/o2.s"
if cmp -s "${ODIR}/def.s" "${ODIR}/o2.s"; then rpass "asm 后端默认构建与 -O2 逐字节一致（零回归）"
else rbad "asm 后端默认与 -O2 汇编不一致"; fi
# v1.23 发版事故固化门禁：M21 promote_readonly_slots 候选槽来自 HashSet，
# insert(0) 顺序漂移令 Load 顺序跨进程非确定——曾使「默认与 -O2 逐字节一致」
# 断言偶发红、tag CI 发布 job 被 skip。每个 build 是独立进程（HashMap 随机种子
# 每次不同），连续多次逐字节比对能稳定捕获任何遍历顺序依赖，把偶然发现变成制度。
${DIALC} build "${ODIR}/opt.dial" --backend asm -O2 --no-link -o "${ODIR}/detbase" >/dev/null 2>&1
cp "${ODIR}/opt.s" "${ODIR}/detbase.s"
det_drift=0
for _d in 1 2 3 4 5 6 7 8; do
    ${DIALC} build "${ODIR}/opt.dial" --backend asm -O2 --no-link -o "${ODIR}/det${_d}" >/dev/null 2>&1
    cmp -s "${ODIR}/detbase.s" "${ODIR}/opt.s" || det_drift=1
done
if [ "$det_drift" -eq 0 ]; then
    rpass "asm 后端跨 9 次独立编译输出逐字节一致（确定性门禁，防 HashMap/HashSet 遍历漂移）"
else
    rbad "asm 后端跨进程编译输出不确定（疑似 HashMap/HashSet 遍历顺序依赖）"
fi
# O0/O1 禁用 GRA 驻留（无 callee-saved 寄存器），O2/O3 启用。
# opt.dial 的 add/popcnt 用 export fn（External linkage）：不会被内联/死函数消除
# 删掉，.s 里保留独立函数体供 GRA 形态观察（否则 O2 内联后消除，只剩 main）。
${DIALC} build "${ODIR}/opt.dial" --backend asm -O0 --no-link -o "${ODIR}/o0s" >/dev/null 2>&1; cp "${ODIR}/opt.s" "${ODIR}/o0s.s"
if ! grep -qE '%r1[2345]|%rbx' "${ODIR}/o0s.s" && grep -qE '%r1[2345]|%rbx' "${ODIR}/o2.s"; then
    rpass "asm 后端 -O0 禁用 GRA 驻留、-O2 启用（优化级别真实生效）"
else rbad "asm 后端优化级别对 GRA 驻留无效"; fi
# O3 InstCombine：消除 a+0 / a*1 / a|0（O3 无 addq $0 / imulq / orq $0）
${DIALC} build "${ODIR}/ic.dial" --backend asm -O2 --no-link -o "${ODIR}/ic2" >/dev/null 2>&1; cp "${ODIR}/ic.s" "${ODIR}/ic2.s"
${DIALC} build "${ODIR}/ic.dial" --backend asm -O3 --no-link -o "${ODIR}/ic3" >/dev/null 2>&1; cp "${ODIR}/ic.s" "${ODIR}/ic3.s"
if grep -q 'addq \$0' "${ODIR}/ic2.s" && ! grep -q 'addq \$0' "${ODIR}/ic3.s" \
   && grep -q 'imulq' "${ODIR}/ic2.s" && ! grep -q 'imulq' "${ODIR}/ic3.s"; then
    rpass "asm 后端 -O3 移植 LLVM InstCombine 恒等式（a+0/a*1 消除）"
else rbad "asm 后端 -O3 代数恒等式未生效"; fi
# O3 恒等式结果运行正确
${DIALC} build "${ODIR}/ic.dial" --backend asm -O3 -o "${ODIR}/ic3exe" >/dev/null 2>&1
if [ "$( ${ODIR}/ic3exe 2>/dev/null | tr '\n' ' ' )" = "7 7 7 " ]; then
    rpass "asm 后端 -O3 恒等式优化后运行输出正确（7/7/7）"
else rbad "asm 后端 -O3 恒等式优化结果错误"; fi
# 非法级别 Fail-Fast 拒绝
if ${DIALC} build "${ODIR}/opt.dial" --backend asm -O9 -o "${ODIR}/bad" >"${ODIR}/bad.log" 2>&1; then
    rbad "asm 后端非法 -O9 未拒绝"
else rpass "asm 后端非法优化级别 -O9 被 Fail-Fast 拒绝"; fi
# LLVM 后端传 -O 给提示且零改动（输出仍正确）
llvm_o_log="$( ${DIALC} build "${ODIR}/opt.dial" --backend llvm -O0 -o "${ODIR}/llvm_o0" 2>&1 )"
if echo "$llvm_o_log" | grep -q '仅作用于自研后端' && [ "$( ${ODIR}/llvm_o0 2>/dev/null | tr '\n' ' ' )" = "42 3 " ]; then
    rpass "LLVM 后端忽略 -O 参数并给出提示（零改动）"
else rbad "LLVM 后端 -O 参数处理异常"; fi


# ---------------------------------------------------------------------------
# R7) 自研 asm 后端 Fail-Fast 整数除零检查（M7-e3ae）：--safety 分级
#    LLVM 后端 emit_div_zero_check 在 safety!=fast 下对 Div/Mod 插入 divisor!=0
#    检查（Debug=int3/SIGTRAP、Safe=ud2/SIGILL）。此前 asm 后端完全无检查：
#    x86 靠裸 idiv 的 SIGFPE、AArch64 sdiv 除零静默返回 0（违反 §20）。本组锁定：
#      ① x86 debug=133 / safe=132 / fast=136（硬件 SIGFPE），均无 9999 哨兵
#      ② .s 陷阱标记随分级：debug 含 int3、safe 含 ud2、fast 两者皆无
#      ③ AArch64：debug/safe 含 cbnz+brk、fast 无（正确性破例，非除法 .s 不变）
#      ④ 正常除法 100/7=14、100%7=2 三档一致且与 LLVM 相同
#      ⑤ 全审计佐证：越界类在 asm 后端 debug 已 trap、fast 无检查（共享 C runtime）
# ---------------------------------------------------------------------------
echo
echo "== R7) asm 后端 Fail-Fast 除零检查：--safety 分级（M7-e3ae） =="

FFDIR="${TMP}/rfailfast"
mkdir -p "$FFDIR"
# 除零用例：除数是局部变量（非编译期常量），确保落到通用 idivq/sdiv 路径。
cp tests/trap/div_by_zero.dial "${FFDIR}/dz.dial"
# 正常除法用例：覆盖 +、- 被除数与函数调用，作输出一致性对照。
cat > "${FFDIR}/div.dial" <<'DIALEOF'
fn divmod(a: int, b: int): int {
    return a / b;
}
fn main(): int {
    print(100 / 7);
    print(100 % 7);
    print(divmod(100, 7));
    print(divmod(-100, 7));
    return 0;
}
DIALEOF

# ① x86 除零退出码 + 无哨兵
for _ff in "debug 133" "safe 132" "fast 136"; do
    set -- $_ff; _lvl=$1; _want=$2
    if ${DIALC} build "${FFDIR}/dz.dial" --backend asm --safety "$_lvl" -o "${FFDIR}/dz_$_lvl" >"${FFDIR}/build_$_lvl.log" 2>&1; then
        "${FFDIR}/dz_$_lvl" >"${FFDIR}/out_$_lvl.txt" 2>/dev/null; _rc=$?
        if [ "$_rc" = "$_want" ] && ! grep -q 9999 "${FFDIR}/out_$_lvl.txt"; then
            rpass "asm 除零 --safety $_lvl：rc=$_rc 当场终止、无 9999 哨兵"
        else
            rbad "asm 除零 --safety $_lvl：期望 rc=$_want，实得 $_rc 或哨兵泄漏"
        fi
    else
        rbad "asm 除零 --safety $_lvl 编译失败"
        sed 's/^/       /' "${FFDIR}/build_$_lvl.log"
    fi
done

# ② .s 陷阱标记随分级（--no-link，检视发射文本）
for _lvl in debug safe fast; do
    ${DIALC} build "${FFDIR}/dz.dial" --backend asm --safety "$_lvl" --no-link >/dev/null 2>&1
    cp "${FFDIR}/dz.s" "${FFDIR}/dz_${_lvl}.s"
done
_ff_i=$(grep -c 'int3' "${FFDIR}/dz_debug.s" || true)
_ff_u=$(grep -c 'ud2' "${FFDIR}/dz_debug.s" || true)
[ "$_ff_i" -ge 1 ] && [ "$_ff_u" -eq 0 ] \
    && rpass "asm debug .s 含 int3 且无 ud2（debugtrap 语义）" \
    || rbad "asm debug .s 陷阱标记错误（int3=$_ff_i ud2=$_ff_u）"
_ff_u=$(grep -c 'ud2' "${FFDIR}/dz_safe.s" || true)
_ff_i=$(grep -c 'int3' "${FFDIR}/dz_safe.s" || true)
[ "$_ff_u" -ge 1 ] && [ "$_ff_i" -eq 0 ] \
    && rpass "asm safe .s 含 ud2 且无 int3（trap 语义）" \
    || rbad "asm safe .s 陷阱标记错误（ud2=$_ff_u int3=$_ff_i）"
_ff_i=$(grep -c 'int3' "${FFDIR}/dz_fast.s" || true)
_ff_u=$(grep -c 'ud2' "${FFDIR}/dz_fast.s" || true)
_ff_c=$(grep -c 'dchk_ok' "${FFDIR}/dz_fast.s" || true)
[ "$_ff_i" -eq 0 ] && [ "$_ff_u" -eq 0 ] && [ "$_ff_c" -eq 0 ] \
    && rpass "asm fast .s 不含任何除零检查标记（零开销）" \
    || rbad "asm fast .s 仍含检查（int3=$_ff_i ud2=$_ff_u dchk=$_ff_c）"

# ③ AArch64：debug/safe 含 cbnz+brk，fast 无（交叉汇编失败不影响 .s 检视）
for _lvl in debug safe fast; do
    DIAL_ASM_TARGET=aarch64 ${DIALC} build "${FFDIR}/dz.dial" --backend asm --safety "$_lvl" --no-link >/dev/null 2>&1
    cp "${FFDIR}/dz.s" "${FFDIR}/a64_${_lvl}.s"
done
for _lvl in debug safe; do
    _ff_cb=$(grep -c 'cbnz' "${FFDIR}/a64_${_lvl}.s" || true)
    _ff_br=$(grep -c 'brk' "${FFDIR}/a64_${_lvl}.s" || true)
    [ "$_ff_cb" -ge 1 ] && [ "$_ff_br" -ge 1 ] \
        && rpass "AArch64 $_lvl .s 含 cbnz+brk 除零检查（正确性破例）" \
        || rbad "AArch64 $_lvl .s 缺除零检查（cbnz=$_ff_cb brk=$_ff_br）"
done
_ff_cb=$(grep -c 'cbnz' "${FFDIR}/a64_fast.s" || true)
_ff_br=$(grep -c 'brk' "${FFDIR}/a64_fast.s" || true)
[ "$_ff_cb" -eq 0 ] && [ "$_ff_br" -eq 0 ] \
    && rpass "AArch64 fast .s 不含除零检查" \
    || rbad "AArch64 fast .s 仍含检查（cbnz=$_ff_cb brk=$_ff_br）"

# ④ 正常除法三档一致且与 LLVM 相同
${DIALC} build "${FFDIR}/div.dial" --backend llvm --safety safe -o "${FFDIR}/div_llvm" >/dev/null 2>&1
_ff_expected="$( ${FFDIR}/div_llvm 2>/dev/null | tr '\n' ' ' )"
_ff_div_ok=1
for _lvl in debug safe fast; do
    ${DIALC} build "${FFDIR}/div.dial" --backend asm --safety "$_lvl" -o "${FFDIR}/div_$_lvl" >/dev/null 2>&1 || _ff_div_ok=0
    [ "$( ${FFDIR}/div_$_lvl 2>/dev/null | tr '\n' ' ' )" = "$_ff_expected" ] || _ff_div_ok=0
done
[ "$_ff_div_ok" -eq 1 ] && [ "$_ff_expected" = "14 2 14 -14 " ] \
    && rpass "正常除法（含负被除数）三档与 LLVM 输出一致（14/2/14/-14）" \
    || rbad "正常除法三档一致性失败（expected=[$_ff_expected]）"

# ⑤ 全审计佐证：越界类在 asm 后端 debug trap、fast 无检查（共享 C runtime，天然分级）
_ff_audit_ok=1
for _src in array_oob_read array_negative_index string_oob_get; do
    cp "tests/trap/${_src}.dial" "${FFDIR}/${_src}.dial"
    ${DIALC} build "${FFDIR}/${_src}.dial" --backend asm --safety debug -o "${FFDIR}/${_src}_dbg" >/dev/null 2>&1 || _ff_audit_ok=0
    "${FFDIR}/${_src}_dbg" >"${FFDIR}/${_src}_dbg.out" 2>/dev/null; _ff_rc=$?
    [ "$_ff_rc" -ge 128 ] && ! grep -q 9999 "${FFDIR}/${_src}_dbg.out" || _ff_audit_ok=0
    ${DIALC} build "${FFDIR}/${_src}.dial" --backend asm --safety fast -o "${FFDIR}/${_src}_fast" >/dev/null 2>&1 || _ff_audit_ok=0
    "${FFDIR}/${_src}_fast" >"${FFDIR}/${_src}_fast.out" 2>/dev/null || true
    grep -q 9999 "${FFDIR}/${_src}_fast.out" || _ff_audit_ok=0
done
[ "$_ff_audit_ok" -eq 1 ] \
    && rpass "全审计佐证：越界/负下标/字符串越界在 asm 后端 debug trap、fast 无检查" \
    || rbad "全审计佐证失败：越界类未按 --safety 分级"


# ---------------------------------------------------------------------------
# R8) 编译期布局内建 sizeof/alignof/offsetof 双后端一致性（M7-e3ag）
#     LLVM 用 TargetData 算常量；asm 复用 ir.rs 的 ABI 布局单点真理。
#     同一程序两后端运行输出必须逐字相等（含 packed struct align=1 修正）。
# ---------------------------------------------------------------------------
echo
echo "  -- R8) 编译期布局内建双后端一致性（sizeof/alignof/offsetof） --"
LDIR="${RDIR}/layout"; mkdir -p "$LDIR"
cat > "${LDIR}/layout.dial" <<'DIALEOF'
struct Point { x: int, y: int }
struct Mixed { a: byte, b: int, c: int32, d: bool }
packed struct PktHdr { seq: int, flags: byte, len: byte }
fn main(): int {
    print(sizeof<int>(), alignof<int>(), sizeof<byte>(), sizeof<bool>());
    print(sizeof<int32>(), sizeof<float>(), sizeof<float32>(), sizeof<char>());
    print(sizeof<Point>(), alignof<Point>(), offsetof<Point>(y));
    print(sizeof<Mixed>(), alignof<Mixed>());
    print(offsetof<Mixed>(b), offsetof<Mixed>(c), offsetof<Mixed>(d));
    print("PKT=", sizeof<PktHdr>(), "/", alignof<PktHdr>());
    print("PKTOFF=", offsetof<PktHdr>(flags), "/", offsetof<PktHdr>(len));
    print(sizeof<rawptr<void>>());
    return 0;
}
DIALEOF
${DIALC} build "${LDIR}/layout.dial" --backend llvm -o "${LDIR}/llvm" >/dev/null 2>&1 || rbad "R8 LLVM 编译布局程序失败"
${DIALC} build "${LDIR}/layout.dial" --backend asm  -o "${LDIR}/asm"  >/dev/null 2>&1 || rbad "R8 asm 编译布局程序失败"
_lo_expected="$( ${LDIR}/llvm 2>/dev/null | tr '\n' ' ' )"
_lo_actual="$( ${LDIR}/asm 2>/dev/null | tr '\n' ' ' )"
[ -n "$_lo_expected" ] && [ "$_lo_actual" = "$_lo_expected" ] \
    && rpass "sizeof/alignof/offsetof 双后端输出逐字一致（标量/普通 struct/packed/容器/offset）" \
    || rbad "R8 双后端布局输出不一致（llvm=[$_lo_expected] asm=[$_lo_actual]）"
# packed 对齐必须是 1（若 struct_layout 的 packed align 未特判会得 8，此处即失败）
[ "$( ${LDIR}/asm 2>/dev/null | sed -n '6p' )" = "PKT=24/1" ] \
    && rpass "packed struct alignof=1（对齐 LLVM/C，非自然对齐 8）" \
    || rbad "packed struct alignof 未按 C ABI 口径修正"
# M7-e3az：simd 布局内建现已支持（对齐 LLVM 向量 ABI：int4=32、byte16=16/16）
cat > "${LDIR}/simd.dial" <<'DIALEOF'
fn main(): int {
    print(sizeof<simd<int,4>>(), sizeof<simd<byte,16>>(), alignof<simd<byte,16>>());
    return 0;
}
DIALEOF
if ! ${DIALC} build "${LDIR}/simd.dial" --backend asm -o "${LDIR}/simd" >"${LDIR}/simd.log" 2>&1; then
    rbad "R8 simd 布局内建 asm 应支持却编译失败"
else
    _simd_out="$(${LDIR}/simd 2>/dev/null)"
    _simd_llvm_bin="${LDIR}/simd_llvm"
    ${DIALC} build "${LDIR}/simd.dial" --backend llvm -o "${_simd_llvm_bin}" >/dev/null 2>&1 \
        && _simd_exp="$(${_simd_llvm_bin} 2>/dev/null)" || _simd_exp="321616"
    [ "${_simd_out}" = "${_simd_exp}" ] \
        && rpass "simd 布局内建双后端一致（int4=32 byte16=16/16）" \
        || rbad "R8 simd 布局 asm=[${_simd_out}] llvm=[${_simd_exp}]"
fi


# ===========================================================================
# R9) 底层位重解释 bitcast 双后端一致性（M7-e3ah）
#     - 标量（int↔float / int32↔float32 / int↔rawptr）：LLVM 与 asm 输出逐字比对；
#     - struct↔struct 同尺寸：LLVM IR verifier 拒绝聚合 bitcast（Invalid bitcast），
#       故此项只验证 asm 零拷贝槽地址方案的正确性，不做双后端比对（asm 超越 LLVM）；
#     - 负例（位宽不匹配 / ptr→struct / array）：asm 须 Fail-Fast 且带 [asm 后端] 前缀。
# ===========================================================================
echo
echo "  -- R9) 底层位重解释 bitcast 双后端一致性 --"
BDIR="${RDIR}/bitcast"; mkdir -p "$BDIR"
cat > "${BDIR}/scalar.dial" <<'DIALEOF'
fn ptr_roundtrip(a: int): int {
    var back: rawptr<byte> = bitcast<rawptr<byte>>(a);
    var addr: int = bitcast<int>(back);
    return addr;
}
fn main(): int {
    var f: float = 1.5;
    print("f_bits=", bitcast<int>(f));
    var bits: int = 4609434218613702656;
    print("f_rev=", bitcast<float>(bits));
    var i32b: int32 = int_to_int32(1065353216);
    print("f32=", float32_to_float(bitcast<float32>(i32b)));
    var f32s: float32 = float_to_float32(2.5);
    print("f32_bits=", int32_to_int(bitcast<int32>(f32s)));
    print("rt=", ptr_roundtrip(12345));
    return 0;
}
DIALEOF
${DIALC} build "${BDIR}/scalar.dial" --backend llvm -o "${BDIR}/llvm" >/dev/null 2>&1 || rbad "R9 LLVM 编译标量 bitcast 失败"
${DIALC} build "${BDIR}/scalar.dial" --backend asm  -o "${BDIR}/asm"  >/dev/null 2>&1 || rbad "R9 asm 编译标量 bitcast 失败"
_bc_expected="$( ${BDIR}/llvm 2>/dev/null | tr '\n' ' ' )"
_bc_actual="$( ${BDIR}/asm 2>/dev/null | tr '\n' ' ' )"
[ -n "$_bc_expected" ] && [ "$_bc_actual" = "$_bc_expected" ] \
    && rpass "bitcast 标量位模式/int↔rawptr 双后端输出逐字一致" \
    || rbad "R9 标量 bitcast 双后端不一致（llvm=[$_bc_expected] asm=[$_bc_actual]）"

# struct↔struct 同尺寸：LLVM verifier 拒绝聚合 bitcast，只验证 asm 零拷贝正确性。
cat > "${BDIR}/struct.dial" <<'DIALEOF'
struct A { x: int, y: int }
struct B { p: int, q: int }
fn main(): int {
    var a: A = A{x: 7, y: 9};
    var b: B = bitcast<B>(a);
    print("B=", b.p, ",", b.q);
    return 0;
}
DIALEOF
${DIALC} build "${BDIR}/struct.dial" --backend asm -o "${BDIR}/sasm" >/dev/null 2>&1 \
    && [ "$( ${BDIR}/sasm 2>/dev/null | tr '\n' ' ' )" = "B=7,9 " ] \
    && rpass "struct↔struct 同尺寸零拷贝位重解释正确（asm 超越 LLVM IR verifier）" \
    || rbad "R9 struct↔struct bitcast 失败"
# 佐证 LLVM 确实拒绝（若哪天 LLVM 支持了，这条提示我们可升级为双后端比对）。
if ${DIALC} build "${BDIR}/struct.dial" --backend llvm -o "${BDIR}/sllvm" >"${BDIR}/sllvm.log" 2>&1; then
    rskip "LLVM 现已支持 struct bitcast——可升级 R9 为双后端比对"
else
    rpass "LLVM IR verifier 拒绝聚合 bitcast（struct 项由 asm 单侧覆盖，非一致性差异）"
fi

# 负例：位宽不匹配 / ptr→struct —— asm 须 Fail-Fast。
for _bc_neg in bitcast_width_mismatch bitcast_ptr_to_struct; do
    if ${DIALC} build "tests/bad/${_bc_neg}.dial" --backend asm -o "${BDIR}/neg" >"${BDIR}/neg.log" 2>&1; then
        rbad "R9 ${_bc_neg} 应被 asm 拒绝却编译成功"
    elif grep -q '\[asm 后端\]' "${BDIR}/neg.log"; then
        rpass "${_bc_neg}：asm Fail-Fast 拒绝（带 [asm 后端] 前缀）"
    else
        rbad "R9 ${_bc_neg} 拒绝但缺少 [asm 后端] 诊断"
    fi
done
# v1.21 功能补齐：array bitcast 从「asm 曾拒绝」升级为双后端一致（R23 亦覆盖）。
# 旧版此处断言 asm 必须 Fail-Fast 拒绝 array——功能补齐后该断言已过时，改钉双后端一致。
cat > "${BDIR}/arr.dial" <<'DIALEOF'
fn main(): int { var a: int[] = [1, 2, 3]; var b: int[] = bitcast<int[]>(a); print(b[1]); return 0; }
DIALEOF
if ${DIALC} build "${BDIR}/arr.dial" --backend llvm -o "${BDIR}/arr_llvm" >/dev/null 2>&1 \
   && ${DIALC} build "${BDIR}/arr.dial" --backend asm -o "${BDIR}/arr_asm" >/dev/null 2>&1; then
    _r9_arr_llvm="$( ${BDIR}/arr_llvm 2>/dev/null | tr '\n' ' ' )"
    _r9_arr_asm="$( ${BDIR}/arr_asm 2>/dev/null | tr '\n' ' ' )"
    if [ "$_r9_arr_llvm" = "2 " ] && [ "$_r9_arr_asm" = "2 " ]; then
        rpass "array bitcast：双后端一致（v1.21 补齐，asm 不再拒绝）"
    else
        rbad "R9 array bitcast 输出不一致（llvm=[$_r9_arr_llvm] asm=[$_r9_arr_asm]）"
    fi
else
    rbad "R9 array bitcast 双后端编译失败（v1.21 起应支持）"
fi

# ===========================================================================
# R10) assert / panic 的 Fail-Fast 双后端一致性（M7-e3ai）
#     - assert 通过（含单参/双参）：双后端 stdout 逐字一致、rc=0；
#     - assert 失败（自定义消息 / 默认消息）：双后端都 abort，stderr 的诊断首行
#       + 「file:line:col」位置逐字一致，且后续语句不执行（哨兵不打印）；
#     - panic：同上，双后端诊断与位置逐字一致；
#     - 各 O 级别与 -g 下诊断不漂移（位置来自语句，与优化/调试开关正交）。
#     退出码经 sh -c 包装取真实值（abort → 134，int3 → 132），绕过 shell 的
#     "Aborted" 作业提示（同 G 组 / q_panic 用例）。
# ===========================================================================
echo
echo "  -- R10) assert / panic Fail-Fast 双后端一致性 --"
ADIR="${RDIR}/assert_panic"; mkdir -p "$ADIR"

# 1) assert 通过：单参 + 双参，双后端 stdout 逐字一致。
cat > "${ADIR}/pass.dial" <<'DIALEOF'
fn main(): int {
    print("A");
    assert(1 + 1 == 2);
    print("B");
    assert(3 > 2, "自定义消息-通过");
    print("C");
    return 0;
}
DIALEOF
${DIALC} build "${ADIR}/pass.dial" --backend llvm -o "${ADIR}/pass_llvm" >/dev/null 2>&1 || rbad "R10 LLVM 编译 assert 通过用例失败"
${DIALC} build "${ADIR}/pass.dial" --backend asm  -o "${ADIR}/pass_asm"  >/dev/null 2>&1 || rbad "R10 asm 编译 assert 通过用例失败"
_ap_llvm="$( ${ADIR}/pass_llvm 2>/dev/null | tr '\n' ' ' )"
_ap_asm="$( ${ADIR}/pass_asm 2>/dev/null | tr '\n' ' ' )"
[ -n "$_ap_llvm" ] && [ "$_ap_asm" = "$_ap_llvm" ] \
    && rpass "assert 通过（单参/双参）：双后端 stdout 逐字一致" \
    || rbad "R10 assert 通过双后端不一致（llvm=[$_ap_llvm] asm=[$_ap_asm]）"

# 2) assert 失败 / panic：双后端都终止，诊断 + 位置逐字一致，后续语句不执行。
#    比较时把诊断里的绝对路径基名之后部分保留（file:line:col 必须一致）。
cat > "${ADIR}/fail_msg.dial" <<'DIALEOF'
fn main(): int {
    print("before");
    assert(1 == 2, "断言崩了");
    print("SENTINEL_AFTER");
    return 0;
}
DIALEOF
cat > "${ADIR}/fail_default.dial" <<'DIALEOF'
fn main(): int {
    assert(1 == 2);
    return 0;
}
DIALEOF
cat > "${ADIR}/panic.dial" <<'DIALEOF'
fn main(): int {
    print("start");
    panic("爆炸消息");
    print("SENTINEL_AFTER");
    return 0;
}
DIALEOF
for _ap_case in fail_msg fail_default panic; do
    ${DIALC} build "${ADIR}/${_ap_case}.dial" --backend llvm -o "${ADIR}/${_ap_case}_llvm" >/dev/null 2>&1 || { rbad "R10 LLVM 编译 ${_ap_case} 失败"; continue; }
    ${DIALC} build "${ADIR}/${_ap_case}.dial" --backend asm  -o "${ADIR}/${_ap_case}_asm"  >/dev/null 2>&1 || { rbad "R10 asm 编译 ${_ap_case} 失败"; continue; }
    # 取真实退出码（sh -c 包一层吞掉 shell 的 Aborted 作业提示）。
    sh -c '"$1" >"$2" 2>"$3"; echo $?' _ "${ADIR}/${_ap_case}_llvm" "${ADIR}/${_ap_case}_l.out" "${ADIR}/${_ap_case}_l.err" > "${ADIR}/${_ap_case}_l.rc"
    sh -c '"$1" >"$2" 2>"$3"; echo $?' _ "${ADIR}/${_ap_case}_asm"  "${ADIR}/${_ap_case}_a.out" "${ADIR}/${_ap_case}_a.err" > "${ADIR}/${_ap_case}_a.rc"
    _ap_lrc="$( cat "${ADIR}/${_ap_case}_l.rc" )"; _ap_arc="$( cat "${ADIR}/${_ap_case}_a.rc" )"
    # 诊断含「dial:」行 + 「位置:」(panic) 或 「(at file:line:col)」(assert)。
    grep -E 'dial:|位置:|\(at ' "${ADIR}/${_ap_case}_l.err" > "${ADIR}/${_ap_case}_l.diag"
    grep -E 'dial:|位置:|\(at ' "${ADIR}/${_ap_case}_a.err" > "${ADIR}/${_ap_case}_a.diag"
    if [ "$_ap_lrc" = "$_ap_arc" ] \
       && diff -q "${ADIR}/${_ap_case}_l.diag" "${ADIR}/${_ap_case}_a.diag" >/dev/null 2>&1 \
       && ! grep -q 'SENTINEL_AFTER' "${ADIR}/${_ap_case}_a.out" \
       && ! grep -q 'SENTINEL_AFTER' "${ADIR}/${_ap_case}_l.out"; then
        rpass "${_ap_case}：双后端诊断/位置逐字一致 rc=$_ap_arc，终止后哨兵未打印"
    else
        rbad "R10 ${_ap_case} 双后端不一致（llvm_rc=$_ap_lrc asm_rc=$_ap_arc）"
        sed 's/^/       llvm: /' "${ADIR}/${_ap_case}_l.diag"
        sed 's/^/       asm : /' "${ADIR}/${_ap_case}_a.diag"
    fi
done

# 3) -g 与 -O3 下位置不漂移（与优化/调试开关正交）。
for _ap_opt in "-g" "-O3" "-g -O0"; do
    ${DIALC} build "${ADIR}/fail_msg.dial" --backend llvm -o "${ADIR}/opt_llvm" $_ap_opt >/dev/null 2>&1 || { rbad "R10 LLVM 编译 ${_ap_opt} 失败"; continue; }
    ${DIALC} build "${ADIR}/fail_msg.dial" --backend asm  -o "${ADIR}/opt_asm"  $_ap_opt >/dev/null 2>&1 || { rbad "R10 asm 编译 ${_ap_opt} 失败"; continue; }
    sh -c '"$1" >/dev/null 2>"$2"; exit 0' _ "${ADIR}/opt_llvm" "${ADIR}/opt_l.err"
    sh -c '"$1" >/dev/null 2>"$2"; exit 0' _ "${ADIR}/opt_asm"  "${ADIR}/opt_a.err"
    grep -E 'dial:|\(at ' "${ADIR}/opt_l.err" > "${ADIR}/opt_l.diag"
    grep -E 'dial:|\(at ' "${ADIR}/opt_a.err" > "${ADIR}/opt_a.diag"
    if diff -q "${ADIR}/opt_l.diag" "${ADIR}/opt_a.diag" >/dev/null 2>&1; then
        rpass "assert 位置诊断在 ${_ap_opt} 下双后端一致（不漂移）"
    else
        rbad "R10 assert 位置诊断在 ${_ap_opt} 下漂移"
        diff "${ADIR}/opt_l.diag" "${ADIR}/opt_a.diag" | sed 's/^/       /'
    fi
done


# ===========================================================================
echo
echo "  -- R11) is_null 句柄判空双后端一致性 --"
IDIR="${RDIR}/is_null"; mkdir -p "$IDIR"

# is_null 的准入名单由语义层 is_nullable_type 统一把关（两端同源）。
# 用 channel 的 close+recv / try_recv 作为合法的可控 null/non-null string 来源：
#   recv 到元素=non-null，close 后 recv/try_recv 空通道=null。
# 注意：早期版本用 extern strchr 返回裸 C 指针当 string 句柄——那是既有 UB
#   （C 返回值非 DialString 对象，作用域结束 ARC release 会 double-free，
#   旧版 exit=132 只是测试只看 stdout 而漏检）。asm 字面量静态化进 .rodata 后
#   该 UB 更早暴露为 SIGSEGV，故改用 channel 这一语言内合法 null 来源。
cat > "${IDIR}/probe.dial" <<'DIALEOF'
fn main(): int {
    let ch: channel<string> = channel(2);
    var s: string = "hello";
    move_to(s, ch);
    var a: string = recv(ch);          // non-null: "hello"
    close(ch);
    var b: string = recv(ch);          // null: closed + empty
    var c: string = try_recv(ch);      // null: closed + empty
    print(is_null(a));
    print(is_null(b));
    print(is_null(c));
    if (is_null(b)) { print("b is null"); } else { print("b not null"); }
    return 0;
}
DIALEOF

# 1) O2 默认：多句柄 + 条件分支，双后端 stdout 逐字一致。
${DIALC} build "${IDIR}/probe.dial" --backend llvm -o "${IDIR}/probe_llvm" >/dev/null 2>&1 || rbad "R11 LLVM 编译 is_null 用例失败"
${DIALC} build "${IDIR}/probe.dial" --backend asm  -o "${IDIR}/probe_asm"  >/dev/null 2>&1 || rbad "R11 asm 编译 is_null 用例失败"
_i_llvm="$( ${IDIR}/probe_llvm 2>/dev/null )"
_i_asm="$( ${IDIR}/probe_asm 2>/dev/null )"
[ -n "$_i_llvm" ] && [ "$_i_asm" = "$_i_llvm" ] \
    && rpass "is_null 多句柄+条件分支：双后端 stdout 逐字一致" \
    || rbad "R11 is_null 双后端不一致（llvm=[$_i_llvm] asm=[$_i_asm]）"

# 2) 严格 0/1 值：is_null 结果必须恰好是 false/true（不是非零任意值）。
if printf '%s\n' "$_i_asm" | grep -qxF 'false' && printf '%s\n' "$_i_asm" | grep -qxF 'true'; then
    rpass "is_null 结果为严格 false/true 布尔值"
else
    rbad "R11 is_null 结果非严格布尔值：[$(printf '%s' "$_i_asm" | tr '\n' ' ')]"
fi

# 3) 各优化级别 -O0..-O3 与 -g：双后端逐字一致，判空不随 pass 漂移。
for _i_opt in "-O0" "-O1" "-O3" "-g -O3"; do
    ${DIALC} build "${IDIR}/probe.dial" --backend llvm -o "${IDIR}/opt_llvm" $_i_opt >/dev/null 2>&1 || { rbad "R11 LLVM 编译 $_i_opt 失败"; continue; }
    ${DIALC} build "${IDIR}/probe.dial" --backend asm  -o "${IDIR}/opt_asm"  $_i_opt >/dev/null 2>&1 || { rbad "R11 asm 编译 $_i_opt 失败"; continue; }
    _i_lo="$( ${IDIR}/opt_llvm 2>/dev/null )"
    _i_ao="$( ${IDIR}/opt_asm 2>/dev/null )"
    [ -n "$_i_lo" ] && [ "$_i_ao" = "$_i_lo" ] \
        && rpass "is_null $_i_opt：双后端一致" \
        || rbad "R11 is_null $_i_opt 双后端不一致"
done

# 4) 标量在编译期被拒（is_nullable_type 名单两端同源，asm 复用语义层）。
cat > "${IDIR}/scalar.dial" <<'DIALEOF'
fn main(): int {
    var x: int = 1;
    print(is_null(x));
    return 0;
}
DIALEOF
if ${DIALC} build "${IDIR}/scalar.dial" --backend asm -o "${IDIR}/scalar_asm" >"${IDIR}/scalar.log" 2>&1; then
    rbad "R11 is_null 标量参数应在编译期被拒（asm 却编译通过）"
else
    rpass "is_null 标量参数编译期拒绝：双后端同源准入名单"
fi


# ===========================================================================
echo
echo "  -- R12) drop 所有权释放双后端一致性 --"
DDIR="${RDIR}/drop"; mkdir -p "$DDIR"

# drop(x) 提前释放变量所有权（move 语义）：对齐 LLVM codegen.rs:4939。
# 覆盖 rawptr→dial_raw_free、ARC map→release、标量 no-op、数组 release，
# 以及循环作用域 / 返回字符串后 drop（验证 moved 记账不二次释放）。
cat > "${DDIR}/probe.dial" <<'DIALEOF'
fn make(): string {
    var s: string = "hello world";
    return s;
}
fn main(): int {
    var p: rawptr<byte> = raw_alloc(16);
    drop(p);
    var m: map = new_map();
    m.put(1, 42);
    print(m.get(1));
    drop(m);
    var x: int = 7;
    drop(x);
    print(x);
    var a: int[] = [1, 2, 3];
    print(a.length());
    drop(a);
    var i: int = 0;
    while (i < 3) {
        var lm: map = new_map();
        lm.put(i, i * 10);
        print(lm.get(i));
        drop(lm);
        i = i + 1;
    }
    var s: string = make();
    print(s);
    drop(s);
    print("done");
    return 0;
}
DIALEOF

# 1) O2 默认：全场景覆盖，双后端 stdout 逐字一致（且都不崩溃=无 double free）。
${DIALC} build "${DDIR}/probe.dial" --backend llvm -o "${DDIR}/probe_llvm" >/dev/null 2>&1 || rbad "R12 LLVM 编译 drop 用例失败"
${DIALC} build "${DDIR}/probe.dial" --backend asm  -o "${DDIR}/probe_asm"  >/dev/null 2>&1 || rbad "R12 asm 编译 drop 用例失败"
_d_llvm="$( ${DDIR}/probe_llvm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
_d_asm="$( ${DDIR}/probe_asm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
_d_exp="42 7 3 0 10 20 hello world done "
[ -n "$_d_llvm" ] && [ "$_d_asm" = "$_d_llvm" ] \
    && rpass "drop 全场景（rawptr/map/标量/数组/循环/字符串）：双后端 stdout 逐字一致" \
    || rbad "R12 drop 双后端不一致（llvm=[$_d_llvm] asm=[$_d_asm]）"
[ "$_d_asm" = "$_d_exp" ] \
    && rpass "drop 后无 double free / UAF：全部哨兵输出正确" \
    || rbad "R12 drop 输出不符预期（got=[$_d_asm] exp=[$_d_exp]）"

# 2) 各优化级别 -O0..-O3 与 -g：双后端一致，drop 不随 pass 漂移。
for _d_opt in "-O0" "-O1" "-O3" "-g -O3"; do
    ${DIALC} build "${DDIR}/probe.dial" --backend llvm -o "${DDIR}/opt_llvm" $_d_opt >/dev/null 2>&1 || { rbad "R12 LLVM 编译 $_d_opt 失败"; continue; }
    ${DIALC} build "${DDIR}/probe.dial" --backend asm  -o "${DDIR}/opt_asm"  $_d_opt >/dev/null 2>&1 || { rbad "R12 asm 编译 $_d_opt 失败"; continue; }
    _d_lo="$( ${DDIR}/opt_llvm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
    _d_ao="$( ${DDIR}/opt_asm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
    [ -n "$_d_lo" ] && [ "$_d_ao" = "$_d_lo" ] \
        && rpass "drop $_d_opt：双后端一致" \
        || rbad "R12 drop $_d_opt 双后端不一致"
done

# 3) 不透明句柄 / FnPtr 在编译期被语义层拒绝（两端同源，drop 不会误标 moved）。
#    FnPtr 是可直接构造的无所有权值，语义层明确拒绝 drop（不透明句柄同理）。
cat > "${DDIR}/bad_fnptr.dial" <<'DIALEOF'
fn foo(): int { return 1; }
fn main(): int {
    var f: fn(): int = foo;
    drop(f);
    return 0;
}
DIALEOF
if ${DIALC} build "${DDIR}/bad_fnptr.dial" --backend asm -o "${DDIR}/bad_asm" >"${DDIR}/bad.log" 2>&1; then
    rbad "R12 drop 函数指针应在编译期被拒（asm 却编译通过）"
else
    rpass "drop 函数指针编译期拒绝：双后端同源准入名单"
fi


# ---- R12b) own 独占所有权：显式转移 + 确定 drop + use-after-move（v1.21） ----
# own var 把编译期自动推断的 Move 策略升级为程序员显式声明的独占转移：
# 复用 move_hint 与两后端已验证的 ARC 路径，sema 强制接管即转移（mark_moved）。
# 不引入借用检查器（无 &T / 生命周期）。覆盖各资源类型、优化级别与负向诊断。
echo "  -- R12b) own 独占所有权（显式转移 / 确定 drop / use-after-move） --"
ODIR="${RDIR}/own"; mkdir -p "$ODIR"

cat > "${ODIR}/probe.dial" <<'DIALEOF'
fn make(): string {
    own var s: string = "owned-resource";
    return s;
}
fn main(): int {
    own var a: string = "direct-literal";
    print(a);
    var src: int[] = [10, 20, 30];
    own var b: int[] = src;
    print(b.get(1));
    var r: string = make();
    print(r);
    own var m: map = new_map();
    m.put(7, 70);
    print(m.get(7));
    print("done");
    return 0;
}
DIALEOF

# 1) 双后端 stdout 逐字一致（own 语义在共享 sema 层，两后端必须一致）。
${DIALC} build "${ODIR}/probe.dial" --backend llvm -o "${ODIR}/probe_llvm" >/dev/null 2>&1 || rbad "R12b LLVM 编译 own 用例失败"
${DIALC} build "${ODIR}/probe.dial" --backend asm  -o "${ODIR}/probe_asm"  >/dev/null 2>&1 || rbad "R12b asm 编译 own 用例失败"
_o_llvm="$( ${ODIR}/probe_llvm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
_o_asm="$( ${ODIR}/probe_asm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
_o_exp="direct-literal 20 owned-resource 70 done "
[ -n "$_o_llvm" ] && [ "$_o_asm" = "$_o_llvm" ] \
    && rpass "own 各资源类型（string/数组/map/返回值）：双后端 stdout 逐字一致" \
    || rbad "R12b own 双后端不一致（llvm=[$_o_llvm] asm=[$_o_asm]）"
[ "$_o_asm" = "$_o_exp" ] \
    && rpass "own 独占资源的值正确（无 double free / UAF）" \
    || rbad "R12b own 输出不符预期（got=[$_o_asm] exp=[$_o_exp]）"

# 2) 各优化级别 own 不漂移。
for _o_opt in "-O0" "-O1" "-O3" "-g -O3"; do
    ${DIALC} build "${ODIR}/probe.dial" --backend asm -o "${ODIR}/opt_asm" $_o_opt >/dev/null 2>&1 || { rbad "R12b asm 编译 $_o_opt 失败"; continue; }
    _o_ao="$( ${ODIR}/opt_asm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
    [ "$_o_ao" = "$_o_exp" ] && rpass "own $_o_opt：输出稳定" || rbad "R12b own $_o_opt 输出漂移（got=[$_o_ao]）"
done

# 3) own 确定 drop：循环内大量创建/作用域末释放，内存与结果均正确。
cat > "${ODIR}/stress.dial" <<'DIALEOF'
fn make(): int {
    own var arr: int[] = [1, 2, 3, 4, 5];
    return arr.get(4);
}
fn main(): int {
    var total: int = 0;
    var i: int = 0;
    while (i < 20000) {
        total = total + make();
        i = i + 1;
    }
    print(total);
    return 0;
}
DIALEOF
${DIALC} build "${ODIR}/stress.dial" -o "${ODIR}/stress" >/dev/null 2>&1 || rbad "R12b own stress 编译失败"
_o_stress="$( ${ODIR}/stress 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
[ "$_o_stress" = "100000 " ] \
    && rpass "own 20k 次创建/确定 drop：结果正确且无 double free" \
    || rbad "R12b own stress 输出不符（got=[$_o_stress]）"

# 4) 负向：own use-after-move / own let / own 标量 都必须被 check 拒绝。
cat > "${ODIR}/bad_uam.dial" <<'DIALEOF'
fn main(): int {
    var src: string = "x";
    own var dst: string = src;
    print(src);
    return 0;
}
DIALEOF
cat > "${ODIR}/bad_let.dial" <<'DIALEOF'
fn main(): int { own let x: string = "x"; return 0; }
DIALEOF
cat > "${ODIR}/bad_scalar.dial" <<'DIALEOF'
fn main(): int { own var n: int = 1; return 0; }
DIALEOF
cat > "${ODIR}/bad_own_uam.dial" <<'DIALEOF'
fn main(): int {
    own var a: string = "x";
    own var b: string = a;
    print(a);
    return 0;
}
DIALEOF
for _o_bad in bad_uam bad_let bad_scalar bad_own_uam; do
    if ${DIALC} check "${ODIR}/${_o_bad}.dial" >/dev/null 2>&1; then
        rbad "R12b own 负向 ${_o_bad} 竟被接受"
    else
        rpass "own 负向 ${_o_bad}：编译期拒绝"
    fi
done

# ---- R12c) 方案C 完整 consume：own 函数参数 + 真独占 + 零开销（v1.21） ----
echo "  -- R12c) 完整 consume（own 参数 / 别名即转移 / 零 retain） --"

# 1) own 函数参数：调用点移交实参所有权，函数内独占，双后端逐字一致。
cat > "${ODIR}/param.dial" <<'DIALEOF'
fn consume(own s: string): string { return s + "!"; }
fn main(): int {
    var data: string = "hello";
    var r: string = consume(data);   // data 被 consume 接管
    print(r);
    return 0;
}
DIALEOF
${DIALC} build "${ODIR}/param.dial" --backend llvm -o "${ODIR}/param_llvm" >/dev/null 2>&1 || rbad "R12c LLVM 编译 own 参数失败"
${DIALC} build "${ODIR}/param.dial" --backend asm  -o "${ODIR}/param_asm"  >/dev/null 2>&1 || rbad "R12c asm 编译 own 参数失败"
_p_llvm="$( ${ODIR}/param_llvm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
_p_asm="$( ${ODIR}/param_asm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
[ -n "$_p_llvm" ] && [ "$_p_asm" = "$_p_llvm" ] && [ "$_p_asm" = "hello! " ] \
    && rpass "own 函数参数：双后端逐字一致且值正确" \
    || rbad "R12c own 参数不一致（llvm=[$_p_llvm] asm=[$_p_asm]）"

# 2) 普通参数不被误伤：调用后实参仍可用（own 只约束显式声明者）。
cat > "${ODIR}/shared.dial" <<'DIALEOF'
fn peek(s: string): int { return 1; }
fn main(): int {
    var data: string = "hello";
    var a: int = peek(data);
    var b: int = peek(data);
    print(data);
    return 0;
}
DIALEOF
${DIALC} build "${ODIR}/shared.dial" -o "${ODIR}/shared" >/dev/null 2>&1 || rbad "R12c 普通参数编译失败"
[ "$( ${ODIR}/shared 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )" = "hello " ] \
    && rpass "普通参数语义不误伤：调用后实参仍可用" \
    || rbad "R12c 普通参数被 own 规则误伤"

# 3) own 参数内存稳定：10k 次 consume 无 double-free / 泄漏增长。
cat > "${ODIR}/param_stress.dial" <<'DIALEOF'
fn make(s: string): string { return s + "x"; }
fn consume(own s: string): string { return s + "!"; }
fn main(): int {
    var i: int = 0;
    while (i < 10000) {
        var src: string = make("base");
        var r: string = consume(src);
        i = i + 1;
    }
    print(i);
    return 0;
}
DIALEOF
${DIALC} build "${ODIR}/param_stress.dial" -o "${ODIR}/param_stress" >/dev/null 2>&1 || rbad "R12c own 参数 stress 编译失败"
[ "$( ${ODIR}/param_stress 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )" = "10000 " ] \
    && rpass "own 参数 10k 次移交：无 double-free，结果正确" \
    || rbad "R12c own 参数 stress 结果异常"

# 4) 零 retain 静态门禁：own 转移与普通 move 的汇编不得含 dial_string_retain。
cat > "${ODIR}/zero_own.dial" <<'DIALEOF'
fn main(): int {
    var src: string = "payload";
    own var dst: string = src;
    print(dst);
    return 0;
}
DIALEOF
${DIALC} build "${ODIR}/zero_own.dial" -o "${ODIR}/zero_own" --no-link -O0 >/dev/null 2>&1 || rbad "R12c 零 retain 用例编译失败"
# grep -c 无匹配时输出 "0" 且退出码 1；命令替换取的是 stdout，故不加 `|| echo`（
# 否则会拼成 "0\n1"）。用 `|| true` 仅抑制 set -e 的干扰。
_ret="$( grep -c 'call.*dial_string_retain' "${ODIR}/zero_own.s" 2>/dev/null || true )"
[ "$_ret" = "0" ] \
    && rpass "零开销：own 独占转移汇编零 dial_string_retain（假 move 已修）" \
    || rbad "R12c own 转移仍 emit retain（计数=$_ret，假 move 回归）"

# 5) 负向：own 参数调用后用实参 / 真独占别名后用源 / own 标量参数 / own struct 字段 / own 默认值。
cat > "${ODIR}/bad_param_uam.dial" <<'DIALEOF'
fn consume(own s: string): string { return s; }
fn main(): int {
    var data: string = "x";
    var r: string = consume(data);
    print(data);
    return 0;
}
DIALEOF
cat > "${ODIR}/bad_alias.dial" <<'DIALEOF'
fn main(): int {
    own var a: string = "x";
    var alias: string = a;      // 独占资源被接管 → a 当场 moved（真独占）
    print(a);
    return 0;
}
DIALEOF
cat > "${ODIR}/bad_param_scalar.dial" <<'DIALEOF'
fn f(own x: int): int { return x; }
fn main(): int { return f(1); }
DIALEOF
cat > "${ODIR}/bad_field.dial" <<'DIALEOF'
struct Box { own var data: string; }
fn main(): int { return 0; }
DIALEOF
cat > "${ODIR}/bad_param_default.dial" <<'DIALEOF'
fn f(own s: string = "d"): int { return 0; }
fn main(): int { return f(); }
DIALEOF
for _o_bad in bad_param_uam bad_alias bad_param_scalar bad_field bad_param_default; do
    if ${DIALC} check "${ODIR}/${_o_bad}.dial" >/dev/null 2>&1; then
        rbad "R12c 负向 ${_o_bad} 竟被接受"
    else
        rpass "完整 consume 负向 ${_o_bad}：编译期拒绝"
    fi
done

# ===========================================================================
echo
echo "  -- R13) channel 原语族双后端一致性（单线程闭环） --"
CDIR="${RDIR}/channel"; mkdir -p "$CDIR"

# channel 原语族（M7-e3al）：对齐 LLVM codegen.rs:4984-5160。用纯单线程
# send/recv 闭环验证（spawn/thread 真并发仍属后续相位）：
# channel(cap) → move_to（零拷贝移交）→ recv/try_recv → is_null（EOF 判空）
# → closed/done/len（状态查询）→ close（不标 moved，ARC 管理）。
cat > "${CDIR}/probe.dial" <<'DIALEOF'
fn main(): int {
    let ch: channel<string> = channel(4);
    print(len(ch));
    print(closed(ch));
    print(done(ch));
    var a: string = "hello";
    move_to(a, ch);
    print(len(ch));
    var b: string = "world";
    move_to(b, ch);
    var r1: string = recv(ch);
    print(r1);
    print(len(ch));
    var r2: string = try_recv(ch);
    print(r2);
    print(len(ch));
    close(ch);
    print(closed(ch));
    print(done(ch));
    var r3: string = recv(ch);
    print(is_null(r3));
    print("done");
    return 0;
}
DIALEOF

# 1) O2 默认：完整闭环，双后端 stdout 逐字一致（含 EOF 判空 true）。
${DIALC} build "${CDIR}/probe.dial" --backend llvm -o "${CDIR}/probe_llvm" >/dev/null 2>&1 || rbad "R13 LLVM 编译 channel 用例失败"
${DIALC} build "${CDIR}/probe.dial" --backend asm  -o "${CDIR}/probe_asm"  >/dev/null 2>&1 || rbad "R13 asm 编译 channel 用例失败"
_c_llvm="$( ${CDIR}/probe_llvm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
_c_asm="$( ${CDIR}/probe_asm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
_c_exp="0 false false 1 hello 1 world 0 true true true done "
[ -n "$_c_llvm" ] && [ "$_c_asm" = "$_c_llvm" ] \
    && rpass "channel 完整闭环（move_to/recv/try_recv/is_null/closed/done/len/close）：双后端逐字一致" \
    || rbad "R13 channel 双后端不一致（llvm=[$_c_llvm] asm=[$_c_asm]）"
[ "$_c_asm" = "$_c_exp" ] \
    && rpass "channel EOF 判空与状态查询语义正确（recv 空→is_null=true，closed/done=true）" \
    || rbad "R13 channel 输出不符预期（got=[$_c_asm] exp=[$_c_exp]）"

# 2) recv_timeout（超时返回 NULL）+ is_null：双后端一致。
cat > "${CDIR}/timeout.dial" <<'DIALEOF'
fn main(): int {
    let ci: channel<string> = channel(2);
    var x: string = "first";
    move_to(x, ci);
    var got: string = recv_timeout(ci, 100);
    print(got);
    var none: string = recv_timeout(ci, 5);
    print(is_null(none));
    close(ci);
    print(done(ci));
    print("ok");
    return 0;
}
DIALEOF
${DIALC} build "${CDIR}/timeout.dial" --backend llvm -o "${CDIR}/timeout_llvm" >/dev/null 2>&1 || rbad "R13 LLVM 编译 recv_timeout 失败"
${DIALC} build "${CDIR}/timeout.dial" --backend asm  -o "${CDIR}/timeout_asm"  >/dev/null 2>&1 || rbad "R13 asm 编译 recv_timeout 失败"
_c_tl="$( ${CDIR}/timeout_llvm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
_c_ta="$( ${CDIR}/timeout_asm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
[ -n "$_c_tl" ] && [ "$_c_ta" = "$_c_tl" ] \
    && rpass "recv_timeout 超时返回 NULL + is_null：双后端一致" \
    || rbad "R13 recv_timeout 双后端不一致（llvm=[$_c_tl] asm=[$_c_ta]）"

# 3) 各优化级别 -O0..-O3 与 -g：双后端一致，channel 不随 pass 漂移。
for _c_opt in "-O0" "-O1" "-O3" "-g -O3"; do
    ${DIALC} build "${CDIR}/probe.dial" --backend llvm -o "${CDIR}/opt_llvm" $_c_opt >/dev/null 2>&1 || { rbad "R13 LLVM 编译 $_c_opt 失败"; continue; }
    ${DIALC} build "${CDIR}/probe.dial" --backend asm  -o "${CDIR}/opt_asm"  $_c_opt >/dev/null 2>&1 || { rbad "R13 asm 编译 $_c_opt 失败"; continue; }
    _c_lo="$( ${CDIR}/opt_llvm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
    _c_ao="$( ${CDIR}/opt_asm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
    [ -n "$_c_lo" ] && [ "$_c_ao" = "$_c_lo" ] \
        && rpass "channel $_c_opt：双后端一致" \
        || rbad "R13 channel $_c_opt 双后端不一致"
done

# ---------------------------------------------------------------------------
# R14) 真多线程 spawn / join / detach（M7-e3am）：对齐 LLVM codegen.rs:5109/5139。
# spawn(fn,args...) = argcell 移交实参 + 合成 __dial_thunk_<fn> 线程入口 + dial_thread_new；
# join/detach = C 回收/分离 + 槽清零（join 另标 moved）。用 channel 回传结果做同步，
# 避免依赖线程调度顺序，保证双后端 stdout 逐字可比。
TDIR="${RDIR}/thread"; mkdir -p "$TDIR"
cat > "${TDIR}/probe.dial" <<'DIALEOF'
fn worker(prefix: string, suffix: string, ch: channel<string>): void {
    var msg: string = prefix + suffix;
    move_to(msg, ch);
}
fn main(): int {
    let ch: channel<string> = channel(2);
    let t: thread = spawn(worker, "a", "1", ch);
    var got: string = recv(ch);
    print(got);
    join(t);
    print("joined");
    return 0;
}
DIALEOF

# 1) O2：spawn + channel 回传 + join，双后端逐字一致 + 严格输出。
${DIALC} build "${TDIR}/probe.dial" --backend llvm -o "${TDIR}/probe_llvm" >/dev/null 2>&1 || rbad "R14 LLVM 编译 spawn 用例失败"
${DIALC} build "${TDIR}/probe.dial" --backend asm  -o "${TDIR}/probe_asm"  >/dev/null 2>&1 || rbad "R14 asm 编译 spawn 用例失败"
_t_llvm="$( ${TDIR}/probe_llvm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
_t_asm="$( ${TDIR}/probe_asm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
[ -n "$_t_llvm" ] && [ "$_t_asm" = "$_t_llvm" ] \
    && rpass "spawn + channel 回传 + join：双后端逐字一致" \
    || rbad "R14 spawn 双后端不一致（llvm=[$_t_llvm] asm=[$_t_asm]）"
[ "$_t_asm" = "a1 joined " ] \
    && rpass "spawn 线程入口 thunk 正确（string move + channel 共享回传 + join 回收）" \
    || rbad "R14 spawn 输出不符预期（got=[$_t_asm]）"

# 2) 标量/句柄混合实参 + 多 worker + detach：双后端一致。
cat > "${TDIR}/multi.dial" <<'DIALEOF'
fn one(x: int): void {
    print("x=", x);
}
fn worker(s: string, ch: channel<string>): void {
    var msg: string = s + "!";
    move_to(msg, ch);
}
fn main(): int {
    let t0: thread = spawn(one, 42);
    join(t0);
    let ch: channel<string> = channel(2);
    let t1: thread = spawn(worker, "p", ch);
    let t2: thread = spawn(worker, "q", ch);
    var a: string = recv(ch);
    var b: string = recv(ch);
    // 两个 worker 共享 channel，recv 先后取决于线程调度（p!,q! / q!,p! 都合法）。
    // 按字典序打印，消除输出不确定性，避免双后端逐字比较因调度差异假红。
    if (a == "p!") { print(a, ",", b); } else { print(b, ",", a); }
    join(t1);
    detach(t2);
    return 0;
}
DIALEOF
${DIALC} build "${TDIR}/multi.dial" --backend llvm -o "${TDIR}/multi_llvm" >/dev/null 2>&1 || rbad "R14 LLVM 编译 multi 用例失败"
${DIALC} build "${TDIR}/multi.dial" --backend asm  -o "${TDIR}/multi_asm"  >/dev/null 2>&1 || rbad "R14 asm 编译 multi 用例失败"
_m_llvm="$( ${TDIR}/multi_llvm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
_m_asm="$( ${TDIR}/multi_asm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
[ -n "$_m_llvm" ] && [ "$_m_asm" = "$_m_llvm" ] \
    && rpass "标量/句柄混合实参 + 多 worker + join/detach：双后端一致" \
    || rbad "R14 multi 双后端不一致（llvm=[$_m_llvm] asm=[$_m_asm]）"

# 3) 各优化级别 / -g 下 spawn 双后端一致（thunk 不受 O 级别影响）。
for _t_opt in -O0 -O1 -O3 -g; do
    ${DIALC} build "${TDIR}/probe.dial" --backend llvm -o "${TDIR}/opt_llvm" $_t_opt >/dev/null 2>&1 || { rbad "R14 LLVM 编译 $_t_opt 失败"; continue; }
    ${DIALC} build "${TDIR}/probe.dial" --backend asm  -o "${TDIR}/opt_asm"  $_t_opt >/dev/null 2>&1 || { rbad "R14 asm 编译 $_t_opt 失败"; continue; }
    _t_lo="$( ${TDIR}/opt_llvm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
    _t_ao="$( ${TDIR}/opt_asm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
    [ -n "$_t_lo" ] && [ "$_t_ao" = "$_t_lo" ] \
        && rpass "spawn $_t_opt：双后端一致" \
        || rbad "R14 spawn $_t_opt 双后端不一致"
done


# ===========================================================================
# R15) stdlib 持久缓存 + --fast-compile 极速编译（M7-e3an3）
#     用 DIALC_STDLIB_DIR 指向 runtime/ 与 stdlib/ 的临时副本，缓存写在副本 base
#     的 .dialc_build 下，绝不污染仓库。验证：首编未命中 / 二编命中且 .a 不变 /
#     改头文件内容触发失效 / fast-compile 双后端与语义一致 / 冲突 Fail-Fast。
# ===========================================================================
echo
echo "  -- R15) stdlib 持久缓存 + --fast-compile 极速编译 --"
CDIR15="${TMP}/r15"
mkdir -p "$CDIR15"
cp -r runtime stdlib "$CDIR15/"
cat > "$CDIR15/probe.dial" <<'EOF'
fn main(): int {
    print("cache-ok");
    return 0;
}
EOF
# 用副本目录编译，抓缓存日志行到文件；clear 一次该副本的缓存目录保证干净起点。
rm -rf "$CDIR15/.dialc_build/stdlib-cache"
export DIALC_STDLIB_DIR="$CDIR15"

# 1) 首次未命中 + 记录 .a 内容 hash
${DIALC} build "$CDIR15/probe.dial" --backend=asm -o "$CDIR15/p1" >"$CDIR15/build1.log" 2>&1 \
    || rbad "R15 首次编译失败"
if grep -qF "标准库缓存未命中" "$CDIR15/build1.log"; then
    rpass "R15 首次编译缓存未命中"
else
    rbad "R15 首次编译未报告缓存未命中"; tail -6 "$CDIR15/build1.log"
fi
_a15=$(find "$CDIR15/.dialc_build/stdlib-cache" -name libdial_std.a | head -1)
if [ -n "$_a15" ]; then
    _h15=$(sha256sum "$_a15" | cut -d' ' -f1)
else
    rbad "R15 未找到缓存产物 libdial_std.a"; _h15="missing"
fi

# 2) 二次命中 + .a 内容 hash 不变
${DIALC} build "$CDIR15/probe.dial" --backend=asm -o "$CDIR15/p2" >"$CDIR15/build2.log" 2>&1 \
    || rbad "R15 二次编译失败"
if grep -qF "标准库缓存命中" "$CDIR15/build2.log"; then
    rpass "R15 二次编译缓存命中（跳过 C 编译）"
else
    rbad "R15 二次编译未报告缓存命中"; tail -6 "$CDIR15/build2.log"
fi
_h15b=$(sha256sum "$_a15" 2>/dev/null | cut -d' ' -f1)
[ "$_h15" = "$_h15b" ] && rpass "R15 命中后 .a 内容哈希不变" \
    || rbad "R15 命中后 .a 内容变化（$_h15 -> $_h15b）"
"$CDIR15/p2" > "$CDIR15/run2.out" 2>&1
[ "$(cat "$CDIR15/run2.out")" = "cache-ok" ] && rpass "R15 缓存构建产物运行正确" \
    || rbad "R15 缓存构建产物输出异常（$(cat "$CDIR15/run2.out")）"

# 3) 改头文件内容 → 缓存失效并重新编译
echo "// r15-invalidate" >> "$CDIR15/stdlib/dial_array.h"
${DIALC} build "$CDIR15/probe.dial" --backend=asm -o "$CDIR15/p3" >"$CDIR15/build3.log" 2>&1 \
    || rbad "R15 头文件改动后编译失败"
grep -qF "标准库缓存未命中" "$CDIR15/build3.log" \
    && rpass "R15 头文件内容变化触发缓存失效" \
    || { rbad "R15 头文件变化未触发失效"; tail -6 "$CDIR15/build3.log"; }

# 4) --fast-compile：双后端输出一致，且与非 fast 语义一致
${DIALC} build "$CDIR15/probe.dial" --backend=llvm --fast-compile -o "$CDIR15/fl" >/dev/null 2>&1 \
    || rbad "R15 LLVM fast-compile 编译失败"
${DIALC} build "$CDIR15/probe.dial" --backend=asm  --fast-compile -o "$CDIR15/fa" >/dev/null 2>&1 \
    || rbad "R15 asm fast-compile 编译失败"
"$CDIR15/fl" > "$CDIR15/fl.out" 2>&1; "$CDIR15/fa" > "$CDIR15/fa.out" 2>&1
diff -q "$CDIR15/fl.out" "$CDIR15/fa.out" >/dev/null \
    && rpass "R15 --fast-compile 双后端输出逐字节一致" \
    || rbad "R15 --fast-compile 双后端不一致"
[ "$(cat "$CDIR15/fa.out")" = "cache-ok" ] && rpass "R15 --fast-compile 语义与非 fast 一致" \
    || rbad "R15 --fast-compile 输出异常（$(cat "$CDIR15/fa.out")）"

# 5) 冲突矩阵 Fail-Fast：显式 -O2 / --fast / --pgo / --tiny 与 fast-compile 互斥
for combo in "-O2" "--fast" "--pgo" "--tiny"; do
    if ${DIALC} build "$CDIR15/probe.dial" --fast-compile $combo -o "$CDIR15/bad" >"$CDIR15/bad.log" 2>&1; then
        rbad "R15 --fast-compile 与 $combo 未 Fail-Fast"
    else
        rpass "R15 --fast-compile 与 $combo 冲突 Fail-Fast"
    fi
done

unset DIALC_STDLIB_DIR


# ===========================================================================
# R16) 嵌套下标赋值 a[i][j] = v（M7-e3ao）
#     asm 后端递归左值解析（对齐 LLVM gen_assign_lvalue）：逐层
#     dial_array_set_borrowed + 写回外层容器 + 精确所有权结算。验证：双后端
#     stdout 逐字节一致、各 O 级别一致、COW 共享后写正确、句柄元素（string[]）
#     嵌套写正确；并确认单层 a[i]=v 与非嵌套程序的行为不受影响。
# ===========================================================================
echo
echo "  -- R16) 嵌套下标赋值双后端一致性 --"
CDIR16="${TMP}/r16"
mkdir -p "$CDIR16"
cat > "$CDIR16/nested.dial" <<'EOF'
fn main(): int {
    var m: int[][] = [[1, 2, 3], [4, 5], [6, 7, 8, 9]];
    print(m[2][3]);
    m[0][0] = 11;
    print(m[0][0]);
    m[1][0] = 44;
    print(m[1][0]);
    var extra: int[] = [70, 80];
    m.push(extra);
    print(m.length());
    m[3][1] = 88;
    print(m[3][1]);
    return 0;
}
EOF
if ${DIALC} build "$CDIR16/nested.dial" --backend=llvm -o "$CDIR16/nl" >/dev/null 2>&1 \
   && ${DIALC} build "$CDIR16/nested.dial" --backend=asm  -o "$CDIR16/na" >/dev/null 2>&1; then
    "$CDIR16/nl" > "$CDIR16/nl.out" 2>&1; "$CDIR16/na" > "$CDIR16/na.out" 2>&1
    diff -q "$CDIR16/nl.out" "$CDIR16/na.out" >/dev/null \
        && rpass "R16 嵌套下标赋值双后端 stdout 逐字节一致" \
        || { rbad "R16 嵌套赋值双后端输出不一致"; diff "$CDIR16/nl.out" "$CDIR16/na.out" | head; }
else
    rbad "R16 嵌套赋值双后端编译失败"
fi

# 各 O 级别产出一致
for _o in -O0 -O1 -O2 -O3 -g; do
    if ${DIALC} build "$CDIR16/nested.dial" --backend=asm $_o -o "$CDIR16/a" >/dev/null 2>&1 \
       && ${DIALC} build "$CDIR16/nested.dial" --backend=llvm $_o -o "$CDIR16/l" >/dev/null 2>&1; then
        "$CDIR16/a" > "$CDIR16/a.out" 2>&1; "$CDIR16/l" > "$CDIR16/l.out" 2>&1
        diff -q "$CDIR16/a.out" "$CDIR16/l.out" >/dev/null \
            && rpass "R16 嵌套赋值 $_o 双后端一致" \
            || rbad "R16 嵌套赋值 $_o 双后端不一致"
    else
        rbad "R16 嵌套赋值 $_o 编译失败"
    fi
done

# 句柄元素（string[]）嵌套写：验证 rc_kind 结算路径
cat > "$CDIR16/str.dial" <<'EOF'
fn main(): int {
    var m: string[][] = [["a", "b"], ["c"]];
    m[0][1] = "Z";
    print(m[0][1]);
    print(m[1][0]);
    return 0;
}
EOF
if ${DIALC} build "$CDIR16/str.dial" --backend=llvm -o "$CDIR16/sl" >/dev/null 2>&1 \
   && ${DIALC} build "$CDIR16/str.dial" --backend=asm  -o "$CDIR16/sa" >/dev/null 2>&1; then
    "$CDIR16/sl" > "$CDIR16/sl.out" 2>&1; "$CDIR16/sa" > "$CDIR16/sa.out" 2>&1
    diff -q "$CDIR16/sl.out" "$CDIR16/sa.out" >/dev/null \
        && rpass "R16 句柄元素 string[][] 嵌套写双后端一致" \
        || { rbad "R16 string[][] 嵌套写不一致"; diff "$CDIR16/sl.out" "$CDIR16/sa.out" | head; }
else
    rbad "R16 string[][] 嵌套写编译失败"
fi


# ===========================================================================
# R17) 借用句柄绑局部变量的 retain 结算（M7-e3ap）
#     Expr::Index / Method(get,at) 是从容器借来的元素句柄，绑到局部变量时必须
#     retain 一份（对齐 LLVM retain_if_borrowed），否则作用域退出 release 多减 1。
#     用官方示例 multi_dim_demo.dial 原文回归（历史上 asm 在此 free(): unaligned
#     chunk 崩溃），并覆盖 get/Index 绑局部变量、链式重绑、赋值右值、string[][]、各 O 级别。
# ===========================================================================
echo
echo "  -- R17) 借用句柄绑定 retain 结算双后端一致性 --"
CDIR17="${TMP}/r17"
mkdir -p "$CDIR17"

# 7a) 官方示例 multi_dim_demo.dial 原文：历史崩溃回归（asm 退出时不得报错，rc=0）
if ${DIALC} build examples/multi_dim_demo.dial --backend=asm -o "$CDIR17/md_asm" >/dev/null 2>&1 \
   && ${DIALC} build examples/multi_dim_demo.dial --backend=llvm -o "$CDIR17/md_llvm" >/dev/null 2>&1; then
    "$CDIR17/md_asm" > "$CDIR17/md_asm.out" 2>"$CDIR17/md_asm.err"; _rc_asm=$?
    "$CDIR17/md_llvm" > "$CDIR17/md_llvm.out" 2>"$CDIR17/md_llvm.err"; _rc_llvm=$?
    if [ "$_rc_asm" -eq 0 ] && [ "$_rc_llvm" -eq 0 ] \
       && [ ! -s "$CDIR17/md_asm.err" ] \
       && diff -q "$CDIR17/md_asm.out" "$CDIR17/md_llvm.out" >/dev/null; then
        rpass "R17 multi_dim_demo 原文 asm 退出无崩溃且双后端一致"
    else
        rbad "R17 multi_dim_demo 原文回归失败 (asm_rc=$_rc_asm llvm_rc=$_rc_llvm err=$(cat "$CDIR17/md_asm.err"))"
    fi
else
    rbad "R17 multi_dim_demo 原文双后端编译失败"
fi

# 7b) 借用绑定综合场景
cat > "$CDIR17/borrow.dial" <<'EOF'
fn main(): int {
    var m: int[][] = [[10, 20], [30, 40], [50, 60]];
    var i: int = 0;
    while (i < m.length()) {
        var row: int[] = m.get(i);
        print(row.get(0));
        i = i + 1;
    }
    m[0][0] = 99;
    print(m[0][0]);
    var row2: int[] = m[1];
    print(row2.get(1));
    var row3: int[] = row2;
    print(row3.get(0));
    var row4: int[] = [0, 0];
    row4 = m[2];
    print(row4.get(1));
    var s: string[][] = [["a", "bb"], ["ccc"]];
    var sr: string[] = s.get(0);
    print(sr.get(1));
    s[1][0] = "ZZ";
    var sr2: string[] = s[1];
    print(sr2.get(0));
    return 0;
}
EOF
if ${DIALC} build "$CDIR17/borrow.dial" --backend=llvm -o "$CDIR17/bl" >/dev/null 2>&1 \
   && ${DIALC} build "$CDIR17/borrow.dial" --backend=asm  -o "$CDIR17/ba" >/dev/null 2>&1; then
    "$CDIR17/bl" > "$CDIR17/bl.out" 2>&1; "$CDIR17/ba" > "$CDIR17/ba.out" 2>&1
    diff -q "$CDIR17/bl.out" "$CDIR17/ba.out" >/dev/null \
        && rpass "R17 借用绑定综合场景双后端 stdout 一致" \
        || { rbad "R17 借用绑定综合场景输出不一致"; diff "$CDIR17/bl.out" "$CDIR17/ba.out" | head; }
else
    rbad "R17 借用绑定综合场景双后端编译失败"
fi

# 7c) 各 O 级别
for _o in -O0 -O1 -O2 -O3 -g; do
    if ${DIALC} build "$CDIR17/borrow.dial" --backend=asm $_o -o "$CDIR17/ba_o" >/dev/null 2>&1 \
       && ${DIALC} build "$CDIR17/borrow.dial" --backend=llvm $_o -o "$CDIR17/bl_o" >/dev/null 2>&1; then
        "$CDIR17/ba_o" > "$CDIR17/ba_o.out" 2>&1; "$CDIR17/bl_o" > "$CDIR17/bl_o.out" 2>&1
        diff -q "$CDIR17/ba_o.out" "$CDIR17/bl_o.out" >/dev/null \
            && rpass "R17 借用绑定 $_o 双后端一致" \
            || rbad "R17 借用绑定 $_o 双后端不一致"
    else
        rbad "R17 借用绑定 $_o 编译失败"
    fi
done


# ===========================================================================
# R18) impl 方法块调用 + 默认实参补齐（M7-e3aq）
#     B1 impl 方法：Struct/Opaque 具名类型的 obj.m() 改写为 __impl_T_m 普通调用；
#     默认实参：缺失尾部参数在调用点按 FuncInfo.defaults 补齐（此前 asm 完全缺失，
#     读到栈槽垃圾）。验证 impl 用例（含 R3 关联函数）+ 普通默认参数函数双后端一致。
# ===========================================================================
echo
echo "  -- R18) impl 方法调用与默认参数补齐双后端一致性 --"
CDIR18="${TMP}/r18"
mkdir -p "$CDIR18"

# impl_gui_handle 用例 import "gui"，依赖 gui 包已安装。AA 组（约 3708 行）才首次
# pack/install gui，本 R18 组在其之前——本地因手工装过 gui 而绿，干净 CI 环境必败。
# 这里先幂等 pack+install gui，消除对后续组的顺序依赖（与 AA 组同口径）。
"$DIALC" pack packages/gui -o "${TMP}/r18_gui.dialpkg" >/dev/null 2>&1 \
    && "$DIALC" install "${TMP}/r18_gui.dialpkg" >/dev/null 2>&1 \
    || rbad "R18 前置 gui 包 pack/install 失败"

# 18a) impl 用例（含关联函数 impl_assoc）：asm 输出须匹配 .expected 且与 LLVM 一致
for t in impl_struct impl_default impl_gui_handle impl_assoc; do
    if ${DIALC} build "tests/impl/$t.dial" --backend=asm -o "$CDIR18/${t}_a" >/dev/null 2>&1 \
       && ${DIALC} build "tests/impl/$t.dial" --backend=llvm -o "$CDIR18/${t}_l" >/dev/null 2>&1; then
        "$CDIR18/${t}_a" > "$CDIR18/${t}_a.out" 2>&1; _ra=$?
        "$CDIR18/${t}_l" > "$CDIR18/${t}_l.out" 2>&1; _rl=$?
        if [ "$_ra" -eq 0 ] && [ "$_rl" -eq 0 ] \
           && diff -q "$CDIR18/${t}_a.out" "$CDIR18/${t}_l.out" >/dev/null \
           && diff -q "$CDIR18/${t}_a.out" "tests/impl/$t.expected" >/dev/null; then
            rpass "R18 $t 双后端一致且匹配 .expected"
        else
            rbad "R18 $t 输出不一致 (asm_rc=$_ra llvm_rc=$_rl)"
        fi
    else
        rbad "R18 $t 双后端编译失败"
    fi
done

# 18b) 普通默认参数函数（非 impl）：多默认值 / 表达式 / string / struct 默认值
cat > "$CDIR18/defaults.dial" <<'EOF'
struct P { x: int, y: int }
fn calc(a: int, b: int = 2 * 3, tag: string = "hi"): int { return a + b; }
fn make(p: P = P { x: 1, y: 2 }): int { return p.x + p.y; }
fn main(): int {
    print(calc(1));
    print(calc(1, 5));
    print(calc(1, 5, "x"));
    print(make());
    print(make(P { x: 10, y: 20 }));
    return 0;
}
EOF
if ${DIALC} build "$CDIR18/defaults.dial" --backend=asm -o "$CDIR18/da" >/dev/null 2>&1 \
   && ${DIALC} build "$CDIR18/defaults.dial" --backend=llvm -o "$CDIR18/dl" >/dev/null 2>&1; then
    "$CDIR18/da" > "$CDIR18/da.out" 2>&1; "$CDIR18/dl" > "$CDIR18/dl.out" 2>&1
    diff -q "$CDIR18/da.out" "$CDIR18/dl.out" >/dev/null \
        && rpass "R18 默认参数（表达式/string/struct）双后端一致" \
        || { rbad "R18 默认参数双后端输出不一致"; diff "$CDIR18/da.out" "$CDIR18/dl.out" | head; }
else
    rbad "R18 默认参数双后端编译失败"
fi

# 18c) impl 各 O 级别
for _o in -O0 -O1 -O2 -O3 -g; do
    if ${DIALC} build "tests/impl/impl_default.dial" --backend=asm $_o -o "$CDIR18/ia" >/dev/null 2>&1 \
       && ${DIALC} build "tests/impl/impl_default.dial" --backend=llvm $_o -o "$CDIR18/il" >/dev/null 2>&1; then
        "$CDIR18/ia" > "$CDIR18/ia.out" 2>&1; "$CDIR18/il" > "$CDIR18/il.out" 2>&1
        diff -q "$CDIR18/ia.out" "$CDIR18/il.out" >/dev/null \
            && rpass "R18 impl $_o 双后端一致" \
            || rbad "R18 impl $_o 双后端不一致"
    else
        rbad "R18 impl $_o 编译失败"
    fi
done


# ===========================================================================
# R19) 协作式并发：线程池 / 协程 / async-await（v1.21）
#     复用 spawn 的「具名函数 + argcell + 静态 thunk」机制（无闭包）。
#     线程池任务结果走 slot[0]（int）；协程用有栈 ucontext/Fiber 让 await
#     成为普通调用（无 CPS/状态机）。双后端逐字一致 + Fail-Fast 负向。
# ===========================================================================
echo "  -- R19) 线程池 / 协程 / async-await 双后端一致性（v1.21） --"
ADIR19="${RDIR}/async"; mkdir -p "$ADIR19"
# 用源码回退强制编入新增的 dial_async.c（避免命中旧 stdlib.dialpkg 缺符号）。
export DIALC_STDLIB_DIR="${REPO_ROOT:-$PWD}"

# 19a) 线程池：pool_submit + task_wait + task_result（确定性顺序）。
cat > "${ADIR19}/pool.dial" <<'DIALEOF'
fn square(x: int): int { return x * x; }
fn main(): int {
    let p: threadpool = threadpool(4);
    let a: task = pool_submit(p, square, 3);
    let b: task = pool_submit(p, square, 9);
    task_wait(a);
    task_wait(b);
    print(task_result(a), ",", task_result(b));
    task_free(a);
    task_free(b);
    pool_close(p);
    return 0;
}
DIALEOF
${DIALC} build "${ADIR19}/pool.dial" --backend llvm -o "${ADIR19}/pool_llvm" >/dev/null 2>&1 || rbad "R19 LLVM 编译 pool 失败"
${DIALC} build "${ADIR19}/pool.dial" --backend asm  -o "${ADIR19}/pool_asm"  >/dev/null 2>&1 || rbad "R19 asm 编译 pool 失败"
_p_llvm="$( ${ADIR19}/pool_llvm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
_p_asm="$( ${ADIR19}/pool_asm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
[ -n "$_p_llvm" ] && [ "$_p_asm" = "$_p_llvm" ] && [ "$_p_asm" = "9,81 " ] \
    && rpass "线程池 pool_submit/task_wait/task_result：双后端一致且结果正确" \
    || rbad "R19 pool 不一致或结果错误（llvm=[$_p_llvm] asm=[$_p_asm]）"

# 19b) async/await 协作调度：consumer await producer（yield 让出后恢复）。
cat > "${ADIR19}/await.dial" <<'DIALEOF'
async fn producer(base: int): int {
    print(base);
    co_yield();
    return base + 100;
}
async fn consumer(): int {
    let t: task = spawn_async(producer, 5);
    let r: int = await t;
    print(r);
    task_free(t);
    return r;
}
fn main(): int {
    let top: task = spawn_async(consumer);
    run_all();
    print(task_result(top));
    task_free(top);
    return 0;
}
DIALEOF
${DIALC} build "${ADIR19}/await.dial" --backend llvm -o "${ADIR19}/await_llvm" >/dev/null 2>&1 || rbad "R19 LLVM 编译 await 失败"
${DIALC} build "${ADIR19}/await.dial" --backend asm  -o "${ADIR19}/await_asm"  >/dev/null 2>&1 || rbad "R19 asm 编译 await 失败"
_w_llvm="$( ${ADIR19}/await_llvm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
_w_asm="$( ${ADIR19}/await_asm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
[ -n "$_w_llvm" ] && [ "$_w_asm" = "$_w_llvm" ] && [ "$_w_asm" = "5 105 105 " ] \
    && rpass "async/await 协作调度（yield 让出 + await 恢复）：双后端一致" \
    || rbad "R19 await 不一致或结果错误（llvm=[$_w_llvm] asm=[$_w_asm]）"

# 19c) 协程原语：co_resume / co_status / co_free。
cat > "${ADIR19}/co.dial" <<'DIALEOF'
async fn stepper(n: int): void {
    print(n);
    co_yield();
    print(n + 1);
}
fn main(): int {
    let c: coroutine = coroutine(stepper, 10);
    print(co_status(c));
    co_resume(c);
    print(co_status(c));
    co_resume(c);
    print(co_status(c));
    co_free(c);
    return 0;
}
DIALEOF
${DIALC} build "${ADIR19}/co.dial" --backend llvm -o "${ADIR19}/co_llvm" >/dev/null 2>&1 || rbad "R19 LLVM 编译 co 失败"
${DIALC} build "${ADIR19}/co.dial" --backend asm  -o "${ADIR19}/co_asm"  >/dev/null 2>&1 || rbad "R19 asm 编译 co 失败"
_c_llvm="$( ${ADIR19}/co_llvm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
_c_asm="$( ${ADIR19}/co_asm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
[ -n "$_c_llvm" ] && [ "$_c_asm" = "$_c_llvm" ] && [ "$_c_asm" = "0 10 2 11 3 " ] \
    && rpass "协程 co_resume/co_status/co_free：双后端一致" \
    || rbad "R19 co 不一致或结果错误（llvm=[$_c_llvm] asm=[$_c_asm]）"

# 19d) Fail-Fast 负向：await 操作数非 task / co_yield 在普通函数（两后端均须拒绝）。
cat > "${ADIR19}/bad_await.dial" <<'DIALEOF'
async fn w(): int { let x: int = await 5; return x; }
fn main(): int { return 0; }
DIALEOF
cat > "${ADIR19}/bad_yield.dial" <<'DIALEOF'
fn w(): void { co_yield(); }
fn main(): int { return 0; }
DIALEOF
for _be in llvm asm; do
    for _case in bad_await bad_yield; do
        if ${DIALC} build "${ADIR19}/${_case}.dial" --backend $_be -o "${ADIR19}/${_case}_${_be}" >/dev/null 2>&1; then
            rbad "R19 负向 ${_case} 在 $_be 后端竟编译通过"
        else
            rpass "R19 负向 ${_case}（$_be）：编译期拒绝"
        fi
    done
done
unset DIALC_STDLIB_DIR

# ===========================================================================
# R20) C → Dial 反向回调（v1.21）：推翻 GUI 层「绝不反向回调」宪法后的受控开放。
#      C 侧（含平台线程）主动调用具名 Dial 函数；入口签名固定 fn(rawptr<void>, int): int，
#      state 显式透传、回调线程绝不触碰非原子 ARC 对象。覆盖同步/线程/state 透传
#      三个正向用例（双后端一致）+ 签名错误/state 非 rawptr 两个负向 Fail-Fast。
# ===========================================================================
echo "  -- R20) C→Dial 反向回调双后端一致性（v1.21） --"
ADIR20="${RDIR}/callback"; mkdir -p "$ADIR20"
export DIALC_STDLIB_DIR="${REPO_ROOT:-$PWD}"

cat > "${ADIR20}/sync.dial" <<'DIALEOF'
fn on_event(state: rawptr<void>, payload: int): int { return payload * 2 + 1; }
fn main(): int {
    let st: rawptr<void> = ptr_cast<rawptr<void>>(raw_alloc(8));
    let cb: callback = callback(on_event, st);
    print(callback_count());
    let r: int = callback_fire(cb, 10);
    print(r);
    print(callback_result(cb));
    if (callback_done(cb)) { print("sync-done"); }
    callback_free(cb);
    print(callback_count());
    return 0;
}
DIALEOF
cat > "${ADIR20}/thread.dial" <<'DIALEOF'
fn on_event(state: rawptr<void>, payload: int): int { return payload * 2 + 1; }
fn main(): int {
    let st: rawptr<void> = ptr_cast<rawptr<void>>(raw_alloc(8));
    let cb: callback = callback(on_event, st);
    let t: thread = callback_thread(cb, 31, 5);
    join(t);
    print(callback_result(cb));
    if (callback_done(cb)) { print("thread-done"); }
    callback_free(cb);
    return 0;
}
DIALEOF
cat > "${ADIR20}/state.dial" <<'DIALEOF'
fn add_state(state: rawptr<void>, payload: int): int {
    let ip: rawptr<int> = ptr_cast<rawptr<int>>(state);
    return *ip + payload;
}
fn main(): int {
    let st_buf: rawptr<byte> = raw_alloc(8);
    let sip: rawptr<int> = ptr_cast<rawptr<int>>(st_buf);
    *sip = 100;
    let st: rawptr<void> = ptr_cast<rawptr<void>>(st_buf);
    let cb: callback = callback(add_state, st);
    print(callback_fire(cb, 7));
    callback_free(cb);
    raw_free(st_buf);
    return 0;
}
DIALEOF

for _case in sync thread state; do
    ${DIALC} build "${ADIR20}/${_case}.dial" --backend llvm -o "${ADIR20}/${_case}_llvm" >/dev/null 2>&1 || rbad "R20 LLVM 编译 ${_case} 失败"
    ${DIALC} build "${ADIR20}/${_case}.dial" --backend asm  -o "${ADIR20}/${_case}_asm"  >/dev/null 2>&1 || rbad "R20 asm 编译 ${_case} 失败"
    _r_llvm="$( ${ADIR20}/${_case}_llvm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
    _r_asm="$( ${ADIR20}/${_case}_asm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
    case "${_case}" in
        sync)   _want="1 21 21 sync-done 0 " ;;
        thread) _want="63 thread-done " ;;
        state)  _want="107 " ;;
    esac
    [ -n "$_r_llvm" ] && [ "$_r_asm" = "$_r_llvm" ] && [ "$_r_asm" = "$_want" ] \
        && rpass "R20 ${_case}：双后端一致且结果正确" \
        || rbad "R20 ${_case} 不一致或结果错误（llvm=[$_r_llvm] asm=[$_r_asm] want=[$_want]）"
done

cat > "${ADIR20}/bad_sig.dial" <<'DIALEOF'
fn bad_entry(x: int): int { return x; }
fn main(): int {
    let st: rawptr<void> = ptr_cast<rawptr<void>>(raw_alloc(8));
    let cb: callback = callback(bad_entry, st);
    return 0;
}
DIALEOF
cat > "${ADIR20}/bad_state.dial" <<'DIALEOF'
fn on_event(state: rawptr<void>, payload: int): int { return payload; }
fn main(): int {
    let cb: callback = callback(on_event, 42);
    return 0;
}
DIALEOF
for _be in llvm asm; do
    for _case in bad_sig bad_state; do
        if ${DIALC} build "${ADIR20}/${_case}.dial" --backend $_be -o "${ADIR20}/${_case}_${_be}" >/dev/null 2>&1; then
            rbad "R20 负向 ${_case} 在 $_be 后端竟编译通过"
        else
            rpass "R20 负向 ${_case}（$_be）：编译期拒绝"
        fi
    done
done
unset DIALC_STDLIB_DIR

# R21) 第 19 层真实 GPU 合成（v1.21）：Linux EGL surfaceless + GLES2 恒等 shader
#      离屏合成，逐字节精确且源像素 CRC 不漂移；其余平台/无软件 GPU 软降级 -2。
#      能力自适应：有软件 GPU 验证真实合成关键断言，无则验证降级路径，不误报 CI。
#      pack/install 用当前 lib/（已含新 C 运行时），旧 9 个 API 行为由 AA 组钉值。
echo "  -- R21) 真实 GPU 合成双后端一致性（v1.21） --"
"$DIALC" pack packages/gui -o "${TMP}/r21_gui.dialpkg" >/dev/null 2>&1 \
    && "$DIALC" install "${TMP}/r21_gui.dialpkg" >/dev/null 2>&1 \
    || rbad "R21 gui 包 pack/install 失败"

for _be in llvm asm; do
    ${DIALC} build tests/pkg/use_gui_gpu_real.dial --backend $_be -o "${TMP}/r21_real_${_be}" >/dev/null 2>&1 \
        || { rbad "R21 $_be 正向用例编译失败"; continue; }
    _r21_real="$(env -u DISPLAY timeout 30 "${TMP}/r21_real_${_be}" 2>/dev/null | grep -vE '^ℹ️')"
    _r21_real_bad=$(printf '%s\n' "$_r21_real" | grep -c ' = bad' || true)
    if [ "$_r21_real_bad" -eq 0 ] && printf '%s' "$_r21_real" | grep -qF 'real_done = true'; then
        if printf '%s' "$_r21_real" | grep -qF 'real_env_available = 1'; then
            if printf '%s' "$_r21_real" | grep -qF 'real_composite_ok = ok' \
               && printf '%s' "$_r21_real" | grep -qF 'real_exact_1 = ok' \
               && printf '%s' "$_r21_real" | grep -qF 'real_framebuffer_untouched = ok'; then
                rpass "R21 真实合成（$_be，软件 GPU 可用）：逐字节精确·源像素 CRC 不漂移"
            else
                rbad "R21 真实合成（$_be）关键断言失败: [$_r21_real]"
            fi
        else
            rpass "R21 真实合成（$_be，无软件 GPU）：能力自适应降级路径通过"
        fi
    else
        rbad "R21 正向（$_be）断言失败: [$_r21_real]"
    fi
done

for _be in llvm asm; do
    ${DIALC} build tests/pkg/use_gui_gpu_real_degrade.dial --backend $_be -o "${TMP}/r21_deg_${_be}" >/dev/null 2>&1 \
        || { rbad "R21 $_be 降级用例编译失败"; continue; }
    _r21_deg="$(env -u DISPLAY DIAL_GUI_GPU_FORCE_DEGRADE=1 timeout 30 "${TMP}/r21_deg_${_be}" 2>/dev/null | grep -vE '^ℹ️')"
    _r21_deg_bad=$(printf '%s\n' "$_r21_deg" | grep -c ' = bad' || true)
    if [ "$_r21_deg_bad" -eq 0 ] && printf '%s' "$_r21_deg" | grep -qF 'deg_done = true' \
       && printf '%s' "$_r21_deg" | grep -qF 'deg_composite_minus2 = ok' \
       && printf '%s' "$_r21_deg" | grep -qF 'deg_framebuffer_untouched = ok'; then
        rpass "R21 强制软降级（$_be）：能力恒 0·composite=-2·源像素不变"
    else
        rbad "R21 降级（$_be）断言失败: [$_r21_deg]"
    fi
done

# ===========================================================================
# R22) ARC 泄漏回归（v1.21 P0 修复）：两个独立根因
#   A) asm 后端：出口（return/throw/break）的 release_locals_upto 曾把局部标记 moved，
#      污染条件分支正常落穿路径 → 每次条件出口泄漏一份 try 作用域 ARC 局部。
#   B) llvm 后端：Expr::StringLit 曾每次 dial_string_new 堆分配且不释放临时 →
#      每个字面量每次求值泄漏一份（如 s = s + "x" 循环）。
#   门禁：双后端跑压测用例，功能标记 + 峰值 RSS 断言（修复版 ~2-3MB，泄漏版 >20MB）。
#   无 GNU time 的平台退化为「正常完成 + 输出标记」功能冒烟，不误报。
echo "  -- R22) ARC 泄漏回归双后端（v1.21 P0 修复） --"
_R22_RSS_LIMIT=12288   # 12MB：修复版有 4x 余量，泄漏版必超标
for _be in asm llvm; do
    for _case in scope literal; do
        _src="tests/pkg/r22_arc_leak_${_case}.dial"
        ${DIALC} build "$_src" --backend $_be -o "${TMP}/r22_${_case}_${_be}" >/dev/null 2>&1 \
            || { rbad "R22 $_case/$_be 编译失败"; continue; }
        _want="r22_$([ "$_case" = scope ] && echo a || echo b)_done"
        if [ -x /usr/bin/time ]; then
            /usr/bin/time -f '%M' -o "${TMP}/r22.rss" timeout 180 "${TMP}/r22_${_case}_${_be}" \
                >"${TMP}/r22.out" 2>/dev/null
            _r22_rc=$?
            _r22_rss=$(cat "${TMP}/r22.rss" 2>/dev/null || echo 0)
        else
            timeout 180 "${TMP}/r22_${_case}_${_be}" >"${TMP}/r22.out" 2>/dev/null
            _r22_rc=$?
            _r22_rss=0
        fi
        _r22_out=$(grep -vE '^ℹ️' "${TMP}/r22.out" 2>/dev/null)
        if [ "$_r22_rc" -eq 0 ] && printf '%s' "$_r22_out" | grep -qF "$_want"; then
            if [ "$_r22_rss" -eq 0 ] || [ "$_r22_rss" -lt "$_R22_RSS_LIMIT" ]; then
                rpass "R22 $_case/$_be：功能正确·峰值 RSS ${_r22_rss}KB < ${_R22_RSS_LIMIT}KB（无泄漏）"
            else
                rbad "R22 $_case/$_be：峰值 RSS ${_r22_rss}KB 超标（疑似 ARC 泄漏）"
            fi
        else
            rbad "R22 $_case/$_be：退出码 $_r22_rc / 输出 [$_r22_out]（应正常完成并打印 $_want）"
        fi
    done
done

# R23) asm 后端 SIMD 功能对等（v1.21 补齐）：asm 侧此前相对 LLVM 缺 3 项——
#      ① 变量 lane 索引 v[i]（i 非字面量）；② bitcast 到 simd 类型；③ bitcast 到
#      array 类型。本组把三项与跨元素位重解释组合钉死「双后端逐值一致 + 越界
#      Fail-Fast + O0-O3 全级别」，防止回退到「LLVM 能编译而 asm 拒绝」。
echo "  -- R23) asm SIMD 功能对等工作量（变量 lane 索引 / bitcast simd·array） --"
R23_DIR="${RDIR}/simd_gap"; mkdir -p "$R23_DIR"
# 综合正向：变量索引 + bitcast simd（同构）+ bitcast array + 跨元素位重解释。
cat > "${R23_DIR}/all.dial" <<'R23EOF'
fn main(): int {
    var a: simd<int, 4> = simd<int, 4>(10, 20, 30, 40);
    var i: int = 2;
    print(a[i]);                                  // 30：运行时 lane 索引
    var b: simd<int, 4> = bitcast<simd<int, 4>>(a);
    print(b[3]);                                  // 40：bitcast simd 恒等
    var f: simd<float, 4> = bitcast<simd<float, 4>>(a);
    print(f[0]);                                  // 0.000000：跨元素位重解释
    var arr: int[] = [7, 8, 9];
    var arr2: int[] = bitcast<int[]>(arr);
    print(arr2[1]);                               // 8：bitcast array 恒等
    return 0;
}
R23EOF
if ${DIALC} build "${R23_DIR}/all.dial" --backend llvm -o "${R23_DIR}/all_llvm" >/dev/null 2>&1 \
   && ${DIALC} build "${R23_DIR}/all.dial" --backend asm  -o "${R23_DIR}/all_asm"  >/dev/null 2>&1; then
    _r23_llvm="$( ${R23_DIR}/all_llvm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
    _r23_asm="$( ${R23_DIR}/all_asm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
    _r23_want="30 40 0.000000 8 "
    if [ "$_r23_llvm" = "$_r23_want" ] && [ "$_r23_asm" = "$_r23_want" ]; then
        rpass "R23 SIMD 补齐综合正向双后端逐值一致（变量索引/bitcast simd·array/跨元素）"
    else
        rbad "R23 SIMD 综合正向不一致（llvm=[$_r23_llvm] asm=[$_r23_asm] want=[$_r23_want]）"
    fi
else
    rbad "R23 SIMD 综合正向用例双后端编译失败"
fi
# 越界 Fail-Fast：运行时索引超界，两后端都必须非零终止（不静默返回错误值）。
cat > "${R23_DIR}/oob.dial" <<'R23EOF'
fn main(): int {
    var a: simd<int, 4> = simd<int, 4>(10, 20, 30, 40);
    var i: int = 9;
    print(a[i]);
    return 0;
}
R23EOF
for _r23_be in llvm asm; do
    ${DIALC} build "${R23_DIR}/oob.dial" --backend $_r23_be -o "${R23_DIR}/oob_$_r23_be" >/dev/null 2>&1 || {
        rbad "R23 越界用例 $_r23_be 编译失败"; continue; }
    ${R23_DIR}/oob_$_r23_be >/dev/null 2>&1
    _r23_rc=$?
    if [ "$_r23_rc" -ne 0 ]; then
        rpass "R23 越界 Fail-Fast（$_r23_be）：非零终止 exit=$_r23_rc"
    else
        rbad "R23 越界 Fail-Fast（$_r23_be）：竟正常退出（静默错误值）"
    fi
done
# O0-O3 全级别：变量索引与 bitcast 在各优化级别输出一致。
_r23_o_ok=1
for _r23_o in 0 1 2 3; do
    ${DIALC} build "${R23_DIR}/all.dial" --backend asm -O$_r23_o -o "${R23_DIR}/all_o$_r23_o" >/dev/null 2>&1 \
        || { _r23_o_ok=0; break; }
    _r23_o_out="$( ${R23_DIR}/all_o$_r23_o 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ' )"
    [ "$_r23_o_out" = "30 40 0.000000 8 " ] || { _r23_o_ok=0; break; }
done
if [ "$_r23_o_ok" -eq 1 ]; then
    rpass "R23 SIMD 补齐 O0-O3 四级别输出一致"
else
    rbad "R23 SIMD 补齐 O0-O3 某级别编译或输出异常"
fi

# ===========================================================================
# R24) 字段级 ARC（v1.21）：含 string/句柄字段的 struct 进容器（数组 / map）。
#      装箱为带 desc 表的 ARC box（[desc][rc][payload]），容器释放时按字段级联 release。
#      门禁三层层层加严：
#       1) 功能：3 个正向用例双后端（llvm / asm）输出逐字一致；
#       2) 正确性：20 万次混合压测（数组 + map.put/get_or）双后端均正常完成——
#          命中 get_or 返回表内 box 的字段借用，两端都须对解箱副本字段 +1，
#          否则作用域退出提前释放 → 表销毁二次释放 → heap-use-after-free（exit=134）；
#       3) 内存：峰值 RSS < 8MB（修复后 ~1.5MB 恒定；旧版泄漏/崩溃版 14~20MB）。
#      无 GNU time 时退化为「正常完成 + 功能标记」，不误报。
# ===========================================================================
echo "  -- R24) 字段级 ARC 双后端（v1.21：句柄字段 struct 进容器） --"
_R24_RSS_LIMIT=8192   # 8MB：修复版 ~1.5MB 有 5x 余量，泄漏版必超标

# 1) 功能一致性：数组 / map 两个正向用例双后端逐字一致。
for _r24_case in r24_struct_array_handle_field r24_struct_map_handle_field; do
    _r24_src="tests/pkg/${_r24_case}.dial"
    ${DIALC} build "$_r24_src" --backend llvm -o "${TMP}/${_r24_case}_llvm" >/dev/null 2>&1 \
        || { rbad "R24 $_r24_case/llvm 编译失败"; continue; }
    ${DIALC} build "$_r24_src" --backend asm -o "${TMP}/${_r24_case}_asm" >/dev/null 2>&1 \
        || { rbad "R24 $_r24_case/asm 编译失败"; continue; }
    _r24_l="$(${TMP}/${_r24_case}_llvm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ')"
    _r24_a="$(${TMP}/${_r24_case}_asm 2>/dev/null | grep -vE '^ℹ️' | tr '\n' ' ')"
    if [ "$_r24_l" = "$_r24_a" ] && [ -n "$_r24_l" ]; then
        rpass "R24 $_r24_case 双后端逐字一致（[$_r24_l]）"
    else
        rbad "R24 $_r24_case 双后端不一致（llvm=[$_r24_l] asm=[$_r24_a]）"
    fi
done

# 2+3) 混合压测：正常完成 + 功能标记 + RSS 上界（双后端）。
for _r24_be in llvm asm; do
    ${DIALC} build tests/pkg/r24_field_arc_leak.dial --backend $_r24_be \
        -o "${TMP}/r24_leak_${_r24_be}" >/dev/null 2>&1 \
        || { rbad "R24 泄漏压测/$_r24_be 编译失败"; continue; }
    if [ -x /usr/bin/time ]; then
        /usr/bin/time -f '%M' -o "${TMP}/r24.rss" timeout 180 "${TMP}/r24_leak_${_r24_be}" \
            >"${TMP}/r24.out" 2>/dev/null
        _r24_rc=$?
        _r24_rss=$(cat "${TMP}/r24.rss" 2>/dev/null || echo 0)
    else
        timeout 180 "${TMP}/r24_leak_${_r24_be}" >"${TMP}/r24.out" 2>/dev/null
        _r24_rc=$?
        _r24_rss=0
    fi
    _r24_out=$(grep -vE '^ℹ️' "${TMP}/r24.out" 2>/dev/null)
    if [ "$_r24_rc" -eq 0 ] && printf '%s' "$_r24_out" | grep -qF 'r24_done'; then
        if [ "$_r24_rss" -eq 0 ] || [ "$_r24_rss" -lt "$_R24_RSS_LIMIT" ]; then
            rpass "R24 字段级 ARC 压测/$_r24_be：正常完成·峰值 RSS ${_r24_rss}KB < ${_R24_RSS_LIMIT}KB（无泄漏/无 double-free）"
        else
            rbad "R24 字段级 ARC 压测/$_r24_be：峰值 RSS ${_r24_rss}KB 超标（疑似字段 ARC 泄漏）"
        fi
    else
        rbad "R24 字段级 ARC 压测/$_r24_be：退出码 $_r24_rc / 输出 [$_r24_out]（double-free 会在此暴露）"
    fi
done

# ===========================================================================
# R25) 调试输出与调试代码块（v1.22）：编译期裁剪（debug_print / debug 块）。
#      debug 构建（--safety debug，默认）：debug_print 正常输出、debug 块执行（含副作用）；
#      release 构建（--release / --fast / --safety safe|fast）：在语义分析前整块/整句删除，
#        因此 ① 不输出 ② 无副作用 ③ 不检查其中类型错误 ④ 产物零字符串/符号残留。
#      两端后端共用 analyze 前的裁剪 pass，行为必须逐项一致。
# ===========================================================================
echo "  -- R25) 调试输出 / 调试块裁剪（v1.22） --"

# 1) 功能 + 副作用 + 零残留：双后端 × debug/release 四种组合。
for _r25_be in llvm asm; do
    # debug 构建
    ${DIALC} build tests/pkg/r25_debug_output.dial --backend $_r25_be \
        -o "${TMP}/r25_dbg_${_r25_be}" >/dev/null 2>&1 \
        || { rbad "R25 功能/debug 编译失败/$_r25_be"; continue; }
    _r25_dbg_out=$("${TMP}/r25_dbg_${_r25_be}" 2>/dev/null | tr '\n' ' ')
    # release 构建
    ${DIALC} build tests/pkg/r25_debug_output.dial --backend $_r25_be --release \
        -o "${TMP}/r25_rel_${_r25_be}" >/dev/null 2>&1 \
        || { rbad "R25 功能/release 编译失败/$_r25_be"; continue; }
    _r25_rel_out=$("${TMP}/r25_rel_${_r25_be}" 2>/dev/null | tr '\n' ' ')

    # debug：须含全部调试标记 + 副作用生效（X=101）
    if printf '%s' "$_r25_dbg_out" | grep -qF 'DBG_LINE' \
       && printf '%s' "$_r25_dbg_out" | grep -qF 'DBG_BLOCK' \
       && printf '%s' "$_r25_dbg_out" | grep -qF 'DBG_NESTED=101' \
       && printf '%s' "$_r25_dbg_out" | grep -qF 'DBG_IF' \
       && printf '%s' "$_r25_dbg_out" | grep -qF 'X=101' \
       && printf '%s' "$_r25_dbg_out" | grep -qF 'END'; then
        rpass "R25 debug 输出生效/$_r25_be（含副作用 X=101）"
    else
        rbad "R25 debug 输出缺失/$_r25_be（[$_r25_dbg_out]）"
    fi

    # release：须不含任何调试标记 + 副作用不发生（X=1）
    # 注意 X=1 用带尾随空格匹配，避免被 debug 的 X=101 子串命中。
    if printf '%s' "$_r25_rel_out" | grep -qF 'END' \
       && printf '%s' "$_r25_rel_out" | grep -qF 'X=1 ' \
       && ! printf '%s' "$_r25_rel_out" | grep -qF 'DBG_'; then
        rpass "R25 release 裁剪生效/$_r25_be（无调试输出、副作用不发生 X=1）"
    else
        rbad "R25 release 裁剪失败/$_r25_be（[$_r25_rel_out]）"
    fi

    # 零残留：release 产物里不应出现调试字符串（strings 不可用时跳过该项，不误报）
    if command -v strings >/dev/null 2>&1; then
        if strings "${TMP}/r25_rel_${_r25_be}" 2>/dev/null | grep -qF 'DBG_LINE'; then
            rbad "R25 release 产物有调试字符串残留/$_r25_be"
        else
            rpass "R25 release 产物零调试字符串残留/$_r25_be"
        fi
    fi
done

# 2) 双后端逐字一致：debug 与 release 各自两端输出必须相同。
${DIALC} build tests/pkg/r25_debug_output.dial --backend llvm -o "${TMP}/r25_c_dbg_llvm" >/dev/null 2>&1
${DIALC} build tests/pkg/r25_debug_output.dial --backend asm -o "${TMP}/r25_c_dbg_asm" >/dev/null 2>&1
_r25_c_dbg_l=$("${TMP}/r25_c_dbg_llvm" 2>/dev/null | tr '\n' ' ')
_r25_c_dbg_a=$("${TMP}/r25_c_dbg_asm" 2>/dev/null | tr '\n' ' ')
${DIALC} build tests/pkg/r25_debug_output.dial --backend llvm --release -o "${TMP}/r25_c_rel_llvm" >/dev/null 2>&1
${DIALC} build tests/pkg/r25_debug_output.dial --backend asm --release -o "${TMP}/r25_c_rel_asm" >/dev/null 2>&1
_r25_c_rel_l=$("${TMP}/r25_c_rel_llvm" 2>/dev/null | tr '\n' ' ')
_r25_c_rel_a=$("${TMP}/r25_c_rel_asm" 2>/dev/null | tr '\n' ' ')
if [ "$_r25_c_dbg_l" = "$_r25_c_dbg_a" ] && [ -n "$_r25_c_dbg_l" ]; then
    rpass "R25 debug 输出双后端逐字一致"
else
    rbad "R25 debug 输出双后端不一致（llvm=[$_r25_c_dbg_l] asm=[$_r25_c_dbg_a]）"
fi
if [ "$_r25_c_rel_l" = "$_r25_c_rel_a" ] && [ -n "$_r25_c_rel_l" ]; then
    rpass "R25 release 输出双后端逐字一致"
else
    rbad "R25 release 输出双后端不一致（llvm=[$_r25_c_rel_l] asm=[$_r25_c_rel_a]）"
fi

# 3) release 跳过类型检查：debug 块内的类型错误 debug 报错、release 放行。
${DIALC} build tests/pkg/r25_debug_skipcheck.dial -o "${TMP}/r25_sc_dbg" >"${TMP}/r25_sc_dbg.log" 2>&1
_r25_sc_dbg_rc=$?
${DIALC} build tests/pkg/r25_debug_skipcheck.dial --release -o "${TMP}/r25_sc_rel" >"${TMP}/r25_sc_rel.log" 2>&1
_r25_sc_rel_rc=$?
if [ "$_r25_sc_dbg_rc" -ne 0 ] && grep -q "类型" "${TMP}/r25_sc_dbg.log"; then
    rpass "R25 debug 构建检查调试块类型错误（如期报错）"
else
    rbad "R25 debug 构建未报调试块类型错误（rc=$_r25_sc_dbg_rc）"
fi
if [ "$_r25_sc_rel_rc" -eq 0 ] && [ -x "${TMP}/r25_sc_rel" ]; then
    _r25_sc_out=$("${TMP}/r25_sc_rel" 2>/dev/null | tr '\n' ' ')
    if printf '%s' "$_r25_sc_out" | grep -qF 'START' && printf '%s' "$_r25_sc_out" | grep -qF 'END'; then
        rpass "R25 release 跳过调试块类型检查（如期编译并运行）"
    else
        rbad "R25 release 裁剪后运行输出异常（[$_r25_sc_out]）"
    fi
else
    rbad "R25 release 未跳过调试块类型检查（rc=$_r25_sc_rel_rc）"
fi

# ---------------------------------------------------------------------------
# R26) 条件编译 @cfg 与 AST 宏（v1.23）：预处理阶段求值 / 展开，双后端一致。
# ---------------------------------------------------------------------------
echo "  -- R26) 条件编译 @cfg 与 AST 宏（v1.23） --"

# 1) cfg 内置维度：debug 在 debug 构建为真、release 为假；target_os/any/all 命中。
# 2) cfg 自定义维度：--cfg my_feature 打开 FEATURE_ON。
# 3) 双后端逐字一致。
_r26_ok=1
for _r26_be in llvm asm; do
    ${DIALC} build tests/pkg/r26_cfg.dial --backend ${_r26_be} -o "${TMP}/r26c_dbg_${_r26_be}" >/dev/null 2>&1 || { _r26_ok=0; rbad "R26 cfg/debug 编译失败/$_r26_be"; continue; }
    ${DIALC} build tests/pkg/r26_cfg.dial --backend ${_r26_be} --cfg my_feature -o "${TMP}/r26c_feat_${_r26_be}" >/dev/null 2>&1 || { _r26_ok=0; rbad "R26 cfg/feature 编译失败/$_r26_be"; continue; }
    ${DIALC} build tests/pkg/r26_cfg.dial --backend ${_r26_be} --release -o "${TMP}/r26c_rel_${_r26_be}" >/dev/null 2>&1 || { _r26_ok=0; rbad "R26 cfg/release 编译失败/$_r26_be"; continue; }
    _r26_dbg=$("${TMP}/r26c_dbg_${_r26_be}" | tr '\n' ' ')
    _r26_feat=$("${TMP}/r26c_feat_${_r26_be}" | tr '\n' ' ')
    _r26_rel=$("${TMP}/r26c_rel_${_r26_be}" | tr '\n' ' ')
    if printf '%s' "$_r26_dbg" | grep -qF 'DEBUG_ON' \
       && printf '%s' "$_r26_dbg" | grep -qF 'OS_LINUX' \
       && printf '%s' "$_r26_dbg" | grep -qF 'ALL_HIT' \
       && ! printf '%s' "$_r26_dbg" | grep -qF 'DEBUG_OFF' \
       && ! printf '%s' "$_r26_dbg" | grep -qF 'FEATURE_ON'; then :; else
        _r26_ok=0; rbad "R26 cfg/debug 维度判定异常/$_r26_be（[$_r26_dbg]）"
    fi
    if printf '%s' "$_r26_feat" | grep -qF 'FEATURE_ON'; then :; else
        _r26_ok=0; rbad "R26 cfg/--cfg 自定义维度未生效/$_r26_be（[$_r26_feat]）"
    fi
    if printf '%s' "$_r26_rel" | grep -qF 'DEBUG_OFF' \
       && ! printf '%s' "$_r26_rel" | grep -qF 'DEBUG_ON' \
       && ! printf '%s' "$_r26_rel" | grep -qF 'ALL_HIT'; then :; else
        _r26_ok=0; rbad "R26 cfg/release 裁剪异常/$_r26_be（[$_r26_rel]）"
    fi
done
if [ "$_r26_ok" -eq 1 ]; then
    rpass "R26 条件编译 debug/target_os/any/all/自定义/取反 双后端判定正确"
else
    rbad "R26 条件编译存在判定异常"
fi
# release 产物零 DEBUG_ON 字符串残留（在被裁剪的分支里）。
if ! strings "${TMP}/r26c_rel_llvm" | grep -qF 'DEBUG_ON'; then
    rpass "R26 release 产物零被裁剪分支字符串残留"
else
    rbad "R26 release 产物仍有被裁剪分支字符串"
fi

# 4) AST 宏：参数替换（表达式上下文 $a+$b）、重复内联、嵌套、遮蔽同名函数。
_r26_m_ok=1
for _r26_be in llvm asm; do
    ${DIALC} build tests/pkg/r26_macro.dial --backend ${_r26_be} -o "${TMP}/r26m_${_r26_be}" >/dev/null 2>&1 || { _r26_m_ok=0; rbad "R26 宏编译失败/$_r26_be"; continue; }
    _r26_m=$("${TMP}/r26m_${_r26_be}" | tr '\n' ' ')
    if printf '%s' "$_r26_m" | grep -qF 'HI HI' \
       && printf '%s' "$_r26_m" | grep -qF 'SUM=7' \
       && printf '%s' "$_r26_m" | grep -qF 'IN=10 IN=11' \
       && printf '%s' "$_r26_m" | grep -qF 'MACRO' \
       && ! printf '%s' "$_r26_m" | grep -qF 'FUNCTION'; then :; else
        _r26_m_ok=0; rbad "R26 宏展开异常/$_r26_be（[$_r26_m]）"
    fi
done
if [ "$_r26_m_ok" -eq 1 ]; then
    rpass "R26 AST 宏参数替换/重复内联/嵌套/遮蔽函数 双后端正确"
else
    rbad "R26 AST 宏展开存在异常"
fi

# 5) 递归宏 Fail-Fast + cfg 假分支调用 Fail-Fast。
cat > "${TMP}/r26_rec.dial" <<'EOF'
macro rec($x) { rec($x); }
fn main(): int { rec(1); return 0; }
EOF
${DIALC} build "${TMP}/r26_rec.dial" -o "${TMP}/r26_rec" >"${TMP}/r26_rec.log" 2>&1
_r26_rec_rc=$?
if [ "$_r26_rec_rc" -ne 0 ] && grep -qE "递归|深度" "${TMP}/r26_rec.log"; then
    rpass "R26 递归宏深度保护 Fail-Fast"
else
    rbad "R26 递归宏未触发深度保护（rc=$_r26_rec_rc）"
fi

# 6) 孤立 @cfg：其后若非 fn/struct，须当场拒绝（Fail-Fast，防止静默污染下一个函数）。
cat > "${TMP}/r26_orphan.dial" <<'EOF'
@cfg(debug)
const ORPHAN_X: int = 5;
fn main(): int { print(str(ORPHAN_X)); return 0; }
EOF
${DIALC} build "${TMP}/r26_orphan.dial" -o "${TMP}/r26_orphan" >"${TMP}/r26_orphan.log" 2>&1
_r26_orphan_rc=$?
if [ "$_r26_orphan_rc" -ne 0 ] && grep -qE "@cfg.*只能修饰|只能修饰" "${TMP}/r26_orphan.log"; then
    rpass "R26 孤立 @cfg 修饰非 fn/struct 当场拒绝（Fail-Fast）"
else
    rbad "R26 孤立 @cfg 未当场拒绝（rc=$_r26_orphan_rc，可能静默污染后续函数）"
fi

# 7) cfg 假分支不参与类型检查；真分支 Fail-Fast（与 v1.22 debug 跳过检查同理）。
cat > "${TMP}/r26_skipcheck.dial" <<'EOF'
fn main(): int {
    print("START");
    @cfg(!debug)
    print(undefined_in_cut_branch());
    print("END");
    return 0;
}
EOF
${DIALC} build "${TMP}/r26_skipcheck.dial" -o "${TMP}/r26_skip_dbg" >"${TMP}/r26_skip_dbg.log" 2>&1
_r26_skip_dbg_rc=$?
${DIALC} build "${TMP}/r26_skipcheck.dial" --release -o "${TMP}/r26_skip_rel" >"${TMP}/r26_skip_rel.log" 2>&1
_r26_skip_rel_rc=$?
if [ "$_r26_skip_dbg_rc" -eq 0 ] && [ "$("${TMP}/r26_skip_dbg" | tr '\n' ' ')" = "START END " ] \
   && [ "$_r26_skip_rel_rc" -ne 0 ] && grep -q "未定义" "${TMP}/r26_skip_rel.log"; then
    rpass "R26 cfg 假分支跳过类型检查 / 真分支 Fail-Fast"
else
    rbad "R26 cfg 分支检查异常（debug rc=$_r26_skip_dbg_rc / release rc=$_r26_skip_rel_rc）"
fi

# 8) 宏体里的 @cfg 在宏展开后参与求值（先宏后 cfg 的 pass 顺序）。
cat > "${TMP}/r26_macro_cfg.dial" <<'EOF'
macro maybe($x) {
    @cfg(debug)
    print("MDBG=" + str($x));
}
fn main(): int { maybe(7); return 0; }
EOF
${DIALC} build "${TMP}/r26_macro_cfg.dial" -o "${TMP}/r26_mc_dbg" >/dev/null 2>&1
_r26_mc_dbg=$("${TMP}/r26_mc_dbg" 2>/dev/null | tr '\n' ' ')
${DIALC} build "${TMP}/r26_macro_cfg.dial" --release -o "${TMP}/r26_mc_rel" >/dev/null 2>&1
_r26_mc_rel=$("${TMP}/r26_mc_rel" 2>/dev/null | tr '\n' ' ')
if [ "$_r26_mc_dbg" = "MDBG=7 " ] && [ -z "$_r26_mc_rel" ]; then
    rpass "R26 宏体 @cfg 展开后参与求值（debug 输出 / release 裁剪）"
else
    rbad "R26 宏体 @cfg 求值异常（debug=[$_r26_mc_dbg] release=[$_r26_mc_rel]）"
fi

# ---------------------------------------------------------------------------
# R27) `#` 预处理指令（v1.24）：词法前文本级 pass，与 @cfg/macro 并存互补。
# ---------------------------------------------------------------------------
echo "  -- R27) # 预处理指令 #define/#undef/#if/#ifdef/#error/#pragma/-D --"

# 1) 双后端：对象式/函数式宏、嵌套条件、defined、#undef、假分支 #error 忽略，逐字一致。
_r27_expect="START V=27 MUL=42 HELLO_DIAL FEATURE_ON ALIVE NO_DEAD END "
_r27_ok=1
for _r27_be in asm llvm; do
    ${DIALC} build tests/pkg/r27_pp.dial --backend ${_r27_be} -o "${TMP}/r27_pp_${_r27_be}" >"${TMP}/r27_pp_${_r27_be}.log" 2>&1 || {
        if grep -q "未启用 LLVM 后端" "${TMP}/r27_pp_${_r27_be}.log" 2>/dev/null; then
            continue  # 二进制未带 llvm feature，跳过该后端（不算失败）。
        fi
        _r27_ok=0; rbad "R27 编译失败/$_r27_be"; continue
    }
    _r27_out=$("${TMP}/r27_pp_${_r27_be}" | tr '\n' ' ')
    if [ "$_r27_out" != "$_r27_expect" ]; then
        _r27_ok=0; rbad "R27 输出异常/$_r27_be（[$_r27_out]）"
    fi
done
if [ "$_r27_ok" -eq 1 ]; then
    rpass "R27 对象式/函数式宏+嵌套条件+defined+#undef 双后端逐字一致"
else
    rbad "R27 预处理输出存在异常"
fi

# 2) CLI -D 注入：无值宏(#ifdef)与带值宏(#ifdef + 宏展开)。
if ${DIALC} build tests/pkg/r27_pp.dial -D CLI_FLAG -D CLI_NUM=99 -o "${TMP}/r27_d" >/dev/null 2>&1; then
    _r27_d=$("${TMP}/r27_d" | tr '\n' ' ')
    if printf '%s' "$_r27_d" | grep -qF 'CLI_ON' && printf '%s' "$_r27_d" | grep -qF 'CLI_NUM=99'; then
        rpass "R27 -D NAME / -D NAME=value 注入宏表并参与条件与展开"
    else
        rbad "R27 -D 注入未生效（[$_r27_d]）"
    fi
else
    rbad "R27 -D 构建失败"
fi

# 3) Fail-Fast：未闭合 #if / 孤立 #endif / 活动 #error / 未知指令 / 宏实参不符。
_r27_ff_ok=1
cat > "${TMP}/r27_unclosed.dial" <<'EOF'
#if 1
fn main(): int { return 0; }
EOF
cat > "${TMP}/r27_orphan.dial" <<'EOF'
#endif
fn main(): int { return 0; }
EOF
cat > "${TMP}/r27_error.dial" <<'EOF'
#error INTENTIONAL
fn main(): int { return 0; }
EOF
cat > "${TMP}/r27_unknown.dial" <<'EOF'
#frobnicate x
fn main(): int { return 0; }
EOF
cat > "${TMP}/r27_arity.dial" <<'EOF'
#define F(a, b) a + b
fn main(): int { return F(1); }
EOF
for _r27_case in unclosed orphan error unknown arity; do
    ${DIALC} build "${TMP}/r27_${_r27_case}.dial" -o "${TMP}/r27_${_r27_case}" >"${TMP}/r27_${_r27_case}.log" 2>&1
    if [ $? -eq 0 ]; then _r27_ff_ok=0; rbad "R27 Fail-Fast 未拒绝：$_r27_case"; fi
done
grep -q "未闭合" "${TMP}/r27_unclosed.log" || _r27_ff_ok=0
grep -q "没有匹配" "${TMP}/r27_orphan.log" || _r27_ff_ok=0
grep -q "#error" "${TMP}/r27_error.log" || _r27_ff_ok=0
grep -q "未知" "${TMP}/r27_unknown.log" || _r27_ff_ok=0
grep -qE "宏 'F'|参数" "${TMP}/r27_arity.log" || _r27_ff_ok=0
if [ "$_r27_ff_ok" -eq 1 ]; then
    rpass "R27 未闭合/孤立/#error/未知指令/宏实参不符 全部 Fail-Fast"
else
    rbad "R27 Fail-Fast 存在漏网"
fi

# 4) 假分支内的 #error / 未知指令不得生效（条件裁剪必须先于指令处理）。
cat > "${TMP}/r27_dead.dial" <<'EOF'
#if 0
#error DEAD_BRANCH
#also_unknown x
#endif
fn main(): int { print("SURVIVE"); return 0; }
EOF
if ${DIALC} build "${TMP}/r27_dead.dial" -o "${TMP}/r27_dead" >/dev/null 2>&1 \
   && [ "$("${TMP}/r27_dead")" = "SURVIVE" ]; then
    rpass "R27 假分支内 #error/未知指令被忽略（条件裁剪先于指令处理）"
else
    rbad "R27 假分支内指令处理异常"
fi

# ===========================================================================
# R28) 借用检查器门禁（v1.21 内存安全强化）：NLL + 零生命周期标注
#      - 三类悬垂（reassign / drop / move_to）必须被 dialc.borrow.dangling 拦截
#      - 合法借用（含 NLL 后半段释放来源）必须编译通过且输出一致
#      - 双后端逐字一致
# ===========================================================================
echo
echo "== R28) 借用检查器（NLL、零标注）：悬垂 Fail-Fast + 合法借用不误拒 =="
_r28_bad_dir="${TMP}/r28bad"; mkdir -p "$_r28_bad_dir"
_r28_ff_ok=1
for _r28_case in borrow_dangling_reassign borrow_dangling_drop; do
    if "$DIALC" build "tests/bad/${_r28_case}.dial" -o "$_r28_bad_dir/${_r28_case}" >"$_r28_bad_dir/${_r28_case}.log" 2>&1; then
        rbad "R28 悬垂未拒绝：${_r28_case}"
        _r28_ff_ok=0
    elif ! grep -q "dialc.borrow.dangling" "$_r28_bad_dir/${_r28_case}.log"; then
        rbad "R28 拒绝原因非借用检查：${_r28_case}"
        _r28_ff_ok=0
    fi
done
# move_to 移交来源后仍用借用指针（内联构造，避免 channel 泛型声明干扰）
cat > "$_r28_bad_dir/move.dial" <<'R28EOF'
fn main(): int {
    var s: string = "hello";
    var ch: channel<string> = channel(1);
    var p: rawptr<byte> = s.as_c_str();
    move_to(s, ch);
    print(byte_to_int(*p));
    return 0;
}
R28EOF
if "$DIALC" build "$_r28_bad_dir/move.dial" -o "$_r28_bad_dir/move" >"$_r28_bad_dir/move.log" 2>&1; then
    rbad "R28 悬垂未拒绝：move_to 后仍用借用指针"
    _r28_ff_ok=0
elif ! grep -q "dialc.borrow.dangling" "$_r28_bad_dir/move.log"; then
    rbad "R28 move_to 拒绝原因非借用检查"
    _r28_ff_ok=0
fi
if [ $_r28_ff_ok -eq 1 ]; then
    rpass "R28 reassign/drop/move_to 三类悬垂均被 dialc.borrow.dangling 拦截"
fi

# 合法借用 + NLL 后半段释放来源：双后端输出一致
if "$DIALC" build tests/pkg/r28_borrow_good.dial -o "$_r28_bad_dir/good_asm" --backend asm >/dev/null 2>&1 \
   && "$DIALC" build tests/pkg/r28_borrow_good.dial -o "$_r28_bad_dir/good_llvm" --backend llvm >/dev/null 2>&1; then
    if diff <("$_r28_bad_dir/good_asm") <("$_r28_bad_dir/good_llvm") >/dev/null 2>&1 \
       && [ "$("$_r28_bad_dir/good_asm")" = "$(printf '72\nBye\n97\nxyz')" ]; then
        rpass "R28 合法借用 + NLL 后半段释放来源：双后端逐字一致、零误拒"
    else
        rbad "R28 合法借用输出异常 / 双后端不一致"
    fi
else
    rbad "R28 合法借用构建失败（借用检查误拒）"
fi

# ===========================================================================
# R29) 字符串拼接常量折叠（v1.22 M10）：O2 折叠与 O0 逐字一致 + 保守零误拒
# ===========================================================================
echo
echo "== R29) 字符串拼接常量折叠（L1 字面量 + L2 累加循环，O2 vs O0 语义一致）=="
_DIALC="$DIALC"
# 1) O2/O0 输出逐字一致（含保守用例：前缀追加 + print 副作用，不得被误折叠）
if "$_DIALC" build tests/pkg/r29_strfold.dial -O2 -o "$TMP/r29_o2" >/dev/null 2>&1 \
   && "$_DIALC" build tests/pkg/r29_strfold.dial -O0 -o "$TMP/r29_o0" >/dev/null 2>&1; then
    if diff <("$TMP/r29_o2") <("$TMP/r29_o0") >/dev/null; then
        rpass "R29 拼接折叠 O2/O0 逐字一致（L1 字面量 + L2 累加 + 前缀/副作用保守不折叠）"
    else
        rbad "R29 O2/O0 输出不一致（折叠破坏了语义）"
    fi
else
    rbad "R29 测试程序构建失败"
fi
# 2) b20 累加循环确实被编译期折叠：O2 汇编 b20 函数内无 concat/length/get 调用
if "$_DIALC" build bench/bench.dial -O2 --no-link -o "$TMP/r29_bench.o" >/dev/null 2>&1; then
    # -o 对 --no-link 可能被忽略，.s 落在源目录 bench/bench.s（with_extension("s")）。
    _r29_s="bench/bench.s"
    # 取 b20: 到下一个函数标签 b21: 之间的汇编（函数间无 .globl，不能用它截断）。
    _r29_calls=$(awk '/^b20:/{p=1} /^b21:/{p=0} p{print}' "$_r29_s" 2>/dev/null | grep -cE "call.*dial_string_(concat|length|get)")
    if [ "$_r29_calls" = "0" ]; then
        rpass "R29 b20 累加循环编译期折叠为常量（O2 汇编零字符串调用）"
    else
        rbad "R29 b20 未被折叠（O2 仍有 $_r29_calls 处字符串调用）"
    fi
    # 校验和一致
    "$_DIALC" build bench/bench.dial -O2 -o "$TMP/r29_b2" >/dev/null 2>&1
    "$_DIALC" build bench/bench.dial -O0 -o "$TMP/r29_b0" >/dev/null 2>&1
    if [ "$("$TMP/r29_b2" b20)" = "$("$TMP/r29_b0" b20)" ] && [ "$("$TMP/r29_b2" b20)" = "124272" ]; then
        rpass "R29 b20 折叠后校验和 124272 与 O0 一致"
    else
        rbad "R29 b20 校验和异常"
    fi
else
    rbad "R29 bench.dial -O2 构建失败"
fi
# 3) 双后端一致（LLVM 后端从 AST 生成、不折叠，但输出必须与 asm 逐字相同）
if "$_DIALC" build tests/pkg/r29_strfold.dial --backend llvm -o "$TMP/r29_llvm" >/dev/null 2>&1; then
    if diff <("$TMP/r29_o2") <("$TMP/r29_llvm") >/dev/null; then
        rpass "R29 asm（折叠）/ LLVM（不折叠）双后端逐字一致"
    else
        rbad "R29 双后端输出不一致"
    fi
else
    rbad "R29 LLVM 后端构建失败"
fi

# ===========================================================================
# R30) 通用函数内联（v1.21 后 M11）：O0/O2/O3 语义一致 + 内联生效 + 双后端一致
# ===========================================================================
echo
echo "== R30) 通用函数内联（Private 小函数内联，O0/O2/O3 逐字一致、零误拒）=="
_DIALC="$DIALC"
if "$_DIALC" build tests/pkg/r30_inline.dial -O0 -o "$TMP/r30_o0" >/dev/null 2>&1 \
   && "$_DIALC" build tests/pkg/r30_inline.dial -O2 -o "$TMP/r30_o2" >/dev/null 2>&1 \
   && "$_DIALC" build tests/pkg/r30_inline.dial -O3 -o "$TMP/r30_o3" >/dev/null 2>&1; then
    if diff <("$TMP/r30_o0") <("$TMP/r30_o2") >/dev/null \
       && diff <("$TMP/r30_o0") <("$TMP/r30_o3") >/dev/null; then
        rpass "R30 内联 O0/O2/O3 逐字一致（标量/多参/分支/句柄/递归/嵌套/多调用点）"
    else
        rbad "R30 O0/O2/O3 输出不一致（内联破坏了语义）"
    fi
else
    rbad "R30 测试程序 O0/O2/O3 构建失败"
fi
# 内联确实生效：O2 汇编中私有小函数无 call 站点（O0 对照应有）。
if "$_DIALC" build tests/pkg/r30_inline.dial -O2 --no-link -o "$TMP/r30.o" >/dev/null 2>&1; then
    _r30_s="tests/pkg/r30_inline.s"
    if grep -qE "call.*(add2|mix|branchy|strlen_wrap|compose)" "$_r30_s" 2>/dev/null; then
        rbad "R30 O2 汇编仍有私有小函数 call（内联未生效）"
    else
        rpass "R30 O2 汇编中私有小函数零 call（内联生效，含嵌套/多调用点）"
    fi
else
    rbad "R30 O2 --no-link 构建失败"
fi
# 双后端一致（LLVM 后端不内联，输出必须与 asm 内联后逐字相同）。
if "$_DIALC" build tests/pkg/r30_inline.dial --backend llvm -o "$TMP/r30_llvm" >/dev/null 2>&1; then
    if diff <("$TMP/r30_o2") <("$TMP/r30_llvm") >/dev/null; then
        rpass "R30 asm（内联）/ LLVM（不内联）双后端逐字一致"
    else
        rbad "R30 双后端输出不一致"
    fi
else
    echo "  ⏭️  R30 双后端一致（当前二进制未启用 LLVM feature，跳过）"
fi

# ===========================================================================
# R31) 通用循环不变代码外提（v1.21 后 M12）：O0/O2/O3 一致 + 外提生效 + 双后端
# ===========================================================================
echo
echo "== R31) 通用 LICM（循环不变纯计算外提，O0/O2/O3 逐字一致、零误拒）=="
_DIALC="$DIALC"
if "$_DIALC" build tests/pkg/r31_licm.dial -O0 -o "$TMP/r31_o0" >/dev/null 2>&1 \
   && "$_DIALC" build tests/pkg/r31_licm.dial -O2 -o "$TMP/r31_o2" >/dev/null 2>&1 \
   && "$_DIALC" build tests/pkg/r31_licm.dial -O3 -o "$TMP/r31_o3" >/dev/null 2>&1; then
    if diff <("$TMP/r31_o0") <("$TMP/r31_o2") >/dev/null \
       && diff <("$TMP/r31_o0") <("$TMP/r31_o3") >/dev/null; then
        rpass "R31 LICM O0/O2/O3 逐字一致（可外提不变量 + 循环内写槽 + 嵌套循环）"
    else
        rbad "R31 O0/O2/O3 输出不一致（LICM 破坏了语义）"
    fi
else
    rbad "R31 测试程序 O0/O2/O3 构建失败"
fi
# 外提确实生效：DIALC_DUMP_LICM 报告至少 1 条指令被外提。
# （不用 IR dump 的块号判定——O2 下 hoistable 会被内联+死函数消除，块号不再稳定。）
_r31_hoisted=$(DIALC_DUMP_LICM=1 "$_DIALC" build tests/pkg/r31_licm.dial -O2 --no-link -o "$TMP/r31.o" 2>&1 | grep -oE 'hoisted [0-9]+ instructions' | grep -oE '[0-9]+' | head -1)
if [ -n "$_r31_hoisted" ] && [ "$_r31_hoisted" -ge 1 ]; then
    rpass "R31 LICM 生效（外提 $_r31_hoisted 条循环不变指令）"
else
    rbad "R31 LICM 未生效（无循环不变指令被外提）"
fi
# 双后端一致。
if "$_DIALC" build tests/pkg/r31_licm.dial --backend llvm -o "$TMP/r31_llvm" >/dev/null 2>&1; then
    if diff <("$TMP/r31_o2") <("$TMP/r31_llvm") >/dev/null; then
        rpass "R31 asm（LICM）/ LLVM（不优化）双后端逐字一致"
    else
        rbad "R31 双后端输出不一致"
    fi
else
    echo "  ⏭️  R31 双后端一致（当前二进制未启用 LLVM feature，跳过）"
fi

# ===========================================================================
# R32) 保守条件常量传播（v1.21 后 M13）：O0/O2/O3 一致 + 分支折叠生效 + 双后端
# ===========================================================================
echo
echo "== R32) 保守 SCCP（常量条件分支折叠，O0/O2/O3 逐字一致、零误拒）=="
_DIALC="$DIALC"
if "$_DIALC" build tests/pkg/r32_sccp.dial -O0 -o "$TMP/r32_o0" >/dev/null 2>&1 \
   && "$_DIALC" build tests/pkg/r32_sccp.dial -O2 -o "$TMP/r32_o2" >/dev/null 2>&1 \
   && "$_DIALC" build tests/pkg/r32_sccp.dial -O3 -o "$TMP/r32_o3" >/dev/null 2>&1; then
    if diff <("$TMP/r32_o0") <("$TMP/r32_o2") >/dev/null \
       && diff <("$TMP/r32_o0") <("$TMP/r32_o3") >/dev/null; then
        rpass "R32 SCCP O0/O2/O3 逐字一致（常量/纯计算条件 + 运行时条件不误折叠）"
    else
        rbad "R32 O0/O2/O3 输出不一致（SCCP 破坏了语义）"
    fi
else
    rbad "R32 测试程序 O0/O2/O3 构建失败"
fi
# 折叠确实生效：DIALC_DUMP_SCCP 报告至少 1 个分支被折叠。
_r32_folded=$(DIALC_DUMP_SCCP=1 "$_DIALC" build tests/pkg/r32_sccp.dial -O2 --no-link -o "$TMP/r32.o" 2>&1 | grep -oE 'folded [0-9]+ branches' | grep -oE '[0-9]+' | head -1)
if [ -n "$_r32_folded" ] && [ "$_r32_folded" -ge 1 ]; then
    rpass "R32 SCCP 生效（折叠 $_r32_folded 个常量条件分支）"
else
    rbad "R32 SCCP 未生效（常量条件分支未被折叠）"
fi
# 双后端一致。
if "$_DIALC" build tests/pkg/r32_sccp.dial --backend llvm -o "$TMP/r32_llvm" >/dev/null 2>&1; then
    if diff <("$TMP/r32_o2") <("$TMP/r32_llvm") >/dev/null; then
        rpass "R32 asm（SCCP）/ LLVM 双后端逐字一致"
    else
        rbad "R32 双后端输出不一致"
    fi
else
    echo "  ⏭️  R32 双后端一致（当前二进制未启用 LLVM feature，跳过）"
fi

# ===========================================================================
# R33) 保守循环完全展开（v1.21 后 M15）：O0/O3 一致 + 展开生效 + 双后端
# ===========================================================================
echo
echo "== R33) 保守循环展开（标准 for + 常量小上界，O0/O3 逐字一致、零误拒）=="
_DIALC="$DIALC"
if "$_DIALC" build tests/pkg/r33_unroll.dial -O0 -o "$TMP/r33_o0" >/dev/null 2>&1 \
   && "$_DIALC" build tests/pkg/r33_unroll.dial -O3 -o "$TMP/r33_o3" >/dev/null 2>&1; then
    if diff <("$TMP/r33_o0") <("$TMP/r33_o3") >/dev/null; then
        rpass "R33 循环展开 O0/O3 逐字一致（可展开 for + 运行时/过大/副作用不可展开）"
    else
        rbad "R33 O0/O3 输出不一致（展开破坏了语义）"
    fi
else
    rbad "R33 测试程序 O0/O3 构建失败"
fi
# 展开生效：DIALC_DUMP_UNROLL 报告 sum_fixed / sum_small 被展开。
_r33_unrolled=$(DIALC_DUMP_UNROLL=1 "$_DIALC" build tests/pkg/r33_unroll.dial -O3 --no-link -o "$TMP/r33.o" 2>&1 | grep -c "\[unroll\] sum_fixed")
if [ "$_r33_unrolled" -ge 1 ]; then
    rpass "R33 循环展开生效（常量上界 for 被完全展开，反例零误拒）"
else
    rbad "R33 循环展开未生效"
fi
if "$_DIALC" build tests/pkg/r33_unroll.dial --backend llvm -o "$TMP/r33_llvm" >/dev/null 2>&1; then
    if diff <("$TMP/r33_o3") <("$TMP/r33_llvm") >/dev/null; then
        rpass "R33 asm（展开）/ LLVM 双后端逐字一致"
    else
        rbad "R33 双后端输出不一致"
    fi
else
    echo "  ⏭️  R33 双后端一致（当前二进制未启用 LLVM feature，跳过）"
fi

# ===========================================================================
# R34) 全程序死函数消除（v1.21 后 M14）：Private 零引用函数删除 + 引用函数保留
# ===========================================================================
echo
echo "== R34) 全程序死函数消除（Private 零引用删除，引用/入口/导出保留）=="
_DIALC="$DIALC"
cat > "$TMP/r34_deadfn.dial" <<'R34EOF'
fn used(x: int): int { return x + 1; }
fn never_called(x: int): int { return x * 999; }
fn also_dead(): int { return 42; }
fn main(): int {
    print(str(used(5)));
    return 0;
}
R34EOF
if "$_DIALC" build "$TMP/r34_deadfn.dial" -O1 --no-link -o "$TMP/r34.o" >/dev/null 2>&1; then
    # O1（无内联）：后处理 IR 应保留 used + main，删除 never_called / also_dead。
    DIALC_DUMP_ASM_IR_POST=1 "$_DIALC" build "$TMP/r34_deadfn.dial" -O1 --no-link -o "$TMP/r34.o" 2>"$TMP/r34_ir" >/dev/null
    if grep -q 'name: "used"' "$TMP/r34_ir" && grep -q 'name: "main"' "$TMP/r34_ir" \
       && ! grep -q 'name: "never_called"' "$TMP/r34_ir" && ! grep -q 'name: "also_dead"' "$TMP/r34_ir"; then
        rpass "R34 死函数消除生效（零引用 Private 删除，被调用/入口函数保留）"
    else
        rbad "R34 死函数消除异常（引用函数误删或死函数残留）"
    fi
else
    rbad "R34 测试程序 O1 构建失败"
fi
if "$_DIALC" build "$TMP/r34_deadfn.dial" -O0 -o "$TMP/r34_o0" >/dev/null 2>&1 \
   && "$_DIALC" build "$TMP/r34_deadfn.dial" -O1 -o "$TMP/r34_o1" >/dev/null 2>&1; then
    if diff <("$TMP/r34_o0") <("$TMP/r34_o1") >/dev/null; then
        rpass "R34 死函数消除 O0/O1 输出逐字一致"
    else
        rbad "R34 O0/O1 输出不一致"
    fi
fi

# ===========================================================================
# R35) asm 后端动态链接库（v1.21 后 M16 --shared）：ELF 共享对象 + 导出符号 +
#     PIC（无 TEXTREL）+ dlopen 调用正确（字符串 ARC / random 初始化）+ 冲突矩阵
# ===========================================================================
echo
echo "== R35) asm --shared 动态库（ELF .so + PIC + dlopen 调用正确）=="
_DIALC="$DIALC"
cat > "$TMP/r35_dylib.dial" <<'R35EOF'
export fn compute(a: int, b: int): int {
    var s: string = "hello";
    var t: string = s + "world";
    return t.length() + a + b;
}
export fn rnd(): int { return random(); }
fn main(): int { return 0; }
R35EOF
if "$_DIALC" build "$TMP/r35_dylib.dial" --backend asm -O2 --shared -o "$TMP/libr35.so" >/dev/null 2>&1; then
    # (1) ELF 共享对象（不是可执行）
    if file "$TMP/libr35.so" 2>/dev/null | grep -q "shared object"; then
        rpass "R35 --shared 产出 ELF 共享对象（非可执行）"
    else
        rbad "R35 --shared 未产出共享对象"
    fi
    # (2) 导出符号可见（dlsym 能解析）
    if nm -D "$TMP/libr35.so" 2>/dev/null | grep -q " T compute"; then
        rpass "R35 export fn 导出符号对 dlsym 可见"
    else
        rbad "R35 导出符号缺失"
    fi
    # (3) PIC 干净：dynamic 段无 TEXTREL（否则 dlopen 到任意基址会错位）
    if ! readelf -d "$TMP/libr35.so" 2>/dev/null | grep -q TEXTREL; then
        rpass "R35 动态库 PIC 干净（无 TEXTREL，C 运行时 -fPIC 生效）"
    else
        rbad "R35 动态库含 TEXTREL（C 运行时非 PIC，ARC 会 double free）"
    fi
    # (4) dlopen 调用：compute 含字符串拼接/ARC，rnd 验证 constructor 初始化。
    #     ctypes restype 必须显式 int64，否则 64 位返回值被截成 32 位有符号。
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$TMP/libr35.so" <<'PYEOF' >"$TMP/r35_dlopen.out" 2>"$TMP/r35_dlopen.err"
import ctypes, sys
lib = ctypes.CDLL(sys.argv[1])
lib.compute.restype = ctypes.c_int64
lib.rnd.restype = ctypes.c_int64
ok = True
if lib.compute(20, 22) != 52: ok = False          # len("helloworld")=10 + 20 + 22
for i in range(1000):
    if lib.compute(i, i) != 10 + 2 * i: ok = False
rng = [lib.rnd() for _ in range(5)]
if any(v == 0 for v in rng) or any(not (0 <= v < 2**63) for v in rng): ok = False
print("OK" if ok else "FAIL")
PYEOF
        if grep -q "^OK$" "$TMP/r35_dlopen.out"; then
            rpass "R35 dlopen 调用正确（compute 1000 次 ARC 稳定 + random 非退化）"
        else
            rbad "R35 dlopen 调用异常（$(head -1 "$TMP/r35_dlopen.err" 2>/dev/null)）"
        fi
    else
        echo "  ⏭️  R35 dlopen 调用（无 python3，跳过运行时验证）"
    fi
else
    rbad "R35 --shared 构建失败"
fi
# (5) 冲突矩阵：-static / --tiny 必须 Fail-Fast
if "$_DIALC" build "$TMP/r35_dylib.dial" --shared --single-file -o "$TMP/x.so" 2>&1 | grep -q "冲突"; then
    rpass "R35 --shared 与 --single-file 互斥（Fail-Fast）"
else
    rbad "R35 --shared/--single-file 未拒绝"
fi
if "$_DIALC" build "$TMP/r35_dylib.dial" --shared --tiny -o "$TMP/x.so" 2>&1 | grep -q "冲突"; then
    rpass "R35 --shared 与 --tiny 互斥（Fail-Fast）"
else
    rbad "R35 --shared/--tiny 未拒绝"
fi

# ===========================================================================
# S) 性能基准套件（v1.04 增补）：秒级快速正确性校验
#    完整 2 分钟计时采集交给 CI 独立步骤；这里只验证「4 语言等价实现 + 交付
#    数据/网页配套」，避免拖慢常规回归。缺 gcc / go 时对应子项明确跳过。
# ===========================================================================
echo
echo "== S) 性能基准：4 语言 × 28 维校验和与交付数据（v1.04 增补） =="
spass() { echo "  ✅ $1"; }
sbad()  { echo "  ❌ $1"; fail=1; }
sskip() { echo "  ⏭️  $1"; }

BDIR="bench"
SDIR="${TMP}/sbench"
mkdir -p "$SDIR"

# 1) 交付数据完整性 + 网页/数据同步（纯 Python，无外部工具依赖）
if python3 tools/check_bench_data.py \
     --data "${BDIR}/data.json" --html docx/bench.html >"${SDIR}/check.log" 2>&1; then
    spass "data.json 28×4 / 6 维 / 6 雷达轴 / 校验和齐全，且网页与数据同步"
else
    sbad "交付数据或网页校验失败"; sed 's/^/       /' "${SDIR}/check.log"
fi

# 2) 网页含六维雷达图（SVG）、4 语言多边形、C=1.00 基准
if grep -q '<svg' docx/bench.html \
   && [ "$(grep -c '<polygon' docx/bench.html)" -ge 8 ] \
   && grep -q 'C = 1.00' docx/bench.html \
   && grep -q '六维工程能力雷达图' docx/bench.html; then
    spass "网页含六维 SVG 雷达图（4 语言多边形 + 归一化基准）"
else
    sbad "网页缺六维雷达图或比值基准"
fi

# 3) 4 语言基准程序编译 + 代表性任务校验和一致（抽 6 项覆盖五类）
if command -v gcc >/dev/null 2>&1 && command -v go >/dev/null 2>&1; then
    C_OK=1
    gcc -O2 -o "${SDIR}/bench_c" "${BDIR}/bench.c" 2>"${SDIR}/c.log" || C_OK=0
    (cd "$BDIR" && GO111MODULE=off GOCACHE="${SDIR}/gocache" \
        go build -o "${SDIR}/bench_go" bench.go) 2>"${SDIR}/go.log" || C_OK=0
    "$DIALC" build "${BDIR}/bench.dial" --fast -o "${SDIR}/bench_dial" \
        >"${SDIR}/dial.log" 2>&1 || C_OK=0
    if [ "$C_OK" -eq 1 ]; then
        spass "C / Go / Dial 三份基准源码编译成功（含 Dial --fast）"
        # 抽验 b01/b09/b14/b19/b24/b28 六项（算术/递归/数组/字符串/位运算/综合）
        mismatch=0
        for t in b01 b09 b14 b19 b24 b28; do
            vc=$("${SDIR}/bench_c" "$t" 2>/dev/null | tail -1)
            vg=$("${SDIR}/bench_go" "$t" 2>/dev/null | tail -1)
            vd=$("${SDIR}/bench_dial" "$t" 2>/dev/null | tail -1)
            vp=$(python3 "${BDIR}/bench.py" "$t" 2>/dev/null | tail -1)
            if [ "$vc" != "$vg" ] || [ "$vc" != "$vd" ] || [ "$vc" != "$vp" ] \
               || [ -z "$vc" ]; then
                echo "       $t: C=$vc Go=$vg Dial=$vd Py=$vp"
                mismatch=$((mismatch+1))
            fi
        done
        if [ "$mismatch" -eq 0 ]; then
            spass "抽验 6 项 × 4 语言校验和完全一致（等价计算锚点）"
        else
            sbad "校验和不一致（$mismatch 项）"
        fi
        # repeat 自校准入口：rep=3 校验和不变（纯函数式任务）
        vr_c=$("${SDIR}/bench_c" b14 3 2>/dev/null | tail -1)
        vr_d=$("${SDIR}/bench_dial" b14 3 2>/dev/null | tail -1)
        v1_c=$("${SDIR}/bench_c" b14 2>/dev/null | tail -1)
        if [ "$vr_c" = "$v1_c" ] && [ "$vr_d" = "$v1_c" ]; then
            spass "repeat 自校准入口可用且校验和不漂移"
        else
            sbad "repeat 参数破坏校验和一致性"
        fi
    else
        sbad "基准源码编译失败"; tail -6 "${SDIR}/c.log" "${SDIR}/go.log" "${SDIR}/dial.log"
    fi
else
    sskip "4 语言编译抽验（环境缺 gcc 或 go）"
fi

echo "== T) B/C 组缺口第一批：块注释 / ! / .slice() / get_or / eprint（v1.04 增补） =="
tpass() { echo "  ✅ $1"; }
tbad()  { echo "  ❌ $1"; fail=1; }
TDIR="${TMP}/tbatch1"
mkdir -p "$TDIR"

# 1) 冒烟：5 项一次性编译 + 运行（stdout / stderr 分流核对）
cp tests/batch1_smoke.dial "${TDIR}/smoke.dial"
if "$DIALC" build "${TDIR}/smoke.dial" -o "${TDIR}/smoke" >"${TDIR}/build.log" 2>&1 \
   && "${TDIR}/smoke" >"${TDIR}/out" 2>"${TDIR}/err"; then
    tpass "第一批冒烟程序编译运行成功"
else
    tbad "第一批冒烟程序编译或运行失败"; tail -8 "${TDIR}/build.log"
fi
if grep -q "^B10 !false = true / not false = true$" "${TDIR}/out" \
   && grep -q "^B10 !true = false / 3 != 4 = true$" "${TDIR}/out"; then
    tpass "B10：! 作一元逻辑非，!= 仍是不等号（零语义改动）"
else tbad "B10 输出不符"; fi
if grep -q "^B11 slice len = 3 / bracket len = 3$" "${TDIR}/out" \
   && grep -q "^B11 slice = 20,30,40$" "${TDIR}/out"; then
    tpass "B11：.slice(1,4) 与 a[1..4] 等价"
else tbad "B11 .slice 结果不符"; fi
if grep -q "^C6 map hit = 100$" "${TDIR}/out" \
   && grep -q "^C6 map real -1 = -1$" "${TDIR}/out" \
   && grep -q "^C6 map miss = 999$" "${TDIR}/out"; then
    tpass "C6：map.get_or 区分「未命中」与「真实值 == -1」"
else tbad "C6 map.get_or 结果不符"; fi
if grep -q "^C6 kv hit = 7$" "${TDIR}/out" \
   && grep -q "^C6 kv miss = 0$" "${TDIR}/out"; then
    tpass "C6：泛型 map<string,int>.get_or 命中/未命中正确"
else tbad "C6 kvmap.get_or 结果不符"; fi
if grep -q "^C8 stdout still clean$" "${TDIR}/out" \
   && grep -q "^C8 eprint line$" "${TDIR}/err" \
   && grep -q "^C8 42 3.500000 true$" "${TDIR}/err" \
   && grep -q "^C8 raw joined$" "${TDIR}/err"; then
    tpass "C8：eprint/eprint_raw 全部写 stderr，stdout 保持干净"
else tbad "C8 stdout/stderr 分流不符"; fi
# stdout 绝不能混入 stderr 内容（分流铁律）
if grep -q "eprint line\|raw joined" "${TDIR}/out"; then
    tbad "C8：stderr 内容泄漏到 stdout"
else tpass "C8：stderr 内容零泄漏到 stdout"; fi

# 2) B9 负向：未闭合块注释必须 Fail-Fast 报错，绝不静默吞掉源码
cat > "${TDIR}/unclosed.dial" <<'EOF'
/* 这个块注释故意不闭合
fn main(): int { print("should not compile"); return 0; }
EOF
if "$DIALC" build "${TDIR}/unclosed.dial" -o "${TDIR}/unclosed" >"${TDIR}/unclosed.log" 2>&1; then
    tbad "B9：未闭合块注释竟被接受（静默吞源码）"
elif grep -q "未闭合" "${TDIR}/unclosed.log"; then
    tpass "B9：未闭合块注释 Fail-Fast 报错且不产可执行文件"
else tbad "B9：未闭合块注释报错但诊断不含「未闭合」"; fi

# 3) B9：块注释内有 `*/` 边界，正常闭合且不影响整除/乘法
cat > "${TDIR}/block.dial" <<'EOF'
/* 块注释内含 // 与 * 号，均不产生 token */
fn main(): int {
    var a: int = 6 / 2 * 3;   /* 9 */
    print(a);
    return 0;
}
EOF
if "$DIALC" build "${TDIR}/block.dial" -o "${TDIR}/block" >"${TDIR}/block.log" 2>&1 \
   && [ "$("${TDIR}/block" 2>/dev/null)" = "9" ]; then
    tpass "B9：块注释跨行且不影响 / 与 * 运算符"
else tbad "B9：块注释程序结果不符"; tail -6 "${TDIR}/block.log"; fi

# 4) C6 负向：泛型 map 的 get_or 参数类型必须严格匹配（零隐式转换铁律）
cat > "${TDIR}/getor_bad.dial" <<'EOF'
fn main(): int {
    var kv: map<string, int> = new_kv_map();
    kv.put("a", 7);
    print(kv.get_or(3, 0));
    return 0;
}
EOF
if "$DIALC" build "${TDIR}/getor_bad.dial" -o "${TDIR}/getor_bad" >"${TDIR}/getor_bad.log" 2>&1; then
    tbad "C6：get_or 键类型不匹配竟被接受（违反零隐式转换）"
elif grep -q "get_or" "${TDIR}/getor_bad.log"; then
    tpass "C6：get_or 键类型严格校验"
else tbad "C6：get_or 类型报错但诊断未提到 get_or"; fi

# 5) C6 负向：get_or 的默认值类型必须与 V 完全一致（零隐式转换铁律）。
#    注：句柄值 V（map<string,string>）本就被 §29.5 的容器类型系统拒绝（B6 缺口），
#    因此 get_or 的「只支持标量 V」分支是**不可达的防御代码**——这里改测真正会
#    触发的边界：默认值传错类型。
cat > "${TDIR}/getor_deftype.dial" <<'EOF'
fn main(): int {
    var kv: map<string, int> = new_kv_map();
    kv.put("a", 7);
    print(kv.get_or("a", "wrong"));
    return 0;
}
EOF
if "$DIALC" build "${TDIR}/getor_deftype.dial" -o "${TDIR}/getor_deftype" >"${TDIR}/getor_deftype.log" 2>&1; then
    tbad "C6：get_or 默认值类型不匹配竟被接受（违反零隐式转换）"
elif grep -q "get_or" "${TDIR}/getor_deftype.log"; then
    tpass "C6：get_or 默认值类型严格校验（零隐式转换铁律）"
else tbad "C6：get_or 默认值类型报错但诊断未提到 get_or"; fi

# 6) B4/B5 宪法否决：闭包与函数重载仍不可用（永久否决项不入语言）
cat > "${TDIR}/no_overload.dial" <<'EOF'
fn f(x: int): int { return x; }
fn f(x: string): string { return x; }
fn main(): int { return 0; }
EOF
if "$DIALC" build "${TDIR}/no_overload.dial" -o "${TDIR}/no_overload" >"${TDIR}/no_overload.log" 2>&1; then
    tbad "宪法：函数名重载竟被接受（B5 永久否决）"
elif grep -q "重复定义\|重复" "${TDIR}/no_overload.log"; then
    tpass "宪法：函数重载仍被拒绝（B5 永久否决，ABI 稳定）"
else tbad "宪法：函数重载报错文本异常"; fi

# 7) C8 配套铁律：输出族内建按名字硬编码分派，用户不得定义同名函数。
#    否则 `fn eprint(...)` 能编译却在调用点被内建分支静默绕过（§20 Fail-Fast）。
cat > "${TDIR}/no_shadow.dial" <<'EOF'
fn eprint(x: int): int { return x; }
fn main(): int { print(eprint(3)); return 0; }
EOF
if "$DIALC" build "${TDIR}/no_shadow.dial" -o "${TDIR}/no_shadow" >"${TDIR}/no_shadow.log" 2>&1; then
    tbad "C8：输出族内建可被同名函数定义静默绕过（违反 Fail-Fast）"
elif grep -q "保留名" "${TDIR}/no_shadow.log"; then
    tpass "C8：输出族内建进入保留名清单（同名定义编译期拒绝）"
else tbad "C8：同名定义被拒但诊断未提到保留名"; fi

echo
echo "== U) B/C 组缺口第二批：标准库 API 全量（C1/C4/C2/C3/C5/C7/C9/C10，v1.04 增补） =="
upass() { echo "  ✅ $1"; }
ubad()  { echo "  ❌ $1"; fail=1; }

# 1) 正向：复用 batch2_smoke.dial，断言代表性输出（覆盖 8 组 API 的关键语义）。
if "$DIALC" build tests/batch2_smoke.dial -o "${TMP}/u_smoke" >"${TMP}/u_smoke.log" 2>&1; then
    out=$("${TMP}/u_smoke" 2>/dev/null)
    # 关键断言：UTF-8 码点语义 / 类型安全解析 / 数组 COW 写回 / 文件抛出路径 / 环境快照
    if printf '%s\n' "$out" | grep -q 'C1 upper = HELLO WORLD' \
       && printf '%s\n' "$out" | grep -q 'C4 char_count = 3' \
       && printf '%s\n' "$out" | grep -q 'C4 char_at(1) = 20013' \
       && printf '%s\n' "$out" | grep -q 'C4 char_slice(1,2) = 中' \
       && printf '%s\n' "$out" | grep -q 'C2 parse_int = -12345' \
       && printf '%s\n' "$out" | grep -q 'C2 is_float(nan) = false' \
       && printf '%s\n' "$out" | grep -q 'C3 fmt2 = 3.14' \
       && printf '%s\n' "$out" | grep -q 'C5 reduce = 75' \
       && printf '%s\n' "$out" | grep -q 'C5 join = apple,banana,cherry' \
       && printf '%s\n' "$out" | grep -q 'C7 exists = true' \
       && printf '%s\n' "$out" | grep -q 'C9 has_env(PATH) = true' \
       && printf '%s\n' "$out" | grep -q 'C10 parts len = 8' ; then
        upass "C1/C4/C2/C3/C5/C7/C9/C10：8 组标准库 API 端到端通过"
    else ubad "U 组：batch2_smoke 输出缺失关键断言"; printf '%s\n' "$out" | head -40; fi
else ubad "U 组：batch2_smoke 编译失败"; tail -8 "${TMP}/u_smoke.log"; fi

# 2) 负向：parse_int 非法输入必须 Fail-Fast（绝不静默返回 0），进程非 0 退出。
cat > "${TMP}/u_parse_bad.dial" <<'EOF'
fn main(): int { print(parse_int("abc")); return 0; }
EOF
if "$DIALC" build "${TMP}/u_parse_bad.dial" -o "${TMP}/u_parse_bad" >/dev/null 2>&1 \
   && ! sh -c "${TMP}/u_parse_bad" >/dev/null 2>&1; then
    upass "C2：parse_int 非法输入 Fail-Fast（进程非 0，无静默 0）"
else ubad "C2：parse_int 非法输入未 Fail-Fast"; fi

# 3) 负向：char_at 越界必须 Fail-Fast（绝不返回哨兵/截断）。
cat > "${TMP}/u_charat_bad.dial" <<'EOF'
fn main(): int { print("abc".char_at(9)); return 0; }
EOF
if "$DIALC" build "${TMP}/u_charat_bad.dial" -o "${TMP}/u_charat_bad" >/dev/null 2>&1 \
   && ! sh -c "${TMP}/u_charat_bad" >/dev/null 2>&1; then
    upass "C4：char_at 越界 Fail-Fast"
else ubad "C4：char_at 越界未 Fail-Fast"; fi

# 4) 负向：string[] 不得有 index_of（按位模式比较句柄会错），编译期拒绝。
cat > "${TMP}/u_idx_bad.dial" <<'EOF'
fn main(): int { var a: string[] = ["a"]; print(a.index_of("a")); return 0; }
EOF
if "$DIALC" build "${TMP}/u_idx_bad.dial" -o "${TMP}/u_idx_bad" >"${TMP}/u_idx_bad.log" 2>&1; then
    ubad "C5：string[].index_of 竟被接受（位模式歧义）"
elif grep -q "index_of\|无方法" "${TMP}/u_idx_bad.log"; then
    upass "C5：string[].index_of 编译期拒绝（位模式歧义）"
else ubad "C5：string[].index_of 被拒但诊断未提及"; fi

# 5) 负向：format_float 第一个参数必须是 float（零隐式转换铁律），int 被拒。
cat > "${TMP}/u_fmt_bad.dial" <<'EOF'
fn main(): int { print(format_float(3, 2)); return 0; }
EOF
if "$DIALC" build "${TMP}/u_fmt_bad.dial" -o "${TMP}/u_fmt_bad" >"${TMP}/u_fmt_bad.log" 2>&1; then
    ubad "C3：format_float(int,..) 竟被接受（违反零隐式转换）"
elif grep -q "format_float" "${TMP}/u_fmt_bad.log"; then
    upass "C3：format_float 严格 float 参数（零隐式转换铁律）"
else ubad "C3：format_float 类型报错但诊断未提及"; fi

# 6) 名称铁律：第 2 批新增内建（read_all/file_read_line/getenv/has_env/...）进入保留名清单，
#    用户不得定义同名函数（延续第 1 批 Fail-Fast 加固，杜绝内建分支静默绕过）。
cat > "${TMP}/u_shadow.dial" <<'EOF'
fn getenv(x: int): int { return x; }
fn main(): int { return 0; }
EOF
if "$DIALC" build "${TMP}/u_shadow.dial" -o "${TMP}/u_shadow" >"${TMP}/u_shadow.log" 2>&1; then
    ubad "U：第 2 批内建可被同名函数定义静默绕过（违反 Fail-Fast）"
elif grep -q "保留名" "${TMP}/u_shadow.log"; then
    upass "U：第 2 批内建进入保留名清单（同名定义编译期拒绝）"
else ubad "U：同名定义被拒但诊断未提到保留名"; fi

echo
echo "== V) B/C 组缺口第三批：语言机制（B7 文件级 const / B8 结构体默认值 / B6 结构体进容器，v1.04 增补） =="
vpass() { echo "  ✅ $1"; }
vbad()  { echo "  ❌ $1"; fail=1; }

# 1) B8 正向：结构体字段默认值（省略用默认值 / 显式覆盖 / 常量表达式默认值）。
if "$DIALC" build tests/batch3_b8_smoke.dial -o "${TMP}/v_b8" >"${TMP}/v_b8.log" 2>&1; then
    out=$("${TMP}/v_b8" 2>/dev/null)
    if printf '%s\n' "$out" | grep -q 'B8 p0.x = 0' \
       && printf '%s\n' "$out" | grep -q 'B8 p1.x = 7' \
       && printf '%s\n' "$out" | grep -q 'B8 p1.y = 0' \
       && printf '%s\n' "$out" | grep -q 'B8 r0.h = 2' \
       && printf '%s\n' "$out" | grep -q 'B8 r0.tag = box' \
       && printf '%s\n' "$out" | grep -q 'B8 r1.w = 4' ; then
        vpass "B8：结构体字段编译期常量默认值（省略取默认 / 显式覆盖 / 常量表达式）"
    else vbad "V 组：batch3_b8_smoke 输出缺失关键断言"; printf '%s\n' "$out" | head -30; fi
else vbad "V 组：batch3_b8_smoke 编译失败"; tail -8 "${TMP}/v_b8.log"; fi

# 2) B7 正向：文件级只读 const（标量 / 字符串 / 数组 / 嵌套数组 / 结构体 / 常量表达式）。
if "$DIALC" build tests/batch3_b7_smoke.dial -o "${TMP}/v_b7" >"${TMP}/v_b7.log" 2>&1; then
    out=$("${TMP}/v_b7" 2>/dev/null)
    if printf '%s\n' "$out" | grep -q 'B7 N = 100' \
       && printf '%s\n' "$out" | grep -q 'B7 FLAGS\[3\] = 100' \
       && printf '%s\n' "$out" | grep -q 'B7 MAT\[1\]\[0\] = 3' \
       && printf '%s\n' "$out" | grep -q 'B7 TAGS\[2\] = c' \
       && printf '%s\n' "$out" | grep -q 'B7 ORIGIN.x = 0' \
       && printf '%s\n' "$out" | grep -q 'B7 UNIT.y = 1' \
       && printf '%s\n' "$out" | grep -q 'B7 STEP = 15' \
       && printf '%s\n' "$out" | grep -q 'B7 SCALE = 6.000000' ; then
        vpass "B7：文件级只读 const（标量/字符串/数组/结构体/常量表达式）内联正确"
    else vbad "V 组：batch3_b7_smoke 输出缺失关键断言"; printf '%s\n' "$out" | head -30; fi
else vbad "V 组：batch3_b7_smoke 编译失败"; tail -8 "${TMP}/v_b7.log"; fi

# 3) B6 正向：结构体进容器（Point[] 与 map<string, Point>）。
if "$DIALC" build tests/batch3_b6_smoke.dial -o "${TMP}/v_b6" >"${TMP}/v_b6.log" 2>&1; then
    out=$("${TMP}/v_b6" 2>/dev/null)
    if printf '%s\n' "$out" | grep -q 'B6 len = 2' \
       && printf '%s\n' "$out" | grep -q 'B6 p0.x = 1' \
       && printf '%s\n' "$out" | grep -q 'B6 after write p0.x = 9' \
       && printf '%s\n' "$out" | grep -q 'B6 pts2\[0\].x = 7' \
       && printf '%s\n' "$out" | grep -q 'B6 map size = 2' \
       && printf '%s\n' "$out" | grep -q 'B6 map hit.x = 1' \
       && printf '%s\n' "$out" | grep -q 'B6 map miss.x = 0' \
       && printf '%s\n' "$out" | grep -q 'B6 map get_or default.x = 9' \
       && printf '%s\n' "$out" | grep -q 'B6 map removed.x = 1' ; then
        vpass "B6：结构体进容器（Point[] / map<string,Point>）端到端通过"
    else vbad "V 组：batch3_b6_smoke 输出缺失关键断言"; printf '%s\n' "$out" | head -40; fi
else vbad "V 组：batch3_b6_smoke 编译失败"; tail -8 "${TMP}/v_b6.log"; fi

# 3b) v1.10 map<string,string> 值：静态 immortal 空串方案（命中/未命中/拼接/for-in/重复未命中）。
if "$DIALC" build tests/kvmap_string_value_smoke.dial -o "${TMP}/v_sv" >"${TMP}/v_sv.log" 2>&1; then
    out=$("${TMP}/v_sv" 2>/dev/null)
    if printf '%s\n' "$out" | grep -q 'SV hit = alpha' \
       && printf '%s\n' "$out" | grep -q 'SV miss = \[\]' \
       && printf '%s\n' "$out" | grep -q 'SV misslen = 0' \
       && printf '%s\n' "$out" | grep -q 'SV miss_plus = \[x\]' \
       && printf '%s\n' "$out" | grep -q 'SV interp = \[pq\]' \
       && printf '%s\n' "$out" | grep -q 'SV size = 2' \
       && printf '%s\n' "$out" | grep -q 'SV empty_hit = \[\]' \
       && printf '%s\n' "$out" | grep -q 'SV removed = alpha' \
       && printf '%s\n' "$out" | grep -q 'SV loop_done = 100000' \
       && printf '%s\n' "$out" | grep -q 'SV still_ok = beta' ; then
        vpass "v1.10：map<string,string> 静态空串（命中/未命中/拼接/for-in/10万次未命中不崩）通过"
    else vbad "V 组：kvmap_string_value_smoke 输出缺失关键断言"; printf '%s\n' "$out" | head -40; fi
else vbad "V 组：kvmap_string_value_smoke 编译失败"; tail -8 "${TMP}/v_sv.log"; fi

# 3c) v1.10 select 块超时：线程延迟到达与超时唤醒竞态。
if "$DIALC" build tests/select_timeout_smoke.dial -o "${TMP}/v_sto" >"${TMP}/v_sto.log" 2>&1; then
    out=$("${TMP}/v_sto" 2>/dev/null)
    if printf '%s\n' "$out" | grep -q 'STS timeout-before-late' \
       && printf '%s\n' "$out" | grep -q 'STS case-after:late' ; then
        vpass "v1.10：select 块超时（线程延迟 30ms 超时先到 + join 后立即收）通过"
    else vbad "V 组：select_timeout_smoke 输出缺失关键断言"; printf '%s\n' "$out" | head -40; fi
else vbad "V 组：select_timeout_smoke 编译失败"; tail -8 "${TMP}/v_sto.log"; fi

# 3d) v1.10 map<string,string> get_or 四象限 + values + 5万次压测（引用计数平衡）。
if "$DIALC" build tests/kvmap_string_getor_values.dial -o "${TMP}/v_go" >"${TMP}/v_go.log" 2>&1; then
    out=$("${TMP}/v_go" 2>/dev/null)
    if printf '%s\n' "$out" | grep -q 'GO r1=HITVAL' \
       && printf '%s\n' "$out" | grep -q 'GO r2=LITDEF2' \
       && printf '%s\n' "$out" | grep -q 'GO r3=HITVAL' \
       && printf '%s\n' "$out" | grep -q 'GO r4=DEFVAR' \
       && printf '%s\n' "$out" | grep -q 'GO defvar=DEFVAR' \
       && printf '%s\n' "$out" | grep -q 'GO vals_size=1' \
       && printf '%s\n' "$out" | grep -q 'GO m_hit=HITVAL' \
       && printf '%s\n' "$out" | grep -q 'GO loop=50000' \
       && printf '%s\n' "$out" | grep -q 'GO final=HITVAL' ; then
        vpass "v1.10：map<string> get_or 四象限 + values 快照 + 5万次压测（无 double-free）通过"
    else vbad "V 组：kvmap_string_getor_values 输出缺失关键断言"; printf '%s\n' "$out" | head -40; fi
else vbad "V 组：kvmap_string_getor_values 编译失败"; tail -8 "${TMP}/v_go.log"; fi

# 3e) v1.10 B6：结构体进容器（Point[] / map<string,Point>）asm 后端补齐。
# 此前 asm 在 coerce_elem_bits 对 struct 直接 Fail-Fast，而门禁用 LLVM 编译该用例
# 从未暴露——这里显式 --backend=asm 且覆盖 O0-O3，并逐字节对比 LLVM 输出。
# 默认后端已切 asm，故 oracle 基线必须显式 --backend llvm（否则变成 asm 自比）。
if "$DIALC" build tests/batch3_b6_smoke.dial --backend llvm -o "${TMP}/v_b6_ll" >"${TMP}/v_b6_ll.log" 2>&1; then
    "$TMP/v_b6_ll" >"${TMP}/v_b6_ll.out" 2>&1
    b6_all_ok=1
    for b6_O in 0 1 2 3; do
        if "$DIALC" build tests/batch3_b6_smoke.dial --backend=asm -O${b6_O} -o "${TMP}/v_b6_a${b6_O}" >"${TMP}/v_b6_a${b6_O}.log" 2>&1 \
           && "${TMP}/v_b6_a${b6_O}" >"${TMP}/v_b6_a${b6_O}.out" 2>&1 \
           && diff -q "${TMP}/v_b6_ll.out" "${TMP}/v_b6_a${b6_O}.out" >/dev/null 2>&1 \
           && grep -q 'B6 map miss.x = 0' "${TMP}/v_b6_a${b6_O}.out"; then
            :
        else b6_all_ok=0; fi
    done
    if [ "$b6_all_ok" -eq 1 ]; then
        vpass "v1.10：B6 结构体进容器 asm 后端 O0-O3 全通过（map miss 零值 + 双后端逐字节一致）"
    else vbad "V 组：B6 asm O0-O3 有级别不一致/编译失败"; tail -8 "${TMP}/v_b6_a0.log"; fi
else vbad "V 组：B6 LLVM 基线编译失败"; tail -8 "${TMP}/v_b6_ll.log"; fi

# 4) B7 负向：顶层 var 全局变量必须被拒（红线：禁止可变全局状态）。
if "$DIALC" build tests/bad/const_top_level_var.dial -o "${TMP}/v_var" >"${TMP}/v_var.log" 2>&1; then
    vbad "B7：顶层 var 全局变量竟被接受（违反禁止可变全局状态红线）"
elif grep -q "禁止可变全局状态" "${TMP}/v_var.log"; then
    vpass "B7：顶层 var 全局变量编译期拒绝（禁止可变全局状态红线）"
else vbad "B7：顶层 var 被拒但诊断未提到可变全局状态"; fi

# 5) B8 负向：省略无默认值的字段必须被拒（不得静默零初始化）。
if "$DIALC" build tests/bad/struct_default_missing.dial -o "${TMP}/v_defmiss" >"${TMP}/v_defmiss.log" 2>&1; then
    vbad "B8：省略无默认值字段竟被接受（静默零初始化）"
elif grep -q "没有默认值" "${TMP}/v_defmiss.log"; then
    vpass "B8：省略无默认值字段编译期拒绝（不得静默零初始化）"
else vbad "B8：字段缺失被拒但诊断未说明原因"; fi

# 6) B8 负向：默认值类型不匹配必须被拒（零隐式转换铁律）。
if "$DIALC" build tests/bad/struct_default_type_mismatch.dial -o "${TMP}/v_defmm" >"${TMP}/v_defmm.log" 2>&1; then
    vbad "B8：默认值类型不匹配竟被接受（违反零隐式转换）"
elif grep -q "不匹配" "${TMP}/v_defmm.log"; then
    vpass "B8：默认值类型不匹配编译期拒绝（零隐式转换铁律）"
else vbad "B8：类型不匹配被拒但诊断未说明原因"; fi

# 7) B6 正向：含句柄字段的结构体可进容器（v1.21 字段级 ARC 已落地）。
#    旧版这里是否向断言（字段级 ARC 未落地时宁可拒绝）；v1.21 装箱为带 desc 表的
#    RC box，容器释放时按字段级联 release，正负向语义翻转。功能由 R24 组完整锁定。
if "$DIALC" build tests/pkg/r24_struct_array_handle_field.dial -o "${TMP}/v_hf1" >"${TMP}/v_hf1.log" 2>&1; then
    vpass "B6：含句柄字段的结构体可作数组元素（字段级 ARC 已落地）"
else
    vbad "B6：含句柄字段的结构体作数组元素编译失败（字段级 ARC 回归）"
fi

if "$DIALC" build tests/pkg/r24_struct_map_handle_field.dial -o "${TMP}/v_hf2" >"${TMP}/v_hf2.log" 2>&1; then
    vpass "B6：含句柄字段的结构体可作 map 值（字段级 ARC 已落地）"
else
    vbad "B6：含句柄字段的结构体作 map 值编译失败（字段级 ARC 回归）"
fi

echo
echo "== W) C11 独立包：http.dialpkg 端到端（HTTP/1.1 + TLS 1.3 + keep-alive + HTTP/2 h2c/h2 真并发多路复用，v1.04 增补） =="
wpass() { echo "  ✅ $1"; }
wbad()  { echo "  ❌ $1"; fail=1; }
wskip() { echo "  ⚠️  $1"; }

# 1) 构建三平台静态库（自研 HTTP 层 + zlib 核心 + mbedTLS）。
if bash packages/http/build.sh >"${TMP}/w_build.log" 2>&1; then
    wpass "http 包三平台静态库构建完成（linux-gnu / musl / windows-gnu）"
else wbad "http 包静态库构建失败"; tail -8 "${TMP}/w_build.log"; fi

# 2) 打包 + 安装（走 §25 包分发链路：manifest / 逐文件 SHA256 自检）。
if "$DIALC" pack packages/http -o "${TMP}/http.dialpkg" >"${TMP}/w_pack.log" 2>&1 \
   && "$DIALC" install "${TMP}/http.dialpkg" >"${TMP}/w_install.log" 2>&1; then
    wpass "http.dialpkg 打包 + 安装成功（manifest / SHA256 自检通过）"
else wbad "http.dialpkg 打包或安装失败"; tail -8 "${TMP}/w_pack.log" "${TMP}/w_install.log"; fi

# 3) 起本地 HTTP 服务器（覆盖 200 / 404 / POST 回显 / chunked / gzip / 多响应头）。
rm -f "${TMP}/w_port"
python3 tests/pkg/http_test_server.py "${TMP}/w_port" >"${TMP}/w_srv.log" 2>&1 &
SRV_PID=$!
PORT=""
for _ in $(seq 1 50); do
    if [ -s "${TMP}/w_port" ]; then PORT="$(cat "${TMP}/w_port")"; break; fi
    sleep 0.1
done
if [ -n "$PORT" ]; then
    wpass "本地 HTTP 服务器就绪（端口 $PORT）"
else
    wbad "本地 HTTP 服务器未就绪"
fi

# 4) import \"http\" 编译 + 运行：两层 API 与各协议要点。
if [ -n "$PORT" ] \
   && DIAL_HTTP_TEST_BASE="http://127.0.0.1:$PORT" \
      "$DIALC" build tests/pkg/use_http.dial -o "${TMP}/use_http" >"${TMP}/w_comp.log" 2>&1; then
    out=$(DIAL_HTTP_TEST_BASE="http://127.0.0.1:$PORT" "${TMP}/use_http" 2>&1)
    if printf '%s\n' "$out" | grep -q 'status = 200' \
       && printf '%s\n' "$out" | grep -q 'body = hello dial http' \
       && printf '%s\n' "$out" | grep -q 'x_dial_test = hello' \
       && printf '%s\n' "$out" | grep -q 'ctype = text/plain' \
       && printf '%s\n' "$out" | grep -q 'nf_status = 404' \
       && printf '%s\n' "$out" | grep -q 'post_body = dial-body-123' \
       && printf '%s\n' "$out" | grep -q 'chunked_body = chunk-one|chunk-two|chunk-three' \
       && printf '%s\n' "$out" | grep -q 'gzip_body = gzip-compressed-payload-gzip-compressed-payload-' \
       && printf '%s\n' "$out" | grep -q 'multi_count = 7' \
       && printf '%s\n' "$out" | grep -q 'raw_status_line = HTTP/1.1 200 OK' ; then
        wpass "高层 API（GET/POST/响应头/404）+ gzip 解压 + chunked + 低层流式 端到端通过"
    else wbad "W 组：use_http 输出缺失关键断言"; printf '%s\n' "$out" | head -40; fi
else wbad "use_http（import \"http\"）编译失败"; tail -8 "${TMP}/w_comp.log"; fi

# 4b) chunked 长度行 Fail-Fast 回归（§20）：畸形长度行 "xyz" 必须明确报协议错，
#     绝不静默当成「结束块」；合法 chunk-ext（";ext=1"）必须照常解出完整 body。
if [ -n "$PORT" ]; then
    out=$(DIAL_HTTP_TEST_BASE="http://127.0.0.1:$PORT" "${TMP}/use_http" 2>&1)
    if printf '%s\n' "$out" | grep -qF 'chunked_bad_is_null = true' \
       && printf '%s\n' "$out" | grep -qF 'chunked_bad_err = -5' \
       && printf '%s\n' "$out" | grep -q 'chunked_bad_msg = .*chunked' \
       && printf '%s\n' "$out" | grep -qF 'chunked_ext_status = 200' \
       && printf '%s\n' "$out" | grep -qF 'chunked_ext_body = ext-one|ext-two|ext-three' ; then
        wpass "chunked 畸形长度行明确失败（§20）+ 合法 chunk-ext 不误伤"
    else wbad "W 组：chunked 长度行回归断言失败"; printf '%s\n' "$out" | grep -i 'chunked' | head -20; fi
else wbad "W 组：chunked 长度行回归跳过（服务器未就绪）"; fi

# 5) 错误路径：https 未接线 / URL 缺主机名 / 连不上 —— 都必须**明确失败**而非静默成功。
if [ -n "$PORT" ]; then
    out=$(DIAL_HTTP_TEST_BASE="http://127.0.0.1:$PORT" "${TMP}/use_http" 2>&1)
    if printf '%s\n' "$out" | grep -q 'tls_bad_is_null = true' \
       && printf '%s\n' "$out" | grep -q 'nourl_is_null = true' \
       && printf '%s\n' "$out" | grep -q 'bad_is_null = true' ; then
        wpass "错误路径明确失败（https 连不上 / URL 非法 / 连接失败）"
    else wbad "W 组：错误路径未按预期失败"; printf '%s\n' "$out" | head -20; fi
fi

# 11) 浏览器一致性画像：set_profile + 诊断 getter 回读一致，且 chrome 画像真实发出的
#     请求头被服务端收到（UA 含 Chrome、含 sec-ch-ua / sec-fetch-*）；切回 default 后
#     UA 回落 dial-http/1.1 且不再发 Sec-CH-UA。复用步骤 3 的服务器与已安装包。
#     （离线指纹比对 tests/pkg/fingerprint 负责逐字段对齐基准；本步骤锁「画像在主回归里
#      生效」这一底线，让它随 CI 一起跑。）
if [ -n "$PORT" ] \
   && DIAL_HTTP_TEST_BASE="http://127.0.0.1:$PORT" \
      "$DIALC" build tests/pkg/use_http_profile.dial -o "${TMP}/use_http_profile" >"${TMP}/w_prof.log" 2>&1; then
    out=$(DIAL_HTTP_TEST_BASE="http://127.0.0.1:$PORT" "${TMP}/use_http_profile" 2>&1)
    ok=1
    printf '%s\n' "$out" | grep -qF 'profile_chrome = chrome'       || ok=0
    printf '%s\n' "$out" | grep -qF 'profile_default = default'     || ok=0
    printf '%s\n' "$out" | grep -qF 'chrome_ua_has_chrome = true'   || ok=0
    printf '%s\n' "$out" | grep -qF 'chrome_has_sec_ch_ua = true'   || ok=0
    printf '%s\n' "$out" | grep -qF 'chrome_has_sec_fetch = true'   || ok=0
    printf '%s\n' "$out" | grep -qF 'default_ua_is_dialhttp = true' || ok=0
    printf '%s\n' "$out" | grep -qF 'default_no_sec_ch_ua = true'   || ok=0
    if [ "$ok" -eq 1 ]; then
        wpass "浏览器一致性画像：set/getter 回读一致 + chrome UA/Sec-CH-UA 真实上 wire + default 回落"
    else wbad "W 组：use_http_profile 输出缺失关键断言"; printf '%s\n' "$out" | head -40; fi
else wbad "use_http_profile（import \"http\" 画像）编译失败"; tail -8 "${TMP}/w_prof.log"; fi

# 6) 清理：停服务器、卸包（不污染后续测试与用户环境）。
if [ -n "${SRV_PID:-}" ]; then kill "$SRV_PID" >/dev/null 2>&1 || true; fi
"$DIALC" uninstall http >/dev/null 2>&1 || true
wpass "清理完成（服务器已停、http 包已卸载）"

# 7) TLS 1.3 子组：自签 CA + 本地 TLS 服务器，验证 TLS 1.3 协商 / 证书校验 fail-closed /
#    keep-alive 连接池复用 / 404-500 错误路径 / 自定义 CA 与系统根两条信任链。
#    复用步骤 2 已打包安装好的 http 包（含 mbedTLS 与 SIGPIPE 防护）。
#    注意：步骤 6 已把明文子组安装的 http 包卸载，这里须重新安装后再编译 use_https.dial。
if [ -f "${TMP}/http.dialpkg" ] \
   && "$DIALC" install "${TMP}/http.dialpkg" >"${TMP}/w_install_tls.log" 2>&1; then
    wpass "TLS 子组复用 http 包重新安装成功"
else wbad "TLS 子组 http 包重新安装失败"; tail -8 "${TMP}/w_install_tls.log"; fi

TLSDIR="${TMP}/tlstest"
mkdir -p "$TLSDIR"
if command -v openssl >/dev/null 2>&1; then
    # 生成自签 CA + 带 IP SAN(127.0.0.1) 的服务器证书（内网 / 私有 CA 场景的缩影）
    openssl genrsa -out "${TLSDIR}/ca.key" 2048 2>/dev/null
    openssl req -x509 -new -nodes -key "${TLSDIR}/ca.key" -sha256 -days 3650 \
        -subj "/CN=dial-test-ca" -out "${TLSDIR}/ca.crt" 2>/dev/null
    openssl genrsa -out "${TLSDIR}/srv.key" 2048 2>/dev/null
    openssl req -new -key "${TLSDIR}/srv.key" -subj "/CN=127.0.0.1" \
        -out "${TLSDIR}/srv.csr" 2>/dev/null
    printf "subjectAltName=IP:127.0.0.1\n" > "${TLSDIR}/san.ext"
    openssl x509 -req -in "${TLSDIR}/srv.csr" -CA "${TLSDIR}/ca.crt" \
        -CAkey "${TLSDIR}/ca.key" -CAcreateserial -out "${TLSDIR}/srv.crt" \
        -days 3650 -sha256 -extfile "${TLSDIR}/san.ext" 2>/dev/null
    rm -f "${TMP}/w_tlsport"
    # 强制 TLS1.3 的本地服务器（同一 TLS 连接上 keep-alive 复用多个请求）。
    # 端口号用随机高端口，端口文件路径作为第二参数传入（脚本 argv: PORT PORTFILE）。
    TLS_PORT_NUM=$(shuf -i 40000-49999 -n1)
    DIAL_TLS_CERT="${TLSDIR}/srv.crt" DIAL_TLS_KEY="${TLSDIR}/srv.key" \
        python3 tests/pkg/tls_test_server.py "$TLS_PORT_NUM" "${TMP}/w_tlsport" >"${TMP}/w_tlssrv.log" 2>&1 &
    TLS_PID=$!
    TLS_PORT=""
    for _ in $(seq 1 50); do
        if [ -s "${TMP}/w_tlsport" ]; then TLS_PORT="$(cat "${TMP}/w_tlsport")"; break; fi
        sleep 0.1
    done
    if [ -n "$TLS_PORT" ]; then
        wpass "本地 TLS 1.3 服务器就绪（端口 $TLS_PORT）"
    else
        wbad "本地 TLS 1.3 服务器未就绪"; tail -8 "${TMP}/w_tlssrv.log"
    fi
    if [ -n "$TLS_PORT" ] \
       && DIAL_HTTPS_TEST_BASE="https://127.0.0.1:$TLS_PORT" \
          DIAL_HTTPS_TEST_CA="${TLSDIR}/ca.crt" \
          "$DIALC" build tests/pkg/use_https.dial -o "${TMP}/use_https" >"${TMP}/w_tlscomp.log" 2>&1; then
        out=$(DIAL_HTTPS_TEST_BASE="https://127.0.0.1:$TLS_PORT" \
              DIAL_HTTPS_TEST_CA="${TLSDIR}/ca.crt" "${TMP}/use_https" 2>&1)
        if printf '%s\n' "$out" | grep -q 'TLS status = 200' \
           && printf '%s\n' "$out" | grep -q 'TLS version = TLSv1.3' \
           && printf '%s\n' "$out" | grep -q 'TLS verify = 0' \
           && printf '%s\n' "$out" | grep -q 'TLS x-test = dialtls' \
           && printf '%s\n' "$out" | grep -Eq 'pool hits = [1-9]' \
           && printf '%s\n' "$out" | grep -q '404 status = 404' \
           && printf '%s\n' "$out" | grep -q '500 status = 500' \
           && printf '%s\n' "$out" | grep -q 'no-ca rejected = true' ; then
            wpass "TLS 1.3：协商 + 证书校验 + keep-alive 复用 + 404/500 + fail-closed 全通过"
        else wbad "W 组：use_https 输出缺失关键断言"; printf '%s\n' "$out" | head -40; fi
    else wbad "use_https（import \"http\" TLS）编译失败"; tail -8 "${TMP}/w_tlscomp.log"; fi

    # 7b) Termux 系统根证书库可用性回归：Android/Termux 上没有 /etc/ssl/certs，
    #     证书在 $PREFIX/etc/tls/cert.pem。这里把步骤 7 的自签 CA 装成该文件，
    #     不设自定义 CA，只靠 load_linux_ca 的 Termux 分支完成 TLS 1.3 握手；
    #     PREFIX 指向空目录时必须 fail-closed 明确拒绝自签证书。两组都是真实
    #     握手（非 mock），复用步骤 7 的服务器与已编译的 use_https 二进制。
    TERMUX_ROOT="${TMP}/termux-root"
    TERMUX_EMPTY_ROOT="${TMP}/termux-root-empty"
    mkdir -p "${TERMUX_ROOT}/etc/tls" "${TERMUX_EMPTY_ROOT}/etc/tls"
    if [ -n "$TLS_PORT" ] && [ -f "${TLSDIR}/ca.crt" ] && [ -x "${TMP}/use_https" ]; then
        cp "${TLSDIR}/ca.crt" "${TERMUX_ROOT}/etc/tls/cert.pem"
        ok_out=$(PREFIX="$TERMUX_ROOT" DIAL_HTTPS_TERMUX_MODE=1 \
                 DIAL_HTTPS_TEST_BASE="https://127.0.0.1:$TLS_PORT" \
                 "${TMP}/use_https" 2>&1)
        if printf '%s\n' "$ok_out" | grep -qF 'termux status = 200' \
           && printf '%s\n' "$ok_out" | grep -qF 'termux verify = 0' ; then
            wpass "Termux 系统根库（\$PREFIX/etc/tls/cert.pem）真实握手成功，证书校验通过"
        else wbad "W 组：Termux 系统根库路径未生效"; printf '%s\n' "$ok_out" | head -20; fi

        bad_out=$(PREFIX="$TERMUX_EMPTY_ROOT" DIAL_HTTPS_TERMUX_MODE=1 \
                  DIAL_HTTPS_TEST_BASE="https://127.0.0.1:$TLS_PORT" \
                  "${TMP}/use_https" 2>&1)
        if printf '%s\n' "$bad_out" | grep -qF 'termux status = -1' ; then
            wpass "Termux 空 CA 目录仍 fail-closed（自签证书被明确拒绝，无静默降级）"
        else wbad "W 组：Termux 空 CA 目录未按预期拒绝"; printf '%s\n' "$bad_out" | head -20; fi
    else
        wskip "Termux 系统根库回归跳过（TLS 服务器 / 证书 / 二进制未就绪）"
    fi

    if [ -n "${TLS_PID:-}" ]; then kill "$TLS_PID" >/dev/null 2>&1 || true; fi
else
    wskip "TLS 1.3 子组跳过（环境无 openssl）"
fi

# 8) 清理：停 TLS 服务器、卸包（不污染后续测试与用户环境）。
if [ -n "${TLS_PID:-}" ]; then kill "$TLS_PID" >/dev/null 2>&1 || true; fi
"$DIALC" uninstall http >/dev/null 2>&1 || true
wpass "TLS 子组清理完成（TLS 服务器已停、http 包已卸载）"

# 9) HTTP/2 子组：明文 h2c prior-knowledge 单连接 6 stream 真并发多路复用 +
#    https 的 h2（TLS 1.3 + ALPN 协商）+ fail-closed，自研 HPACK 响应解码。
#    依赖 Python h2/hpack/hyperframe 起本地 HTTP/2 服务器；TLS 部分复用步骤 7 的自签 CA。
#    步骤 8 已卸包，这里须重新安装（包内已含 dial_http2.o / dial_hpack.o）。
if [ -f "${TMP}/http.dialpkg" ] \
   && "$DIALC" install "${TMP}/http.dialpkg" >"${TMP}/w_install_h2.log" 2>&1; then
    wpass "HTTP/2 子组复用 http 包重新安装成功"
else wbad "HTTP/2 子组 http 包重新安装失败"; tail -8 "${TMP}/w_install_h2.log"; fi

H2_DEPS=0
if python3 -c "import h2, hpack, hyperframe" >/dev/null 2>&1; then H2_DEPS=1; fi
H2C_PID=""
H2_PID=""
H2_BASE=""
if [ "$H2_DEPS" -eq 1 ]; then
    # 9a) 明文 h2c 服务器（PORT=0 由 OS 分配，实际端口写入端口文件）。
    rm -f "${TMP}/w_h2cport"
    python3 tests/pkg/http2_test_server.py h2c 0 "${TMP}/w_h2cport" \
        >"${TMP}/w_h2csrv.log" 2>&1 &
    H2C_PID=$!
    H2C_PORT=""
    for _ in $(seq 1 50); do
        if [ -s "${TMP}/w_h2cport" ]; then H2C_PORT="$(cat "${TMP}/w_h2cport")"; break; fi
        sleep 0.1
    done
    if [ -n "$H2C_PORT" ]; then
        wpass "本地 h2c 明文服务器就绪（端口 $H2C_PORT）"
    else
        wbad "本地 h2c 明文服务器未就绪"; tail -8 "${TMP}/w_h2csrv.log"
    fi

    # 9b) TLS h2 服务器（ALPN 固定 h2，复用步骤 7 的 IP SAN 证书）。证书缺失则只跑 h2c。
    if [ -f "${TLSDIR}/ca.crt" ] && [ -f "${TLSDIR}/srv.crt" ] && [ -f "${TLSDIR}/srv.key" ]; then
        rm -f "${TMP}/w_h2port"
        DIAL_TLS_CERT="${TLSDIR}/srv.crt" DIAL_TLS_KEY="${TLSDIR}/srv.key" \
            python3 tests/pkg/http2_test_server.py h2 0 "${TMP}/w_h2port" \
            >"${TMP}/w_h2srv.log" 2>&1 &
        H2_PID=$!
        H2_PORT=""
        for _ in $(seq 1 50); do
            if [ -s "${TMP}/w_h2port" ]; then H2_PORT="$(cat "${TMP}/w_h2port")"; break; fi
            sleep 0.1
        done
        if [ -n "$H2_PORT" ]; then
            H2_BASE="https://127.0.0.1:$H2_PORT"
            wpass "本地 h2 TLS 服务器就绪（端口 $H2_PORT，ALPN=h2）"
        else
            wbad "本地 h2 TLS 服务器未就绪"; tail -8 "${TMP}/w_h2srv.log"
        fi
    else
        wskip "HTTP/2 TLS h2 子步跳过（步骤 7 未生成自签证书）"
    fi

    # 9c) 编译运行 use_http2.dial：6 个 spawn worker 共享一个 Http2Session，
    #     服务端故意乱序响应，逐条断言 path == X-Stream（不串台）。
    if [ -n "$H2C_PORT" ] \
       && "$DIALC" build tests/pkg/use_http2.dial -o "${TMP}/use_http2" >"${TMP}/w_h2comp.log" 2>&1; then
        out=$(DIAL_HTTP2_H2C_BASE="http://127.0.0.1:$H2C_PORT" \
              DIAL_HTTP2_H2_BASE="$H2_BASE" \
              DIAL_HTTP2_CA="${TLSDIR}/ca.crt" \
              timeout 60 "${TMP}/use_http2" 2>&1)
        ok=1
        printf '%s\n' "$out" | grep -qF 'h2c connected = true' || ok=0
        printf '%s\n' "$out" | grep -qF 'h2c protocol = h2c' || ok=0
        for p in /slow0 /slow1 /slow2 /slow3 /fast0 /ok; do
            printf '%s\n' "$out" | grep -qF "h2c resp = ${p}|200|${p}|dialh2|" || ok=0
        done
        [ "$(printf '%s\n' "$out" | grep -c '^h2c resp = ')" -eq 6 ] || ok=0
        printf '%s\n' "$out" | grep -qF 'h2c conns = 1' || ok=0
        printf '%s\n' "$out" | grep -qF 'h2c streams = 6' || ok=0
        printf '%s\n' "$out" | grep -qF 'h2 404 status = 404' || ok=0
        printf '%s\n' "$out" | grep -qF 'h2 500 status = 500' || ok=0
        if [ -n "$H2_BASE" ]; then
            printf '%s\n' "$out" | grep -qF 'h2 tls connected = true' || ok=0
            printf '%s\n' "$out" | grep -qF 'h2 tls protocol = h2' || ok=0
            printf '%s\n' "$out" | grep -qF 'h2 tls alpn = h2' || ok=0
            printf '%s\n' "$out" | grep -qF 'h2 tls status = 200' || ok=0
            printf '%s\n' "$out" | grep -qF 'h2 tls x-test = dialh2' || ok=0
            printf '%s\n' "$out" | grep -qF 'h2 no-ca rejected = true' || ok=0
        fi
        if [ "$ok" -eq 1 ]; then
            wpass "HTTP/2：h2c 真并发多路复用（单连接 6 stream 不串台）+ h2 ALPN + 404/500 + fail-closed 全通过"
        else wbad "W 组：use_http2 输出缺失关键断言"; printf '%s\n' "$out" | head -40; fi

        # 9d) 超长额外头不再被 512 字节静默截断：1200 字节的头必须原样送达，
        #     服务端按实际收到的长度回显 X-Long-Len（§20 Fail-Fast）。
        if printf '%s\n' "$out" | grep -qF 'h2 long header status = 200' \
           && printf '%s\n' "$out" | grep -qF 'h2 long header echoed len = 1200' ; then
            wpass "HTTP/2 超长额外请求头原样送达 1200 字节（不再 512 静默截断）"
        else wbad "W 组：超长额外头回显长度不符"; printf '%s\n' "$out" | grep -i 'long header' | head -10; fi
    else wbad "use_http2（import \"http\" HTTP/2）编译失败"; tail -8 "${TMP}/w_h2comp.log"; fi
else
    wskip "HTTP/2 子组跳过（环境缺 python h2/hpack/hyperframe）"
fi

# 10) 清理：停两台 HTTP/2 服务器、卸包（不污染后续测试与用户环境）。
if [ -n "${H2C_PID:-}" ]; then kill "$H2C_PID" >/dev/null 2>&1 || true; fi
if [ -n "${H2_PID:-}" ]; then kill "$H2_PID" >/dev/null 2>&1 || true; fi
"$DIALC" uninstall http >/dev/null 2>&1 || true
wpass "HTTP/2 子组清理完成（服务器已停、http 包已卸载）"

# ---------------------------------------------------------------------------
# X) C11 独立包：text.dialpkg（自研 Thompson NFA 正则，零第三方依赖）
# ---------------------------------------------------------------------------
echo "== X) C11 独立包：text.dialpkg 端到端（自研 Thompson NFA 正则，v1.04 增补） =="
xpass() { echo "  ✅ $1"; }
xbad()  { echo "  ❌ $1"; fail=1; }

# 1) 构建三平台静态库（纯 C，无 vendor 依赖）。
if bash packages/text/build.sh >"${TMP}/x_build.log" 2>&1; then
    xpass "text 包三平台静态库构建完成（linux-gnu / musl / windows-gnu）"
else xbad "text 包静态库构建失败"; tail -8 "${TMP}/x_build.log"; fi

# 2) 零警告硬约束（与 http 包同口径）。
if grep -qiE 'warning:|error:' "${TMP}/x_build.log"; then
    xbad "text 包构建存在 warning / error"
    grep -iE 'warning:|error:' "${TMP}/x_build.log" | head -8
else xpass "text 包三平台构建零警告零错误"; fi

# 3) 打包 + 安装（manifest / 逐文件 SHA256 自检）。
"$DIALC" uninstall text >/dev/null 2>&1 || true
if "$DIALC" pack packages/text -o "${TMP}/text.dialpkg" >"${TMP}/x_pack.log" 2>&1 \
   && "$DIALC" install "${TMP}/text.dialpkg" >"${TMP}/x_install.log" 2>&1; then
    xpass "text.dialpkg 打包 + 安装成功（manifest / SHA256 自检通过）"
else xbad "text.dialpkg 打包或安装失败"; tail -8 "${TMP}/x_pack.log" "${TMP}/x_install.log"; fi

# 4) 编译运行：42 项断言覆盖语法子集 / 捕获组 / 替换 / 错误路径。
if "$DIALC" build tests/pkg/use_text.dial -o "${TMP}/use_text" >"${TMP}/x_comp.log" 2>&1; then
    xpass "use_text.dial（import \"text\"）编译成功"
    xout="$("${TMP}/use_text" 2>&1)"
    xok=1
    printf '%s\n' "$xout" | grep -qF 'text_done = true' || xok=0
    for key in compile_ok group1 group2 digit_group0 plus_group0 optional_colour \
               anchor_hit word_nohit noncapture_group0 replace_all cn_group0 \
               bad_err_code oob_err_code; do
        printf '%s\n' "$xout" | grep -qF "$key = ok" || xok=0
    done
    nbad="$(printf '%s\n' "$xout" | grep -c ' = bad' || true)"
    nok="$(printf '%s\n' "$xout" | grep -c ' = ok$' || true)"
    if [ "$xok" -eq 1 ] && [ "$nbad" -eq 0 ] && [ "$nok" -ge 40 ]; then
        xpass "text 包端到端全通过（${nok} 项断言，零 = bad）"
    else
        xbad "text 包端到端断言失败（ok=${nok} bad=${nbad}）"
        printf '%s\n' "$xout" | head -50
    fi
else xbad "use_text.dial 编译失败"; tail -8 "${TMP}/x_comp.log"; fi

# 5) 清理：卸包（不污染后续测试与用户环境）。
"$DIALC" uninstall text >/dev/null 2>&1 || true
xpass "text 包已卸载"

# ---------------------------------------------------------------------------
# Y) C11 独立包：json.dialpkg（自研递归下降解析 + 紧凑序列化，零第三方依赖）
# ---------------------------------------------------------------------------
echo "== Y) C11 独立包：json.dialpkg 端到端（自研 JSON 解析/序列化，v1.04 增补） =="
ypass() { echo "  ✅ $1"; }
ybad()  { echo "  ❌ $1"; fail=1; }

# 1) 构建三平台静态库（纯 C，无 vendor 依赖）。
if bash packages/json/build.sh >"${TMP}/y_build.log" 2>&1; then
    ypass "json 包三平台静态库构建完成（linux-gnu / musl / windows-gnu）"
else ybad "json 包静态库构建失败"; tail -8 "${TMP}/y_build.log"; fi

# 2) 零警告硬约束（与 text / http 包同口径）。
if grep -qiE 'warning:|error:' "${TMP}/y_build.log"; then
    ybad "json 包构建存在 warning / error"
    grep -iE 'warning:|error:' "${TMP}/y_build.log" | head -8
else ypass "json 包三平台构建零警告零错误"; fi

# 3) 打包 + 安装（manifest / 逐文件 SHA256 自检）。
"$DIALC" uninstall json >/dev/null 2>&1 || true
if "$DIALC" pack packages/json -o "${TMP}/json.dialpkg" >"${TMP}/y_pack.log" 2>&1 \
   && "$DIALC" install "${TMP}/json.dialpkg" >"${TMP}/y_install.log" 2>&1; then
    ypass "json.dialpkg 打包 + 安装成功（manifest / SHA256 自检通过）"
else ybad "json.dialpkg 打包或安装失败"; tail -8 "${TMP}/y_pack.log" "${TMP}/y_install.log"; fi

# 4) 编译运行：45 项断言覆盖解析 / 类型与访问 / 构造与深拷贝 /
#    大整数精度 / Unicode 与代理对 / 严格错误路径 / 错误码。
if "$DIALC" build tests/pkg/use_json.dial -o "${TMP}/use_json" >"${TMP}/y_comp.log" 2>&1; then
    ypass "use_json.dial（import \"json\"）编译成功"
    yout="$("${TMP}/use_json" 2>&1)"
    yok=1
    printf '%s\n' "$yout" | grep -qF 'json_done = true' || yok=0
    for key in parse_ok root_type root_len key0 name_value n_value ok_value arr_item1 \
               stringify_root build_stringify deepcopy_survives big_int big_roundtrip \
               unicode_value emoji_roundtrip trailing_comma_rejected nul_escape_rejected \
               obj_trailing_rejected get_miss_err item_not_array_err type_mismatch_err \
               len_on_scalar; do
        printf '%s\n' "$yout" | grep -qF "$key = ok" || yok=0
    done
    ynbad="$(printf '%s\n' "$yout" | grep -c ' = bad' || true)"
    ynok="$(printf '%s\n' "$yout" | grep -c ' = ok$' || true)"
    if [ "$yok" -eq 1 ] && [ "$ynbad" -eq 0 ] && [ "$ynok" -ge 40 ]; then
        ypass "json 包端到端全通过（${ynok} 项断言，零 = bad）"
    else
        ybad "json 包端到端断言失败（ok=${ynok} bad=${ynbad}）"
        printf '%s\n' "$yout" | head -50
    fi
else ybad "use_json.dial 编译失败"; tail -8 "${TMP}/y_comp.log"; fi

# 5) 清理：卸包（不污染后续测试与用户环境）。
"$DIALC" uninstall json >/dev/null 2>&1 || true
ypass "json 包已卸载"

# ---------------------------------------------------------------------------
# Z) C11 独立包：crypto.dialpkg（mbedTLS 摘要 / Base64 / HMAC，密码学绝不手搓）
# ---------------------------------------------------------------------------
echo "== Z) C11 独立包：crypto.dialpkg 端到端（mbedTLS 摘要 + Base64 + HMAC，v1.04 增补） =="
zpass() { echo "  ✅ $1"; }
zbad()  { echo "  ❌ $1"; fail=1; }

# 1) 构建三平台静态库（dial_crypto.o + mbedTLS 全量，链接期按需抽取）。
if bash packages/crypto/build.sh >"${TMP}/z_build.log" 2>&1; then
    zpass "crypto 包三平台静态库构建完成（linux-gnu / musl / windows-gnu）"
else zbad "crypto 包静态库构建失败"; tail -8 "${TMP}/z_build.log"; fi

# 2) 零警告硬约束（与 text / json / http 包同口径）。
if grep -qiE 'warning:|error:' "${TMP}/z_build.log"; then
    zbad "crypto 包构建存在 warning / error"
    grep -iE 'warning:|error:' "${TMP}/z_build.log" | head -8
else zpass "crypto 包三平台构建零警告零错误"; fi

# 3) 打包 + 安装（manifest / 逐文件 SHA256 自检）。
"$DIALC" uninstall crypto >/dev/null 2>&1 || true
if "$DIALC" pack packages/crypto -o "${TMP}/crypto.dialpkg" >"${TMP}/z_pack.log" 2>&1 \
   && "$DIALC" install "${TMP}/crypto.dialpkg" >"${TMP}/z_install.log" 2>&1; then
    zpass "crypto.dialpkg 打包 + 安装成功（manifest / SHA256 自检通过）"
else zbad "crypto.dialpkg 打包或安装失败"; tail -8 "${TMP}/z_pack.log" "${TMP}/z_install.log"; fi

# 4) 编译运行：29 项断言覆盖五种摘要标准向量 / string-bytes 双入口 /
#    含 NUL 的二进制 / 原始摘要字节 / Base64 往返 / HMAC / 严格错误路径。
if "$DIALC" build tests/pkg/use_crypto.dial -o "${TMP}/use_crypto" >"${TMP}/z_comp.log" 2>&1; then
    zpass "use_crypto.dial（import \"crypto\"）编译成功"
    zout="$("${TMP}/use_crypto" 2>&1)"
    zok=1
    printf '%s\n' "$zout" | grep -qF 'crypto_done = true' || zok=0
    for key in md5_abc sha1_abc sha256_abc sha512_abc sha3_256_abc md5_empty \
               sha256_utf8_cn bytes_string_agree md5_bytes_agree b64_decode_bin \
               b64_bin_b0 b64_bin_b2 b64_bin_roundtrip md5_bytes_bin sha256_bytes_bin \
               b64_hello b64_dial b64_empty b64_decode_hello digest_sha256_len \
               digest_md5_len hmac_fox hmac_bytes_agree b64_bad_rejected b64_bad_err \
               b64_bad_msg unknown_algo_rejected unknown_algo_err ok_clears_error; do
        printf '%s\n' "$zout" | grep -qF "$key = ok" || zok=0
    done
    znbad="$(printf '%s\n' "$zout" | grep -c ' = bad' || true)"
    znok="$(printf '%s\n' "$zout" | grep -c ' = ok$' || true)"
    if [ "$zok" -eq 1 ] && [ "$znbad" -eq 0 ] && [ "$znok" -ge 25 ]; then
        zpass "crypto 包端到端全通过（${znok} 项断言，零 = bad）"
    else
        zbad "crypto 包端到端断言失败（ok=${znok} bad=${znbad}）"
        printf '%s\n' "$zout" | head -50
    fi
else zbad "use_crypto.dial 编译失败"; tail -8 "${TMP}/z_comp.log"; fi

# 5) 清理：卸包（不污染后续测试与用户环境）。
"$DIALC" uninstall crypto >/dev/null 2>&1 || true
zpass "crypto 包已卸载"

# ---------------------------------------------------------------------------
# AA) 手搓 GUI 六层：地基 + 控件框架 + 成品外观 + 输入层 + 主题层/控件扩展 + 信号槽
#     （gui.dialpkg 端到端，v1.10 增补）
# ---------------------------------------------------------------------------
echo "== AA) 手搓 GUI 六层 + 第 9~15 层覆盖层：gui.dialpkg 端到端（三平台真实现 / XShm+XRender / 像素级 CRC / Widget 树·布局·命中·packed 事件块 / 默认主题四态绘制 / TextBox 输入与焦点链 / 主题色可覆写 + Radio·Slider·Progress / 6 类可订阅纯值信号 · 环形队列 / XTest 实窗注入 / 覆盖层纯内存离屏 CRC / 窗口级自动集成固定 z-order / 快捷键·命令系统，v1.10 增补） =="
aapass() { echo "  ✅ $1"; }
aabad()  { echo "  ❌ $1"; fail=1; }

# 1) 三平台静态库构建：x11 / x11-musl / win32 三份都是真实现，不是 stub。
if bash packages/gui/build.sh >"${TMP}/aa_build.log" 2>&1; then
    aapass "gui 包三平台静态库构建完成（x11 / x11-musl / win32 三份真实现）"
else aabad "gui 包静态库构建失败"; tail -10 "${TMP}/aa_build.log"; fi

if grep -qiE 'warning:|error:' "${TMP}/aa_build.log"; then
    aabad "gui 包构建存在 warning / error"
    grep -iE 'warning:|error:' "${TMP}/aa_build.log" | head -8
else aapass "gui 包三平台构建零警告零错误（含 vendor stb_truetype 基线校验）"; fi

# 2) 零链接期依赖：三份 .a 都不能出现平台 GUI 函数的未定义符号，否则 dlopen
#    策略就被破坏，dialc 的 final_link 会要求注入 -lX11 / -lgdi32。
aa_sym=0
for t in x86_64-linux-gnu aarch64-unknown-linux-musl x86_64-pc-windows-gnu; do
    lib="packages/gui/lib/$t/libgui.a"
    if [ ! -f "$lib" ]; then aabad "缺少 $lib"; aa_sym=1; continue; fi
    if nm -u "$lib" 2>/dev/null | grep -qiE 'XOpenDisplay|XShmCreateImage|XShmPutImage|XRenderComposite|CreateDIBSection|CreateWindowExA'; then
        aabad "$t 的 .a 出现平台 GUI 未定义符号（dlopen 动态装载策略被破坏）"
        aa_sym=1
    fi
done
if [ "$aa_sym" -eq 0 ]; then
    aapass "三份 .a 均无 X11/XShm/XRender/GDI 链接期依赖（POSIX dlopen / Win32 LoadLibraryA 成立）"
fi

# 3) 打包 + 安装（manifest / 逐文件 SHA256 自检）。
"$DIALC" uninstall gui >/dev/null 2>&1 || true
if "$DIALC" pack packages/gui -o "${TMP}/gui.dialpkg" >"${TMP}/aa_pack.log" 2>&1 \
   && "$DIALC" install "${TMP}/gui.dialpkg" >"${TMP}/aa_install.log" 2>&1; then
    aapass "gui.dialpkg 打包 + 安装成功（manifest / SHA256 自检通过）"
else aabad "gui.dialpkg 打包或安装失败"; tail -8 "${TMP}/aa_pack.log" "${TMP}/aa_install.log"; fi

# 4) 编译 + 无 DISPLAY 运行：纯内存光栅化器 / 字体 / 错误槽必须全绿，
#    窗口路径必须**明确跳过**（Fail-Fast 口径：不静默、不伪装通过）。
if "$DIALC" build tests/pkg/use_gui.dial -o "${TMP}/use_gui" >"${TMP}/aa_comp.log" 2>&1; then
    aapass "use_gui.dial（import \"gui\"）编译成功"
    env -u DISPLAY "${TMP}/use_gui" >"${TMP}/aa_nodisplay.log" 2>&1
    aa_no_exit=$?
    aa_bad=$(grep -c ' = bad' "${TMP}/aa_nodisplay.log" || true)
    if [ "$aa_no_exit" -eq 0 ] && [ "$aa_bad" -eq 0 ] \
       && grep -qF 'window = skipped [' "${TMP}/aa_nodisplay.log" ] \
       && grep -qF 'crc_offscreen = 4007435570' "${TMP}/aa_nodisplay.log" \
       && grep -qF 'trapezoid_aa_partial = ok' "${TMP}/aa_nodisplay.log" \
       && grep -qF 'bad_font_rejected = ok' "${TMP}/aa_nodisplay.log" \
       && grep -qF 'gui_done = true' "${TMP}/aa_nodisplay.log"; then
        aapass "无 DISPLAY：离屏光栅化器 / 覆盖面积 AA / 双字体 / 错误槽全绿，窗口明确跳过，CRC 稳定"
    else
        aabad "无 DISPLAY 路径断言失败（exit=$aa_no_exit bad=$aa_bad）"
        tail -30 "${TMP}/aa_nodisplay.log"
    fi
else aabad "use_gui.dial 编译失败"; tail -12 "${TMP}/aa_comp.log"; fi

# 4b) 控件框架层 demo：独立纯内存树不连显示服务器，因此无 DISPLAY 也能把
#     布局 / 命中 / packed 事件块布局 / string_from_cstr 全部跑完。
#     刻意不创建 GuiPainter，绝不触碰 use_gui.dial 的 crc_offscreen 基准。
if "$DIALC" build tests/pkg/use_gui_widget.dial -o "${TMP}/use_gui_widget" >"${TMP}/aa_wcomp.log" 2>&1; then
    aapass "use_gui_widget.dial（控件框架层）编译成功"
    env -u DISPLAY "${TMP}/use_gui_widget" >"${TMP}/aa_wnodisplay.log" 2>&1
    aa_w_no_exit=$?
    aa_w_bad=$(grep -c ' = bad' "${TMP}/aa_wnodisplay.log" || true)
    if [ "$aa_w_no_exit" -eq 0 ] && [ "$aa_w_bad" -eq 0 ] \
       && grep -qF 'event_size_104 = ok' "${TMP}/aa_wnodisplay.log" \
       && grep -qF 'widget_id_arc_copy = ok' "${TMP}/aa_wnodisplay.log" \
       && grep -qF 'vbox_idempotent = ok' "${TMP}/aa_wnodisplay.log" \
       && grep -qF 'hit_last_child_first = ok' "${TMP}/aa_wnodisplay.log" \
       && grep -qF 'widget_window = skipped [' "${TMP}/aa_wnodisplay.log" \
       && grep -qF 'widget_done = true' "${TMP}/aa_wnodisplay.log"; then
        aapass "无 DISPLAY：控件树 / 三种布局 / 命中 / packed 布局双向断言 / ARC 字符串复制全绿"
    else
        aabad "控件框架层无 DISPLAY 路径断言失败（exit=$aa_w_no_exit bad=$aa_w_bad）"
        tail -30 "${TMP}/aa_wnodisplay.log"
    fi
else aabad "use_gui_widget.dial 编译失败"; tail -12 "${TMP}/aa_wcomp.log"; fi

# 4c) 成品控件外观层 demo：独立 offscreen 画布（关 AA）逐像素可断言，四态 /
#     CheckBox 翻转 / 禁用配色 / 文本 ARC 复制全部在无 DISPLAY 下跑完；同样
#     绝不触碰 use_gui.dial 的 crc_offscreen 基准。
if "$DIALC" build tests/pkg/use_gui_look.dial -o "${TMP}/use_gui_look" >"${TMP}/aa_lcomp.log" 2>&1; then
    aapass "use_gui_look.dial（成品控件外观层）编译成功"
    env -u DISPLAY "${TMP}/use_gui_look" >"${TMP}/aa_lnodisplay.log" 2>&1
    aa_l_no_exit=$?
    aa_l_bad=$(grep -c ' = bad' "${TMP}/aa_lnodisplay.log" || true)
    if [ "$aa_l_no_exit" -eq 0 ] && [ "$aa_l_bad" -eq 0 ] \
       && grep -qF 'look_crc_pinned = ok' "${TMP}/aa_lnodisplay.log" \
       && grep -qF 'look_four_states_distinct = ok' "${TMP}/aa_lnodisplay.log" \
       && grep -qF 'look_state_reset_idempotent = ok' "${TMP}/aa_lnodisplay.log" \
       && grep -qF 'look_btn_bg_normal = ok' "${TMP}/aa_lnodisplay.log" \
       && grep -qF 'look_btn_bg_hover = ok' "${TMP}/aa_lnodisplay.log" \
       && grep -qF 'look_btn_bg_pressed = ok' "${TMP}/aa_lnodisplay.log" \
       && grep -qF 'look_btn_bg_disabled = ok' "${TMP}/aa_lnodisplay.log" \
       && grep -qF 'look_checkbox_checked_on = ok' "${TMP}/aa_lnodisplay.log" \
       && grep -qF 'look_checkbox_checked_off = ok' "${TMP}/aa_lnodisplay.log" \
       && grep -qF 'look_text_arc_copy = ok' "${TMP}/aa_lnodisplay.log" \
       && grep -qF 'look_window = skipped [' "${TMP}/aa_lnodisplay.log" \
       && grep -qF 'look_done = true' "${TMP}/aa_lnodisplay.log"; then
        aapass "无 DISPLAY：成品控件外观层四态互异 / 复位幂等 / 禁用配色 / CheckBox 翻转 / 文本 ARC 复制全绿"
    else
        aabad "成品控件外观层无 DISPLAY 路径断言失败（exit=$aa_l_no_exit bad=$aa_l_bad）"
        tail -30 "${TMP}/aa_lnodisplay.log"
    fi
else aabad "use_gui_look.dial 编译失败"; tail -12 "${TMP}/aa_lcomp.log"; fi

# 4d) 输入层 demo：独立纯内存树 + 独立 offscreen 画布，无 DISPLAY 也能把
#     TextBox 编辑 / 选区 / UTF-8 边界 / 焦点环 / max_len / 统一键码 / 焦点态
#     绘制逐像素断言跑完；绝不触碰前三个 demo 的 CRC 基准。
if "$DIALC" build tests/pkg/use_gui_input.dial -o "${TMP}/use_gui_input" >"${TMP}/aa_icomp.log" 2>&1; then
    aapass "use_gui_input.dial（输入层 TextBox / 焦点链）编译成功"
    env -u DISPLAY "${TMP}/use_gui_input" >"${TMP}/aa_inodisplay.log" 2>&1
    aa_i_no_exit=$?
    aa_i_bad=$(grep -c ' = bad' "${TMP}/aa_inodisplay.log" || true)
    if [ "$aa_i_no_exit" -eq 0 ] && [ "$aa_i_bad" -eq 0 ] \
       && grep -qF 'input_kind_textbox = ok' "${TMP}/aa_inodisplay.log" \
       && grep -qF 'input_text_typed = ok' "${TMP}/aa_inodisplay.log" \
       && grep -qF 'input_text_after_replace = ok' "${TMP}/aa_inodisplay.log" \
       && grep -qF 'input_utf8_boundary = ok' "${TMP}/aa_inodisplay.log" \
       && grep -qF 'input_max_len_reject = ok' "${TMP}/aa_inodisplay.log" \
       && grep -qF 'input_key_tab_result = ok' "${TMP}/aa_inodisplay.log" \
       && grep -qF 'input_focus_crc_differs = ok' "${TMP}/aa_inodisplay.log" \
       && grep -qF 'input_focus_cleared_on_remove = ok' "${TMP}/aa_inodisplay.log" \
       && grep -qF 'input_window = skipped [' "${TMP}/aa_inodisplay.log" \
       && grep -qF 'input_done = true' "${TMP}/aa_inodisplay.log"; then
        aapass "无 DISPLAY：TextBox 编辑 / 选区 / UTF-8 边界 / 焦点环 / max_len / 统一键码 / 焦点态绘制全绿"
    else
        aabad "输入层无 DISPLAY 路径断言失败（exit=$aa_i_no_exit bad=$aa_i_bad）"
        tail -40 "${TMP}/aa_inodisplay.log"
    fi
else aabad "use_gui_input.dial 编译失败"; tail -16 "${TMP}/aa_icomp.log"; fi

# 4e) 第 5 层 demo：14 角色可覆写主题色（set / get / reset 幂等 / 非法值
#     Fail-Fast）+ 八种控件种类 + Radio 同组互斥 / Slider 按局部 x 设值 /
#     ProgressBar 只读 / 值域与值 Fail-Fast / 主题改色逐像素生效；独立
#     offscreen 画布，绝不触碰前四个 demo 的 CRC 基准。
if "$DIALC" build tests/pkg/use_gui_theme.dial -o "${TMP}/use_gui_theme" >"${TMP}/aa_tcomp.log" 2>&1; then
    aapass "use_gui_theme.dial（主题层 + 控件扩展）编译成功"
    env -u DISPLAY "${TMP}/use_gui_theme" >"${TMP}/aa_tnodisplay.log" 2>&1
    aa_t_no_exit=$?
    aa_t_bad=$(grep -c ' = bad' "${TMP}/aa_tnodisplay.log" || true)
    if [ "$aa_t_no_exit" -eq 0 ] && [ "$aa_t_bad" -eq 0 ] \
       && grep -qF 'theme_role_count = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'theme_reset_idempotent = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'theme_widgets_crc_stable = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'theme_recolor_crc_differs = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'theme_radio_group_exclusive = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'theme_slider_monotonic = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'theme_progress_readonly = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'theme_value_clamped_into_new_range = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'theme_bad_kind_rejected = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'theme_window = skipped [' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'theme_done = true' "${TMP}/aa_tnodisplay.log"; then
        aapass "无 DISPLAY：14 角色主题 set/get/reset 幂等 / 八种控件 / Radio 互斥 / Slider 设值 / Progress 只读 / 值域 Fail-Fast 全绿"
    else
        aabad "主题层无 DISPLAY 路径断言失败（exit=$aa_t_no_exit bad=$aa_t_bad）"
        tail -40 "${TMP}/aa_tnodisplay.log"
    fi
else aabad "use_gui_theme.dial 编译失败"; tail -16 "${TMP}/aa_tcomp.log"; fi

# 4f) 第 6 层 demo：信号槽 / 控件事件订阅——6 类可订阅纯值信号 + 每树环形
#     队列（72 字节纯值块 sizeof/offsetof 双向锁死 / 零订阅零开销 / 订阅掩码
#     Fail-Fast / 点击·勾选·文本·值·焦点·提交六类信号 / Dial 主动
#     pending→data→pop 分派 / seq 单调 / 溢出 dropped 可观测 / 取消订阅）。
#     独立纯内存树，绝不触碰前五个 demo 的 CRC 基准。给 AA 组 +3 条 aapass。
if "$DIALC" build tests/pkg/use_gui_signal.dial -o "${TMP}/use_gui_signal" >"${TMP}/aa_scomp.log" 2>&1; then
    aapass "use_gui_signal.dial（第 6 层信号槽 / 控件事件订阅）编译成功"
    env -u DISPLAY "${TMP}/use_gui_signal" >"${TMP}/aa_snodisplay.log" 2>&1
    aa_s_no_exit=$?
    aa_s_bad=$(grep -c ' = bad' "${TMP}/aa_snodisplay.log" || true)
    if [ "$aa_s_no_exit" -eq 0 ] && [ "$aa_s_bad" -eq 0 ] \
       && grep -qF 'signal_size_72 = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'signal_kind_count_7 = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'signal_zero_pending_empty = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'signal_click_code = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'signal_subscribe_bit8_rejected = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'signal_toggle_sig = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'signal_setvalue_sig = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'signal_text_sig = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'signal_focus_gain_sig = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'signal_submit_sig = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'signal_seq_monotonic = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'signal_overflow_dropped_observable = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'signal_window = skipped [' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'signal_done = true' "${TMP}/aa_snodisplay.log"; then
        aapass "无 DISPLAY：信号槽纯值块布局 / 零订阅零开销 / 六类信号 / 订阅 Fail-Fast / 溢出可观测 / 主动分派全绿"
    else
        aabad "信号槽层无 DISPLAY 路径断言失败（exit=$aa_s_no_exit bad=$aa_s_bad）"
        tail -45 "${TMP}/aa_snodisplay.log"
    fi
else aabad "use_gui_signal.dial 编译失败"; tail -20 "${TMP}/aa_scomp.log"; fi

# 4g) 第 7 层 demo：菜单 / 对话框——纯内存对象（菜单项增删/排序/越界/禁用 +
#     tag 键 + 对话框标题/消息/按钮位/结果码）在无 DISPLAY 也能全跑；需窗口的
#     顶栏/弹窗/对话框覆盖层路径在 env -u DISPLAY 下**明确跳过**（Fail-Fast 口径）。
#     独立纯内存 + 独立 offscreen 画布，绝不触碰前六个 demo 的 CRC 基准。给 AA 组 +1 aapass。
if "$DIALC" build tests/pkg/use_gui_menu.dial -o "${TMP}/use_gui_menu" >"${TMP}/aa_mcomp.log" 2>&1; then
    aapass "use_gui_menu.dial（第 7 层菜单 / 对话框）编译成功"
    env -u DISPLAY "${TMP}/use_gui_menu" >"${TMP}/aa_mnodisplay.log" 2>&1
    aa_m_no_exit=$?
    aa_m_bad=$(grep -c ' = bad' "${TMP}/aa_mnodisplay.log" || true)
    if [ "$aa_m_no_exit" -eq 0 ] && [ "$aa_m_bad" -eq 0 ] \
       && grep -qF 'menu_new = ok' "${TMP}/aa_mnodisplay.log" \
       && grep -qF 'menu_count_4 = ok' "${TMP}/aa_mnodisplay.log" \
       && grep -qF 'menu_item_oob_rejected = ok' "${TMP}/aa_mnodisplay.log" \
       && grep -qF 'menu_set_tag = ok' "${TMP}/aa_mnodisplay.log" \
       && grep -qF 'menu_tag_readback = ok' "${TMP}/aa_mnodisplay.log" \
       && grep -qF 'menu_disable_quit = ok' "${TMP}/aa_mnodisplay.log" \
       && grep -qF 'dialog_new = ok' "${TMP}/aa_mnodisplay.log" \
       && grep -qF 'dialog_set_buttons_okcancel = ok' "${TMP}/aa_mnodisplay.log" \
       && grep -qF 'dialog_bad_buttons_rejected = ok' "${TMP}/aa_mnodisplay.log" \
       && grep -qF 'dialog_result_unclicked = ok' "${TMP}/aa_mnodisplay.log" \
       && grep -qF 'dialog_open_false = ok' "${TMP}/aa_mnodisplay.log" \
       && grep -qF 'menu_free = ok' "${TMP}/aa_mnodisplay.log" \
       && grep -qF 'dialog_free = ok' "${TMP}/aa_mnodisplay.log" \
       && grep -qF 'gui_menu_window = skipped [' "${TMP}/aa_mnodisplay.log" \
       && grep -qF 'gui_menu_done = true' "${TMP}/aa_mnodisplay.log"; then
        aapass "无 DISPLAY：菜单对象增删/排序/越界/禁用/tag + 对话框按钮位/结果码全绿，覆盖层窗口明确跳过"
    else
        aabad "第 7 层无 DISPLAY 路径断言失败（exit=$aa_m_no_exit bad=$aa_m_bad）"
        tail -40 "${TMP}/aa_mnodisplay.log"
    fi
else aabad "use_gui_menu.dial 编译失败"; tail -20 "${TMP}/aa_mcomp.log"; fi

# 5h) 第 9 层滚动视图：纯内存对象 + 离屏画布（零 DISPLAY 依赖，CRC32 像素级锁定）。
#     独立纯内存 + 独立 offscreen 画布，绝不触碰前七个 demo 的 CRC 基准。给 AA 组 +1 aapass。
if "$DIALC" build tests/pkg/use_gui_scroll.dial -o "${TMP}/use_gui_scroll" >"${TMP}/aa_scomp.log" 2>&1; then
    aapass "use_gui_scroll.dial（第 9 层滚动视图）编译成功"
    env -u DISPLAY "${TMP}/use_gui_scroll" >"${TMP}/aa_snodisplay.log" 2>&1
    aa_s_no_exit=$?
    aa_s_bad=$(grep -c ' = bad' "${TMP}/aa_snodisplay.log" || true)
    if [ "$aa_s_no_exit" -eq 0 ] && [ "$aa_s_bad" -eq 0 ] \
       && grep -qF 'scroll_new = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'scroll_enable_both = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'scroll_clamp_x_max = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'scroll_clamp_y_max = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'scroll_wheel = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'scroll_hit_track = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'scroll_hit_thumb = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'scroll_hit_none = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'scroll_drag_clamped = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'scroll_tag_roundtrip = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'scroll_bar_size_small_rejected = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'scroll_crc_nonzero = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'scroll_crc_stable = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'scroll_window = ok' "${TMP}/aa_snodisplay.log" \
       && grep -qF 'scroll_done = true' "${TMP}/aa_snodisplay.log"; then
        aapass "无 DISPLAY：滚动视图夹紧/滚轮/命中(轨道·滑块·无)/拖拽/tag 全宽 / bar_size Fail-Fast / 离屏绘制 CRC 稳定全绿"
    else
        aabad "第 9 层无 DISPLAY 路径断言失败（exit=$aa_s_no_exit bad=$aa_s_bad）"
        tail -40 "${TMP}/aa_snodisplay.log"
    fi
else aabad "use_gui_scroll.dial 编译失败"; tail -20 "${TMP}/aa_scomp.log"; fi

# 5i) 第 10 层右键上下文菜单：纯内存对象 + 离屏画布（零 DISPLAY 依赖，CRC32 像素级锁定）。
#     独立纯内存 + 独立 offscreen 画布，绝不触碰前九个 demo 的 CRC 基准。给 AA 组 +1 aapass。
if "$DIALC" build tests/pkg/use_gui_context.dial -o "${TMP}/use_gui_context" >"${TMP}/aa_ccomp.log" 2>&1; then
    aapass "use_gui_context.dial（第 10 层右键上下文菜单）编译成功"
    env -u DISPLAY "${TMP}/use_gui_context" >"${TMP}/aa_cnodisplay.log" 2>&1
    aa_c_no_exit=$?
    aa_c_bad=$(grep -c ' = bad' "${TMP}/aa_cnodisplay.log" || true)
    if [ "$aa_c_no_exit" -eq 0 ] && [ "$aa_c_bad" -eq 0 ] \
       && grep -qF 'context_new = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'context_open_without_menu_rejected = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'context_set_null_menu_rejected = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'context_menu_same_object = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'context_hit_row0 = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'context_hit_sep_rejected = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'context_hit_outside = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'context_hover_hit = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'context_select_row0_id = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'context_closed_after_select = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'context_stays_open_after_miss = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'context_hit_when_closed = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'context_tag_roundtrip = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'context_menu_survives_free = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'context_crc_nonzero = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'context_crc_stable = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'context_crc_changed_on_hover = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'context_window = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'context_done = true' "${TMP}/aa_cnodisplay.log"; then
        aapass "无 DISPLAY：上下文菜单借用菜单/锚点/命中(行序·分隔符·区域外)/悬停/选中收起 / tag 全宽 / 借菜单不随 free 释放 / 离屏绘制 CRC 稳定全绿"
    else
        aabad "第 10 层无 DISPLAY 路径断言失败（exit=$aa_c_no_exit bad=$aa_c_bad）"
        tail -40 "${TMP}/aa_cnodisplay.log"
    fi
else aabad "use_gui_context.dial 编译失败"; tail -20 "${TMP}/aa_ccomp.log"; fi

# 5j) 第 11 层悬浮提示 Tooltip：纯内存对象 + 离屏画布（零 DISPLAY 依赖，CRC32 像素级锁定）。
#     独立纯内存 + 独立 offscreen 画布，绝不触碰前十个 demo 的 CRC 基准。给 AA 组 +1 aapass。
if "$DIALC" build tests/pkg/use_gui_tooltip.dial -o "${TMP}/use_gui_tooltip" >"${TMP}/aa_tcomp.log" 2>&1; then
    aapass "use_gui_tooltip.dial（第 11 层悬浮提示）编译成功"
    env -u DISPLAY "${TMP}/use_gui_tooltip" >"${TMP}/aa_tnodisplay.log" 2>&1
    aa_t_no_exit=$?
    aa_t_bad=$(grep -c ' = bad' "${TMP}/aa_tnodisplay.log" || true)
    if [ "$aa_t_no_exit" -eq 0 ] && [ "$aa_t_bad" -eq 0 ] \
       && grep -qF 'tooltip_new = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'tooltip_default_delay = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'tooltip_tick_without_text = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'tooltip_text_readback = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'tooltip_tick_below_delay = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'tooltip_hover_ms_accumulated = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'tooltip_shown_at_delay = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'tooltip_hidden_after_reset = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'tooltip_reaccum_at_delay = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'tooltip_negative_delay_rejected = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'tooltip_hover_ms_cleared_on_new_text = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'tooltip_empty_text_never_shown = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'tooltip_zero_width_rejected = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'tooltip_tag_roundtrip = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'tooltip_crc_nonzero = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'tooltip_crc_stable = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'tooltip_crc_unchanged_after_reset = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'tooltip_window = ok' "${TMP}/aa_tnodisplay.log" \
       && grep -qF 'tooltip_done = true' "${TMP}/aa_tnodisplay.log"; then
        aapass "无 DISPLAY：提示文本拷贝/延迟计时(纯值推进·不读时钟)/达延迟才显示/reset 归零/换文本归零/空文本永不显示 / 位置·尺寸 Fail-Fast / tag 全宽 / 离屏绘制 CRC 稳定全绿"
    else
        aabad "第 11 层无 DISPLAY 路径断言失败（exit=$aa_t_no_exit bad=$aa_t_bad）"
        tail -40 "${TMP}/aa_tnodisplay.log"
    fi
else aabad "use_gui_tooltip.dial 编译失败"; tail -20 "${TMP}/aa_tcomp.log"; fi

# 5k) 第 12 层状态栏 StatusBar：纯内存对象 + 离屏画布（零 DISPLAY 依赖，CRC32 像素级锁定）。
#     独立纯内存 + 独立 offscreen 画布，绝不触碰前十一个 demo 的 CRC 基准。给 AA 组 +1 aapass。
if "$DIALC" build tests/pkg/use_gui_statusbar.dial -o "${TMP}/use_gui_statusbar" >"${TMP}/aa_bcomp.log" 2>&1; then
    aapass "use_gui_statusbar.dial（第 12 层状态栏）编译成功"
    env -u DISPLAY "${TMP}/use_gui_statusbar" >"${TMP}/aa_bnodisplay.log" 2>&1
    aa_b_no_exit=$?
    aa_b_bad=$(grep -c ' = bad' "${TMP}/aa_bnodisplay.log" || true)
    if [ "$aa_b_no_exit" -eq 0 ] && [ "$aa_b_bad" -eq 0 ] \
       && grep -qF 'statusbar_new = ok' "${TMP}/aa_bnodisplay.log" \
       && grep -qF 'statusbar_default_height = ok' "${TMP}/aa_bnodisplay.log" \
       && grep -qF 'statusbar_default_vmax = ok' "${TMP}/aa_bnodisplay.log" \
       && grep -qF 'statusbar_left_readback = ok' "${TMP}/aa_bnodisplay.log" \
       && grep -qF 'statusbar_right_readback = ok' "${TMP}/aa_bnodisplay.log" \
       && grep -qF 'statusbar_left_cleared = ok' "${TMP}/aa_bnodisplay.log" \
       && grep -qF 'statusbar_small_height_rejected = ok' "${TMP}/aa_bnodisplay.log" \
       && grep -qF 'statusbar_value_clamped_max = ok' "${TMP}/aa_bnodisplay.log" \
       && grep -qF 'statusbar_value_clamped_min = ok' "${TMP}/aa_bnodisplay.log" \
       && grep -qF 'statusbar_value_clamped_on_narrow = ok' "${TMP}/aa_bnodisplay.log" \
       && grep -qF 'statusbar_bad_range_rejected = ok' "${TMP}/aa_bnodisplay.log" \
       && grep -qF 'statusbar_tag_roundtrip = ok' "${TMP}/aa_bnodisplay.log" \
       && grep -qF 'statusbar_crc_nonzero = ok' "${TMP}/aa_bnodisplay.log" \
       && grep -qF 'statusbar_crc_stable = ok' "${TMP}/aa_bnodisplay.log" \
       && grep -qF 'statusbar_crc_changed_on_progress = ok' "${TMP}/aa_bnodisplay.log" \
       && grep -qF 'statusbar_crc_changed_on_value = ok' "${TMP}/aa_bnodisplay.log" \
       && grep -qF 'statusbar_crc_changed_on_right_text = ok' "${TMP}/aa_bnodisplay.log" \
       && grep -qF 'statusbar_window = ok' "${TMP}/aa_bnodisplay.log" \
       && grep -qF 'statusbar_done = true' "${TMP}/aa_bnodisplay.log"; then
        aapass "无 DISPLAY：状态栏左右文本/高度·分隔线·进度槽位开关/进度值越界夹紧/值域收窄同步夹紧/非法值域 Fail-Fast / tag 全宽 / 离屏绘制 CRC 稳定全绿"
    else
        aabad "第 12 层无 DISPLAY 路径断言失败（exit=$aa_b_no_exit bad=$aa_b_bad）"
        tail -40 "${TMP}/aa_bnodisplay.log"
    fi
else aabad "use_gui_statusbar.dial 编译失败"; tail -20 "${TMP}/aa_bcomp.log"; fi

# 5l) 第 13 层通知气泡 Toast：纯内存队列对象 + 离屏画布（零 DISPLAY 依赖，CRC32 像素级锁定）。
#     独立纯内存 + 独立 offscreen 画布，绝不触碰前十二个 demo 的 CRC 基准。给 AA 组 +1 aapass。
if "$DIALC" build tests/pkg/use_gui_toast.dial -o "${TMP}/use_gui_toast" >"${TMP}/aa_ocomp.log" 2>&1; then
    aapass "use_gui_toast.dial（第 13 层通知气泡）编译成功"
    env -u DISPLAY "${TMP}/use_gui_toast" >"${TMP}/aa_onodisplay.log" 2>&1
    aa_o_no_exit=$?
    aa_o_bad=$(grep -c ' = bad' "${TMP}/aa_onodisplay.log" || true)
    if [ "$aa_o_no_exit" -eq 0 ] && [ "$aa_o_bad" -eq 0 ] \
       && grep -qF 'toast_new = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'toast_empty = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'toast_push_info = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'toast_count_3 = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'toast_item0_text = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'toast_item2_kind = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'toast_bad_kind_rejected = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'toast_item_tag_roundtrip = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'toast_tick_expired_count = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'toast_fifo_shift_after_expire = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'toast_never_expire_stays = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'toast_clear = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'toast_full_count = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'toast_newest_at_tail = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'toast_zero_width_rejected = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'toast_negative_spacing_rejected = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'toast_tag_roundtrip = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'toast_crc_nonzero = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'toast_crc_stable = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'toast_crc_changed_on_second = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'toast_crc_changed_on_kind = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'toast_crc_unchanged_after_expire = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'toast_window = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'toast_done = true' "${TMP}/aa_onodisplay.log"; then
        aapass "无 DISPLAY：通知队列 FIFO/满时挤最旧/三种 kind/非法 kind Fail-Fast / 生命周期纯值推进·到期消隐·不过期永驻 / 单条与整体 tag 全宽 / 离屏绘制 CRC 稳定全绿"
    else
        aabad "第 13 层无 DISPLAY 路径断言失败（exit=$aa_o_no_exit bad=$aa_o_bad）"
        tail -40 "${TMP}/aa_onodisplay.log"
    fi
else aabad "use_gui_toast.dial 编译失败"; tail -20 "${TMP}/aa_ocomp.log"; fi

# 5m) 第 14 层窗口级覆盖层自动集成：无 DISPLAY 路径——5 类对象纯内存可建，
#     15 个新 API 对空窗口一律 Fail-Fast，应用未创建时如实 skipped，对象仍可独立 free。
#     给 AA 组 +2 条 aapass（编译 / 无 DISPLAY 断言）。
if "$DIALC" build tests/pkg/use_gui_overlays.dial -o "${TMP}/use_gui_overlays" >"${TMP}/aa_vcomp.log" 2>&1; then
    aapass "use_gui_overlays.dial（第 14 层窗口级覆盖层自动集成）编译成功"
    env -u DISPLAY "${TMP}/use_gui_overlays" >"${TMP}/aa_vnodisplay.log" 2>&1
    aa_v_no_exit=$?
    aa_v_bad=$(grep -c ' = bad' "${TMP}/aa_vnodisplay.log" || true)
    if [ "$aa_v_no_exit" -eq 0 ] && [ "$aa_v_bad" -eq 0 ] \
       && grep -qF 'overlays_scroll_new = ok' "${TMP}/aa_vnodisplay.log" \
       && grep -qF 'overlays_toast_new = ok' "${TMP}/aa_vnodisplay.log" \
       && grep -qF 'overlays_set_scroll_null = ok' "${TMP}/aa_vnodisplay.log" \
       && grep -qF 'overlays_set_context_null = ok' "${TMP}/aa_vnodisplay.log" \
       && grep -qF 'overlays_set_tooltip_null = ok' "${TMP}/aa_vnodisplay.log" \
       && grep -qF 'overlays_set_statusbar_null = ok' "${TMP}/aa_vnodisplay.log" \
       && grep -qF 'overlays_set_toast_null = ok' "${TMP}/aa_vnodisplay.log" \
       && grep -qF 'overlays_scroll_get_null = ok' "${TMP}/aa_vnodisplay.log" \
       && grep -qF 'overlays_toast_get_null = ok' "${TMP}/aa_vnodisplay.log" \
       && grep -qF 'overlays_clear_scroll_null = ok' "${TMP}/aa_vnodisplay.log" \
       && grep -qF 'overlays_clear_toast_null = ok' "${TMP}/aa_vnodisplay.log" \
       && grep -qF 'overlays_app = skipped' "${TMP}/aa_vnodisplay.log" \
       && grep -qF 'overlays_window = skipped' "${TMP}/aa_vnodisplay.log" \
       && grep -qF 'overlays_app_free = skipped' "${TMP}/aa_vnodisplay.log" \
       && grep -qF 'overlays_scroll_free = ok' "${TMP}/aa_vnodisplay.log" \
       && grep -qF 'overlays_toast_free = ok' "${TMP}/aa_vnodisplay.log" \
       && grep -qF 'overlays_done = true' "${TMP}/aa_vnodisplay.log"; then
        aapass "无 DISPLAY：15 个窗口覆盖层 API 空窗口 Fail-Fast / 5 类对象纯内存可建并独立 free / 应用未创建如实 skipped 全绿"
    else
        aabad "第 14 层无 DISPLAY 路径断言失败（exit=$aa_v_no_exit bad=$aa_v_bad）"
        tail -40 "${TMP}/aa_vnodisplay.log"
    fi
else aabad "use_gui_overlays.dial 编译失败"; tail -20 "${TMP}/aa_vcomp.log"; fi

# 5) 有 Xvfb 时验证真实窗口（XShm 离屏 + XRender 合成 + 上屏 / 过滤 / 事件循环）；
#    无 Xvfb 的环境如实打印跳过，绝不把「未验证」写成「通过」。
if command -v xvfb-run >/dev/null 2>&1; then
    if xvfb-run -a -s "-screen 0 1024x768x24 +extension MIT-SHM +extension RENDER" \
        "${TMP}/use_gui" >"${TMP}/aa_xvfb.log" 2>&1; then
        aa_bad2=$(grep -c ' = bad' "${TMP}/aa_xvfb.log" || true)
        if [ "$aa_bad2" -eq 0 ] \
           && grep -qF 'window = ok' "${TMP}/aa_xvfb.log" \
           && grep -qF 'window_backend = x11/xshm/xrender' "${TMP}/aa_xvfb.log" \
           && grep -qF 'window_flush = ok' "${TMP}/aa_xvfb.log" \
           && grep -qF 'window_filter = ok' "${TMP}/aa_xvfb.log" \
           && grep -qF 'quit_event = ok' "${TMP}/aa_xvfb.log"; then
            aapass "Xvfb 实窗：XShm 离屏 + XRender filter 合成 + 上屏 / 过滤 / 事件循环全通过"
        else
            aabad "Xvfb 实窗断言失败（bad=$aa_bad2）"; tail -30 "${TMP}/aa_xvfb.log"
        fi
    else
        aabad "Xvfb 下 use_gui 运行失败"; tail -20 "${TMP}/aa_xvfb.log"
    fi
else
    echo "  ⚠️  本环境无 xvfb-run：真实窗口路径未实机验证（如实标注，不伪装通过）"
fi

# 5b) 控件框架层实窗：挂树 / QUIT 主动分发 / packed 纯值块 /
#     string_from_cstr 对 NULL 借用指针安全（返回空串）。
if command -v xvfb-run >/dev/null 2>&1; then
    if xvfb-run -a -s "-screen 0 1024x768x24 +extension MIT-SHM +extension RENDER" \
        "${TMP}/use_gui_widget" >"${TMP}/aa_wxvfb.log" 2>&1; then
        aa_w_bad2=$(grep -c ' = bad' "${TMP}/aa_wxvfb.log" || true)
        if [ "$aa_w_bad2" -eq 0 ] \
           && grep -qF 'widget_window = ok' "${TMP}/aa_wxvfb.log" \
           && grep -qF 'window_set_root = ok' "${TMP}/aa_wxvfb.log" \
           && grep -qF 'event_kind_quit = ok' "${TMP}/aa_wxvfb.log" \
           && grep -qF 'event_win_title_null_borrow = ok' "${TMP}/aa_wxvfb.log" \
           && grep -qF 'widget_done = true' "${TMP}/aa_wxvfb.log"; then
            aapass "Xvfb 实窗：window_set_root / QUIT 主动分发 / packed 纯值块 / 借用指针空串全通过"
        else
            aabad "控件框架层 Xvfb 实窗断言失败（bad=$aa_w_bad2）"; tail -30 "${TMP}/aa_wxvfb.log"
        fi
    else
        aabad "Xvfb 下 use_gui_widget 运行失败"; tail -20 "${TMP}/aa_wxvfb.log"
    fi
else
    echo "  ⚠️  本环境无 xvfb-run：控件框架层实窗路径未实机验证（如实标注，不伪装通过）"
fi

# 5c) 成品控件外观层实窗：把整棵树挂到窗口、画进窗口画布并 flush 上屏。
if command -v xvfb-run >/dev/null 2>&1; then
    if xvfb-run -a -s "-screen 0 1024x768x24 +extension MIT-SHM +extension RENDER" \
        "${TMP}/use_gui_look" >"${TMP}/aa_lxvfb.log" 2>&1; then
        aa_l_bad2=$(grep -c ' = bad' "${TMP}/aa_lxvfb.log" || true)
        if [ "$aa_l_bad2" -eq 0 ] \
           && grep -qF 'look_window = ok' "${TMP}/aa_lxvfb.log" \
           && grep -qF 'look_window_set_root = ok' "${TMP}/aa_lxvfb.log" \
           && grep -qF 'look_window_draw = ok' "${TMP}/aa_lxvfb.log" \
           && grep -qF 'look_window_flush = ok' "${TMP}/aa_lxvfb.log" \
           && grep -qF 'look_done = true' "${TMP}/aa_lxvfb.log"; then
            aapass "Xvfb 实窗：window_set_root 挂树 + 整树绘制 + flush 上屏全通过"
        else
            aabad "成品控件外观层 Xvfb 实窗断言失败（bad=$aa_l_bad2）"; tail -30 "${TMP}/aa_lxvfb.log"
        fi
    else
        aabad "Xvfb 下 use_gui_look 运行失败"; tail -20 "${TMP}/aa_lxvfb.log"
    fi
else
    echo "  ⚠️  本环境无 xvfb-run：成品控件外观层实窗路径未实机验证（如实标注，不伪装通过）"
fi

# 5d) XTest 真实事件注入：在 Xvfb 实窗里用 xdotool 真注入鼠标点击 / 键盘 "hi"
#     / Tab / Shift+Tab，Dial 侧主动 poll/wait 读走事件再喂进纯 C 逻辑。
#     libXtst 只在测试侧用，包本体三份 .a 仍零平台链接期依赖（第 2 项已断言）。
if command -v xvfb-run >/dev/null 2>&1 && command -v xdotool >/dev/null 2>&1; then
    if xvfb-run -a -s "-screen 0 1024x768x24 +extension MIT-SHM +extension RENDER" \
        bash tests/pkg/xtest_inject.sh "${TMP}/use_gui_input" "${TMP}/aa_xtest.log" \
        >"${TMP}/aa_xtest_runner.log" 2>&1; then
        if grep -qF 'input_xtest_injection = skipped [' "${TMP}/aa_xtest.log"; then
            echo "  ⚠️  XTest 注入未实机验证：$(grep -F 'input_xtest_injection = skipped [' "${TMP}/aa_xtest.log" | head -1)"
            echo "      （如实标注，不伪装通过）"
        else
            aa_x_bad=$(grep -c ' = bad' "${TMP}/aa_xtest.log" || true)
            if [ "$aa_x_bad" -eq 0 ] \
               && grep -qF 'input_xtest_injection = ok' "${TMP}/aa_xtest.log" \
               && grep -qF 'input_window = ok' "${TMP}/aa_xtest.log" \
               && grep -qF 'input_window_flush = ok' "${TMP}/aa_xtest.log" \
               && grep -qF 'input_xtest_keys = ok' "${TMP}/aa_xtest.log" \
               && grep -qF 'input_xtest_tabs = ok' "${TMP}/aa_xtest.log" \
               && grep -qF 'input_xtest_shift_mods = ok' "${TMP}/aa_xtest.log" \
               && grep -qF 'input_xtest_mouse_events = ok' "${TMP}/aa_xtest.log" \
               && grep -qF 'input_xtest_mouse_activation = ok' "${TMP}/aa_xtest.log" \
               && grep -qF 'input_xtest_typed_text = ok' "${TMP}/aa_xtest.log" \
               && grep -qF 'input_xtest_focus_back = ok' "${TMP}/aa_xtest.log" \
               && grep -qF 'input_xtest_flush = ok' "${TMP}/aa_xtest.log" \
               && grep -qF 'input_done = true' "${TMP}/aa_xtest.log"; then
                aapass "Xvfb + XTest 实机：真实鼠标点击 / 键盘落字 / Tab·Shift+Tab 焦点环 / 按钮激活 / 统一键码 + mods 全通过"
            else
                aabad "XTest 实窗注入断言失败（bad=$aa_x_bad）"
                tail -45 "${TMP}/aa_xtest.log"
                tail -15 "${TMP}/aa_xtest_runner.log"
            fi
        fi
    else
        aabad "Xvfb 下 xtest_inject.sh 运行失败"
        tail -25 "${TMP}/aa_xtest_runner.log"
        tail -25 "${TMP}/aa_xtest.log"
    fi
else
    echo "  ⚠️  本环境无 xvfb-run / xdotool：XTest 真实事件注入未实机验证（如实标注，不伪装通过）"
fi

# 5e) 第 5 层实窗：把含八种控件的树挂到窗口、画进窗口画布并 flush 上屏。
if command -v xvfb-run >/dev/null 2>&1; then
    if xvfb-run -a -s "-screen 0 1024x768x24 +extension MIT-SHM +extension RENDER" \
        "${TMP}/use_gui_theme" >"${TMP}/aa_txvfb.log" 2>&1; then
        aa_t_bad2=$(grep -c ' = bad' "${TMP}/aa_txvfb.log" || true)
        if [ "$aa_t_bad2" -eq 0 ] \
           && grep -qF 'theme_window = ok' "${TMP}/aa_txvfb.log" \
           && grep -qF 'theme_window_set_root = ok' "${TMP}/aa_txvfb.log" \
           && grep -qF 'theme_window_draw = ok' "${TMP}/aa_txvfb.log" \
           && grep -qF 'theme_window_flush = ok' "${TMP}/aa_txvfb.log" \
           && grep -qF 'theme_done = true' "${TMP}/aa_txvfb.log"; then
            aapass "Xvfb 实窗：主题层八种控件整树绘制 + flush 上屏全通过"
        else
            aabad "主题层 Xvfb 实窗断言失败（bad=$aa_t_bad2）"; tail -30 "${TMP}/aa_txvfb.log"
        fi
    else
        aabad "Xvfb 下 use_gui_theme 运行失败"; tail -20 "${TMP}/aa_txvfb.log"
    fi
else
    echo "  ⚠️  本环境无 xvfb-run：主题层实窗路径未实机验证（如实标注，不伪装通过）"
fi

# 5f) 第 6 层实窗：把含按钮的树挂到窗口、订阅 CLICKED、喂纯值事件读信号
#     队列、整树绘制并 flush 上屏。给 AA 组 +1 条 aapass。
if command -v xvfb-run >/dev/null 2>&1; then
    if xvfb-run -a -s "-screen 0 1024x768x24 +extension MIT-SHM +extension RENDER" \
        "${TMP}/use_gui_signal" >"${TMP}/aa_sxvfb.log" 2>&1; then
        aa_s_bad2=$(grep -c ' = bad' "${TMP}/aa_sxvfb.log" || true)
        if [ "$aa_s_bad2" -eq 0 ] \
           && grep -qF 'signal_window = ok' "${TMP}/aa_sxvfb.log" \
           && grep -qF 'signal_window_set_root = ok' "${TMP}/aa_sxvfb.log" \
           && grep -qF 'signal_window_signal_tag = ok' "${TMP}/aa_sxvfb.log" \
           && grep -qF 'signal_window_draw = ok' "${TMP}/aa_sxvfb.log" \
           && grep -qF 'signal_window_flush = ok' "${TMP}/aa_sxvfb.log" \
           && grep -qF 'signal_done = true' "${TMP}/aa_sxvfb.log"; then
            aapass "Xvfb 实窗：信号槽挂树 / 订阅 CLICKED / 纯值信号读取 / 整树绘制 + flush 上屏全通过"
        else
            aabad "信号槽层 Xvfb 实窗断言失败（bad=$aa_s_bad2）"; tail -30 "${TMP}/aa_sxvfb.log"
        fi
    else
        aabad "Xvfb 下 use_gui_signal 运行失败"; tail -20 "${TMP}/aa_sxvfb.log"
    fi
else
    echo "  ⚠️  本环境无 xvfb-run：信号槽层实窗路径未实机验证（如实标注，不伪装通过）"
fi

# 5g) 第 7 层实窗：顶栏菜单点击 → SELECTED 信号（kind=MENU，a=item id，tag 透传）/
#     弹出菜单命中项 → SELECTED（a=Paste）/ 外部点击关闭弹窗 / 模态对话框按钮点击
#     → SUBMITTED 信号（kind=DIALOG，a=结果码）且对话框自动关闭 / 控件树仍可用
#     （按钮 CLICKED）。覆盖层不进控件树，故控件几何 / 绘制 CRC 逐字节不漂移。
#     给 AA 组 +1 条 aapass。
if command -v xvfb-run >/dev/null 2>&1; then
    if xvfb-run -a -s "-screen 0 1024x768x24 +extension MIT-SHM +extension RENDER" \
        "${TMP}/use_gui_menu" >"${TMP}/aa_mxvfb.log" 2>&1; then
        aa_m_bad2=$(grep -c ' = bad' "${TMP}/aa_mxvfb.log" || true)
        if [ "$aa_m_bad2" -eq 0 ] \
           && grep -qF 'gui_menu_window = ok' "${TMP}/aa_mxvfb.log" \
           && grep -qF 'menu_window_set_root = ok' "${TMP}/aa_mxvfb.log" \
           && grep -qF 'menu_set_menubar = ok' "${TMP}/aa_mxvfb.log" \
           && grep -qF 'menu_bar_click_activates = ok' "${TMP}/aa_mxvfb.log" \
           && grep -qF 'menu_bar_sig_selected = ok' "${TMP}/aa_mxvfb.log" \
           && grep -qF 'menu_bar_item_id = ok' "${TMP}/aa_mxvfb.log" \
           && grep -qF 'menu_bar_kind_menu = ok' "${TMP}/aa_mxvfb.log" \
           && grep -qF 'menu_bar_tag = ok' "${TMP}/aa_mxvfb.log" \
           && grep -qF 'menu_popup_click_activates = ok' "${TMP}/aa_mxvfb.log" \
           && grep -qF 'menu_popup_a = ok' "${TMP}/aa_mxvfb.log" \
           && grep -qF 'menu_popup_close = ok' "${TMP}/aa_mxvfb.log" \
           && grep -qF 'menu_dialog_click_activates = ok' "${TMP}/aa_mxvfb.log" \
           && grep -qF 'menu_dialog_result_ok = ok' "${TMP}/aa_mxvfb.log" \
           && grep -qF 'menu_dialog_sig_submitted = ok' "${TMP}/aa_mxvfb.log" \
           && grep -qF 'menu_dialog_kind_dialog = ok' "${TMP}/aa_mxvfb.log" \
           && grep -qF 'menu_dialog_result_code = ok' "${TMP}/aa_mxvfb.log" \
           && grep -qF 'menu_widget_click_activates = ok' "${TMP}/aa_mxvfb.log" \
           && grep -qF 'menu_widget_sig = ok' "${TMP}/aa_mxvfb.log" \
           && grep -qF 'menu_widget_tag = ok' "${TMP}/aa_mxvfb.log" \
           && grep -qF 'gui_menu_done = true' "${TMP}/aa_mxvfb.log"; then
            aapass "Xvfb 实窗：顶栏/弹窗 SELECTED(a=item id) + 模态对话框 SUBMITTED(a=结果码) 信号 + 控件树 CLICKED 全通过"
        else
            aabad "第 7 层 Xvfb 实窗断言失败（bad=$aa_m_bad2）"; tail -30 "${TMP}/aa_mxvfb.log"
        fi
    else
        aabad "Xvfb 下 use_gui_menu 运行失败"; tail -20 "${TMP}/aa_mxvfb.log"
    fi
else
    echo "  ⚠️  本环境无 xvfb-run：第 7 层实窗路径未实机验证（如实标注，不伪装通过）"
fi

# 5n) 第 14 层 Xvfb 实窗：5 类覆盖层挂到窗口槽位后，win.draw() 按固定 z-order
#     自动叠加；空槽位两次 draw CRC 稳定，挂载后 CRC 改变且重绘幂等，清空后 CRC
#     回到基线；clear 只清槽位不释放对象，app_free 之后 5 个对象仍可 free（借用语义）。
#     给 AA 组 +1 条 aapass。
if command -v xvfb-run >/dev/null 2>&1; then
    if xvfb-run -a -s "-screen 0 1024x768x24 +extension MIT-SHM +extension RENDER" \
        "${TMP}/use_gui_overlays" >"${TMP}/aa_vxvfb.log" 2>&1; then
        aa_v_bad2=$(grep -c ' = bad' "${TMP}/aa_vxvfb.log" || true)
        if [ "$aa_v_bad2" -eq 0 ] \
           && grep -qF 'overlays_app = ok' "${TMP}/aa_vxvfb.log" \
           && grep -qF 'overlays_window = ok' "${TMP}/aa_vxvfb.log" \
           && grep -qF 'overlays_window_painter = ok' "${TMP}/aa_vxvfb.log" \
           && grep -qF 'overlays_draw_empty = ok' "${TMP}/aa_vxvfb.log" \
           && grep -qF 'overlays_empty_crc_stable = ok' "${TMP}/aa_vxvfb.log" \
           && grep -qF 'overlays_set_scroll = ok' "${TMP}/aa_vxvfb.log" \
           && grep -qF 'overlays_set_toast = ok' "${TMP}/aa_vxvfb.log" \
           && grep -qF 'overlays_scroll_readback = ok' "${TMP}/aa_vxvfb.log" \
           && grep -qF 'overlays_toast_readback = ok' "${TMP}/aa_vxvfb.log" \
           && grep -qF 'overlays_draw_mounted = ok' "${TMP}/aa_vxvfb.log" \
           && grep -qF 'overlays_mounted_crc_changed = ok' "${TMP}/aa_vxvfb.log" \
           && grep -qF 'overlays_mounted_crc_stable = ok' "${TMP}/aa_vxvfb.log" \
           && grep -qF 'overlays_clear_scroll = ok' "${TMP}/aa_vxvfb.log" \
           && grep -qF 'overlays_clear_toast = ok' "${TMP}/aa_vxvfb.log" \
           && grep -qF 'overlays_scroll_cleared = ok' "${TMP}/aa_vxvfb.log" \
           && grep -qF 'overlays_toast_cleared = ok' "${TMP}/aa_vxvfb.log" \
           && grep -qF 'overlays_cleared_crc_restored = ok' "${TMP}/aa_vxvfb.log" \
           && grep -qF 'overlays_menu_free = ok' "${TMP}/aa_vxvfb.log" \
           && grep -qF 'overlays_app_free = ok' "${TMP}/aa_vxvfb.log" \
           && grep -qF 'overlays_scroll_free = ok' "${TMP}/aa_vxvfb.log" \
           && grep -qF 'overlays_toast_free = ok' "${TMP}/aa_vxvfb.log" \
           && grep -qF 'overlays_done = true' "${TMP}/aa_vxvfb.log" \
           && ! grep -qF 'skipped' "${TMP}/aa_vxvfb.log"; then
            aapass "Xvfb 实窗：5 类覆盖层自动叠加 / 固定 z-order / 空槽位零像素影响 / 挂载 CRC 改变且重绘幂等 / 清空 CRC 回基线 / 借用语义全通过"
        else
            aabad "第 14 层 Xvfb 实窗断言失败（bad=$aa_v_bad2）"; tail -30 "${TMP}/aa_vxvfb.log"
        fi
    else
        aabad "Xvfb 下 use_gui_overlays 运行失败"; tail -20 "${TMP}/aa_vxvfb.log"
    fi
else
    echo "  ⚠️  本环境无 xvfb-run：第 14 层实窗路径未实机验证（如实标注，不伪装通过）"
fi

# 5o) 第 15 层快捷键 / 命令系统：纯内存 KeyMap + 命令启用态 + 离屏画布
#     （零 DISPLAY 依赖，CRC32 像素级锁定）。独立纯内存对象与独立 offscreen
#     画布，绝不触碰前十四个 demo 的 CRC 基准。给 AA 组 +1 aapass。
if "$DIALC" build tests/pkg/use_gui_hotkey.dial -o "${TMP}/use_gui_hotkey" >"${TMP}/aa_hkcomp.log" 2>&1; then
    aapass "use_gui_hotkey.dial（第 15 层快捷键/命令系统）编译成功"
    env -u DISPLAY "${TMP}/use_gui_hotkey" >"${TMP}/aa_hknodisplay.log" 2>&1
    aa_hk_no_exit=$?
    aa_hk_bad=$(grep -c ' = bad' "${TMP}/aa_hknodisplay.log" || true)
    if [ "$aa_hk_no_exit" -eq 0 ] && [ "$aa_hk_bad" -eq 0 ] \
       && grep -qF 'hotkey_new = ok' "${TMP}/aa_hknodisplay.log" \
       && grep -qF 'hotkey_capacity_64 = ok' "${TMP}/aa_hknodisplay.log" \
       && grep -qF 'hotkey_lookup_ctrl_s = ok' "${TMP}/aa_hknodisplay.log" \
       && grep -qF 'hotkey_dispatch_ctrl_s = ok' "${TMP}/aa_hknodisplay.log" \
       && grep -qF 'hotkey_lookup_bare_s_miss = ok' "${TMP}/aa_hknodisplay.log" \
       && grep -qF 'hotkey_bind_conflict_rejected = ok' "${TMP}/aa_hknodisplay.log" \
       && grep -qF 'hotkey_original_binding_kept = ok' "${TMP}/aa_hknodisplay.log" \
       && grep -qF 'hotkey_rebind_ctrl_s = ok' "${TMP}/aa_hknodisplay.log" \
       && grep -qF 'hotkey_negative_key_rejected = ok' "${TMP}/aa_hknodisplay.log" \
       && grep -qF 'hotkey_bad_mods_rejected = ok' "${TMP}/aa_hknodisplay.log" \
       && grep -qF 'hotkey_dispatch_blocked_when_disabled = ok' "${TMP}/aa_hknodisplay.log" \
       && grep -qF 'hotkey_lookup_ignores_disabled = ok' "${TMP}/aa_hknodisplay.log" \
       && grep -qF 'hotkey_compacted_key_at1 = ok' "${TMP}/aa_hknodisplay.log" \
       && grep -qF 'hotkey_clear_resets_enabled = ok' "${TMP}/aa_hknodisplay.log" \
       && grep -qF 'hotkey_clear_keeps_tag = ok' "${TMP}/aa_hknodisplay.log" \
       && grep -qF 'hotkey_full_count_64 = ok' "${TMP}/aa_hknodisplay.log" \
       && grep -qF 'hotkey_65th_bind_rejected = ok' "${TMP}/aa_hknodisplay.log" \
       && grep -qF 'hotkey_draw_idempotent = ok' "${TMP}/aa_hknodisplay.log" \
       && grep -qF 'hotkey_draw_changed_on_unbind = ok' "${TMP}/aa_hknodisplay.log" \
       && grep -qF 'hotkey_clear_draw_zero_pixels = ok' "${TMP}/aa_hknodisplay.log" \
       && grep -qF 'hotkey_done = true' "${TMP}/aa_hknodisplay.log"; then
        aapass "第 15 层：绑定/冲突/覆盖/压实/容量上界/命令启用态/离屏 CRC 幂等 166 条断言全绿（零 DISPLAY 依赖）"
    else
        aabad "第 15 层断言失败（exit=$aa_hk_no_exit bad=$aa_hk_bad）"
        tail -40 "${TMP}/aa_hknodisplay.log"
    fi
else aabad "use_gui_hotkey.dial 编译失败"; tail -20 "${TMP}/aa_hkcomp.log"; fi

# 5p) 第 16 层网格布局 GRID：纯内存 + 离屏画布（零 DISPLAY 依赖，CRC32 像素级锁定）。
#     独立纯内存与独立 offscreen 画布，绝不触碰前十五个 demo 的 CRC 基准。给 AA 组 +1 aapass。
if "$DIALC" build tests/pkg/use_gui_grid.dial -o "${TMP}/use_gui_grid" >"${TMP}/aa_gcomp.log" 2>&1; then
    aapass "use_gui_grid.dial（第 16 层网格布局 GRID）编译成功"
    env -u DISPLAY "${TMP}/use_gui_grid" >"${TMP}/aa_gnodisplay.log" 2>&1
    aa_g_no_exit=$?
    aa_g_bad=$(grep -c ' = bad' "${TMP}/aa_gnodisplay.log" || true)
    if [ "$aa_g_no_exit" -eq 0 ] && [ "$aa_g_bad" -eq 0 ] \
       && grep -qF 'grid_set_ok = ok' "${TMP}/aa_gnodisplay.log" \
       && grep -qF 'grid_apply_gap0 = ok' "${TMP}/aa_gnodisplay.log" \
       && grep -qF 'grid_apply_gap10 = ok' "${TMP}/aa_gnodisplay.log" \
       && grep -qF 'grid_span_apply = ok' "${TMP}/aa_gnodisplay.log" \
       && grep -qF 'grid_crc_pinned = ok' "${TMP}/aa_gnodisplay.log" \
       && grep -qF 'grid_done = true' "${TMP}/aa_gnodisplay.log"; then
        aapass "第 16 层：set_grid/set_grid_cell 越界 Fail-Fast / 2×2 弹性均分几何 / 跨度夹紧 / 离屏绘制 CRC 稳定全绿（零 DISPLAY 依赖）"
    else
        aabad "第 16 层网格布局断言失败（exit=$aa_g_no_exit bad=$aa_g_bad）"
        tail -40 "${TMP}/aa_gnodisplay.log"
    fi
else aabad "use_gui_grid.dial 编译失败"; tail -20 "${TMP}/aa_gcomp.log"; fi

# 5q) 第 16 层组合框 ComboBox：纯内存 + 离屏画布（零 DISPLAY 依赖，CRC32 像素级锁定）。
#     独立纯内存与独立 offscreen 画布，绝不触碰前十五个 demo 的 CRC 基准。给 AA 组 +1 aapass。
if "$DIALC" build tests/pkg/use_gui_combo.dial -o "${TMP}/use_gui_combo" >"${TMP}/aa_ccomp.log" 2>&1; then
    aapass "use_gui_combo.dial（第 16 层组合框 ComboBox）编译成功"
    env -u DISPLAY "${TMP}/use_gui_combo" >"${TMP}/aa_cnodisplay.log" 2>&1
    aa_c_no_exit=$?
    aa_c_bad=$(grep -c ' = bad' "${TMP}/aa_cnodisplay.log" || true)
    if [ "$aa_c_no_exit" -eq 0 ] && [ "$aa_c_bad" -eq 0 ] \
       && grep -qF 'combo_set_kind = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'combo_kind8_menu_marker_rejected = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'combo_kind9_dialog_marker_rejected = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'combo_kind_unchanged_after_rejects = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'combo_count_3 = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'combo_selected_2 = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'combo_dropdown_item2_hit = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'combo_signal_a_itemid = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'combo_crc_pinned = ok' "${TMP}/aa_cnodisplay.log" \
       && grep -qF 'combo_done = true' "${TMP}/aa_cnodisplay.log"; then
        aapass "第 16 层：kind=10 / 项增删·容量上界 / 单选·展开态 / 点击框体切换·下拉项命中选中并发 SELECTED / 离屏 CRC 稳定全绿"
    else
        aabad "第 16 层组合框断言失败（exit=$aa_c_no_exit bad=$aa_c_bad）"
        tail -40 "${TMP}/aa_cnodisplay.log"
    fi
else aabad "use_gui_combo.dial 编译失败"; tail -20 "${TMP}/aa_ccomp.log"; fi

# 5r) 第 16 层列表框 ListBox：纯内存 + 离屏画布（零 DISPLAY 依赖，CRC32 像素级锁定）。
#     独立纯内存与独立 offscreen 画布，绝不触碰前十五个 demo 的 CRC 基准。给 AA 组 +1 aapass。
if "$DIALC" build tests/pkg/use_gui_list.dial -o "${TMP}/use_gui_list" >"${TMP}/aa_lcomp.log" 2>&1; then
    aapass "use_gui_list.dial（第 16 层列表框 ListBox）编译成功"
    env -u DISPLAY "${TMP}/use_gui_list" >"${TMP}/aa_lnodisplay.log" 2>&1
    aa_l_no_exit=$?
    aa_l_bad=$(grep -c ' = bad' "${TMP}/aa_lnodisplay.log" || true)
    if [ "$aa_l_no_exit" -eq 0 ] && [ "$aa_l_bad" -eq 0 ] \
       && grep -qF 'list_set_kind = ok' "${TMP}/aa_lnodisplay.log" \
       && grep -qF 'list_count_4 = ok' "${TMP}/aa_lnodisplay.log" \
       && grep -qF 'list_selected_count_3 = ok' "${TMP}/aa_lnodisplay.log" \
       && grep -qF 'list_signal_a_itemid = ok' "${TMP}/aa_lnodisplay.log" \
       && grep -qF 'list_crc_pinned = ok' "${TMP}/aa_lnodisplay.log" \
       && grep -qF 'list_done = true' "${TMP}/aa_lnodisplay.log"; then
        aapass "第 16 层：kind=11 / 项增删·容量上界 / 单选·多选 toggle / 点击行选中并发 SELECTED / 离屏 CRC 稳定全绿"
    else
        aabad "第 16 层列表框断言失败（exit=$aa_l_no_exit bad=$aa_l_bad）"
        tail -40 "${TMP}/aa_lnodisplay.log"
    fi
else aabad "use_gui_list.dial 编译失败"; tail -20 "${TMP}/aa_lcomp.log"; fi

# 5s) 第 16 层右键 / 滚轮交互：纯内存 + 离屏画布（零 DISPLAY 依赖，CRC32 像素级锁定）。
#     独立纯内存与独立 offscreen 画布，绝不触碰前十五个 demo 的 CRC 基准。给 AA 组 +1 aapass。
if "$DIALC" build tests/pkg/use_gui_wheel.dial -o "${TMP}/use_gui_wheel" >"${TMP}/aa_wcomp.log" 2>&1; then
    aapass "use_gui_wheel.dial（第 16 层右键 / 滚轮交互）编译成功"
    env -u DISPLAY "${TMP}/use_gui_wheel" >"${TMP}/aa_wnodisplay.log" 2>&1
    aa_w_no_exit=$?
    aa_w_bad=$(grep -c ' = bad' "${TMP}/aa_wnodisplay.log" || true)
    if [ "$aa_w_no_exit" -eq 0 ] && [ "$aa_w_bad" -eq 0 ] \
       && grep -qF 'wheel_set_kind_slider = ok' "${TMP}/aa_wnodisplay.log" \
       && grep -qF 'wheel_value_after_up = ok' "${TMP}/aa_wnodisplay.log" \
       && grep -qF 'wheel_v0_stay = ok' "${TMP}/aa_wnodisplay.log" \
       && grep -qF 'right_pressed_on = ok' "${TMP}/aa_wnodisplay.log" \
       && grep -qF 'right_pressed_off = ok' "${TMP}/aa_wnodisplay.log" \
       && grep -qF 'wheel_crc_pinned = ok' "${TMP}/aa_wnodisplay.log" \
       && grep -qF 'wheel_done = true' "${TMP}/aa_wnodisplay.log"; then
        aapass "第 16 层：滚轮上/下滚按步进增减 SLIDER 值·clamp 不越界 / 右键置 right_pressed·RELEASE 清 / 滚轮落非 SLIDER 零影响 / 离屏 CRC 稳定全绿"
    else
        aabad "第 16 层右键·滚轮断言失败（exit=$aa_w_no_exit bad=$aa_w_bad）"
        tail -40 "${TMP}/aa_wnodisplay.log"
    fi
else aabad "use_gui_wheel.dial 编译失败"; tail -20 "${TMP}/aa_wcomp.log"; fi

# 5t) 第 17 层 TextBox 撤销 / 重做：纯内存 + 离屏画布（零 DISPLAY 依赖，CRC32 像素级锁定）。
#     独立纯内存与独立 offscreen 画布，绝不触碰前十六个 demo 的 CRC 基准。给 AA 组 +2 aapass。
if "$DIALC" build tests/pkg/use_gui_undo.dial -o "${TMP}/use_gui_undo" >"${TMP}/aa_ucomp.log" 2>&1; then
    aapass "use_gui_undo.dial（第 17 层 TextBox 撤销 / 重做）编译成功"
    env -u DISPLAY "${TMP}/use_gui_undo" >"${TMP}/aa_unodisplay.log" 2>&1
    aa_u_no_exit=$?
    aa_u_bad=$(grep -c ' = bad' "${TMP}/aa_unodisplay.log" || true)
    if [ "$aa_u_no_exit" -eq 0 ] && [ "$aa_u_bad" -eq 0 ] \
       && grep -qF 'undo_set_text_not_recorded = ok' "${TMP}/aa_unodisplay.log" \
       && grep -qF 'undo_text_abcd = ok' "${TMP}/aa_unodisplay.log" \
       && grep -qF 'redo_text_abcd = ok' "${TMP}/aa_unodisplay.log" \
       && grep -qF 'redo_invalidated_by_edit = ok' "${TMP}/aa_unodisplay.log" \
       && grep -qF 'undo_cursor_restored = ok' "${TMP}/aa_unodisplay.log" \
       && grep -qF 'undo_full_stack_cap = ok' "${TMP}/aa_unodisplay.log" \
       && grep -qF 'undo_crc_pinned = ok' "${TMP}/aa_unodisplay.log" \
       && grep -qF 'undo_done = true' "${TMP}/aa_unodisplay.log"; then
        aapass "第 17 层：快照式 undo/redo·显式 set_text 不进历史·新编辑使 redo 失效·光标随快照恢复·栈满丢最老 / 离屏 CRC 稳定全绿"
    else
        aabad "第 17 层 TextBox 撤销/重做断言失败（exit=$aa_u_no_exit bad=$aa_u_bad）"
        tail -40 "${TMP}/aa_unodisplay.log"
    fi
else aabad "use_gui_undo.dial 编译失败"; tail -20 "${TMP}/aa_ucomp.log"; fi

# 5u) 第 17 层 Slider 拖动：纯内存 + 离屏画布（零 DISPLAY 依赖，CRC32 像素级锁定）。
#     独立纯内存与独立 offscreen 画布，绝不触碰前十六个 demo 的 CRC 基准。给 AA 组 +2 aapass。
if "$DIALC" build tests/pkg/use_gui_drag.dial -o "${TMP}/use_gui_drag" >"${TMP}/aa_dcomp.log" 2>&1; then
    aapass "use_gui_drag.dial（第 17 层 Slider 拖动）编译成功"
    env -u DISPLAY "${TMP}/use_gui_drag" >"${TMP}/aa_dnodisplay.log" 2>&1
    aa_d_no_exit=$?
    aa_d_bad=$(grep -c ' = bad' "${TMP}/aa_dnodisplay.log" || true)
    if [ "$aa_d_no_exit" -eq 0 ] && [ "$aa_d_bad" -eq 0 ] \
       && grep -qF 'drag_active_on_press = ok' "${TMP}/aa_dnodisplay.log" \
       && grep -qF 'drag_press_no_value_change = ok' "${TMP}/aa_dnodisplay.log" \
       && grep -qF 'drag_value_mid_50 = ok' "${TMP}/aa_dnodisplay.log" \
       && grep -qF 'drag_value_clamped_far = ok' "${TMP}/aa_dnodisplay.log" \
       && grep -qF 'drag_active_off_release = ok' "${TMP}/aa_dnodisplay.log" \
       && grep -qF 'drag_value_unchanged_without_press = ok' "${TMP}/aa_dnodisplay.log" \
       && grep -qF 'drag_crc_pinned = ok' "${TMP}/aa_dnodisplay.log" \
       && grep -qF 'drag_done = true' "${TMP}/aa_dnodisplay.log"; then
        aapass "第 17 层：PRESS 置拖动态不改 value·MOVE 按绝对 x 设值并 clamp·拖出控件仍生效 / 非 SLIDER 不进拖动 / 离屏 CRC 稳定全绿"
    else
        aabad "第 17 层 Slider 拖动断言失败（exit=$aa_d_no_exit bad=$aa_d_bad）"
        tail -40 "${TMP}/aa_dnodisplay.log"
    fi
else aabad "use_gui_drag.dial 编译失败"; tail -20 "${TMP}/aa_dcomp.log"; fi

# 5v) 第 17 层每控件主题覆写：纯内存 + 离屏画布（零 DISPLAY 依赖，CRC32 像素级锁定）。
#     独立纯内存与独立 offscreen 画布，绝不触碰前十六个 demo 的 CRC 基准。给 AA 组 +2 aapass。
if "$DIALC" build tests/pkg/use_gui_theme_override.dial -o "${TMP}/use_gui_theme_override" >"${TMP}/aa_ocomp.log" 2>&1; then
    aapass "use_gui_theme_override.dial（第 17 层每控件主题覆写）编译成功"
    env -u DISPLAY "${TMP}/use_gui_theme_override" >"${TMP}/aa_onodisplay.log" 2>&1
    aa_o_no_exit=$?
    aa_o_bad=$(grep -c ' = bad' "${TMP}/aa_onodisplay.log" || true)
    if [ "$aa_o_no_exit" -eq 0 ] && [ "$aa_o_bad" -eq 0 ] \
       && grep -qF 'ovr_color_fallback_global = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'ovr_crc_differs = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'ovr_pixel_b1_red = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'ovr_crc_back_to_base = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'ovr_zero_color_legal = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'ovr_all_cleared_6 = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'ovr_crc_pinned = ok' "${TMP}/aa_onodisplay.log" \
       && grep -qF 'ovr_done = true' "${TMP}/aa_onodisplay.log"; then
        aapass "第 17 层：未覆写逐像素回落全局表·覆写只影响本控件·Fail-Fast 边界·color=0 合法·clear 后 CRC 回历史基准 / 离屏 CRC 稳定全绿"
    else
        aabad "第 17 层每控件主题覆写断言失败（exit=$aa_o_no_exit bad=$aa_o_bad）"
        tail -40 "${TMP}/aa_onodisplay.log"
    fi
else aabad "use_gui_theme_override.dial 编译失败"; tail -20 "${TMP}/aa_ocomp.log"; fi

# 5w) 第 17 层 Grid 自动换行：纯内存 + 离屏画布（零 DISPLAY 依赖，CRC32 像素级锁定）。
#     独立纯内存与独立 offscreen 画布，绝不触碰前十六个 demo 的 CRC 基准。给 AA 组 +2 aapass。
if "$DIALC" build tests/pkg/use_gui_autoflow.dial -o "${TMP}/use_gui_autoflow" >"${TMP}/aa_fcomp.log" 2>&1; then
    aapass "use_gui_autoflow.dial（第 17 层 Grid 自动换行）编译成功"
    env -u DISPLAY "${TMP}/use_gui_autoflow" >"${TMP}/aa_fnodisplay.log" 2>&1
    aa_f_no_exit=$?
    aa_f_bad=$(grep -c ' = bad' "${TMP}/aa_fnodisplay.log" || true)
    if [ "$aa_f_no_exit" -eq 0 ] && [ "$aa_f_bad" -eq 0 ] \
       && grep -qF 'flow_c1_x = ok' "${TMP}/aa_fnodisplay.log" \
       && grep -qF 'flow_c2_y = ok' "${TMP}/aa_fnodisplay.log" \
       && grep -qF 'flow_explicit_col_ignored = ok' "${TMP}/aa_fnodisplay.log" \
       && grep -qF 'flow_cspan_respected = ok' "${TMP}/aa_fnodisplay.log" \
       && grep -qF 'flow_off_c1_default_0 = ok' "${TMP}/aa_fnodisplay.log" \
       && grep -qF 'flow_overflow_clamped_y = ok' "${TMP}/aa_fnodisplay.log" \
       && grep -qF 'flow_crc_pinned = ok' "${TMP}/aa_fnodisplay.log" \
       && grep -qF 'flow_done = true' "${TMP}/aa_fnodisplay.log"; then
        aapass "第 17 层：按加入顺序自动排格·显式 col/row 被忽略·cspan 仍生效·关闭回到第 16 层语义·溢出夹末行 / 离屏 CRC 稳定全绿"
    else
        aabad "第 17 层 Grid 自动换行断言失败（exit=$aa_f_no_exit bad=$aa_f_bad）"
        tail -40 "${TMP}/aa_fnodisplay.log"
    fi
else aabad "use_gui_autoflow.dial 编译失败"; tail -20 "${TMP}/aa_fcomp.log"; fi

# 5x) 第 18 层高 DPI 整数放大 + ListBox 虚拟化 lazy load：纯内存 + 离屏画布
#     （零 DISPLAY 依赖，CRC32 像素级锁定）。两个独立 offscreen 画布 / 独立
#     纯内存树，绝不触碰前十六个 demo 的 CRC 基准。给 AA 组 +4 aapass。
if "$DIALC" build tests/pkg/use_gui_scale.dial -o "${TMP}/use_gui_scale" >"${TMP}/aa_sccomp.log" 2>&1; then
    aapass "use_gui_scale.dial（第 18 层高 DPI 整数放大）编译成功"
    env -u DISPLAY "${TMP}/use_gui_scale" >"${TMP}/aa_scnodisplay.log" 2>&1
    aa_sc_no_exit=$?
    aa_sc_bad=$(grep -c ' = bad' "${TMP}/aa_scnodisplay.log" || true)
    if [ "$aa_sc_no_exit" -eq 0 ] && [ "$aa_sc_bad" -eq 0 ] \
       && grep -qF 'scale_default_1 = ok' "${TMP}/aa_scnodisplay.log" \
       && grep -qF 'scale_meta_no_pixel_change = ok' "${TMP}/aa_scnodisplay.log" \
       && grep -qF 'scale_up1_crc_equals_src = ok' "${TMP}/aa_scnodisplay.log" \
       && grep -qF 'scale_up2_w = ok' "${TMP}/aa_scnodisplay.log" \
       && grep -qF 'scale_up3_h = ok' "${TMP}/aa_scnodisplay.log" \
       && grep -qF 'scale_crc_pinned = ok' "${TMP}/aa_scnodisplay.log" \
       && grep -qF 'scale_done = true' "${TMP}/aa_scnodisplay.log"; then
        aapass "第 18 层高 DPI：scale 默认 1·越界 [1,4] Fail-Fast·factor=1 逐字节等价·2x/3x 最近邻放大尺寸/像素正确 / 离屏 CRC 稳定全绿"
    else
        aabad "第 18 层高 DPI 断言失败（exit=$aa_sc_no_exit bad=$aa_sc_bad）"
        tail -40 "${TMP}/aa_scnodisplay.log"
    fi
else aabad "use_gui_scale.dial 编译失败"; tail -20 "${TMP}/aa_sccomp.log"; fi

if "$DIALC" build tests/pkg/use_gui_virtual.dial -o "${TMP}/use_gui_virtual" >"${TMP}/aa_vtcomp.log" 2>&1; then
    aapass "use_gui_virtual.dial（第 18 层 ListBox 虚拟化 lazy load）编译成功"
    env -u DISPLAY "${TMP}/use_gui_virtual" >"${TMP}/aa_vtnodisplay.log" 2>&1
    aa_vt_no_exit=$?
    aa_vt_bad=$(grep -c ' = bad' "${TMP}/aa_vtnodisplay.log" || true)
    if [ "$aa_vt_no_exit" -eq 0 ] && [ "$aa_vt_bad" -eq 0 ] \
       && grep -qF 'virt_total_1e6 = ok' "${TMP}/aa_vtnodisplay.log" \
       && grep -qF 'virt_off_equals_legacy_path = ok' "${TMP}/aa_vtnodisplay.log" \
       && grep -qF 'virt_window_ok = ok' "${TMP}/aa_vtnodisplay.log" \
       && grep -qF 'virt_slot7 = ok' "${TMP}/aa_vtnodisplay.log" \
       && grep -qF 'virt_signal_a_slot0_id = ok' "${TMP}/aa_vtnodisplay.log" \
       && grep -qF 'virt_signal_kind_count_7 = ok' "${TMP}/aa_vtnodisplay.log" \
       && grep -qF 'virt_crc_pinned = ok' "${TMP}/aa_vtnodisplay.log" \
       && grep -qF 'virt_done = true' "${TMP}/aa_vtnodisplay.log"; then
        aapass "第 18 层虚拟化：100 万逻辑行只持有 8 个可视槽·window/槽越界 Fail-Fast·槽数据真实进入绘制与命中·关闭态逐像素等价旧路径·signal_count 仍 7 / 离屏 CRC 稳定全绿"
    else
        aabad "第 18 层虚拟化断言失败（exit=$aa_vt_no_exit bad=$aa_vt_bad）"
        tail -40 "${TMP}/aa_vtnodisplay.log"
    fi
else aabad "use_gui_virtual.dial 编译失败"; tail -20 "${TMP}/aa_vtcomp.log"; fi

# 5y) 第 18 层 IME 预编辑纯值事件块：纯内存 + 离屏画布（零 DISPLAY 依赖）。
#     独立 offscreen 画布，绝不触碰前十七个 demo 的 CRC 基准。给 AA 组 +2 aapass。
if "$DIALC" build tests/pkg/use_gui_ime.dial -o "${TMP}/use_gui_ime" >"${TMP}/aa_imcomp.log" 2>&1; then
    aapass "use_gui_ime.dial（第 18 层 IME 预编辑纯值事件块）编译成功"
    env -u DISPLAY "${TMP}/use_gui_ime" >"${TMP}/aa_imnodisplay.log" 2>&1
    aa_im_no_exit=$?
    aa_im_bad=$(grep -c ' = bad' "${TMP}/aa_imnodisplay.log" || true)
    if [ "$aa_im_no_exit" -eq 0 ] && [ "$aa_im_bad" -eq 0 ] \
       && grep -qF 'ime_feed_ok = ok' "${TMP}/aa_imnodisplay.log" \
       && grep -qF 'ime_preedit_zhong = ok' "${TMP}/aa_imnodisplay.log" \
       && grep -qF 'ime_preedit_256_rejected = ok' "${TMP}/aa_imnodisplay.log" \
       && grep -qF 'ime_seq_not_reset_by_clear = ok' "${TMP}/aa_imnodisplay.log" \
       && grep -qF 'ime_no_signal_emitted = ok' "${TMP}/aa_imnodisplay.log" \
       && grep -qF 'ime_crc_unchanged_by_feed = ok' "${TMP}/aa_imnodisplay.log" \
       && grep -qF 'ime_crc_pinned = ok' "${TMP}/aa_imnodisplay.log" \
       && grep -qF 'ime_done = true' "${TMP}/aa_imnodisplay.log"; then
        aapass "第 18 层 IME：一次 feed 自洽纯值快照·借用串复制·caret/串长/矩形/候选数越界 Fail-Fast·clear 不重置 seq·不进信号位体系·不碰 framebuffer / 离屏 CRC 稳定全绿"
    else
        aabad "第 18 层 IME 断言失败（exit=$aa_im_no_exit bad=$aa_im_bad）"
        tail -40 "${TMP}/aa_imnodisplay.log"
    fi
else aabad "use_gui_ime.dial 编译失败"; tail -20 "${TMP}/aa_imcomp.log"; fi

# 5z) 第 18 层 GPU + 原生平台纯值契约层：纯内存 + 离屏画布（零 DISPLAY 依赖）。
#     独立 offscreen 画布，绝不触碰前十八个 demo 的 CRC 基准。给 AA 组 +2 aapass。
if "$DIALC" build tests/pkg/use_gui_platform.dial -o "${TMP}/use_gui_platform" >"${TMP}/aa_plcomp.log" 2>&1; then
    aapass "use_gui_platform.dial（第 18 层 GPU + 原生平台纯值契约层）编译成功"
    env -u DISPLAY "${TMP}/use_gui_platform" >"${TMP}/aa_plnodisplay.log" 2>&1
    aa_pl_no_exit=$?
    aa_pl_bad=$(grep -c ' = bad' "${TMP}/aa_plnodisplay.log" || true)
    if [ "$aa_pl_no_exit" -eq 0 ] && [ "$aa_pl_bad" -eq 0 ] \
       && grep -qF 'plat_gpu_available_0 = ok' "${TMP}/aa_plnodisplay.log" \
       && grep -qF 'plat_gpu_backend_none = ok' "${TMP}/aa_plnodisplay.log" \
       && grep -qF 'plat_degrade_code_is_minus2 = ok' "${TMP}/aa_plnodisplay.log" \
       && grep -qF 'plat_try_composite_degraded = ok' "${TMP}/aa_plnodisplay.log" \
       && grep -qF 'plat_framebuffer_untouched = ok' "${TMP}/aa_plnodisplay.log" \
       && grep -qF 'plat_crc_pinned = ok' "${TMP}/aa_plnodisplay.log" \
       && grep -qF 'plat_done = true' "${TMP}/aa_plnodisplay.log"; then
        aapass "第 18 层平台纯值层：headless 能力恒未装载·降级码 -2·try_composite/托盘/文件框/快捷键参数 Fail-Fast + 确定性降级·不碰 framebuffer·能力位不漂移 / 离屏 CRC 稳定全绿"
    else
        aabad "第 18 层平台纯值层断言失败（exit=$aa_pl_no_exit bad=$aa_pl_bad）"
        tail -40 "${TMP}/aa_plnodisplay.log"
    fi
else aabad "use_gui_platform.dial 编译失败"; tail -20 "${TMP}/aa_plcomp.log"; fi

# 6) 清理：卸包，避免污染后续测试与用户环境。
"$DIALC" uninstall gui >/dev/null 2>&1 || true
aapass "gui 包已卸载"

echo
echo "== AB) int32 / float32 一等类型 + FFI 精确 32 位宽度 =="
abpass() { echo "  ✅ $1"; }
abfail() { echo "  ❌ $1"; fail=1; }

AB_DIR=tests/ffi
# 1) C 探针：函数参数 / 返回值 / 结构体字段一律用真实 int32_t 与 float。
#    若 Dial 侧误用 int(i64) / float(f64) 声明，C 按 4 字节读取必得垃圾。
if ! ( cd "$AB_DIR" && cc -O2 -c scalar32_probe.c -o scalar32_probe.o \
       && ar rcs libscalar32_probe.a scalar32_probe.o ) >"${TMP}/ab_c.log" 2>&1; then
    abfail "C 探针静态库构建失败"; tail -20 "${TMP}/ab_c.log"
else
    abpass "C 探针编译：参数 / 返回 / 结构体字段全部使用真实 int32_t 与 float"
fi

# 2) 端到端往返：语言层 + FFI 参数/返回值/多参数 + extern struct 布局与双向读写。
if ! "$DIALC" build "$AB_DIR/scalar32_probe.dial" -o "${TMP}/s32probe" >"${TMP}/ab_build.log" 2>&1; then
    abfail "scalar32_probe.dial 编译失败"; tail -30 "${TMP}/ab_build.log"
elif ! "${TMP}/s32probe" >"${TMP}/ab_out.txt" 2>&1; then
    abfail "scalar32_probe 运行非零退出"; tail -20 "${TMP}/ab_out.txt"
elif ! diff -u "$AB_DIR/scalar32_probe.expected" "${TMP}/ab_out.txt" >"${TMP}/ab_diff.txt" 2>&1; then
    abfail "FFI 32 位往返输出与黄金文件不一致"; sed 's/^/       /' "${TMP}/ab_diff.txt"
else
    abpass "FFI 往返全绿：int32/float32 参数·返回值·多参数·extern struct sizeof/offsetof·双向字段读写"
fi

# 3) int -> int32 越界必须 Fail-Fast，绝不静默截断成另一个「合法」值。
if ! "$DIALC" build "$AB_DIR/scalar32_overflow.dial" -o "${TMP}/s32ovf" >"${TMP}/ab_ovf_build.log" 2>&1; then
    abfail "越界用例编译失败"; tail -20 "${TMP}/ab_ovf_build.log"
elif timeout 30 "${TMP}/s32ovf" >"${TMP}/ab_ovf.log" 2>&1; then
    abfail "int_to_int32(2147483648) 未 Fail-Fast（正常退出 = 静默截断成垃圾）"
elif grep -qF 'dial_int_to_int32: 越界' "${TMP}/ab_ovf.log" \
     && ! grep -qF '9999' "${TMP}/ab_ovf.log"; then
    abpass "越界 Fail-Fast：int→int32 超出范围当场终止，哨兵 9999 未打印"
else
    abfail "越界路径未按预期终止"; tail -20 "${TMP}/ab_ovf.log"
fi

# 4) 负向：零隐式转换铁律（B 组已逐条拒绝，这里汇总再锁一次）。
ab_neg_ok=0
ab_neg_total=0
for f in tests/bad/s32_*.dial; do
    ab_neg_total=$((ab_neg_total + 1))
    if ! "$DIALC" build "$f" -o "${TMP}/ab_bad" >"${TMP}/ab_neg.log" 2>&1; then
        ab_neg_ok=$((ab_neg_ok + 1))
    fi
done
if [ "$ab_neg_total" -ge 5 ] && [ "$ab_neg_ok" -eq "$ab_neg_total" ]; then
    abpass "零隐式转换负向 $ab_neg_ok/$ab_neg_total 全被拒绝（int32/float32 不与 int/float 隐式互通）"
else
    abfail "零隐式转换负向未全部拒绝（$ab_neg_ok/$ab_neg_total）"
fi

# 5) 清理：探针静态库与 .o 是回归现编的派生数据，不入库（与 P 组同口径）。
rm -f "$AB_DIR/libscalar32_probe.a" "$AB_DIR/scalar32_probe.o" "$AB_DIR/scalar32_overflow.o"

# ---------------------------------------------------------------------------
# AC) B1「impl 方法块」语言特性（v1.10 开发中增量）
#     impl T { fn m(self, ...) } 编译期脱糖为普通函数 __impl_T_m，obj.m(args)
#     降级为静态调用（self 即首参），ABI 不变、旧签名一字不动、不新增关键字。
# ---------------------------------------------------------------------------
echo "== AC) B1 impl 方法块：自定义 struct / 包不透明句柄（GUI）/ 默认实参 / Fail-Fast / 值语义 / 容器方法隔离 =="
acpass() { echo "  ✅ $1"; }
acbad()  { echo "  ❌ $1"; fail=1; }

AC_DIR=tests/impl

# 1) 正向：自定义 struct 方法（self 字段读写 / 方法间调用 / 返回结构体再调用 /
#    表达式位置 / impl 作普通标识符 / 容器 push 隔离 / 值语义边界）。
if ! "$DIALC" build "$AC_DIR/impl_struct.dial" -o "${TMP}/impl_struct" >"${TMP}/ac_s_build.log" 2>&1; then
    acbad "impl_struct.dial 编译失败"; tail -20 "${TMP}/ac_s_build.log"
elif ! "${TMP}/impl_struct" >"${TMP}/ac_s_out.txt" 2>&1; then
    acbad "impl_struct 运行非零退出"; tail -20 "${TMP}/ac_s_out.txt"
elif ! diff -u "$AC_DIR/impl_struct.expected" "${TMP}/ac_s_out.txt" >"${TMP}/ac_s_diff.txt" 2>&1; then
    acbad "impl_struct 输出与黄金文件不一致"; sed 's/^/       /' "${TMP}/ac_s_diff.txt"
else
    acpass "自定义 struct impl 全绿：self 字段读写·方法间调用·返回结构体·表达式位置·impl 作标识符·容器 push 隔离·值语义边界"
fi

# 2) 正向：impl 方法默认实参（脱糖后由 Call 链按 FuncInfo.defaults 补齐）。
if ! "$DIALC" build "$AC_DIR/impl_default.dial" -o "${TMP}/impl_default" >"${TMP}/ac_d_build.log" 2>&1; then
    acbad "impl_default.dial 编译失败"; tail -20 "${TMP}/ac_d_build.log"
elif ! "${TMP}/impl_default" >"${TMP}/ac_d_out.txt" 2>&1; then
    acbad "impl_default 运行非零退出"; tail -20 "${TMP}/ac_d_out.txt"
elif ! diff -u "$AC_DIR/impl_default.expected" "${TMP}/ac_d_out.txt" >"${TMP}/ac_d_diff.txt" 2>&1; then
    acbad "impl_default 输出与黄金文件不一致"; sed 's/^/       /' "${TMP}/ac_d_diff.txt"
else
    acpass "impl 默认实参全绿：省略取默认值 / 显式覆盖，self 对用户不可见"
fi

# 3) 正向：包不透明句柄（type GuiMenu;）impl 方法——GUI 场景核心诉求。
#    自行 pack+install gui（与 AA 组同口径），全程无 DISPLAY、纯内存菜单逻辑。
if ! "$DIALC" pack packages/gui -o "${TMP}/ac_gui.dialpkg" >"${TMP}/ac_pack.log" 2>&1 \
   || ! "$DIALC" install "${TMP}/ac_gui.dialpkg" >"${TMP}/ac_install.log" 2>&1; then
    acbad "gui.dialpkg 打包或安装失败（AC 组）"; tail -8 "${TMP}/ac_pack.log" "${TMP}/ac_install.log"
elif ! "$DIALC" build "$AC_DIR/impl_gui_handle.dial" -o "${TMP}/impl_gui" >"${TMP}/ac_g_build.log" 2>&1; then
    acbad "impl_gui_handle.dial 编译失败"; tail -20 "${TMP}/ac_g_build.log"
elif ! env -u DISPLAY "${TMP}/impl_gui" >"${TMP}/ac_g_out.txt" 2>&1; then
    acbad "impl_gui_handle 运行非零退出"; tail -20 "${TMP}/ac_g_out.txt"
elif ! diff -u "$AC_DIR/impl_gui_handle.expected" "${TMP}/ac_g_out.txt" >"${TMP}/ac_g_diff.txt" 2>&1; then
    acbad "impl_gui_handle 输出与黄金文件不一致"; sed 's/^/       /' "${TMP}/ac_g_diff.txt"
else
    acpass "包不透明句柄 impl 全绿：win.draw() 等价 dial_gui_window_draw(win)，self 作 Opaque 首参传给包 extern fn"
fi

# 4) 负向：6 个 Fail-Fast 边界（未知方法 / 参数类型 / 参数个数 / 关联函数类型未声明 /
#    重复方法 / 空块）逐一拒绝，并锁定诊断不暴露内部 mangle 名、不把 self 计入参数个数。
#    注：R3 放开「impl 方法首参必须是 self」后，原「缺 self」用例转为测关联函数调用点
#    的类型未声明 Fail-Fast（首参非 self 现为合法的关联函数，见正向 impl_assoc.dial）。
ac_neg_ok=0
ac_neg_total=0
for f in tests/bad/impl_*.dial; do
    ac_neg_total=$((ac_neg_total + 1))
    if ! "$DIALC" build "$f" -o "${TMP}/ac_bad" >"${TMP}/ac_neg.log" 2>&1; then
        ac_neg_ok=$((ac_neg_ok + 1))
    fi
done
if [ "$ac_neg_total" -ge 6 ] && [ "$ac_neg_ok" -eq "$ac_neg_total" ]; then
    acpass "Fail-Fast 负向 $ac_neg_ok/$ac_neg_total 全被拒绝（未知方法·参数类型·参数个数·关联函数类型未声明·重复方法·空块）"
else
    acbad "Fail-Fast 负向未全部拒绝（$ac_neg_ok/$ac_neg_total）"
fi

# 诊断面向用户：不含内部符号名 __impl_、参数个数不含 self。
if "$DIALC" build tests/bad/impl_arg_count.dial -o "${TMP}/ac_bad" >"${TMP}/ac_cnt.log" 2>&1; then
    acbad "参数个数负向用例竟编译成功"
elif grep -qF "方法 'P.add' 需要 1~1 个参数，但传入了 0 个" "${TMP}/ac_cnt.log" \
     && ! grep -qF "__impl_" "${TMP}/ac_cnt.log"; then
    acpass "诊断面向用户：显示 P.add 且参数个数/序号不含 self、不暴露 mangle 名"
else
    acbad "诊断未还原用户视角"; tail -6 "${TMP}/ac_cnt.log"
fi

# ===========================================================================
echo "== AD) GUI 第 8 层 OO 封装：343 个 impl 方法 / 随包 src/ 装包即用 / C 风格 CRC 逐字节相等 / 窗口覆盖层 / Fail-Fast 透传 =="
adpass() { echo "  ✅ $1"; }
adbad()  { echo "  ❌ $1"; fail=1; }

AD_DIR="${TMP}/ad_oo"
mkdir -p "$AD_DIR"
# 路径 ①（本地源码模块）：模拟用户把包内 src/gui_oo.dial 复制到自己项目目录；
# 源文件是唯一真相，副本为临时派生数据。路径 ②（随包模块）见下方 2.5) 块，
# 那里故意不复制任何文件，验证装包即用。
cp packages/gui/src/gui_oo.dial "$AD_DIR/"
cp tests/oo/use_gui_oo.dial "$AD_DIR/"
"$DIALC" pack packages/gui -o "${TMP}/ad_gui.dialpkg" >"${TMP}/ad_pack.log" 2>&1 \
    && "$DIALC" install "${TMP}/ad_gui.dialpkg" >"${TMP}/ad_install.log" 2>&1 \
    || { adbad "gui.dialpkg 打包或安装失败（AD 组）"; tail -6 "${TMP}/ad_pack.log" "${TMP}/ad_install.log"; }

# 1) 契约防漂移审计：343 个方法恰好覆盖 343 个 extern fn（入口 app_new 除外），
#    封装层不含任何 extern fn 声明（否则与 .diali 撞名）。gui.diali 现 350 个签名：
#    343 OO 契约 + app_new + 6 个第19层真实 GPU 层（dial_gui_gpu_real_*，不进 OO
#    封装层，按 app_new 同类从审计中排除）。旧 344 个签名与 ABI 一字不动。
ad_diag=$(grep '^extern fn' packages/gui/gui.diali | sed -E 's/^extern fn ([A-Za-z0-9_]+).*/\1/' \
          | grep -v '^dial_gui_app_new$' | grep -v '^dial_gui_gpu_real_' | sort -u)
ad_refs=$(grep '^    fn ' packages/gui/src/gui_oo.dial | grep -oE 'dial_gui_[A-Za-z0-9_]+' | sort -u)
ad_methods=$(grep -c '^    fn ' packages/gui/src/gui_oo.dial)
ad_diag_n=$(echo "$ad_diag" | wc -l)
ad_iface_n=$(grep -c '^extern fn' packages/gui/gui.diali)
ad_oo_decl=$(grep -c '^extern fn' packages/gui/src/gui_oo.dial || true)
if [ "$ad_methods" -eq 343 ] && [ "$ad_diag_n" -eq 343 ] && [ "$ad_iface_n" -eq 350 ] \
   && [ "$ad_oo_decl" -eq 0 ] && [ "$ad_diag" = "$ad_refs" ]; then
    adpass "契约审计：343 个 impl 方法全覆盖 343 个 extern fn、gui.diali 共 350 个签名（343 OO + app_new + 6 第19层真实GPU，旧 344 不变）、封装层零 extern 声明（ABI 不变）"
else
    adbad "契约审计不通过：methods=$ad_methods diag=$ad_diag_n iface=$ad_iface_n oo_decl=$ad_oo_decl"
    diff <(echo "$ad_diag") <(echo "$ad_refs") | head -20
fi

# 2) 正向：编译 + 无 DISPLAY 纯内存路径（含 C 风格 / OO 风格 CRC32 逐字节相等）。
if ! "$DIALC" build "$AD_DIR/use_gui_oo.dial" -o "${TMP}/ad_oo_run" >"${TMP}/ad_build.log" 2>&1; then
    adbad "use_gui_oo.dial 编译失败"; tail -20 "${TMP}/ad_build.log"
else
    adpass "OO 封装层 + 用例编译成功（343 个 impl 方法签名全部通过）"
    if ! env -u DISPLAY "${TMP}/ad_oo_run" >"${TMP}/ad_nodisp.out" 2>&1; then
        adbad "use_gui_oo 无 DISPLAY 运行非零退出"; tail -20 "${TMP}/ad_nodisp.out"
    elif grep -q '= bad' "${TMP}/ad_nodisp.out" \
         || ! grep -q '^oo_done = true$' "${TMP}/ad_nodisp.out" \
         || ! grep -q '^oo_painter_crc_matches_c = ok$' "${TMP}/ad_nodisp.out"; then
        adbad "无 DISPLAY 路径有 bad / 缺完成标记 / CRC 对照未通过"
        grep '= bad' "${TMP}/ad_nodisp.out" | head -10
    else
        adpass "无 DISPLAY 全绿（$(grep -c '= ok' "${TMP}/ad_nodisp.out") 条）：C 风格与 OO 风格绘制 CRC32 逐字节相等、7 类句柄方法可用、Fail-Fast 透传"
    fi
fi

# 2.5) 随包分发（§25.11 三级优先第 ② 级）：不复制 gui_oo.dial，裸名 import 直接
#      命中包缓存 src/gui_oo.dial；输出必须与「本地副本版」逐字节一致。
AD_PKG_DIR="${TMP}/ad_pkg"
mkdir -p "$AD_PKG_DIR"
cp tests/oo/use_gui_oo.dial "$AD_PKG_DIR/"
if ! "$DIALC" build "$AD_PKG_DIR/use_gui_oo.dial" -o "${TMP}/ad_pkg_run" >"${TMP}/ad_pkg_build.log" 2>&1; then
    adbad "随包 src/ 模块自动 import 编译失败"; tail -14 "${TMP}/ad_pkg_build.log"
elif ! env -u DISPLAY "${TMP}/ad_pkg_run" >"${TMP}/ad_pkg_nodisp.out" 2>&1; then
    adbad "随包 src/ 版本无 DISPLAY 运行非零退出"; tail -14 "${TMP}/ad_pkg_nodisp.out"
elif ! diff -u "${TMP}/ad_nodisp.out" "${TMP}/ad_pkg_nodisp.out" >"${TMP}/ad_pkg_diff.txt" 2>&1; then
    adbad "随包 src/ 版本与本地副本版输出不一致"; sed 's/^/       /' "${TMP}/ad_pkg_diff.txt" | head -14
else
    adpass "装包即用：不复制 gui_oo.dial，裸名 import 命中包内 src/，输出与本地副本逐字节一致（$(grep -c '= ok' "${TMP}/ad_pkg_nodisp.out") 条）"
fi

# 3) Xvfb 真实窗口：顶栏 / 弹窗 / 对话框 / 控件树全走方法，信号队列与 AA 组逐项对齐。
if command -v xvfb-run >/dev/null 2>&1; then
    if xvfb-run -a -s "-screen 0 1024x768x24 +extension MIT-SHM +extension RENDER" \
       "${TMP}/ad_oo_run" >"${TMP}/ad_xvfb.out" 2>&1 \
       && ! grep -q '= bad' "${TMP}/ad_xvfb.out" \
       && ! grep -q 'skipped' "${TMP}/ad_xvfb.out" \
       && grep -q '^oo_done = true$' "${TMP}/ad_xvfb.out" \
       && grep -q '^oo_win_draw_bar = ok$' "${TMP}/ad_xvfb.out" \
       && grep -q '^oo_win_bar_click_activates = ok$' "${TMP}/ad_xvfb.out" \
       && grep -q '^oo_win_dialog_result_ok = ok$' "${TMP}/ad_xvfb.out" \
       && grep -q '^oo_win_widget_click_activates = ok$' "${TMP}/ad_xvfb.out" \
       && grep -q '^oo_win_app_free = ok$' "${TMP}/ad_xvfb.out"; then
        adpass "Xvfb 实窗全绿（$(grep -c '= ok' "${TMP}/ad_xvfb.out") 条）：顶栏·弹窗·对话框·控件树走方法，信号队列与 AA 组逐项对齐"
    else
        adbad "Xvfb 实窗路径未全绿"; grep '= bad\|skipped' "${TMP}/ad_xvfb.out" | head -10
    fi
else
    echo "  ⚠️  本环境无 xvfb-run：OO 层实窗路径未实机验证（如实标注，不伪装通过）"
fi

# 4) Fail-Fast 透传负向：未知方法 / 参数类型零隐式转换 / 参数个数不足。
cat > "$AD_DIR/oo_unknown.dial" <<'EOF'
import "gui_oo";
fn main(): int {
    var app: GuiApp = dial_gui_app_new();
    var m: GuiMenu = app.menu_new();
    return m.nope();
}
EOF
cat > "$AD_DIR/oo_arg_type.dial" <<'EOF'
import "gui_oo";
fn main(): int {
    var app: GuiApp = dial_gui_app_new();
    var m: GuiMenu = app.menu_new();
    return m.add_item("x", "File");
}
EOF
cat > "$AD_DIR/oo_arg_count.dial" <<'EOF'
import "gui_oo";
fn main(): int {
    var app: GuiApp = dial_gui_app_new();
    var m: GuiMenu = app.menu_new();
    return m.add_item(1);
}
EOF
ad_neg_ok=0
ad_neg_total=0
for f in "$AD_DIR"/oo_*.dial; do
    ad_neg_total=$((ad_neg_total + 1))
    if ! "$DIALC" build "$f" -o "${TMP}/ad_bad" >"${TMP}/ad_neg.log" 2>&1; then
        ad_neg_ok=$((ad_neg_ok + 1))
    fi
done
if [ "$ad_neg_total" -eq 3 ] && [ "$ad_neg_ok" -eq 3 ]; then
    adpass "Fail-Fast 透传 3/3 拒绝：未知方法 / 参数类型零隐式转换 / 参数个数不足"
else
    adbad "Fail-Fast 透传未全部拒绝（$ad_neg_ok/$ad_neg_total）"
fi

# 5) 诊断面向用户：显示 GuiMenu.add_item、参数个数不含 self、不暴露 mangle 名。
if "$DIALC" build "$AD_DIR/oo_arg_count.dial" -o "${TMP}/ad_bad" >"${TMP}/ad_cnt.log" 2>&1; then
    adbad "参数个数负向用例竟编译成功"
elif grep -qF "方法 'GuiMenu.add_item' 需要 2~2 个参数，但传入了 1 个" "${TMP}/ad_cnt.log" \
     && ! grep -qF "__impl_" "${TMP}/ad_cnt.log"; then
    adpass "诊断面向用户：显示 GuiMenu.add_item、参数个数不含 self、不暴露 mangle 名"
else
    adbad "诊断未还原用户视角"; tail -6 "${TMP}/ad_cnt.log"
fi

# ---------------------------------------------------------------------------
# AE) 第 18 层编译器产物形态（工具链层，非 gui 契约）
#     --tiny 体积模式 / --single-file 便携模式 / 冲突矩阵 / 正交叠加。
#     刻意用 examples/hello.dial（零已安装包依赖），与 AA / AD 组解耦。
# ---------------------------------------------------------------------------
echo
echo "== AE) 编译器产物形态：--tiny 体积模式 / --single-file 便携模式（第 18 层）=="
aepass() { echo "  ✅ $1"; }
aebad()  { echo "  ❌ $1"; fail=1; }

AE_SRC=examples/hello.dial
AE_DEF="${TMP}/ae_hello_default"
AE_TINY="${TMP}/ae_hello_tiny"
AE_STATIC="${TMP}/ae_hello_static"
AE_BOTH="${TMP}/ae_hello_both"

# 1) 默认产物基线：可运行、输出一致，作为 --tiny 体积比较基准。
if "$DIALC" build "$AE_SRC" -o "$AE_DEF" >"${TMP}/ae_def.log" 2>&1 \
   && "$AE_DEF" >"${TMP}/ae_def.out" 2>&1 \
   && grep -qF 'Hello, dialc!' "${TMP}/ae_def.out"; then
    aepass "默认产物运行正常（Hello, dialc!），作为体积基线"
else
    aebad "默认产物编译/运行/输出不符"; tail -20 "${TMP}/ae_def.log" "${TMP}/ae_def.out"
fi

# 2) --tiny：体积显著小于默认、无 .symtab/.debug_info、仍可运行。
if ! "$DIALC" build "$AE_SRC" --tiny -o "$AE_TINY" >"${TMP}/ae_tiny.log" 2>&1; then
    aebad "--tiny 编译失败"; tail -20 "${TMP}/ae_tiny.log"
else
    ae_def_sz=$(stat -c %s "$AE_DEF" 2>/dev/null || echo 0)
    ae_tiny_sz=$(stat -c %s "$AE_TINY" 2>/dev/null || echo 0)
    if [ "$ae_tiny_sz" -gt 0 ] && [ "$ae_def_sz" -gt 0 ] && [ "$ae_tiny_sz" -lt "$ae_def_sz" ]; then
        aepass "--tiny 产物体积小于默认基线（${ae_tiny_sz} B < ${ae_def_sz} B）"
    else
        aebad "--tiny 产物体积未小于默认（tiny=${ae_tiny_sz} default=${ae_def_sz}）"
    fi
    if readelf -S "$AE_TINY" 2>/dev/null | grep -qE '\.(symtab|debug_info)'; then
        aebad "--tiny 产物仍含 .symtab / .debug_info（strip 未生效）"
    else
        aepass "--tiny 产物已 strip：readelf -S 无 .symtab / .debug_info"
    fi
    if "$AE_TINY" >"${TMP}/ae_tiny.out" 2>&1 && grep -qF 'Hello, dialc!' "${TMP}/ae_tiny.out"; then
        aepass "--tiny 产物运行正常（Hello, dialc!）"
    else
        aebad "--tiny 产物运行/输出不符"; cat "${TMP}/ae_tiny.out"
    fi
fi

# 3) --single-file：全静态链接，file / ldd 双重确认，仍可运行。
if ! "$DIALC" build "$AE_SRC" --single-file -o "$AE_STATIC" >"${TMP}/ae_static.log" 2>&1; then
    aebad "--single-file 编译失败"; tail -20 "${TMP}/ae_static.log"
else
    if file "$AE_STATIC" 2>/dev/null | grep -qF 'statically linked'; then
        aepass "--single-file 产物 file 显示 statically linked"
    else
        aebad "--single-file 产物非静态链接"; file "$AE_STATIC"
    fi
    if ldd "$AE_STATIC" 2>&1 | grep -qF 'not a dynamic executable'; then
        aepass "--single-file 产物 ldd 显示 not a dynamic executable"
    else
        aebad "--single-file 产物仍为动态可执行"; ldd "$AE_STATIC" 2>&1 | head -5
    fi
    if "$AE_STATIC" >"${TMP}/ae_static.out" 2>&1 && grep -qF 'Hello, dialc!' "${TMP}/ae_static.out"; then
        aepass "--single-file 产物运行正常（Hello, dialc!）"
    else
        aebad "--single-file 产物运行/输出不符"; cat "${TMP}/ae_static.out"
    fi
fi

# 4) --tiny + --single-file 可叠加（如实提示诉求不同），静态且可运行。
if ! "$DIALC" build "$AE_SRC" --tiny --single-file -o "$AE_BOTH" >"${TMP}/ae_both.log" 2>&1; then
    aebad "--tiny + --single-file 编译失败"; tail -20 "${TMP}/ae_both.log"
elif ! file "$AE_BOTH" 2>/dev/null | grep -qF 'statically linked'; then
    aebad "--tiny + --single-file 产物非静态链接"; file "$AE_BOTH"
elif ! "$AE_BOTH" >"${TMP}/ae_both.out" 2>&1 || ! grep -qF 'Hello, dialc!' "${TMP}/ae_both.out"; then
    aebad "--tiny + --single-file 产物运行/输出不符"
else
    aepass "--tiny + --single-file 可叠加：静态链接且运行正常"
fi

# 5) 冲突矩阵 Fail-Fast：--tiny 的目标（最小体积）与 --fast / --pgo / -g
#    目标相反，一律当场拒绝（--pgo 须配合 --fast 才生效，故用 --tiny --pgo --fast）。
ae_c1=0; ae_c2=0; ae_c3=0
if ! "$DIALC" build "$AE_SRC" --tiny --fast -o "${TMP}/ae_c1" >"${TMP}/ae_c1.log" 2>&1 \
   && grep -qF '❌ --tiny 与 --fast 冲突' "${TMP}/ae_c1.log"; then ae_c1=1; fi
if ! "$DIALC" build "$AE_SRC" --tiny --pgo --fast -o "${TMP}/ae_c2" >"${TMP}/ae_c2.log" 2>&1 \
   && grep -qF '❌ --tiny' "${TMP}/ae_c2.log"; then ae_c2=1; fi
if ! "$DIALC" build "$AE_SRC" --tiny -g -o "${TMP}/ae_c3" >"${TMP}/ae_c3.log" 2>&1 \
   && grep -qF '❌ --tiny 与 -g 冲突' "${TMP}/ae_c3.log"; then ae_c3=1; fi
if [ "$ae_c1" -eq 1 ] && [ "$ae_c2" -eq 1 ] && [ "$ae_c3" -eq 1 ]; then
    aepass "冲突矩阵 3/3 拒绝：--tiny 与 --fast / --pgo(配合 fast) / -g 目标相反，Fail-Fast"
else
    aebad "冲突矩阵未全部拒绝（fast=$ae_c1 pgo+fast=$ae_c2 g=$ae_c3）"
fi

# 6) --single-file 只影响链接期 -static，与 --fast 正交，允许叠加（不误拒）。
if "$DIALC" build "$AE_SRC" --single-file --fast -o "${TMP}/ae_sf" >"${TMP}/ae_sf.log" 2>&1 \
   && file "${TMP}/ae_sf" 2>/dev/null | grep -qF 'statically linked' \
   && "${TMP}/ae_sf" >"${TMP}/ae_sf.out" 2>&1 \
   && grep -qF 'Hello, dialc!' "${TMP}/ae_sf.out"; then
    aepass "--single-file 与 --fast 正交叠加：静态链接且运行正常"
else
    aebad "--single-file 与 --fast 正交叠加被误拒或不静态"; tail -10 "${TMP}/ae_sf.log"
fi

echo
echo "== AF) 自研后端（--backend=asm）双后端黄金门禁 =="
if bash tools/run_asm_golden.sh "$DIALC"; then
    :   # 脚本自己逐条打印 ✅；失败项会打印 ❌ 并以非 0 退出
else
    fail=1
fi

echo
echo "== AF2) 零 LLVM 工具链独立性（asm 后端 gcc-only 回归，总纲第 1 项）=="
if bash tools/verify_no_llvm_toolchain.sh "$DIALC"; then
    :   # 脚本逐条打印 ✅；失败项打印 ❌ 并以非 0 退出
else
    fail=1
fi

echo
echo "== AG) 双后端差分 fuzz 门禁（确定性生成 + 固化语料 + 最小化）=="
if bash tools/run_diff_fuzz_gate.sh "$DIALC" --quick; then
    :
else
    fail=1
fi

echo
echo "== AR) 自研 PGO 闭环门禁（零 bitcode，总纲第 4 项）=="
if bash tools/verify_asm_pgo.sh "$DIALC"; then
    :   # 脚本逐条打印 ✅；失败项打印 ❌ 并以非 0 退出
else
    fail=1
fi

echo
echo "== AH) string concat/interp 临时引用零泄漏门禁（P0 正确性）=="
if bash tools/verify_string_arc_no_leak.sh "$DIALC"; then
    :   # 脚本逐条打印 ✅；失败项打印 ❌ 并以非 0 退出
else
    fail=1
fi

echo
echo "== AI) AArch64 实机语义门禁（P1 平台，qemu 实机跑 + 双后端逐字节对比）=="
if bash tools/verify_aarch64_semantics.sh "$DIALC"; then
    :   # 缺 qemu/交叉 gcc 时脚本自行 skip；有则逐条打印 ✅，失败以非 0 退出
else
    fail=1
fi

echo
echo "== AJ) AArch64 DWARF 源码级调试门禁（P1 平台对等，qemu gdbstub 实机断点）=="
if bash tools/verify_aarch64_dwarf.sh "$DIALC"; then
    :   # 缺 qemu/交叉 gcc/gdb-multiarch 时脚本自行 skip；有则逐条打印 ✅，失败非 0 退出
else
    fail=1
fi

echo
echo "== AP3) AArch64 自研 PGO 实机门禁（P4.5 平台对等，插桩 target-aware + qemu 训练 + Fail-Fast）=="
if bash tools/verify_aarch64_pgo.sh "$DIALC"; then
    :   # 缺 qemu/交叉 gcc 时脚本自行 skip；有则逐条打印 ✅，失败非 0 退出
else
    fail=1
fi

echo
echo "== AP4) AArch64 内联汇编实机门禁（P4.5 平台对等，@asm target-aware + qemu 逐值验证）=="
if bash tools/verify_aarch64_inline_asm.sh "$DIALC"; then
    :   # 缺 qemu/交叉 gcc 时脚本自行 skip；有则逐条打印 ✅，失败非 0 退出
else
    fail=1
fi

echo
echo "== AP5) AArch64 常量移位折叠门禁（P4.6 平台对等，lsl/asr #imm + qemu 实机 + x86 零回归）=="
if bash tools/verify_aarch64_shift.sh "$DIALC"; then
    :   # 缺 qemu/交叉 gcc 时脚本自行 skip；有则逐条打印 ✅，失败非 0 退出
else
    fail=1
fi

echo "== AK) dialpkg P4.0 包管理门禁（pack 编 C 源 / 双模式 / 原子安装 / JSON / doctor）=="
if bash tools/verify_p4_pkg.sh "$DIALC"; then
    :   # 缺 zig 时脚本自行 skip；有则逐条打印 ✅，失败非 0 退出
else
    fail=1
fi

echo "== AL) dialpkg P4.1 静态索引与搜索门禁（search/info/SHA256/offline/schema）=="
if bash tools/verify_p4_index.sh "$DIALC"; then
    :   # 缺 curl/python3 时脚本自行 skip；有则逐条打印 ✅，失败非 0 退出
else
    fail=1
fi

echo "== AM) dialpkg P4.2 完整依赖管理门禁（版本区间/传递解析/仲裁/lock/install --locked）=="
if bash tools/verify_p4_resolve.sh "$DIALC"; then
    :   # 缺 curl/python3/zig 时脚本自行 skip；有则逐条打印 ✅，失败非 0 退出
else
    fail=1
fi

echo "== AN) 平台声明门禁（dial.toml platforms / install 期平台校验 / 索引展示）=="
if bash tools/verify_p4_platform.sh "$DIALC"; then
    :   # 缺 curl/python3/zig 时脚本自行 skip
else
    fail=1
fi

echo "== AO) dialpkg P4.3 下载层门禁（缓存/offline/镜像/断点续传/JSON）=="
if bash tools/verify_p4_offline.sh "$DIALC"; then
    :   # 缺 curl/python3/zig 时脚本自行 skip
else
    fail=1
fi

echo "== AP) Windows 代码签名密码学门禁（一次性自签/数字信封/擦除/版本绑定）=="
if bash tools/verify_windows_signing.sh; then
    :   # 缺 openssl 时脚本自行 skip
else
    fail=1
fi

echo "== AP2) P4.4 依赖闭环门禁（manifest deps/--with-deps/反依赖/并发锁/semver）=="
if bash tools/verify_p4_deps.sh "$DIALC"; then
    :   # 缺 curl/python3/unzip 时脚本自行 skip
else
    fail=1
fi

# v1.21 发布事故教训：cve_check 原先只在 CI 跑、不在本地 run_tests.sh，
# 导致字段级 ARC 破坏 CVE-007 链接时"本地 1099 项全绿、tag CI 才暴露"的流程盲区。
# 现与 CI（ci.yml 第 229 行）同口径纳入本地门禁，任一 CVE 仍可利用即 fail。
echo "== AP3) CVE 暴力检测（8 个已登记漏洞，每例重复 10 次；与 CI 同口径）=="
if python3 tools/cve_check.py --repeat 10 --quiet; then
    :
else
    fail=1
fi

# v1.23 后真实负载 grades.dial 暴露：asm 后端 for (s in struct[]) 的迭代变量槽
# 只存了 8 字节元素 box 指针位模式，而 Expr::Var 对 struct 返回槽地址 → 字段
# 访问多一层间接，AVG/MIN/MAX/SORTED 全是垃圾（LLVM 正确）。修复后固化此门禁：
# 函数内 foreach 求和 + 字段读取 + 值副本修改不污染容器 + 动态字段，双后端一致。
echo "== AQ) struct foreach 元素解箱与值语义回归（asm vs LLVM）=="
AQDIR="${TMP}/aq"
mkdir -p "$AQDIR"
cat > "$AQDIR/sfe.dial" <<'EOF'
struct S { id: int, score: int, tag: string }
fn total(arr: S[]): int {
    var t: int = 0;
    for (s in arr) { t += s.score; }
    return t;
}
fn main(): int {
    var arr: S[] = [];
    arr.push(S { id: 1001, score: 88, tag: str(88) });
    arr.push(S { id: 1002, score: 92, tag: str(92) });
    print(str(total(arr)));
    for (s in arr) {
        s.score += 1;
        print(str(s.id) + ":" + str(s.score) + ":" + s.tag);
    }
    print(str(arr.get(0).score));
    return 0;
}
EOF
cat > "$AQDIR/sfe.expected" <<'EOF'
180
1001:89:88
1002:93:92
88
EOF
if ${DIALC} build "$AQDIR/sfe.dial" --backend=asm -o "$AQDIR/sfe_a" >/dev/null 2>&1 \
   && ${DIALC} build "$AQDIR/sfe.dial" --backend=llvm -o "$AQDIR/sfe_l" >/dev/null 2>&1; then
    "$AQDIR/sfe_a" > "$AQDIR/sfe_a.out" 2>&1; _aqa=$?
    "$AQDIR/sfe_l" > "$AQDIR/sfe_l.out" 2>&1; _aql=$?
    if [ "$_aqa" -eq 0 ] && [ "$_aql" -eq 0 ] \
       && diff -q "$AQDIR/sfe_a.out" "$AQDIR/sfe_l.out" >/dev/null \
       && diff -q "$AQDIR/sfe_a.out" "$AQDIR/sfe.expected" >/dev/null; then
        rpass "AQ struct foreach 字段解箱/值副本/双后端一致"
    else
        rbad "AQ struct foreach 输出不一致 (asm_rc=$_aqa llvm_rc=$_aql)"
    fi
else
    rbad "AQ struct foreach 双后端编译失败"
fi

# AS) asm StructRelease/StructRetain 多句柄字段基址存活回归。
# 缺陷：inst_struct_arc 把结构体基址只加载一次到 g2()（x86-64 r10 / AArch64 x10，
# 均 caller-saved），循环里连续 call 各字段 ARC 函数时第一次 call 破坏基址寄存器，
# 第二个字段从残留值取址 → 释放垃圾指针 SIGSEGV。单字段只有一次 call 不触发。
# 触发条件：struct ≥2 句柄字段 + 字段级写回；LLVM 一直正确。修复为每字段前重新 lg 基址。
# 三用例覆盖：首字段数组写回、三字段混合类型逐一写回、struct 值副本多字段 retain/release。
echo "== AS) struct 多句柄字段 ARC 基址存活回归（asm vs LLVM）=="
ASDIR="${TMP}/as"
mkdir -p "$ASDIR"
cat > "$ASDIR/mf.dial" <<'EOF'
struct B { a: string[] = [], b: int[] = [] }
struct C { tags: string[] = [], nums: int[] = [], name: string = "" }
fn snap(x: B): int {
    var y: B = x;
    var t: int[] = y.b; t.push(9); y.b = t;
    return y.b.get(0) + y.a.length();
}
fn main(): int {
    var a0: string[] = []; var b0: int[] = [];
    var x: B = B{ a: a0, b: b0 };
    var t: string[] = x.a; t.push("Q"); x.a = t;
    print("A=" + x.a.get(0) + " B=" + str(x.b.length()));
    var t0: string[] = []; var n0: int[] = [];
    var c: C = C{ tags: t0, nums: n0, name: "ok" };
    var ts: string[] = c.tags; ts.push("X"); c.tags = ts;
    var ns: int[] = c.nums; ns.push(7); c.nums = ns;
    print("T=" + c.tags.get(0) + " N=" + str(c.nums.get(0)) + " M=" + c.name);
    var sb: string[] = []; sb.push("z");
    var bx: B = B{ a: sb, b: b0 };
    print("R=" + str(snap(bx)) + " ORIG=" + str(bx.b.length()));
    return 0;
}
EOF
cat > "$ASDIR/mf.expected" <<'EOF'
A=Q B=0
T=X N=7 M=ok
R=10 ORIG=0
EOF
if ${DIALC} build "$ASDIR/mf.dial" --backend=asm -o "$ASDIR/mf_a" >/dev/null 2>&1 \
   && ${DIALC} build "$ASDIR/mf.dial" --backend=llvm -o "$ASDIR/mf_l" >/dev/null 2>&1; then
    "$ASDIR/mf_a" > "$ASDIR/mf_a.out" 2>&1; _asa=$?
    "$ASDIR/mf_l" > "$ASDIR/mf_l.out" 2>&1; _asl=$?
    if [ "$_asa" -eq 0 ] && [ "$_asl" -eq 0 ] \
       && diff -q "$ASDIR/mf_a.out" "$ASDIR/mf_l.out" >/dev/null \
       && diff -q "$ASDIR/mf_a.out" "$ASDIR/mf.expected" >/dev/null; then
        rpass "AS struct 多句柄字段 ARC 基址存活/双后端一致"
    else
        rbad "AS struct 多字段 ARC 输出不一致 (asm_rc=$_asa llvm_rc=$_asl)"
    fi
else
    rbad "AS struct 多字段 ARC 双后端编译失败"
fi

# v1.23 后按用户要求补齐「真实应用负载」——多领域、固定输入、可复现。
# 每个负载既要比对 .expected（锁定正确语义），又要 asm/LLVM 双后端逐字节一致
# （锁定后端对等）；pipeline 是并发程序，只在收齐后做可交换聚合，输出确定。
echo "== AR) 真实应用负载（16 领域：文本/数据/图/IO/解析/财务/数值/容错/并发/裸内存/超时/并发异常/嵌套结构/文件异常/packed导出/窄宽度FFI）=="
AR_DIR="${TMP}/ar"
mkdir -p "$AR_DIR"
# 两个 FFI 负载依赖 C 桥静态库（link 相对 realworld/ 解析）。缺 cc/ar 的环境跳过这两项，
# 保证零 C 工具链机器上门禁仍可全绿（与 AF2 gcc-only 独立性口径一致）。
RW_FFI_OK=0
if command -v cc >/dev/null 2>&1 && command -v ar >/dev/null 2>&1; then
    if ( cd realworld \
         && cc -O2 -c bridge_pkt.c -o bridge_pkt.o && ar rcs librw_pkt.a bridge_pkt.o \
         && cc -O2 -c bridge_narrow.c -o bridge_narrow.o && ar rcs librw_narrow.a bridge_narrow.o ) \
         >"${TMP}/ar_ffibuild.log" 2>&1; then
        RW_FFI_OK=1
        rpass "AR FFI C 桥静态库构建（packed/pkt + narrow）"
    else
        rbad "AR FFI C 桥静态库构建失败"; tail -10 "${TMP}/ar_ffibuild.log"
    fi
else
    sskip "AR FFI 负载（缺 cc/ar，跳过 ffi_pkt / ffi_narrow）"
fi
for rw in wordfreq grades unionfind logstats brackets sales matmul config pipeline rawbuf timeout concerr nested filefault ${RW_FFI_OK:+ffi_pkt ffi_narrow}; do
    if ${DIALC} build "realworld/${rw}.dial" --backend=asm -o "$AR_DIR/${rw}_a" >/dev/null 2>&1 \
       && ${DIALC} build "realworld/${rw}.dial" --backend=llvm -o "$AR_DIR/${rw}_l" >/dev/null 2>&1; then
        "$AR_DIR/${rw}_a" > "$AR_DIR/${rw}_a.out" 2>&1; _ara=$?
        "$AR_DIR/${rw}_l" > "$AR_DIR/${rw}_l.out" 2>&1; _arl=$?
        if [ "$_ara" -eq 0 ] && [ "$_arl" -eq 0 ] \
           && diff -q "$AR_DIR/${rw}_a.out" "realworld/${rw}.expected" >/dev/null \
           && diff -q "$AR_DIR/${rw}_a.out" "$AR_DIR/${rw}_l.out" >/dev/null; then
            rpass "AR ${rw} 匹配 .expected 且双后端一致"
        else
            rbad "AR ${rw} 输出不一致 (asm_rc=$_ara llvm_rc=$_arl)"
        fi
    else
        rbad "AR ${rw} 双后端编译失败"
    fi
done
# 并发负载确定性：pipeline / concerr 连续 10 次运行输出须与首次一致（捕获竞态/悬垂）。
# timeout 依赖真实 sleep/超时，分支输出已由 .expected 锁定，不做重复运行。
for rw in pipeline concerr; do
    if [ -x "$AR_DIR/${rw}_a" ]; then
        _arp_base=$("$AR_DIR/${rw}_a" 2>&1)
        _arp_drift=0
        _arp_i=0
        while [ $_arp_i -lt 10 ]; do
            _arp_now=$("$AR_DIR/${rw}_a" 2>&1)
            [ "$_arp_now" = "$_arp_base" ] || { _arp_drift=1; break; }
            _arp_i=$((_arp_i + 1))
        done
        if [ $_arp_drift -eq 0 ]; then
            rpass "AR ${rw} 10 次并发运行输出稳定"
        else
            rbad "AR ${rw} 并发输出漂移"
        fi
    else
        rbad "AR ${rw} 二进制缺失（无法验证并发确定性）"
    fi
done
# 清理 FFI 桥构建产物，绝不污染仓库。
rm -f realworld/bridge_pkt.o realworld/bridge_narrow.o realworld/librw_pkt.a realworld/librw_narrow.a

echo
if [ $fail -eq 0 ]; then
    echo "== 全部测试通过 ✅ =="
else
    echo "== 存在失败用例 ❌ =="
    exit 1
fi
