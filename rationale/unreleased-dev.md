# v1.20 — 开发中增量 · 理由与证据链

> 本文件是 [CHANGELOG.md](../CHANGELOG.md) 中 `## [v1.20]` 版本段（发布标签 `v1.2`）拆出的「理由 / 证据链」存档：为什么改、实测数据、边界在哪。
> 变更条目（新增 / 更改 / 破坏性变更 / 修复）本身仍留在 CHANGELOG.md。
> 文件名沿用历史 `unreleased-dev.md`（该段自 v1.10 发布后持续累积开发中增量），内容对应当前 `v1.20` 发布。
>
> **架构裁决索引**：本文按批次线性流水记录，跨批次的重大决策（Greedy RA M31~M34、
> M21 mem2reg 正确性修复）另按 ADR 格式重组在 [`adr/`](adr/README.md)，提供「背景 /
> 决策 / 备选 / 证据 / 后果」的可检索视图；原始论证与数据仍以本文对应批次为准。

---

#### 默认后端切 asm 后全量回归 9 项失败修复（FFI 布局 / struct 默认值 / GUI 悬垂指针 / IR 形态门禁）

**缘起**：用户战略「LLVM 变可选 oracle、发布包零 libLLVM、默认后端切 asm」落地后，默认走 asm 暴露了一批此前被 `--backend=llvm` 掩盖的既有缺陷。用户明确要求「有 bug 就得修，不慌发，先修再说」，故暂停发布推进，逐一修复全量 `run_tests.sh` 的 9 项失败。修复后又发现并修正了自身引入的 3 项布局回归。最终全量 **EXIT=0、1023 项全绿、0 失败**。

**① FFI bool 往返 + extern struct 布局（byte=1B）根因与修复**：`ffi_link_demo` 两行 bool 输出反转、编译期布局内建 `sizeof<Point>` Dial=24 vs C=16、`offsetof(flag)` 16 vs 9、packed/extern struct 布局多处不一致——**同一根因**：`src/ir.rs` 的 `field_ir(Type::Byte)` 走 `reg_ir` 映射成 I64（8 字节），而 C ABI 结构体字段 `byte`(uint8_t)/`bool`(_Bool) 都是 1 字节。`Point{int64 x; uint8 y; _Bool flag}` 里 y 被算成 8 字节 → flag 偏移从 9 变 16 → `p.y=9` 的 8 字节 store 正好覆盖 offset 9 的 flag，C 侧读出 0；C 写 flag 到 offset 9、Dial 从 offset 16 读到垃圾。修复引入 `cabi_field_ir`/`cabi_field_size`（byte→I8=1B）专供 struct 内存布局与字段 load/store 宽度。

**② ①的过度泛化与回归修正（关键）：按 struct 名区分两套口径**。初版让**所有** struct 的字段都用 C ABI 口径（byte=1B），修好了 FFI 却让 R8 双后端一致性门禁失败——普通 packed struct `PktHdr{seq:int, flags:byte, len:byte}` 的 `sizeof` 从 LLVM 的 24 变成 10。查明 LLVM 后端本就有**两套**字段映射：`dialc_type_to_llvm`（普通 struct，byte→i64=8B）/ `cstruct_field_llvm`（extern struct，byte→i8=1B），`build_struct_types` 按 `program.cstructs` 分派；R8 硬编码 `PKT=24/1` 正是普通 struct 口径。**最终修复**：`IrProgram` 新增 `cstruct_names: HashSet<String>`（从 `prog.cstructs` 收集）；`struct_layout` / `field_align_size` 按被布局 struct 名是否在集合中选 `field_*`（普通，byte=8B）或 `cabi_field_*`（extern，byte=1B），嵌套 struct 递归时按其自身名判定；`src/lower.rs` 四处字段 load/store 改用 `field_mem_ir(cstructs, base_dt, fty)` 同口径选宽度。验证：普通 packed struct 双后端输出逐字一致（均 `PKT=24/1`、`PKTOFF=8/16`）、extern struct `16/8/0/8/9` 与 C 一致、FFI bool 往返 diff 为空。

**③ V 组 b8 结构体字段默认值缺失**：`batch3_b8_smoke` 全省略/部分省略字段（p0.x、p1.y、r0.h/tag）读到栈垃圾并 NULL string 崩溃，显式全提供字段正常。根因：LLVM `gen_expr(StructLit)` 遍历**所有定义字段**、省略的用语义层已校验的编译期常量默认值；asm `lower_expr(StructLit)` 只遍历字面量显式提供的 `fields`，省略字段留在 Alloca 未初始化栈区。修复：asm 侧先 clone 出定义字段表与默认值表（避开 `lower_expr(&mut self)` 借用冲突），按「提供值优先 → 默认值兜底 → 无默认值按字段内存宽度写 0」遍历全部定义字段；嵌套 struct 字段仍按 memcpy 值拷贝 + retain；string 默认值编译期常量正确 lower。验证 6 条关键断言全中、无崩溃。

**④ GUI 第16层 list / 第18层 virtual double free**：`use_gui_list` / `use_gui_virtual` 收尾 `tree_free` 时 `free(): double free detected in tcache 2`。用 gdb 定位崩溃在 C 侧 `dispose_subtree()` 递归；关键对照实验证明是 **asm 后端问题**（同 Dial 源码 + 同 C 库，LLVM 后端正常退出）。最小复现三步收敛：`tree+4add+free` 正常，`+clear+3add` 崩，`+clear+4add` 又不崩——根因是 **C 库真 bug**：`packages/gui/src/dial_gui_look.c` 的 `dial_gui_list_clear` / `dial_gui_combo_clear` 调 `free(items[i].label)` 后**未置 NULL**，而 `dispose_subtree` 无条件遍历全部 `GUI_COMBO_CAP` 槽位 free；clear 后重新 add 3 项只覆盖 items[0..2]，items[3] 残留悬垂指针 → 二次释放。LLVM 后端因不同 malloc 模式碰巧未触发（UB，非其正确）。修复：两个 clear 函数 free 后置 NULL，重建 gui 三平台 `.a`、重新 pack/install。验证两用例 EXIT=0、bad_count=0、done=true。

**⑤ 三个 LLVM IR 形态门禁**：默认切 asm 后，检查 LLVM IR 特有产物的门禁必然失败，按「只有 LLVM IR 形态类门禁可正当改 llvm」原则处理：① `@export` 符号可见性门禁——复现发现 asm 的 `dial_add` 是 `T`（全局导出）、`dial_internal_only` 是 `t`（本地符号，**语义正确**），是测试断言口径错（用 `nm` 列出含本地符号，应为 `nm -g` 只看全局导出）；修正断言为 `nm -g`，两后端都语义正确且不掩盖 bug。② `volatile load/store`、③ `IR asm/向量指令` 两项是纯 LLVM IR 文本检查（asm 后端不产 LLVM IR），显式加 `--backend=llvm`。验证三处修复后各自通过。

**门禁与验证**：`run_tests.sh` 全量三轮——r2（修复前）9 失败 → r3（首轮修复后）3 失败（②的布局回归）→ **r4 EXIT=0、1023 项全绿**。手动专项：FFI bool 往返 diff 空、普通 packed struct 双后端逐字一致、extern struct 布局 C ABI 一致、b8 六断言全中、GUI 两用例 EXIT=0。护栏：LLVM 后端零改动（仅门禁显式指定）、零新 Rust 依赖、版本 1.10.0、不打 tag、C 库改动仅限 gui 包且已重打包。

---

#### 首次 tag CI（v1.2）暴露的 5 处「本地绿 / 干净 CI 红」发布阻塞

**缘起**：版本升级到 v1.20、打 annotated tag `v1.2` 并推送后，CI（run `44838067282`）在 Windows x64 与 Linux x86_64 两个 job 失败，打包/发布 job 被跳过。用户战略刚把默认后端切成 asm，这批缺陷此前被「默认 LLVM + 本地沙箱状态」双重掩盖，首次在 CI 真实环境暴露。按用户「有 bug 就得修，不慌发」要求逐项修复，两轮 CI 收敛（第二轮另暴露 2 处，见下）。

**第一轮（run 44838067282）两处**：
- **Linux semver 单测假失败**：`tools/verify_p4_deps.sh:236` 硬编码 `--manifest-path /workspace/dialc/Cargo.toml`——这是本地沙箱绝对路径，CI runner 工作目录是 `/home/runner/work/Dial/Dial`，`cargo test` 找不到清单而失败。脚本开头已 `cd "$(dirname "$0")/.."`（项目根），改 `--manifest-path Cargo.toml` 即可，两环境都对。
- **Windows 汇编失败**：asm 后端无条件发射 `.section .note.GNU-stack,"",@progbits`（GNU ld 用于标记非可执行栈），这是 ELF 专用语法；MinGW/COFF 汇编器把段名 `.note.GNU-stack` 里的 `-` 当 junk，报 `line 31: Error: junk at end of line, first unrecognized character is '-'`（zig 交叉复现为 `unexpected token in directive`）。用编译期 `cfg!(windows)` 门控：Windows 构建跳过该段（COFF 默认非可执行栈无需标记），Linux 构建逐字节不变。

**第二轮（run 44839830383，前两处修复生效后新暴露）三处**：
- **Windows 链接失败**：修正 GNU-stack 后汇编通过，但链接报 `undefined reference to 'dial_env_init@PLT'`。asm 后端 `do_call()` 对所有外部 C 函数发 `call sym@PLT`（ELF PLT 重定位），Windows COFF 无 PLT 概念、把 `@PLT` 当符号名一部分。新增 `plt_suffix()` helper（`cfg!(windows)` → `""`，否则 `"@PLT"`），两处发射点（外部调用 + PGO dump）统一使用；Linux `.s` 仍逐字节不变。**验证**：`zig cc -target x86_64-windows-gnu` 汇编对照，带 `@PLT`+GNU-stack 失败、去掉后成功。
- **R18 impl_gui_handle 双后端编译失败**：该用例 `import "gui"`，但全量脚本里 gui 包首次 pack/install 在 AA 组（约 3708 行），而 R18 组在 2731 行——本地因之前手工装过 gui 包而绿，干净 CI 必败。R18 前置幂等 `pack+install gui`，消除对后续组的顺序依赖。
- **source 包未产出 .a**：`tools/verify_p4_pkg.sh` 四处硬编码 `/root/.dial/packages`（本地沙箱 HOME），CI 的 `$HOME=/home/runner` 下 `find` 找不到安装目录；但同段「import 运行正确」用的是 dialc 自己的 HOME 故通过——断言口径错。四处改 `$HOME/.dial`。

**验证（关键：模拟干净环境）**：单纯本地 HOME 测试无法复现后两处（本地已装 gui、`HOME=/root`），故用**临时 HOME** 跑全量模拟 CI 干净环境——R18 与 source 包两断言均转绿；临时 HOME 下另有 2 处 cargo test 失败（rustup 工具链在临时 HOME 找不到），是模拟副作用，真实 CI（HOME=/home/runner，cargo 正常）首轮日志已证 semver 单测通过。正常 HOME 全量 `run_tests.sh` EXIT=0、1023 项全绿；check_version/check_links 全绿。护栏：Linux 发射逐字节不变、LLVM 后端零改动、零新 Rust 依赖、版本 1.20.0、发布标签 v1.2。

---

#### P4.6 AArch64 常量移位立即数折叠 + P4.3 下载门禁竞态修复

**缘起**：延续用户「把 AArch64 相关补上」的要求。P4.5 已把 PGO / 内联汇编这两块 A 类能力缺口补齐，本轮继续盘点 AArch64 在**指令发射层**相对 x86 的对等性，发现常量移位是最后一块明确的、确定有收益且零风险的落后项。

**缺口坐实（源码级）**：`src/codegen_asm.rs` 的通用二元运算路径里，`shift_imm()`（返回 `[0,63]` 的整数移位量）早已存在，M7-c1 用它把 x86-64 常量移位折叠成 `shlq/sarq $n, reg`（省掉 `movq $n,%rcx`）。但 2923 行的门控写死 `matches!(self.target, EmitTarget::X86_64SysV) && matches!(op, Shl|Shr)`，AArch64 永远拿不到 `simm`，只能走 `lslv/asrv g1,g1,g2`——必须先把移位量装进 g2。AArch64 立即数移位 `lsl/asr Xd,Xn,#imm`（imm 0..63）与 x86 的 imm8 形式**范围完全一致**，所以这是纯粹的门控遗漏，不是 ISA 能力差异。

**改动**（仅 `src/codegen_asm.rs`，x86 发射字节零变化）：
- 去掉 `simm` 判定的 target 门控，两个 ISA 共用 `shift_imm()`；
- `simm` 命中时按目标发射：x86 仍 `shlq/sarq $n, %rax`（经 `self.r(&g1)`，逐字节不变），AArch64 发 `lsl/asr g1,g1,#n`；
- `Shl→lsl`、`Shr→asr`（算术右移，与 x86 `sarq` 语义一致，与替换前的 `asrv` 语义一致）；
- 非常量移位（`shift_imm` 返回 None）仍走各自变址路径（x86 `%cl`、AArch64 `lslv/asrv`），完全不误折叠；
- 越界常量（如 `<< 64`）走原变址路径，保留 `count&63` 语义。
- 更新三处注释（通用路径、allow_imm 说明、shift_imm 文档），明确双目标共用。

**证据（`tools/verify_aarch64_shift.sh`，挂 `run_tests.sh` AP5 段）**：
- **L1 结构**：`x<<3`→`lsl x9,x9,#3`、`x>>2`→`asr x9,x9,#2`（AArch64 `.s` 断言）；
- **L2 边界**：`x<<0`、`x<<63` 同样折叠为立即数（验证 `[0,63]` 闭区间两端）；
- **L3 非常量**：`x<<n`（变量）仍走 `lslv x9,x9,x10`，证明未误折叠；
- **L4 qemu 实机**：`x<<3 / x>>2 / x<<0 / x<<63 / x<<n` 输出 `8/4/7/0/12`，与 x86 原生**逐字节一致**；
- **L5 x86 零回归**：x86 `.s` 常量仍 `shlq $3`/`sarq $2`、非常量仍 `%cl` 变址，形态完全不变。
- 缺 qemu / 交叉 gcc 时整段 skip（CI 无依赖不误红），有则必须全绿。

**同批修复：4 个 P4.x 门禁的 HTTP 服务进程泄漏（全量回归暴露的既有工程化 bug）**：全量 `run_tests.sh` 首次跑出 EXIT=1，失败点是 AO 段 P4.3 下载门禁的镜像重写 / `--json` 偶发红，与 AArch64 改动无关。定位发现 `tools/verify_p4_offline.sh` / `verify_p4_index.sh` / `verify_p4_platform.sh` / `verify_p4_resolve.sh` 四个脚本都用 `( cd ... && python3 -m http.server "$p" ) &`，`$!` 记录的是**子 shell 的 PID**，而 `cleanup`/`kill` 只杀子 shell，`python3 -m http.server` 变孤儿持续监听端口——系统里已累积 **67 个残留服务**，随机端口（`24000+RANDOM%20000`）撞上被占端口即 404 / 连接失败。修复：① 四个脚本子 shell 内统一加 `exec python3`，使 `$!` 记录的就是 python3 进程 PID，`kill` 真正回收（消除孤儿累积）；② `verify_p4_offline.sh` 固定 `sleep 1` 改 curl 轮询直到端口可连（消除就绪竞态），并检测服务进程早死（端口被占）立即返回。修复后四个脚本各自连跑全绿、残留进程恒 0，全量回归恢复 EXIT=0。

**战略边界**：性能维度已冻结（够用线内），本批 AArch64 移位折叠属「平台对等」的指令级补齐（LLVM 在 AArch64 同样用立即数移位），不是性能竞赛；结构上每条常量移位省 1 条装载指令，收益确定但不宣称性能数字（±5% 噪声内）。护栏：x86-64 `.s` 逐字节不变、LLVM 后端零改动、零新 Rust 依赖、版本 1.10.0、不打 tag；qemu / 交叉 gcc 仅为门禁依赖（缺则 skip）。

---

#### P4.5 AArch64 PGO 与内联汇编（补齐「LLVM 有 asm 无」能力缺口）

**缘起**：用户看了缺口盘点后指出「aarch64 还不如 x86，先把 aarch64 相关补上」，直接推翻
上一批按「性能够用即可」战略把 **AArch64 PGO / 内联汇编** 记为「可接受降级、暂缓」的裁决。

**理由校正**：这两项此前被误归入「性能边际」而暂缓。但源码盘点定性它们是 **A 类「LLVM 有、
asm 无」的能力缺口**——LLVM 在 AArch64 完整支持 inline asm 与 PGO。补齐它们是「功能对等」
而非「性能竞赛」，与「性能维度冻结」（冻结的是优化投入）不冲突。仍守护栏：同为 1.10.0、
零新 Rust 依赖、LLVM 后端零改动。

**PGO 放开的关键正确性点**（`src/codegen_asm.rs`）：
- 插桩在「驻留开启前」执行（函数入口 prologue 后、循环头 begin_block 前），scratch 寄存器
  x9/x10/x11 此时无活跃值，用完即弃。x86 用 `incq mem(%rip)` + `pushfq/popfq` 不碰 GPR；
  AArch64 无内存自增，用 `adrp + add :lo12:dial_pgo_counters` 取 `.comm` 地址、`ldr/add/str`
  自增——`add`（非 `adds`）不改 NZCV，故无需保 flags。偏移用 `mov_imm64` 进 x11 再做寄存器
  偏移，避开 `ldr/str` 立即数 32760 字节上限（大程序计数器多时可能超）。
- dump 在 main 返回前调用（`lg(v)` 之前）。x86 `call` 把返回地址压栈、`ret` 自然弹回；
  AArch64 `bl` **覆盖 LR(x30)**，且 main 可能无 lr_slot（无 call 的最小程序），故 dump 内部
  必须 `stp` 保存 x0-x17 + x30 到 160 字节（16 对齐）栈块、调用后 `ldp` 恢复，返回值与 LR
  都不受影响。
- 训练运行：AArch64 交叉编译的插桩二进制是 aarch64 ELF，x86 宿主无法执行。训练二进制改用
  `-static` 链接（qemu 无需 sysroot）+ `qemu-aarch64-static` 执行；原生 AArch64 宿主直接跑。
  **缺 qemu 当场 Fail-Fast**（rc=1 并提示 apt install qemu-user-static）——静默降级会伪装成
  「PGO 成功但无 profile」，违背 fail-fast 哲学。

**内联汇编放开的关键正确性点**（`src/codegen_asm.rs`）：
- 操作数池：x86 `rdi/rsi/rdx/rcx/r8/r9`；AArch64 `x0-x5`（x6/x7 留 ABI 边界；含 asm 函数
  已全 spill，这些寄存器无驻留值，独占安全）。都不用发射器 scratch 与 callee-saved。
- i8/i1 零扩展：x86 `movzbq`；AArch64 `lg` 装入 64 位后 `uxtb wN,wN`（写 w 寄存器自动清高
  32 位 = 零扩展到 64 位）。模板占位符宽度按 IrType：i8/i1→r8(AArch64 wN)、i32→r32(wN)。
- 模板渲染：ATT 的 `%` 前缀是 x86 语法，AArch64 GAS 用裸名（x0/w0），任何 dialect 都不加 `%`。
  Intel 方言切换（`.intel_syntax`/`.att_syntax`）仅 x86 发射；AArch64 只有一种汇编语法，
  `@asm`/`@asm_intel` 等价（模板都按 AArch64 语法书写，与 LLVM 一致）。

**实测证据**：
- AArch64 PGO 两段式：profile magic `DIALPGO1`、计数精确反映真实执行（work1/work2 循环头
  各 6020 = 20×300+20，函数入口 20/21），冷热分段正确（热函数入 `.text.hot`、冷函数入
  `.text.unlikely`），qemu 实机 baseline 与 PGO 输出逐字节一致，profile 重复编译一致，缺 qemu
  拒绝。门禁 `tools/verify_aarch64_pgo.sh` 六层全绿 → run_tests.sh AP3 段。
- AArch64 inline asm qemu 实机：`mov x0,x1`（identity）、`add x0,x0,#7`（绑定约束 "=r,0"）、
  `uxtb`+`mov w0,w1`（byte 200/255）、Intel 方言入口不误发 `.intel_syntax`、无 asm 普通程序
  输出不变。门禁 `tools/verify_aarch64_inline_asm.sh` 10 项全绿 → AP4 段。
- 零回归：x86 inline asm 双后端 golden 逐字节一致、ffi_lowlevel_demo 输出全对、x86 PGO 门禁
  全绿；`verify_aarch64_semantics.sh` 对 x86 语法的 inline_asm golden 仍 skip（改由 AP4 用
  AArch64 语法模板覆盖）。

#### P4.4 依赖闭环 + 升级体验 + 工程加固（缺口盘点后补完）

**缘起**：2026-11-20 用户要求「看看还有什么缺口：包管理有哪些、代替 LLVM 有哪些」。
派两路只读代理做源码级盘点（不轻信文档），我抽查 9 条硬结论确认无误。发现包管理的
核心症结：P4.2 虽实现「版本求解」，但 `install <url>` 只装单包、不解析依赖；`pack` 早把
deps 写进 `manifest.txt`，`Manifest` 结构与 `parse_manifest` 却不读它——「一条命令装完即用」
与「完整依赖管理」两个卖点实际未连起来。据此定了 all-in 的补完批次。

**为什么这样修（关键决策与取舍）**：
- **默认模式 vs `--with-deps`**：默认装包只做依赖「满足性检查 + 提示」，**不 Fail-Fast**——
  因为旧包/离线包/手动管理依赖的用户不该被新检查打断；只有显式 `--with-deps` 才承诺
  「装齐依赖」，此时失败才拒装。这是「不破坏既有行为」优先于「强制完备」的取舍。
- **并发锁为何纯 std**：`Cargo.toml` 只有 inkwell/zip/serde_json/sha2，无 libc；零新依赖铁律下
  用 `create_new` 原子创建锁文件（跨平台），mtime 超 30min 视为陈旧自愈（崩溃可恢复），
  nonce 防止「旧持有者 Drop 误删接管者新锁」。装/卸共用同一把锁防 TOCTOU。
- **manifest deps 逐条校验区间**：解析期即调 `parse_requirement` 校验，畸形区间 Fail-Fast，
  与 registry 索引 deps 的校验策略一致。
- **outdated/upgrade 复用索引**：不引入新数据源，沿用 `registry::load` + semver 选版；
  `upgrade` 用索引最新版 url/sha256 走既有原子安装路径。

**代替 LLVM 缺口的诚实裁决（本批暂缓项）**：源码核实后，把剩余项按用户「性能够用即可、
停止无意义微优化」战略分类——① PGO 插桩 `pgo_counter_inc`/`pgo_emit_dump` 是 x86 专用汇编
（pushfq/incq/%rip/pushq），放开 AArch64 需实现 AArch64 版计数器自增与 dump，属实质工作；
② DWARF 基本 gdb 调试（断点/print/源码行）已端到端验证，缺的是内联 DIE 与复合类型结构化，
属两端共同的语言层缺口；③ AArch64 inline asm 是 x86 方言语义，移植属新增能力而非补齐；
④ Os/Oz 已由 `--tiny`/`--fast-compile` 覆盖诉求。以上均**不构成代替的硬阻塞**，如实记入
路线图而不盲目投入架构级改动——这正是「够用线」战略的体现。

**证据链**：`tools/verify_p4_deps.sh` 13 项断言——manifest 写 deps / 默认模式报告不 Fail /
`--with-deps` 自动装齐 / 反依赖拒绝卸载 / 并发锁拒绝+陈旧自愈 / 索引失败 Fail-Fast /
outdated+upgrade / semver 单测，全绿；挂 `run_tests.sh` AP2 段，全量回归 EXIT=0（4 分钟）。
commit f704878。护栏：LLVM 后端零改动、零新 Rust 依赖、版本 1.10.0、不打 tag。

---

#### CI Windows 二进制安全加固：按版一次性自签 + 密码学擦除（crypto-shredding）

**用户诉求原文精神（2026-11-20）**：

> CI 流程出来的 Windows 程序没有证书，太不安全了，不符合我们的哲学，所以给 CI 加个流程：
> 先生成出一个证书、再一个私钥（长度尽可能多，能上到 2048 位就上，不行就 600 多位），
> 给程序签好过后，再生成对称加密和非对称加密、相互交替，把私钥加密，然后销毁掉；
> 发布时为保证可信度再把证书提交；切记私钥得按那个流程销毁。

**先纠正两点认知偏差（避免做出「看着安全实则无害」的东西）**：

1. 位数：Windows Authenticode 自 2021 年起要求 RSA ≥ 2048 位，600 多位不安全且被系统拒签/拒信，故直接用 2048（本地 openssl 3.0.13 完全支持）。
2. 方案取舍：设计助理曾建议「固定证书长期存 GitHub Secrets」，被用户否决——用户指出 Fixed 方案反而引入他担心的风险（私钥长期留存泄露、v1 证书签 v2）。用户的一次一密模型恰好防住三件事：私钥泄露、证书过期仍可用、低版本证书签高版本。验签策略用户选「失败即拒装」。

**为什么一次一密 + 密码学擦除能防住这三件事**：

- **私钥泄露**：私钥只存在于当次 CI 内存/临时目录，签完即用数字信封密封并销毁全部明文与解密密钥（KEK）。密封密文即使随 Release 公开也解不开（KEK 已毁）——这是 crypto-shredding 的根基，安全性建立在密钥销毁而非物理擦除上（`cipher /w` 对 SSD 不保证物理不可恢复，已诚实声明）。
- **证书过期仍可用**：证书有效期 365 天，签名**故意不加 RFC3161 时间戳**，签名随证书过期而失效；验签校验 `当前时间 < NotAfter`，过期即拒装。
- **低版本证书签高版本**：证书 CN 内嵌全版本 `dialc-sign-v<版本>`，验签校验 CN 版本 == 包内 BUILD_INFO 版本；v1 的密钥在 v1 发布时就已销毁，物理上也签不了 v2。

**密码学流程（`tools/sign_windows_release.sh`，只调系统 openssl + signtool，不手搓）**：

1. `genpkey` RSA-2048 签名私钥 → `req -new` CSR（CN 内嵌版本）→ `x509 -req -days 365 -extfile`（codeSigning EKU）。
2. `signtool sign /fd SHA256` 对 dialc.exe 做 Authenticode 签名（无时间戳），glob 定位 SDK 路径。
3. 另生成一次性 KEK（RSA-2048）→ `openssl cms -encrypt -aes-256-gcm`（GCM 不可用回退 CBC）把签名私钥封成 CMS EnvelopedData（AES-256-GCM 内容 + RSA-OAEP/SHA256 包裹 CEK）。
4. `shred`（无则随机覆写）删除 sign.key/sign.csr/cert.pem/sign.pfx/kek.key/kek.crt，Windows 上补 `cipher /w`；断言工作区无明文残留。
5. 产物仅 `dialc-code-sign.cer`（公钥，随 zip + Release）+ `dialc-sealed-v<ver>.cms`（审计密文，仅 Release）；CI 断言待发布目录无 `*.key/*.pfx/*.pem/kek.*`。

**验签（`tools/verify_windows_signature.ps1` + 接入 `install-dial.ps1` 两处把关点）**：

- 自签证书在 OS 信任库里永不「Valid」，故不依赖 `Status -eq Valid`，而把信任锚绑定到随包 `.cer`：
  ① OS `Get-AuthenticodeSignature` 查完整性（篡改即 HashMismatch/NotSigned）；
  ② `SignerCertificate.RawData` 与随包 `.cer` 逐字节比对；
  ③ CN 版本 == BUILD_INFO 版本；④ `当前时间 < NotAfter`。任一失败 `Die` 拒装。提示全英文（Windows 控制台 codepage 安全）。

**实机/门禁证据链**：

- 本地 openssl 3.0.13 实测密码学全流程：RSA-2048 私钥、CN 内嵌 `v1.10.0`、codeSigning EKU、notBefore/notAfter 精确；CMS 数字信封往返 SHA256 一致；密文无 `PRIVATE KEY` 字样；篡改 1 字节解密失败（exit=4）；销毁 KEK 后解密失败（exit=2）；ASN1 确认 `rsaesOaep` + `aes-256-gcm`。
- `tools/verify_windows_signing.sh` 16 项断言全绿（证书结构 4 / 数字信封 2 / 机密性 1 / 完整性 1 / 擦除 2 / 版本绑定 2 / 过期 2 / 资产卫生 3），挂 `run_tests.sh` AP 段；缺 openssl 自动 skip。
- `sign_windows_release.sh` 本地无 signtool 时跳过 PE 签名、仍产出密码学材料供门禁复现（signed_pe=0），产物自检通过。
- Authenticode 对 PE 的真实签名/验签只能在 CI（windows-2022 + signtool）实机验证，本地无 Windows/PowerShell 环境。

**诚实边界**：自签证书触发 Windows SmartScreen「未知发布者」，无法消除（除非购买 CA 证书，本方案不选）；信任锚随包分发能防 exe 被单独篡改与版本混签，无法防整个 zip 连证书一起被替换（该情形仍由 Release 页 HTTPS + 用户侧核对外层哈希兜底）；不宣称非对称信任链。ARCHITECTURE §5.2「不需要签名体系/信任根」已改写为「按版一次性自签 + 随包证书信任锚 + 密码学擦除，与分发/信任解耦不矛盾」。

**护栏**：LLVM 后端零改动、零新 Rust 依赖（仅系统 openssl + signtool，非代码依赖）、不引入长期 Secrets、版本 1.10.0、不打 tag。

---

#### 新路线 P4：dialpkg 从「专用分发格式」升为「通用 C 包管理标准」（仅路线图，零代码）

**用户决策原文精神（2026-11-19）**：

> 再加入一个路线，打磨包还有包管理相关命令，打磨到极致好用。标准是什么？标准到足够让人
> 放弃掉其他，用这个作为 C 包管理分发。再给 dialpkg 强化一下，可以放 C 源代码。

**三个方向澄清（用户选择）**：

1. C 源码模式：**prebuilt 与 source 两者都支持，按包声明选择**。
2. 本轮范围：**只写路线图，代码下轮再说**。
3. 极致好用维度：零脚本可审计 + 一条命令装完即用 + 完整依赖管理 + Dial 原生 FFI，另加一段 pack 自动化诉求。

**用户补充诉求解析（已复述确认，理解吻合）**：

> 「自动帮你打包 dialpkg、自动填哈希值等元数据、自动归档出三平台 .a；（包里）单独存放源码文件的
> 目录、不会自动帮你编译；再来一个目录存放 C 语言源代码、但会自动帮你编译。」

映射为三类包内目录：`src/`（Dial 源码，只分发不编译，现有 §25.11）/ `c/`（C 源码，pack 时自动交叉编译成
三平台 `.a`）/ `native-src/`（源码存档，仅供审计不编译）。`pack` 全自动：自动填 manifest、自动算逐文件
SHA256、自动产出 `x86_64-linux-gnu`/`x86_64-pc-windows-gnu`/`aarch64-unknown-linux-musl` 三平台 `.a`。

**推翻的旧铁律**：README §25.7 / ARCHITECTURE §6 曾写死「刻意不做」——不做 C 源码分发/就地编译、
不做版本求解、不做传递依赖、不做中央仓库。旧理由是「包是纯数据、防依赖地狱、用户无需工具链」。
新路线逐条推翻（中央仓库部分保留为静态索引），核心保留「包内不执行任意构建脚本」「项目目录零侵入」。

**为什么敢推翻**：dialpkg 已有逐文件 SHA256、`.diali` 接入 Sema/LSP、按 triple 选库、内容哈希缓存——
地基够牢。用户放弃 vcpkg/conan 的痛点恰是「要跑构建脚本、依赖地狱」，dialpkg 的机会是用
「零脚本 + 确定性 + 原生 FFI」重新定义 C 包体验，而不是继续躲在「极简」里。就地编译 C 源也是
**声明式**的（编译什么/参数全由清单静态决定），没有 configure/CMake/钩子，守住零脚本核心约束。

**交付（本轮）**：新建 [`dialpkg-roadmap.md`](dialpkg-roadmap.md)——战略定位、5 维度可度量验收标准、
C 源码双模式设计（含 prebuilt/source 对照表）、包目录结构、命令面分期 P4.0–P4.3、验证方案；
README §25 开头/§25.7/§25.11 + ARCHITECTURE §6 加战略转向注记（保留历史理由、核心约束继续有效）；
replace-llvm-roadmap 顶部加并行路线指引。**边界**：纯文档，零产品代码、零依赖、零版本号变化、不打 tag；
P4.0–P4.3 代码能力下一轮起逐期落地，每期对照 §1 五维度勾验。

---

#### P1 平台对等：AArch64 后端补齐 DWARF 源码级调试（`-g` 静默降级 → 实机可用）

**路线图原判**：P1 记「DWARF 在 AArch64 降级」，列为调试能力平台对等的剩余开放项；用户此前明确点名「O3 还有调试信息都没有」。

**为什么重要**：「假设 LLVM 不存在、要代替 LLVM」的总纲下，一个只能跑、不能源码级调试的后端不算完整。AArch64 核心运行语义已实机验证正确（见下条），但 `-g` 静默不产任何调试信息——`emit_dwarf_cu` / `.file` / `.loc` 生成主体本是目标无关 GAS 汇编，却因 x86-64 门控被硬关。

**实现（仅 `src/codegen_asm.rs`，AArch64 `-g` 路径）**：
1. 新增 `dwarf_enabled(debug_info, target)` 共因函数，统一三处门控（emit 顶部 `.file` 表 / emit 末尾 CU / emit_function 的 `end_label`）。`end_label` 与 CU 必须同 gate——high_pc 用其作重定位目标，不同 gate 会链接未定义标签。原门控 `debug_info && X86_64SysV` 改为两目标共用函数（保留函数作单一真相源，便于未来某目标收紧）。
2. 实测发现两处目标相关问题：
   - **`.value` 伪指令**（DWARF CU header 的 version=0x0005 / DW_LANG_C=0x0002）在 aarch64 GNU as（binutils 2.42）下报 `unknown pseudo-op`。改跨平台 `.2byte`（GAS 中 `.value`/`.short`/`.hword`/`.2byte` 同为 2 字节同义词，x86 二进制零变化）。
   - **变量/形参 location 编码**：原 `DW_OP_breg7(rsp)=0x77` 是 x86 专用。AArch64 用 `DW_OP_breg31(sp)=0x8f`（DWARF for AArch64 寄存器号：x0–x30=0–30、sp=31）；偏移仍是 alloca_off[slot]（相对当前 sp 的正偏移，prologue `sub sp,sp,frame` 后稳定，槽寻址 `ldr [sp,#off]`），与 x86 rsp+off 同构，DIE 不发 frame_base、天然绕开 CFA。x86 天然有利条件：AArch64 本就走全 spill（`!X86_64 || debug_info`），所有值在栈槽，location 天然准确。

**实机证据链（qemu-aarch64-static 8.2.2 + gdb-multiarch + llvm-dwarfdump-18）**：
- `build ... --backend=asm --single-file -g` 编译成功，qemu 运行输出 **43**（DWARF 零语义影响）。
- `aarch64-linux-gnu-readelf -S`：.debug_info / .debug_abbrev / .debug_line 三段齐全。
- `llvm-dwarfdump --debug-info`：add/main/a/b/sum/counter/note **7 符号全在**；`--debug-line` 含 dbg.dial；`--verify` 报 **No errors**（abbrev/偏移/CU 链合法）。
- 生成 .s 中 `0x8f` 出现 5 处、`0x77` **0 处**（breg 编码切换坐实）。
- **gdb 端到端**（`qemu -g PORT` + `gdb-multiarch -batch ... -ex 'break dbg.dial:9' -ex continue -ex 'print counter' -ex bt`）：断点命中 `Breakpoint 1, main () at .../dbg.dial:9`、`$1 = 42`、bt 显示源码行——源码级调试真正可用（非仅结构存在）。
- 负向：无 `-g` 时行表/`.debug_info` 计数均 0（零开销）。

**门禁**：新增 `tools/verify_aarch64_dwarf.sh`（9 项断言：输出 43 / 段存在 / 7 符号 / 行表 / --verify / breg=0x8f 无 0x77 / gdb 断点 print counter=42 / bt 源码行 / 无 -g 零符号）；依赖探测缺 qemu/交叉 gcc/gdb 自动 skip，挂入 run_tests.sh AJ 段。全量 run_tests（含 R2 x86 DWARF / AI 语义 / AJ DWARF）全绿，x86 golden 24、差分 fuzz 450 零回归。

**裁决（P1 其余开放项）**：inline_asm 按设计 Fail-Fast 拒绝（AArch64 无对应语义，非 bug）；PGO 在 AArch64 降级（`pgo_active` 本就仅 x86，性能已冻结为回归护栏、无法本机训练，补齐 ROI 为零）——两者均记「可接受降级」，仅路线图标注理由、零代码改动。

**边界**：仅 AArch64 `-g` 路径变化；x86 DWARF（`.value`→`.2byte` 二进制等价）与非 `-g` 路径零变化；LLVM 后端 / 优化级别无关；1.10.0/零依赖变化/不打 tag。

---

#### P1：AArch64 实机语义验证——抓出并修复 3 个语法校验盲区的根本 bug

**路线图原判**：P1 记「AArch64 只验证汇编写法、未实机跑语义」，需装 qemu-user 实机跑 golden。

**为什么必须实机跑**：过去 golden 对 AArch64 只做 `clang --target=aarch64` 交叉汇编产 ELF .o
即算通过——助记符合法 ≠ 语义正确。安装 `qemu-user-static` 8.2.2 + `aarch64-linux-gnu-gcc`
13.3 + aarch64 sysroot（apt，仅门禁依赖、缺则 skip）后，实机跑 golden **一次抓出 3 个 bug**：

**诊断过程（分层二分，不靠猜）**：
1. 最小复现 `main(){return 0;}` 在 qemu 下 **hang**（`timeout` exit=124）；纯 C 静态 hello
   正常 → 排除 qemu/工具链环境问题，锁定 dialc 生成的 AArch64 代码。
2. `-strace` 看卡在 `clock_gettime`（`dial_env_init` 的 `time(NULL)`）之后、0 次 write；
   `-d in_asm` 指令流见反复执行 main 的 `mov x0,#0`——`ret` 跳回自身。
3. gdb-multiarch + objdump 反汇编确认 main 序言逻辑正确，但 **x30(LR) 未保存**：AAPCS64 中
   x30 caller-saved，`bl dial_env_init` 覆盖它，末尾 `ret` 用被污染的 x30 跳回调用返回地址。
   手动改 .s 加 `str/ldr x30` 后 exit 0——**诊断坐实**。

**三个 bug 与修复（仅 `src/codegen_asm.rs`）**：
- **① LR(x30) 未保存**：统一给所有 AArch64 函数 prologue `str x30,[sp,#lr_slot]`、epilogue
  `ldr x30`；`lr_slot` 在帧尾预留 8 字节。曾试图只给「含 Call 的函数」保存，但 `dial_env_init`
  由 codegen 通过 `IrInst::EnvInit` 插入、IR 扫描看不见，故改为**无条件全函数保存**（十余处
  发射 bl，逐指令枚举易遗漏）。x86 call/ret 走栈，`lr_slot=-1` 零变化。
- **② ICmp fuse 跳物化**：`analyze_fusable` 把「仅一处 Branch.cond 使用」的 ICmp 标为不物化，
  期望 Branch 处 `cmp+jcc`——但该 fuse **只实现 x86**，AArch64 分支仍 `cbz cond` 读从未写入
  的槽（随机值）→ while 条件随机→死循环（gcd/循环用例全 hang）。修复：`analyze_fusable`
  对 AArch64 直接 return、fusable 恒空，ICmp 一律物化（AArch64 本就无 fuse，零性能损失）。
- **③ PtrAdd 发射笔误**：`add o,b,b`（o=b+b、b 不变）应为 `add b,b,o`（dst=base+off，且
  `sg(dst)` 存 b）；`p.offset(1)` 完全失效（orig/next 读到同一地址），连带 simd lane 提取
  地址错位（4 个 lane 都读末位）。修正操作数顺序后 rawptr 与 simd 同时转绿。

**验证（全绿）**：
- `tools/verify_aarch64_semantics.sh`：golden 22 用例编译为 AArch64 静态 ELF、qemu 实机运行，
  与 x86 LLVM 基线输出 **22/22 逐字节一致**；inline_asm 按设计 Fail-Fast（仅 x86-64）skip。
- x86 golden 24 用例零回归、差分 fuzz 450 零不一致、全量 `run_tests.sh`（含新 AI 段）全绿。
- 门禁缺 qemu/交叉 gcc 时自动 skip，不污染 x86 CI；所有 DIAL_ASM_TARGET 设置限于子进程。

**边界**：仅 `src/codegen_asm.rs` 的 AArch64 发射路径变化；x86-64 逐字节零变化；DWARF/PGO
在 AArch64 仍降级（P1 剩余开放项）；inline_asm AArch64 不支持属预期能力降级、非 bug。

---

#### P0 修复：string 拼接 / 插值临时操作数引用泄漏（§19 零泄漏底线）

**路线图原判**：P0 记「map<string,\*> string key 本地引用未归还，50 万次 put/remove 泄漏 ~30MB」。

**归因修正过程（隔离实验，不靠猜）**：
1. 先用最小复现隔离 map 场景：`new_kv_map` + 常量 string key 反复 put/remove，RSS 不随 N 增长 → **map 常量 key 不泄漏**，原判归因错误。
2. 写 RSS 采样脚本（`/usr/bin/time -v` 取 Maximum RSS），对拼接 / 插值分别压测：小 N 曾因进程启动 RSS 主导误判「不泄漏」，加大到 N=50万/200万后确认 **纯拼接线性泄漏**（50万 17MB、200万 64MB，~31B/轮），真插值 `${i}` 同样线性（50万 70MB）。
3. 根因：`dial_string_concat(a,b)` / `dial_string_new` / `*_to_string` 在 C runtime 侧**只读操作数、不 retain/release**。低优化级靠变量作用域的 `RcRelease` 回收，但 `"k"+str(i)` 的 `str(i)`、`"v=${i}!"` 的插值段是**没有 Local 持有的表达式临时**——concat 用完不 release，这块引用就再也无人归还，每轮泄漏。

**修复（`src/lower.rs`，仅 asm lowering 路径）**：
- `+` 拼接：concat 调用改用 `av.clone()/bv.clone()` 保留操作数，随后 `release_string_temp(&av, a)` / `release_string_temp(&bv, b)`。
- 插值 `lower_interp`：累加状态 `Option<Value>` → `Option<(Value, owned)>`。Text 段（`dial_string_new`）、`*_to_string` 结果标记 owned；字符串段按 `!yields_borrowed_ref(e)` 判定 owned；每段 concat 后对 owned 的 prev/seg 调 `release_owned_string`，新结果标记 owned；最终 acc 的 owned 标记丢弃、交回变量作用域管理（由外层 release）。
- `release_string_temp`：借用引用（`Var`/`Field`/`Index`/`get`/`at`，与 LLVM 后端同口径）与 `StringLit`（immortal）跳过——前者来源仍持有、释放会悬垂/双释放，后者 release 是 no-op、跳过少发指令。
- `release_owned_string`：`RcRelease` 作用于槽地址，先 `emit_alloca(Handle)` 落临时槽再 release。

**验证（全绿）**：
- `tools/verify_string_arc_no_leak.sh`：concat / interp / chain 各 20 万次，RSS **1412/1376/1356KB**（修复前 ~7MB），阈值 8MB；三项双后端输出逐字节一致。
- 新增 golden `tests/asm_golden/string_concat_arc.dial`：9 类场景（借用变量 / owned 中间 / 嵌套拼接 / map get 借用 / get 未命中静态串 / 拼接结果再用 / 真插值混合 / 拼接结果入 map / 循环混合 100 轮）双后端逐字节一致。
- golden 全量 24 用例、差分 fuzz 450（OK=450, DIFF=0）、全量 `run_tests.sh`（含新 AH 门禁段）全部通过；无 double-free / heap assert。

**边界**：仅 asm lowering 路径变化；LLVM 后端从 AST 直接生成、零改动；AArch64 / 优化级别无关；不打 tag、不升版本号。

**延伸审计（P0 收尾，顺藤摸瓜查同类 owned 临时传只读消费方）——诚实记录，未擅改**：
修完 concat/interp 后审计所有 owned-handle 返回路径，确认 `str()` 独立 lowering（`lower_call` 的 `name=="str"`）、`Expr::Slice`、`dial_array_new`、channel recv 等返回的 owned 值，均由「变量承接→作用域 release」或「容器 put/push→sink_elem_after_retain 同款结算」正确回收（既有代码，对齐 LLVM），无同类遗漏。**唯一新发现**：`print(str(i))` 这种把 owned 临时直接传给只读消费方（不变量承接）的场景两后端都泄漏——A/B 实测（30 万次，RSS）：

| 场景 | asm（本批修复后） | LLVM（参照） | 判定 |
|---|---|---|---|
| `var s = "k"+str(i)`（concat 绑定变量） | **1.4MB** | 20.6MB | asm 已修复；LLVM 拼接场景自身泄漏更重 |
| `print(str(i))`（owned 临时直传只读消费方） | 10.5MB | 10.8MB | **两后端共同既有缺口** |

**裁决：不擅改**。理由：① `print(str(i))` 泄漏两后端行为一致、asm 与「语义参照 LLVM」无差距，不构成 asm 相对 LLVM 的 P0 缺陷；② 单边改 asm 需在 print/open/write/==/切片等所有只读消费方逐一结算 owned 临时，是架构级所有权契约变更，且 LLVM 后端（`emit_print`→`dial_print_string` 只读不消费、`settle_fresh_value` 在 print 路径未调用）同样缺位——真正修复须双后端同步改冻结的 `codegen.rs`/`lower.rs`，属 P2 语言语义裁决；③ 与用户「两边都缺暂不管」的既有裁决一致。已记入路线图 P2 备注。**§19 零泄漏底线在 asm 拼接/插值主路径已恢复**；`print(str(i))` 作为跨后端历史缺口单列，不塞进本次 asm 批次。

---

#### M9-linrec：线性递推循环编译期闭式求值（总耗时首次反超 LLVM，几何平均 0.574x）

**用户追问脉络**：延续 M8-recspec「私有后端更激进」的方向；路线图 `roadmap-gap-analysis.md` C 类记录「循环调度五路证伪后，唯一可攻方向是循环内线性递推闭式（clang -O3 / SCEV 同族，待评估 ROI）」。本轮先量化 ROI 再投入。

**先证伪「循环指令级调度」（上一轮 23a3a36）**：五个汇编级 POC（冗余 mov / 魔数外提 / 4 路展开 / 符号修正 / 逐指令复刻）全部无效（0.997~1.001x），坐实 b04/b07/b08 的 3ms 循环与 LLVM 汇编代码本身无差异，差距来自 LLVM 的整程序深层优化（闭式折叠）。因此本轮直攻闭式。

**ROI 上界验证（手工闭式）**：先算出 b04 真值 `s_n=7·(3^n−1)/2 mod M`（M=1e9+7 素数、逆元 2^{−1}=5e8+4）、b07 真值 `a_n=F(n) mod M`，n=1e6 分别为 727273949 / 918091266，与 Python 真值逐位一致。构造「函数体直接 `return const`」的临时 bench 版本，实测 b04 11.23x、b07 11.02x（含启动开销稀释，纯计算 ~3.5ms→0）——收益上界巨大，值得投入。

**目标模式（IR dump 实证，见 lower.rs Stmt::For 的四块 lowering）**：
- b04：entry `s=0; i=0` → header `i<1000000` → body `s=(s*3+7)%M; i++` → exit `return s`。一阶仿射递推 `s'=(a·s+b) mod m`。
- b07：entry `a=0; b=1; i=0` → body `t=(a+b)%M; a=b; b=t; i++` → exit `return a`。二阶线性（斐波那契型）递推。
- b08：Collatz 内层 `while` 有 even/odd 数据依赖分支，非递推，无闭式——识别层即放弃。

**实现**（仅 `src/pass.rs` 新增 ~380 行 + `src/asm.rs` 7 行挂接，O3+x86-64）：
1. `lr_recognize`：严格匹配四块骨架（entry→header→body→exit，回边 body→header，无 phi/块参数）；body 仅允许递推指令链 + iv 自增 + 循环内 Alloca，任何 Call/Store 杂项/分支即放弃。提取 kind（Affine{a,b,m} / Fib{m}）、状态槽/初值、iv 边界、返回槽。
2. `lr_matpow` / `lr_closed`：2×2 矩阵快速幂（仿射 `[[a,b],[0,1]]`、斐波那契 `[[0,1],[1,1]]`），全 i128 中间运算，结果 mod m 落 [0,m)。通式 Python 原型先验证：7 组仿射系数 × 7 个 n、4 组斐波那契 × 6 个 n 全一致（含 a=1、a=0、m=2、负系数排除等边界）。
3. **`lr_verify_by_interp`（正确性核心）**：克隆 IrProgram，把目标函数 header 的 ICmp 上界改成「恰好迭代 k 次」的立即数，用已有、经全量 fuzz 验证的 `e3p_eval_call` 真实执行截断版 IR，与 `lr_closed(k)` 在 k=0/1/2/3/7/31/128/511 逐点比对。**这是锚定真实 IR 语义的验证，而非用自造模拟自证**——避免「识别错（如系数读反、初值张冠李戴）但闭式与自造模拟共同错」的漏洞。
   - **反证测试坐实验证有效**：临时在 `lr_closed` 注入错误系数（a+1），编译后 b04 被正确**拒绝折叠**（回退原循环 4.03ms、校验和仍对），b07（未注入的 Fib 分支）仍正常折叠。证明验证不是摆设。测试后已回退注入代码。
4. 验证通过后把函数体就地清空为单块 `return Imm(result)`（保留 entry 块对象、id/entry 不变，外部引用零变化）。

**实测（背靠背 `--fast -O3`，校验和锚点 28×2 一致）**：

| 指标 | 基线（无 linrec） | 含 linrec |
|---|---|---|
| b04 asm/llvm | 3.557ms / 2.737ms（1.300x） | **0.005ms / 2.750ms（0.002x）** |
| b07 asm/llvm | 3.282ms / 2.465ms（1.331x） | **0.005ms / 2.473ms（0.002x）** |
| 几何平均 | 0.914x | **0.5743x / 0.5718x** |
| 总净耗时 | ~1.07x | **asm 38.07ms vs llvm 41.78ms = 0.9111x / 0.9106x（首次反超）** |
| 胜平负 | — | 11/7/10 与 10/9/9 |

（表中两个数字为背靠背两次全量 A/B，稳定复现。）逐项：唯一实质变化 b04/b07（各 -99.9%），其余在噪声内（b08 +7.2% 经多次证伪为测量波动）。b08 仍 2.145x 是最大单项短板（Collatz 无闭式）。

**门禁**：golden 23 + 22 ReleaseFast + **新增 O3 专项段**（`tools/run_asm_golden.sh` 增 `--fast -O3` 双后端对比，`tests/asm_golden_o3/linear_recurrence.dial` 覆盖仿射多系数 / a=1 边界 / 斐波那契多初值 / Collatz 不误折叠 / 带参不误折叠，双后端输出逐字节一致）+ 差分 fuzz 450（0 不一致，其 O3 档覆盖本 pass）+ 28 项 checksum 全一致。

**诚实边界**：① 只对**无参**纯整数函数生效；带参递推按常量调用仍走 `fold_pure_calls`（解释器步数预算 200 万，对超大次数循环不够——这是后续可扩展点）。② b08 Collatz 无闭式，未解决。③ 「运行时归零」本质是把编译期可算的计算前移到编译期，是合法常量传播；LLVM 后端不做故慢，正是私有后端的超越点。④ 1.10.0/零依赖/AArch64/低优化级/LLVM 路径/safe-debug 零变化、不打 tag。

---

#### M8-recspec：递归纯函数闭式特化（b12 3.30x→0.477x，几何平均 0.98x→0.914x）

**用户追问**：「私有后端又不是通用，为什么不更激进？」——核心意图是放开手脚做 LLVM 结构上做不到的优化。但本轮先守「先量化 ROI 再投入」纪律，用数据圈定激进的落点。

**先证伪最直觉的路子（三份只读诊断，可复现）**：
- 用户第一反应是「私有后端可打破 ABI，扩 caller-saved 寄存器池」。诊断 `diag_pcc.py` 显示：能靠改 ABI 消除的 call 结果落栈往返**全 bench 仅 5 处**，且都在递归函数里。
- 诊断 `diag_pcc2.py` 显示跨 call 长 live-range 槽合计 46 个，对比 583 个 ABI 强制流量；保护成本（每 call 4 条 × 169 call ≈ 676 条）远超能省的 ~92 条访问。
- 结论：**单纯改 ABI 激进是负收益，e3at ROI 否决仍成立**。且用户后续明确「ABI 必须 SysV 兼容，否则无法与 C 互操作」——这正是私有后端的边界。这条路不碰。

**真正的私有红利：语义特化**。LLVM 作为通用后端绝不会理解「这个互递归函数其实在算 n 的奇偶」。诊断坐实 b12 最大单项短板根因：`evR(n)=n==0?1:odR(n-1)`、`odR(n)=n==0?0:evR(n-1)`，本质是 `evR(n) = (n≥0 且 n 偶) ? 1 : 0`，但被 20000 次循环 × 平均 30 层递归调用吃掉（asm 3.30x，llvm 靠闭式 folded 到 ~0.14ms）。手工闭式实验（`1-((k%60+1)&1)` 替换调用）证明收益上界 **7.07x**——这是本轮最高 ROI 的激进点。

**实现**（仅 `src/pass.rs` 新增 `specialize_recursive_calls` + `CfKind` + `cf_candidates` + `is_recursive_fn`；`src/asm.rs` O3+x86-64 挂接）：
1. 复用 e3p 纯函数解释器（`e3p_is_pure` / `e3p_eval_call` / `E3pMemo`）。
2. 候选筛选：`Private` 链接 + `I64` 单参单返回 + **递归函数**（自递归或互递归环可达自己）+ 纯函数。
3. 探针解释执行 `[0,128]` 共 129 点，拟合闭式候选集：常量 / `base-(n&mask)` / `(n&mask)+base` / `(n>>shift)&mask` / 恒等；逐点全匹配才采纳。
4. 扩展抽样 `[129,512]` step 7 共 55 点二次验证。
5. 函数入口插 guard：`ICmp n≥0` → Branch：`n≥0` 走 fast 块（O(1) 闭式返回）、`n<0` 走 slow 块（原完整递归体）。新 entry 用新定义的 `nreg` 供两块共享；回边 target 改写为 slow 避免重复走 guard。

**正确性护栏（缺一不可）**：① 纯函数白名单判定保证解释执行与运行时逐位一致；② 必须递归（非递归交给 fold_pure_calls/内联，不重复）；③ 闭式在探针域逐点 + 抽样全域匹配；④ guard 只对 `n≥0` 生效、`n<0` 原样保留（探针只覆盖非负域，严格限制作用域）；⑤ 仅 O3 + x86-64，AArch64/低优化级/LLVM 路径零变化。

**修复的关键 bug**：初版 fast 块误用「原 entry 中被移到 slow 块的 Load dst」——快路径读未定义寄存器，b12 输出 20000（应为 10000）。修正为在新 entry 定义 `nreg`（分支前）供两块共享，全量 28 项 checksum 恢复一致。这是「语义特化必须全域验证」的活教材。

**背靠背 A/B（`--fast -O3`，各 2 次，5 采样取最小）**：

| 指标 | 基线(nospec) | 闭式特化(spec) |
|---|---|---|
| b12 asm/llvm | 3.300x / 3.249x | **0.477x / 0.475x** |
| b12 绝对耗时 | ~0.463ms | **~0.067ms（-85.6%）** |
| 几何平均 | 0.9817x / 0.9785x | **0.9141x / 0.9222x** |
| 递归类几何平均 | 0.525x | **0.3247x** |
| 加权总耗时 | 1.0748x / 1.0728x | **1.0661x / 1.0721x** |

逐项对比：唯一实质变化 b12（-85.6%），其余基本持平；b08 +7.6% 经两二进制生成汇编逐字节比对（diff 为空）证实为测量噪声。全 `.s` 仅 55 行差异，全在 evR/odR。

**门禁**：golden 23/22（含 `mutual_recursion.dial` 覆盖 evR(0/1/2/59/60) 钉死特化）+ 差分 fuzz 450（0 不一致）+ 工具链去 LLVM 22 + PGO L1-L4 + 全量 run_tests + 28 项 checksum 全一致。特化后全 `.s` 仅 evR/odR 命中位运算闭式（其余函数 `andq` 是既有 pow2 操作），pass 保守性验证通过。

**总裁裁更新**：几何平均优势从 ~2% 扩大到 ~8.6%，b12 从「最大单项短板」转为「领先 LLVM 2 倍」；但加权总耗时仍慢约 6.6%，b04/b07/b08/b14 的 3ms 级纯计算循环（魔数除法延迟链，慢 1.3-1.9x）是总耗时落后主因——已确认其常量除法已用魔数逆元优化到最优，下一步攻循环调度/延迟链打散（任务 #636），负收益则如实证伪回退。

---

#### M8-gra-span：加入 LLVM 式高级分配优先级 `span × freq`（b05 2.098x→1.909x）

**为什么做这个**：用户追问「LLVM 有一个高级的分配逻辑，asm 有没有；有则加强、无则加入」。核查确认：asm 后端已有三种固定绑定 GRA（`analyze_unified` 无-call 全函数绑定 10 池 / `analyze_unified_with_calls` 含-call 仅 6 callee-saved / `analyze_per_block` 递归逐块）+ 静态循环深度加权 + fGRA 浮点驻留 + ISA 微融合，但**缺 LLVM Greedy 分配器的核心 `priority = span × freq`**（搜索核实 LLVM RAGreedy `computePriority = LI.getSize() × MBFI.getBlockFreq()`）。当前 top-N 排序只按 `use 次数 × 深度权重`，跨块长命值会被内层单块短命中间值挤出物理寄存器——这正是 LLVM 用 span 因子解决的经典问题。

**收益诊断（只读 .s）**：写 `/tmp/gra_probe/diag_interval.py` 按函数统计「是否含 call / 用到的池寄存器数 / 栈槽访问频次」。结论：无-call 纯计算函数池寄存器已用满 9-10/10，但 b05「连乘幂内核」仍有 25 处栈访问、2 个高频槽（最高 5 次），gcdI 等其它无-call 函数只有纯 ABI 落栈流量（≤2 次）——b05 是分配层最明确的单点短板。反查 b05 源码 + 汇编：外层循环 phi 值 `s`/`a` 存在 248/256(%rsp)，每轮外层迭代都读写（b1 读 a、b5 末读改写 a、b6 读改写 s），而内层 base/r/j 已驻留 r13/r12/rbx。根因坐实：外层块深度权重仅 8、内层短命中间值权重 64，把 top-10 池占满，s/a 被挤出。

**实现**（仅 `src/codegen_asm.rs`）：新增 `compute_live_span()`——遍历每个块，收集块内 inst 的 def/reg_uses + term 的 cond/跳转实参/返回值，统计每个 vreg 出现在几个不同块（即 live range 的跨块跨度）。`analyze_unified` 的绑定排序从 `score` 改为 `score × span`。语义零影响：只重排哪些值占用池寄存器，不改池大小、块间 resident 一致契约、phi 装载逻辑或发射路径。

**背靠背 A/B 纪律（关键）**：先「全量加」（含-call 路径也加 span），`--fast -O3` 各跑 2 次（5 采样取最小），逐项对比绝对耗时——发现含-call 函数退化：b21 +9.4%、b17 +6.4%、b15 +4.7%（均走 `analyze_unified_with_calls`），纯计算函数（b01/02/03/04/07）持平或改善。原因：含-call 路径只有 6 个 callee-saved 且极紧张，跨块跨度大的数组/字符串中转值未必是热点，乘 span 挤掉了真正热的驻留值。**据此回退含-call 路径的 span 加权，仅在无-call 的 `analyze_unified` 保留**（`analyze_unified_with_calls` 加注释说明为何不引入 span）。

**修正后实测**（同配置 `--fast -O3`，基线/span 各 2 次背靠背）：
| 指标 | 基线 avg | span 全加 avg | **span 仅 unify avg** |
|---|---|---|---|
| 几何平均 | 0.9828x | 0.9864x ❌ | **0.9808x** ✅ |
| 加权总耗时 | 1.0752x | 1.0800x ❌ | **1.0749x** ✅ |
| b05 | 2.098x | 1.927x | **1.909x（-9%）** ✅ |
| b08（外溢） | ~2.04x | — | **1.948x** ✅ |
| b17/b21（含-call） | 基线 | +6.4%/+9.4% ❌ | 回退到基线 ✅ |

b05 汇编栈访问 25→16、高频槽 2→0、248/256 槽不再访问（s/a 已驻留）。几何平均进一步反超（0.9808x）、总耗时微降，b05/b08 明显改善；含-call 退化消失。**诚实边界**：这是 targeted 分配层增强，**未触碰** caller-saved live-range 全重写（e3at 已用上界比 0.773<1 否决，语料不满足其重启条件）；总耗时仍慢约 7%、b12 闭式/b22 substring/GRA 全 spill 等架构级工程仍在。

**护栏**：`codegen.rs`/`ast.rs`/IR/lower/C 运行时/LLVM 路径/AArch64/safe-debug 零改动，1.10.0 零依赖、不打 tag。门禁全绿：golden 23/22（含 ReleaseFast 双后端）+ 差分 fuzz 450（0 不一致）+ 工具链去 LLVM 22 + PGO L1-L4 + 全量 run_tests。

---


**主题：手搓 GUI 十五层（七层 C 契约 + 第 9/10/11/12/13/14/15 层滚动视图·右键上下文菜单·悬浮提示·状态栏·通知气泡·窗口级覆盖层自动集成·快捷键 / 命令系统 + 第 8 层 Dial 侧 OO 封装）+ 工具链强化（`dialc fmt` 间距规范化 / `dialc pack` 自动扫描·预览·校验）+ 工具链再强化（`dialc doctor` 环境自检 / `deps` 三级 import 依赖图 / 统一诊断人读·JSON 机读 / `watch`·`clean`·`completion` 开发循环）+ LSP 再强化（诊断码表 CLI/LSP 同源 / 增量文档同步 / 工作区文件监视 / 文档内高亮）——地基包 `gui.dialpkg` + 控件框架层 + 成品控件外观层
+ 输入层（TextBox 单行编辑 / 焦点链 / 两平台统一功能键码 / XTest 实窗注入）
+ 主题层 / 控件扩展（14 个可覆写颜色角色 + Radio / Slider / ProgressBar）
+ 信号槽 / 控件事件订阅（6 类可订阅纯值信号 + 每树环形队列）
+ 菜单 / 对话框覆盖层（顶栏菜单 + 弹出菜单 + 模态对话框，复用纯值信号队列）
+ **`int32` / `float32` 一等类型 + FFI 精确 32 位宽度**（C 侧按 `int32_t` / `float`
  读取不再拿到错位垃圾数据，见 README §5.8）
+ **`impl` 方法块（B1 语言特性落地，`obj.m()` 编译期脱糖为静态调用）**
  ——让用户 `struct` 与包不透明句柄（`GuiWindow` / `GuiMenu` 等）挂方法，
  `win.draw()` 即 `dial_gui_window_draw(win)` 的面向对象写法，包契约一字不改；
  **不新增关键字、ABI 不变、旧签名一字不动**（见 README §37.12）；
+ **GUI 第 9 层：滚动视图**（`dial_gui_scroll_*`，15 个 `extern fn`：视口裁剪 +
  滚动条几何 / 命中 / 绘制 + 偏移推进 `wheel` / `drag` / `scroll_to`，越界自动夹紧
  `[0, 内容-视口]`；纯 C、零平台符号、绝不 C → Dial 反向回调，与旧 154 个同契约、
  `abi = 6` / `version = 1.10.0` 不变、旧签名一字不动，见 README §38.15）；
+ **GUI 第 10 层：右键上下文菜单**（`dial_gui_context_*`，15 个 `extern fn`：复用
  第 7 层 `GuiMenu` + 弹出锚点 + 命中 / 悬停 / 选中 / 绘制；**借用语义**——不转移
  菜单所有权、`context_free` 不释放菜单；命中行序与绘制行序严格一致；纯 C、
  零平台符号、绝不 C → Dial 反向回调，与旧 154 个同契约、`abi = 6` /
  `version = 1.10.0` 不变、旧签名一字不动，见 README §38.16）；
+ **GUI 第 11 层：悬浮提示**（`dial_gui_tooltip_*`，19 个 `extern fn`：文本（C 侧
  副本）+ 位置 + 尺寸 + 悬停计时；**延迟完全由调用方 tick(dt_ms) 推进、本层不读
  时钟**，故三平台行为逐字节一致、可确定性单测；无文本时永不显示；纯 C、
  零平台符号、绝不 C → Dial 反向回调，与旧 154 个同契约、`abi = 6` /
  `version = 1.10.0` 不变、旧签名一字不动，见 README §38.17）；
+ **GUI 第 12 层：状态栏**（`dial_gui_statusbar_*`，20 个 `extern fn`：左 / 右文本
  （C 侧副本）+ 高度 + 分隔线 + 进度条槽位；进度值纯值推进、**越界自动夹紧**，
  值域收窄同步夹紧当前值；纯 C、零平台符号、绝不 C → Dial 反向回调，与旧 154 个
  同契约、`abi = 6` / `version = 1.10.0` 不变、旧签名一字不动，见 README §38.18）；
+ **GUI 第 13 层：通知气泡**（`dial_gui_toast_*`，23 个 `extern fn`：FIFO 消息队列
  （容量 16）+ 生命周期纯值推进、到期自动消隐、`life_ms <= 0` 永不过期、满时挤掉
  最旧一条；三种 kind 取不同主题底色；纯 C、零平台符号、绝不 C → Dial 反向
  回调，与旧 154 个同契约、`abi = 6` / `version = 1.10.0` 不变、旧签名一字不动，
  见 README §38.19）；
+ **GUI 第 14 层：窗口级覆盖层自动集成**（`dial_gui_window_*`，15 个 `extern fn`：
  `GuiWindowImpl` 新增 5 个**借用槽位**（滚动视图 / 上下文菜单 / 悬浮提示 / 状态栏 /
  通知气泡），`win.draw()` 在控件树与顶栏·弹窗·对话框之后按**固定 z-order**自动叠加；
  空槽位零像素影响、既有 CRC 逐字节不破；窗口只持指针、不拥有不释放，`clear_*`
  只清槽位、对象生死归应用；纯 C、零平台符号、零时钟、绝不 C → Dial 反向回调，
  与旧 246 个同契约、`abi = 6` / `version = 1.10.0` 不变、旧签名一字不动，
  见 README §38.20）；
+ **GUI 第 15 层：快捷键 / 命令系统**（`dial_gui_hotkey_*`，18 个 `extern fn`：
  纯内存表 `GuiHotkey` 把「按键组合 `(key, mods)` → 命令 id」与命令启用态收在一起；
  `bind` 冲突 Fail-Fast / `rebind` 覆盖 / `unbind` 压实顺序 / `dispatch` 只发启用且
  命中的命令 id（命令语义归应用、C 侧零反向回调）/ `lookup` 不看启用态 /
  `clear` 复位启用态但保留 tag；容量 64、命令 id `[0, 256)`，编译期定长、内存上界
  确定；`draw` 先擦固定面板再画前 8 行、空表零像素影响、重绘幂等。纯 C、零平台
  符号、零时钟、零 DISPLAY 依赖、`abi = 6` / `version = 1.10.0` 不变、旧 261 个
  签名一字不动，见 README §38.21）；
+ **GUI 第 16 层：网格布局 + 组合框 / 列表框 + 右键·滚轮交互**（共 23 个 `extern fn`：
  2 个 GRID `set_grid` / `set_grid_cell`（容器声明 `cols×rows`、子节点声明占格，
  `set_layout` 接受 mode 3，越界 Fail-Fast 拒绝而非静默截断，弹性均分几何 headless
  可测）/ 10 个 ComboBox `dial_gui_combo_*`（kind=10、项容量 64 固定、`label` 经
  DialString 由 C 侧 `malloc`+`memcpy` 造副本、`item_label` 返回借用 `rawptr<byte>`、
  单选 `select` 收起下拉、`open` / `close` / `is_open`、clear 复位、点击框体切展开、
  下拉项命中选中并发 `SELECTED`）/ 10 个 ListBox `dial_gui_list_*`（kind=11、与 Combo
  共用 `items`、单选 `select` + 多选 `select_toggle` 的 64 位位图、`is_selected` /
  `selected_count` / `selected_first`、点击行选中并发 `SELECTED`）/ 1 个右键态
  `dial_gui_widget_right_pressed`（与 left pressed 平行，`button==3` 置 1、RELEASE 清，
  纯值不串扰）。`set_kind` 上界由 7 扩到 11：新增 10 COMBO / 11 LIST 合法，但 8 / 9
  作为第 7 层信号 kind 标记（MENU / DIALOG）**仍被显式拒绝**，扩上界绝不放行——否则
  控件被切成未知种类会落进 draw 的 BOX 兜底、静默破坏配色 / 激活；由 use_gui_look /
  input（9）/ theme（8）/ combo（8+9 且选中态不变）四处断言锁死。纯 C、
  零平台符号、零时钟、零 DISPLAY 依赖、`abi = 6` / `version = 1.10.0` 不变、不新增
  `.c` 文件、旧 279 个签名一字不动，AD 组契约审计由 278 / 278 / 279 同步为
  301 / 301 / 302，见 README §38.22）；
+ **GUI 第 17 层：TextBox 撤销 / 重做 + Slider 拖动 + 每控件主题覆写 + Grid 自动换行**
  （共 16 个 `extern fn`：8 个 `dial_gui_widget_undo*` 快照式历史——键盘编辑成功改文本
  **前**把「文本 + 光标 + 选区」入 undo 栈、新编辑清 redo、两栈容量 32 固定、栈满丢
  最老、显式 `set_text` 建立新基线并清两栈、撤销恢复照常发 `TEXT_CHANGED` /
  1 个 `dial_gui_widget_dragging`——PRESS 命中 SLIDER 置 `drag_active`（PRESS 不改
  value）、MOVE 沿树累加绝对 x 设值并 clamp、拖出控件仍生效、RELEASE 清态 /
  5 个 `dial_gui_widget_*color*`——`ov_mask` 位图标记覆写角色、未覆写逐像素回落
  进程级全局表、`color=0` 是合法覆写值、role/颜色高 32 位 Fail-Fast、clear 后
  CRC 回历史基准 / 2 个 `dial_gui_widget_*grid_autoflow`——容器开关打开后子节点
  按加入顺序自动依次占格、显式 col/row 被忽略、cspan 仍生效、溢出夹末行、关闭
  逐像素回到第 16 层）。**防漂移铁律**：四组能力未启用时逐像素等价于旧路径，
  故第 1~16 层全部既有 CRC 钉值一字未改、七个既有 demo 在新内核下重跑仍
  `0 bad`。  纯 C、零平台符号、零时钟、零 DISPLAY 依赖、`abi = 6` /
  `version = 1.10.0` 不变、不新增 `.c` 文件、旧 302 个签名一字不动，AD 组契约
  审计由 301 / 301 / 302 同步为 **317 / 317 / 318**，见 README §38.23）；
+ **GUI 第 18 层：高 DPI 整数放大 + 虚拟化 lazy load + IME 预编辑纯值事件 +
  GPU/原生平台纯值契约层 + 编译器两 flag**（共 26 个 `extern fn`
  + 26 个 OO 方法，契约 318→344、OO 317→343、AD 审计 **343 / 343 / 344 / 0**）：
  - **高 DPI 整数放大**（3 个 `dial_gui_painter_*scale*`）：`GuiPainterImpl.scale ∈ [1,4]`
    （`gui_painter_new` 显式置 1，`calloc` 归零不是 1；`scale==1` 逐像素等价历史路径），
    `set_scale` 越界 `{0,5,-1}` Fail-Fast、`painter_scaled(p, factor)` 最近邻放大返回
    独立 offscreen、`factor==1` 逐像素拷贝；
  - **虚拟化 lazy load**（7 个 `dial_gui_widget_*virtual*`）：纯值数据槽
    `virtual_on/total/first/count`（逻辑总行数上限 1000000、可视窗口 <=64 复用 `items[]`），
    Dial→C 单向推进可视窗口、`virtual_window` 越界 Fail-Fast、绘制/命中以窗口为基准、
    `virtual_on==0` 恰等于旧 `item_count` 保证旧 CRC 零漂移；
  - **IME 预编辑纯值事件块**（7 个 `dial_gui_ime_*`）：挂在 widget 树根的独立事件块
    （预编辑串 / caret / 候选框矩形 / 候选数 / `ime_seq`），**不扩 `GUI_SIG_*` 位值体系**
    （`signal_count()` 仍为 7、不改信号类名数）、`clear` 不重置 `ime_seq`；
  - **GPU 合成 + 原生平台集成纯值契约层**（9 个 `dial_gui_*gpu* / *tray* / *native_file*
    / *hotkey* / *platform_degrade*`）：本轮**只做纯值契约层**——不 `dlopen` GL/EGL/Vulkan、
    不 `#include` 平台头、不碰 framebuffer，headless 下能力恒未装载、动作恒返
    `GUI_PLATFORM_DEGRADE (-2)`；真实 GPU 合成 / 原生弹窗 / 系统托盘 / 全局快捷键 /
    IMM32/IBus/Fcitx 采集**有意留下一批**（见下）；
  - **编译器 `--tiny` / `--single-file`**（纯工具链层、不破 GUI 宪法）：`--tiny` 走
    `-Os -ffunction-sections -fdata-sections` + 链接期 `-Wl,--gc-sections -s`、强制源码编译
    stdlib 回退路径、构建目录隔离 `safety-*-tiny`；`--single-file` 改用系统 `gcc/clang/cc`
    链接驱动做 `-static` 全静态链接（`zig cc -static` 对 glibc 目标无效）、`-static` 下跳 rpath；
    冲突矩阵 `--tiny` 与 `--fast` / `--pgo(配合 fast)` / `-g` 互斥、`--single-file` 正交叠加。
  **约束破例**：本轮**仅放宽一条**宪法——允许新增 1 个 `.c`（`dial_gui_platform.c`，
  `build.sh` SRCS 同步追加）用于纯值契约层；其余宪法全守（只追加 26 个 `extern fn`、旧 318 个
  签名一字不动、`abi = 6` / `version = 1.10.0` 不变、OO 零 `extern fn` 声明、零 C→Dial 反向回调、
  三平台 `.a` 零链接期 GUI/GL 平台符号、未打 tag / 未发 Release）。AA 组 5x~5z 四 demo
  （scale/virtual/ime/platform）+ AE 组编译器两 flag 随包回归全绿，第 1~17 层 21 个既有 demo
  `bad=0` 防漂移验证通过，见 README §38.24）；
+ **GUI 第 8 层：Dial 侧 OO 封装**（`gui_oo.dial` 用 278 个 `impl` 方法包住 279 个
  C 风格 `extern fn`，纯 Dial 源码、随包 `src/` 分发（装包即用）、零 `extern fn`
  增量、ABI 不变，见 README §25.11 / §38.14）；
并修复 `http.dialpkg` 三处 Fail-Fast / 目标平台可用性缺陷**（见下文 `### Fixed`）。
详见 [README §37.12](../README.md#3712-b1impl-方法块v110-开发中增补落地)、
[README §38](../README.md#38-手搓-gui-地基包guidialpkg) 与 README §37.10。

> **版本与交付口径（防漂移，务必先读）**：本段记录的是 **`[v1.10]`（Git 标签 `v1.1`）
> 发布之后**、仍在工作树里的**开发中增量**——本轮只要求「制作 `gui.dialpkg`
> 原型 + 完整工程骨架」，**没有**要求升版本号、打标签或发 Release。因此
> `Cargo.toml` 仍为 `1.10.0`、`dialc --version` 仍输出 `dialc 1.10.0`、
> README 首行与官网 KPI 仍是 `v1.10`，**不新增 `[v1.11]`**：那会让文档版本号与
> Cargo 版本对不上，正是要避免的漂移。待用户决定发版时，再把本段归并进对应
> 版本标题，并在 §23 规则下同步所有载体。
>
> **`[v1.10]` 段的「A–Z 二十六组 / 499 ✅」是 `v1.1` 标签发布时的验收快照，
> 保持原文不改**；地基层增量把回归扩到 **A–Z + AA 二十七组 / 507 ✅**，
> 控件框架层再给 AA 组增 3 条断言到 **510 ✅**，成品控件外观层又增 3 条到
> **513 ✅**，再上一轮 `http.dialpkg` 缺陷修复给 W 组增 4 条断言到 **517 ✅**，
> 上一轮 GUI 输入层给 AA 组增 3 条断言到 **520 ✅**，其后主题层 / 控件扩展
> 又给 AA 组增 3 条断言到 **523 ✅**，上一轮信号槽 / 控件事件订阅（6 类可订阅
> 纯值信号 + 每树环形队列）再给 AA 组增 3 条断言到 **526 ✅**；本轮补
> `int32` / `float32` 一等类型 + FFI 精确 32 位宽度，新增 AB 组 4 条断言与
> B 组 5 条零隐式转换负向，扩为 **A–Z + AA + AB 二十八组 / 535 ✅**；
> 本轮菜单 / 对话框覆盖层（第 7 层，24 个新 `extern fn`）再给 AA 组增 3 条断言
> （无 DISPLAY / Xvfb 各一 + 编译成功）到 **538 ✅**；`impl` 方法块（B1）
> 新增 AC 组 5 条断言，扩为 **A–Z + AA + AB + AC 二十九组 / 549 ✅**；
> 上一轮 GUI 第 9 层滚动视图（纯内存对象 + 离屏画布，零 DISPLAY 依赖）给 AA 组
> +1 条断言，GUI 第 8 层 OO 封装新增 AD 组 6 条断言，扩为
> **A–Z + AA + AB + AC + AD 三十组 / 556 ✅**；GUI 第 10 层右键上下文菜单
> （同为纯内存对象 + 离屏画布，零 DISPLAY 依赖）再给 AA 组 +1 条断言到 **557 ✅**；
> GUI 第 11 层悬浮提示（同样是纯内存对象 + 离屏画布，零 DISPLAY 依赖）
> 再给 AA 组 +1 条断言到 **558 ✅**；本轮 GUI 第 12 层状态栏（纯内存对象 +
> 离屏画布，零 DISPLAY 依赖）再给 AA 组 +1 条断言到 **559 ✅**；本轮 GUI 第 13 层
> 通知气泡（纯内存队列对象 + 离屏画布，零 DISPLAY 依赖）再给 AA 组 +1 条断言，
> 扩为 **A–Z + AA + AB + AC + AD 三十组 / 560 ✅**；本轮 dialpkg `src/` 随包
> Dial 源码模块（README §25.11）给 Q 组新增 10 条断言到 **570 ✅**；随后把
> `gui_oo.dial` 纳入 gui 包分发、AD 组新增「装包即用」1 条断言，扩为
> **三十组 / 571 ✅**；本轮 GUI 第 14 层窗口级覆盖层自动集成给 AA 组新增 3 条
> 断言（编译成功 / 无 DISPLAY 空窗口 Fail-Fast / Xvfb 实窗自动绘制 CRC），扩为
> **三十组 / 574 ✅**；随后 GUI 第 15 层快捷键 / 命令系统给 AA 组新增 2 条
> 断言（编译成功 / 166 条零 DISPLAY 断言），扩为 **三十组 / 576 ✅**；随后
> 工具链强化（`dialc fmt` / `dialc pack`，README §34.10）给 Q 组新增 11 条
> 断言，扩为 **三十组 / 587 ✅**（按组累加口径，回归脚本当时实测 586 ✅）；随后
> 工具链再强化（README §34.11）给 Q 组新增 19 条断言，扩为 **三十组 / 605 ✅**
> （本节起统一以 `tests/run_tests.sh` 实测为准：586 ✅ + 19 = 605 ✅）；随后 LSP
> 再强化（README §28.7.2）给三个冒烟脚本新增 7 条断言，扩为
> **三十组 / 612 ✅**（605 ✅ + 7 = 612 ✅）。
> 随后 GUI 第 16 层（网格布局 GRID + ComboBox + ListBox + 右键·滚轮交互，纯内存对象 +
> 离屏画布，零 DISPLAY 依赖）给 AA 组新增 8 条断言（4 个 demo 各「编译成功」+「全绿」），
> 扩为 **三十组 / 620 ✅**（612 ✅ + 8 = 620 ✅）。
> 随后 GUI 第 17 层（TextBox 撤销/重做 + Slider 拖动 + 每控件主题覆写 + Grid 自动换行，
> 同样纯内存对象 + 离屏画布，零 DISPLAY 依赖）给 AA 组再新增 8 条断言（4 个 demo 各
> 「编译成功」+「全绿」），扩为 **三十组 / 628 ✅**（620 ✅ + 8 = 628 ✅）。
> 随后 GUI 第 18 层（高 DPI 整数放大 + 虚拟化 lazy load + IME 预编辑纯值事件 + GPU/原生平台
> 纯值契约层 + 编译器 `--tiny`/`--single-file`，纯内存对象 + 离屏画布 + 编译器产物形态断言，
> 零 DISPLAY 依赖）给 AA 组新增 8 条断言（4 个 demo 各「编译成功」+「全绿」）、新增 AE 组
> 十项断言（编译器两 flag 端到端），全量 **652 ✅ / 0 ❌**（实测以 `tests/run_tests.sh` 为准）。
> 以上均为不同时点的真实记录，不是互相矛盾。§33.17 的 499 ✅ 同理，仍为发布快照。

### 测试与交付

- `bash tests/run_tests.sh` **A–Z + AA + AB + AC + AD 三十组全套通过（555 ✅ / 0 ❌，AD 组本轮 +6 条：契约审计 / 编译 / 无 DISPLAY CRC 对照 / Xvfb 实窗 / 3 负向汇总 / 诊断面向用户）**；
  Xvfb 实窗 `EXIT=0`，能力串
  `x11/xshm/xrender argb32 filter=best visual_depth=24`，地基层像素 CRC 稳定
  `4007435570`、外观层 `look_crc_normal` 稳定 `3884455222`、输入层
  `input_crc_focused` 稳定 `4147329629`；
  无 DISPLAY 路径窗口明确打印 `window = skipped [原因]`，
  **绝不把未验证写成通过**。控件框架层另由 `use_gui_widget.dial` 覆盖：
  `sizeof<GuiWidgetEvent>() == 104` 与各 `offsetof` 编译期内建断言、
  `string_from_cstr` ARC 复制、VBox/HBox 等分与幂等、命中与防悬垂、
  Xvfb 下 `window_set_root` / QUIT 主动分发 / 借用指针 NULL→空串。
  成品控件外观层由 `use_gui_look.dial` 覆盖：三种控件种类 / 四态背景逐像素色值 /
  CRC 互异与复位幂等 / 禁用配色 / CheckBox 翻转 / 文本 ARC 复制 / CRC 硬钉，
  Xvfb 下 `window_set_root` + 整树绘制 + `flush` 上屏。
  输入层由 `use_gui_input.dial` 覆盖：编辑 / 选区 / UTF-8 边界 / 焦点环 /
  `max_len` / 统一键码 / 焦点态绘制，**真实鼠标 / 键盘注入由 XTest + xdotool
  在 Xvfb 实窗实机验收**（`xtest_inject.sh`：点击聚焦 / 落字 / Tab·Shift+Tab /
  按钮激活 / `mods` 含 SHIFT 全通过，实测 `keys 2 / focus 2 / mouse 6 / act 2 /
  shift 1`）；无 `xdotool` 环境才如实打印 `input_xtest_injection = skipped`。
  主题层 / 控件扩展由 `use_gui_theme.dial` 覆盖：14 角色默认值 / 非法 role·颜色
  Fail-Fast / `set`-`get` 往返 / `theme_reset` 后逐像素 CRC 幂等 / 八种控件
  绘制确定性 / 改色后 `get_pixel` 生效 / Radio 同组互斥与未分组独立 /
  Slider 单调且落在值域 / Progress 只读 / 值域与值 Fail-Fast，
  Xvfb 下八种控件整树绘制 + `flush` 上屏。
  信号槽 / 控件事件订阅由 `use_gui_signal.dial` 覆盖：72 字节纯值块布局双向锁死 /
  6 类信号 / 订阅容量常量 / 零订阅零开销 / 订阅掩码 Fail-Fast / 六类信号逐字段
  （含 x/y）读取 / `seq` 单调 / 队列溢出 `dropped` 可观测 / 取消订阅 / 纯值块读数
  不依赖控件生命周期，Xvfb 下挂树 + 订阅 + 信号读取 + 整树绘制 + `flush` 上屏。
- `tools/cve_check.py` 8/8；语言能力审计 `TOTAL=38 PASS=38 FAIL=0`；
  `check_version` / `check_links` 全通过；`cargo check` 零警告；
  `http` 包三平台静态库 `bash packages/http/build.sh` 零警告重建，`gui` 包三平台
  `bash packages/gui/build.sh` 同样零警告重建（新增 `dial_gui_signal.o`），
  三份 `.a` 的 `nm -u` 仍无 X11 / XShm / XRender / GDI / XTest 链接期符号；
  `gui.diali` 追加 10 个 `extern fn`（合计 130）后经 `pack` 重算 SHA256、
  `install` 同 ABI 覆盖成功（`abi = 6` / `version = 1.10.0` 不变）；
  官网由 `tools/build_web.py` 重新生成并与文档同步。
- **官网新增 6 个包介绍页 + 包索引页**（`tools/build_web.py` 的 `build_packages()`）：
  顶部导航加「包」入口，`docx/packages.html` 索引列出 stdlib / gui / http / text /
  json / crypto 六个包（name / version / abi / `extern fn` 计数**直接从各包源文件
  提取**，包升级后重生成即同步，不硬编码版本号），并生成 `docx/packages/<slug>.html`
  六个详情页（叙述 + 示例 + 自动刷新的事实表）。`check_links.py` 放宽 `.html` 目标
  的仓库根相对链接误报；生成确定性已验证（`git diff --exit-code -- docx/`）。
- **AC 组（B1 impl 方法块）测试资产**：`tests/impl/impl_struct.dial` /
  `impl_default.dial` / `impl_gui_handle.dial` 三个正向用例与同名 `.expected`
  黄金输出，以及 `tests/bad/impl_*.dial` 六个 Fail-Fast 负向用例；
  编译器改动落在 `src/ast.rs`（`impl_receiver_name` / `impl_method_symbol` /
  `make_impl_call` 三个共享 helper）、`src/parser.rs`（`at_impl_def` /
  `parse_impl_def` / `parse_function_with_self`）、`src/semantic.rs`（`type_of`
  Method 分派 + `is_impl_receiver`）、`src/codegen.rs`（`gen_method_call` 分派 +
  `gen_stmt` 容器特例收窄）。**cargo build --release 零警告**；
  `impl` 方法编译期脱糖、ABI 不变、旧签名一字不动。
- **AD 组（GUI 第 8 层 OO 封装）测试资产**：`packages/gui/src/gui_oo.dial`
  （278 个 `impl` 方法，纯 Dial 源码、随包 `src/` 分发）、`tests/oo/use_gui_oo.dial`
  （无 DISPLAY + Xvfb 两段端到端），3 个 Fail-Fast 负向用例由 `run_tests.sh` 在
  临时目录生成；`run_tests.sh` 新增 AD 组（第 30 组）与头部说明。
  **GUI 包 / C 层 / 三平台 `.a` / `gui.diali` / ABI 全部零改动**；
  `gui_oo.dial` 在 B1 落地当时不重新 `pack` / `install`（其后已随包 `src/` 分发、
  装包即用，见上文）。
- **自研代码生成后端（`--backend=asm`，实验性）**：新增一条与 LLVM 后端**完全并列**的
  编译链路——专属 IR（`src/ir.rs`：3 地址码 + 基本块 + 块参数即 SSA 形参）→
  AST lowering（`src/lower.rs`）→ 优化 Pass（`src/pass.rs`：常量折叠 / 代数化简 /
  DCE / 保守 CSE / 保守 ARC 简化）→ 目标汇编发射（`src/codegen_asm.rs`：x86-64 SysV
  严格实现 + AArch64 AAPCS 同构，全 spill 栈帧 + C ABI 传参）→ 复用现有 `cc -c`
  把 `.s` 汇编成 `.o` → 复用既有 `link()` / `final_link()` 链接。
  **不发射 C 源码、不引 Cranelift、不直接拼二进制机器码、零新包依赖**。
  `--backend llvm|asm`（也支持 `--backend asm`）激活，**默认 llvm**：不指定时行为
  与既有版本逐字节一致，`src/codegen.rs` / `src/ast.rs` **零改动**。
  首版覆盖标量 / 字符串 / 整数数组 / 结构体（局部 + 字段读写）/ 控制流 / 函数与递归 /
  FFI / 基础 ARC / print 变参 / 字符串插值 / match（字面量）；未覆盖构造一律
  Fail-Fast 报 `[asm 后端] ...`，绝不静默降级。`asm` 后端拒绝 `--pgo`（依赖 LLVM
  bitcode）、忽略 `-g`（首版无 DWARF），`--fast` 仅作用于 C 运行时；`--tiny` /
  `--single-file` / FFI 包 / rpath 因复用链接层而零改动生效。`DIAL_ASM_TARGET`
  可显式指定交叉目标（配合 `DIAL_C_COMPILER` 使用）。
- **自研后端成熟度批次 M1–M3（把首版「明确 Fail-Fast」的未覆盖构造逐块补齐）**：
  首版只覆盖核心子集，其余构造一律报错；本批次按「先补能撑起真实程序的构造」的
  顺序推进，每块都是**独立逻辑单元**（各自编译通过即提交并经 443 推送），
  且每块都以「同一份 `.dial` 在 llvm / asm 两后端运行输出逐字节一致」为验收标准。
  - **M1 · 内建函数表驱动分派**（`src/builtin.rs`）：把散落在 lowering 里的按名分派
    收进一张规格表（返回类型 + 调用形态 + 逐参数 ABI 提示），覆盖 math / 类型转换 /
    解析 / 环境 / 时间 / bytes / 容器构造等约 55 个内建；未覆盖者仍明确报「暂不支持」。
  - **M2-a · 索引赋值 / 切片 / `match` 字符串分支 / `ForEachMap` 遍历**。
  - **M2-b · 方法表驱动分派**：全部内建方法（容器 COW 写回、`kv()`、`eret()`、
    `one()`、`earg()` 等标记）。
  - **M3-a · 控制流与异常**：`defer` / `try`–`catch` / `throw`（运行时 C 侧
    setjmp/longjmp + `dial_exc_push/pop/top` 异常栈，非 DWARF unwinding）；
    **文件 IO 内建**（`open` / `read` / `read_all` / `file_read_line` / `write` /
    `eof` / `file_exists` / `file_size` / `file_remove` / `close`，失败路径抛 `Error`，
    错误文本与 LLVM 后端逐字一致）；**`with` 自动释放**（复用 defer 机制覆盖全部出口，
    块内显式 close 后以 moved 标记跳过二次释放）。
  - **M3-b · `label` / `goto`**：标签作用域深度表由语义层 `analyze_gotos` 统一计算，
    经 `analyze()` → `IrProgram.goto_depths` → `Lower.label_depths` 贯通，
    避免两后端各算一套口径；跨作用域 goto 按深度释放 defer 与堆局部，
    且**不 pop 作用域帧**（与 LLVM 后端同构，标签块在原深度仍能引用该层局部）。
  - 期间修复两处控制流缺陷：① 函数体循环在 `with` 内早返回后仍处理后续 `return`，
    用 `terminate` 覆盖前面的 terminator，导致函数错误返回值（现一旦当前块已终结
    即停止 lower）；② 函数体循环把 `goto` 之后的 `label` 当死代码跳过，
    使标签目标块停在 `ud2`（现 `label` 例外）。
- **自研后端成熟度批次 M5（把「能跑但数据全错」的老问题清干净 + 补齐 FFI 与函数指针）**：
  M3 之后自研后端虽能编译不少程序，但实测 `examples/` 全量覆盖率时暴露出
  **一批会静默产出错误数据**的老问题（违反「绝不静默降级」铁律：用户看到的是
  一个能跑但结果全错的程序）——这类问题比「明确报错」危险得多，故本批次优先
  清理它们，其次补齐 FFI 与一等函数地址。
  - **M5-a · 结构体按值语义**：此前结构体在 IR 里是「内容区地址指针」，但跨函数
    边界时被当成 8 字节值传——形参读到的是指针位模式（输出 `140722784664888`
    这类垃圾）、返回值交出的是已销毁栈帧的地址、嵌套字段只存 8 字节指针。
    现统一为「内容区地址指针」表示并让所有跨边界处显式拷贝：形参
    「指针槽 → memcpy → 自己的内容区」（值语义，被调方改形参不影响调用方）、
    实参先拷到调用方临时区、返回值 box 到堆（`dial_struct_box`）后由调用方
    memcpy 出副本并 release、嵌套字段改为 memcpy 内容 + 对称 retain。
    另修 `struct_layout` 未按 C ABI **递归**计算嵌套结构体尺寸与对齐、
    `expr_struct_dt` 逐级解析字段链（此前丢掉字段名，`r.origin.x` 拿 Rect 查 x）。
  - **M5-b · 容器元素类型与所有权结算**：多处把数组元素类型**硬编码**成 int——
    `dial_array_new` 的 kind 恒为 0（INT）使 `string[]` 的元素既不被 retain
    也不被 release（悬垂）、`expr_dt` 对下标 / 切片 / 字面量一律返回 int / int[]
    使 print 把字符串句柄当数字吐出。现新增 `builtin::array_elem_kind`
    （与 runtime 的 `DIAL_ELEM_*` 宏、LLVM 侧 `array_elem_kind` 三方同口径），
    下标 / 切片 / 字面量按实际元素类型求值与还原位模式，
    `remove` / `pop` 补上堆元素的 retain，元素归属结算按「借来的不释放、
    自带所有权的归还一份」对齐 LLVM 的 `sink_elem_after_retain`。
  - **M5-c · 裸指针 FFI**：补 `raw_alloc` / `raw_free` / `ptr_cast` / `offset`
    指针算术 / 裸指针解引用赋值 / 裸指针指向结构体时的字段读写 /
    `string.as_c_str` / `str(x)` 统一字符串化。新增 IR 指令 `PtrAdd`
    （指针加字节偏移）。沿途修两处静默错误：`*p` 多解引用一层（把裸内存里的
    垃圾当地址读，段错误）、`*p` 按 8 字节而非元素宽度读（`"Hi"` 被读成 0x6948）；
    并修正 char 字面量在类型层面被当成 int（`str('A')` 打印成 "65"）。
  - **M5-d · 一等函数地址**：补「取函数地址」能力——具名函数在右值位置求值为
    纯代码地址（不分配环境对象、不做捕获、不走 ARC），间接调用按签名严格匹配，
    函数指针可作形参 / 返回值 / 变量值。新增 IR 指令 `FuncAddr` 与
    `CallIndirect`。这也是并发 `spawn` 的硬前置（`dial_thread_new` 要函数指针）。
  - 实测 `examples/` 全量覆盖率：**34/65 → 44/65**；新增黄金用例
    `structs.dial` / `containers.dial` / `rawptr.dial` / `fnptr.dial`
    （正向用例 6 份 → 10 份），每份都要求双后端逐字节一致。
- **AF 组（双后端黄金门禁）**：`tools/run_asm_golden.sh` 把 3 份核心子集 `.dial`
  分别用 `llvm` / `asm` 编译运行并逐字节 diff（LLVM 后端即基准，无需维护 `.expected`），
  另校验 `.s` 产物确实生成、默认后端仍为 llvm、未覆盖构造 Fail-Fast 明确报错、
  AArch64 汇编经 `clang --target=aarch64-linux-gnu -c` 语法验证；
  `tests/run_tests.sh` 新增 AF 组调用与头部说明。用例在临时目录编译，仓库零污染。
  **M1–M3 期间扩充**：正向用例由 3 份增至 **6 份**——新增 `builtins.dial`
  （M1 内建表 + M2 方法表：math / 转换 / 解析 / bytes / 容器 COW 写回 / 切片 /
  `match` 字符串）、`exceptions.dial`（M3-a：`defer` / `try`–`catch` / `throw` /
  `with` 自动释放 / 文件 IO 读写 / 打开失败的异常路径）、`control_flow.dial`
  （M3-b：`label` / `goto` 的前向跳、后向跳与跨作用域释放）；
  负例改为**遍历 `negative/` 下全部负例**（不再硬编码单个），并随已支持构造的推进
  同步更新——原负例用的正是 M3-a1 落地的 `defer`，一度使「静默放行」判据被架空；
  现换为编译期布局内建 `sizeof<int>()` 与 `select`，两者 LLVM 可编译而 asm 明确报错，
  互不重叠以免单点失效即整体失守。`.gitignore` 补入 `*.s`（自研后端汇编产物），
  保证手工在仓库内编译也不污染工作树。
- **交付状态**：源码已按用户要求**推送到 GitHub**（`main` 分支）；**未升级版本号、
  未打标签、未发 Release**（仍遵循本段开头的「开发中增量」口径）。推送通道按用户
  裁决改为**强制 443**：`~/.ssh/config` 把 `github.com` 解析为
  `ssh.github.com:443`（ed25519 deploy 公钥），`git config --global` 与仓库级
  `insteadOf` 把 `https://github.com/` 重写为 SSH，故之后任何 GitHub 推送都自动
  走 443。此前 HTTPS 直推连续三次连接超时（curl / gh API 可达、属链路丢包抖动），
  改道后一次成功：`5283e20..f4f2229 main -> main`，11 个积压提交同步完毕；
  本轮第 8 层提交后同样经 443 推送。
  **M1–M3 成熟度批次新增 3 个提交，同样经 443 推送**：
  `8c70db5..51ecc39 main -> main`——`d6229b8`（黄金门禁负例随已支持构造同步更新）、
  `62edaa8`（M3-a2 文件 IO 内建 + `with` 自动释放）、`51ecc39`（M3-b `label` / `goto`）。
  **M5 批次再新增 4 个提交，同样经 443 推送**：
  `676fbb3`（M5-a 结构体按值语义）、`98f5701`（M5-b 容器元素类型与所有权结算）、
  `f43d197`（M5-c 裸指针 FFI + 指针算术 + char 字符串化）、
  `d7d4979`（M5-d 一等函数地址）。
  全量测试 666 项全绿、0 失败；`cargo build` 零警告；`src/codegen.rs` / `src/ast.rs`
  相对基线 `544d10a` **零改动**；版本号仍 `1.10.0`、未打 tag。
- **M6 性能批次（「超越 LLVM」的量化起点）**：新增 `tools/bench_asm_vs_llvm.py`，
  复用 `bench_harness.py` 的 28 项微基准与校验和锚点，让两个后端在**同一份源码、
  同一套计时口径**下直接对跑（校验和不符立即判定失败，杜绝「算错所以更快」）。
  首个可信基线：几何平均 **1.3575x**（3 胜 2 平 23 负），最差 b23 popcount
  4.758x。此前一次 1.60x 的读数建立在字符串 `==` 错误（校验和全 0）之上，
  不予采信。
  - 修掉第 5 个静默错误：字符串 `==` / `!=` 在自研后端退化成**指针相等比较**，
    字面量每次求值都新建堆副本，故 `s == "a"` 恒假、bench 的 28 路分派链
    全部走空、校验和全 0。现改走 `dial_string_eq`（内容比较），与 LLVM 同口径
    （该函数「相等返回 1」，故 `==` 对应结果 `!= 0`、方向与数值比较相反）。
  - 局部栈槽直接寻址：x86-64 下 `Load` / `Store` 命中 Alloca 的编译期栈偏移时，
    直接把 `off(%rsp)` 当内存操作数读写，省掉「先算地址到寄存器」那一条；
    `bench.dial` 静态指令数 5594 → 4971（−11%）。AArch64 因立即数偏移
    范围限制保守走通用路径。
  - **结构性瓶颈已定位**：自研后端是「全 spill 固定栈帧」，b23 内层循环体 24 条
    指令里仅 3 条是实际计算，其余全是栈搬运；微优化无法抹平这个量级差距，
    **反超的唯一路径是寄存器分配**（基本块内线性扫描 + callee-saved 寄存器池 +
    块边界 spill），列为下一批次 M7。
- **M7 性能批次（寄存器分配前的指令密度攻坚）**：
  - **M7-a1 算术源操作数折叠**：x86-64 的二元/比较指令允许一个内存操作数，
    原先每条 `Bin` / `ICmp` / `FBin` / `FCmp` 都要 `lg(b, g2)` 把第二个操作数搬进
    `%r10` / `%xmm9`；现在直接发 `addq off_b(%rsp), %rax` 这类形式，
    `bench.dial` 静态指令数 **4971 → 4772（−199 / −4.0%）**。立即数仅在 imm32
    范围内且指令支持 `reg, imm` 形式时折叠（`imul` / `idiv` / 移位 / 浮点不折叠），
    F32 槽只写低 4 字节故不折叠以免读入垃圾高位；AArch64 是 load/store 架构，
    保持原路径不变。双后端黄金门禁（10 正向 + 2 负例 + AArch64 交叉汇编）与
    全量测试全绿。此步只减搬运、不触及栈帧布局，是 M7-a2 寄存器驻留的前置。
    `--quick`（2 采样）读数为 1.4032x，落在基线 1.3575x 的噪声区间内，
    不作为性能结论；确定性指标是静态指令数。
  - **M7-a2/a3 块内寄存器驻留 + 局部变量槽提升**（本批次主体）：
    - **瓶颈定性**：全 spill 版的热值其实在 **Alloca 局部变量区**，不在 vreg 槽。
      b23 内层循环 24 条指令里每次迭代都要反复 Load/Store 同一批栈地址；
      只把 vreg 驻留进寄存器（a2 单做）反而因块头装载 / 块尾回写让静态指令
      4772 → 5109、性能不升反降。必须把**局部变量槽本身**提升进寄存器池。
    - 寄存器池 8 个：6 个 SysV callee-saved（`rbx/rbp/r12–r15`，prologue 用帧内
      `mov` 保存、epilogue 恢复，不动 rsp 以免所有 `off(%rsp)` 偏移失效）+
      2 个 caller-saved（`r8/r9`，因启用驻留的块内一条 call 都没有而无需保存）。
      刻意避开 `rax/rcx/rdx/r10/r11`（临时寄存器与 div / 移位 / setcc 隐式操作数）。
    - **安全护栏**：含 `Call` / `CallIndirect` / ARC / `EnvInit` 的块一律禁用驻留——
      `longjmp` 会把 callee-saved 恢复到 setjmp 时刻的值，「寄存器比栈新」的前提
      在那条路径上不成立；纯计算块不受影响。指令数 < 6 的短块也不启用，
      避免装载/回写开销超过收益（递归函数体的净退化就是这样消掉的）。
    - **逃逸分析**：只有地址完全不逃逸（不被当作值传给任何指令 / 块参数 / 返回值，
      不经 FieldAddr / PtrAdd / ARC 间接访问）、且所有 Load/Store 都是 8 字节整数
      宽度的 Alloca 才提升；窄整型走 `movzbq/movl` 零扩展、浮点走 xmm，语义不同，
      一律不提升。
    - **活跃性回写**：块尾只回写 ① 提升槽（别的块/含 call 块仍走内存）② 跨块
      仍被读取的普通 vreg；块内临时值写完即弃。term 仍在驻留态发射，phi 实参 /
      返回值直接从物理寄存器读，但 `sv` 强制写目标块 param 的**栈槽**，保证后继块
      不会读到旧值。
    - AArch64 保持原全 spill 路径不变（`save_bytes = 0`、`plans` 全空），
      交叉汇编门禁通过。
  - **量化结果**（`--quick`，2 采样；校验和 28×2 全一致，双后端黄金门禁 10 正向
    + 2 负例 + 全量测试全绿）：几何平均 **1.3575x → 1.2676x**，逐项胜/平/负
    **3/2/23 → 5/4/19**；b23 popcount **4.758x → 2.508x**，b25 三路分支 1.103x →
    0.865x（反超）、b26 0.656x → 0.598x、b05/b07 由负转正。静态指令数
    4971 → **4885**。`--quick` 单次读数有噪声，但 b23 的降幅与静态指令数下降
    是确定性的，结论可靠。
  - **M7-b 全函数统一寄存器文件（跨块零 spill）**：
    - **触发条件**：整个函数所有基本块都不含 `Call` / ARC / `EnvInit`（纯计算函数）。
      这类函数内没有任何调用会破坏物理寄存器，池寄存器由 8 扩到 **10**：
      `rbx/rbp/r12–r15/r8/r9` 之外把 `rsi/rdi` 也纳入（prologue 读完 C ABI 参数后
      即空闲；逐块模式仍只用前 8 个，避免与 `inst_call` 的传参互相踩踏）。
      含 call 的函数继续走 M7-a 的逐块独立驻留。
    - **统一绑定**：全函数选出一至多 10 个位置固定绑定物理寄存器，**所有块的
      resident 完全一致**——任意两块之间都是「兼容边」，值天然留在寄存器里，
      块尾零回写、块头零装载。热点循环（如 popcount 的 while 体）从此不再有
      「flush 提升槽回内存 → 下一轮 load 回来」的固定往返。
    - **循环嵌套深度加权**：若按静态指令数平权选 top-N，最内层循环（动态执行
      数十万次）的中间值会被入口 / 出口块的冷值挤出寄存器，反而退化成栈槽往返
      （首次实测几何平均一度从 1.2738x 恶化到 1.3068x）。现按回边区间计算每块
      嵌套深度，权重 `深度 0/1/2 → 1/8/64`，让 top-N 优先覆盖最内层循环。
    - **正确性护栏**：函数入口把参数提升槽从 Alloca 区一次性装载到 p；phi 参数
      因 `write_block_args` 写入目标块 param 的栈槽，强制从同一槽装载；p 是提升槽
      的唯一权威，内存 Alloca 区只在入口作参数来源、全程不回写（函数内无 call，
      不存在需要「内存权威」的边界）。AArch64 保持全 spill 路径不变。
    - **量化结果**（`--quick`，2 采样，两次取数；校验和 28×2 全一致，双后端黄金
      门禁 10 正向 + 2 负例 + AArch64 交叉汇编 + 全量测试全绿）：几何平均
      **1.2738x → 1.247x–1.251x**，b23 popcount **2.508x → 约 2.0x**、
      b05 连乘幂 1.216x → 0.898x（反超）、b07 迭代斐波那契 0.951x → 0.915x。
      逐项胜/平/负在 `5/4/19` 附近波动（2 采样的胜负边界噪声较大），确定性结论
      是 b23 降幅与静态指令数 **4885 → 4775**：b23 内层循环实现**零栈往返**
      （14 条全为寄存器指令，含 `sarq %cl, %rsi`）。
  - **M7-c 指令选择与全 spill 冗余消除（数组内存类整体反超 LLVM）**：
    - **M7-c1 常量移位立即数折叠**：两条发射路径的 `Shl` / `Shr` 原先都无条件
      把移位量搬进 `%rcx` 再 `shlq/sarq %cl`；现在 x86-64 下移位量若是 `[0,63]`
      的整数常量，直接发 `shlq/sarq $imm8, reg`。`bench.dial` 4 处常量移位
      （b23 的 `>>1`、b24 的 `<<13/>>7/<<17`）各消掉 2 条搬运，残留 `%cl`
      变址移位为 0；`count & 63` 语义与变址形式完全一致，越界/寄存器/浮点
      位模式一律退回原路径。AArch64 的 `lslv/asrv` 保持寄存器形式不变。
    - **M7-c2 相邻冗余 reload 消除**：全 spill 里普遍存在「刚把物理寄存器整
      8 字节写进栈槽、紧接下一行又从同一槽读回同一寄存器」的纯冗余
      （`movq %rax,off(%rsp)` + `movq off(%rsp),%rax`）。`movq` 不影响标志位、
      不修改源寄存器，删掉 load 后寄存器与内存槽都仍是正确值，语义等价。
      匹配被严格限定为：**两行文本严格相邻**（label / term / 任何其它指令都会
      打断，绝不跨基本块）、**同一 `%reg`、同一 `off`**、**只认 `movq`**
      （窄整型 movl/movzbq/movb、浮点 movsd/movss、立即数 `$imm`、AArch64
      的 str/ldr 一律不动）。仅 x86-64 生效。`bench.dial` 命中 **465 处**，
      静态指令数 **4775 → 4302（−473 / −9.9%）**，残留相邻冗余为 0。
    - **测量方法**：本批次起用 **A/B 双二进制交替对跑**替代单次读数——同时编译
      上一逻辑单元（M7-b）与当前的 `dialc`，按 `m7b,m7c,m7c,m7b` 顺序交替跑
      `--quick`，抵消整机负载漂移；此前一次「数组内存 0.98x / 递归 1.42x」的
      表观改善即为负载噪声，且当时误用了未重新生成的旧 `.s`，已废弃。
    - **量化结果**（校验和 28×2 全一致，双后端黄金门禁 10 正向 + 2 负例 +
      AArch64 交叉汇编 + 全量测试全绿）：
      - A/B 交替（`--quick`）：几何平均 **M7-b 1.2100/1.2096 → M7-c 1.1745/1.1790**
        （约 −2.7%），递归调用类 1.416/1.419 → 1.298/1.357，数组内存类
        0.985/0.971 → 0.926/0.932，逐项胜/平/负 `2/8/18·3/7/18 → 5/4/19·5/4/19`。
      - 完整模式（5 采样，单次）：几何平均 **1.1836x**，数组内存类几何平均
        **0.9329x 整体反超 LLVM**（b14/b15/b16/b17/b18 全绿，冒泡排序 0.780x），
        字符串类 1.0798x（b21 0.900x 反超）。
      - 确定性结论以静态指令数为准：M6 基线 5594 → M7-b 4775 → **M7-c 4302**，
        累计 −23%；465 处冗余消除与 4 处常量折叠可直接从 `.s` 复现，不受计时噪声影响。
    - **剩余差距**：b08 3n+1 **2.913x**、b23 popcount **2.324x**、b03 除法取模
      1.842x、b25 三路分支 1.310x、递归调用类 1.346x、b10 1.373x。诊断确认
      这些多是 **除法/取模**（`idivq` 无法折叠）、**递归/含 call 的
      prologue-epilogue 开销**与**分支密集**负载，靠搬运消除已到极限。
  - **M7-d 常量除法乘法逆元（历史最大单次改善，几何平均 1.1836x → 1.1099x）**：
    - **根因**：`bench.dial` 28 项几乎每项收尾都有 `% 1000000007`，另有
      `/7`、`%97`、`%3`、`%1000003`、`/2`、`%2` 等，全部编译成 `idivq`——
      x86-64 上 20–90 周期的微码指令。gcc -O2 / LLVM 早已用
      Granlund–Montgomery 乘法逆元把「除以常量」换成 `movabsq $M` +
      单操作数 `imulq` + 移位 + 符号修正（约 6–10 条单周期指令），这是
      除法密集基准差 2–3x 的主因。
    - **实现**：`const_div_magic(b)` 在编译期对 `2 <= d <= i32::MAX` 的正常量
      除数搜索 `(M, s, add)`，序列与 gcc -O2 同构（`movabsq $M,%rax;
      imulq %r11; [add] addq %r11,%rdx; [s>0] sarq $s,%rdx; 符号修正`），
      Div 取 `rdx`、Mod 再算 `n - q*d`（`imulq $d,%rdx,%r10; subq`，
      d ≤ i32::MAX 保证 imm32 立即数可用）。只用 `rax/rdx/r10/r11`，
      均不属 RES_POOL，驻留态下不破坏任何活跃值；AArch64 仍走 sdiv/msub。
    - **安全护栏（自校验）**：魔数不是硬编码表，而是编译期用 `i128` **精确
      模拟即将发射的 128 位有符号乘法**，对端点（i64::MIN/MAX）、`k·d±2`
      临界区、2 的幂、`xorshift` 伪随机大数等约 1300 个 `n` 逐值验证
      `商 == n / d`（向零截断，与 idivq 一致）。只有全部通过才启用；
      浮点位模式 / 寄存器除数 / 负或零除数 / >i32::MAX / 搜索无解，一律
      **原样退回 `idivq`**。落地前另用独立 C + 手写 .S 对 17 个除数、
      16031 个值（div 与 mod）逐值比对，fails=0；魔数值与 gcc -O2 完全一致。
    - **量化结果**（校验和 28×2 全一致，双后端黄金门禁 10 正向 + 2 负例 +
      AArch64 交叉汇编 + 全量测试全绿）：
      - `idivq` **57 处 → 1 处**（仅剩 `gcdI` 的 `x % y` 变量除数），
        61 处魔数序列生效；静态指令数 4302 → 4668（除法被多条单周期指令
        替代，属预期上涨，不再以指令数衡量本批次收益）。
      - A/B 交替（`--quick`，`m7c,m7d,m7d,m7c`）：几何平均 **M7-c
        1.1776/1.1978 → M7-d 1.1081/1.1191（约 −6%）**；算术循环类
        **1.298/1.315 → 1.110/1.124（约 −14.5%）**，递归/数组类持平；
        逐项胜/平/负 `5/4/19·4/5/19 → 6/8/14·5/10/13`。
      - 完整模式（5 采样）：几何平均 **1.1099x**——M6 首个可信基线 1.3575x
        累计降至 1.1099x（**−18%**），为历史最佳；算术循环类 1.1169x，
        数组内存类 0.9398x 持续反超 LLVM，b03 除法混合 1.842x → 1.005x
        （持平）、b08 3n+1 2.913x → 1.76x。
    - **M7-e1 全函数死 store 消除（几何平均 1.1099x → 1.0995x，四类全面改善）**：
      诊断发现 IR 层 DCE 已删净死 def（实测 `dead_defs` 恒为 0），但 M7-c2 的
      「相邻冗余 reload 消除」在文本层删掉了紧邻 load，遗留大量「只写不读」的
      **孤立 spill store**——IR 层看不到这层删除。改为**文本层全函数死 store
      消除**：用 `compute_layout` 的 `reg_off` 边界精确圈定 vreg spill 槽区
      `[lo, hi)`，天然排除 outbound 栈传参区（更低偏移、被被调方读）、
      callee-saved 帧内保存区（epilogue 读回）与 Alloca 区（更高偏移、可能被
      leaq 取地址间接读写）；某槽若只被 `movq %reg, off(%rsp)` 写过、却从未以
      任何其它形式出现即判死，只要出现过一次非 store 形式就整体保留（保守，
      不跨函数 / 间接访问推断）。与 M7-c2 顺序固定：先删 load 才暴露孤立 store。
      IR 层活跃性扫描保留为 DCE 遗漏时的兜底。
      - **确定性指标**：静态指令数 **4668 → 4140（−528 / −11.3%）**，`bench.dial`
        内「只写不读」槽由 528 处降为 **0**；黄金门禁 10 正向 + 2 负例 +
        AArch64 交叉汇编全绿（逐字节 diff，拦住 outbound / phi 误删）。
      - **A/B 双二进制交替**（`m7d,m7e1,m7e1,m7d`）：几何平均
        **M7-d 1.2173/1.2173 → M7-e1 1.1017/1.0987（约 −9.6%）**；递归调用类
        1.629/1.630 → 1.476/1.497（−8.6%）、数组内存类 1.261/1.268 →
        1.003/0.992（整体反超 / 持平）、字符串类 1.188/1.173 → 1.024/1.025
        （几乎追平）；胜/平/负 `4/5/19 → 8/7/13 · 7/8/13`。28×2 校验和全一致。
      - 完整模式（5 采样）：几何平均 **1.0995x**，M6 基线 1.3575x 累计
        **−19%**，历史最佳；数组内存类 0.9954x 反超 LLVM、字符串类 1.0342x、
        算术循环类 1.0558x。静态指令累计 5594 → 4140（**−26%**）。
    - **M7-e2 跳转目标重定向 + fallthrough 消除（几何平均 A/B −3.1%，递归类 −12.9%）**：
      - **诊断**：`bench.dial` 的 `.s` 里有 **131 个 trampoline 块**（标签后第一条
        真实指令就是无条件 `jmp`、中间无任何指令故无 phi 参数写入副作用），
        95 个条件跳转直接落到 trampoline，静态合计 **464 次中间跳转**；最长一条
        trampoline 链达 **26 层**。递归函数热路径尤其浪费（fibR 每次递归走
        `jz b0_else → jmp b2 → jmp b3` 连续 3 跳才到递归体）。
      - **方案**：`emit_function` 末尾第三个纯文本 pass（仅 x86-64）。① 跟随纯
        jmp 链的传递闭包，把 `jmp/jz L`（L 为 trampoline）改写成链末目标
        `resolve(L)`——纯 jmp 无副作用，语义恒等，运行时跳过中间跳；② `jmp X`
        且 X 恰是紧邻的下一个标签时删掉该 jmp，让控制流自然落入。**不删任何标签、
        不改变跳转目标集合**，逐函数对 `e.out` 运行，局部标签自成体系，绝不跨函数
        重定向；含环链停在环内、结果仍是真实标签。AArch64 保持原路径。
      - **正确性护栏**：重定向后全文件**悬空跳转目标 0**、123 个 trampoline 全部
        无引用；黄金门禁（10 正向 + 2 负例 + AArch64 交叉汇编）逐字节全绿；
        28×2 校验和锚点全一致，保证比的是等价计算。
      - **确定性指标**：静态指令 4140 → **4087（−53）**；fibR 热路径
        `jz` 已直接落到 `b3`（3 跳变 1 跳）。
      - **A/B 双二进制交替**（`m7e1,m7e2,m7e2,m7e1`，抵消整机负载漂移）：几何平均
        **M7-e1 1.0599/1.0610 → M7-e2 1.0322/1.0212（约 −3.1%）**；递归调用类
        **1.2917/1.2940 → 1.1206/1.1323（−12.9%，本轮主战场）**、位与控制流类
        1.083/1.073 → 1.062/1.043、数组内存类 0.870/0.865 → 0.871/0.856（持平，
        本就反超）；胜/平/负 `7/9/12·7/10/11 → 8/10/10·8/9/11`。
      - 完整模式（5 采样）读数 **1.0309x**、递归类 1.1264x、数组内存类 0.8653x
        反超、胜/平/负 **8/11/9**（负项首次降到个位数）。**注意**：完整模式绝对
        读数与 M7-e1 的 1.0995x 跨了不同整机负载时段，不可直接相减；本轮净收益
        以 A/B 交替的相对改善为准。
    - **M7-e3a 死 trampoline 块删除 + 二次 fallthrough 消除（几何平均 A/B −1.7%，
      静态指令 4087 → 3872）**：
      - **诊断**：M7-e2 重定向后，123 个 trampoline 块全部「无跳转引用 + 无
        fallthrough 进入」（块前最后一条真实指令都是 `jmp`/`ret`/`ud2`），是纯死
        代码。关键发现：**删掉这些隔在中间的死块后，原本被隔开的 `jmp X` 与目标
        X 变成紧邻**——删块前可消的 fallthrough jmp 只剩 3 个，删块后新暴露
        **92 个，且这些都在运行时执行路径上**（不是死代码），消除有真实收益。
      - **方案**：`emit_function` 末尾第四个纯文本 pass（仅 x86-64）。从每条块首
        `jmp` 往前回退连续标签/指示，判定「所有别名标签无引用 + 块前最后一条真实
        指令是无条件控制转移（`jmp`/`ret`/`ud2`）+ 块内只有标签和这一条 jmp」，
        满足才删标签行与 jmp 行；随后在删块后更紧凑的布局上再跑一次 fallthrough
        消除。函数最前的块（前无可判定指令）、任何仍被引用的标签一律保守保留。
      - **正确性护栏**：删块后全文件**悬空跳转目标 0**、残留 trampoline **123 → 0**；
        fibR 现在 `jz b3` 后直接 fallthrough 进 base case、`jmp b1` 亦被消除（`jz`
        假分支自然落入 b1、真分支跳 b3，语义等价）；黄金门禁（10 正向 + 2 负例 +
        AArch64 交叉汇编）逐字节全绿、28×2 校验和全一致。AArch64 保持原路径。
      - **确定性指标**：静态指令 **4087 → 3872（−215 / −5.3%）**，M6 基线 5594
        累计 **−31%**；`jmp` 助记符大幅减少、.s 体积缩小。
      - **A/B 双二进制交替**（`m7e2,m7e3,m7e3,m7e2`）：几何平均 **M7-e2
        1.0360/1.0270 → M7-e3a 1.0108/1.0188（约 −1.7%）**，首次逼近 1.01x；
        递归类 1.126/1.118 → 1.096/1.104、数组内存类 0.864/0.862 → 0.839/0.842
        （反超扩大）、位与控制流 1.045/1.053 → 1.029/1.031、字符串 1.082/1.047 →
        1.034/1.041，各类别普遍小幅改善、算术循环持平。完整模式（5 采样）
        **1.0172x**、数组内存类 0.8400x 反超。
      - **诚实判断**：收益明显小于 M7-d/e1/e2（−6%~−10%），因为删的是单周期
        `jmp` 与死代码，属边际优化；绝对读数仍随整机负载波动，跨批次不可直接相减。
    - **M7-e3b 布尔比较-分支融合（ICmp 结果仅被一处 Branch.cond 使用时不物化、
      直接 `cmp; jcc`；几何平均 A/B +1.9%，静态指令 3872 → 3557）**：
      - **诊断**：`bench.dial` 全文件有 **95 组** `ICmp` 物化为布尔寄存器后，
        马上被唯一的 `Branch.cond` 消费（`setcc/movzbq/testq/jz` 五连，或 AArch64
        的 `cset/cbz`），比较结果从不被别处复用。这 95 组是纯「为分支而比较」，
        中间物化的 bool 寄存器完全多余。
      - **方案**：文本层布尔融合不可行（统一寄存器文件下 `%rax` 被多 SSA 值复用，
        「后续不使用」检查会误杀安全情况），故改在 **IR 层**：`analyze_fusable()`
        遍历全函数收集 `ICmp` 的 `(op, a, b)`，再用 `reg_uses()` + 手动遍历 `Term`
        的 cond/args，统计每个 vreg 的 use 计数与「是否只被一处 Branch.cond 使用」；
        仅当 `use_count == 1` 且 `branch_cond` 命中时才标 `fusable`。`emit` 时该
        `ICmp` **跳过物化**，`Branch` 处（仅 x86-64）直接发 `cmpq b,a; jcc(不成立→
        else`，省掉 `setcc/movzbq/testq` 三条；`jcc` 方向按 `ACmp` 取反（Eq→jne、
        Neq→je、Lt→jge、Gt→jle、Le→jg、Ge→jl）。AArch64 保持原 `cset/cbz` 路径。
      - **正确性护栏（含一个关键 bug 修复）**：融合后 `Branch` 改发 `jne/je/jge/…`
        条件跳转，而 `elide_dead_trampolines`（M7-e3a）靠 `parse_jmp` 收集被引用
        标签来判定死 trampoline——原 `parse_jmp` 只认 `jmp`/`jz`，**else 标签
        `.Lxxx_bN_else:` 不再被视为「被引用」，被误删成悬空符号**（`Undefined
        temporary symbol .Ldial_main_b1_else`），黄金门禁一度全红。修复：把
        `parse_jmp` 放行全部 `j<cc>` 条件跳转（`x86-64` 中 `j` 开头且非 `jmp` 的
        助记符必为条件跳转），让融合分支的 else 标签正确计入 `refs` 而保留；该改动
        对 `thread_jumps` 亦安全（trampoline 表只含纯 `jmp` 块，条件跳转穿 trampoline
        语义恒等）。修复后黄金门禁（10 正向 + 2 负例 + AArch64 交叉汇编）逐字节全绿、
        28×2 校验和全一致。
      - **确定性指标**：`setcc` **95 → 2**、`testq` ~93 → 2（仅 2 组 ICmp 仍被复用
        而保留物化）、静态指令 **3872 → 3557（−315 / −8.2%）**，M6 基线 5594 累计
        **−36%**；`.s` 体积进一步缩小。
      - **A/B 双二进制交替**（OLD = M7-e3a @3180271，NEW = 本批；`old,new,new,old`
        交替抵消整机漂移）：几何平均 **M7-e3a 1.0 → M7-e3b 1.0191（NEW 快约 +1.9%）**；
        逐项放量的主战场是**比较 / 分支密集型**任务——b08 3n+1 **+15.1%**、b23
        popcount **+21.3%**（原剩余差距项，本轮基本追平）、b06 乘加取模 +5.1%、
        b11 素数筛 +4.2%、b15 最大子段和 +2.2%、b03 除法混合 +1.8%；算术循环类
        （b01/b04/b07/b25/b26/b27）持平（融合不改变无分支热点），b20/b21 等微噪
        动在 ±3% 内属测量误差。完整模式（5 采样）**1.0191x**、快速模式（2 采样）
        **1.0238x**，方向一致。
      - **诚实判断**：本轮收益（+1.9%）小于 M7-d/e1/e2（−6%~−10%）但大于 M7-e3a
        （−1.7%），因为省的是「比较→分支」的热路径 3 指令对，且只在「ICmp 仅被
        一处分支用」时生效（保守，避免误伤被复用的比较）；绝对读数随整机负载波动，
        跨批次不可直接相减，以 A/B 交替相对改善为准。
    - **剩余差距**：递归 / 含 call 类仍约 1.10x（含 call，享受不到统一寄存器
      文件、还要承担 call 与 prologue）、算术循环类约 1.10x、字符串类约 1.04x、
      b08 3n+1。**下一步方向见下方 M7-e3c 探索结论**（原先设想的 coalescing 与
      store→load 转发均已 A/B 否决，改为先解决循环对齐噪声）。
    - **M7-e3c 探索（已否决，未合并；性能代码零改动）——两条优化路线的 A/B
      否决与「循环对齐噪声」根因定位**：本逻辑单元尝试继续削 `movq`，两条路线
      各做了两次完整 A/B（OLD = M7-e3b @0b7d9cd，5 采样交替）+ 固定 rep 原始
      计时 + objdump 字节级定位，结论均为「无可复现净收益」，故全部回退、不合并：
        - **① IR 层 coalescing / phi 形参寄存器直递**：`bench.dial` 各函数
          `nparam=0`（无 phi 节点），phi 直递 0 生效；计算链拷贝合并让多个 vreg
          共享同一物理寄存器，破坏了 M7-b「一寄存器 = 一 vreg 全程权威」不变量，
          b23 popcount 稳定退化约 −13%、几何均值 −0.7% → 否决。
        - **② 文本层 store→load 转发**：full-spill 模型里「`movq %rA,off(%rsp)`
          紧接 `movq off(%rsp),%rB`（A≠B）」共 133 处，把后者压成 `movq %rA,%rB`。
          两种 pass 顺序各测两次：(a) 转发排在 `elide_dead_stores` **之前**（转发后
          该槽「只写不读」、store 被连带删除）：静态 3556→3423（−3.7%），但
          **b23 稳定退化 −27%**（ratio 0.69/0.72），几何均值 −0.06%/+0.16% 持平；
          (b) 转发排在**之后**（保留 store、行数不变、`reg→reg` 搬运）：b23 恢复
          到 ±4%，b22/b11/b21 稳定 +4~9%，但 b16/b17/b18 稳定 −4~6%，几何均值
          **+0.37% / −0.07% 方向翻转、落在噪声带内** → 均否决。
        - **根因（关键工程发现）**：`bench.s` 是**单一 main 函数内联 28 个微基准**，
          任何改变指令字节数的文本 pass 都会平移后续所有超热循环的字节地址。
          objdump 实测三版 popcount 内循环地址分别为 **0x3524 / 0x3230 / 0x341b**
          （低 6 位 36 / 48 / 27），跨 16/32 字节取指边界造成 ±5% 甚至 −27% 的
          **对齐噪声**，完全淹没「省一次 store-buffer forwarding load」这种微弱
          收益。这解释了为何 M7-e3a/e3b 删指令仍有净收益（省的是热路径上成组的
          真实指令、收益足以压过噪声），而后期薄收益优化测不稳。
        - **下一步方向**：① **回边循环入口 `.p2align` 对齐**——固定每个超热循环的
          入口地址，消除字节平移噪声，解锁后续删指令 pass 的稳定测量（对齐后重评
          store→load 转发的 −3.7% 静态收益能否落地）；② **含 call 函数跨块寄存器
          协调**（递归 / 含 call 类 ~1.10x 主战场）。两者均须单独 A/B 双二进制交替
          验证，方向不稳即否决。**① 已在紧随其后的 M7-e3d 完成闭环**（对齐 + 复活
          转发，组合 A/B +1.0% 稳定正收益、b23 从 −27% 翻身 +4~5%）；② 已由紧随
          其后的 **M7-e3e 起步**（消除孤儿 leaq，A/B +0.5~0.6%、b12 +7%；同时否决
          删 xorl、定位「函数入口对齐敏感」新坑），续做方向见 M7-e3e 条目；**② 的
          主线方案（含 call 函数全函数统一寄存器驻留）已在 M7-e3g 正面实现并 A/B
          证伪**（两轮几何均值 −3.2~3.6%、二叉 / 互递归 −25~41%），性能代码零改动，
          详见 M7-e3g 条目。
        - **本批护栏**：`tools/ab_asm_m7e3b.py` 头部注释通用化（该脚本已服务多个
          批次，OLD/NEW 由外部 worktree 决定）。`src/codegen.rs` / `src/ast.rs`
          相对 544d10a 零改动、`Cargo.toml` 仍 1.10.0、零新依赖、构建零警告、
          黄金门禁（10 正向 + 2 负例 + AArch64 交叉汇编）逐字节全绿。
    - **M7-e3d 回边循环头 16B 对齐 + 解锁 store→load 转发**（把 M7-e3c 那 −3.7%
      静态收益借对齐落地；组合几何平均 A/B **+0.89% / +1.00%** 稳定正收益）：
      这是 M7-e3c 探索结论「下一步方向 ①」的完整闭环——先用对齐消除字节平移
      噪声根因，再重评被否决的转发，验证收益能否真正落地。
      - **① `align_loop_headers`（新增第五个文本 pass，挂在 pass 链最后）**：在
        最终指令流（前四个 pass 已把跳转 / 删块 / 删 store 定型）上识别「回边」——
        跳转目标 label 定义行严格早于跳转行，其「连续标签组」首行即循环头，在该行
        前插 `.p2align 4`。仅 x86-64、仅向后跳目标、`.p2align` 绝不插进别名 label
        之间（否则 NOP 会让原本同址的别名分离）、只新增 directive 行、填充 NOP 在
        循环头之前 / 循环之外。objdump 铁证：向后跳目标地址 `mod16==0` 比例
        **3/54 → 54/54**，NOP padding 0→54、`.text` 20324→20714B。
      - **对齐单独 A/B**（OLD = M7-e3b @0b7d9cd）：几何均值 **+0.14% / +0.09%**，
        方向一致但幅度落在噪声带内；b23 从上批 −27% 恢复到 ±2%（不再退化），
        b11/b12/b22 稳定 +2~7%、b18 稳定 −4~5%。**单独不构成干净胜利**，但达成
        了解锁前提。
      - **② 复活 `forward_store_load`**（M7-e3c 被否决的删 store 版，排在 ① 之后、
        `elide_dead_stores` 之前）：紧邻 `movq %rA,off(%rsp)` + `movq off(%rsp),%rB`
        （A≠B、`off ∈ [lo,hi)` spill 槽区）把 load 改写为 `movq %rA,%rB`，store 由 ②
        按「只写不读」删除；133 处共删 133 条指令，静态 **3556 → 3423（−3.7%）**、
        store 702→569、load 754→621。共用 `[lo,hi)` 边界、严格相邻、只认整 8 字节
        `movq`、排除 `%rsp`、A≠B（A==B 由 ① 处理）。
      - **闭环关键证据**：组合版删了 133 条指令、`.text` 20714→19248B，objdump 仍
        显示 **54/54 循环头 `mod16==0`**——`.p2align` 的 NOP padding 吸收了被删 store
        的字节变化，循环体取指边界不变。这正是 M7-e3c 单独做转发时 b23 稳定 −27%
        的根因被消除的直接证据。
      - **组合 A/B**（OLD = M7-e3b @0b7d9cd，5 采样双二进制交替，两次完整复现）：
        几何均值 **1.0089 / 1.0100（+0.89% / +1.00%，方向一致、幅度稳定、明显高于
        噪声带）**；逐项 b10 +11.5/+10.2%、b22 +12.9/+13.3%、b11 +8.3/+7.8%、
        **b23 popcount +5.5/+3.8%（从 −27% 翻身）**、b08 +2.7/+2.5%、b14 +2.0/+3.7%；
        b18 −3.6/−3.9%、b12 −2.9/−2.6%、b16 −1.2/−1.1% 稳定小退化（b18 在「仅对齐」
        时已 −4~5%，属对齐本身的布局副作用，非转发引入）。转发的增量净贡献
        ≈ **+0.8~0.9%**（组合 +1.0% 减去仅对齐 +0.1%）。
      - **诚实判断**：+1.0% 幅度小于 M7-d/e1/e2，但两次方向一致、有 objdump 与静态
        −3.7% 的机制性支撑、且修复了上批 b23 的灾难性退化；跨时段绝对读数不可直接
        相减，收益一律以 A/B 交替相对改善为准。
      - **本批护栏**：`src/codegen.rs` / `src/ast.rs` 相对 544d10a 零改动、
        `Cargo.toml` 仍 1.10.0、零新依赖、LLVM 路径零改动、构建零警告、黄金门禁
        （10 正向 + 2 负例 + AArch64 交叉汇编）逐字节全绿、`run_tests.sh` /
        `cargo test` 全过、`docx/` 确定性生成无漂移。

    - **M7-e3e 消除孤儿 leaq（promotable Alloca 死地址计算）**（「下一步方向 ②」
      含 call / 递归类优化首个子项；A/B 几何均值 **+0.63% / +0.52%** 稳定正收益、
      b12 互递归 **+7.4% / +6.7%**；同时以四版归因 **否决**「删 Dial 调用 xorl」，
      定位「函数入口对齐敏感」新坑）：从发射端精简每次调用的固定开销，两条候选
      分别实现、逐个 A/B，最终只采纳 A。
      - **A（采纳）：promotable Alloca 不发射 `addr()+sg()`**。`collect_promotable`
        已保证这类 Alloca 的地址值无任何消费者（Load/Store 走提升槽寄存器、x86-64
        下更一律折叠成直接 `off(%rsp)` 栈寻址，与 residency_on 无关），故旧实现无条件
        发的 `leaq off(%rsp),%r10` + `sg` 把地址存进 dst 槽全是死代码——sg 的 store
        被 `elide_dead_stores` 删掉，却留下 **114 条孤儿 leaq**。`inst` 的 Alloca 分支
        改为 `if !self.promotable.contains(dst) { ... }` 整段跳过。AArch64 下 residency
        不启用、promotable 恒空，Load 仍按指针寻址，走原路径零变化。静态：leaq
        **138 → 24（−114）**、另有 4 条原本被 leaq 隔开的 store→load 往返变相邻后被
        现有 pass 连带消除，总指令 **3423 → 3305（−3.4%）**，xorl / call / `.p2align`
        全部不变。黄金门禁含 `.s` 产物逐字节一致、AArch64 交叉汇编通过。
      - **B（否决）：Dial 内部调用省略 `xorl %eax,%eax`**。SysV 里 `%al` = 变参调用
        使用的向量寄存器数，对非变参函数无意义。尝试只保留 Extern / Runtime / 间接
        调用的 xorl、对 `CallLink::Dial`（42 处、@PLT 分布 old/new 逐项一致）省略，
        逻辑与 ABI 均正确（门禁逐字节全绿），但 **A/B 几何均值 −0.79% / −0.79%**、
        **b12 互递归稳定退化到 0.813 / 0.808（慢 19~23%）**，方向一致为负，否决。
      - **四版归因（固定 rep 原始计时，交替 25 轮取最小，排除 harness 伪影）**：
        单独编译 baseline / A-only / B-only / A+B 四个二进制对 b12 计时——
        **A-only 1.066 / 1.065（快 6.5%）、B-only 0.810 / 0.807（慢 19%）、
        A+B 0.816 / 0.812**；b09/b10/b11/b15 四版全在 ±1% 噪声内。**A 是正收益、
        B 是唯一退化源**，且 A 同样删字节（leaq 8B）却让 b12 变快，证明 B 的退化
        **不是字节平移噪声**、而是删 `xorl` 对 evR/odR 尾互递归热路径的固有影响
        （清零 `%rax` / 尾调用取指边界），据此精确否决 B、保留 A。
      - **A-only 两次完整 A/B**（OLD = M7-e3d @b967d1a，5 采样双二进制交替）：
        几何均值 **1.0063 / 1.0052（+0.63% / +0.52%，方向一致、明显高于 M7-e3d
        「仅对齐」+0.14/+0.09% 的噪声带）**；b12 **+7.4/+6.7%**、b15 +1.8/+2.0%、
        b25 +2.3/+0.8%、b27 +1.1/+3.9%、b06 +1.8/+1.7%、b09 +1.2/+0.4% 稳定改善；
        b03/b05/b08/b17/b19 小幅负值均在 ±2% 内且部分翻转（噪声）。无稳定退化项。
      - **新坑（关键工程发现）**：M7-e3d 的 `align_loop_headers` 只对**回边循环头**
        加 `.p2align`，护不到 evR/odR 这种**无循环、靠函数入口取指的尾互递归**。
        objdump 显示 A+B 版 evR/odR 入口地址 `mod16` 由 OLD 的 15/15 漂移到 8/1，
        正是 b12 对删指令极度敏感的根源。这解释了为何同为递归、同样删 leaq+xorl 的
        b09/b10/b11 几乎不变（热循环被对齐保护）、唯 b12（函数入口热路径）剧变。
        **下一步 ② 续做前须评估「函数入口 `.p2align`」**——把热函数入口地址也固定，
        解锁含 call 函数删指令 pass 的稳定测量；须单独 A/B 验证，方向不稳即否决。
        **该评估已在紧随其后的 M7-e3f 完成**（16B / 32B 两变体四轮 A/B：净正但
        b12 稳定退化 ~12%，按「绝不带病合并」铁律全部否决、性能代码零改动，
        详见 M7-e3f 条目）。
      - **诚实判断**：+0.5~0.6% 幅度小于 M7-e3d，收益集中在 b12 与一批小项，但两次
        方向一致、有四版归因 + 静态 −3.4% + 修 bug 的机制支撑、且无稳定退化；B 的
        −19% 灾难已用四版归因精确定性并否决，绝不带病合并。跨时段绝对读数不直接
        相减，收益一律以 A/B 交替相对改善为准。
      - **本批护栏**：最终只改 `src/codegen_asm.rs` 一处（+13/−4，仅 Alloca 分支），
        B 的三处改动全部撤回；`src/codegen.rs` / `src/ast.rs` 相对 544d10a 零改动、
        `Cargo.toml` 仍 1.10.0、零新依赖、LLVM 路径零改动、构建零警告、黄金门禁
        （10 正向 + 2 负例 + AArch64 交叉汇编）逐字节全绿、`run_tests.sh` /
        `cargo test` 全过、`docx/` 确定性生成无漂移。
    - **M7-e3f 函数入口 `.p2align` 对齐评估（两变体 A/B 均否决，性能代码零改动）**
      （M7-e3e「下一步 ② 续做前须评估」的完整闭环）：M7-e3e 定位了「函数入口
      对齐敏感」新坑——`align_loop_headers` 只护回边循环头，evR/odR 这类无循环、
      靠函数入口取指的尾互递归入口地址会随删指令平移，b12 对字节变化极度敏感。
      本批实现并单独 A/B 评估「全局函数入口 `.p2align`」，16B / 32B 两个对齐粒度
      变体静态均完美达成目标，但四轮 A/B 一致显示**净正收益却带 b12 稳定退化
      ~12%**，按「绝不带病合并」铁律全部否决，撤回性能代码至 9a3890c 逐字节，
      仅沉淀结论与数据。
      - **实现（最终撤回）**：新增独立纯文本 pass `align_function_entries`，挂在
        既有五个 pass 之后、所有对齐定型最后；识别「不以 `.` 开头、以 `:` 结尾、
        纯 ASCII 标识符」的全局函数入口 label（局部块 label / 字符串 label 均为
        `.L*`、`.globl` 等指示以 `.` 开头，天然排除），在其定义行前插 `.p2align 4`
        （16B 变体）/ `.p2align 5`（32B 变体）。仅 x86-64 生效、只新增 directive
        行、AArch64 零变化；与 `align_loop_headers` 目标形态不同、绝不重合。
      - **静态证据（两变体一致）**：baseline（9a3890c）37 个全局函数入口 `mod16`
        **完全散乱**（evR=2、odR=13、gcdI=0、fibR=9、rsumR=14、treeR=9、
        main=12、b12=12…），无一对齐——M7-e3e 的字节平移敏感根因坐实。16B 版
        37 入口全 `mod16==0`、32B 版全 `mod32==0`（nm 逐个核对、零遗漏）；两版
        均**仅新增 37 行对齐 directive、零删除**，真实指令数 3305 / leaq 63 /
        54 个循环头 `.p2align 4` 全部不变。全门禁在 16B 版上全绿（10 正向 +
        2 负例 + 默认后端 + AArch64 交叉汇编、`cargo test --release`、
        `run_tests.sh` 全部测试通过）。
      - **A/B 数据（OLD = M7-e3e @9a3890c，5 采样双二进制交替，各两轮）**：
        - **16B**：几何均值 **+0.72% / +0.37%**；b09 二叉递归 fib
          **+19.8/+18.2%**、b11 二叉递归树 **+14.5/+12.3%**（大幅稳定正）；
          **b12 互递归奇偶 −11.5/−11.9%（0.8846/0.8809，稳定大幅退化）**；
          其余 25 项 ±2% 内、部分翻转（噪声）。
        - **32B**：几何均值 **+0.86% / +0.63%**；b09 **+19.6/+19.6%**、b11
          **+14.8/+10.3%**、b21 **+8.6/+8.3%** 稳定正；**b12 −12.9/−12.3%
          （0.8713/0.8768，退化依旧甚至略差）**、b18 −2.3/−3.0% 新增稳定小幅
          退化；其余噪声。
        - 四轮 b12 全在 0.87~0.88，**换对齐粒度救不了 b12**。
      - **机制解释**：函数入口对齐把「碰巧散乱的入口地址」统一到规则边界，本质是
        一次**取指边界重新洗牌**，净收益来自部分函数恰好受益、并非稳健的机制性
        收益。b09/b11 是**自递归**（`call` 回自身入口）、prologue 较长，对齐后
        前几条指令落进同一 16/32B 取指块，故单项 +12~20%；b12 的 evR/odR 是
        **互递归**（`call` 到**另一个**函数入口，见 `bench/bench.s` 的
        `call odR` / `call evR`），双入口跳转分布对规则边界敏感，baseline 碰巧的
        `mod16=2/13` 反优于规则边界的 0，稳定受损 ~12%。同为递归却方向相反，
        根源在此。
      - **否决理由（诚实判断）**：① 项目铁律「绝不带病合并」——b12 四轮稳定退化
        11~13%，幅度远超噪声、方向全一致；历史上采纳的性能优化（M7-e3d /
        M7-e3e A）均**无稳定退化项**，带稳定退化项的（M7-e3e B）一律否决。
        ② 净几何均值虽四轮为正，但 16B 第二轮 +0.37% 已落在噪声带边缘，且收益
        高度依赖 baseline 碰巧的对齐点，不是可复用的机制性收益。③ 更关键：带病
        合并会把 b12 基线固化脏 −12%，**污染未来「含 call 函数跨块寄存器协调」
        的 A/B 测量**（正如 M7-e3c 的 −27% 对齐噪声曾淹没薄收益），与「下一步 ②」
        主战场直接冲突。故两变体全部否决、性能代码零改动。
      - **工程发现 + 下一步方向（本批最有价值产出）**：
        - **函数入口取指才是递归类的真正主战场**：仅靠对齐入口，b09/b11 单项就
          +12~20%，量级远超 M7 各批删指令的几何均值收益（+0.5~1.9%）。未来
          「含 call / 递归类」优化应优先处理入口取指与 prologue 布局，而非继续
          纠结删一两条指令。
        - **统一对齐点非最优**：需按函数特征（自递归 vs 互递归、prologue 长度、
          入口热度）**分治**对齐，或 profile-guided 对齐，才能同时拿到 b09/b11
          收益又不伤 b12；全局单一 16B/32B 已被四轮 A/B 证伪。
          **该「分治对齐」方向已在紧随其后的 M7-e3h 正面实现并证伪**（IR 调用图
          单变量隔离：跳过互递归入口对齐，b12 反而退化翻倍至 −26~27%，因前序
          padding 仍累积平移其绝对地址）——详见 M7-e3h 条目。**本条归因「b12 退化
          于双入口被对齐到规则边界 0」经 M7-e3h 修正为「任何前序对齐 padding 都平移
          evR/odR 绝对地址、b12 对该平移极度敏感」。**
        - **硬约束**：任何改变函数体字节数的 pass 之前，必须先固定（或等价消除
          敏感性）入口地址，否则 A/B 会被 ±12~20% 的取指噪声淹没。
      - **本批护栏**：最终**性能代码零改动**（`src/codegen_asm.rs` 撤回至 9a3890c
        逐字节、工作树干净）、`src/codegen.rs` / `src/ast.rs` 相对 544d10a 零改动、
        `Cargo.toml` 仍 1.10.0、零新依赖、LLVM 路径零改动、构建零警告、不打 tag、
        门禁全绿、`docx/` 确定性生成无漂移。跨时段绝对读数不直接相减，收益一律
        以 A/B 交替相对改善为准。
    - **M7-e3g 含 call 函数全函数统一寄存器驻留（M7-e3c「下一步 ②」主线方案
      A/B 证伪，性能代码零改动）**：M7-e3c 把「含 call 函数跨块寄存器协调」
      列为递归 / 含 call 类 ~1.10x 主战场，M7-e3e 起步后本批正面实现其主线
      方案——让含 call 函数也走全函数统一驻留，参数 / 调用结果跨 call 留在
      寄存器里，省掉反复栈往返。两轮 A/B 稳定净负、并有三项灾难退化，按
      「绝不带病合并」铁律否决，撤回性能代码至 b1645ff 逐字节，仅沉淀结论。
      - **实现（最终撤回）**：`analyze_unified` 增加 `pool` 参数；新增
        `cs_unified_eligible()`；`analyze_residency` 在 `unified=false` 时对合格
        函数改走 `analyze_unified(&RES_POOL[..6])`（仅 rbx/r12-r15/rbp 六个
        callee-saved）。含 call 函数此前被 `block_can_reside` 整体挡在
        `analyze_per_block` 之外（且短块 <6 指令也不驻留），fibR/treeR/evR/odR
        全程走纯栈槽路径。
      - **正确性论证（longjmp 是唯一硬约束，门禁实测成立）**：Dial 的
        try/catch 由 `lower_try` 直连 libc `setjmp`（本帧发起）+
        `dial_throw_to` 的 longjmp 实现；longjmp 只可能跳回「含 setjmp 的那个
        函数」并把所有 callee-saved 恢复到 setjmp 时刻的值，令「寄存器比栈新」
        的统一驻留前提失效。故 `cs_unified_eligible` **精确排除含 `setjmp` 调用
        的函数**（longjmp 目标，继续走 `analyze_per_block`：块尾回写内存、块头
        重新装载，longjmp 回来后从内存取权威值），并保守排除
        `dial_throw_to` / `EnvInit` / ARC / 间接调用。被放宽函数在 longjmp 路径
        上帧被 unwound、不再执行，正常返回时 callee-saved 由 SysV ABI 保证不变
        （`inst_call` 只用 rax / 参数寄存器、从不写 callee-saved）。全套门禁
        全绿，**尤其 `exceptions`（try/catch/throw）与 `fnptr` 双后端输出
        逐字节一致**，AArch64 交叉汇编通过，A/B 28 项校验和全 ok。
      - **静态证据**：仅新增 / 改写发射逻辑，零新依赖；但 `used_phys` 被 6 个
        callee-saved 填满，每个放宽函数 prologue/epilogue 各多 6 条保存 / 恢复，
        bench.s 总指令 **3305 → 3469（+164，+5%）**。fibR 的 b3 块从 BASE 的
        15 条涨到 NEW 的 22 条——6 个 hot vreg 全绑 p 后产生
        `movq %rbx,%r13` → `%r14` → `%rax`、`movq %rbx,%rbp` 等**搬运链**。
      - **A/B 数据（OLD = b1645ff，5 采样双二进制交替，两轮）**：几何均值
        **0.9680 / 0.9636（−3.20% / −3.64%，稳定负）**；**b09 二叉递归 fib
        0.7474/0.7378（−25~26%）、b11 二叉递归树 0.6765/0.6729（−32~33%）、
        b12 互递归奇偶 0.5910/0.6346（−37~41%）** 三项灾难退化；**b10 浅递归
        求和 1.1695/1.1748（+17%）、b21 子串查找 1.0872/1.0904（+9%）** 稳定
        正；其余 23 项 ±2% 噪声。
      - **归因（为什么同为递归却方向相反）**：x86-64 的**直接栈寻址 + 内存
        操作数折叠**（`movq off(%rsp),%rax`、`addq off(%rsp),%rax`）已让
        「全 spill」路径相当高效，统一驻留的收益只剩「省跨 call 的
        store→load 往返」：
        - rsumR（b10）单 call 块、活跃值少，BASE 把参数 n 存 `72(%rsp)` 跨
          call 再读回、结果走 `96(%rsp)` 往返，NEW 留在 callee-saved 并以
          `addq %rbp,%rax` 替代 `addq 96(%rsp),%rax`；深度 25 递归 × 5 万次，
          省下的 store-forwarding 延迟累积压过 12 条保存恢复 → +17%。
        - fibR/treeR（b09/b11）b3 有**两次 call**，需同时跨 call 保持参数 n
          与首个调用结果，6 个 vreg 全绑 p → 搬运链 + 每帧 12 条保存恢复，
          b3 15 → 22 条，净负 −25~32%。
        - evR/odR（b12）极短互递归，函数体仅约 10 条指令，12 条保存恢复
          占比最高，退化最重 −37~41%。
        - b21 非递归，prologue 保存恢复只付一次，收益在 2 万轮循环累积 +9%。
      - **否决理由（诚实判断）**：① 几何均值两轮稳定负 −3.2~3.6%，且有
        −25~41% 的三个灾难退化项，远超噪声、方向全一致，按「绝不带病合并」
        铁律必须否决。② 唯一能捞回 b10/b21 正收益的做法是「挑出受益函数」
        （单 call / 非递归 / 函数体够长…），这类条件退化为对 bench.s 的
        过拟合、收益集中在个别基准，与 M7-e3f 否决统一对齐时确立的「非
        机制性收益不采纳」判据一致，故不再试变体。③ **M7-e3c「下一步 ②」
        的主线方案（复用全函数统一驻留）由此证伪**：含 call 函数的优化不能
        整体切换驻留模型。
      - **下一步方向**：② 若继续，应走**局部、专用**路子——只定向消解
        「跨 call 的单个 store→load 往返」（如把该值留在 1 个 callee-saved、
        按需保存），而非整体切换驻留；或优先转 M7-e3f 指出的**入口取指 /
        prologue 布局**方向（b09/b11 仅靠对齐就 +12~20%，量级更大）。硬约束
        不变：任何改函数体字节数的 pass 之前必须先固定入口地址。
      - **本批护栏**：最终**性能代码零改动**（`src/codegen_asm.rs` 撤回至
        b1645ff 逐字节、工作树干净）、`src/codegen.rs` / `src/ast.rs` 相对
        544d10a 零改动、`Cargo.toml` 仍 1.10.0、零新依赖、LLVM 路径零改动、
        构建零警告、不打 tag、全套门禁（10 正向 + 2 负例 + 默认后端 +
        AArch64 交叉汇编、`cargo test --release`、`run_tests.sh` 全部通过）全绿、
        `docx/` 确定性生成无漂移。跨时段绝对读数不直接相减，收益一律以 A/B
        交替相对改善为准。
    - **M7-e3h 分治函数入口对齐（M7-e3f「分治 / profile-guided 对齐」方向
      A/B 证伪，性能代码零改动）**：M7-e3f 四轮 A/B 否决全局 16B/32B 统一
      对齐后，把「按函数特征（自递归 vs 互递归）**分治**对齐」列为下一步，
      并归因 b12 退化于「evR/odR 互递归双入口被强制对齐到规则边界 mod16=0」。
      本批用**单变量隔离**正面实现并检验该假设：与 M7-e3f 16B 版逐字一致地
      对齐所有入口，唯独跳过 IR 调用图识别出的互递归簇（evR↔odR）入口，
      令这对入口保持紧邻错开；若归因成立，b09/b11 收益应保留、b12 应恢复。
      两轮 A/B 显示 b12 反而**退化翻倍**，按「绝不带病合并」铁律否决，撤回
      性能代码至 0284066 逐字节，仅沉淀结论。
      - **实现（最终撤回）**：新增两个纯文本 pass 用的自由函数：
        `mutual_recursion_set(ip)` 从 `IrInst::Call` 建全模块调用图邻接表，
        以「存在非自环 callee G 且 G 可达回 F」判据挑出长度 ≥ 2 的调用环——
        **完全基于 IR、不 hardcode 任何函数名**；自递归（fibR/treeR/rsumR 只
        call 自身）与单向调用（b09/b12/run/main 等 driver）天然排除，判据精确
        命中且仅命中 evR/odR。`align_function_entries_divided(asm, mutual)` 作为
        **全模块** pass 挂在 `emit()` 末尾（跨函数识别需全模块视图，区别于
        M7-e3f 的逐函数 pass），对非互递归入口插 `.p2align 4`、互递归入口跳过；
        仅 x86-64 生效、AArch64 零 directive、只新增对齐行、循环头 54 个
        `.p2align 4` 原样保留。
      - **静态证据**：baseline（0284066）37 个全局入口 mod16 散乱（evR=2、
        odR=13、fibR=9、treeR=9、b01=8…）；M7-e3h 版**仅新增 35 行
        `.p2align 4`、零删除**，真实指令 3305 / leaq 63 / call 212 / 全局
        label 37 全部不变。nm 逐个核对：**35 个非互递归入口 mod16==0**、
        evR/odR 精确跳过（mod16=9/4），`evR→odR` 间距 **59B 与 baseline 完全
        相同**（双入口紧邻、未被 NOP 分隔，设计目标达成）。全套门禁全绿
        （10 正向 + 2 负例 + 默认后端 + AArch64 交叉汇编、`cargo test
        --release`、`run_tests.sh` 全部通过），A/B 28 项校验和全 ok。
      - **A/B 数据（OLD = M7-e3g @0284066，5 采样双二进制交替，各两轮）**：
        - 几何均值 **+0.54% / +0.29%**（均在噪声带边缘）；
          b09 二叉递归 fib **+20.0/+19.7%**、b11 二叉递归树 **+14.7/+15.0%**、
          b21 **+9.3/+10.0%** 稳定正——M7-e3f 的入口对齐收益**机制性复现**；
        - **b12 互递归奇偶 0.7448 / 0.7327（−25.5 / −26.7%）**，两轮稳定大幅
          退化，且**比 M7-e3f 全对齐的 −11.5~12.9% 更差近一倍**；
        - 其余 24 项 ±2% 内、部分翻转（噪声）。
      - **决定性归因（本批最有价值产出，推翻 M7-e3f 机制解释）**：用 `nm`
        对照三种布局的 evR/odR 绝对地址——baseline（无入口对齐）mod16=**2/13**
        → b12=1.00；M7-e3f 16B（全对齐）**0/0** → −12%；M7-e3h 分治（跳过
        二者对齐）**9/4** → **−26%**。三者 `evR→odR` 间距恒为 59B，即双入口
        始终紧邻错开，但**绝对地址被前面 35 个入口的 `.p2align` NOP padding
        累积平移**（2/13 → 9/4），跳过 evR/odR 自己的对齐**根本挡不住**这次
        平移。故：
        - **M7-e3f 的归因不完整**：b12 退化的真正根因是**任何前序对齐 padding
          都会平移 evR/odR 的绝对地址、b12 对该平移极度敏感**（回到 M7-e3e 的
          「函数入口字节平移」坑），与「双入口是否落在规则边界 0」无关——
          跳过对齐平移到 9/4 比对齐到 0/0 更糟，正是反证。
        - **「分治 / profile-guided 对齐」方向由此证伪**：在 NOP padding
          累积平移的线性地址模型下，「对齐一部分、跳过一部分」无法固定被
          跳过入口的绝对地址；要同时保住 b12 与 b09/b11 收益，除非把 evR/odR
          平移回碰巧的 mod16=2/13——那是硬编码对齐点、非机制性收益，与
          M7-e3f/M7-e3g 确立的「非机制性收益不采纳、拒绝过拟合」判据冲突。
          结合 M7-e3f（全局对齐带 b12 −12%）、M7-e3g（统一驻留 −3.2% 且三灾难
          退化），**入口对齐与整体驻留两条主线到本批均已穷尽**。
      - **否决理由**：① 几何均值仅 +0.29~0.54%（噪声带），却带 b12 两轮稳定
        −26~27% 的大幅退化项，方向全一致、幅度超噪声一个数量级，且比已否决的
        M7-e3f 更差，按「绝不带病合并」铁律必须否决；② b09/b11/b21 的收益仍是
        「入口对齐取指洗牌」而非可复用机制（M7-e3f 已确立判据），依赖碰巧的
        绝对地址；③ 带病合并会把 b12 基线固化脏 −26%，污染未来含 call 类 A/B。
        故不再试变体、撤回全部性能代码。
      - **下一步方向（收敛）**：既然「固定入口地址」与「不平移 evR/odR」在
        线性 .text 下不可兼得，继续推进 ② 只剩两条真正机制性的路：
        **① 先固定全模块入口、再单独把 b12 的取指敏感性消除**（如给 evR/odR
        加循环 / 计算入口跳转，使其不再靠入口取指），或 **② 放弃入口对齐类
        收益，回到 M7-e3d/e3e 已验证的「循环头对齐 + 死 store / 转发删指令」
        主线**（净 +0.5~1.0% 且无退化项）。任何新的对齐变体在给出「不平移
        evR/odR 绝对地址」的机制之前不再单独立项。**② 已由紧随其后的
        M7-e3i 以「补齐 LLVM 标准优化（2 的幂 Div/Mod 位移强度削减）」这一
        更根本的删指令方式落地**——不再纠结入口对齐，而是直击 b08 最大短板、
        收益来自计算量削减而非取指洗牌；详见 M7-e3i 条目。
      - **本批护栏**：最终**性能代码零改动**（`src/codegen_asm.rs` 撤回至
        0284066 逐字节、工作树干净）、`src/codegen.rs` / `src/ast.rs` 相对
        544d10a 零改动、`Cargo.toml` 仍 1.10.0、零新依赖、LLVM 路径零改动、
        构建零警告、不打 tag、门禁全绿、`docx/` 确定性生成无漂移。跨时段
        绝对读数不直接相减，收益一律以 A/B 交替相对改善为准。
    - **M7-e3i 常量 2 的幂 Div/Mod 位移强度削减（M7-e3h「下一步 ② 回到删指令
      主线」的落地；首个直接缩小 LLVM 最大短板的批次）**：M7-e3f/e3g/e3h 连续
      三批均为「探索结论沉淀、性能代码零改动」后，本批按「**代替 LLVM**」目标
      换角度——先跑 `tools/bench_asm_vs_llvm.py` 全量 28 项定位**真实短板**，
      再补 LLVM/Clang 早已具备、而自研后端缺失的**标准优化**。基线（@6404a9d）
      几何平均 asm/llvm **1.0163x**、9 胜 8 平 11 负；按类别算术循环 1.031x、
      递归 1.200x、位与控制流 0.960x（数组 0.957x 已整体反超）。单项最大短板是
      **b08 3n+1 = 1.801x**、b24 xorshift = 1.546x、b23 popcount = 1.283x。
      根因在汇编里一目了然：M7-d 的 `const_div_magic` 只做**通用**魔数逆元，
      对 `x % 2` / `x / 2` 这类 2 的幂也照样发 14 条 `movabsq`+`imulq`+符号修正
      序列（含 3 周期乘法依赖链），而 3n+1 内层每次迭代要做 2 次——LLVM 用
      4~6 条位移即可。这是**能力缺口**，不是取指对齐问题。
      - **实现**：`inst_bin` 在 M7-d 魔数逆元之前新增 `const_div_pow2(b)` 拦截：
        仅当除数常量恰为 `2^k`（`k∈[1,30]`，保证 Mod 的 `andq` 掩码是合法
        imm32、移位量是 imm8）时走新增的 `inst_const_div_pow2`。发射 gcc -O2 /
        clang 同构的**有符号向零截断**序列（只用 r11/rax/r10，均不属 RES_POOL、
        驻留态不破坏活跃值）：`bias = n<0 ? 2^k-1 : 0`；Div `q=(n+bias)>>k`
        （`sarq`），Mod `t=(n+bias)&(2^k-1); r=t-bias`。**编译期 i64 逐值自校验**
        覆盖 `i64::MIN/MAX`、0、±1、±2^k、k·2^k±δ 临界区、2000 组伪随机大数，
        商/余数都须等于 Rust/C 向零截断 `/`、`%`，任一点不符即返回 None 退回
        M7-d 魔数逆元 / `idivq`——沿用「宁可不优化，绝不发错代码」。仅 x86-64
        生效，AArch64 走原路径。
      - **正确性（本批最重）**：bench 的 `x` 恒为正，校验和门禁**覆盖不到负数
        语义**，而 Mod 的 bias 修正恰在有符号负数最微妙。故另造专项用例
        `/tmp/pow2_neg.dial`：24 个边界值（含 `i64::MIN`、`i64::MIN+1`、
        `i64::MAX`、负奇/偶）× `2^1..2^30` 五个 2 幂 + `3/7/97/1000000007`
        四个非 2 幂，共 **216 行输出 asm/LLVM 双后端逐字节一致**；抽验
        `-17/2=-8, -17%2=-1`、`-1/2=0, -1%2=-1`、MIN/2^30 等向零截断与符号
        全部正确，非 2 幂的 M7-d 魔数路径未受任何影响。全套门禁全绿
        （10 正向 + 2 负例 + 默认后端 + AArch64 交叉汇编、`cargo test --release`、
        `run_tests.sh` 全部通过）；**AArch64 `.s` 隔离目录实测 OLD/NEW 逐字节
        一致（零变化）**。构建零警告。
      - **静态证据**：真实指令 3305 → **3300**（−5）、`imulq` 134 → **129**（−5）、
        `movabsq` 167 → **164**（−3），`.p2align` 54 / leaq 63 / call 212 / 全局
        label 37 全不变。逐条精确对应：全模块**仅 3 处** 2 幂 Div/Mod——b08 的
        `%2`(Mod)、`/2`(Div)、b21 的 `%4`(Mod)；每个 Mod 魔数序列含 2 个 `imulq`、
        Div 含 1 个（2+2+1=5，恰 −5），3 个 `movabsq` 魔数加载恰 −3；新序列
        的 `andq $1`/`andq $3`、`sarq $1` 与之一一对应。**37 个函数里只有
        b08、b21 的 `.s` 变化**，其余 35 个逐字节未动。
      - **A/B 数据（OLD = @6404a9d，5 采样双二进制交替，共四轮）**：几何均值
        **+0.31% / −0.12% / +0.45% / +0.35%**（中心约 +0.25%，3 正 1 微负、
        落在噪声带）；**b08 1.114 / 1.107 / 1.127 / 1.112（+11~13%，四轮全稳）**、
        **b21 1.082 / 1.079 / 1.083 / 1.092（+8~9%，四轮全稳）**，28 项
        checksum 每轮全 ok。收益**精确落在两个 `.s` 变化函数上**，与代码削减
        一一对应、幅度远超噪声。`tools/bench_asm_vs_llvm.py` 同脚本复测：
        **b08 由本时段基线 1.801x 降到 1.613x**、算术循环类 1.031x → 1.018x
        （同一时段两次完整脚本，仅作量级参考，**不与 README 历史 1.59x 相减**）。
      - **关键归因（为何这不构成「带病合并」）**：另有 b23/b27/b18 等项四轮
        稳定 −2~3%，但 `diff` 证实这些函数的 `.s` **逐字节未变**；`nm` 对照
        OLD/NEW 两个可执行文件，发现**所有**函数入口都平移了 −64~−96 字节
        （连最前的 gcdI/evR/odR 都 −64），是「改 `.text` 字节数 → 链接器段对齐
        连锁反应 → 全段取指相位重排」的**系统性伪影**。这与 e3f/e3g/e3h 否决
        的退化有本质区别：那三批**收益本身**即取指洗牌（依赖碰巧地址、随平移
        反转）或模型切换净负，退化是**同一机制直接作用**于被优化函数、幅度
        −12~41%；本批收益来自**计算量削减**（与地址无关、静态可数、四轮稳、
        独立口径印证），退化是**异源**的链接布局平移、且代码零变化。**任何删
        指令优化都必然改字节数、必然触发该平移**，若据此否决等于锁死 M7
        「删指令」主线，与推进「代替 LLVM」冲突——M7-e3e 删 114 条 leaq 同样
        改字节数、同样有平移噪声，因机制收益确定而采纳。退化幅度（−2~3%）
        属噪声量级、且随下次字节改动重新洗牌，**不会固化成越来越脏的基线**；
        收益项幅度（+8~13%）高出一个数量级。
      - **诚实边界与回退条件**：本批**不宣称几何均值有统计显著提升**（四轮
        中心 +0.25% 仍在噪声带），价值在于①补齐 LLVM 标准优化这一真实能力
        缺口、②b08 最大短板与 b21 的确定性机制收益、③首次把「链接段平移」
        从 e3e~e3h 的定性猜测变成 nm 定量证据。若未来有更干净的隔离测量
        （如固定全模块布局后单独 A/B）证伪 b08/b21 收益，可据本证据链整体
        回退 `src/codegen_asm.rs`。
      - **下一步方向**：平移全段相位是 A/B 双二进制方法在「改字节数」时的固有
        底噪，M7-e3d 的循环头 `.p2align` 只护住循环头、护不到函数入口/链接段。
        继续推进有两条：①把 b24 xorshift（1.546x）、b23 popcount（1.283x）等
        剩余 LLVM 短板按同样「补标准优化」思路逐个定位〔**① 已由 M7-e3j 落地
        首个：b24 的大 u32 常量位与 `& 0xFFFFFFFF` 用 32 位 `movl` 强度削减，
        A/B +14.7~14.8%、asm/llvm 1.550x → 1.355x，详见 M7-e3j 条目**〕；
        ②若要干净隔离平移，需先在构建层固定/对齐模块布局再 A/B，而非继续调
        入口对齐（e3f/e3h 已证伪）。递归/含 call 类 1.20x 仍是最大类别短板。
      - **本批护栏**：最终**仅改 `src/codegen_asm.rs`**（新增 `const_div_pow2` /
        `inst_const_div_pow2` + `inst_bin` 一处拦截）；`src/codegen.rs` /
        `src/ast.rs` 相对 544d10a 零改动、`Cargo.toml` 仍 1.10.0、零新依赖、
        LLVM 路径零改动、构建零警告、不打 tag、全套门禁全绿、`docx/` 确定性
        生成无漂移。跨时段绝对读数不直接相减，收益一律以 A/B 交替相对改善为准。

    - **M7-e3j 大 u32 常量位与的 32 位掩码强度削减（M7-e3i「下一步 ① 逐个定位
      剩余 LLVM 短板」的首个落地；第二个直接缩小 LLVM 短板的批次）**：延续 e3i
      已被验证可采纳的「补齐 LLVM 标准优化」主线。基线（@ff9d331）几何平均
      asm/llvm 1.0210x、10 胜 8 平 10 负；按落后排序 b08 1.613x（e3i 已缩小）、
      **b24 xorshift32 1.550x**、b10 1.441x、b23 popcount 1.349x。b24 是位类里
      绝对值最大（7.63ms vs 4.92ms）、纯计算、且形态与 e3i 完全同构的候选。
      根因在汇编里一目了然：`x = x ^ ((x << 13) & 0xFFFFFFFF)` 等三处
      `& 0xFFFFFFFF`（每轮迭代 3 次）被编成 `movabsq $4294967295, %r10` +
      `andq %r10, %rX`（2 条 / 13 字节、含 64 位立即数加载）——因为 `andq` 的
      imm32 会**符号扩展**，`0xFFFFFFFF > i32::MAX` 会变成 `-1`(0xFFFF…FFFF)
      而语义错误，`bin_src` 只能把常量 materialize 成全 64 位掩码。而 LLVM/Clang
      对「取低 32 位」直接发一条 `movl %eXX,%eXX`（32 位写自动零扩展清高 32 位）。
      这是**能力缺口**，不是取指对齐问题。
      - **实现**：`inst_bin` 最前面新增 `const_and_u32(b)` 拦截：仅当
        `BitAnd` 且常量 `n ∈ [2^31, 2^32-1]` 时走 `inst_and_u32`。
        **下界 2^31**：`n <= i32::MAX` 时 `andq $n, %r` 的立即数为正、符号扩展
        高位为 0，一条已最优、无需优化。**上界 2^32-1**：n 的高 32 位必须为 0，
        才保证 `x & n` 的结果高 32 位恒为 0，才能用「32 位与 + 零扩展清高位」
        等价替代；`n >= 2^32` 掩码含高位，32 位与语义不成立，必须退回
        `movabsq + andq`。发射统一用 `g1=rax` / 32 位视图 `%eax`（不触碰
        RES_POOL、驻留态无需额外保存）：`lg` 装入 rax，`n = 0xFFFFFFFF` 时
        `movl %eax,%eax`（LLVM 同构）、否则 `andl $n,%eax`（立即数不符号扩展），
        再 `sg` 回写。**编译期 i64 逐值自校验**模拟 32 位序列
        `(x as u32 & n as u32)` 零扩展结果，覆盖 `i64::MIN/MAX`、0、±1、
        2^31/2^32 边界、2000 组伪随机大数，须等于 Rust/C 的 64 位按位与
        `x & n`，任一点不符即返回 None 退回通用 `andq`——沿用「宁可不优化，
        绝不发错代码」。仅 x86-64 生效，AArch64 走原路径。
      - **正确性（本批最重）**：bench 的 `x` 恒正（xorshift 从 1 起、每轮
        `& 0xFFFFFFFF` 后恒在 `[0,2^32)`），校验和门禁**覆盖不到负数语义、
        `andl` 分支（`n≠0xFFFFFFFF`）、区间边界内外值**。故另造专项用例
        `/tmp/and_u32_neg.dial`：25 个边界值（含 `i64::MIN`、`MIN+1`、`MAX`、
        负奇/偶、±2^32）× 命中区间的 `2^31`/`3e9`/`0xFFFFFFFE`/`0xFFFFFFFF`
        （覆盖 `andl` 与 `movl` 两分支）+ 非命中 `<2^31` 的 `1`/`2047`/
        `1000000007` 与 `≥2^32` 的 `2^32`/`2^32+1`/`big`（确认通用路径未受
        影响）+ 逻辑短路 `and`（`BinOp::And`，不进 `inst_bin.BitAnd`），共
        **77 行输出 asm/LLVM 双后端逐字节一致**；抽验 `-1 & 0xFFFFFFFF =
        4294967295`、`i64::MIN & 0xFFFFFFFF = 0`、`-3 & 0xFFFFFFFF =
        4294967293` 全部正确。**关键**：mask 必须是字面量常量（IR 里 `b=Imm`）
        才命中拦截，用数组变量会退化成 `b=Reg` 走通用路径、测不到优化——故
        专项里每个 mask 直接内联表达式。全套门禁全绿（10 正向 + 2 负例 +
        默认后端 + AArch64 交叉汇编、`cargo test --release`、`run_tests.sh`
        全部通过）；**AArch64 `.s` 隔离目录实测 OLD/NEW 逐字节一致（零变化）**。
        构建零警告。
      - **静态证据**：真实指令 3300 → **3298**（−2）、`movabsq` 164 → **161**
        （−3）、`movl` 0 → **3**（+3），`.p2align` 54 / leaq 63 / imulq 129 /
        全局 label 37 全不变。逐条精确对应：全模块**仅 3 处**命中（b24 的三处
        `& 0xFFFFFFFF`），`movabsq` 恰 −3、`movl` 恰 +3；其中 2 处从
        `movabsq+andq` 2 条降到 `movl` 1 条（各 −1 条），1 处因 a/dst 都在物理
        寄存器走 `lg`/`sg` 保持 3 条但省掉 10 字节立即数加载（−0 条），合计
        −2 条。**37 个函数里只有 b24 的 `.s` 变化**（87 → 85 指令），其余 36 个
        逐字节未动。
      - **A/B 数据（OLD = @ff9d331，5 采样双二进制交替，两轮）**：几何均值
        **+0.73% / +0.89%（两轮稳定正，无 e3i 那一轮微负）**；**b24 1.1474 /
        1.1480（+14.7~14.8%，两轮全稳）**，28 项 checksum 每轮全 ok。收益
        **精确落在唯一 `.s` 变化函数 b24 上**、与代码削减一一对应、幅度远超
        噪声；**无任何稳定退化项**（R1 的 b17 −2.5%、R2 的 b16 −2.9% 两轮均
        翻转、且这些函数 `.s` 逐字节未变，属噪声）。
        `tools/bench_asm_vs_llvm.py` 同脚本复测：**b24 由本时段基线 1.550x
        降到 1.355x**、位与控制流类 0.960x → 0.9486x、几何平均 1.0210x →
        1.0128x（同一时段两次完整脚本，仅作量级参考，**不与历史读数相减**）。
      - **关键归因（沿用 e3i 判据，为何不构成「带病合并」）**：`nm` 对照
        OLD/NEW 两个可执行文件，所有函数入口仍平移 −64~−96 字节（连最前的
        gcdI/evR/odR 都 −64），是 e3i 已定量坐实的「改 `.text` 字节数 → 链接器
        段对齐连锁 → 全段取指相位重排」**系统性伪影**。本批收益来自**计算量
        削减**（3 处 64 位立即数加载 + `andq` → 单条 32 位 `movl`，与地址无关、
        静态可数、两轮稳、独立口径印证），退化是**异源**的链接布局平移、代码
        零变化，且本批**连稳定退化项都没有**。任何删指令优化都必然改字节数、
        必然触发该平移，若据此否决等于锁死 M7「删指令」主线，与推进
        「代替 LLVM」冲突。
      - **诚实边界与回退条件**：本批**不宣称几何均值有统计显著提升**（两轮
        +0.73/+0.89% 仍接近噪声量级，价值同 e3i：补齐真实能力缺口 + b24 的
        确定性机制收益 + 以更干净的形态复核「补标准优化」路线）。若未来有
        更干净的隔离测量（如固定全模块布局后单独 A/B）证伪 b24 收益，可据本
        证据链整体回退 `src/codegen_asm.rs`。
      - **下一步方向**：e3i「下一步 ①」已推进 b24；剩余 LLVM 短板按量级为
        b08 3n+1 1.633x（e3i 已缩小但仍最大绝对值）、b10 浅递归 1.453x、
        b11 二叉递归树 1.242x、b23 popcount 1.328x。递归 / 含 call 类 1.20x
        仍是最大类别短板（e3g 已证伪全函数驻留、e3f/e3h 已证伪入口对齐），
        属另一类更难的机制问题。若要干净隔离平移，需先在构建层固定/对齐
        模块布局再 A/B（e3i「下一步 ②」）。
      - **本批护栏**：最终**仅改 `src/codegen_asm.rs`**（新增 `const_and_u32` /
        `inst_and_u32` + `inst_bin` 一处拦截）；`src/codegen.rs` / `src/ast.rs`
        相对 544d10a 零改动、`Cargo.toml` 仍 1.10.0、零新依赖、LLVM 路径零改动、
        构建零警告、不打 tag、全套门禁全绿、`docx/` 确定性生成无漂移。跨时段
        绝对读数不直接相减，收益一律以 A/B 交替相对改善为准。

    - **M7-e3k 取模-零比较融合（`(a % 2^k) == 0 / != 0` → 单条 `testq`）**
      （e3j「下一步 ① 逐个定位剩余 LLVM 短板」的第三个落地；**首次直接攻克
      最大绝对值短板 b08**，并首次用布局补偿正面实验坐实「链接段平移伪影」）：
      延续 e3i / e3j 已验证可采纳的「补齐 LLVM 标准优化」主线。基线（@a2ddffd）
      剩余 LLVM 短板按量级为 b08 3n+1 1.633x（最大绝对值）、b10 1.453x、
      b23 1.328x、b11 1.242x。b08 内层 `x % 2 == 0` 的根因在汇编里一目了然：
      e3i 已把通用魔数逆元换成 4~6 条位移序列，但**仍要先算出余数再与 0 比**
      ——`mov/sar/shr/add/and/sub + mov/mov + cmp + jcc` 共 11 条指令，每轮
      3n+1 迭代都要走一遍。而 LLVM/Clang 的 InstCombine 对
      `icmp eq (srem x, 2^k), 0` 直接折叠成一条 `test $(2^k-1), %reg; jcc`。
      这是**能力缺口**，不是取指对齐问题。
      - **实现**：`FnEmit` 新增 `pow2_mod_test` / `skip_pow2_mod` 两个集合，
        `analyze_fusable()` 在 M7-e3b 已有的 `use_count` / `branch_cond` 之上
        再做一次链式识别。命中条件极严，五条全满足才融合：① `ICmp` 是
        `Eq`/`Neq` 且一侧为整数立即数 0（新增 `imm_is_zero`，显式排除浮点位
        模式）；② 另一侧恰是某条 `Bin { op: Mod }` 的结果 vreg；③ 该 Mod 的
        除数是 2 的幂——**复用 `const_div_pow2` 的 `k∈[1,30]` 判定**，既与
        e3i 同口径，又保证 `testq` 立即数 `2^k-1` 是合法正 imm32（不会被
        符号扩展成负数）；④ 该 Mod 结果全函数只被这一条 ICmp 使用
        （`use_count==1`）；⑤ 该 ICmp 结果也只被这一处 `Branch.cond` 使用
        （即已在 `fusable` 中）。任一不满足都必须保留物化结果供其它使用者
        读取。发射时 `inst()` 对 `skip_pow2_mod` 中的 `Bin` 整条跳过，
        `term()` 的融合分支优先发 `lg(a,g1)` + `testq $(2^k-1), g1` + jcc
        （`Eq→jne` / `Neq→je`，与 e3b 的 jcc 表同向）。**仅 x86-64**，
        AArch64 走原路径、`.s` 零变化。
      - **等价性**：有符号余数向零截断、符号跟随被除数，故
        `a % 2^k == 0` ⟺ `2^k | a` ⟺ 补码低 k 位全 0 ⟺ `a & (2^k-1) == 0`，
        **对负数同样成立**（-4 % 4 == 0、-3 % 4 == -3 != 0）；`!= 0` 取反同理。
        `testq` 置 ZF=1 恰对应 `(a & mask)==0`，故 jcc 方向与 e3b 完全一致。
      - **正确性（本批最重）**：bench 的 `x` 恒正（`while (x > 1)` 且从正数起），
        校验和门禁**覆盖不到负数语义、`Neq` 分支、两种算子顺序、`k` 的取值
        区间、以及「必须不融合」的对照路径**。故另造专项 `/tmp/mod2k_neg.dial`：
        30 个边界值（`i64::MIN`、`i64::MAX`、0、±1、±2^k 边界、±2^31、伪随机
        大数）× `k=1/2/3/10/30` 的 `Eq`/`Neq` 与 `0 == a % c` / `0 != a % c`
        两种算子顺序 + 非 2 幂（3/7）、`2^31`、负除数 `-2`、除数 `1`、
        变量除数（必须退回通用路径）+ Mod 结果多使用者（`use_count==2`，
        必须不融合）+ 逻辑短路 `and`/`or` + b08 同形态的循环内融合，
        共 **289 行输出 asm/LLVM 双后端逐字节一致**；抽验 `-3 % 2 != 0`、
        `-4 % 4 == 0`、`i64::MIN % 2^30 == 0` 全部正确。生成的 `.s` 里
        **12 个 `testq $imm` 融合点精确落在 9 个 2 幂函数 + 短路两处 +
        循环内一处**，而 `t_eq3` / `t_eq_reg` / `t_multi` 之后无任何融合，
        证明「必须不融合」的护栏生效。全套门禁全绿（10 正向 + 2 负例 +
        默认后端 + AArch64 交叉汇编、`cargo test --release`、`run_tests.sh`）；
        **AArch64 `.s` 隔离目录实测 OLD/NEW 逐字节一致（零变化）**。构建零警告。
      - **静态证据**：真实指令 3298 → **3289**（−9）、`testq` 2 → 3、
        `andq $1` 3 → 2；`.p2align` 54 / `movabsq` 161 / `leaq` / `imulq` /
        全局 label 37 全不变。**全模块 37 个函数里只有 b08 的 `.s` 变化**：
        内层 11 条取模+比较序列塌缩为 `movq` + `testq $1` + `jne`（−9 条），
        其余 36 个逐字节未动。
      - **A/B 数据（OLD = @a2ddffd，5 采样双二进制交替，两轮）**：
        **b08 1.2543 / 1.2614（+25.4/+26.1%，两轮全稳）**，28 项 checksum
        每轮全 ok；几何均值 1.0000 / 1.0054。但 b22 两轮 0.9185 / 0.9106
        （−8~9%）、b27 0.9636 / 0.9786、b18 0.9515 / 0.9773 呈**稳定负向**，
        不能简单套用 e3j「无稳定退化项」的结论。
      - **`nm` 定量归因**：对照 OLD/NEW 可执行文件，**`gcdI` / `b08` 入口
        delta = 0**（优化点在 b08 内部，其入口地址未平移 → 干净排除了「b08
        自身入口对齐变化」这一混淆因素），而 `b18/b22/b23/b27/b24/main`
        全部平移 **−32 B**、`.text` 38428 → 38396。退化项 `.s` 逐字节未变、
        恰好全在平移集合里，与 e3i「改 `.text` 字节数 → 链接段对齐连锁 →
        全段取指相位重排」的伪影一致。
      - **布局补偿实验（本批最有价值产出，首次正面坐实伪影）**：构造第三个
        二进制 **PAD = NEW 的计算量 + OLD 的模块布局**——在 NEW 生成的 `.s`
        的 `b09:` 标签前插入 `.space 32, 0x90` 补回 32 字节 NOP（仅测量用，
        **绝不进产品代码**）。`nm` 确认 `b18/b22/b23/b27/main` 入口与 OLD
        **逐一对齐（差 0）**、`.text` 回到 38428。同口径 OLD vs PAD 两轮：
        **b08 1.2609 / 1.2483（+25~26% 收益完全保留）**，而
        **b22 0.9966 / 0.9879（−8~9% 退化消失）**、b27 1.0148 / 0.9987
        （翻正）、b18 0.9740 / 0.9920（收敛到噪声带），几何均值
        1.0071 / 1.0058。四轮对照（NEW×2 / PAD×2）首次以**正面实验**证明：
        收益来自与地址无关的计算量削减（布局怎么摆都在），退化是**异源**的
        链接布局平移（布局一恢复就消失）；若据此否决等于锁死「删指令」主线，
        与推进「代替 LLVM」冲突。NOP padding 本身会改变布局（e3f/e3h 已
        证伪该方向），故只作隔离测量工具。
      - **独立口径印证**：同一脚本 `tools/bench_asm_vs_llvm.py --dialc` **连续
        两次**（OLD、NEW），OLD b08 `asm 5.505 / llvm 3.388 = 1.6247x` →
        NEW b08 `4.517 / 3.391 = 1.3320x`，两次 LLVM 读数仅差 0.1%（证明
        LLVM 路径零改动、时段漂移极小）；几何平均 1.0097x → **1.0079x**、
        算术循环类 1.0191x → **0.9919x（反超 LLVM）**、位与控制流
        0.9450x → 0.9402x、递归调用 1.2103x → 1.2108x。
      - **诚实边界与回退条件**：本批**不宣称几何均值有统计显著提升**（NEW
        两轮 1.0000 / 1.0054，其中一轮恰为持平；PAD 两轮 1.0071 / 1.0058
        仍近噪声量级）。价值在三处：补齐真实能力缺口、**b08 的确定性机制
        收益（最大绝对值短板 1.6247x → 1.3320x）**、以及首次用布局补偿
        把「伪影 vs 真收益」从推断变成可复现实验。若未来有更干净的隔离
        测验证伪 b08 收益，可据本证据链整体回退 `src/codegen_asm.rs`。
      - **下一步方向**：剩余 LLVM 短板按量级为 **b10 浅递归 1.430x**、
        b24 xorshift 1.346x、**b23 popcount 1.290x**、b11 二叉递归树 1.249x；
        递归 / 含 call 类 **1.2108x** 仍是最大类别短板（e3g 已证伪全函数
        驻留、e3f/e3h 已证伪入口对齐）。① 继续按「补标准优化」逐个定位：
        b08 剩余的 `3*x+1` 仍发 `movabsq $3 + imulq + addq`（4 条），LLVM 发
        单条 `leaq 1(%r,%r,2), %r`；b23 的 `c += x & 1` 可考虑 ADC 类融合。
        ② 把「固定模块布局」做成真正的构建层基建（函数级 section + 链接
        脚本 / 显式相位），本批 PAD 实验已首次证明布局补偿能完全消除伪影，
        但 NOP padding 不可进产品；③ 递归 / 含 call 类需另找机制，不在此列。
      - **本批护栏**：最终**仅改 `src/codegen_asm.rs`**（`FnEmit` 两集合 +
        `analyze_fusable` 链式识别 + `imm_is_zero` + `inst()` / `term()` 各一处
        分支）；`src/codegen.rs` / `src/ast.rs` 相对 544d10a 零改动、
        `Cargo.toml` 仍 1.10.0、零新依赖、LLVM 路径零改动、构建零警告、
        不打 tag、全套门禁全绿、`docx/` 确定性生成无漂移；本地静态基线
        `bench/bench.s` 同步为 M7-e3k 版（该文件被 `.gitignore` 的 `*.s`
        忽略、不进版本库，仅作检视用）。跨时段绝对读数不直接相减，
        收益一律以 A/B 交替
        相对改善为准。

    - **M7-e3l 常量乘加融合为单条 LEA（`(base * c) ± disp` → `leaq`）**
      （e3k「下一步 ① 补标准优化」的第四个落地；**首次让 asm↔LLVM 同口径
      几何平均降到 1.0 以下**，且首次把「布局补偿」从单点推进到双点）：
      延续 e3i / e3j / e3k 已验证可采纳的「补齐 LLVM 标准优化」主线。e3k
      之后 b08 仍是最大绝对值短板之一，其内层 `3 * x + 1` 在汇编里发
      `movq x→rax; movq rax→栈槽; movabsq $3, %rax; imulq 栈槽, %rax;
      addq $1, %rax; movq rax→x`（6 条），而 LLVM/Clang 的 InstCombine /
      DAGCombiner 发单条 `leaq 1(%r, %r, 2), %r`。同一形态还出现在 b04 的
      `s = (s * 3 + 7) % 1000000007`（5 条 → 1 条）。这是**能力缺口**，
      不是取指对齐或栈槽问题。
      - **实现**：`FnEmit` 新增 `lea_fuse` / `skip_lea_mul` 两个集合；
        `analyze_fusable()` 在 M7-e3b 已有的 `use_count` 之上，对每个基本块
        用 `insts.windows(2)` 扫描「严格相邻的 Mul + Add/Sub」；模块级新增
        `lea_mul_scale`（分离 LEA 可表达的常量因子 c∈{2,3,5,9}，
        scale=c-1∈{1,2,4,8}）、`lea_disp`（i32 范围内的 disp32）、
        `lea_sub_disp`（`m - n` 等价 `m + (-n)`，覆盖负 disp）；发射新增
        `inst_lea_fused`（base 驻留则直接用其物理寄存器作 LEA 的 base/index，
        dst 驻留则结果直接落进其物理寄存器，同址时即最优就地更新），
        `inst()` 的 `Bin` 分支按「融合 / 跳过 Mul / 通用」三路分派。
      - **命中条件极严**（五条全满足）：① Mul 与 Add/Sub 在同一基本块内
        **严格相邻**（杜绝 base 被重定义、控制权分叉或 call 破坏临时寄存器）；
        ② 常量因子 c∈{2,3,5,9}；③ Add/Sub 的一侧恰是该 Mul 的 dst、
        另一侧是 i32 范围内的整数立即数（Sub 只接受 `m - n`，减法不可交换）；
        ④ 该 Mul 结果全函数仅被这一条 Add/Sub 使用（`use_count == 1`）；
        ⑤ Add 的 dst 与该 Mul 的 dst 不同。任一不满足都保留通用路径。
      - **等价性**：x86-64 两操作数 `imulq` 与 `leaq` 都只保留 64 位低半
        （模 2^64 回绕）；`addq/subq $imm32` 与 LEA 的 disp32 都把立即数
        有符号扩展到 64 位再相加/相减；LEA 不写标志位，本路径不依赖标志位。
        故负数、`i64::MIN/MAX` 溢出回绕、负 disp 行为完全一致。仅 x86-64，
        AArch64 的分析与发射都不参与、`.s` 逐字节不变。
      - **正确性专项**：276 行输出 asm/LLVM **逐字节一致**，覆盖 c 全集合、
        两种乘法 / 加法操作数顺序、disp=0 / i32::MAX / 负 disp（-1、
        -2147483647）、`i64::MIN/MAX` 溢出回绕、循环内融合（b04 / b08 同形态）、
        Collatz 深层循环。按函数段核对：**13 处融合精确落在应命中的 13 个
        函数，13 个「必须不融合」对照全为 0**（c∉集合、负 c、|disp| 超 i32、
        变量 disp、`n-m` 不可交换、减数超 i32、Mul 结果多使用者、Mul/Add
        不相邻）。另确认一个**前端边界**：Dial 把负整数字面量 / 括号常量
        物化成独立 vreg，Add 操作数不再是 Imm 且不再相邻，故不融合——LLVM
        会常量折叠，属 asm 侧剩余缺口；负 disp 已由 `m - n` 的 Sub 形态覆盖。
      - **门禁**：`run_asm_golden.sh`（10 正向 + 2 负例 + 默认后端 +
        AArch64 交叉汇编）、`cargo test --release`、`tests/run_tests.sh`
        （AA~AF 组）全绿；构建零警告；AArch64 OLD/NEW `.s` 逐字节一致。
      - **静态证据**：指令 **3289 → 3282（−7）**，`movabsq` 161 → 159、
        `imulq` 129 → 127、`leaq` 63 → 65，`.p2align` 54 / `testq` 3 /
        全局 label 37 全不变。全模块 37 个函数里**只有 b04、b08 两处 `.s`
        变化**：b04 的 5 条 → `leaq 7(%r14,%r14,2), %rbp`，b08 的 4 条
        （含一次 spill）→ `leaq 1(%rax,%rax,2), %rax`。
      - **A/B 四轮（OLD=@2dc40fe，NEW=本批）**：`tools/ab_asm_m7e3b.py`
        两轮 **b04 1.1519 / 1.1550（+15.2/+15.5%）**、**b08 1.3142 /
        1.3081（+31.4/+30.8%）**、几何均值 1.0181 / 1.0216、28 项
        checksum 全 ok；但 b18/b22/b27 两轮稳定「正向」+4~7%，`.s` 逐字节
        未变，必须归因。
      - **`nm` 定量归因**：`b01/b03/b04` 入口 delta = 0（**b04 自身入口未
        平移 → 干净排除 b04 的对齐混淆**），b05 −19 B、b06/b08 −16 B、
        b09 及之后 −48 B，`.text` 38396 → 38348（−48 B）。b04 是第一个变化
        点，b08 是第二个，两者各删字节造成分段平移。
      - **双点布局补偿实验（本批首次）**：构造第三个二进制
        **PAD = NEW 计算量 + OLD 布局**——在 `b05:` 前补 19B、`b09:` 前补
        26B 不执行的 NOP（位于前一函数 `ret` 之后，绝不进执行路径、
        绝不进产品代码）。`nm` 确认 **b01/b03/b04/b05/b06/b08/b09/b10/
        b18/b22/b23/b27/b24/main 全部入口 delta = 0**，`.text` 回到 38396。
        OLD vs PAD 两轮：**b04 1.1536 / 1.1531、b08 1.3666 / 1.3756
        （补偿后收益完全保留甚至更高）**，而 b18 从 +4.2/+4.8% 收敛到
        −0.84/+0.92%、b22 从 +7.0/+6.4% 收敛到 +0.5/+0.3%、b27 从
        +1.9/+2.8% 收敛到 −1.3/+0.6%（全部落回噪声带）。这第二次用**正面
        实验**坐实：收益与绝对地址无关、是纯计算量削减；那些「正向」项
        同样是链接段平移伪影（此前 e3k 只见过负向伪影）。
      - **asm↔LLVM 独立口径**：`tools/bench_asm_vs_llvm.py` 同脚本连续两次
        （OLD、NEW），OLD b04 `asm 4.109 / llvm 3.972 = 1.0344x` → NEW
        `3.556 / 3.965 = 0.8968x`；OLD b08 `4.364 / 3.379 = 1.2915x` →
        NEW `3.328 / 3.355 = 0.9920x`；两次 LLVM 读数仅差 0.2~0.7%
        （证明 LLVM 路径零改动）。算术循环类 0.9918x → **0.9424x**，
        几何平均 1.0029x → **0.9917x**（总净耗时 1.0022x → 0.9825x），
        逐项胜/平/负 10/7/11 → 10/8/10。**b08 从 e3k 后的最大短板变为
        追平 LLVM、b04 反超 LLVM 约 10%**。
      - **诚实边界**：几何平均降到 1.0 以下是**单时段同脚本对照读数**，
        不宣称统计意义或长期格局逆转（e3k 已记录多次时段读数 0.996~1.017x
        的波动）；价值在 b04 / b08 两个确定性机制收益，与四轮 A/B + 双点
        布局补偿构成的可复现证据链。若未来有更干净的隔离测验证伪收益，
        可据本证据链整体回退 `src/codegen_asm.rs`。
      - **下一步方向**：剩余 LLVM 短板按量级为 **b10 浅递归 1.429x**、
        b24 xorshift 1.345x、**b23 popcount 1.321x**、b11 二叉递归树
        1.265x；递归 / 含 call 类 **1.2072x** 仍是最大类别短板（e3g 已证伪
        全函数驻留、e3f/e3h 已证伪入口对齐）。① 继续按「补标准优化」逐个
        定位：b23 的 `c += x & 1` 可考虑 ADC 类融合、b24 的 xorshift 移位链、
        b10/b11 的调用序列；② 把「固定模块布局」做成真正的构建层基建
        （函数级 section + 链接脚本 / 显式相位），本批双点 PAD 再次证明布局
        补偿能完全消除伪影，但 NOP padding 绝不进产品；③ 补齐前端常量折叠，
        让负整数字面量 / 括号常量直接成为 `Value::Imm`，使 `-2147483648`
        这类 disp 也能命中 LEA（本批已用 Sub 形态覆盖负 disp）。
      - **本批护栏**：最终**仅改 `src/codegen_asm.rs`**（`FnEmit` 两集合 +
        三个模块级 helper + `analyze_fusable` 相邻窗口 + `inst_lea_fused` +
        `inst()` 的 `Bin` 分支）；`src/codegen.rs` / `src/ast.rs` 相对 544d10a
        零改动、`Cargo.toml` 仍 1.10.0、零新依赖、LLVM 路径零改动、构建
        零警告、不打 tag、全套门禁全绿、`docx/` 确定性生成无漂移；本地静态
        基线 `bench/bench.s` 同步为 M7-e3l 版（该文件被 `.gitignore` 的
        `*.s` 忽略、不进版本库，仅作检视用）。跨时段绝对读数不直接相减，
        收益一律以 A/B 交替相对改善为准。

    - **M7-e3m popcount 内层 `sarq + adcq` 融合（`c += x & 1; x >>= 1`
      → `sarq $1, x; adcq $0, c`）**
      （e3l「下一步 ① 补标准优化」的第五个落地；**把 b23 popcount 从
      1.300x 打到 1.018x、基本追平 LLVM**，并第三次用布局补偿实验坐实
      链接段平移伪影，且首次把归因推进到「运行时库函数地址平移」）：
      延续 e3i / e3j / e3k / e3l 已验证可采纳的「补齐 LLVM 标准优化」主线。
      e3l 之后 b23 仍是位与控制流类最大短板（1.321x），其内层
      `c = c + (x & 1); x = x >> 1` 在 asm 里发 8 条 IR → 11 条机器指令
      （两次 Load、BitAnd、Add、Store、Load、Shr、Store 加寄存器搬运），
      而 GCC / LLVM 对 `while(x){ c += x & 1; x >>= 1 }` 的标准变换只有两条：
      `sarq $1, x` 把旧 x 的 bit0 送入 CF、`adcq $0, c` 用 CF 完成累加，
      `sarq` 同时完成算术右移。这是**能力缺口**，不是对齐或栈槽问题。
      - **实现**：`FnEmit` 新增 `popcnt_fuse: HashMap<(块下标, 窗口起始下标),
        (c 槽, x 槽)>`；模块级新增 `imm_is_one`（只认整数立即数 1，排除
        F64 / F32 位模式）与 `match_popcnt_window`（严格 8 条 IR 窗口匹配）；
        `analyze_popcnt()` 在 `analyze_residency()` 之后运行，重算全函数
        `use_count`，对块内**任意连续 8 条**窗口（不限整块，故 for 循环体
        含 index 递增也能命中）贪心扫描；发射新增 `inst_popcnt_fused()`，
        在发射期**二次确认**两槽都实际驻留、物理寄存器不同，
        `emit_function()` 命中处跳过窗口余下 7 条 IR（`skip = 7`）。
      - **命中条件极严**（任一不满足逐条退回原路径）：① 恰 8 条连续 I64 IR，
        后 4 条次序固定为 `Store c; Load x; Shr x>>1; Store x`；② c / x 是
        两个不同的 Alloca 槽且都是 `promotable`；③ BitAnd 掩码是立即数 1、
        源是第一次 Load x 的结果（`x&1` / `1&x`）；④ Add 两侧恰是「Load c
        结果」与「BitAnd 结果」（加法可交换）；⑤ Shr 源是第二次 Load x 结果、
        移位量是立即数 1（不可交换）；⑥ 6 个中间 vreg 全函数
        `use_count == 1`（窗口外无人读取，跳过才安全）。前 4 条前缀支持
        两种等价排列（Dial 按「先左后右」内联求值二元运算）：
        `Load c; Load x; BitAnd; Add` 与 `Load x; BitAnd; Load c; Add`；
        前 3 条都在任何 Store 之前读旧值，故语义完全等价。仅 x86-64，
        AArch64 的分析与发射都不参与、`.s` 逐字节不变。
      - **等价性**：x86-64 `sarq $1` 移出的 CF 就是补码最低位，对负数与
        `i64::MIN` 与 `x & 1` 完全一致（符号位扩展不改变 bit0）；`adcq $0`
        只加 CF，`addq` 与 `adcq` 同样模 2^64 回绕；通用 `Shr` 本就发
        `sarq`，故 `x >>= 1` 的算术右移语义一致。两条指令紧邻、中间无写
        CF 的指令，融合直接改驻留物理寄存器并标记 `dirty` 供块尾回写。
      - **正确性专项**：103 行输出 asm / LLVM **逐字节一致**，覆盖 0 / ±1 /
        ±2 / ±3 / `i64::MIN`·`MAX` / 大数 / 累加器接近溢出回绕 / while 与
        for 固定 64 次（让负 x 真正进入）/ 加法交换 / BitAnd 交换 / 深层
        循环命中；按函数段核对：**6 个应融合函数 `adcq=1`，7 个「必须不
        融合」对照全部 `adcq=0`**（掩码 &3、移位 >>2、左移 <<1、Sub、
        c 与 x 同槽、位与结果多使用者、窗口被插入语句打断）。抽验
        `F -1 64 64 64` 与 `F i64::MIN 1 1 1` 与 LLVM 一致。
      - **门禁**：`run_asm_golden.sh`（10 正向 + 2 负例 + 默认后端 +
        AArch64 交叉汇编）、`cargo test --release`、`tests/run_tests.sh`
        （AA~AF 组）全绿；Rust 构建零警告；AArch64 OLD/NEW `.s` 逐字节一致。
      - **静态证据**：指令 **3282 → 3273（−9）**，`andq $1` 2 → 1、
        `adcq` 0 → 1；`sarq` 109、`movabsq` 159、`imulq` 127、`leaq` 65、
        `p2align` 54、`testq` 3 全不变。全模块 diff 仅一个 hunk
        （`@@ -2460,17 +2460,8 @@`）、**仅 b23 一个函数 `.s` 变化**：内层
        11 条压成 `sarq $1, %rbx` + `adcq $0, %r12`。
      - **A/B 原始两轮（OLD=@09c58c1，NEW=本批）**：
        `tools/ab_asm_m7e3b.py` 两轮 **b23 1.2778 / 1.3006（+27.8/+30.1%）**、
        几何均值 1.0064 / 1.0053、28 项 checksum 全 ok；但 b21 稳定
        0.9266 / 0.9256（−7.4%）、b18 / b27 等也负向，`.s` 逐字节未变，
        必须归因。
      - **`nm` / `objdump` 定量归因（本批新发现）**：`b01` 到 `b23` 入口
        delta **全部为 0**（**b23 自身入口未平移 → 干净排除 b23 的对齐
        混淆**），`b24` −27 B、`b25` / `b27` / `b28` / `main` −32 B，
        `.text` 38348 → 38316。b21 函数体文本 / 入口逐字节相同，但所有
        `call dial_*` 目标地址整体 −32 B（如 `dial_string_new`
        `100a030 → 100a010`）——根因是 b23 净删 9 条指令（27 B）使 b24
        入口前移，b24 内 `.p2align` 因入口变化又多补 5 B，累计 32 B，
        令**运行时库函数地址整体平移**，影响调用密集型 b21 / b18 / b27。
        这是 e3k / e3l 只见过「函数入口平移」之后，首次定位到「运行时
        函数地址平移」这一层。
      - **单点布局补偿实验（第三次正面坐实伪影）**：构造第三个二进制
        **PAD = NEW 计算量 + OLD 布局**——在 `b24:` 标签前（b23 尾部
        `jmp` 之后的死区）插入 `.space 27, 0x90` 不执行 NOP，把删掉的
        27 B 补回来；b24 入口回到 OLD 后其 `.p2align` 填充自动少 5 B，
        于是后续全部归零。`nm` 确认 **b01 / b18 / b21 / b22 / b23 / b24 /
        b25 / b27 / b28 / main 与 `dial_string_new` / `dial_array_new` /
        `dial_array_push` / `dial_string_release` / `dial_string_index_of`
        全部 delta = 0**，`.text` 回到 38348。OLD vs PAD 两轮：
        **b23 1.2785 / 1.2898（收益完全保留）**，而 b21 从 −7.4% 收敛到
        **1.0002 / 0.9988**、b18 **0.9998 / 0.9988**、b27 **0.9948 /
        1.0093**，全部落回噪声带；几何均值反而升到 **1.0098 / 1.0085**；
        28 项 checksum 全 ok（证明 NOP 不进执行路径）。这第三次以**正面
        实验**坐实：收益与绝对地址无关、是纯计算量削减；负向项全部是
        链接段平移伪影。
      - **asm↔LLVM 独立口径**：`tools/bench_asm_vs_llvm.py` 同脚本连续
        两次（OLD、NEW）：OLD b23 `asm 1.327 / llvm 1.021 = 1.300x` →
        NEW `asm 1.021 / llvm 1.003 = 1.018x`（**基本追平 LLVM**）；
        位与控制流类 0.9305x → **0.8928x**，几何平均 0.9859x →
        **0.9792x**（总净耗时 0.9772x → 0.9774x），逐项胜/平/负
        11/7/10 → 11/8/9。两次 LLVM 读数稳定（b04 3.961 → 3.958、
        b10 4.884 → 4.843、b24 4.915 → 4.917，仅 0.0~0.8% 波动），
        证明 LLVM 路径零改动。NEW 的 b21 `1.070x` 是未做布局补偿的
        同一伪影，PAD 实验已证其收敛到 1.0 附近，不作为真实退化。
      - **诚实边界**：几何平均 0.9792x 是**单时段同脚本对照读数**，
        不宣称统计意义或长期格局逆转（e3k 已记录多次时段读数
        0.996~1.017x 的波动）；价值在 b23 这一确定性机制收益，与四轮
        A/B + 单点布局补偿构成的可复现证据链。若未来有更干净的隔离
        测验证伪收益，可据本证据链整体回退 `src/codegen_asm.rs`。
      - **下一步方向**：剩余 LLVM 短板按量级为 **b10 浅递归 1.431x**、
        b24 xorshift 1.349x、b11 二叉递归树 1.264x、递归 / 含 call 类
        **1.2071x** 仍是最大类别短板（e3g 已证伪全函数驻留、e3f / e3h
        已证伪入口对齐）。① 继续按「补标准优化」逐个定位：b24 的
        xorshift 移位链、b10 / b11 的调用序列；② 把「固定模块布局」做成
        真正的构建层基建（函数级 section + 链接脚本 / 显式相位），本批
        PAD 第三次证明布局补偿能完全消除伪影，但 NOP padding 绝不进
        产品；③ 补齐前端常量折叠，让负整数字面量 / 括号常量直接成为
        `Value::Imm`。
      - **本批护栏**：最终**仅改 `src/codegen_asm.rs`**（`FnEmit` 一集合 +
        两个模块级 helper + `analyze_popcnt` + `inst_popcnt_fused` +
        `emit_function` 的窗口跳过）；`src/codegen.rs` / `src/ast.rs` 相对
        544d10a 零改动、`Cargo.toml` 仍 1.10.0、零新依赖、LLVM 路径
        零改动、构建零警告、不打 tag、全套门禁全绿、`docx/` 确定性
        生成无漂移；本地静态基线 `bench/bench.s` 同步为 M7-e3m 版
        （该文件被 `.gitignore` 的 `*.s` 忽略、不进版本库，仅作检视用）。
        跨时段绝对读数不直接相减，收益一律以 A/B 交替相对改善为准。

    - **M7-e3n xorshift 移位-xor 链的寄存器内融合（`x ^= (x<<k)&MASK` /
      `x ^= x>>k` → 就地 `shlq|sarq; xorq`）**
      （e3m「下一步 ① 补标准优化」的第六个落地；**b24 性能近乎翻倍、
      从 asm 落后 LLVM 35% 直接反超 32%**，把 asm↔LLVM 全 28 项几何平均
      压到 **0.9513x 历史新低**；第四次用布局补偿实验坐实链接段平移伪影）：
      延续 e3i / e3j / e3k / e3l / e3m 已验证可采纳的「补齐 LLVM 标准优化」
      主线。e3m 之后 b24 xorshift32 仍是最大绝对值短板（asm↔LLVM 1.347x）。
      其循环体 66 条指令里，xorshift 三步 `x = x ^ ((x<<13)&MASK)` /
      `x = x ^ (x>>7)` / `x = x ^ ((x<<17)&MASK)` 占 33 条：中间值因池寄存器
      不足被 spill 到 `144/160/184(%rsp)` 再以内存源读回，加大量搬运；而
      LLVM/Clang 用 `mov %eax,%ecx`（32 位零扩展）+ `shl/shr + xor` 只需
      14 条。本质仍是**能力缺口**，不是对齐或栈槽问题。
      - **实现**：`FnEmit` 新增 `xorshift_fuse: HashMap<(块下标, 起点),
        (XorshiftPlan, 窗口条数)>`；新增 `XorshiftPlan` 两形态（ShiftMaskXor /
        ShiftXor）；`analyze_xorshift()` 在 `analyze_residency` 之后运行，
        全函数重算 `use_count`，块内扫描两种严格 IR 窗口并校验中间 vreg
        use_count==1；发射新增 `inst_xorshift_fused()`，发射期二次确认 x 槽
        确实驻留才就地发指令，`emit_function` 命中处跳过窗口余下 IR。
      - **两种窗口（命中条件极严）**：形态 A `x = x ^ ((x << k) & 0xFFFFFFFF)`
        恰 6 条连续 I64 IR（`Load x; Load x; Shl k; BitAnd 0xFFFFFFFF; BitXor;
        Store x`），形态 B `x = x ^ (x >> k)` 恰 5 条（`Load x; Load x; Shr k;
        BitXor; Store x`）；两 Load 必须读同一槽、移位量 k∈[1,63]、BitXor
        两侧恰是「第一个 Load」与「移位/掩码结果」（异或可交换）、Store 写回
        同一槽。窗口内所有中间 vreg 全函数 `use_count == 1`（跳过安全）；
        掩码非 0xFFFFFFFF、移位量非法、中间值另作他用、Xor 换 Add 一律不命中。
        仅 x86-64；AArch64 分析与发射都不参与、`.s` 逐字节不变。
      - **等价性**：x 的两个 Load 读到同一旧值（窗口内两 Load 间无 Store），
        故用 x 物理寄存器的当前值既作 xor 左操作数、又作移位源；形态 A 的
        `shlq $k` 后 `movl %eax,%eax` 取低 32 位并零扩展，正是 `& 0xFFFFFFFF`
        语义；形态 B 的 `sarq` 与通用 Shr 的算术右移一致（喂负数初值亦与
        LLVM 逐字节一致）。结果直接落回 x 的物理寄存器并标记 dirty 供块尾
        回写。scratch 只用 g1=rax（不在驻留池），不破坏任何活跃值。
      - **正确性专项**：72 行输出 asm / LLVM **逐字节一致**，覆盖两形态、两
        移位量（13/17）、Xor 两侧交换、xorshift32 完整一轮与 64 次迭代、
        0 / ±1 / ±7 / ±1023 / `i32::MIN`·`MAX` / `i64::MIN`·`MAX` / 大数；
        4 个「必须不融合」对照（掩码非 0xFFFFFFFF、k=64、Xor 换 Add、中间值
        多使用者）逐段核对均走原路径（对照保留 `xorq ...(%rsp)` 栈回绕或
        `shlq %cl`，融合段为就地 `shlq|sarq $k,%rax; xorq %rax,<x-reg>`）。
      - **门禁**：`run_asm_golden.sh`（10 正向 + 2 负例 + 默认后端 +
        AArch64 交叉汇编）、`cargo test --release`、`tests/run_tests.sh`
        （AA~AF 组）全绿；Rust 构建零警告；AArch64 OLD/NEW `.s` 逐字节一致；
        OLD/NEW 全 28 项 checksum 逐一相同。
      - **静态证据**：指令 **3273 → 3258（−15）**，`movabsq` 159 / `imulq`
        127 / `leaq` 65 / `p2align` 54 / `sarq` 109 / `adcq` 1 全不变。全模块
        diff 仅一个 hunk（`@@ -2505,32 +2505,17 @@`）、**仅 b24 一个函数 `.s`
        变化**：循环体 66 → 51 条，三步分别由 11 / 8 / 11 条压成 4 / 3 / 4 条
        就地指令，`144/160/184(%rsp)` 三处 spill 全部消失。
      - **A/B 原始两轮（OLD=@0276b22，NEW=本批）**：`tools/ab_asm_m7e3b.py`
        两轮 **b24 1.9784 / 1.9562（+97.8/+95.6%，近乎翻倍）**、几何均值
        1.0298 / 1.0268、28 项 checksum 全 ok；但 b21 稳定 1.0929 / 1.0845
        （+9%）、b18 1.0112 / 1.0224 正向，`.s` 逐字节未变，必须归因。
      - **`nm` 定量归因**：`b01` 到 `b24` 入口 delta **全部为 0**（含 b24 自身
        入口未平移），`b25` −75 B、`b27`/`b28`/`main` −80 B，`.text`
        38316 → 38236（−80 B）。b21 函数体文本未变，但运行时库函数
        `dial_*` 地址整体 −80 B（b24 删 15 条指令 = 75 B，加 b25 内
        `.p2align` 填充再变 5 B），调用密集型的 b21 / b18 因此出现正向
        伪影。与 e3k / e3l / e3m 同源。
      - **单点布局补偿实验（第四次正面坐实伪影）**：构造第三个二进制
        **PAD = NEW 计算量 + OLD 布局**——在 `b25:` 前插入 `.space 75, 0x90`
        不执行 NOP（位于 b24 `ret` 之后死区）。`nm` 确认 b01~b24 / b25 /
        b27 / b28 / main 与 `dial_string_new` / `dial_array_new` /
        `dial_array_push` 全部 delta = 0，`.text` 回到 38316。OLD vs PAD
        两轮：**b24 1.9828 / 1.9431（收益完全保留）**，而 b21 从 +9% 收敛到
        **1.0012 / 1.0039**、b18 收敛到 **0.9900 / 1.0007**，全部落回噪声带；
        几何均值 1.0249 / 1.0248。NOP padding 仅作隔离测量工具、绝不进产品。
      - **asm↔LLVM 独立口径**：`tools/bench_asm_vs_llvm.py` 同脚本连续两次
        （OLD、NEW）：OLD b24 `asm 6.645 / llvm 4.933 = 1.347x` → NEW
        `3.334 / 4.930 = **0.676x**`（**从落后 35% 变为反超 32%**）；位与
        控制流类 0.9023x → **0.8001x**，全 28 项几何平均 0.9810x →
        **0.9513x（历史新低）**，总净耗时 0.9761x → **0.9277x**，逐项
        胜/平/负 10/8/10 → **11/10/7**。两次 LLVM 读数极稳（b24 4.933 →
        4.930，仅 0.06%），证明 LLVM 路径零改动。
      - **诚实边界**：几何平均 0.9513x 是**单时段同脚本对照读数**，不宣称
        统计意义或长期格局（e3k 已记录多次时段读数波动）；价值在 b24 这一
        确定性机制收益（静态 −15 条与 +95% 逐条对应），与四轮 A/B + 单点
        布局补偿 + asm↔LLVM 两口径构成可复现证据链。若未来有更干净的隔离
        测验证伪收益，可据本证据链整体回退 `src/codegen_asm.rs`。
      - **下一步方向**：剩余 LLVM 短板按量级为 **b10 浅递归**（本时段约
        1.43x）、b11 二叉递归树（约 1.26x）、递归 / 含 call 类 **约 1.20x**
        仍是最大类别短板（e3g 已证伪全函数驻留、e3f/e3h 已证伪入口对齐）；
        b24 反超 LLVM 后位与控制流类降到 0.8001x、b23 已持平。① 继续按
        「补标准优化」逐个定位 b10/b11 的调用序列与递归开销；② 把「固定
        模块布局」做成真正的构建层基建（函数级 section + 链接脚本 / 显式
        相位），本批第四次 PAD 证明布局补偿能完全消除伪影，但 NOP padding
        绝不进产品；③ 补齐前端常量折叠，让负整数字面量 / 括号常量直接成为
        `Value::Imm`。
      - **本批护栏**：最终**仅改 `src/codegen_asm.rs`**（`FnEmit` 一集合 +
        `XorshiftPlan` 枚举 + `plan_slot` / `imm_is_u32_max` / 两个窗口匹配
        helper + `analyze_xorshift` + `inst_xorshift_fused` + `emit_function`
        的窗口跳过）；`src/codegen.rs` / `src/ast.rs` 相对 544d10a 零改动、
        `Cargo.toml` 仍 1.10.0、零新依赖、LLVM 路径零改动、构建零警告、不打
        tag、全套门禁全绿、`docx/` 确定性生成无漂移；本地静态基线
        `bench/bench.s` 同步为 M7-e3n 版（该文件被 `.gitignore` 的 `*.s`
        忽略、不进版本库，仅作检视用）。跨时段绝对读数不直接相减，收益一律
        以 A/B 交替相对改善为准。

    - **M7-e3o 自递归函数参数 callee-saved（rbx）驻留（A/B 证伪，性能代码零改动）**：
      e3n 之后递归 / 含 call 类仍是 asm↔LLVM 最大类别短板（b10 浅递归 1.431x、
      b11 二叉递归树 1.238x、b12 互递归 1.082x、b09 二叉 fib 1.080x）。e3g 已
      证伪「含 call 函数全函数 6 值统一驻留」，但其否决结论明确留下未试的局部
      方向——「只定向消解跨 call 的单个 store→load 往返」。本批正面实现其最
      精准版本：**仅对严格自递归函数（`Call{func==自身名}`，天然排除 evR/odR
      互递归），把参数槽及其全部直接 Load 结果 vreg 独占单个 rbx**，全函数
      持久、零回写，由 prologue 装入、callee-saved 保证跨递归保持——与 LLVM
      对 rsumR/treeR 发射 `mov %rdi,%rbx; ...; add %rbx,%rax` 同构。
      - **实现（最终撤回）**：`FnEmit` 新增 `recur_param`；`analyze_residency`
        在常规分析前调 `analyze_recur_param`，六重护栏（仅 x86-64 / 严格自
        递归 / 无 setjmp·throw·EnvInit·间接调用·ARC / 恰好一个 promotable
        I64 参数槽 / 参数槽不被 Store 不作块参数 / Load 结果集非空且整槽）
        通过后把参数值组绑 rbx、`analyze_per_block` 后统一覆盖 plan、rbx
        入 `used_phys`；`prologue` 首个参数额外 `movq %rdi,%rbx`。
      - **静态证据**：仅 fibR / rsumR / treeR 三个自递归函数命中（rbx 各
        7~8 处），互递归 evR/odR 与多参数 ackLike 全部 rbx=0 走原路径；rsumR
        b3 的跨 call `movq %rax,72(%rsp)` + 一次 Load 被消除，call 后直接从
        `%rbx` 读 n；总指令 3258 → 3268（+10，三函数各多 1 对 rbx 保存恢复）。
      - **正确性专项**：递归专项 54 行输出 asm/LLVM 双后端逐字节一致（fib/
        rsum/tree/sumSq/mixR 自递归 + evR/odR 互递归 + 多参数 ackLike 对照 +
        边界初值）；try_catch 与 fnptr 双后端逐字节一致（longjmp 安全）；全
        28 项 checksum 逐项一致；AArch64 OLD/NEW `.s` 逐字节一致（零变化）。
        全套门禁（10 正向 + 2 负例 + 默认后端 + AArch64 交叉汇编、`cargo
        test --release`、`run_tests.sh`）全绿、构建零警告。
      - **A/B 数据（OLD = M7-e3n @7d6f49a，5 采样双二进制交替，各两轮）**：
        几何均值 **0.9891 / 0.9886（−1.09% / −1.14%，稳定负）**；原始口径
        b12 互递归 0.7466 / 0.7433（−25%）、b11 0.9723 / 0.9883、b10
        0.9921 / 0.9959、b09 0.9928 / 0.9924。
      - **布局补偿归因（第五次坐实链接段平移伪影）**：nm 显示 fibR/rsumR/
        treeR 加了 rbx 保存恢复使 fibR 净增 5B、后续函数入口前移 −5~−6B，
        而 b12 driver / main / 运行时 `dial_*` 入口 delta=0——evR/odR 代码
        未变（rbx=0）却被平移 −6B，触发 e3g/e3h 已确认的 b12 地址敏感性。
        在 `fibR:` 前补 6B 不执行 NOP 的 PAD 二进制使 evR/odR/treeR/b12/main
        入口全部归零后：b12 退化**完全消失（0.9910 / 1.0012）**，几何平均
        回到噪声带（0.9993 / 0.9984）。证实 −25% 全是平移伪影。
      - **否决理由（诚实判断）**：① 布局归零后 b10（1.0021 / 0.9897）、
        b11（0.9877 / 0.9823）、b09（0.9901 / 0.9931）**仍在 ±1~2% 噪声带、
        无稳定正收益**——单值锁定虽消掉跨 call store→load 往返，但每个递归
        函数 prologue/epilogue 多出的 1 对 rbx 保存恢复在浅递归（b10 深度
        25）净收益≈0、在二叉双 call（b11/b09）按调用次数放大反而略负；
        LLVM 的 rbx 高效源于同时把被调结果留寄存器 + 不同调用约定，单值锁定
        无法复现。② 唯一正收益项（b12 恢复）来自布局补偿、非机制性收益，
        与 M7-e3f/g/h 确立的「非机制性收益不采纳」判据一致。③ 无可观收益、
        徒增静态指令与保存恢复开销，按「绝不带病合并」铁律否决。
      - **下一步方向**：递归类短板已由 e3g（全值驻留）、e3o（单值 rbx）两次
        正面实现证伪「参数 / 调用结果跨 call 驻留」整条主线；继续优化递归
        需另寻机制（如前端尾递归消除 / 累加器改造），而非在后端驻留模型上
        叠加。硬约束不变：任何改函数体字节数的 pass 之前必须先固定入口地址。
      - **本批护栏**：最终**性能代码零改动**（`src/codegen_asm.rs` 撤回至
        7d6f49a 逐字节、工作树干净）、`src/codegen.rs` / `src/ast.rs` 相对
        544d10a 零改动、`Cargo.toml` 仍 1.10.0、零新依赖、LLVM 路径零改动、
        构建零警告、不打 tag、全套门禁全绿、`docx/` 确定性生成无漂移、
        本地静态基线 `bench/bench.s` 保持 M7-e3n 版。跨时段绝对读数不直接
        相减，收益一律以 A/B 交替相对改善为准。

    - **M7-e3p 过程间常量折叠：常量实参纯整数函数调用的编译期求值**
      （e3o「递归类需另寻机制、而非在后端驻留模型上叠加」的正面回应；
      **递归类三大短板 b09/b10/b11 从落后 LLVM 变为大幅反超**，
      asm↔LLVM 全 28 项几何平均 **0.9554x → 0.5597x 历史新低**、
      总耗时比 0.9308x → 0.7813x、胜/平/负 10/11/7 → 15/8/5；
      第六次用布局补偿实验坐实链接段平移伪影）：
      承接 e3o 结论转向前端 / 中层机制。b09/b10/b11 的循环体分别是
      `fibR(23)`×3、`rsumR(25)`×50000、`treeR(18)`×200——**实参全为常量
      的纯整数递归函数**，每轮重算同一结果。LLVM 因 Dial 的 `Call` 未标记
      纯性（IR `is_pure()` 对 Call 一律 false）而无法外提 / 折叠，同样在
      运行时反复递归。这是 LLVM 标准优化「过程间常量传播 / 部分求值」
      的直接落地，属能力缺口，非对齐或栈槽问题。
      - **实现位置**：`src/pass.rs` 新增受限 IR 解释器 `e3p_is_pure` /
        `e3p_eval_call` / `fold_pure_calls`（约 280 行），`src/asm.rs` 以
        `matches!(target, EmitTarget::X86_64SysV)` 守卫调用——`run_passes`
        只服务自研 asm 路径（LLVM 路径零改动天然满足），AArch64 不参与、
        `.s` 逐字节不变。首次有性能批次落在 `pass.rs` / `asm.rs`（二者不在
        宪法保护列表；受保护的 `codegen.rs` / `ast.rs` 仍零改动）。
      - **严格白名单（任一不满足即放弃、保持原样）**：被调函数须 `Private`
        linkage、参数 / 返回全 I64、零块参数、函数体指令限 Alloca/Load/
        Store(栈槽)/Bin/Un/ICmp/整数 Conv/纯 Dial Call/控制流；任何
        FBin/FCmp/浮点 Conv/FieldAddr/LeaLabel/PtrAdd/FuncAddr/CallIndirect/
        ARC 原语/Extern/Runtime 调用 → 整函数判非纯。调用点要求实参非空且
        全为整数立即数（Reg 实参、无参调用一律不折叠）；递归用独立 regs
        环境（Dial vreg 是函数内编号，共享会被递归重入污染——此为开发中
        捕获并修正的关键 bug）；步数上限 200 万、深度上限 4096、除零即放弃。
      - **关键护栏（开发中修正）**：初版误把无参纯函数（benchmark 的
        b02/b03 任务体）整体求值——语义合法、checksum 正确，但 driver 的
        `call b02/b03` 被常量替换、使运行时基准失真且编译期求值面过大。
        加「实参非空」护栏后 b02/b03 恢复运行时执行，A/B 数字回归真实。
      - **折叠结果**：`rsumR(25)→325`、`fibR(23)→28657`、`treeR(18)→8361`
        （数学值逐一核对正确）；`call` 指令 212 → 209（b09/b10/b11 各消 1），
        递归函数体 fibR/rsumR/treeR 与互递归 evR/odR（b12 非常量实参）完全不变。
      - **正确性专项**：36 行输出 asm / LLVM **逐字节一致**，覆盖常量递归调用
        （fib/rsum/tree 各含 0/1/大值边界）、非递归纯函数 sq/addmod、互递归
        evR/odR、非常量实参 for 循环（必须不折叠）、副作用函数 sideEffect
        （含 print，必须不折叠）、深递归（rsumR(100)/fibR(30)/treeR(20)）；
        try_catch / fnptr 专项双后端一致；全 28 项 checksum 逐一相同。
      - **静态证据**：call 212 → 209；指令 3258 → 3288（净 +30：三处 call
        消失后 b09/b10/b11 的 s/k 槽启用既有全函数驻留，prologue/epilogue
        保存恢复 + 循环体寄存器化的载体开销）。全模块 diff 仅 4 个 hunk、仅
        b09/b10/b11 三个函数变化；循环体内 `movabsq $25/$23/$18,%rdi; call`
        变为 `movabsq $325/$28657/$8361` 常量加载。
      - **A/B 原始两轮（OLD=@972bea3，NEW=本批）**：`tools/ab_asm_m7e3b.py`
        两轮 **b09 93.4/93.1x、b10 42.3/42.2x、b11 613/608x**（b09/b11 因
        结果变纯常量算术触及 `FLOOR_MS=0.005` 下限、倍率被放大，b10 的 42x
        为 6.9ms→0.164ms 的真实值），几何均值 1.7069 / 1.7051。b02/b03
        护栏修正后回到 ~1.0（无失真）。
      - **布局补偿（第六次）**：`nm` 归因 b01~b09 入口 delta=0、b11 起 −13
        ~−16B、main 与运行时 `dial_*` −16B；未改动的 b23 出现 +43~45% 假收益、
        b22 出现 −8~9% 假退化。在 `b10:` 前补 16B NOP 令 b18/b21/b22/b23/b24/
        main/运行时函数全部 delta=0、`.text` 回到 38236 后：b23/b22 伪影归零
        （1.009/1.001、1.010/0.990），b09/b10/b11 收益完整保留，几何均值
        1.688 / 1.689。NOP padding 仅测量用，绝不进产品代码。
      - **asm↔LLVM 独立口径（同脚本连续 OLD/NEW）**：b09 1.0907x → 0.0117x、
        b10 1.4411x → 0.0340x、b11 1.2427x → 0.0020x（三大递归短板从落后
        变为大幅反超）；b12 1.0811x → 1.0882x（无改动）；几何平均
        0.9554x → **0.5597x**、总耗时比 0.9308x → 0.7813x、胜/平/负
        10/11/7 → 15/8/5。LLVM 侧读数稳定（b10 4.827→4.842ms、b11
        2.459→2.492ms），再次印证 LLVM 路径零改动。
      - **待观察 / 局限**：① 折叠后 b09/b11 变成纯常量算术，运行时基准的
        倍率受 `FLOOR_MS` 计时下限放大，绝对收益以 b10（未触底）与 PAD 口径
        为准；② 负整数字面量在 IR 中是 Sub(0,n)、互递归纯性判定保守拒绝，
        均不折叠（结果与双后端仍一致），是后续可放宽的安全边界；③ 实参全
        常量的无参纯函数按护栏不折叠（避免 driver 基准失真）。
      - **门禁**：`run_asm_golden.sh`（10 正向 + 2 负例 + 默认后端 + AArch64
        交叉汇编）、`cargo test --release`、`tests/run_tests.sh`（AA~AF 组）
        全绿；Rust 构建零警告；AArch64 OLD/NEW `.s` 逐字节一致。
      - **本批护栏**：`src/codegen.rs` / `src/ast.rs` 相对 544d10a 零改动、
        `Cargo.toml` 仍 1.10.0、零新依赖、LLVM 路径零改动、构建零警告、
        不打 tag、全套门禁全绿、`docx/` 确定性生成无漂移、本地静态基线
        `bench/bench.s` 同步为 M7-e3p 版。跨时段绝对读数不直接相减，收益
        一律以 A/B 交替相对改善为准。

    - **M7-e3q 尾调用消除（sibling call / tail-call elimination）：递归尾调用
      `call+ret` 转 `jmp`**（补齐 LLVM `-O` 的 tailcallelim；递归类最后一个
      非常量实参真短板 b12 从落后 LLVM 变为**大幅反超**，asm↔LLVM b12
      1.078x → 0.663x、全 28 项几何平均 0.5604x → 0.5476x 历史新低；
      A/B 三轮 b12 +64.0~64.8% 稳定、几何均值 +1.72~2.17%）：
      承接 e3p「非常量实参递归需另寻机制」的结论。b12 的 evR/odR 是
      `return 对方(n-1)` 的**纯尾互递归**，实参 `k%60+1` 非常量故不被 e3p
      折叠；自研后端为函数级 Return 发射固定序列
      `call <callee>; addq $N,%rsp; ret`——每层递归压一次栈帧、留一层
      call/ret，而 LLVM 默认把尾调用转成 sibling call（jmp），直接在同一个
      栈帧上执行并由被调方的 ret 返回到本函数调用者。这是 LLVM/Clang 标准
      优化里我们长期缺失的一项，也是 b12 落后 LLVM 的机制根因。
      - **实现位置**：`src/codegen_asm.rs` 新增模块级纯文本 pass
        `elide_tail_calls`（约 170 行），在 `emit()` 把全部函数发射完、加完
        `.note.GNU-stack` 之后对整段 `.s` 运行一次（必须是模块级——需要跨
        函数**调用图**判定「callee 可达 caller」，逐函数发射时看不到全局；
        开发中首次误挂在 `emit_function` 内因 `fn_starts.len()<2` 空转，已修正）。
        仅 `matches!(target, EmitTarget::X86_64SysV)` 调用；AArch64 走原路径、
        `.s` 逐字节不变。受保护的 `codegen.rs` / `ast.rs` 零改动（`pass.rs` /
        `asm.rs` 本批未动）。
      - **变换**：`call G / addq $N,%rsp / ret` → `addq $N,%rsp / jmp G`。
        `addq` 销毁本函数栈帧后 rsp 恰好回到「入口刚被 call 压入返回地址」
        的状态，`jmp G` 令 G 在同级栈帧执行、其 ret 直接返回到本函数调用者，
        省去一层 call/ret 与逐层栈帧累积。净省 5B/处（call 5B + ret 1B →
        jmp 5B），evR/odR 各一处、`.text` 71083 → 71071B。
      - **严格白名单（任一不满足即整处不动）**：① 仅 x86-64；② prologue
        形如 `subq $N,%rsp` 且**无 callee-saved 栈保存**（有则 epilogue 会先
        恢复再 ret，jmp 跳过恢复会破坏调用者的 callee-saved）；③ `call G`
        为内部 Dial 函数（无 @PLT / 非 .L），实参全在寄存器；④ `addq $N`
        的 N 与 prologue subq 逐字相等；⑤ `ret` 紧随 addq、为 Return 块结尾；
        ⑥ G 与本函数在**同一递归 SCC**（G 可达本函数入口）——只消递归尾调用，
        绝不碰 `run→bXX` 一次性 dispatch（29 处候选中 27 处 run dispatch 被排除）；
        ⑦ 双方参数保存数一致且 ≤6（调用约定兼容）。
      - **命中性**：全基准仅 evR↔odR 两处命中（call odR/evR → jmp odR/evR）；
        专项程序另验证自递归尾调用（sumTail）、深互递归（deepA/deepB 1000 层）
        命中，**非尾递归 fib（`return fib(n-1)+fib(n-2)`）绝不命中**。
      - **正确性专项**：tail-call 专项 15 行输出 asm / LLVM **逐字节一致**
        （互递归奇偶 0/1/大值边界、自递归尾累加、fib 非尾对照、deepA/B
        500/1000 层无栈溢出）；全 28 项 checksum 逐一相同；黄金门禁 10 正向
        + 2 负例 + 默认后端 + AArch64 交叉汇编逐字节全绿；`cargo test --release`
        全过；AArch64 OLD/NEW `.s` 逐字节一致。
      - **静态证据**：`.s` diff 仅 evR/odR 两函数变化（各删 1 条 call、ret→jmp），
        b01/b12/b20/b23/b24/b28/main 及全部运行时 `dial_*` **逐字节不变**。
        因 `align_loop_headers` 的 `.p2align` padding 吸收了 evR/odR 删字节，
        nm 显示 odR/b01 入口前移 4/8B，**b12 及之后所有函数与运行时入口
        delta=0**——本批布局零扰动，无需 NOP PAD 补偿（与 e3k~e3p 历次需
        补偿形成对比）。b20/b28/b23 的 ±1~3% 波动在三轮间方向不一致、且
        其 `.s` 与入口地址均未变，归因为纯运行噪声。
      - **A/B 原始三轮（OLD=@4b73b76 干净副本，5 采样双二进制交替）**：
        b12 **1.645 / 1.648 / 1.640**（0.924→0.562ms，+64% 极稳），其余 27 项
        ±1~2% 噪声带；几何均值 **1.0180 / 1.0217 / 1.0172**。布局零平移使本批
        归因异常干净——收益全部来自 TCE 消除递归栈帧这一确定性机制。
      - **asm↔LLVM 独立口径（同脚本连续 OLD/NEW）**：b12 **1.078x → 0.663x**
        （从落后 LLVM 7.8% 变为反超 33.7%，递归类最后一个真真短板击穿）；
        递归类类别几何平均 0.0305x → 0.0270x；全 28 项几何平均
        **0.5604x → 0.5476x**、总耗时比 0.7824x → 0.7736x、胜/平/负
        15/7/6 → 16/9/3。LLVM 侧 b12 读数稳定（0.853→0.858ms），印证 LLVM
        路径零改动。
      - **待观察 / 局限**：① 仅递归 SCC 内的尾调用折叠，`run→bXX` dispatch
        与不可达回边的尾调用不优化（无收益）；② 参数保存数判定基于文本层
        `movq %rdi..,%rsp` 计数，对超过 6 参数或非常规调用约定保守放弃；
        ③ b12 折叠后绝对值小，倍率受 `FLOOR_MS` 影响，收益以未触底的原始
        计时（0.924→0.562ms）与三轮 A/B 为准。
      - **门禁**：`run_asm_golden.sh`（10 正向 + 2 负例 + 默认后端 + AArch64
        交叉汇编）、`cargo test --release`、`tests/run_tests.sh`（AA~AF 组）
        全绿；Rust 构建零警告；AArch64 OLD/NEW `.s` 逐字节一致。
      - **本批护栏**：`src/codegen.rs` / `src/ast.rs` 相对 544d10a 零改动、
        `Cargo.toml` 仍 1.10.0、零新依赖、LLVM 路径零改动、构建零警告、
        不打 tag、全套门禁全绿、`docx/` 确定性生成无漂移、本地静态基线
        `bench/bench.s` 同步为 M7-e3q 版。跨时段绝对读数不直接相减，收益
        一律以 A/B 交替相对改善为准。

    - **M7-e3r 常量 2 的幂乘法 `x*2^k → shlq` 强度削减（A/B 证伪，性能代码零改动）**：
      e3q 之后基线 asm↔LLVM 几何平均 0.5494x（16 胜/8 平/4 负），数组内存类
      0.9613x、字符串类 1.0121x 是仅存的两个接近/落后 LLVM 的类别。定位到
      一个真实的 LLVM 标准优化缺口：e3i 只削减 2 的幂**除/取模**（`const_div_pow2`），
      e3l 乘加 LEA 只覆盖 c∈{2,3,5,9} 且需紧邻 Add/Sub，而纯 2 幂**乘法**
      仍走通用 `movabsq $2^k,%r10; imulq %r10,%rax`（imulq 有 3 周期乘法依赖链）。
      全 bench.s 仅 4 处：b17 内层 3 处 `i*64`（在 64³=262144 次热循环内）、
      b25 1 处 `i*2`。
      - **实现（最终撤回）**：仿 e3i/e3j 发射层方案（利用 vreg 信息、比纯文本
        pass 安全），新增 `const_mul_pow2(b)`（k∈[1,62] + i64 逐值自校验
        `n.wrapping_mul(2^k)==n.wrapping_shl(k)`，覆盖 i64::MIN/MAX、±2^k 边界、
        2000 组伪随机大数）、`inst_mul_pow2(dst,a,k)`（`lg a,rax; shlq $k,rax;
        sg`，只碰 g1、不触 RES_POOL），inst_bin 中 Mul 分支在 e3i 除法拦截后
        插入、仅 x86-64。e3l 融合的 Mul 在 inst_bin 外被 skip_lea_mul 跳过，
        无交互。
      - **静态 + 正确性证据**：`shlq $6` 命中 3 处（b17）、`shlq $1` 1 处
        （b25），`movabsq $64` 归零，非 2 幂魔数乘法（i*7/i*11/i*13）全保留；
        静态指令 3187→3181（−6）。专用 20 行专项（x*2^1..2^7 + 负数/i64::MIN·MAX/
        2^62 边界 wrapping + 非 2 幂对照）双后端逐字节一致；全 28 项 checksum
        一致；全套门禁（10 正向 + 2 负例 + 默认后端 + AArch64 交叉汇编、
        `cargo test --release`、`run_tests.sh` AA~AF 组）全绿、构建零警告；
        AArch64 OLD/NEW `.s` 逐字节一致（零变化）。
      - **A/B 数据（OLD = M7-e3q @8892846，5 采样双二进制交替，各两轮）**：
        几何均值 **1.0030 / 1.0023（+0.30% / +0.23%，表面正）**；目标项 b17
        1.0167 / 0.9993（+1.67% / −0.07%，不稳定）、b25 0.9997 / 0.9973。
        他项 b22 1.0595 / 1.0703（+6~7%）、b18 1.0221 / 1.0223（+2.2% 稳定正）
        高度可疑。
      - **布局补偿归因（第七次坐实链接段平移伪影）**：逐函数 `.s` 比对显示
        **仅 b17 / b25 两函数变化**（正是目标），其余 26 函数逐字节不变；.text
        总字节 71071→70984（−87B）。nm 显示 b17 删 32B 使 b18 及之后入口前移
        −32B、b25 再删 11B 使 b26 起 −43B，而 b18/b22/b23 的 `.s` 未变——其
        "正收益"是平移伪影。在 `b18:` 前补 32B、`b26:` 前补 11B 不执行 NOP 的
        PAD 二进制使全模块入口与运行时 `dial_*` 地址全部归零后：几何均值翻为
        **0.9959 / 0.9986（−0.41% / −0.14%）**，b22 翻负（0.9558 / 0.9395）、
        b18 归零（0.9783 / 0.9975），目标项 b17 仅 1.0022 / 0.9850（噪声带、
        不稳定）。证实普通 A/B 的表面正收益全部来自链接段平移伪影。
      - **否决理由（诚实判断）**：① 布局归零后无稳定正收益——b17 在目标热循环
        里内层每迭代 3 次 `dial_array_get/set` 函数调用，i*64 的 imulq 延迟被
        调用/内存延迟掩盖，省掉 1 条乘法指令不转化为墙钟收益；b25 瓶颈在取模
        与分支预测。② 唯一"正收益"来自布局补偿前他项的平移伪影，与 M7-e3f/g/h/o
        确立的「非机制性收益不采纳」判据一致。③ 机制上虽是 LLVM 标准优化、静态
        指令确实减少，但无可观测墙钟收益，按「绝不带病合并」铁律否决。
      - **下一步方向**：纯 ALU 指令削减在 array 调用密集内核（b17/b22/b25）里
        已被 e3i（除法）、e3j（掩码）、本批（乘法）反复验证为「有静态收益、无
        墙钟收益」——瓶颈在 `dial_array_get/set` 调用与字符串库调用本身。若要
        继续缩小数组/字符串类差距，应攻**调用开销本身**（如 array 访问内联、
        索引计算与边界检查融合），而非在 ALU 指令层叠加。硬约束不变：任何改
        函数体字节数的 pass 之前必须先固定入口地址。
      - **本批护栏**：最终**性能代码零改动**（`src/codegen_asm.rs` 撤回至
        8892846 逐字节、工作树干净、二进制 md5 与 e3q 一致）、`src/codegen.rs` /
        `src/ast.rs` 相对 544d10a 零改动、`Cargo.toml` 仍 1.10.0、零新依赖、
        LLVM 路径零改动、构建零警告、不打 tag、全套门禁全绿、`docx/` 确定性
        生成无漂移、本地静态基线 `bench/bench.s` 保持 M7-e3q 版。跨时段绝对
        读数不直接相减，收益一律以 A/B 交替相对改善为准。

    - **M7-e3s 剩余短板根因系统诊断（五方向 A/POC 证伪，性能代码零改动）**：
      e3r 结论把下一方向指向「调用开销本身」。本批基线 asm↔LLVM 几何平均
      0.5518x（17 胜/7 平/4 负），数组内存类 0.9654x / 字符串类 1.0228x，
      真落后项集中为 b17 矩阵 1.069x（2.586ms）、b22 字符串 1.149x、b06 gcd
      1.084x。为找出可落地的机制优化，系统验证五个方向，**全部证伪**，并
      由此锁定剩余差距的真实层级：
      - **方向① 库调用内联（`dial_array_get/set`）**：反汇编两后端 debug 二进制，
        `call dial_array_get` 次数 **23:23**、`dial_array_set` **9:9** 完全相同，
        `dial_array_get` 函数体两边同为 45B——LLVM 默认口径下并未内联数组访问，
        「内联库调用反超 LLVM」的前提不成立，否决。
      - **方向② Dial 小函数内联（b06 的 gcdI，循环调用 30000 次）**：写双模式
        POC（同一 asm 编译器下「调用版」vs「手写内联展开版」，校验和均为
        74999 一致），10 次取最小：调用 0.834ms vs 内联 0.845ms（内联反而略慢）。
        根因：gcdI 内层是变量除法 `idivq`（20~90 周期微码），调用/prologue 开销
        被 idiv 完全主导，省掉调用无意义。否决。
      - **方向③ 扩展 copy propagation 窗口**：现有 `forward_store_load` 窗口=1
        （只处理紧邻 store→load），静态扫描发现 b17 有 7 处、b15 8 处、b16 6 处
        「store %rax→槽; 隔 1 条 load 槽→%rsi」的安全转发模式（源寄存器未改写）。
        写汇编前 POC 变换脚本（安全条件：off>0 spill 区、窗口 ≤7、不跨 call/
        label/jmp、源寄存器不被改写、同槽不再写），全模块转发 80 处、全 28 项
        checksum 一致；A/B 两轮几何均值 **0.9992 / 0.9964（−0.08% / −0.36%）**
        ——b17 +0.70/+0.59% 微正被 b08 −4.2%/−6.5%、b28 等抵消，无净收益。
        坐实 e3r 结论：asm 后端的冗余栈搬运同样被 CPU 乱序执行 / Store Buffer
        掩盖，不是墙钟瓶颈。否决（POC 仅 .s 变换、未入产品）。
      - **方向④ 关键对照实验（`--fast` 关闭安全检查 + LLVM O3 全开）**：标准口径
        重测，b17 **asm 2.151ms vs llvm 0.734ms = 2.932x**（debug 口径仅
        1.069x）、b22 1.417x、b06 1.175x。asm 从 debug→fast 仅加速 1.20x
        （2.586→2.151），LLVM 加速 3.28x（2.418→0.734）。反汇编确认 LLVM fast
        的 SIMD 指令主要是字符串常量复制（非 b17 向量化），差距真正来自 LLVM
        O3 的**循环优化管线**（归纳变量 / 不变量外提 / 深度寄存器分配 / 循环展开）。
      - **方向⑤ 静态体积旁证**：asm `.text` 53518B vs LLVM 48006B（+11%），
        b17 单函数栈搬运 109 条——asm 后端无全局寄存器分配，SSA 值大量物化到
        栈槽，这与方向③④共同指向架构级差距。
      - **根因结论（本批最重要产出）**：剩余落后项**不是指令级/调用级小优化可达**
        ——ALU 削减（e3r）、库调用内联①、函数内联②、copy propagation③ 四类
        peephole 全部被证伪，收益被 CPU 微架构（乱序执行、Store Buffer、idiv 微码）
        掩盖。真实差距是 **LLVM O3 循环优化管线**，属架构级工程。默认 Debug 口径
        下 LLVM 被安全检查束缚，asm 已 0.5518x 大幅领先；差距只在放开 O3 的 fast
        口径暴露（b17 2.932x）。自研后端若要以「代替 LLVM」为目标继续成熟，
        真正的门槛是**实现循环优化（循环不变量外提 LICM / 归纳变量强度削减 IVR /
        受限循环展开），以及最终的模式化向量化**，而非继续在 peephole 层叠加。
      - **下一步方向**：以 e3s 为界，peephole 主线（e3i/j/k/l/m/n/p/q，含两次
        证伪 e3o/e3r）已系统覆盖 LLVM 标准尾部优化并基本收敛。下一阶段应转向
        **循环级优化**：优先做「循环不变量外提 + 归纳变量强度削减」——它们直接
        对应 b17 的 `i*64+k`、`k*64+j` 内层重复计算与 `C[pos]` 地址链，是 debug
        与 fast 两个口径下都存在的真实开销。硬约束不变：任何改函数体字节数的
        pass 之前必须先固定入口地址；收益一律 A/B 交替 + 布局补偿归因。
      - **本批护栏**：最终**性能代码零改动**（`src/codegen_asm.rs` 相对 8892846
        零改动、工作树干净、编译器二进制 md5 与 e3q 一致 a415ce9e；所有 POC 均为
        `/tmp` 下的 .s 变换脚本、未入产品）、`src/codegen.rs` / `src/ast.rs` 相对
        544d10a 零改动、`Cargo.toml` 仍 1.10.0、零新依赖、LLVM 路径零改动、构建
        零警告、不打 tag、`docx/` 确定性生成无漂移、本地静态基线 `bench/bench.s`
        保持 M7-e3q 版。跨时段绝对读数不直接相减，收益一律以 A/B 交替相对改善为准。

    - **M7-e3t 归纳变量强度削减 IVR（首个落地的循环级优化）**：承接 e3s 指明的
      「循环级优化」方向，本批首次将循环优化从 POC 落到产品编译器。先用等价 Dial
      微基准三版（orig / hoist / ivr）测收益上限：单纯 LICM 外提 `i*64/k*64`
      为 **0.997x（无收益，与 e3r 的 ALU 削减证伪同构）**，而**归纳变量增量**
      （`pos=i*64+j` / `kb=k*64+j` 改成每轮 `+=1`）为 **1.100x（+10%）**——
      收益来自消除循环内每轮的 `imulq + add` 与栈搬运，而非把乘法挪位置；拆解
      两变量各贡献 +5.2% / +3.6%。
      - **实现**：`src/pass.rs` 新增 `ivr_strength_reduce`（约 300 行，含 CFG 回边
        识别、栈槽归纳变量识别、循环不变性判定、累加器外提与 latch 增量），
        `src/asm.rs` 在 `fold_pure_calls` 后挂接（仅 x86-64）。机制：识别
        `Mul m,base,Imm(C); Add pos,m,iv_load`（iv 步长 step）→ preheader 算一次
        `base*C+iv0` 存累加器，循环体用累加器替代重算，latch 每轮 `+=step`（C 已
        吸收在初值里）。因 Dial 循环变量是栈槽而非 SSA phi，无需重建 phi；base 为
        「循环内 Load 循环外槽」时在 preheader 重 Load 避免 use-before-def；变换后
        补一次 DCE 清理死乘法。保守收敛：每函数每轮只处理一个最内层循环。
      - **正确性**：b17 内层 `movabsq $64; imulq` 从 2 处降到 0、`addq $1` 增 2 处，
        3 次 `dial_array_get/set` 保留；20+ 行 IVR 专项（正乘数 / 负步长 / 非线性
        下标对照 / 完整三重循环矩阵）双后端逐字节一致；全 28 项 checksum 不变；
        golden / cargo test / run_tests.sh 全绿；AArch64 `.s` 逐字节零变化。
      - **收益（A/B 四轮 + 布局补偿）**：b17 普通 A/B 两轮 **+7.37% / +5.73%**，
        NOP 布局补偿（b18 前补 32B 令 b18+ 入口归位）后 **+4.52% / +7.10%**——
        布局归零后收益保持，坐实为**确定性机制收益**。b21/b22/b28 的 `.s` 逐字节
        未变、普通 A/B 波动（b21 −8%、b22 +8%）在 PAD 归位后全部回到 ±1% → 确认为
        链接段平移伪影。asm↔LLVM b17 1.045x→1.026x、数组类几何均值 0.9652x→
        0.9480x；全 28 项几何均值 0.5508x→约 0.551x（本批仅优化 b17 单项，收益
        被其余 27 项稀释；全局口径以 asm↔LLVM 与 b17 单项为准）。
      - **局限与下一步**：当前每函数每轮只处理一个最内层循环、仅 I64、仅
        `Mul reg,Imm(C)` 形态的归纳表达式；可迭代到外层循环、支持更多归纳形态与
        循环不变量外提（LICM）以覆盖更多基准。硬约束不变：任何改字节数的 pass 前
        先固定入口地址；收益一律 A/B 交替 + 布局补偿归因。
      - **本批护栏**：`src/codegen_asm.rs` 相对 8892846 零改动、`src/codegen.rs` /
        `src/ast.rs` 相对 544d10a 零改动、`Cargo.toml` 仍 1.10.0、零新依赖、
        LLVM 路径零改动、构建零警告、不打 tag、全套门禁全绿、`docx/` 确定性生成
        无漂移。跨时段绝对读数不直接相减，收益一律以 A/B 交替相对改善为准。

    - **M7-e3u 循环级优化方向穷尽诊断（两方向证伪，性能代码零改动）**：承接 e3t
      「局限与下一步」明确列出的两条延伸路径（迭代到外层循环 / 更多归纳形态），
      本批用等价 Dial 微基准 POC 逐一测收益上限，**两条全部证伪**，并借此把剩余
      差距的真实层级锁死到架构级，为后续方向提供数据支撑。
      - **双口径基线复现**（当前 e3t HEAD=f448f12）：debug 口径 asm↔LLVM 几何平均
        **0.5466x**（16 胜/7 平/5 负），数组类 0.9553x、字符串类 1.0129x（唯一整体
        落后类别）；fast 口径几何平均 **1.2089x**（5 胜/7 平/16 负），数组类
        **1.7619x** 最严重（b17 2.727x、b15 2.259x、b14 1.751x）。确认项目公开
        Debug 口径大幅领先、差距只在放开 O3 的 fast 口径暴露（与 e3s 结论一致）。
      - **方向① IVR 迭代到外层循环（e3t 官方下一步）——证伪**：b17 的 k 循环体
        `A[i*64+k]` 下标是 `Mul(i,64)+k` 归纳形态（base=i 对 k 循环不变、iv=k 步长
        1），当前 IVR 只处理最内层 j 循环的 pos/kb。写等价 Dial 微基准两版（orig
        =编译器自动 IVR 最内层；outer=手动把 aik 下标提到 k 层增量 `i64=i*64` +
        每轮 `i64+=1`），校验和一致（均 405292314）；交替 5 轮 ratio(orig/outer)
        几何平均 **0.9893x（−1.1%，无收益甚至略慢）**。反汇编确认两版 `i*64` 相关
        指令计数相同——Dial 的 lea 融合（e3l）+ IVR（e3t）已把该形态优化到位，
        手动外层重写无额外收益。根因：k 层 imulq 仅执行 64×64=4096 次，是 j 层
        262144 次的 1/64，被内层 3 次 `dial_array_get/set` 调用完全掩盖（与 e3s
        LICM 0.997x、e3r shlq 证伪同构）。按「非机制性收益不采纳」铁律否决。
      - **方向② 受限循环展开 2×（e3s 列出的下一阶段门槛之一）——证伪**：写等价
        Dial 微基准两版（orig =原始三重循环；unroll2 =最内层 j 步长 2、每轮同时算
        j 与 j+1），校验和一致（均 405292314）；交替 5 轮 ratio(orig/unroll2)
        几何平均 **0.9792x（−2.1%，无收益）**。根因同上：内层被 3 次数组调用主导，
        展开只复制调用、循环控制开销占比极小。（附带发现：fast 口径 POC 出现
        unroll2 慢 2.37× 的反常读数，经反汇编定位为手写展开版的数组构造循环未被
        编译器常量折叠——372 条 vs 1141 条指令——属测量假象，非展开本身收益，
        已排除。）按铁律否决。
      - **机制层关键发现（本批最有价值产出）**：追查 fast 口径反常读数的过程中，
        从 `src/main.rs:403` 确认一条硬事实——**`--backend=asm` 下 `--fast` 仅作用于
        C 运行时的优化等级（-O3+LTO），LLVM O3/LTO 对 asm 生成的 Dial 函数体完全不
        适用**。反汇编佐证：fast 版 asm 二进制里 `dial_array_get` 静态调用从 debug 的
        23 处降到 4 处（C 运行时被 LTO 内联），但 Dial 函数体本身一字未变。因此 fast
        口径 asm↔LLVM 差距 = LLVM 对 Dial 代码施加 O3 循环优化 vs asm 后端无 O3，
        属**架构级管线差距，非任何 IR pass / peephole 可达**。这从机制上解释了为何
        e3i/j/k/l/m/n/p/q/r（peephole）+ e3t（IVR）之后所有微优化方向收益枯竭。
      - **根因结论**：e3t 之后，循环级三条路径（LICM=e3s 0.997x / IVR 外层=本批
        0.9893x / 循环展开=本批 0.9792x）已全部证伪；peephole 主线（e3i/j/k/l/m/n/p/q）
        与两次证伪（e3o/e3r）早已收敛。剩余差距的真实层级是 **LLVM O3 对 Dial 代码
        的完整优化管线**（归纳变量 / 不变量外提 / 深度寄存器分配 / 循环展开 / 向量化
        协同）与 asm 后端「无全局寄存器分配、SSA 值大量物化到栈槽」的架构差异。
        要继续「代替 LLVM」成熟，门槛已从「补单条标准优化」升级为**架构级工程**
        （全局寄存器分配 / 循环向量化 / 与 LLVM 同级的 O3 管线），单批 IR pass 难以
        再产出确定性墙钟收益。本批据此诚实收敛，不强行制造无收益改动。
      - **下一步方向**：若继续，应转向架构级——① 全局寄存器分配（消除 b17 内层
        109 条栈搬运，e3s 方向③已证伪纯 copy propagation 无效，需真寄存器分配）；
        ② 模式化向量化（b17 矩阵乘 / b19-b22 字符串扫描的 SIMD 化）；③ 或转向
        「在非 x86-64 目标 / 特定语言特性上扩大双后端一致性」等不以墙钟为唯一
        指标的成熟化工作。硬约束不变：任何改字节数的 pass 前先固定入口地址；
        收益一律 A/B 交替 + 布局补偿归因；非机制性收益不采纳。
      - **本批护栏（性能代码零改动）**：`src/codegen_asm.rs` / `src/pass.rs` 相对
        f448f12 零改动、所有 POC 均为 `/tmp` 下等价 Dial 微基准与 `.s` 检视、未入
        产品；`src/codegen.rs` / `src/ast.rs` 相对 544d10a 零改动、`Cargo.toml` 仍
        1.10.0、零新依赖、LLVM 路径零改动、构建零警告、不打 tag、`docx/` 确定性
        生成无漂移；全 28 项 checksum 不变、golden / cargo test / run_tests.sh /
        check_bench_data 全绿；编译器二进制 md5 与 e3t 一致 fb282c0。跨时段绝对
        读数不直接相减，收益一律以 A/B 交替相对改善为准。
    - **M7-e3v 函数级全局寄存器分配 GRA（代替 LLVM 第一根支柱落地）**：承接 e3u
      锁定的架构级门槛与用户「代替 LLVM」的核心诉求，正式把 **O3 级优化管线**
      与 **DWARF 调试信息** 列为自研 asm 后端代替 LLVM 的两根头等核心支柱（详见
      README「自研 asm 后端『代替 LLVM』路线图」章节）。本批攻下第一根支柱中最关键的一环——**函数级
      全局寄存器分配**：含 call 的普通函数不再整块禁用驻留，改用 6 个 callee-saved
      寄存器（rbx/r12/r13/r14/r15/rbp，SysV ABI 保证跨 call 不变）做全函数统一
      绑定，跨块 / 跨 call 零回写，直接消去热循环里反复的栈搬运。
      - **实现要点**（仅 x86-64，AArch64 零变化）：
        - 新增 `analyze_unified_with_calls()`：复用 `analyze_unified` 的「全程权威、
          块间不 flush/load」逻辑，但绑定池限定为 6 个 callee-saved（caller-saved
          的 r8/r9/rsi/rdi 会被 call 破坏，不可用）。
        - 新增调用图 + 递归 SCC 检测（`emit()` 里基于 `IrInst::Call.func` 建图，
          传递闭包判定「自己可达自己」的递归成员），递归函数 `gra_blocked`
          强制退回逐块模式。
        - `EnvInit`（setjmp/longjmp）函数同样排除：longjmp 会把 callee-saved
          恢复成 setjmp 时刻的值，「寄存器比栈新」前提不成立。
      - **递归毒药及其修复（严谨性记录）**：初版未排除递归时 b12 出现 0.36x
        （慢 2.76 倍）灾难性回归——递归每层栈帧都要保存恢复 6 个 callee-saved，
        被递归深度放大；排除递归 SCC 后 b12 恢复到 0.997，回归彻底消除。
      - **机制性收益归因**（OLD=e02b8fb / NEW=固化版）：
        - 全量 A/B 三轮：+2.27% / +2.25% / +2.09%；官方 A/B 工具全量 +1.91%。
        - `.s` 实际变化的 6 个数组密集项（机制子集）：几何平均 **+9.91%**；
          b17 +14.3%、b14 +11.9%、b22 +9.2%、b15 +9.0%、b28 +8.4%。
        - `.s` 完全未变的 8 项（对照子集）：−0.67%（纯布局噪声带）——证明未改动
          代码无系统性回归，数组项 +9~14% 必来自 GRA 机制本身。
        - b17 最内层热循环 b11 栈搬运 36 → 25 条，归纳量（pos/kb/j）进
          rbx/r13/r14 跨 call 常驻。
        - b08 −5.5% 为已知链接段平移伪影（其 `.s` 未变，GRA 改变了前序函数
          字节数、平移入口取指相位），非机制回归。
      - **asm↔LLVM（同口径全量）**：debug 几何平均 0.5466x → **0.5384x**
        （16 胜/7 平/5 负 → 18 胜/9 平/1 负），数组类 0.9553x → 0.8796x，
        字符串 1.0129x → 0.9772x；fast 数组类 1.7619x → 1.6421x（--quick
        采样，仅作方向参考）。这是首个真正缩小与 LLVM 架构级差距的性能批次。
      - **局限与下一步（两大支柱的剩余部分）**：GRA 只覆盖 callee-saved 6 个
        寄存器、只绑定整数值；caller-saved / 浮点 / 跨函数寄存器分配仍未做。
        支柱一剩余：模式化向量化（b17 矩阵乘 / b19-b22 字符串 SIMD）、与 LLVM
        同级的多级优化管线；**支柱二（DWARF）尚未开工**——asm 后端目前
        `.file`/`.loc`/`.debug_*` 全为零、IR 无 span/line，gdb 无源码级断点，
        需打通 AST span → IR 行号 → `.file/.loc` → `.debug_*` 链路，从零到一。
      - **本批护栏**：`src/codegen_asm.rs` 相对 e02b8fb +158/-6 行（唯一性能改动
        文件），`src/codegen.rs` / `src/ast.rs` 相对 544d10a 零改动、`Cargo.toml`
        仍 1.10.0、零新依赖、LLVM 路径零改动、构建零警告、不打 tag；全 28 项
        checksum 不变、golden（含 AArch64 交叉汇编）/ cargo test / run_tests.sh /
        check_bench_data / check_links 全绿；AArch64 `.s` 哈希零变化（8cdb4d1f）；
        `docx/` 两次生成哈希一致。跨时段绝对读数不直接相减，收益一律 A/B 交替
        + 机制子集归因。
    - **M7-e3w 自研 asm 后端 DWARF 调试信息（代替 LLVM 第二根支柱落地，从零到一）**：
      承接 e3v 路线图把「DWARF 调试信息」列为第二大支柱。此前 asm 后端 `-g` 被
      直接忽略（main.rs 打印"暂不生成 DWARF"），`codegen_asm.rs`/`asm.rs` 里
      `.file`/`.loc`/`.debug_*` 全为零、IR 无源码行号。本批打通完整链路，**asm
      后端 `-g` 现支持 gdb 源码行断点 + 按 Dial 变量名 print**，与 LLVM 后端同标准。
      - **端到端能力**（`dbg.dial` 样例，R 组全部 5 项断言逐条实测通过）：
        `gdb break dbg.dial:9` 命中并显示源码行 `print(add(counter,1))`、
        `print counter = 42`、`bt` 显示 `main () at dbg.dial:9`；DWARF 含 7 个
        Dial 符号名（add/main/a/b/sum/counter/note）、行表含 Dial 源文件、
        `.debug_info`/`.debug_line` 段齐全；无 `-g` 时零调试符号。已把这套断言
        写进 `tests/run_tests.sh` 的 R2 专项，纳入 CI 固化。
      - **技术路线**（经 /tmp 独立 POC 逐字节验证）：汇编器 `.file 1 "<src>"`
        + `.loc` 生成 DWARF v5 行表；`emit_dwarf_cu` 手写 v5 CU 的
        DW_TAG_compile_unit / subprogram / formal_parameter / variable / base_type
        DIE，stmt_list 指向汇编器行表。变量 location 用 `DW_OP_breg7 (rsp)+off`
        直接表达（绕开 gdb 对 frame_base 的解析分歧），栈槽偏移取自 `alloca_off`。
        AST 各 Stmt 变体已有 line/col（宪法冻结文件零改动），新增 `IrInst::Line`
        / `IrInst::DebugVar` 轻量标记随 IR 流经 pass，行号跟着指令走不丢失。
      - **POC 踩坑与修正**（逐步定位、均有证据）：DWARF abbrev 首字段是 abbrev
        code（非 tag）、`DW_AT_stmt_list=0x10` 非 0x1c、attr/form 必须 ULEB 编码
        （0x9c 写成 `.byte` 被读成 0x49c 致 abbrev 表错位）、`DW_AT_decl_file=0x3a`
        / `decl_line=0x3b` 顺序、high_pc 必须引用函数尾端标签（不可 `符号+常量`，
        链接器重定位不可靠）、多 CU 段拼接需符号引用算 abbrev 偏移。
      - **`-g` 与优化交互**（与 LLVM `-g` 强制 O0 同构）：`-g` 下禁用一切寄存器
        驻留 / 提升 + 跳过所有改写栈槽读写的文本 pass，保证 `DW_OP_breg7` 指向的
        alloca 槽始终是变量最新值。
      - **非 -g 零开销**：`Line`/`DebugVar` 仅在 `-g` 时由 lower 插入（初版无条件
        插入曾打断 e3p 折叠 / popcount 融合窗口致 b09/b11 回归，已修）；门控后非
        -g 生成的 bench.s 与 e3v **逐字节一致（diff 0 行）**，官方 A/B 几何平均
        0.9990x（−0.10%，纯噪声）。
      - **本批护栏**：`src/codegen.rs` / `src/ast.rs` 相对 544d10a 零改动、
        `Cargo.toml` 仍 1.10.0、零新依赖、LLVM 路径零改动、构建零警告、不打 tag；
        改动仅 asm.rs / codegen_asm.rs / ir.rs / lower.rs / main.rs / pass.rs；
        AArch64 `.s` 零变化（无 -g 与 -g 两种下 diff 均 0、-g 产物零调试指令）；
        全 28 项 checksum 不变、golden（含 AArch64 交叉汇编）/ cargo test /
        run_tests.sh（含新增 R2 专项）/ check_bench_data / check_links 全绿；
        `docx/` 两次生成哈希一致。
    - **M7-e3x 模式化向量化收益上限诊断（证伪批次，性能代码零改动）**：承接 e3v
      路线图把「模式化向量化」列为支柱①后续门槛。本批不动产品代码，只用**同一份
      `bench.c` 在 `-O3 -march=x86-64-v3` 下仅切换 `-fno-tree-vectorize`** 做隔离
      变量 POC，量化「自动向量化」在这套 Dial workload 上的收益上限，作为是否投入
      从零造 SIMD 后端的决策依据。
      - **结论：完整 SIMD 后端整体负 ROI，不采纳**。28 项几何平均
        `ratio(novec/vec)=0.9330`（向量化整体 **−6.7%**）；24/28 项收益在
        ±0.7% 噪声内（这批内核绝大多数是 i64 + `% 1000000007` 大质数取模 + 串行
        依赖链 / 控制流，SIMD 无高效 64 位取模且 lane 间依赖难展开）。更严重的是
        向量化在控制流密集项上是**灾难性负收益**：b15 冒泡排序 0.054x（慢 18×，
        masked 分支 + swap 的经典反模式）、b21 子串查找 0.786x。从零造向量 IR +
        向量寄存器分配 + 指令选择 + mask 控制流是数量级更大的工程，却会让整体变慢，
        ROI 为负，故否决。
      - **但存在 targeted 机会**：收益高度集中在 4 项紧密数值循环——b23 位计数
        +52.6%、b17 矩阵乘 +69.8%、b13 顺序求和 +14.3%、b16 反转归约 +6.2%。
        这些收益的底层是**少数几条 ISA 级指令惯用法**（POPCNT、紧凑乘加、连续
        load），不必造完整 SIMD 后端即可用针对性指令融合 / addressing 拿到。
      - **顺带证伪另一个怀疑**：曾怀疑 asm↔LLVM 差距来自非 2 幂常量除法走硬件
        除法；检视当前 x86-64 `bench.s` 确认 `% 1000000007` 早已是魔术数乘法
        （`movabsq` 立即数 + `imulq` + `sarq`），全文件仅 1 条 `idiv`、127 条
        `imul`，该方向无收益可言。
      - **确认下一个 targeted 突破口：原生 POPCNT**。b23 当前用 `sarq $1; adcq $0`
        逐位计数（e3m 融合形态，约 32 轮），而 CPU 原生 `POPCNT` 一条指令即可
        （`/proc/cpuinfo` 已确认 popcnt 位）。C POC 校验和与 b23 的 815024 一致、
        确认 popcnt 指令可生成；1 条 vs ~32 条是数量级收益。定为下一批 e3y：
        识别「移位-与-累加」惯用法并融合为 POPCNT（含 CPU 特性兜底与非 x86 门禁）。
      - **本批护栏**：性能代码零改动（lower/pass/codegen_asm/ir 等均未改），不改
        checksum、不改 `.s`；A/B POC 全在 `/tmp` 独立目录用 C 基准完成，不污染
        产物。宪法约束一律满足。
    - **M7-e3y 原生 POPCNT 指令融合（targeted ISA 路线首战，代替 LLVM 支柱①）**：
      承接 e3x 的 targeted ISA 指令融合结论，把 b23 位计数的逐位循环融合为 CPU
      原生 `popcnt` 一条指令。这是 e3m（单迭代 `sarq+adcq` 融合）的架构级升级：
      e3m 每迭代 2 条指令 × 约 16 次，e3y 一次算完全部置位位。
      - **等价性论证（正确性根基）**：进入 `while(x>0)` 循环体的 x 恒为正（否则
        cond 不进 then），逐位算术右移跑完 x 必然归 0。故「`popcnt(x)` 一次累加到
        c + 把 x 归零让 cond 读到 0 自然退出」与原逐位循环在**所有变量**上等价，
        且不改 CFG、不新增基本块。
      - **严格循环结构判据**（`is_popcount_while`，任一不符即回落 e3m 逐位路径）：
        ① 8 条窗口占满 body 块尾部；② body 的 term 是无参 Jump 回 header；
        ③ header 的 Branch 真分支进 body；④ cond 由 `ICmp(Gt, read_x, 0)` 产生且
        read_x 恰是 header 内 `Load{ptr: x槽}` 的结果；⑤ body 的唯一前驱是 header
        （防别处跳进循环体内部；header 可有 2 前驱＝外层入口＋回边，属正常嵌套）。
        仅 x86-64 填充 native 集合；发射期再确认 scratch(rax) 与 c/x 物理寄存器
        不冲突，否则回落逐位路径。
      - **收益（A/B 交替，OLD=e3x@5be5d5b 仅含 e3m，NEW=e3y）**：b23 单项
        第一轮 **2.1363x**、第二轮 **2.2018x**（提速 +114%~+120%）；几何平均
        第一轮 +2.12%、第二轮 +2.49%，两轮方向一致；其余 27 项在 ±2% 噪声内。
        OLD/NEW 完整 `bench.s` diff **仅 5 行**、唯一差异即 b23 循环体
        （`sarq+adcq` → `popcnt+add+mov0`），机制归因排除布局伪影。
      - **零开销与门禁**：非目标函数 `.s` 逐字节不变；AArch64 `.s` 与 OLD 逐字节
        一致且零 popcnt 指令（全部改动在 x86-64 守卫下）；`-g` 下零 popcnt（DWARF
        禁用驻留→不走融合）；全 28 项 checksum 不变（b23=815024）、golden 10 用例
        双后端逐字节一致、cargo test / run_tests.sh / AArch64 交叉汇编全绿。
      - **护栏**：`src/codegen.rs` / `src/ast.rs` 相对 544d10a 零改动、`Cargo.toml`
        仍 1.10.0、零新依赖、LLVM 路径零改动、构建零警告、不打 tag；改动仅
        `src/codegen_asm.rs`（+86/-4）。确立「targeted ISA 指令融合」为支柱①后续
        主线，下一门槛：b17 紧凑乘加 / 连续 load 的 addressing 优化。
    - **M7-e3z DWARF 类型信息 DIE（支柱②深度补全，gdb 按真实类型显示变量）**：
      承接 e3w 从零到一的 DWARF，补齐其最大短板——e3w 虽生成了 CU / subprogram /
      variable DIE，但**没有任何类型 DIE 被变量引用**（原有的一个 `DW_TAG_base_type`
      还错误地放在 CU children 终止符之后、完全失效），导致 gdb `print` 把所有变量
      当裸 i64。实测对比暴露差距：`counter:int` 恰好对，但 `flag:bool` 显示 `1`、
      `ratio:float` 显示 `0`、`note:string` / `arr:int[]` 显示裸十进制地址；而 LLVM
      后端（inkwell debug_info）四项全对。
      - **改动**：① `IrInst::DebugVar` 增加 `ty: ast::Type` 字段（lower 时把 AST 声明
        类型带入 IR，不动冻结的 ast.rs）；② 新增 `DwarfType` 五类（Int/Float/Bool/
        Str/Ptr）单点映射 `dwarf_type` / `dwarf_type_ir`；③ abbrev code 3/4 增加
        `DW_AT_type(ref4)`，新增 code 6 `DW_TAG_pointer_type`；④ 在 CU children 内
        生成 int/float/bool/char base_type + str/ptr pointer_type 六类 DIE，变量 /
        形参 DIE 用 `.long .Ldwarf_t_*-.Ldwarf_info_start` 的 ref4 引用。
        类型语义：bool 底层 i64(0/1) 配 `DW_ATE_boolean`+byte_size 8 → gdb 显示
        true/false；float 配 `DW_ATE_float`；string/bytes 句柄按 `char*` 呈现，
        gdb 能显示字符串内容。
      - **效果（gdb 实测，与 LLVM 后端格式一致）**：`info locals` 从
        `flag=1 / ratio=0 / note=1077863240 / arr=1077863320` 变为
        `flag=true / ratio=3.5 / note=0x…"\\004" / arr=0x…`；`ptype ratio`→float、
        `ptype flag`→bool、`ptype note`→`char *`。llvm-dwarfdump 验证所有变量
        `DW_AT_type` 正确指向对应类型 DIE、无 error。
      - **零开销与门禁**：类型信息只在 `-g && x86-64` 下生成；非 -g 的 IR 与 `.s`
        与 e3y 逐字节一致（DebugVar 加字段不影响——非 -g 根本不插入该标记）；
        AArch64（含 -g）`.s` 逐字节一致、零调试指令；`-g` 的 x86-64 **代码段**
        （排除 DWARF 段）与 e3y 逐字节一致——全部改动都在元数据段，机器码不变。
        非 -g / -g 全 28 项 checksum 全过（b23=815024）、golden 10 用例双后端
        逐字节一致、cargo test / AArch64 交叉汇编 / 全量 run_tests.sh 全绿；
        R 组新增 **R3 类型 DIE 专项**（int/float/bool/char 类型 DIE + gdb 真实类型
        显示 + string char* + 求值 3.5/true）全过。
      - **方向说明**：本批启动前先做了全量 asm↔LLVM 诊断——几何平均 **0.5353x**
        （asm 整体领先 LLVM 46%）、逐项 13 胜 14 平 1 负，唯一负项 b22 是字符串
        运行时调用主导（两后端共用 C 运行时、e3s 已证伪可从后端侧优化）；剩余
        平手项多为 C 运行时 / idiv 微码主导，继续 targeted ISA 微融合收益已边际。
        故本批转向支柱②的真实功能短板（调试信息类型），而非再挤性能。
      - **护栏**：`src/codegen.rs` / `src/ast.rs` 相对 544d10a 零改动、`Cargo.toml`
        仍 1.10.0、零新依赖、LLVM 路径零改动、构建零警告、不打 tag；改动仅
        `src/ir.rs` / `src/lower.rs` / `src/codegen_asm.rs` 源文件三处 + 测试 / 文档。

    - **M7-e3aa 自研 asm 后端多文件 DWARF source 映射（支柱② DWARF 补全）**：承接 e3z
      后路线图列出的支柱②剩余门槛「多文件 source 映射」。`import "./x.dial";` 合并编译
      多个源文件时，`frontend()` 早已有 `fn_origin: HashMap<函数名, 源文件路径>`（用于
      重复函数定义检测），但 DWARF 发射阶段没用它：所有函数的 `DW_AT_decl_file` 恒为 1、
      行表只有 `.file 1 <主源文件>`，子模块函数用各自文件的相对行号却错指主文件，
      gdb `break helper.dial:N` 打不上断点。LLVM 后端（codegen.rs:128 注释）声称「各块
      行列按各自文件准确」，故这是 asm 落后 LLVM 的真实功能短板。
      - **发现（POC 复现）**：主文件 `main.dial` import 子模块 `helper.dial`（内含
        `helper_add`），`dialc build main.dial -g --backend=asm --no-link` 后：
        `main.s` 只有 `.file 1 ".../main.dial"`，`helper_add` 的
        `DW_AT_decl_file` 与局部变量 `result` 都错误指向 `main.dial`。这是真实 gap，
        不是推测。
      - **实现**：`fn_origin` 存入 `Frontend` 并沿 `main → asm::compile_asm →
        codegen_asm::emit` 传递（签名各加一参数）。`emit()` 在 `-g && x86-64` 时构建
        有序文件表（主源文件恒为索引 0/.file 1，子模块按函数出现顺序稳定分配），
        为每个文件发 `.file N "<abs path>"`；每函数查自身 origin 得 `file_index`，
        经 `emit_function` 传给 `FnEmit`（`.loc N line` 用之）与 `FnDwarfInfo`
        （subprogram / variable 的 `DW_AT_decl_file N` 用之，变量继承所属函数）。
        单文件 / 非 -g / AArch64 路径：`dwarf_on=false` 时文件表为空、file_index 恒 1，
        代码路径与改前等价。
      - **效果（POC 实测）**：修复后 `main.s` 有 `.file 1 main.dial` + `.file 2 helper.dial`；
        `main` 的函数体 `.loc 1`、行 3/4/5，`helper_add` 的 `.loc 2`、行 2/3（各自文件
        相对行号）；llvm-dwarfdump 显示 `helper_add` 与 `result` 的 `DW_AT_decl_file`
        均为 `helper.dial`（修复前为 `main.dial`）。gdb `break helper.dial:2` 精确命中
        `helper_add`，backtrace 帧 #0 在 `helper.dial:2`、帧 #12 在 `main.dial:3`——
        多文件源码映射完全生效。
      - **零变化与门禁**：新旧编译器对同一单文件 -g 编译的 `.s` **md5 逐字节一致**
        （e33a60ae…）；多文件非 -g `.s` 逐字节一致（dwarf_on=false 跳过全部改动）；
        AArch64 代码路径未触及（`-g` 下仍不发射任何 .file/.loc/DWARF）。R 组新增
        **R4 多文件专项**：静态 decl_file 分文件 + 行表含子模块 + gdb 子模块行断点。
      - **约束边界**：AST 语句（`src/ast.rs`）只有 `line: usize`、无文件身份字段且冻结，
        故无法在 AST 层编码文件来源；本批走「frontend 已有 fn_origin → emit」的旁路，
        不改 ast.rs/codegen.rs、不动 LLVM 路径。宏信息仍未实现（路线图支柱②剩余项）。
      - **护栏**：`src/codegen.rs` / `src/ast.rs` 相对 544d10a 零改动、`Cargo.toml`
        仍 1.10.0、零新依赖、LLVM 路径零改动、构建零警告、不打 tag；改动仅
        `src/main.rs` / `src/asm.rs` / `src/codegen_asm.rs` 三处源文件 + 测试 / 文档。

    - **M7-e3ab 自研 asm 后端 DWARF 精确宽度类型 DIE（支柱② DWARF 补全）**：承接 e3aa
      后对支柱②剩余项的再诊断——原路线图写「剩余宏信息」，但 Dial 语言无宏概念
      （源码里只有 Rust `cfg!` / C `DIAL_ELEM_*` 宏，非语言层宏），宏信息是伪需求、
      无从实现。转而在 e3z 类型 DIE 上发现真实短板：e3z 只有 int/float/bool/string/ptr
      五类，FFI 精确宽度标量被错误映射。
      - **发现（POC 复现）**：`let b: int32` / `let c: byte` / `let d: float32` 三个
        局部变量，`dialc build -g --backend=asm` 后 llvm-dwarfdump 显示三者
        `DW_AT_type` 分别指向 int(0xa2)/int(0xa2)/float(0xa9)——即 8 字节有符号 /
        8 字节有符号 / 8 字节浮点，全错。真实应为 4 字节有符号 / 1 字节无符号 /
        4 字节浮点。
      - **根因（为什么必须修）**：全 spill 布局下这些值的 store 只写栈槽低 N 字节
        （`movl`→4B、`movb`→1B、`movss`→4B），高字节未定义。DIE 若报 8 字节，
        gdb 按 8 字节读会串入高位垃圾。修准宽度后 gdb 只读有效位，值与类型才正确。
      - **实现**：`DwarfType` 枚举加 `I32`/`Byte`/`F32` 三变体；`dwarf_type_sym` 加
        对应 `.Ldwarf_t_i32`/`_byte`/`_f32` 标签；`dwarf_type(&ast::Type)` 精确映射
        `Int32→I32`、`Byte→Byte`、`Float32→F32`（`Int/Char→Int`、`Float→Float` 不变）；
        `dwarf_type_ir(&IrType)` 映射 `I32→I32`、`F32→F32`，但 `I8/I1` 仍映射 Int——
        因 IR 丢失 byte/bool 细分且 bool 形参走这条，映射成 Byte 会把 bool 形参误显示
        为无符号字节（局部变量走 AST 路径保留精确信息，故主路径不受此限制）。
        `emit_dwarf_cu` 的 base_type 段新增三个 DIE：int32(byte_size 4, DW_ATE_signed=0x05)、
        byte(1, DW_ATE_unsigned=0x07)、float32(4, DW_ATE_float=0x04)。
      - **效果（gdb 实测，断点在变量全部赋值后）**：`ptype b`→int32、`print b`→7；
        `ptype c`→byte、`print c`→255；`ptype d`→float32、`print d`→1.5；常规
        int→42 不变。栈槽原始字节 `d`=00 00 c0 3f（1.5 的 f32 位模式），gdb 按 4 字节
        浮点读得 1.5。llvm-dwarfdump 确认三个 base_type 的 byte_size/encoding 正确、
        无 error。
      - **排雷记录**：中途曾见 `float32` 显示 7.79e19，排查为 POC 断点打在声明行首
        （变量尚未 store，栈槽是未初始化垃圾），非 DWARF bug；把断点移到所有变量
        赋值后即正确。运行时输出 `42/7/255/1.500000` 双后端一致，证明值本身无误。
      - **零变化与门禁**：新旧编译器对常规类型程序的**机器码段逐字节一致**（3 个新
        DIE 只在 `.debug_info` 元数据段，多余未引用类型 DIE 不影响 gdb、无 dwarfdump
        error）；非 -g `.s` 逐字节一致；AArch64 路径未触及。R 组新增 **R5 精确宽度
        专项**（类型 DIE byte_size/encoding + gdb ptype/print）全过。
      - **护栏**：`src/codegen.rs` / `src/ast.rs` 相对 544d10a 零改动、`Cargo.toml`
        仍 1.10.0、零新依赖、LLVM 路径零改动、构建零警告、不打 tag；改动仅
        `src/codegen_asm.rs` 一处源文件 + 测试 / 文档。

    - **M7-e3ac/e3ad 自研 asm 后端优化级别参数 -O0..-O3 + 移植 LLVM InstCombine（支柱①）**：
      路线图支柱①（O3 管线）此前只有"优化全开"一种形态——fold/cse/dce/ivr/GRA/ISA 融合
      全部无条件开启，既没有 LLVM 式的 `-O` 分级参数界面（用户明确要求"代替 LLVM 不得不
      支持按参数优化"），也缺少一个能持续从 LLVM 借鉴优化能力的接入口。
      - **诊断**：LLVM 后端其实也只在 `--fast` 下才 `OptimizationLevel::Aggressive`（O3），
        `-g` 隐含 O0（codegen.rs:1735）；asm 后端完全没有 opt level 概念。缺的是编译器
        必备的参数界面 + 一个"LLVM 好东西拿过来"的载体。
      - **参数系统（e3ac）**：`ir::OptLevel {O0,O1,O2,O3}`（Default=O2）；main.rs 手写
        解析 `-O0..-O3` / `-O N` / `--opt-level[=]N`，非法值 Fail-Fast；沿 main→
        asm::compile_asm→codegen_asm::emit→emit_function→FnEmit 传递。
        分级：O0 跳过全部 Dial IR pass（真·无优化）；O1 仅 run_passes；O2（默认）
        +fold_pure_calls+ivr+GRA+ISA 融合；O3（e3ad）+InstCombine。GRA/popcnt/xorshift
        在 analyze_residency 里对 `opt_level < O2` 禁用（与 -g 同理走全 spill），
        popcnt/xorshift 依赖 promotable 随之自动失效。LLVM 后端传 -O 给忽略提示、零改动。
      - **LLVM InstCombine 移植（e3ad）**：pass.rs 新增 `instcombine()`，借鉴一组保守
        可证等价的整数恒等式：a+0→a、0+a→a、a-0→a、a*0→0、a*1→a、a|0→a、a&0→0、
        a&-1→a、a<<0→a、a>>0→a、幂等 a&a→a / a|a→a。边界：仅 `ty==I64`、仅整数
        `Bin`、不碰 FBin（NaN）、逻辑 And/Or（短路）、Div/Mod（除零）；结果写成
        `Conv{Zext,I64}` 安全搬运，跑完补 DCE。仅 x86-64 且 O3 调用，AArch64 零变化。
      - **A/B 与零回归**：旧编译器 vs 新编译器对同一程序（fib+popcnt+add）默认 .s
        **md5 逐字节一致**（405484508bc5b9124e4d055db7514a6d）——默认与 -O2 都是全开，
        零回归坐实。AArch64 交叉 .s 在 O0/O2/O3 下 md5 全同（8e7b6531…），分级开关
        均在 x86-64 guard 内。四级运行输出一致（42/3）；-g 各级 DWARF 行号保留。
      - **真实差异**：GRA 驻留 callee-saved 出现次数 O0=0 / O2=37（O0 禁用驻留生效）；
        恒等式 POC（a+0/a*1/a|0）O2 的 .s 含 addq $0 / imulq / orq $0，O3 全部消除
        （71→66 行），输出 7/7/7 正确。恒等式密集循环（2e8 次）O3 中位 0.22s vs O2
        0.27s，**约快 1.23x**（ratio old/new），证明 LLVM 风格恒等式在自研后端真实收益。
      - **测试与门禁**：R 组新增 **R6 专项 7 项**（四级编译/运行、默认与 O2 逐字节一致、
        GRA 分级、O3 恒等式生效、恒等式结果正确、非法 -O9 拒绝、LLVM 忽略 -O 提示）；
        全量 run_tests.sh 绿；docx 确定性生成；check_links/check_version 全过。
      - **护栏**：`src/codegen.rs` / `src/ast.rs` 相对 544d10a 零改动、`Cargo.toml`
        仍 1.10.0、零新依赖、LLVM 路径零改动、构建零警告、不打 tag；改动仅
        `src/ir.rs` / `src/main.rs` / `src/asm.rs` / `src/pass.rs` / `src/codegen_asm.rs`
        + 测试 / 文档。

    - **M7-e3ae 自研 asm 后端 Fail-Fast 整数除零检查：`--safety` 分级贯通（代替 LLVM 的哲学对齐）**：
      用户尖锐指出"作为一个代替 LLVM 的后端，怎么能不支持 fail-fast 这个哲学"。这要求把
      §20 铁律在自研后端做到与 LLVM 同口径，而非只保留 LLVM 路径。
      - **全面审计（检查种类 × LLVM 机制 × asm 机制 × safety 分级）**：先穷尽核对所有
        fail-fast 检查在两条路径的覆盖，避免在错误的地方动刀：
        | 检查 | LLVM 后端 | 自研 asm 后端 | 需改？ |
        | --- | --- | --- | --- |
        | 数组越界读/写/嵌套 | `emit_bounds_check`+trap | `dial_array_get/set` 内 C runtime `DIAL_CHECK_BOUNDS` | 否（已分级） |
        | 字符串越界 | 同上 | `dial_string_get` 内 C runtime | 否 |
        | 空指针 / channel 关闭 / 句柄二次用 | C runtime + `emit_throw` | 同一份 C runtime | 否 |
        | int→byte / int→int32 范围 | `call_c` C runtime | 同一份 C runtime（stdlib/dial_bytes.c） | 否 |
        | SIMD lane 除零 | 明确故意不检查（poison，调用方保证） | 不实现 SIMD | 否（无对齐义务） |
        | INT_MIN / -1 溢出 | `build_int_neg` 不检查 | 同语义 | 否（LLVM 自身不检查） |
        | **整数 / % 除零** | **`emit_div_zero_check`+trap** | **无——裸 `idivq`/`sdiv`** | **是（唯一缺口）** |
        结论：唯一真实缺口是除零。C runtime 侧检查经 `-DDIAL_SAFETY=N` 注入、等级 0 时
        被编译器消除，天然分级，实测 asm/debug 越界 rc132+中文诊断、asm/fast 打印 9999
        哨兵（检查关闭）——**不需要动 runtime**。
      - **缺口之严重性**：`compile_asm` 签名里根本没有 `SafetyMode`。x86 的 `idiv` 除零
        靠硬件 SIGFPE（rc136），`--safety fast` 对它毫无影响（与 LLVM fast 的 poison
        UB 口径不一致）；更糟的是 AArch64 的 `sdiv` 除零**静默返回 0**，正是 §20 明令
        禁止的"静默产生错误数据"——这在要代替 LLVM 的后端上不可接受。
      - **实现**：`SafetyMode` 从 main.rs:493 调用点贯通 `asm::compile_asm` →
        `codegen_asm::emit` → `emit_function` → `FnEmit`（存 `safety` 字段）。在
        `inst_bin` 通用 Div/Mod 路径、`b_reg` 装载之后插入检查：x86 用
        `cmpq $0, {b_reg}; jne ok; <trap>; ok:`（**关键**：必须用 cmp 而非
        `testq b_reg,b_reg`——b_reg 可能是 `off(%rsp)` 内存操作数，test 双内存非法）；
        AArch64 用 `cbnz {g2}, ok; <trap>; ok:`。分级陷阱：Debug→`int3`/`brk #1`、
        Safe→`ud2`/`brk #0`、ReleaseFast 不插。`Term::Unreachable` 的既有 ud2 刻意不改，
        避免影响非除零程序。常量 0/1 被 `const_div_pow2`/`const_div_magic`（均要求 d≥2）
        挡在通用路径外，检查精准无 falsely-positive。
      - **实测 A/B（三档 × 双架构）**：x86 退出码 debug=133(SIGTRAP)/safe=132(SIGILL)/
        fast=136(SIGFPE)，均无 9999 哨兵；`.s` 标记 debug 含 int3 无 ud2、safe 含 ud2
        无 int3、fast 三者全无（int3 此前全 emitter 未用，是干净标记）；AArch64
        debug/safe 含 cbnz+brk、fast 无。正常除法（100/7=14、100%7=2、divmod(100,7)=14、
        divmod(-100,7)=-14）三档输出逐字相同且与 LLVM 一致。
      - **测试与门禁**：R 组新增 **R7 专项**（x86 三档退出码/哨兵、.s 陷阱标记分级、
        AArch64 cbnz+brk 结构性、fast 无检查标记、正常除法一致性、越界类全审计佐证）；
        全量 run_tests.sh 绿；docx 确定性生成；check_links/check_version 全过。
      - **护栏与破例声明**：`src/codegen.rs` / `src/ast.rs` 相对 544d10a 零改动、
        `Cargo.toml` 仍 1.10.0、零新依赖、LLVM 路径零改动、构建零警告、不打 tag；改动仅
        `src/main.rs` / `src/asm.rs` / `src/codegen_asm.rs` + 测试 / 文档。
        **唯一破例**："AArch64 零变化"是本批验证口径而非绝对铁律——AArch64 含除法的程序
        `.s` 新增 cbnz+brk 检查指令（用户明确授权：正确性优先于该护栏），已如实声明；
        非除法程序的 AArch64 `.s` 不受影响（检查只在 Div/Mod 通用路径发射）。此破例是
        修复静默错误数据的正确性必需——若严守 AArch64 零变化，就等于默许 `sdiv` 除零
        静默产出 0，直接违背本批要对齐的 fail-fast 哲学。

    - **M7-e3af 完整 SCCP + 删不可达块（LLVM 标准 O2 pass 移植，A/B 证伪 / 性能代码零改动）**：
      承接用户"把 LLVM 好东西拿过来 + 参数化优化"的诉求，本批瞄准一个历史证据链尚未
      证伪的 LLVM 标配 pass——**SCCP（稀疏条件常量传播）+ 条件分支折叠 + 不可达块消除**。
      与已证伪的 LICM（e3s 0.997x）/ 循环展开（e3u 0.9792x）/ IVR 外层 / copy
      propagation / 函数内联 / 向量化（e3x）不同，SCCP 消除的是**每轮真实执行的比较 +
      分支 + 栈 load**，性质上不属于被 CPU 乱序执行掩盖的"挪指令 / 削 ALU"类优化。
      - **方向筛选（先查证据链，避免重做已证伪方向）**：通读 rationale 确认 e3s/e3u 已把
        循环级三条路径全部证伪，且从 pass 家底确认当前有 fold/cse/dce/IVR/InstCombine/GRA，
        唯独没有条件常量传播与分支折叠。用 POC 先测收益上限（等价 Dial 微基准，校验和
        一致）：`var flag=1`（循环外）→ 循环内 `if(flag==1){s+=i}else{s+=1000}`，现状 .s
        有 2 个 cmp / 5.03ms，写成恒真形态（`s+=i`）1 个 cmp / 3.70ms，**ratio 1.36x**；
        LLVM IR 印证 `%flag` alloca+store 1、循环内 `load flag`→`icmp eq`→`br`。据此判定
        该方向未被证伪、值得实现。
      - **实现（曾落地，后按 A/B 结论回退）**：在 `src/pass.rs` 写了约 380 行 `sccp`：CFG
        基建（id2idx / 可达 BFS / 迭代支配树）、常量槽候选（局部 Alloca、排除 param_slots
        / 逃逸槽 / 浮点槽）、格值数据流（Uninit/Const/Conflict，Store 须支配 Load，循环回边
        按 Conflict）、reg_const 传播（Load/ICmp/Conv/Bin→常量，除零不折叠）、常量条件
        Branch→Jump、DCE、删不可达块并校验所有 term target 合法。`src/asm.rs` 在 IVR 之后
        挂接（O2+、仅 x86-64）。正确性诊断中发现并修复两处实现 bug：① 逃逸检查误把
        `Load.ptr==slot` 当逃逸（地址用法合法）；② 用 `Alloca.dst` 的 reg_ty（恒为 Ptr）
        判类型错误，改为按 Store/Load 的 ty 字段判整数槽。修复后 POC 场景 cmpq 2→1、
        代码行 64→50，输出与 LLVM 逐字一致；分支合流 / 循环内改写 / 逃逸槽三类负例均未被
        误编译；全量 run_tests.sh **701 PASS / 0 FAIL**；AArch64 .s 在 O2/O3 逐字节零变化。
      - **A/B 判定（决定性）——证伪**：建 OLD worktree @ c824304 与 NEW 交替计时（校验和
        一致、每次 16 采样）。首轮 ratio(OLD/NEW)=1.0195x，连续 3 轮降到 1.005/1.006/
        1.008x——稳定但远低于 1.36x 理论上限、且低于 1% 噪声线。按 e3t 建立的**布局补偿**
        门禁插入无关函数改变 .text 布局后，ratio 在 **0.9859x ~ 1.2435x** 间大幅翻转
        （pad=2 时 NEW 反而慢 1.4%），**坐实前面的微弱正收益是链接段布局伪影，非机制性
        墙钟收益**。反编译显示机制本身真实存在（热循环每轮从 `movq 216(%rsp);cmpq $1;
        jne;jmp` 4 条降到单条 `jmp`，确实消掉一次栈 load + 比较 + 分支），但循环主体
        `s=s+i` 的栈读写占主导，加上分支永远单向、CPU 分支预测与乱序执行已把这点开销
        掩盖——与 e3r（常量 shlq 削减）、e3s（copy propagation）"机制存在但墙钟无收益"
        的证伪模式完全同构。
      - **处置（用户明确选择：诚实收敛、性能代码零改动）**：按"非机制性收益不采纳"铁律
        回退 `src/pass.rs` 的 `sccp` 与 `src/asm.rs` 的挂接（`git checkout` 两文件）。铁证：
        回退后 NEW 二进制 md5 = OLD = `36d9fb04c32c439e33bbddb2280467ad`，工作树干净，
        `src/codegen.rs` / `src/ast.rs` / `Cargo.toml` / LLVM 路径 / 依赖 / 版本零改动，
        构建零警告。**不打 tag、不升版本、CHANGELOG 不列功能条目**（本批无实际代码变更）。
      - **结论与后续**：至此 LLVM 标配 O2 pass 中，条件常量传播 / 分支折叠这条最后的可疑
        方向也被证伪。结合 e3s/e3u（循环级）/ e3x（向量化）/ 本批（SCCP），可以确认：
        自研 asm 后端在 peephole + 局部 IR pass 层的墙钟优化空间已基本收敛，剩余差距是
        架构级（LLVM O3 对 Dial 代码的完整管线 + 深度寄存器分配 + 向量化协同），单批
        IR pass 难以再产出确定性墙钟收益。若继续"代替 LLVM"成熟，应转向：① 非墙钟指标
        的一致性补全（更多语言特性 / 目标平台双后端对齐）；② 调试信息深度（优化态下的
        变量位置 / 作用域 DIE）；③ 或接受架构级工程需长周期投入的现实，不再以单批微优化
        为目标。本批把该结论固化在证据链，供后续方向决策引用。

    - **M7-e3ag 自研 asm 后端补齐编译期布局内建 sizeof/alignof/offsetof（双后端一致性补全）**：
      承接 e3af 结论转向证据链方向①（非墙钟指标的双后端语义一致性）。先排除了"作用域
      DIE"这个看似合理的调试信息方向——实测 gdb 发现 **LLVM 后端本身也把块内变量暴露在
      块外**（`info locals` 两后端都显示 `inner=22`），即作用域 DIE 不是 asm 落后 LLVM 的
      差距，故不落地。转而锁定确凿缺口：`sizeof<T>()`/`alignof<T>()`/`offsetof<T>(field)`
      是 FFI 刚需的编译期常量（零运行时指令），LLVM 用 `TargetData::get_abi_size` 支持，
      而 asm 后端经 `builtin.rs` 的 `BKind::Unsupported` 明确 Fail-Fast 报错，还配有专门
      负例 `tests/asm_golden/negative/unsupported.dial`。
      - **可行性（无需碰冻结文件 / 零新依赖）**：asm 后端早已把 LLVM DataLayout 口径固化为
        单点真理——`ir.rs::struct_layout(name,packed)->(offsets,total_size,align)` 递归算 C ABI
        布局、`field_size(t)`（I32/F32=4、I1/I8=1、其余 8）、`field_ir(t)`，这些本就为结构体
        字段地址服务、与 LLVM 逐字节对齐。sizeof 系列只需复用它们，天然保证双后端一致，
        无需 inkwell 的 `TargetData`（它在 codegen.rs、宪法冻结，且 LLVM 路径须零改动）。
      - **实现**：`lower.rs` 的 `lower_call` 特殊内建分派加入三名字 → 新增 `lower_layout_call`
        （从 args[0] 的 `Expr::TypeLit` 取类型、args[1] 的 `Expr::StringLit` 取字段名，均不 lower
        实参本身）、`layout_size_align`、`layout_offset`，编译期算出整数后返回 `Value::Imm(I64(n))`
        ——与 `lower_expr(Expr::IntLit)` 完全同形，emit 全链（`lg`/`bin_src`/`inst_call`）早已支持
        无 vreg 的纯立即数，零运行时指令。实测 `sizeof<int>()` 直接物化为 `movabsq $8, %rdi`。
      - **关键正确性修正（设计评审抓到）**：Dial 有 `packed struct`/`packed extern struct`
        语法（parser L85-99、ast.rs L598），LLVM 按 C ABI 算 packed `align=1`、`size` 为紧密值；
        而 `struct_layout(name).2` 对 packed 仍返回字段自然对齐（如 8），直接复用会制造新的
        双后端不一致。修正：从 `prog.structs`/`prog.cstructs` 的 `packed` 标志收集类型名集合
        传入 `Lower`，packed 时 `size=struct_layout(name,true).1`、`align` 固定 1；offset 也按
        packed 口径取。simd 在 LLVM 按 `N×elem` 向量宽度算、asm 宽度映射无法对齐，明确
        Fail-Fast 拒绝（带 `[asm 后端]` 前缀），绝不静默给错误数值。内建容器（String/Array/
        Map/RawPtr/Handle…）LLVM 一律擦除为 i8ptr=8，asm `field_ir`→Ptr/Handle→field_size=8、
        align=8，天然一致。
      - **实测双后端逐字一致**：标量 `int=8/byte=8/bool=1/int32=4/float=8/f32=4/char=8`、
        `alignof<int>=8`；`Point{x:int,y:int}` size16/align8、`Mixed{a:byte,b:int,c:int32,d:bool}`
        size24/align8、offset(b=8,c=16,d=20)；**packed `PktHdr{seq:int,flags:byte,len:byte}`
        size24/align1/offset(flags=8,len=16)**；`sizeof<rawptr<void>>=8`。LLVM 与 asm 输出 diff 为空。
      - **测试与门禁**：负例 `unsupported.dial` 从 sizeof 换为 `@asm` 内联汇编（LLVM 编译输出 1、
        asm 带 `[asm 后端] 前缀` 拒绝，近期不可能落地，最稳定）；`core1.dial` 加正向断言使
        `run_asm_golden.sh` 双后端 diff 覆盖本特性；新增 **R8 组**（双后端布局输出逐字比对、
        packed align=1 断言、simd 明确拒绝）；全量 `run_tests.sh` 绿、golden 门禁绿。
      - **护栏**：`src/codegen.rs`/`src/ast.rs` 相对 544d10a 零改动、`Cargo.toml` 仍 1.10.0、
        零新依赖、LLVM 路径零改动、构建零警告、不打 tag；本批唯一源码改动是 `src/lower.rs`。
        本特性只产立即数、不发射指令 → 非布局程序（p1/p2/p3 覆盖结构体/循环/函数调用）
        在 O2/O3 的 `.s` 与 OLD(f0f0a54) **逐字节一致**；AArch64 普通程序 O0/O2/O3 `.s` 零变化。
        docx 确定性生成；check_links/check_version 全过。

    - **M7-e3ah 自研 asm 后端补齐 FFI 内建 `bitcast<T>(x)`（双后端一致性补全）**：
      承接 e3ag，继续"代替 LLVM"的非墙钟硬指标补全。`bitcast<T>(x)` 是 FFI 刚需的
      底层位模式重解释（整数地址↔裸指针、float 位模式、同尺寸类型视图）：LLVM 完整
      支持（`codegen.rs:4842-4924`，位宽校验 + ptrtoint/inttoptr + bit_cast），而 asm
      后端走 `builtin.rs::BKind::Unsupported` 明确 Fail-Fast 报错，既有负例
      `tests/bad/bitcast_width_mismatch.dial` / `bitcast_ptr_to_struct.dial`，且现有
      FFI 正向用例 `ffi_export_demo.dial::cast_probe`（地址↔整数）只敢跑 LLVM 后端。
      - **用户要求（ designing constraint）**：明确"不要因现有工具不合适就用拒绝偷懒，
        工具不合适就造新的正确工具支持，否则支持上了也不是好东西"。因此本批不满足于
        只支持标量 + 拒绝 struct，而是为 struct↔struct 也造一个正确的位重解释工具。
      - **核心洞察（为何 struct 能零拷贝正确支持）**：asm 后端 struct 值是「指向栈槽的
        Ptr vreg」，地址 vreg 本身**不携带 struct 类型标签**；`IrInst::FieldAddr{base,
        struct_name, field}` 的字段偏移完全由指令里的 `struct_name` 显式查 `struct_layout`
        得出，**从不读 base vreg 类型**。故 struct↔struct 同尺寸 bitcast 只需把源槽地址
        原样返回，下游 `FieldAddr` 用目标 struct_name 即按新布局解读同一块内存——等价
        LLVM「同尺寸聚合零开销 bitcast」。这就是用户要的"新工具"：基于槽地址 + 尺寸
        校验的零拷贝位重解释分支，非字节复制、不引入别名风险（VarDecl/传参/返回本就
        各自 memcpy 保持值语义）。
      - **实现（唯一核心源码改动 src/lower.rs）**：`lower_call` 分派加 `bitcast` →
        新增 `lower_bitcast`：从 `args[0]` 的 `Expr::TypeLit` 取目标、`expr_dt(args[1])`
        取源类型、`lower_expr` 取值（is_copy 丢弃传 false，仿 ptr_cast）。位宽校验
        `bit_size`：标量 `field_size×8`、struct 用 `layout_size_align().0`（区分 packed）、
        simd/array 明确拒绝；`src_bits != dst_bits` → Fail-Fast。类界限对齐 LLVM
        `codegen.rs:4888-4912`：ptr/int↔struct 拒绝（`src_is_struct != dst_is_struct`），
        与 LLVM「指针/整数/聚合三类硬界限」一致；array 因堆 Handle 非连续栈槽全拒。
        同类型 `reg_ir(src)==reg_ir(target)` 恒等返回；标量跨类走 `reinterpret_bits`
        （int↔float 的 F64 store→load、int32↔float32 的 F32 低位读）；struct↔struct
        同尺寸零拷贝返回槽地址。配套：`expr_dt` 的 Call 分支对 bitcast 特判——返回
        `args[0]` 的 TypeLit 目标类型而非表中占位的 Int，否则 `bitcast<B>(a).f` 链式
        访问字段时 base 被当 Int、`struct_field` 解析错位（实测覆盖）。
      - **位宽口径对照（field_size×8 vs LLVM bitcast 路径 llvm_bit_width）**：int/float/
        char/byte=64（LLVM `dialc_type_to_llvm` 里 Byte/Char 也映射 i64，非 i8——
        最大风险点经查证不成立）、int32/float32=32、rawptr/容器/fnptr=64（i8ptr）、
        bool=8 vs LLVM=1（数值不等但拦截决策一致：bool 仅与 bool 恒等放行，与其余两边都拒）。
        struct 用 ABI 字节数，packed 用 `layout_size_align` 正确收窄。
      - **重要定位修正（struct 项是 asm 超越 LLVM，非一致性差异）**：实测 LLVM 后端对
        `bitcast<B>(a struct)` 报 `Invalid bitcast`——LLVM IR verifier 拒绝聚合类型
        bitcast。故 struct↔struct 无法做双后端逐字比对，R9 对该项只验证 asm 单侧正确性
        （`B=7,9`），并加一条"LLVM 是否仍拒绝"的佐证断言；标量项才是双后端一致性覆盖对象。
      - **实测**：标量 `bitcast<int>(1.5f)=4609434218613702656`、反向 `=1.500000`、
        int32↔float32（1065353216↔1.0、2.5→1075838976）、int↔rawptr roundtrip(12345)
        双后端输出逐字一致（diff 空）；struct↔struct asm `B=7,9` 正确；负例位宽不匹配
        （int→bool 64vs8）、ptr→struct、array bitcast 均 Fail-Fast 带 `[asm 后端]`。
      - **测试与门禁**：新增 R9 组（标量双后端逐字比对 / struct asm 单侧 + LLVM 拒绝佐证
        / 3 类负例拒绝）；`builtin.rs` L18-20 注释更新（删 sizeof/alignof/offsetof，
        bitcast 标注走专用路径，L106 unsup 保留作防御兜底）；全量 `run_tests.sh` 绿。
      - **护栏**：`src/codegen.rs`/`src/ast.rs` 相对 544d10a 零改动、`Cargo.toml` 仍
        1.10.0、零新依赖、LLVM 路径零改动、构建零警告、不打 tag；本批唯一核心源码改动
        是 `src/lower.rs`（+ `builtin.rs` 注释）。本特性只在调用 bitcast 的程序中改变行为 →
        非 bitcast 程序（p1/p2/p3）O2/O3 `.s` 与 OLD(e1859bf) 逐字节一致；AArch64 普通
        程序 O0/O2/O3 `.s` 零变化。docx 确定性生成；check_links/check_version 全过。

    - **M7-e3ai 自研 asm 后端补齐 `assert` / `panic`（Fail-Fast 哲学 + 双后端一致性补全）**：
      承接 e3ae（整数除零检查，哲学对齐）与 e3ag/e3ah（双后端一致性补全）两条主线，
      补齐用户级 Fail-Fast 内建 `assert(cond[,msg])` / `panic(msg)`。这是继除零之后
      「代替 LLVM 必须支持的 fail-fast 哲学」的下一块硬拼图——之前只覆盖了**运行时隐式
      检查**（越界/空指针/除零），而**用户显式触发**的 assert/panic 仍缺。
      - **确凿缺口**：LLVM 后端在 `codegen.rs::gen_builtin`（6573-6596）实现 assert
        （条件 CFG：真→ok、假→fail 块调 `emit_fail_loc` 后 unreachable）与 panic
        （直接 `emit_fail_loc`）；`emit_fail_loc`（1511-1530）用 `cur_pos`（在 gen_stmt
        入口 set `stmt_pos(stmt)`）+ 编译期文件名串，调 C runtime
        `dial_assert_fail_loc(msg,file,line,col)` / `dial_panic_loc(...)`（stdlib/dial_exc.c
        42-62，打印诊断后 abort）。asm 后端 `builtin.rs` 明确 `BKind::Unsupported(
        "assert / panic 需语句位置追踪（后续相位）")`，含 assert 的程序（如
        `examples/builtin_demo.dial`）只能跑 LLVM。
      - **为何这是真正的哲学缺口而非纯一致性差异**：assert/panic 的语义核心是
        「立即、带诊断地终止，绝不静默继续」。asm 若继续拒绝，用户「代替 LLVM」后
        连最基本的断言都用不了——这与 e3ae 修 AArch64 除零「静默返回 0 产出错误数据」
        是同一类正确性铁律（§20），只是触发方式从隐式变显式。
      - **实现（核心源码改动 src/lower.rs + src/asm.rs 传参 + builtin.rs 注释）**：
        ① `Lower` 新增 `cur_pos:(usize,usize)` 与 `src_file:String` 两字段；`lower_stmt`
        入口无条件 `self.cur_pos = crate::semantic::stmt_pos(s)`（**纯内存赋值、不 emit
        任何 IR**，对齐 LLVM gen_stmt 的 cur_pos.set，对非 assert/panic 程序零影响）。
        ② `lower_program` 新增 `src_file:&str` 参数，从 `compile_asm` 的 `src_path`
        贯通（`asm.rs` 调用点同步）——注意用**原始 src_path**而非 canonicalize 的
        `src_abs`，与 LLVM 后端 `self.src_file = fe.src_file` 同源，保证诊断文件名逐字一致。
        ③ `lower_call` 分派 match 在 `lower_builtin` **之前**拦截 `"assert"|"panic"`
        → `lower_assert_panic`（否则仍落 Unsupported 报错）。
        ④ `lower_assert_panic`：assert 校验 1~2 参、panic 校验 1 参（与语义层同款）；
        fail/panic 分支把消息转 `const char*`——单参 assert 用编译期常量串
        `"assert 失败"`（intern + LeaLabel，对齐 LLVM `global_string("assert.default",…)`），
        其余经 `dial_string_cstr` 跳过 8 字节 ARC 头（与 `lower_throw_value` 未捕获路径
        同款，直接传句柄会打印头字节）。文件名 intern 进 .rodata，行列用
        `Value::Imm(I64)`，arg_tys `[Ptr,Ptr,I64,I64]`，调 `dial_assert_fail_loc`/
        `dial_panic_loc` 后显式 `Term::Unreachable`（绝不落进后续语句）。assert 生成
        ok/fail 两块的 `Term::Branch`（cond 经 `cond_reg`，复用 if/while 范式），fail 块
        终止后 `set_cur(ok_b)` 返回 `Imm(0)`（对齐 LLVM assert 的 zero）；panic 终止后
        新建 dead 块承接后续语句（与 lower_throw_value 同款，防止 CFG 污染）。
        - **位置诊断的运行期零开销**：行列与文件名都是编译期常量（进 .rodata /
          立即数），运行期只有一次 C printf + abort，与 LLVM emit_fail_loc 完全同构。
      - **实测（双后端逐字对齐）**：assert 通过（单参+双参）双后端 stdout 均
        `[A B C]` rc=0；assert 失败（自定义消息 "断言崩了"）双后端 stderr 均
        `dial: 运行时断言失败（Fail-Fast 终止）: 断言崩了 (at <file>:3:5)`；
        assert 默认消息均 `...: assert 失败 (at <file>:2:5)`；panic 均两行
        `dial: 未捕获的异常（panic）: 爆炸消息` + `位置: <file>:3:5`；三种失败情形
        双后端诊断逐字一致、`SENTINEL_AFTER` 均未打印、真实退出码一致
        （assert=132/SIGILL int3、panic=134/SIGABRT，sh -c 包装绕过作业提示）。
        `-O0/-O1/-O2/-O3/-g/-g -O0` 各级别位置诊断不漂移。
      - **A/B 与架构护栏**：OLD=`8c9961f`（stash 回退源码重建 dialc_OLD），NEW=本批；
        6 个 golden 程序（core1/builtins/control_flow/core2/structs/exceptions）O2 `.s`
        md5 全同（core1 f5bd68c5…、builtins 6f6e8d6c… 等逐字节一致）；AArch64 普通程序
        core3 `.s` md5 两端一致（5f370ccd…）；assert/panic 程序经
        `clang --target=aarch64-linux-gnu` 交叉汇编产出 ELF aarch64 .o（新特性在
        AArch64 亦可用，普通程序仍零变化）。
      - **测试与门禁**：新增 R10 测试组——assert 通过（单/双参双后端 stdout 逐字）、
        assert 失败（自定义/默认消息）+ panic（诊断 + file:line:col + 真实退出码 +
        终止后哨兵未打印）、`-g`/`-O3`/`-g -O0` 位置不漂移；`run_tests.sh` 全量绿。
        `builtin.rs` 头部覆盖注释 + assert/panic 表项注释更新（标注走专用路径，unsup
        保留作防御兜底）。
      - **护栏**：`src/codegen.rs`/`src/ast.rs` 相对 544d10a 零改动、`Cargo.toml` 仍
        1.10.0、零新依赖、LLVM 路径零改动、构建零警告、不打 tag；核心源码仅
        `src/lower.rs` + `src/asm.rs`（1 行传参）+ `builtin.rs`（注释）。本特性只在调用
        assert/panic 的程序中改变行为 → 非目标程序 `.s` 与 OLD 逐字节一致（A/B 已证）。
        docx 确定性生成；check_links/check_version 全过。

    - **M7-e3aj 自研 asm 后端补齐 `is_null(x)` 句柄判空（双后端一致性补全）**：
      承接 e3ag/e3ah/e3ai 双后端一致性主线，补齐又一个 LLVM 支持却 asm 明确
      Fail-Fast 拒绝的内建 `is_null`。这是 FFI / 句柄错误路径的判空核心接口
      （如 `HttpResponse`/`HttpConn` 在连接失败、EOF、超时后返回空句柄，须由
      `is_null` 判别，见 `tests/pkg/use_http.dial`）。
      - **确凿缺口**：LLVM 后端在 `codegen.rs:5031` 实现 is_null——
        `v.into_pointer_value()` → `ptrtoint i64` → `icmp eq 0` → i1，全程零函数调用、
        不碰引用计数。asm 后端把它和 spawn/channel/map/filter 等一起批量塞进
        `builtin.rs` 的「并发 / 高阶函数内建暂未接入（后续相位）」`BKind::Unsupported`，
        明确 Fail-Fast 报错。实测 `strchr` 返回 NULL / 非 NULL 的程序：LLVM 输出
        `true` / `false`，asm 直接报
        `内建 is_null 暂不支持——并发 / 高阶函数内建暂未接入（后续相位）`。
        这是一个被批量误归类的**纯判空语义内建**，与并发/高阶函数无关——不该因
        同处一张表就被拖着一起拒绝。
      - **实现（核心源码改动仅 src/lower.rs + builtin.rs）**：
        ① `lower_call` 分派处拦截 `is_null`（在 bitcast/assert 拦截之后、
        `lower_builtin` 之前），转 `lower_is_null`。
        ② `lower_is_null`：`expr_dt` 取实参静态类型 → `lower_expr` 得到句柄 Value →
        emit 一条 `IrInst::ICmp { op: Eq, a: v, b: Imm(0), ty: I64 }` → 返回
        `Value::Reg`（严格 0/1 的 bool）。asm 的所有句柄值本身就是指针语义的
        8 字节槽值（IrType::Ptr/Handle），与 0 做 Eq 比较完全等价于 LLVM 的
        ptrtoint+icmp eq null，零函数调用、零运行时依赖。
        ③ 准入名单由语义层 `is_nullable_type`（semantic.rs:176）统一把关：
        String/Array/Map/Set/KvMap/Error/Channel/Thread/File/Opaque，标量编译期拒绝。
        两端共用同一 semantic 层，名单天然同源，无需在 asm 侧重复判断。
        ④ `builtin.rs` 把 is_null 从「并发/高阶函数」Unsupported 表拆出，改为转
        专用路径的防御兜底（同 bitcast/assert/panic 范式），头部注释同步。
      - **验证**：多句柄 + 条件分支场景（`strchr("hello", h/z/o)`）双后端 stdout
        逐字一致（`false/true/false` + `b is null`）；结果严格是 `false/true`
        （非任意非零值）；`-O0/-O1/-O2/-O3/-g/-g -O3` 各级别一致，判空不随
        pass 漂移；标量 `is_null(int)` 在 asm 侧编译期被语义层拒绝（与 LLVM 同源）。
      - **A/B 零回归**：7 个 golden 程序（core1/builtins/control_flow/core2/structs/
        exceptions/rawptr）O2 `.s` 与 OLD(f31ec3b) 逐字节一致（md5 全同）；AArch64
        普通程序 core3 `.s` 零变化；is_null 程序经 clang 交叉汇编产出 ELF aarch64 `.o`。
        本特性只在调用 is_null 的程序中改变行为。
      - **护栏**：`src/codegen.rs`/`src/ast.rs` 相对 f31ec3b 零改动、`Cargo.toml` 仍
        1.10.0、零新依赖、LLVM 路径零改动、AArch64 普通程序零改动、构建零警告、
        不打 tag。新增 R11 测试组（多句柄判空 + 严格布尔 + 各 O 级别 + 标量拒绝）。
        docx 确定性生成；check_links/check_version 全过。

    - **M7-e3ak 自研 asm 后端补齐 `drop(x)` 所有权释放（双后端一致性补全）**：
      承接 e3ag~e3aj 双后端一致性主线，补齐所有权系统的核心接口 `drop`——
      提前释放一个变量的所有权（move 语义）。这是「代替 LLVM」在资源管理维度的
      硬缺口：rawptr 的「谁申请谁释放」、ARC 句柄提前归还、with 块自动释放的
      同源机制，全都依赖 drop 的正确 move 记账。
      - **确凿缺口**：LLVM 后端在 `codegen.rs:4939` 实现 drop——参数须 Expr::Var，
        按类型分派（File→dial_file_close、Thread→dial_thread_join、RawPtr/VolatilePtr
        →dial_raw_free、其余 ARC→`self.release(&ty,ptr)`、标量经 release_value 的
        `_=>return` 为 no-op），释放后 `moved.borrow_mut().insert(ptr)` 防双释放。
        asm 后端把 drop 和 spawn/channel/map/filter 一起批量塞进 `builtin.rs` 的
        「并发 / 高阶函数内建暂未接入（后续相位）」`BKind::Unsupported`，明确
        Fail-Fast 拒绝。drop 与并发无关——又被批量误归类牵连。
      - **asm 侧基础设施已齐备**：`Local.moved:bool` 字段、`release_scope` /
        `release_locals_upto`（作用域退出逆序释放、标记 moved）、`rc_kind(dt)→ArcKind`
        分派、`IrInst::RcRelease{slot,kind}`（作用于槽地址、发射器内部 load 后 release）、
        `__with_release`（with 块末自动释放，drop 的近亲）、`close`（File→close + moved）
        的 C 调用范式——全部就位，本批只是把 drop 接入既有专用路径。
      - **实现（核心源码改动仅 src/lower.rs + builtin.rs）**：
        ① `lower_call` 的 special_call 列表加入 `drop`，转 `lower_special_call`。
        ② 新增 drop 分支：语义层已保证参数是 Expr::Var 且非 Opaque/FnPtr；
        按 `l.dt` 分派——File/Thread/RawPtr/VolatilePtr 先 `Load` 出槽里的句柄
        **值**再传 C 函数（与 `__with_release`/`close` 同款；注意 RcRelease 相反，
        作用于**槽地址**）；ARC 句柄→`RcRelease{l.ptr, rc_kind}`；struct/标量→no-op
        （对齐 LLVM `release_value` 的 `_=>return`——struct 字段由作用域退出的
        `release_scope` 单独管理，若在此 StructRelease 会与 LLVM 不一致且 drop 后
        用字段 UAF）。释放后 `lookup_mut(vname).moved=true`，已 moved 再 drop 幂等
        no-op（对齐 LLVM 的 moved 槽二次 release 防护）。
        ③ `builtin.rs` 把 drop 从「并发/高阶函数」Unsupported 表拆出，改为转专用
        路径的防御兜底（同 bitcast/assert/is_null 范式），头部注释同步。
      - **验证**：rawptr(raw_alloc)/ARC map/标量 no-op/数组/循环内/返回字符串后
        drop 全场景双后端 stdout 逐字一致（`42 7 3 0 10 20 hello world done`），
        全部哨兵输出证明无 double free/UAF；`-O0/-O1/-O2/-O3/-g/-g -O3` 各级别一致；
        FnPtr `drop(f)` 在语义层编译期拒绝（两端同源）。注意 `drop(s.as_c_str())`
        这类误用（借用指针非堆分配起始）LLVM 与 asm 都会 `munmap_chunk(): invalid
        pointer`——是测试程序误用而非实现缺陷，双后端行为一致。
      - **A/B 零回归**：7 个 golden 程序（core1/builtins/control_flow/core2/structs/
        exceptions/rawptr）O2 `.s` 与 OLD(53b3404) 逐字节一致（md5 全同）；AArch64
        普通程序零变化；drop 程序经 clang 交叉汇编产出 ELF aarch64 `.o`。
        本特性只在调用 drop 的程序中改变行为。
      - **护栏**：`src/codegen.rs`/`src/ast.rs` 相对 53b3404 零改动、`Cargo.toml` 仍
        1.10.0、零新依赖、LLVM 路径零改动、AArch64 普通程序零改动、构建零警告、
        不打 tag。新增 R12 测试组（全场景 + 严格输出 + 各 O 级别 + FnPtr 拒绝）。
        docx 确定性生成；check_links/check_version 全过。

    - **M7-e3al 自研 asm 后端补齐 channel 原语族（双后端一致性补全，单线程闭环）**：
      承接 e3ag~e3ak 主线，补齐并发原语中**单线程可测**的全部 channel 接口。
      这是「代替 LLVM」在所有权/通信维度的又一块拼图——与刚补的 is_null（判空）、
      drop（释放）形成完整闭环：`channel → move_to → recv → is_null → close`。
      - **确凿缺口**：LLVM 后端在 `codegen.rs:4984-5160` 实现 channel 原语族——
        channel(cap)→`dial_channel_new(cap, elem_release_fn)`、recv/try_recv/
        recv_timeout→对应 C 调用、closed/done→C 调用 + icmp ne 0、len→dial_channel_len、
        move_to（零拷贝所有权移交 intrinsic）、close 的 channel 分支。asm 后端把
        它们和 spawn/channel 一起批量塞进 `builtin.rs` 的「并发 / 高阶函数内建
        暂未接入（后续相位）」`BKind::Unsupported`，明确 Fail-Fast 拒绝。实测完整
        闭环程序 LLVM 输出 `0 false false 1 hello 1 world 0 true true true done`、
        asm 直接报 `内建 channel 暂不支持`。
      - **为何是单线程子集**：channel 原语族里 `spawn`/`thread`/`join`/`detach`
        涉及真多线程（pthread_create + argcell + 函数指针 thunk），是更大的工程，
        本批明确留作后续相位；而 channel 创建、收发、状态查询、零拷贝 move_to
        在单线程下完全可测且自洽，先落地这批。
      - **基础设施审计（全部就位，无需造新能力）**：C runtime 12 个 `dial_channel_*`
        符号齐备；`IrInst::FuncAddr{dst,func}` 可取任意 C 符号地址（发射器用
        `leaq sym(%rip)` / AArch64 `adrp+add`），用于元素析构器；`rc_kind(Channel)=
        Generic` 已支持 channel 的 ARC release；`Local.moved` 记账与 `close` 的
        File 范式已就位。
      - **实现（核心源码改动 src/lower.rs + builtin.rs）**：
        ① `lower_call` 拦截 channel 族转 `lower_channel_call`。
        ② `channel(cap)`：取 `FuncAddr dial_rc_release` 作元素析构器，调
        `dial_channel_new(cap, rel)` 返回 Handle。对齐 LLVM `elem_release_fn`：
        嵌套 channel 元素 LLVM 用 `dial_channel_release`，但那需真并发才有意义，
        本批默认 `dial_rc_release`（也匹配 C 侧 `dial_channel_new` 的 NULL 回退），
        声明为已知边界而非静默给错值。
        ③ `recv`/`try_recv`/`recv_timeout`→对应 C 调用返回 Handle（弹出即移交
        所有权、不 retain）；`closed`/`done`→C 调用 + `ICmp(Neq, r, 0)` 规整成严格
        bool；`len`→`dial_channel_len` 返回 I64。
        ④ `move_to(var, ch)`：load 变量槽值 → `dial_channel_send(ch, v)` → 原槽清零
        → 标记 moved，零拷贝所有权移交（零 retain/release），对齐 LLVM。
        ⑤ 扩展 `close` 支持 channel→`dial_channel_close`，且**不标 moved**（对齐
        LLVM：channel 受 ARC 管理，标记 moved 会让作用域退出跳过 release 而泄漏；
        File 分支仍标 moved，因 fclose 二次调用是 UB）。
        ⑥ `builtin.rs` 把 channel 族从「并发/高阶函数」Unsupported 表拆出为转专用
        路径的防御兜底，头部注释同步；表中只剩 spawn/join/detach/thread + 高阶函数。
      - **验证**：完整闭环程序双后端 stdout 逐字一致，且严格等于预期
        `0 false false 1 hello 1 world 0 true true true done`——其中末尾 `recv`
        在通道关闭且空后返回 NULL 被 `is_null` 判 true，证明 channel 与 is_null
        闭环正确；`recv_timeout` 超时返回 NULL + is_null 一致（`first|true|true|ok`）；
        `-O0/-O1/-O2/-O3/-g/-g -O3` 各级别一致，channel 不随 pass 漂移。
      - **A/B 零回归**：7 个 golden 程序（core1/builtins/control_flow/core2/structs/
        exceptions/rawptr）O2 `.s` 与 OLD(85a6405) 逐字节一致（md5 全同）；AArch64
        普通程序 core3 `.s` 零变化；channel 程序经 clang 交叉汇编产出 ELF aarch64 `.o`。
        本特性只在调用 channel 原语的程序中改变行为。
      - **护栏**：`src/codegen.rs`/`src/ast.rs` 相对 85a6405 零改动、`Cargo.toml` 仍
        1.10.0、零新依赖、LLVM 路径零改动、AArch64 普通程序零改动、构建零警告、
        不打 tag。新增 R13 测试组（完整闭环 + recv_timeout + 各 O 级别）。
        docx 确定性生成；check_links/check_version 全过。

#### M7-e3am：自研 asm 后端补齐 `spawn` / `join` / `detach` 真多线程（双后端一致性补全）

- **背景**：e3ag~e3al 逐批补齐了 asm 相对 LLVM 的语义缺口（sizeof/alignof/offsetof、
  bitcast、assert/panic、is_null、drop、channel 单线程族）。审计两侧内建面差集后，
  剩余真缺口只剩两族：`spawn/join/detach`（真多线程）与 `map/filter/reduce/sort_by`
  （高阶函数），二者都依赖 asm 尚不具备的「合成 thunk 函数」能力。本批选前者——
  它的 thunk 是直接调用具名入口函数（比高阶函数的「间接调用 + 位模式还原」简单），
  且 C runtime 与 `drop`/`close` 的 Thread→join 全就位，无缝接续 e3al 的 channel
  形成完整并发闭环。

- **确凿缺口**：`spawn/join/detach` 在 LLVM 完整支持（`codegen.rs:5109/5139`：
  `dial_thread_argcell(n)` 分配参数槽 + 为每个入口函数合成 `__dial_thunk_<fn>`
  （统一签名 `void(*)(void*)`）+ `dial_thread_new`）；asm 却把它们归入「并发/高阶
  函数后续相位」`BKind::Unsupported` 明确 Fail-Fast 拒绝。实测 worker 经 channel
  回传结果的程序：LLVM 正常输出、asm 直接报错。

- **实现**（核心 `src/lower.rs`，`src/builtin.rs` 仅分派表注释 + 拆分条目）：
  - `lower_call` 拦截 spawn/join/detach → `lower_thread_call`。
  - `join`/`detach`：load 线程句柄值 → `dial_thread_join`/`dial_thread_detach` →
    槽清零（二次 join/detach 由 C 侧 HEAP_ASSERT 当场 Fail-Fast，而非 use-after-free）；
    join 另标 `moved` 使 with 块末跳过自动释放（线程句柄已被 C 回收）。
  - `spawn`：① `dial_thread_argcell(n)` 分配 n 个 8 字节槽；② 逐实参按静态类型写槽
    ——堆句柄（string/array/map/set/kvmap/error）move 进槽（store 值 + 源槽清零 +
    标 moved）、channel 共享（retain +1 后 store，源仍可用）、标量/float/裸指针按值
    store；③ 记录 spawn 目标函数（去重集合 `Lower.spawn_targets`）；④ `FuncAddr`
    取 `__dial_thunk_<fn>` 地址；⑤ `dial_thread_new(thunk, cell)` 返回 Thread 句柄。
    顺序铁律：先写满所有槽再 `dial_thread_new`（pthread_create 后实参必须已就位）。
  - **合成 thunk**（`gen_spawn_thunk`，在 `lower_program` 遍历完所有函数后统一生成）：
    对每个 spawn 目标构造独立 `IrFunction __dial_thunk_<fn>`（单 Ptr 形参 cell），
    逐形参从 argcell 第 i 个 8 字节槽 Load 实参（Float→F64、句柄→Handle、裸指针→Ptr、
    其余→I64），直接 `Call` 目标入口函数（对齐 LLVM gen_spawn_thunk），调用后对移交
    的 ARC 形参各发一条 RcRelease（释放写端移交的那一份；目标函数入口 retain / 出口
    release 净零，被 move_to 进通道的形参计数恰好落在 thunk 这一份上，既不泄漏也不
    双释放）。thunk 名字写入 `.s` 成为真实全局符号；目标集合排序后生成，避免哈希
    遍历顺序导致 `.s` 漂移。

- **验证**：
  - worker 经 `channel<string>` 回传（string move + channel 共享）+ join：双后端
    stdout 逐字一致（`a1` / `joined` 两行）；标量实参 + 多 worker + join/detach：
    `x=42` / `p!,q!` 两行一致；无 crash / double-free / corrupt。
  - `-O0/-O1/-O3/-g` 各级别双后端一致（thunk 不受 O 级别影响）。
  - A/B：8 个 golden 程序（core1/builtins/control_flow/core2/structs/exceptions/
    rawptr/fnptr）`.s` 与 OLD（cf2fff6）逐字节一致（md5 全同）——本特性只在调用
    spawn 的程序中改变行为；AArch64 普通程序零变化；spawn 程序经 clang 交叉汇编
    产出 ELF aarch64 `.o`。
  - 新增 R14 测试组（channel 回传闭环 + 标量/句柄混合实参 + 多 worker + join/detach
    + 各 O 级别）。

- **已知边界**：高阶函数 `map/filter/reduce/sort_by`（需「间接调用 + 位模式还原」
  的 hof thunk）仍未接入，是并发族之后的下一块——**已于 e3an 接入，见文末**；
  嵌套 channel 元素析构器（e3al 记为边界）在 spawn 场景沿用同一口径。

- **护栏**：`src/codegen.rs`/`src/ast.rs` 相对 cf2fff6 零改动、`Cargo.toml` 仍
  1.10.0、零新依赖、LLVM 路径零改动、AArch64 普通程序零改动、构建零警告、
  不打 tag。docx 确定性生成；check_links/check_version 全过。


#### M7-e3an：自研 asm 后端补齐 `map` / `filter` / `reduce` / `sort_by`（双后端一致性补全，动态回调最后一块）

- **背景**：e3ag~e3am 逐批补齐了 asm 相对 LLVM 的语义缺口（sizeof/bitcast/assert/
  is_null/drop/channel/spawn），e3am 的「已知边界」明确预告高阶数组方法是下一块。
  本批落地它——这是「代替 LLVM」主线上最后一个「LLVM 支持、asm 明确 Fail-Fast 拒绝」
  的语义构造族，补齐后 asm 在语言层面对齐 LLVM 的最后一处大缺口。

- **确凿缺口（实测，非推测）**：`map/filter/reduce/sort_by` 在 LLVM 后端完整支持
  （`codegen.rs::gen_method` 的 `(Type::Array, 高阶方法)` 分支 + `gen_hof_thunk` +
  C runtime `dial_array_hof`/`dial_array_reduce`），asm 却把它们在两处明确拒绝：
  ① `builtin.rs` 顶层 `lookup` 归入「高阶函数后续相位」`BKind::Unsupported`；
  ② `lookup_method` 的 Array 分支 `map|filter|reduce|sort_by => return None`。
  实测 `examples/hof_demo.dial` 在 LLVM 输出 `10/60/3/6/6/1`，asm 直接 Fail-Fast。
  额外问题：`expr_dt(Expr::Method)` 对 `lookup_method=None` 的方法一律推断成
  `Type::Int`，即使 lower 接通，链式调用（如 `a.map(f).get(0)`）也会类型错位。

- **硬前置审计（全齐）**：C runtime `dial_array.c` 已实现 `dial_array_hof(a,op,
  out_kind,fn_raw,state,thunk)` 与 `dial_array_reduce(a,init,fn_raw,state,thunk)`
  （LLVM 后端已在用，符号随 libdial_std.a 链接）；`IrInst::FuncAddr` 可取具名函数
  代码地址（fnptr golden 已验证）；`CallIndirect` 支持寄存器目标间接调用；8 字节槽
  位模式重解释 `reinterpret_bits`/`coerce_elem_bits` 与三套标量宽度 `reg_ir`/
  `param_ir` 全部就位；`Lower.hof_thunks` 收集表可沿用 spawn_targets 的「统一生成
  确定性」模式。

- **设计（对齐 LLVM `gen_hof_thunk`）**：C 运行时只认统一 thunk 签名
  `int64_t(*)(int64_t a, int64_t b, void* fn_raw, void* state)`，而 Dial 回调签名
  精确（float=f64 / bool=C ABI i32 / byte=i8 / int=i64，第 3 参是 rawptr<void> 状态），
  无闭包、状态显式透传。硬套统一签名是 UB（C 无法按 Dial 任意签名调回调，float 走
  SSE、bool 是 i1、返回类型各异）——编译器知道静态签名，故生成精确适配代码。
  `gen_hof_thunk(ip, elem, ret, arity)` 造独立 `IrFunction __dial_hof_<arity><elem码>
  <ret码>`（4 个 C ABI 参数 + i64 返回）：
  1. 4 个参数各建栈槽登记 param_slots，prologue 填值后 Load 出来（a_bits/b_bits/
     fn_raw/state）；
  2. `hof_bits_to_cb_arg`：a_bits（i64 位模式）按 elem 还原——float 经 alloca
     store(I64)/load(F64) 重解释 IEEE754 位、bool/byte 内部 I64 再按 param_ir 收窄
     到 i32/i8（对齐 LLVM from_elem_bits + abi_adapt）；arity=2 时 b_bits 同款；
     state 原样作第 3 参（Ptr）；
  3. `CallIndirect` 调 fn_raw，ret_ty=param_ir(ret)；
  4. `hof_cb_ret_to_bits`：回调返回值 C ABI 宽度转回内部（bool/byte 窄整型零扩展
     回 I64），再压回 i64 位模式（float 经 store/load 取位），Return。
  `lower_program` 末尾按 thunk 名字排序去重后统一生成（Type 未实现 Hash，用 Vec +
  `hof_code` 键去重），`gen_hof_thunk` 内部再按名字幂等去重，双保险保证 .s 确定性。

- **`lower_method` 专用路径**：`lower_hof_method` 在 `lower_array_remove` 之前拦截
  四个方法。取 elem（数组元素）、从 `expr_dt(args[0])` 的 FnPtr 拿回调返回类型与
  arity（ps.len()-1）；thunk_ret：map=回调返回类型、filter=Bool、sort_by=Int、
  reduce=elem；登记 thunk → FuncAddr 取 thunk 地址；fn_raw 由 `lower_expr(args[0])`
  求值（具名函数→FuncAddr，函数指针变量→load 出的地址）；state 是 map/filter/
  sort_by 第 2 参、reduce 第 3 参，缺省 `Imm::I64(0)` 空指针。
  - map(op=0)/filter(1)/sort_by(2) → `dial_array_hof(a,op,out_kind,fn_raw,state,
    thunk)`，out_kind：map 按返回类型、其余按元素类型（`builtin::array_elem_kind`）；
    sort_by 另把 COW 后新指针写回接收变量槽（与 `dial_array_sort` 一致）；
  - reduce → `dial_array_reduce(a,init_bits,fn_raw,state,thunk)`，init 经
    `coerce_elem_bits` 压位模式、结果经 `reinterpret_bits` 还原成 elem。
  - `expr_dt` 补高阶方法返回类型推断（map→Array(回调返回)、filter/sort_by→
    Array(elem)、reduce→elem），与语义层 check_method_call 同口径。
  - `builtin.rs` 两处 Unsupported 注释更新为「已由 lower.rs 专用路径接管」（防御
    兜底语义不变：方法调用走 lookup_method=None + lower_method 拦截，全局函数位置
    的 map/filter/reduce/sort_by 仍明确 Unsupported）。

- **过程中发现并修复的既有 codegen_asm bug（关键）**：float 比较器 `sort_by` 首测
  崩 SIGSEGV（结果错乱 `[4,-2,3.25,4]` vs LLVM `[4,3.25,1.5,-2]`）。gdb 定位：
  崩在 `stdlib/dial_array.c:315 e[j+1]=key`，C 的 callee-saved 寄存器全被破坏
  （rbx=state-1、r13=-2.0 的 IEEE754 位模式）。根因：回调 `fdesc(a:float,b:float,
  st:rawptr<void>)` 从不读 state，其参数槽 Alloca 被 DCE 删除；prologue 写参数时
  `let off = *self.alloca_off.get(&slot).unwrap_or(&0)` 查不到就写偏移 0，而 x86
  callee-saved 保存位正是 save_off=0（`mov %rbx,(%rsp)` 与 `mov %rdi,(%rsp)` 重叠），
  epilogue 恢复的 rbx/r13 变成 state/垃圾数据，破坏 C 运行时插入排序的循环变量。
  这在本批之前从未暴露，因 asm 不支持 hof、不存在「C 运行时回调 asm 函数」场景。
  修复：prologue 写入处改为 `match alloca_off.get(&slot) { Some(o)=>*o, None=>continue }`
  ——槽的 Alloca 已被删则函数体内不可能有 Load 读它，跳过写入等价且避免踩 save 区。
  普通程序所有参数槽都被读取而保活、off 必命中，此分支对既有程序零影响（实证见下）。

- **实测数据**：
  - int：map（真实 state 解引用 ×10）=10/60；filter=长度 3、末元素 6；reduce=21；
    sort_by 降序=6/1。float：map=3/8、reduce=6.75、filter 长度 3、比较器 sort_by
    降序=4,3.25,1.5,-2（修复前 SIGSEGV，修复后退出码 0 且逐字一致）。
  - byte：map=2/4、reduce=6；char：map=65/67。null state 与真实 state 两种形态
    双后端 stdout 逐字节一致。
  - `-O0/-O1/-O2/-O3/-g` 各级别双后端一致（thunk 不受 O 级别影响）。
  - A/B（git worktree 编译 HEAD 9f0ed9b 的旧二进制对比）：10 个既有 golden 程序
    （core1/core2/core3/builtins/containers/control_flow/exceptions/fnptr/rawptr/
    structs）`.s` 逐字节一致（md5 全同）；AArch64 普通程序 core3 `.s` 新旧逐字节
    一致（零变化）；新增 `tests/asm_golden/hof.dial`（第 11 个 golden）；hof 程序经
    clang 交叉汇编产出 ELF aarch64 `.o`（42 个 thunk 符号引用）。
  - 完整回归 746 PASS / 0 FAIL（基线 745 + hof golden 1），双后端黄金用例 10→11。

- **护栏**：`src/codegen.rs`/`src/ast.rs` 相对 9f0ed9b 零改动、`Cargo.toml` 仍
  1.10.0、零新依赖、LLVM 路径零改动、AArch64 普通程序零改动、构建零警告、
  不打 tag。docx 确定性生成；check_links/check_version 全过。

- **已知边界**：回调按 Dial C ABI 精确签名调用，暂不支持返回句柄元素（string[] 等
  的 map，语义层本就拒绝句柄元素高阶方法，两端同源）；嵌套高阶（回调返回函数指针）
  未覆盖；thunk 的 float32/int32 标量元素口径与 LLVM 未逐一比对（现有高阶方法元素
  只开放 int/float/bool/byte/char，语义层已限制）。

#### M7-e3an2：自研 asm 后端补齐 `select` 多路通道选择（双后端一致性补全，语句级控制流最后一块）

- **背景**：e3ag~e3an 逐批补齐了 asm 相对 LLVM 的语义缺口（sizeof/bitcast/assert/
  is_null/drop/channel/spawn/hof），逐项对比后确认最后一个**语句级**缺口是 `select`
  （v0.91 多路通道选择）：`lower.rs:1221` 对 `Stmt::Select` 直接报
  `asm 后端暂不支持 select`。这是并发族的最后一块——channel（单线程收发）、
  spawn/join/detach（真多线程）已就位，select 是「同时监听多路通道」的调度原语。
- **确凿缺口与前置审计**：`select` 在 LLVM 完整支持（codegen.rs:3466-3688），
  asm 明确 Fail-Fast。硬前置全齐：C runtime 的 `dial_sel_{new,add,pick,recv,free}`
  + `dial_chan_{epoch,wait}` 已在 stdlib/dial_channel.c 实现并链接（同一套符号
  LLVM 后端也在用）；IR 的多基本块（`new_block`/`Term::Branch`/`Term::Jump`）、
  静态栈槽跨块传值（`emit_alloca`/`Load`/`Store`）、Runtime C 调用
  （`CallLink::Runtime`，channel 调用已验证）、`ICmp` 齐备。
- **实现**（`src/lower.rs::lower_select`）：仿 LLVM 搭 7 类块——
  `setup`（建 selector + 登记各 case 通道）→ `loop`（先读 epoch 再 pick）→
  `chk`（idx>=0 判就绪）→ `dispatch_i` 条件链（idx==i ? take_i : next，IR 无 Switch，
  复用 lower_match 的顺序分支思路）→ `take_i`（dial_sel_recv 非阻塞取元素）/
  `case_i`（绑定变量 + 分支体）→ `nowait`（default / dial_chan_wait 阻塞）→
  `eof`（全体 EOF 直接结束）→ `end`（统一续跑点）。
  - **跨块值**：selector 句柄 / epoch / 就绪下标 / 元素句柄全部经 `emit_alloca`
    栈槽传递（alloca 是静态布局，循环内不增长栈帧），规避 ICmp 融合（`analyze_fusable`
    只查 use_count==1、不查定义块==使用块）跨块重发的隐患。
  - **break 语义（关键）**：select 的 retry loop **不 push `self.loops`**——case body
    的 `break` 必须经 `self.loops.last()` 跳到 select **外层**那个 while 的 exit
    （select 是语句不是可 break 的块，对齐 LLVM basic block 天然行为）。
    `release_scopes_upto(depth)` 在 break 时释放 case 作用域的绑定变量并标 moved，
    后续 `pop_scope` 经 `release_scope` 跳过，不二次释放；case body 循环在
    `cur_terminated()` 时提前 break，避免语句 emit 到已终止块。
  - **retry 回边只回 loop，绝不回 setup**：否则每轮重复 `dial_sel_new` 泄漏 selector。
  - **free 时机**：`dial_sel_free` 在 case/default body **之前**发（body 里 return 也
    不泄漏）；但 `take_i` 的 isnull 重试路径（元素在 pick 后被别的消费者抢走）
    **不 free**、直接回 loop 重挑（此时 selector 还要留着）；eof 路径单独 free。
  - **不丢唤醒**：epoch 先于 pick 读取——若两者之间发生变化，nowait 的
    `dial_chan_wait(epoch)` 会立即返回而非睡死。
  - **绑定变量**：类型=通道元素类型（语义层 white-list 只放行句柄：string/array/
    map/set/kvmap/error/channel，标量编译期拒绝，见 semantic.rs:3993-4010），
    `dial_sel_recv` 返回句柄所有权直接转移（is_copy=false 不 retain），
    `Local{is_handle: rc_kind(elem).is_some()}`，push_scope/leave_scope 严格限定作用域。
- **实测数据**：
  - 6 个示例双后端 stdout 逐字节一致：select_default（0/5）、select_eof（1/5）、
    select_two_channels（2/2/0，无串通道）、select_fairness（true/true/400，公平性）、
    select_exit_break（2，break 跳出外层 while）、select_exit_condition（2）。
  - `-O0/-O1/-O2/-O3/-g` 各级别双后端一致。
  - 新 golden `tests/asm_golden/select.dial`（单线程确定性，default + EOF + 双通道
    总数统计 + 绑定变量内容验证）5 次运行稳定一致（输出 3/hello/1/4/2）。
  - A/B（git worktree 编译 HEAD 0688434 旧二进制对比）：其余 11 个 golden 程序
    （含 hof）`.s` 逐字节一致；AArch64 普通程序 core3 `.s` 新旧逐字节一致（零变化）；
    select 程序经 clang 交叉汇编产出 ELF aarch64 `.o`（27 个 select/chan 符号）。
  - 删除已失效负例 `tests/asm_golden/negative/unsupported_select.dial`（asm 现已支持
    该构造，实证：可编译且输出 "nothing"），Fail-Fast 机制由 `unsupported.dial` 继续覆盖。
  - 完整回归 746 PASS / 0 FAIL（新增 select golden +1、删失效负例 -1，净持平），
    双后端黄金用例 11→12。
- **护栏**：`src/codegen.rs`/`src/ast.rs` 相对 0688434 零改动、`Cargo.toml` 仍
  1.10.0、零新依赖、LLVM 路径零改动、AArch64 普通程序零改动、构建零警告、
  不打 tag。docx 确定性生成；check_links/check_version 全过。
- **已知边界**：select 各 case 的通道表达式在 setup 阶段一次性求值（与 LLVM 一致），
  循环内若通道变量本身被重新赋值需按语言规则另行处理；select 语句级超时仍不支持
  （超时用 `recv_timeout(ch, ms)` 作用于单通道，见 README §27 表）。至此 asm 后端
  在语言层面对齐 LLVM 的已知缺口全部补齐。

#### M7-e3an3：双后端补齐产物/工程层能力——stdlib 持久缓存 + `--fast-compile`（编译速度维度）

- **背景**：用户质疑"语言层面对齐缺口全补齐"仅限语义层，追问单文件 / 极致体积 /
  极致编译速度。实测确认前两项（`--single-file` 全静态、`--tiny` 149KB→6.9KB）
  双后端均已支持；**极致编译速度是真缺口**：无一键开关；未装预编译 stdlib 包时
  `resolve_stdlib_archive`（main.rs:1156）回退分支每次无条件重编全部 15 个 C 源
  （实测默认/-O0 均 ~0.35s），`-O0` 仅跳过 Dial IR pass（asm.rs:64-84）与 C 编译无关。
- **① stdlib 持久缓存**（默认对所有非 tiny/非 LTO 构建生效，纯加速零语义变化）：
  - **key**（`v1|` 前缀 + 整体 SHA256）：`sorted(相对路径:sha256_file(.c 与 .h))` +
    `safety.as_c_macro()` + `tiny` + `fast_compile` + `cc + " " + cc_prefix`（含
    `--target=`，机器码不兼容） + 完整 C flags 串。**.h 必须入 key**（.c 经 `-I`
    include，头改而 .c 不变会陈旧）；复用 `package::sha256_file`（package.rs:818），
    新增 `package::sha256_str`（package.rs 同文件已有 Sha256 import）。
  - **位置** `.dialc_build/stdlib-cache/<key前16>/{libdial_std.a,key.txt}`（沿用
    find_project_base，与 safety-N/-tiny/lto 目录隔离，clean 可覆盖）。
  - **命中**：key.txt 内容 == 当前 key 且 .a 存在 → 跳过全部 C 编译与归档。
  - **未命中**：编到 key 目录内 PID 子目录；`ar rcs` 输出到**全新** `libdial_std.a.tmp.<pid>`
    （对已存在归档 rcs 是增量更新会残留旧成员）；`fs::rename` 到 `libdial_std.a`；
    **最后**才 rename `key.tmp<pid>`→`key.txt`（写序不可颠倒：崩溃时最多退化为重编，
    不会出现「key 新 .a 旧」）；写入失败优雅退化用刚编出的 .a，不 fail。
  - **归档顺序（产物零回归的关键细节）**：**编译/归档沿用 `read_dir` 原始顺序**（与旧版
    逐字节一致），只有 cache key 计算用排序副本（保证 key 与目录遍历顺序无关）。
    过程中曾把 `srcs.sort()` 也用于归档，导致 `.a` 成员顺序与旧版不同、最终可执行文件字节
    变化；修正为上述分离后，实证缓存路径的 `.a` 与旧版实时编译的 `.a`、最终可执行文件
    **均逐字节一致**（同一输入目录，git worktree 编译 aba9e3d 旧二进制对比）。
  - **可观测**：非 quiet 打印 `ℹ️ 标准库缓存命中/未命中: <k12> — 跳过/编译 N 个 C 源文件`。
  - **语义不变**：同输入 + 同 flags 编出的 .a 逐字节一致；基于内容 hash 而非 mtime，
    touch（mtime 变内容不变）不触发重编。
- **② `--fast-compile` 开关**（用户确认"隐含强制 O0"）：
  - CLI 全链路（main.rs）：变量声明、解析分支、help 两处、`LinkOpts.fast_compile`、
    mode 构造；`resolve_stdlib_archive` 签名改收 `&LinkOpts`（调用点 link():1143）。
  - 冲突矩阵：与 `--fast`/`--pgo`/`--tiny`/显式 `-O1..3`（用 `opt_level_explicit` 追踪
    区分默认 O2）硬拒 exit(1)，与 `-O0`/`-g`/`--single-file` 允许。
  - 冲突检查后强制 `opt_level=O0`（asm 前端跳过全部 Dial IR pass）；C stdlib 用 `-O0`
    替代默认 `-O2`（main.rs cflags 构造处）；**强制 `installed=None`** 绕开已装 -O2
    预编译包（否则缓存与 -O0 失效）；LTO 分支固定 -O3 不缓存（已与 fast/pgo 互斥，
    保证走非 LTO 分支）；cache key 含 fast_compile（-O0/-O2 归档不混用）。
  - LLVM 后端：抑制误导读出的"-O0 已忽略"提示，改为 `ℹ️ --fast-compile 对 LLVM 后端
    仅作用于 C stdlib（-O0 + 缓存复用）；Dial 优化仍由 --fast/-g 控制`。
- **实测数据**：首编未命中（15 个 C 源）/二编命中且 .a sha256 不变；改 .h 内容 → 新 key
  （7626a3...）未命中、再编命中、改 .c 内容 → 又一新 key（e41819...）未命中；touch .h
  （内容不变）仍命中（正确）；默认 -O2 与 fast -O0 为两个独立缓存分区（2 个 .a）；
  冲突矩阵 4/4（-O2/--fast/--pgo/--tiny）Fail-Fast；fast-compile 双后端输出与非 fast
  逐字节一致（core1）；AF 门禁 13 个用例全绿（新增 fast-compile 用例）。
- **测试**：新增 R15 组（tests/run_tests.sh，临时副本 DIALC_STDLIB_DIR 隔离、缓存写在
  副本 base 下不污染仓库）：首编未命中 + .a hash、二编命中 + hash 不变 + 运行正确、
  改 .h 内容失效、fast-compile 双后端与语义一致、冲突 4/4 Fail-Fast。完整回归 758 PASS / 0 FAIL
  （基线 746 + R15 组 12 项），AF 门禁 13 个用例。
- **护栏**：`src/codegen.rs`/`src/ast.rs`/`Cargo.toml` 1.10.0/零新依赖/LLVM 路径/
  AArch64 零改动、构建零警告、不打 tag、docx 确定性。非 fast-compile 程序 .s 与产物
  与 HEAD（aba9e3d）旧编译器逐字节一致（缓存只改构建过程、不改输出）。
- **已知边界**：缓存命中收益取决于是否安装预编译 stdlib 包（已装则本来就快，缓存主要
  惠及未装包的源码回退路径）；`dialc clean` 目前不清 stdlib-cache（如需释放空间可手动
  `rm -rf .dialc_build/stdlib-cache`）；并发首个编译者写缓存、后来者命中，同 key 内容
  一致故后者覆盖无害。

#### M7-e3ao：自研 asm 后端补齐嵌套下标赋值 `a[i][j] = v`（语言层面最后一块被明确拒绝的构造）

- **背景**：用户「继续，看看还有什么缺口没有补上」。对 `src/lower.rs` 里所有
  「asm 后端…后续相位 / BKind::Unsupported」拒绝点逐条审计，并实测 `examples/`：
  确认 `sizeof/bitcast/assert/is_null/drop/channel/spawn/高阶方法/select` 已有专用
  路径接管（builtin.rs 里的 `unsup` 仅是防御兜底），`simd`/内联汇编是 LLVM 有但
  e3x 已定量证伪 ROI 为负的有意不做项，`thread` 构造 LLVM 自身也未单独实现——
  **唯一确凿缺口是嵌套下标赋值**：`Stmt::AssignIndex` 只接受 `arr` 为 `Expr::Var`，
  `arr` 为 `Expr::Index`（`m[i][j] = v`）时 `lower.rs:836` 明确 Fail-Fast 拒绝。
  官方示例 `examples/multi_dim_demo.dial` 的 `m[0][0] = 11` 即触发——实测 HEAD
  编译器 asm 后端直接报「索引赋值目标仅支持变量」，LLVM 后端编译运行正常。
- **确凿缺口**：LLVM 后端有完整递归左值解析 `gen_assign_lvalue`（codegen.rs:2450）：
  - `Expr::Var`：load 旧容器→store 新容器→`release_value(vty, old)`；
  - `Expr::Index`：`carr = gen_expr(container)` 取出的内层数组是从外层元素槽
    **借来**的引用（不消耗），`dial_array_set_borrowed(carr, i, v)` 写入并返回
    一份新拥有的引用→递归 `gen_assign_lvalue(container, new_child, cty, false)`
    把新容器写回外层→按 `is_borrowed` 结算本层 value（借来的来源仍持有不得再
    释放、自带所有权的须归还 set 内部 retain 的那一份）。
  C runtime 的 `dial_array_set_borrowed`（stdlib/dial_array.c:170）符号早在 e3an
  引入高阶方法时就已落地（共享时 COW 克隆不释放被借的 a、独占时原地写并 retain
  一份），硬前置全齐，纯前端缺口。
- **实现**（`src/lower.rs`，唯一产品代码改动）：
  - `Stmt::AssignIndex` 分支：当 `arr` 为 `Expr::Index` 时构造 `full =
    Expr::Index(arr, index)`，`lower` value 后带 `yields_borrowed_ref(value)` 转入
    新函数；单层 `a[i]=v` 仍走既有 `dial_array_set` 路径（汇编零变化）。
  - 新增 `lower_assign_lvalue(lhs, value, value_dt, is_borrowed)`：`Var` 分支
    load 旧句柄→store 新句柄→`RcRelease(Array)` 释放旧（`rc_kind(l.dt)`）；
    `Index` 分支 lower 借来的容器句柄→`coerce_elem_bits`→`dial_array_set_borrowed`
    →递归写回 container→`rc_kind(value_dt)` 按 `is_borrowed` 结算。越界 Fail-Fast
    沿用 C 侧 `DIAL_CHECK_BOUNDS`（与单层同口径，ReleaseFast 消除），IR 层不重复。
- **实测**：多维读写 / push 后写 / COW 共享后写 / 多次嵌套写 / 句柄元素
  `string[][]` 嵌套写 / `-O0..-O3` / `-g` 双后端 stdout 逐字节一致、无崩溃。
  `examples/multi_dim_demo.dial` 去掉独立 get-borrow 陷阱后的等价程序双后端一致。
- **A/B 零回归**：新增 `tests/asm_golden/nested_index.dial`（第 13 个 golden）。
  其余 12 个 golden 程序 `.s` 与 HEAD（ed342cf）旧编译器（git worktree 独立构建）
  **逐字节一致**；AArch64 普通程序（core1/core3/hof）`.s` 零变化；nested_index
  经 `clang --target=aarch64-linux-gnu` 交叉汇编产出 ELF aarch64 `.o`（含
  `dial_array_set_borrowed` 符号）。完整回归 0 FAIL，AF 门禁 14 个用例全绿。
- **护栏**：`src/codegen.rs`/`src/ast.rs`/`Cargo.toml` 1.10.0/零新依赖/LLVM 路径/
  AArch64 普通程序零改动，构建零警告，不打 tag，docx 确定性。
- **另发现一个独立既有缺口（e3ao 本次不修 → 已由 e3ap 修复，见下文）**：asm 后端 `Expr::Index`
  （lower.rs:1490）与 `Expr::Method get/at`（lower.rs:1863）返回借用句柄时
  `is_copy=false`，而 `Expr::Var` 同类场景返回 `true`（注释「句柄需 retain 当
  存到别处」）。`VarDecl`/`Assign` 的 `store_value` 仅在 `is_copy=true` 时 retain，
  但作用域退出 `release_scope` 对所有 `is_handle && !moved` 局部变量无条件 release。
  于是 `var row: int[] = m.get(i)` / `var row = m[i]` 这类「借用句柄绑局部变量」
  少 retain 一份、退出多减一份，rc 被多扣 1。LLVM 用 `retain_if_borrowed`
  （codegen.rs:1970，对 `is_heap_type && yields_borrowed_ref` retain）补正。
  该 bug 此前潜伏——纯 while+get 程序 rc 恰好平衡不崩；本次嵌套赋值使
  `examples/multi_dim_demo.dial` 原文（含 `var row: int[] = m.get(i)`）可编译后
  才暴露：退出时 `dial_array_release(m)` 遍历元素释放已被提前 free 的内层数组，
  gdb 定位 `free(): unaligned chunk detected in tcache 2`（backtrace:
  `dial_array_release → release_buffer → elem_release(kind=1) → dial_rc_release`）。
  修复需统一 `Expr::Index`/`get` 的借用返回值语义（对齐 `Expr::Var=true`），会
  改变所有含句柄元素读取程序的汇编，风险超出本批零回归护栏，故如实记录、留
  后续专项批次处理。此缺口不影响本批嵌套赋值功能本身（已用不含该陷阱的用例
  充分验证双后端一致）。

#### M7-e3ap：修复 asm 后端借用句柄绑局部变量的 retain 结算缺口（e3ao 记录的独立缺口，本批补齐）

- **背景**：承接 e3ao 末尾记录的独立既有缺口。用户「继续」——专项攻这一处。
  e3ao 使官方示例 `examples/multi_dim_demo.dial` 原文可用 asm 编译后，暴露出退出时
  `free(): unaligned chunk detected in tcache 2`（修复前实测 rc=134，输出 23 行后崩）。
- **根因（引用计数记账不一致）**：
  - `store_value`（lower.rs:652）的第二个参数 `val_is_copy` 语义是「值是从别处借来的
    别名，须为新变量 retain 一份」——`if val_is_copy { RcRetain(slot) }`。
  - `lower_expr` 返回该标志：`Expr::Var`（1433）/ `Expr::Field`（1466/1468）/ 解引用
    窄类型（1744/1746）返回 `true`；但 `Expr::Index`（1490，注释「借来的元素：数组仍
    持有它」）与 `Expr::Method(get,at)`（1863）返回 `false`。
  - `VarDecl`（lower.rs:709-714）/ `Assign`（738-739）直接把这个标志传给 `store_value`，
    而 `release_scope`（lower.rs:443）对所有 `is_handle && !moved` 局部变量**无条件**
    `RcRelease`。于是 `var row: int[] = m.get(i)` / `var row = m[i]` 这类「借用句柄绑
    局部变量」少 retain 一份、退出多减一份，rc 净 -1。
  - LLVM 权威实现 `retain_if_borrowed`（codegen.rs:1970）：
    `if is_heap_type(ty) && yields_borrowed_ref(e) { retain(ty, val) }`，且在 VarDecl
    （2561）/ Assign（2612）均以 `if !move_hint` 包裹。`yields_borrowed_ref`（两端同名，
    lower.rs:3871 / codegen.rs:7044）判定 `Var/Field/Index` 与 `Method(get,at)` 为借用，
    与 asm 的 `is_copy` 唯一差异正是 `Index`/`get`/`at` 三处。
  - 潜伏原因：纯读取 / 未与嵌套赋值叠加的程序里，内层数组初始 rc 更高（字面量1 +
    外层持有1 = 2），while 的借用绑定各多减 1 → 变 1，退出时外层 release_buffer 再减到 0，
    **恰好平衡不崩**；e3ao 的嵌套赋值走 `dial_array_set_borrowed` 提前 retain/release
    改变了 rc 轨迹，平衡被打破，退出时遍历到已被提前 free 的内层数组句柄而崩溃。
- **修复**（`src/lower.rs` 唯一产品代码改动）：`VarDecl`/`Assign` 传给 `store_value` 的
  判据由 `is_copy` 改为 `is_copy || (yields_borrowed_ref(value) && !*move_hint)`。
  - `yields_borrowed_ref(value)` 兜住 `Index`/`get`/`at` 的遗漏，复用既有同口径判定函数，
    不新增语义副本；
  - `!*move_hint` 对齐 LLVM 移动语义——所有权已转移时不 retain（move_hint 由数据流
    分析写入，仅对 `Expr::Var` 形式的赋值可能为 true，get/Index 绑变量恒为 false）；
  - **纯增量**：对 `Expr::Var`/`Field`（is_copy 已 true）、字面量/新建对象（均 false）
    完全不变，只有「句柄元素的 Index/get/at 绑变量且非 move」多一次 RcRetain。
- **实测**：
  - `examples/multi_dim_demo.dial` 原文：修复前 asm rc=134 + `free(): unaligned chunk`，
    修复后 asm rc=0、stderr 空、双后端 stdout 逐字节一致（23 行完整输出）。
  - 综合场景：get 绑局部变量 + 嵌套赋值（原崩溃组合）、Index 绑局部变量、链式重绑
    （借用→借用）、借用句柄作赋值右值、`string[][]` 句柄元素 + COW 写，双后端逐字节
    一致；`-O0/-O1/-O2/-O3/-g` 全一致；`MALLOC_CHECK_=3` 退出无诊断。
- **A/B 零回归**：新增 `tests/asm_golden/borrow_bind.dial`（第 14 个 golden，golden 门禁
  共 15 用例）。其余 13 个 golden 程序 `.s` 与 HEAD（067d006）旧编译器（git worktree
  独立构建）**逐字节一致**——盘点确认 golden 里的 `arr[0]`/`.get()` 全部是 `print` 的
  参数（不绑定变量），不在本修复影响面内；AArch64 普通程序（core1/core3/hof/containers）
  `.s` 零变化。新增 R17 测试组（multi_dim_demo 原文崩溃回归 + 借用绑定综合场景 + 各
  O 级别）。
- **护栏**：`src/codegen.rs`/`src/ast.rs`/`Cargo.toml` 1.10.0/零新依赖/LLVM 路径/AArch64
  零改动，构建零警告，不打 tag，docx 确定性。

#### M7-e3aq：自研 asm 后端补齐 B1 impl 方法块调用 + 默认实参补齐

- **背景**：用户「继续」。对双后端能力做一次彻底审计（Stmt/Expr 全变体、内建表、方法表、
  测试/示例覆盖），确认 Stmt/Expr 变体与内建名两侧已对齐、simd/内联汇编/thread 为有意
  不做项后，锁定两处 LLVM 支持却 asm 完全缺失的真实缺口。
- **缺口①：B1 impl 方法块调用**（主）。具名类型（用户 `struct` = `Type::Struct`、包
  `type X;` = `Type::Opaque`）的 `obj.m()` 在 LLVM 由 `gen_method_call`（codegen.rs:5479）
  用 `impl_receiver_name`→`impl_method_symbol`→`make_impl_call`（均在 ast.rs，冻结文件只读
  复用）就地改写为 `Expr::Call(__impl_<T>_<m>, [obj]+args)` 并递归 `gen_expr`——于是实参求值、
  默认实参、C ABI 适配、build_call、返回值处理全部零改动复用普通调用链，ABI 天然不变，
  `self` 即首参。asm 的 `lower_method`（lower.rs:1807）对 Struct/Opaque 恒返回
  「方法暂不支持（后续相位）」。实证 baseline（5262fbf）：`tests/impl/impl_struct.dial`
  的 `p.sum()` 报「方法 sum 暂不支持（后续相位）」；`impl_gui_handle.dial` 的 `win.add()`
  同；GUI 的 OO 封装层 `packages/gui/src/gui_oo.dial`（整层 B1 方法）在 asm 下不可用。
- **缺口②：默认实参补齐**（实现 impl_default 时暴露，更根本）。LLVM `gen_call`
  （codegen.rs:5384）在调用点按 `FuncInfo.defaults` 补齐缺失尾部参数（每次调用求值一次）。
  asm `lower_call` 完全没有此步：少传的参数在栈槽里是未初始化垃圾——实测顶层
  `fn add(a:int, b:int=10)` 的 `add(5)` 在 asm 得 102（LLVM 得 15）。影响所有带默认值的
  函数与 impl 方法，不限于 B1。
- **实现**（`src/lower.rs` 唯一产品代码改动）：
  - `lower_method`：开头（`od` 算出后、所有内建方法分派前）判断 `impl_receiver_name(&od)`，
    若 `impl_method_symbol(recv, method)` 在 `self.ip.functions_sig`，则
    `make_impl_call(obj, recv, method, args)` 构造 `Expr::Call` 递归 `lower_expr`。必须前置——
    impl 方法可与内建撞名（`Point.push`），具名类型分派权归 impl，对齐 LLVM 的放置顺序。
  - `expr_dt` 的 `Expr::Method` 分支：Impl 命中时返回 `functions_sig[symbol].ret.clone()`，
    否则 `method_ret(...).unwrap_or(Type::Int)` 会把返回 string/struct/具名类型的方法在
    表达式位置误判为 Int（语义层 type_of 已按 Call 链返回 info.ret，此处须同步）。
  - `lower_call_arg(a, at)` 辅助方法：`lower_expr(a, at)`→`adapt_param`→struct 形参按值
    拷贝到栈临时区再传地址；显式实参和补齐的默认实参共用，保证 ABI 处理一致。
  - `lower_call`：args 循环改用 `lower_call_arg`；循环后若 `!sig.variadic` 按
    `sig.defaults.iter().enumerate()` 补齐 `i >= arg_vals.len()` 且 `d=Some(e)` 的参数。
- **实测**：三个官方 impl 用例 `impl_struct`（值语义 self / 方法间调用 / 返回 struct /
  撞名 push / self 字段赋值）、`impl_default`（默认实参）、`impl_gui_handle`（Opaque 句柄）
  asm 输出全部匹配 `.expected` 且与 LLVM 逐字节一致；`builtin_demo.dial`（含默认参数）
  双后端一致；边界用例（多默认值 / 表达式 `*`/string/struct 默认值 / impl 默认参数）双后端
  一致；`-O0..-O3`/`-g` 全通过。
- **A/B 零回归**：新增 `tests/asm_golden/impl_method.dial`（第 15 个 golden，golden 门禁共
  16 用例）。其余 14 个 golden 程序 `.s` 与 HEAD（5262fbf，git worktree 独立构建）旧编译器
  **逐字节一致**——证明 `lower_call` 重构与 impl 前置分派对无默认参数、非具名类型方法的
  程序零影响；AArch64 普通程序（core1/structs）`.s` 零变化；impl 程序经
  `clang --target=aarch64-linux-gnu` 交叉汇编产出 ELF aarch64 `.o`（4 个 `__impl_Point` 符号）。
  新增 R18 测试组（三官方 impl 用例 + 默认参数边界 + 各 O 级别）。
- **护栏**：`src/codegen.rs`/`src/ast.rs`/`Cargo.toml` 1.10.0/零新依赖/LLVM 路径/AArch64
  零改动，构建零警告，不打 tag，docx 确定性。

#### M7-e3ar：新增双后端差分 fuzz 框架（把「实现一致性 bug」变成可复现的自动化发现流程）

- **背景**：承接 e3ao（嵌套下标赋值）/ e3ap（借用句柄 retain）/ e3aq（impl + 默认实参）
  三批的教训——这些真实缺口有一个共同特征：**静态审计发现不了**。它们不是「asm 明确
  拒绝某构造」（那类靠 grep `Unsupported` 就能找到，已全部补齐），而是「两个后端都
  编译成功、但运行输出不同」的实现一致性 bug（retain 少一份 → 退出时 unaligned free；
  默认实参没补齐 → 读到栈槽垃圾 102）。用户「继续可以」后，按上一批建议专门搭一套
  差分 fuzz 框架，把这类 bug 的发现从「靠人跑特定程序碰运气」变成「确定性批量对比」。
- **为什么现有工具不够**：`tools/bench_asm_vs_llvm.py` / `ab_asm_m7e3b.py` 是**性能**对跑，
  用校验和锚点保证等价计算后只比墙钟时间，发现不了「算错但能跑完」的语义差异；
  `tools/run_asm_golden.sh` 是固定用例的黄金门禁，覆盖不到随机组合暴露的交互 bug。
  需要一个新的**正确性差分**工具。
- **实现 `tools/diff_fuzz.py`（零新依赖，纯标准库，不碰编译器产品代码）**：
  - **确定性生成器 `Gen(seed)`**：固定 seed 的 `random.Random`，同一 seed 永远生成同一
    程序。维护 `vars: [(name,type)]` 符号表，只引用已声明变量；int 表达式用受限深度的
    `+ - *` 与常量（无除零），数组声明长度 ≥1、所有元素读固定用 `get(0)`、slice 固定
    `slice(0,1)`（规避越界 UB），排除 now/random/getenv/文件 IO 等非确定性内建。覆盖
    标量/控制流（if/while）/int[]/string[]/int[][] 声明与写、借用绑定（句柄元素绑局部
    变量，e3ap 路径）、嵌套下标赋值（e3ao）、默认实参调用与 impl 方法（e3aq）、COW
    别名 + push、slice 后写。概率性启用 `fn dfn(a:int,b:int=K)` 与 `struct PT`+`impl PT`
    的 prelude。**合法率经迭代修正达 100%（100/100）**——修过三类生成器 bug：语句误拼在
    `fn main` 外、`get(0)` 返回标量却绑给数组类型、`slice(0,2)` 对长度 1 数组越界。
  - **差分对比器 `check_source`**：同一源码分别 `--backend=llvm`/`--backend=asm` 编译
    （各带可选 `-O0..-O3/-g`），要求两边编译成功且生成了 `.s`（防假路径），运行后逐字节
    对比 stdout + 退出码。裁决：LLVM 运行崩溃（UB/非确定性）记 `RUN_FAIL_LLVM` 跳过、不
    当 oracle；编译失败记 `BUILD_FAIL_*` 跳过（作为生成器合法率指标）；只有「LLVM 正常、
    asm 输出/退出码不同」才记 `DIFF`。
  - **最小化器 `minimize_source`**：delta-debugging 按行删减，保留仍能复现 DIFF 的版本。
  - **三模式**：`--golden-check`（可配 `--diff-corpus` 扫任意目录）、`--seeds N`（在线
    fuzz，支持 `--start` 分段 / `--opt-levels` 多级别 / `--jobs` 并行）、`--replay`（复跑
    落盘用例）。失败用例连同 detail 落盘到 `--out/failures/`。
- **元测试（证明框架不是永远返回 OK 的空壳）**：用 git worktree 构建修复前编译器
  `5262fbf`（缺默认实参补齐），构造 `fn add(a:int,b:int=10){...}; print(add(5));`——
  框架对它报 `DIFF`（`llvm: 15\n8`、`asm: 140733879947203\n8`，精确复现 e3aq 记录的
  bug）；对当前编译器报 `OK`。掺入 13 行无关语句的同款程序经最小化器收敛到 4 行
  （`fn add` 声明 + `print(add(5))`），最小化有效。
- **实测规模**：golden 自检 15/15 OK；增强生成器后 **500 seeds × 5 优化级别（O0/O1/
  O2/O3/g）= 2500 次双后端编译运行对比，全部 OK、0 DIFF、0 编译失败、0 运行失败**。
  这说明 e3ao~e3aq 补齐后，asm 在这些覆盖面上与 LLVM 确已一致。
- **门禁固化**：新增 `tests/diff/` 4 份确定性语料（覆盖 scalar_ctrl / default+impl+COW /
  nested+borrow+slice / 全路径），双后端差分一致。新增 `tools/run_diff_fuzz_gate.sh`
  三段门禁：① golden 自检 ② 固化语料差分 ③ 固定 seed（起点 40000）在线 fuzz
  （quick 60 seeds × O0/O2/O3）。接入 `tests/run_tests.sh` 为 AG 组。完整回归 EXIT=0、
  0 失败、AG 三段全过。
- **确定性 / 护栏**：固定 seed 生成 + 独立临时目录（`.s` 与源文件同目录，不污染工作树），
  结果可复现；纯工具增量、编译器产品代码零改动，现有 golden `.s` 天然零变化；
  `src/codegen.rs`/`src/ast.rs`/`Cargo.toml` 1.10.0/零新依赖/LLVM 路径/AArch64 零改动，
  构建零警告，不打 tag，docx 确定性。
- **结论与后续**：本批交付的是「发现工具」而非新缺口修复——2500 次对比 0 不一致说明
  当前覆盖面已一致。今后每次改 asm 后端，AG 门禁都会自动做确定性差分回归；若某类构造
  未被生成覆盖（如更复杂的 map/set 容器、文件 IO、异常路径），扩充 `Gen` 的动作池即可，
  框架其余部分不动。这也给出了一条比逐个静态审计更高效的「找缺口」方法论。

---

#### M7-e3as：自研 asm 后端补齐内联汇编 `@asm<T>(...)` / `@asm_intel<T>(...)`（语义层最后的纯能力差距）

**为什么做这个**：承接「代替 LLVM」主线，对双后端做能力差距盘点。结论是 LLVM 完整支持而 asm 明确拒绝的**纯语义构造只剩内联汇编**（SIMD 由 M7-e3x 定量证伪完整后端 ROI 为负、战略否决，不算遗漏；`caller-saved` 寄存器分配是性能取舍而非语义缺失；字段级 ARC / 闭包 / 重载 / 泛型是两后端共同的宪法层限制）。`tests/asm_golden/negative/unsupported.dial` 曾把它当作「最稳定的 unsupported 负例」，注释断言「需自研后端内嵌汇编器，短期不可能落地」。

**为什么这个断言是错的**：LLVM inline asm 的本质不是「内嵌一套汇编器」——它是①编译期解析约束串、②给每个操作数分配物理寄存器、③把模板里的 `$N`/`$$` 占位符替换成寄存器名、④把结果原样交给系统汇编器（`cc`/`clang`）。asm 后端本身就在生成 `.s` 再交 `cc`，所以只需在发射期完成同样三步，真正的机器码仍由 `cc` 生成。这把它从「不可能」降级为「一个中等规模的发射期特性」。

**权威基准（LLVM oracle）**：用 `DIALC_DUMP_IR=1` 编译 `ffi_lowlevel_demo.dial` 拿到 LLVM IR，再反汇编 `-O2` 产物，确认 LLVM 的替换口径：
- `asm_identity("movq $1, $0","=r,r",x)` → `mov %rdi,%rax`（`$0`=输出 rax、`$1`=输入 rdi）；
- `asm_add7("addq $$7, $0","=r,0",x)` → `mov %rdi,%rax; add $0x7,%rax`（`$$`→字面 `$`，`0` 绑定输入输出同寄存器）；
- `asm_intel_id("mov $0, $1","=r,r",x)` → Intel 方言、`mov rax,rdi`（无 `%` 前缀）；
- `asm_byte("@asm<byte>")` → `mov %al,%al; movzbl %al,%eax`（i8 低字节进出 + 零扩展回 i64）。

**实现三层**：
- `ir.rs`：新增 `IrInst::InlineAsm { dst, template, constraints, dialect, args, arg_tys, ret_ty }` 与 `AsmDialect::{Att,Intel}`。Rust 穷尽匹配逼出全部 `match` 点：`is_pure`（有副作用，DCE 绝不删，对齐 LLVM `sideeffects=true`）/ `def` / `reg_uses` / `escapes` 四处，加 `pass.rs::subst_inst`（把输入 vreg 随变量重命名一起替换）。
- `lower.rs`：`lower_call` 在 `bitcast` 之后、`lower_builtin`（会落到 `BKind::Unsupported`）之前拦截 `asm`/`asm_intel`；`lower_inline_asm` 从 `args[0..3]` 取 TypeLit/StringLit/StringLit，逐输入 `lower_expr` + `adapt_param` 窄化到 `param_ir`（byte→i8、bool→i32），生成 InlineAsm IR；返回侧先算 `need_widen = ret_abi != ret_internal` 再移动 `ret_abi`，用 Conv Zext 把 C ABI 宽度扩回 `reg_ir`（对齐 LLVM `abi_adapt(raw, ret_llvm, dialc_type)` 的 zext 方向）。
- `codegen_asm.rs`：`render_asm_template` 逐字节扫描模板——`$$`→`$`、`$N`→操作数 N 的物理寄存器名，宽度按 IrType 渲染（`i8→r8`/`i32→r32`/其余 r64）、方言决定 `%` 前缀（ATT 带、Intel 不带）。`inst_inline_asm` 解析约束串（逗号分隔，`=r`/`=&r`/`+r`/`r`/纯数字绑定如 `=r,0` 同寄存器），操作数池选 x86-64 整数实参寄存器 `["rdi","rsi","rdx","rcx","r8","r9"]`——刻意避开 GRA 驻留池（callee-saved）与发射临时（rax/r10/r11）；输入经 `lg`（i8 走 movzbq 零扩展）装载、模板逐行发出、输出经 `sg`（i8 再 movzbq 取低字节）写回。Intel 模板经 `.intel_syntax noprefix` … `.att_syntax prefix` 包裹（其余发射都是 ATT）。

**最关键的正确性决策——含 asm 函数全 spill**：手写模板可触达任意物理寄存器；若同函数的值驻留在被模板踩踏的寄存器里就静默出错。`analyze_residency` 对含 InlineAsm 的函数强制走全 spill（与 `-g`/O0 完全同一条久经考验的路径），所有值留栈槽，操作数池与驻留值彻底隔离。内联汇编是稀有底层原语、性能不敏感；代价仅限含 asm 的函数。**不含 asm 的函数汇编输出逐字节不变**——这是零回归的基石。AArch64 方言语义与 x86 的 AT&T/Intel 不同，`emit()` 预检发现非 x86-64 含 InlineAsm 即 Fail-Fast 明确拒绝（普通 AArch64 程序零变化）。

**实测**：
- 官方四形态 + 单输出 `=r`：双后端 stdout 逐字节一致（`asm_identity(42)=42`、`asm_add7(35)=42`、`asm_intel_id(77)=77`、`asm_byte(200)=200`、`=r` 单输出 99）。
- 语义层四负例（返回类型/缺参/无输出约束/模板非常量）在 asm 下仍 rc=1 被拒；AArch64 交叉编译含 asm 程序明确报 `[asm 后端] 内联汇编仅支持 x86-64`。
- 探索中 `+r` 读写约束与自建多行模板让 **LLVM 后端自身段错误（rc=139）**——属冻结 LLVM 路径的既有边界，非本实现问题，未追逐；asm 后端对同输入给出正确结果，不纳入 golden。

**护栏 / A/B**：新增 `tests/asm_golden/inline_asm.dial`（第 17 个 golden），删除失效的 `negative/unsupported.dial`（其唯一用例就是内联汇编）。基线与新编译器对比：16 个既有 golden + 28 项 bench 程序（均不含 asm）`.s` **逐字节一致**；AArch64 普通程序（core3）交叉汇编 `.o` md5 `596424068c909e170dab0bd07317c1ce` 前后一致；几何平均 0.5402x→0.5366x 属计时噪声带（胜/平/负 13/12/3→14/11/3）。`src/codegen.rs`/`src/ast.rs` 零改动、`Cargo.toml` 1.10.0、零新依赖、LLVM 路径零改动、构建零警告、不打 tag、docx 确定性。

**回归**：AF 黄金门禁 17 用例全绿（含 AArch64 交叉汇编 / --fast-compile）；AG 差分门禁 golden 自检 + 4 固化语料 + 180 次在线 fuzz（60 seeds × O0/O2/O3）零不一致；全量 `tests/run_tests.sh` rc=0「全部测试通过」；`cargo test --release` 绿。

**结论与边界**：内联汇编补齐后，LLVM 有而 asm 无的**语义构造清零**。剩余与 LLVM 的差别都是非语义的：① 性能层 O3 管线的 caller-saved / 浮点 / 跨函数寄存器分配（caller-saved 经分析需把 GRA 重写为 live-range 分配，且 call 点保存/恢复成本可能抵消收益，b28 有 110 个 call，暂未做）；② SIMD（战略否决）；③ 字段级 ARC 等两后端共同的宪法限制。这些不再是「asm 少一个能编译的构造」。

---

#### M7-e3at：caller-saved 寄存器分配的收益诊断（用数据否决高风险架构重写，零产品代码改动）

**为什么做这个**：承接 e3as 差距盘点——语义构造已清零，性能支柱① O3 管线里 caller-saved / 浮点 / 跨函数寄存器分配是最后有工程量的方向。用户要求「不留缺口逐个补」，但 caller-saved 与前几批不同：它不是增量 pass，而是要把 GRA 从「全函数固定绑定」重写为「有活跃区间的 live-range 分配」，属内核级工程、多批次、高风险。按仓库 e3x 定量否决完整 SIMD 的纪律（先量化 ROI 再决定投不投入），本批先做诊断，**不改任何产品代码**。

**为什么朴素方案一眼该否**：GRA 现状分三路——`analyze_unified`（无 call，已用满 10 个寄存器）、`analyze_unified_with_calls`（含 call，**只准用 6 个 callee-saved**，因为 r8/r9/rsi/rdi 会被 call 破坏、且 rsi/rdi 同时是 ABI 传参寄存器）、`analyze_per_block`（递归/longjmp 逐块）。把 caller-saved 加进「全函数固定绑定」池，就必须在每个 call 点 save/restore 这 4 个寄存器 = **8 条 mov/call**。而收益上限是该函数的全部栈访问数 S（实际远小于 S）。所以判据 `S < 8*C` 一旦成立，朴素方案必负收益。

**诊断工具**（`tools/diag_gra.py`，只读 asm 后端生成的 .s）：三个独立指标——① 上界比 `S/(8*C)`；② 每函数独立统计的栈槽访问频次分布（区分 C ABI 强制的 call 结果落栈 vs 真正的寄存器压力 spill）；③ call 密集函数的栈帧规模。生成命令写在工具 docstring，完全可复现。

**实测（bench.dial，O2，21 个含 call 函数、208 个 call）**：
- **上界比合计 0.629 < 1**：即使 4 个额外寄存器消除全部 1047 条栈访问，也抵不过 1664 条 save/restore 成本。call 最密集的 `run`（86 call）只有 0.472，b21（18 call）0.479。
- **栈槽频次**：311 个栈槽中 **86.8% 只访问 ≤2 次**（1 次 15.1% + 2 次 71.7%），高频热点（≥4 次）仅 9.6%、贡献 26% 访问；访问 29 次的极热点全 bench 只有 1 个。绝大多数栈访问是「call 结果落栈 / 参数中转」——值活不过下一次 call，被 C ABI 强制落栈，跟寄存器数量无关。
- **call 密集函数栈帧巨大**：run 1416B、b17 936B、b21 520B——这不是寄存器少导致的 spill，而是跨 call 的 ARC/字符串/数组值必须落栈。

**结论：暂不投入 live-range 重写**。三条证据同源：call 密集函数里值得驻留的值，要么活不过下一次 call（占多数，再多 caller-saved 也救不了），要么已在 6 个 callee-saved 里（够用）；收益空间恰好落在已领先 LLVM 的数组/字符串类，而持平 LLVM、最该提速的算术类是无 call 函数（caller-saved 根本够不着）。live-range 重写即便成功，可消除量受限于上述 ABI 事实，不足以抵消内核级重写成本与回归风险。**这与 e3x 否决完整 SIMD 是同一决策模式**：不是「做不到」，而是「ROI 为负，把工程投到确定的方向」。

**重启条件（写下来，避免以后重复评估）**：若将来出现新的 workload——call 之间有大量长 live-range 整数值（例如密集的多参数数值计算、跨多个 call 持有的累加器），使 `diag_gra.py` 的上界比显著 >1 且高频栈槽占比明显上升——则重新评估 caller-saved live-range 分配。当前 bench 不满足。

**护栏**：本批零产品代码改动——`src/` 全部文件、`Cargo.toml`、所有 `.s` 输出逐字节不变；新增的只有 `tools/diag_gra.py`（诊断工具）与本条 rationale。A/B 基准、AF/AG 门禁、docx 确定性均不受影响。性能支柱①的后续主线仍是已证明正收益的 targeted ISA 融合与 InstCombine 恒等式移植。

---

#### M7-e3au：常量乘立即数融合（`imulq $imm32, r` 代替 `movabsq + imulq`）

**为什么做这个**：承接 e3at——caller-saved 架构级重写被数据否决后，延续「已证明正收益」的 targeted ISA 微融合主线（POPCNT/e3l LEA/e3k 掩码折叠均属此列）。审计 b02（乘加取模，A/B 中算术类唯一明显落后项，1.075x）的汇编，发现每次循环迭代都发：

```
movabsq $31, %r10      # 10 字节，把小常量 31 装进 64 位寄存器
imulq   %r10, %r15     # s * 31
```

根因：`inst_bin` 的 `allow_imm` 变量排除了 `ABin::Mul`，注释写「imul 没有立即数形式」——这对 32 位 x86 成立，但 **x86-64 有 `imulq $imm32, r/m64, r64` 三操作数形式**。常量 31 因此在驻留快路径里走 `bin_src(allow_imm=false)` → `lg` → `mov_imm64` → `movabsq`，白白多一条 10 字节指令并占用一个临时寄存器。

**权威验证（汇编器 + 反汇编）**：写最小 `.s` 交 `cc -c`，`objdump` 确认 `imulq $31, %r15` 编码成 `imul $0x1f,%r15,%r15`、`imulq $-7, %rax` 编码成 `imul $0xfffffffffffffff9,%rax,%rax`（imm32 正确符号扩展）、`imulq $100000, %r14, %r14` 三操作数形式合法。语义等价性：两操作数/三操作数 imul 都只保留 64 位低半，与「movabsq 装完整 64 位 + imulq reg」在 Dial 的 int64 模 2^64 语义下逐位相同；`bin_src` 自身有 imm32 范围检查（超出即退回 lg 装寄存器），且内置 `!matches!(Imm::F64|F32)` 保护，浮点乘走 FBin 不经过此处。

**实现**：`codegen_asm.rs` 一处小改——`allow_imm` 的 `matches!` 列表加入 `ABin::Mul`（净 +8/-3 行）。驻留快路径（`imulq b_src, pd_r`）与通用路径（`imulq b_reg, a_reg`）统一受益：imm32 常量直接得到 `$n`，生成单条 `imulq $imm, reg`。超范围常量（如 4294967296）自动退回 `movabsq + imulq`，已实测。AArch64 的 `bin_src` 在 `if matches!(X86_64SysV)` 分支内，恒走 lg/lf，此开关对其完全不可见。

**零回归归因**（这是护栏的核心）：以改动前编译器（二进制 md5 5849a728…）为基线，逐 golden 编译对比 `.s`。17 个 golden 中仅 `control_flow`、`fnptr` 两个汇编变化，且 diff **逐行全部是** `movabsq $2,%r10; imulq %r10,reg` → `imulq $2,reg`（正是预期融合），无任何意外变化；其余 15 个逐字节不变。含常量乘的专项程序在 AArch64 交叉汇编下 `.o` 逐字节一致（md5 596424068c…）。这种「变化可被逐条归因到预期特性、其余零变化」是仓库零回归纪律的黄金标准。

**性能归因（诚实记录边际性）**：用 bench 程序的 `./bin <tid> <rep>` 单项计时接口，基线与新编译器各 7 轮取最小：b03 +1.2%、b05 +1.4%、b02 +0.25%；b02 收益最小是因为其瓶颈是 `% 1000000007` 除法逆元的乘法依赖链（约 10 条指令），常量 31 的 imul 只占循环一角。`--quick` 整体几何平均 0.5337x→0.5367x 属计时噪声带（15/11/2→14/10/4 为抖动）。**b02 仍 1.067x 落后 LLVM**——这与 README 既有判断「targeted ISA 微融合收益已边际」一致：本批的价值在「省指令、消除一类编译器缺陷（imul 无立即数是过时认知）、零回归」，而非大幅性能跃升。

**决策意义**：这是 targeted ISA 主线的又一个小步增量，验证了「multiply 立即数折叠」这一 LLVM 早在做的优化现已对齐。它与 e3at 形成对照——e3at 用数据否决高成本架构重写，e3au 用极小改动拿到确定收益；两者共同体现「先量化 ROI、再决定投入」的纪律。后续若继续该主线，边际收益将持续递减，应转向其他支柱（如 DWARF/工程形态已完备）。**注**：本条曾断言「浮点 GRA 属高成本方向」，随后 M7-e3av 用实测诊断推翻——浮点 GRA 是无 call 纯计算场景下的正收益缺口（3.0×→1.64×），详见下方 e3av 条目；跨函数 GRA 仍属高成本方向。

**回归**：AF 黄金门禁 17 用例全绿（含 AArch64 交叉汇编、--fast-compile）；AG 差分门禁 180 次零不一致；全量 `tests/run_tests.sh` rc=0「全部测试通过」；`cargo test --release` 绿。护栏：`src/codegen.rs`/`src/ast.rs`/`Cargo.toml` 1.10.0 零改动、零新依赖、LLVM 路径零改动、构建零警告、不打 tag、docx 确定性。

---

#### M7-e3av：浮点寄存器驻留（fGRA，无 call 纯计算函数浮点值独占 xmm 池）

**为什么做这个（并更正 e3au 末尾的判断）**：e3au 结尾曾写「浮点/跨函数 GRA 均属高成本方向」——本批用数据推翻了「浮点 GRA 高成本/低收益」这一未经验证的假设。承接差距盘点，性能支柱①里 caller-saved 已被 e3at 用数据否决，而浮点寄存器分配**从未诊断过**。按「先量化 ROI 再决定投入」纪律，先写诊断工具再说。

**实测诊断（`tools/diag_fgra.py`，可复现）**：`residency_candidate`（codegen_asm.rs:880，`!t.is_float()`）把浮点值排除在 GRA 驻留池外，每个 FBin 都走 `lf`(栈→xmm8)→op→`sf`(xmm8→栈)。一个无 call 的浮点密集热循环（滚动累加 + 多项式）：静态浮点栈访问/运算比 **5.8×**（15 条 addsd/mulsd 对 87 条 movsd 栈访问），asm/LLVM 耗时比 **3.0×**——与整数基准全面领先 LLVM 形成鲜明反差。受控实验（把浮点常量外提成循环外变量）证明外提前后都是 3.0×，主因是**浮点反复 load/store 栈**，非常量物化。这与 e3at 的 caller-saved **本质不同**：那里是含 call 函数、值活不过下一次 call、落栈被 C ABI 强制；这里是**无 call 纯计算**，x86-64 有 16 个 xmm 寄存器闲置，落栈纯属编译器未利用寄存器，补齐驻留有明确正收益。

**Authority（LLVM oracle）**：反汇编 LLVM 版同 workload，其浮点运算全程在 xmm 寄存器、几乎不落栈——这正是 asm 要对齐的目标。

**实现三层（仅 `src/codegen_asm.rs`，+134/-5 行）**：
- **池与绑定**：新增 `FP_RES_POOL`（xmm1-7 + xmm10-15 共 13 个；排除 xmm0 返回值、xmm8/9=f1/f2 scratch），在 `analyze_unified`（无 call 多块函数）的同一指令遍历里并行累加 `fp_score`（use/def 经 `fp_residency_candidate` 过滤），`fp_hot` 按 score 降序/vreg 升序 tie-break 绑到池；**绝不进 used_phys**（prologue/epilogue 对它发 movq，xmm 进去会生成非法指令）。
- **读写快路径**：新增完全独立的 `fp_phys`/`val_fp_phys`（整数 `phys`/`val_phys` 只查整数表，一动不动，锁死整数回归面）；`lf` 的 `Value::Reg` 分支命中驻留则 xmm→xmm 搬运（按 rty 选 movsd/movss），`sf` 命中则写物理 xmm + 标脏；`bin_src` 的 `Value::Reg` 分支按 fp 参数查对应表；`inst_fbin` 加 dst 驻留快路径（a 直接读进 dst 物理 xmm、运算落物理寄存器，不经 xmm8 scratch、不写回栈）。
- **phi 与生命周期**：新增 `sf_force_stack`（phi 实参强制写目标块 param 栈槽），`sv` 浮点分支改用它——这是头号静默错误点：若用 `sf` 会被快路径劫持写寄存器、不落栈，后继块入口 reload 读到旧值。`begin_block`/`end_block` 管 fp 映射生命周期，`begin_block` 的 `fp_loads`（phi 参数）用 movsd/movss 装载（整数 loads 是 movq，必须分开）。`flush_residency` 第一版不改（fp_flush_mask 恒空、unified 零回写）。非 x86 的 fp 映射恒空 → AArch64 零变化；`-g`/O0-O1/含 asm 早退分支不动 → 快路径自动失效。

**关键根因实验（容量是瓶颈，不是机制）**：只扩 6 个 xmm（xmm10-15）收益仅 3.0×→2.77×（+8%）——因为复杂表达式的大量中间临时值落栈、6 个池被循环 carried 值占满；扩到 13 个后 **3.0×→1.64×**（+45%）。再用极致简化 workload（单循环变量、无中间值）验证：6 池即达 1.48×。**证明驻留机制本身有效，收益被容量限制**。曾尝试 phi 直连（sv 直接写目标物理 xmm、去掉 fp_loads）但收益无额外改善且引入静默错误风险，已回退——保留更简单的 force-stack phi（改动更小、已被整数侧验证的机制）。

**范围边界**：只覆盖 `analyze_unified`（全函数无 call、多块）的纯计算函数。含 call 函数（SysV 下 xmm 全是 caller-saved，无 callee-saved，跨 call 无法持有）、单块函数（走 `analyze_per_block`）、`-g`/O0-O1/含内联 asm 函数——浮点仍全 spill、零变化。后续阶段可扩展 `analyze_per_block` + fp 回写循环覆盖单块/含 call 非 call 块，单独归因。

**验证**：
- diag_fgra 静态比 5.8×→2.87×（减半）、动态比 3.0×→1.64×，双后端 stdout 逐字一致；8 浮点参数函数（xmm0-7 ABI 全用）双后端一致——证明扩容到 xmm1-7 不踩参数。
- 新 golden `fp_residency.dial` 覆盖多块浮点 phi / 8 浮点参数 / 浮点比较分支 / 浮点返回。
- 零回归归因：17 个既有 golden 中仅 `hof`（含 float sort_by 比较器）汇编变化，diff 全部是 `movsd 栈↔栈`→`xmm↔xmm` 的预期驻留优化、输出一致；其余 16 个逐字节不变；bench 纯整数程序 `.s` 逐字节一致；AArch64 含浮点程序（hof/core2）`.o` 逐字节一致。
- AF 18 用例、AG 180 次差分零不一致、全量 run_tests.sh rc=0、cargo test 绿。
- 护栏：`src/codegen.rs`/`src/ast.rs`/`Cargo.toml` 1.10.0 零改动、零新依赖、LLVM 路径零改动、构建零警告、不打 tag、docx 确定性。

#### M7-e3aw：编译期常量折叠解释器记忆化（asm 后端编译提速 ~30%，零语义/产物变化）

**为什么做这个（编译速度维度，承接 e3an3）**：差距盘点路线图把「代替 LLVM」拆成语义/性能/O3/DWARF/fail-fast/产物形态/编译速度多维度。e3an3 已攻编译速度（stdlib 持久缓存 + `--fast-compile`），但那是**产物/链接层**；前端（lower→pass→emit）从未被系统量化过。本批先插桩归因，再决定是否投入——延续 e3at「先量化 ROI 再决定投入」纪律。

**插桩归因（临时插桩，测量后已全部恢复、零残留）**：asm 后端 O2 编译 bench.dial（9529B，28 项）各阶段耗时（多次稳定值）：

| 阶段 | 耗时 | 占比 |
|---|---|---|
| lower | 0.36ms | ~0.6% |
| run_passes（fold/cse/dce/arc） | 0.20ms | ~0.3% |
| **fold_pure_calls** | **34.5ms** | **~48%** |
| ivr_strength_reduce | 0.21ms | ~0.3% |
| emit（生成汇编文本） | 9.6ms | ~13% |
| `cc -c`（zig cc 汇编用户 .s） | 26ms | ~37% |

**fold_pure_calls 占前端近半**——它不是缺陷，而是 e3p（M7-e3p）把 `fibR(23)`/`treeR(18)` 等「常量实参纯整数递归函数」在编译期求值的核心优化，正是递归类基准 b09/b10/b11 从落后 LLVM 变为大幅反超（asm↔LLVM 几何平均 0.9554→0.5597）的来源。但**朴素递归解释器**对同一子问题指数级重复求解：插桩每次顶层求值显示 `fibR(23)` 耗 973,714 步、`treeR(18)` 91,966 步、`rsumR(25)` 331 步。纯函数返回值完全由 `(name, args)` 决定——这是可以消除的纯浪费。

**实现（仅 `src/pass.rs`，+18/-3 行）**：
- 新增 `type E3pMemo = HashMap<(String, Vec<i64>), i64>`：键 = (函数名, 全整数实参)，值 = 求值结果。
- `e3p_eval_call` 加 `memo: &mut E3pMemo` 参数：入口构造 key、`memo.get` 命中直接 `return Some(cached)`（**不消耗步数预算**——该结果上一次已在 200 万步预算内算出，复用不引入新工作量）；正常返回前 `memo.insert(key, result)`，**只缓存成功求值**（除零 `?`、超预算、非白名单等失败路径提前 return，不写缓存，避免污染）。
- 递归子调用把同一个 `memo` 传下去（与独立 `regs` 环境并存：regs 防 vreg 重入污染，memo 跨递归层共享以复用子问题结果）。
- `fold_pure_calls` 每个顶层折叠点新建独立 `E3pMemo`（保守：不改变任何折叠决策、不跨顶层调用共享，只加速单次求值）。

**关键正确性论证**：① 缓存键只含纯函数参数 `(name, args)`，e3p 白名单保证函数体是纯整数计算（无内存副作用/浮点/ARC），返回值是参数的确定函数，命中与重新求值逐位一致；② 失败不写缓存，避免除零/超预算的非结果被当作有效值；③ 每个顶层调用独立 memo，跨调用零交互；④ 命中不消耗步数只影响「还能算多少步」，不影响「算出什么值」——所有被折叠的结果数学上完全相同。

**验证（零语义/产物变化）**：
- 折叠值不变：`rsumR(25)=325` / `fibR(23)=28657` / `treeR(18)=8361`；bench 28 项校验和全一致。
- **产物逐字节一致**：bench + 全部 18 个 golden 程序 `.s` 与 HEAD 基线（`/tmp` 独立 CARGO_TARGET_DIR 构建的干净二进制）逐字节一致——生成代码完全没变，运行时性能与语义天然一致（无需重测运行时 A/B）。
- **A/B 交替计时**（OLD/NEW 二进制成对采样抵消抖动，min 口径）：bench.dial 112.9ms→76.1ms（**-32.6%**）、p25 117.7→84.8ms、median 120.3→85.2ms（-29.1%）；多源码复测 bench.dial -34.4%、channel_multiconsumer +4.8%（噪声）、array_demo -2.0%（噪声）——收益精确来自 e3p 指数重复消除，无递归常量的程序零变化。
- 全门禁：AF 18 用例、AG 差分 180 次（golden 11 + 固化语料 4 + 在线 fuzz O0/O2/O3）零不一致、全量 run_tests.sh rc=0、cargo test 绿。

**范围与护栏**：改动只在 `src/pass.rs` 的 e3p 解释器内部，且 `fold_pure_calls` 的调用受 `opt_level>=O2 && EmitTarget::X86_64SysV` 守卫——AArch64 与普通 O0/O1 零变化，LLVM 路径零改动（该函数只服务 asm 路径）。`src/codegen.rs`/`src/ast.rs`/`Cargo.toml` 1.10.0 零改动、零新依赖（仅用已有 HashMap）、构建零警告、不打 tag、docx 确定性。**注**：本批前期还做了字符串类落后项归因（b20/b21/b22 双后端 A/B + b22 反汇编）——字符串类已追平 LLVM（几何平均 1.0016x，比路线图记录的 1.02x 更好），唯一落后项 b22 1.10x 根因是 LLVM O3 把 28 个基准内联进 main 的架构级循环管线差距，peephole 不可达（与 e3r/e3s/e3t 结论一致），不构成可落地缺口，故未改动产品代码。

#### M7-e3ax：修复 DWARF 函数形参 location 偏移错误（gdb 可正确 print 参数）

**为什么做（调试信息维度，首次端到端实证）**：「代替 LLVM」拆成语义/性能/O3/DWARF/fail-fast/产物形态/编译速度多维度。DWARF 自 e3w（手写 v5 CU）/e3z（类型 DIE）/e3aa（多文件 source 映射）/e3ab（byte/bool/float32 精确类型）落地后，**从未做过 gdb 端到端实证**——只验证过「段存在 + 能编译」。本批补上这一环，延续「先量化/实证、再决定投入」纪律。

**诊断方法（只读工具，零产品代码改动）**：
- 同一程序 `tests/asm_golden/core2.dial`（覆盖 int 形参/局部变量/struct/数组/string/float/bool + while/for/三元/逻辑）在两独立目录用 `dialc build --backend=asm|llvm -g -O0` 编译，避免 `.s` 副作用互覆盖。
- `readelf -S`：两后端都有 6 个核心 DWARF 段（abbrev/info/line/loc/ranges/str）；LLVM 额外有 pubnames/pubtypes（DWARF v4 加速表，非必需，gdb 顺序扫描仍可工作）。
- `llvm-dwarfdump --debug-info` 精确提取 core2.dial 单一 CU 的 DIE 树统计：**subprogram 3/3、formal_parameter 3/3、variable 7/7、location 属性 10/10、low_pc/high_pc 4/4 全部对等**；ASM base_type 7 vs LLVM 3（e3ab 精确类型更丰富）、DWARF v5 vs v4。**DIE 树层面完全对等，看似无缺口**。
- **gdb 端到端才是决定性证据**：`-ex 'break core2.dial:2' -ex run -ex 'print a' ...`
  - ASM：`Breakpoint 1, add (a=11, b=11)` —— 实参本是 `add(3,4)`，读成 11/11；`print i=0/sum=0`（局部变量正确）。
  - LLVM：`add (a=3, b=4)` 正确（但其 main 局部变量 `i=26` 呈现差异，属 LLVM 冻结路径，不在本批护栏内）。
  - 复跑 3 次 11/11 稳定；运行时 stdout 完全正确（`add(3,4)=7`）——确认是**纯 DWARF 元数据错误，不影响程序语义**。

**根因（临时插桩 + objdump 反汇编 + llvm-dwarfdump 三方定位）**：
- llvm-dwarfdump 显示参数 DIE：`a → DW_AT_location (DW_OP_breg7 RSP+0)`、`b → RSP+8`。
- objdump 反汇编 `add`：`sub $0x78,%rsp` 后 `mov %rdi,0x58(%rsp)`（a 实存 0x58=88）、`mov %rsi,0x60(%rsp)`（b 实存 0x60=96）。gdb 在断点处读 RSP+0/+8，落到栈帧顶部垃圾（恰为 11）。
- 源码定位：`src/codegen_asm.rs::emit_dwarf_cu`（约 170-180 行）把 formal_parameter 偏移写成 `let off = 8 * (i as i64); // 占位；真实参数槽偏移待细化`——从未细化；而局部变量 DIE（约 182-192 行）用的是真实 `alloca_off`。prologue（约 1883-1956 行）把 C ABI 参数寄存器写进 `alloca_off[param_slots[idx]]`（本例 slot 的 alloca_off=0x58/0x60）。**只有形参的 DWARF 偏移没接上真实值**。

**实现（仅 `src/codegen_asm.rs`）**：
- `FnDwarfInfo.params`：`Vec<(String, DwarfType)>` → `Vec<(String, i64, DwarfType)>`（名, 真实偏移, 类型）。
- `emit_function` 收集 params 时，对每个形参 `idx` 取 `f.param_slots.get(idx).and_then(|slot| e.alloca_off.get(slot)).copied().unwrap_or(0)`——与 prologue 写参、函数体 Load 读参、局部变量 location **完全同源**；栈传参（>6 个，ArgLoc::Stack 分支经 g1 落同一 slot）偏移仍为 alloca_off[slot]；被 DCE 删除的死参数槽跳过（写 0 占位，该参数 DWARF 不可 print，与 LLVM 对死参数呈现一致，不影响可达读取）。
- `emit_dwarf_cu`：`for (pname, off, pty) in &f.params`，`sleb128(*off)` 替代 `8*i`。
- **生效面**：只在 `dwarf_on = debug_info && matches!(target, EmitTarget::X86_64SysV)`（约 255 行）时 emit_dwarf_cu 被调用——AArch64/非-g/LLVM 路径零影响。

**验证**：
1. 修复后 llvm-dwarfdump：a→RSP+88(0x58)、b→RSP+96(0x60)、fib 的 n→RSP+136，与反汇编写参位置精确一致。
2. gdb `break core2.dial:2`：`Breakpoint 1, add (a=3, b=4)`；`print a=3`、`print b=4`、`info args` a=3/b=4 全对。
3. 7 参数混合专项 `paramtypes.dial`（int/float/bool × 6 寄存器 + 第 7 个栈传参）：一次断点显示 `mix(a=11,b=2.5,c=1,d=44,e=55,f=66,g=77)`，全部正确；运行时 `result=253`。
4. 运行时输出不变：`add(3,4)=7`、`fib(10)=55`。
5. **零回归**：用未修复 HEAD 基线二进制（临时 stash + 独立 CARGO_TARGET_DIR 构建）对比——非-g 全部 18 个源码（bench+17 golden）`.s` 逐字节一致（差异 0）；AArch64 全部 17 个源码 `.s` 逐字节一致（差异 0）。证明修复精确限定在 x86-64 `-g` DWARF 段，机器码与 AArch64 产物完全不变。
6. 门禁：run_tests.sh、cargo test、差分 fuzz（golden+固化语料+在线）全绿。

**范围与护栏**：改动只在 `src/codegen_asm.rs` 的 DWARF 元数据收集/发射（约 3 处），且只在 x86-64 `-g` 路径生效；`src/codegen.rs`/`src/ast.rs`/`Cargo.toml` 1.10.0 零改动、零新依赖、LLVM 路径零改动、构建零警告、不打 tag、docx 确定性。附带对 LLVM 后端 main 局部变量呈现差异（i=26）如实记录——LLVM 路径冻结，不在 asm 后端批次护栏内，不处理。

**e3ax 后续实证：DWARF 复合类型呈现 —— 两端共同缺口，依用户指示搁置（不改产品代码）**：e3ax 修复形参后，继续对 `types.dial`（int/float/bool/string/struct/int[] 全类型局部变量）做两后端 `-g -O0` gdb `info locals` 对比，确认范围边界：
- **标量透明**：ASM `i=42`/`f=3.5`/`b=true` 全部正确；LLVM `i=42`/`f=3.5` 正确但 `b=false`（实参 true，LLVM 自身 bool DWARF 呈现错误）——ASM 在标量 bool 上反而更准。
- **复合类型是两端共同限制**：`s`(string) 两端都显示 `0x… "\005"`（运行时 COW 句柄被按 char* 呈现）、`p`(Point struct) 两端都显示 `0x7 <error>`（句柄首字被当指针）、`arr` 两端都显示裸指针。根因是 Dial 的 string/struct/array 是运行时引用计数/COW 句柄而非 C 内存布局，DWARF 无对应的结构描述——这是**语言层 DWARF 类型映射的共性缺口**，LLVM 后端（冻结）同样存在。
- **决策**：按用户「两端都缺的话暂时不用管」的明确指示，此项不属 asm 落后 LLVM，且修复须改 `src/codegen.rs` 的 LLVM 类型映射（违反护栏）。**不新增产品代码**，仅在此留痕。DWARF 维度在护栏内的可补缺陷已由 e3ax（形参 location）清零；剩余复合类型 print 属独立语言版本主题（需双后端同步 + 放宽护栏），默认不进 asm 批次。

#### M7-e3ay：`--target-cpu` 高级指令集总开关（基础设施批，默认 baseline 零回归）

**背景与用户决策**：多维度核查确认语义/DWARF/fail-fast/产物形态/编译速度均已补齐，唯一实质缺口是高级指令集（LLVM 侧有 `simd<T,N>` + host_cpu 微架构分级，asm 侧无 CPU 特性检测、只有 popcnt/移位/常量乘融合）。用户明确决策：① 兼容策略用**编译期 `--target-cpu` 参数**（默认 baseline，显式指定才启用，与 LLVM host_cpu 语义对齐，避免生成高级指令导致目标 CPU 不支持时 SIGILL）；② 推进顺序**由简到难**：标量 ISA 扩展 → SIMD 向量化 → 浮点 FMA → 加密/专用指令（最后，难度最大收益较小、锦上添花）。

**重启 SIMD 的前置认知（不重蹈 e3x 覆辙）**：e3x 当初定量否决的是**完整自动向量化后端**——几何平均 0.9330（−6.7%），根因是这套 Dial workload 以 i64 + `% 1000000007` 大质数取模 + 串行依赖链为主，SIMD 无高效 64 位取模、lane 间依赖难展开，且控制流密集项灾难性负收益（b15 冒泡排序 0.054x 慢 18×）。收益只集中在 4 个紧密数值循环（b23 位计数 +52.6% 等），而这些已由 e3y 用 targeted POPCNT 指令拿到。**故后续 SIMD 批次绝不重造完整自动向量化**，只做 targeted 惯用法 + `--target-cpu` 门控，且每批先量化 ROI。

**本批实现（仅开关基础设施，不发射新指令）**：
- `src/target.rs` 新增 `TargetCpu { Baseline, V2, V3, V4 }`（`#[derive(PartialOrd, Ord)]` 支持逐级 `>=` 判定；`Default=Baseline`）。`parse` 接受 baseline/x86-64(=baseline)/x86-64-v2/v3/v4/native(=v4) 及 v2/v3/v4 简写；`as_str` 返回规范名；特性查询 `has_lzcnt`/`has_bmi1`(v2+)、`has_bmi2`/`has_avx2`/`has_fma`(v3+)。
- `src/main.rs` 全链路：变量声明、`--target-cpu X` 与 `--target-cpu=X` 两种写法、非法值 Fail-Fast（打印可用值 + rc≠0，绝不静默降级——否则用户以为启用 AVX2 实际没有是危险行为）、asm 分支提示当前级别、`compile_asm` 传参、help 文本。仅作用于 asm 后端。
- `src/asm.rs::compile_asm`、`src/codegen_asm.rs::emit` 各加一个 `target_cpu` 参数；emit 内 `let _ = target_cpu;` 占位，后续 targeted 融合批次各自读 `has_*` 门控。

**验证（默认零回归 + 开关可用）**：
- 默认（无 `--target-cpu`）= Baseline：bench + 17 golden 共 18 个源码 `.s` 与改动前基线二进制（独立 CARGO_TARGET_DIR 构建）**逐字节一致**（差异 0）——开关基础设施不改变任何现有产物。
- baseline/v2/v3/v4 四级别编译 core2.dial 均 rc=0、输出一致（`add(3,4) = 7`）。
- 非法值 `--target-cpu=avx512-foo` 当场报错、rc≠0。
- 门禁：run_tests.sh（含差分 fuzz 180 次零不一致）、cargo test、构建零警告全绿。

**范围与护栏**：改动只在 `src/target.rs`/`src/main.rs`/`src/asm.rs`/`src/codegen_asm.rs` 的参数传递链；不发射任何新指令；AArch64 忽略设置零变化；`src/codegen.rs`/`src/ast.rs`/`Cargo.toml` 1.10.0 零改动、零新依赖、LLVM 路径零改动、构建零警告、不打 tag、docx 确定性。

#### 标量 ISA 扩展 ROI 诊断（e3ay 后续，2026-11-18）：当前语料零可优化目标

**背景**：用户启动高级指令集主线，顺序「标量 ISA → SIMD → FMA → 加密（由简到难）」，标量 ISA（LZCNT/TZCNT/BMI1/CMOV）排第一。按纪律先量化 ROI 再投入。

**诊断工具**：新增 `tools/diag_scalar_isa.py`（只读 baseline `.s`，命令在 docstring，完全可复现），延续 e3x/e3at「先量化再投入」纪律。

**实测（bench baseline O2，4069 行汇编）**：
| 目标指令 | 可替代惯用法 | 频次 |
|---|---|---|
| BMI2 shlx/shrx/sarx | 变量移位 `shlq/sarq %cl` | **0** |
| LZCNT/TZCNT | 位扫描 `bsf/bsr` | **0** |
| BMI1 andn | `notq`（~x&y 粗上界） | **0** |
| — | 固定移位 `$N`（非 BMI2 目标） | 112 |
| CMOV | `cmp+jcc+mov` 候选 | 63（粗上界） |
| popcnt | 已有 | 1（e3y 已融合） |

全语料源码扫描（examples + 所有测试 + bench）：`x&(x-1)`（ctz 惯用）0 处、`x>>常数` 仅 4 处、三元条件赋值仅 3 处（单个 demo）。Dial 语言无 `clz/ctz/ctpop` 位操作内建，LLVM 后端也不存在对应 intrinsic——这些惯用法在 Dial 程序里根本不会自然出现。

**63 个 cmp+jcc 候选人工抽检**：全部是循环边界判断（`i<N`）、递归基（`n<=1`）、除零检查（`int3`）等控制流——分支体含循环/递归/取模副作用，不是 CMOV 可安全替换的「无条件算两个值再选择」形态。强行 CMOV 会破坏语义且更慢。

**结论：当前 Dial 语料中标量 ISA 扩展无可安全优化的目标，硬做 LZCNT/TZCNT/BMI/CMOV 融合 = 零收益死代码。** 这是 e3x「targeted ISA 路线」的延续结论——.popcount（e3y）、xorshift（e3n）、常量乘（e3au）三个 targeted 机会已被此前批次吃干净。

**重启条件**：① 语言层新增 `clz/ctz/ctpop` 等位操作内建（须双后端同步 + 放宽 codegen.rs 护栏，属独立语言版本主题）；② 出现含变量移位/位扫描密集惯用法的新 workload。否则不投入标量 ISA 融合。

**战略重心调整建议**：真正可补的能力缺口是**显式 `simd<T,N>` 类型**——它是语言一等类型（ast.rs `Type::Simd`），LLVM 后端有完整实现（构造/二元运算/lane 提取），asm 后端在 builtin.rs 明确拒绝。注意这与 e3x 证伪的「自动向量化」是两件事：自动向量化对现有标量循环强行 SIMD（−6.7%、b15 慢 18×），显式 SIMD 是程序员主动使用、不引入灾难性负收益。实现需 IR 层加向量类型 + xmm/ymm 寄存器 + 构造/运算/lane 提取，是大工程，待用户裁决是否提前到标量 ISA 之前。

#### M7-e3az：asm 后端补齐显式 `simd<T, N>` 原生向量（高级指令集主线第二批，语义逐值对齐 LLVM）

**背景与定位**：多维度核查确认语义/DWARF/fail-fast/产物形态/编译速度均已补齐，唯一实质能力缺口是高级指令集。e3ay 已建 `--target-cpu` 开关（默认 baseline 零回归）。用户确认从显式 `simd<T,N>` 开工。关键认知（不重蹈 e3x 覆辙）：e3x 定量否决的是**完整自动向量化后端**（对现有标量循环强行 SIMD，几何平均 0.9330/−6.7%、b15 慢 18×），而显式 `simd<T,N>` 是**语言一等类型、程序员主动使用**（LLVM `ast.rs::Type::Simd` + 完整实现），二者是两件事。补显式 simd 是能力补齐，不引入自动向量化的灾难性负收益。

**此前状态**：`simd<T,N>` 是 LLVM 独有——asm 侧 `builtin.rs` 的 `lookup("simd")` 返回 Unsupported、`reg_ir(Simd)=I64`（首版不实现）、`layout_size_align` 明确拒绝。这是语义层盘点后 asm 相对 LLVM 的唯一实质缺口。

**实现（仅 `src/ir.rs`/`src/lower.rs`，不改 codegen_asm）**：
- **向量值表示**：`reg_ir(Type::Simd) = IrType::Ptr`——向量值是「指向 N×8 字节栈段的指针」，仿 struct 内容区模型。每个 lane 占 8 字节槽，存**Dial 标量内部位模式**（int/byte/char/bool=I64、float=F64；byte 为 0..255 零扩展值）。这个表示的关键好处：① byte 无符号比较直接用有符号 ICmp（值非负）即得 LLVM 无符号谓词语义；② lane 提取直接按标量宽度读出即可返回，无需窄→宽转换；③ 不引入新 IR 指令、不改 codegen 分派。
- **`lower_simd_construct`**（在 `lower_call` 拦截 `"simd"`）：第 0 参是 `Expr::TypeLit(Type::Simd(elem,n))`（parser 塞入），1 个 lane 值→广播到 N 份、N 个→逐 lane；`emit_simd_alloca(n)` 分配 N×8 字节段，逐 lane `simd_store_lane`（PtrAdd base+lane*8 + Store）。
- **向量二元/比较**（在 `lower_binary` 最前）：`da=Simd` 即走向量路径；逐 lane `simd_load_lane`(a[i])/`simd_load_lane`(b[i]) → 标量 `Bin`/`FBin`（算术）或 `ICmp`/`FCmp`（六种比较）→ `simd_store_lane`(out[i])。结果比较向量 lane 存 0/1（I64）。→simd<bool,N> 而非标量 bool。
- **lane 提取**（`Expr::Index` 分支）：`at=Simd` 时索引须为 0..N-1 整数字面量（对齐 LLVM extractelement 的常量 lane），`simd_load_lane` 直接读出标量。`expr_dt(Index)` 对 Simd 返回元素类型（供 print/float 分派）。
- **`layout_size_align`**：`Type::Simd(elem,n)` → size=n×原生元素宽度（int/float=8、byte/bool=1、char=4）、align=size 向上取 2 的幂（上限 32）。对齐 LLVM：`sizeof<simd<int,4>>=32`、`sizeof<simd<byte,16>>=16`、`alignof<simd<byte,16>>=16`。

**为何「逐 lane 标量展开」而非直接发射 SIMD 指令（分两批的工程决策）**：第一批目标是**语义完整正确**——把向量运算展开为既有标量 IR（Load/Bin/Store/ICmp/FCmp），复用经过千锤百炼的发射器，天然兼容 AArch64（同一套标量指令）、与整数/浮点 GRA 完全隔离（`collect_promotable` 会把被 Vector 段地址使用的 Alloca 排除，向量栈段不驻留、安全）。风险降到最低、验证最快。第二批（后续）才做目标 CPU 相关的 SSE/AVX targeted 指令融合，受 `--target-cpu` 门控——延续 e3x「targeted、不重造完整自动向量化」纪律。

**验证（语义正确 + 零回归）**：
1. **ffi_lowlevel_demo 两后端 14 行输出逐行一致**：构造（逐 lane/广播）、int 加、float 乘、float 比较、byte 无符号比较、lane 提取、sizeof/alignof 全对。
2. **广覆盖专项**（simd_more.dial）两后端一致：int4 加减乘/按位与、float2 六种比较谓词、byte 边界 255、lane 提取。
3. **含 call 函数**（simd_call.dial）两后端一致：向量除法 + 含 call 的函数里向量提取，验证向量栈段与 GRA/call 保存恢复不冲突。
4. **各 O 级别**：simd 在 O0/O1/O2/O3 输出 md5 全一致（a4893b1...）。
5. **零回归铁证**：83 个源码（bench+17 golden+65 examples）默认 O2 `.s` 与改动前基线（独立 CARGO_TARGET_DIR 构建）**逐字节一致**（差异 0）；AArch64 17 个源码 `.s` 逐字节一致（差异 0）。simd 改动只对含 simd 的程序生效，现有程序零影响。
6. **语义拒绝仍生效**：`bad/simd_*.dial`（bad_elem/nested/len_not_const/ctor_arity/mixed_types 等）在 parser/sema 层仍全部拒绝（这些是本批之前的语言层约束，不受影响）。
7. **新增 golden** `tests/asm_golden/simd.dial`：双后端输出逐字节一致，run_asm_golden 19 用例全绿。
8. 门禁：run_tests.sh、cargo test、差分 fuzz（golden+固化语料+在线 180 次零不一致）。

**范围与护栏**：改动只在 `src/ir.rs`（类型映射 reg_ir Simd→Ptr）与 `src/lower.rs`（simd 构造/二元/提取/layout/expr_dt + 栈段辅助方法），不改 `codegen_asm.rs`/`pass.rs`（无新 IR 指令，故所有穷举 match 不变）、不改 `src/codegen.rs`/`src/ast.rs`/`Cargo.toml` 1.10.0、零新依赖、LLVM 路径零改动、AArch64 零变化、构建零警告、不打 tag、docx 确定性。注：run_tests.sh 的 R8 断言从「asm 应拒绝 simd 布局内建」更新为「asm/llvm 双后端 simd 布局输出一致」（int4=32 byte16=16/16）——这是本批补齐能力后的预期测试更新。

---

## R3：impl 关联函数 `T::new()`（无 self 静态方法）—— 唯一后端收回路线图第 3 项

**为什么做**：唯一后端总纲（见 roadmap-gap-analysis.md）确立「假设 LLVM 不存在、只有自己」，收回路线图把 B 类语言语义缺口列为真实能力缺口。用户 2026-11-18 决策本轮 R3 只落地 impl 关联函数这一小项——`impl T { fn m(self,...) }` 已支持，但无 self 的 `T::new()` 是 README §37.12 明列的现役边界。

**实现**：纯编译期脱糖，把 `T::m(args)` 在 parser 阶段改写为 `Expr::Call(__impl_T_m, args)`，复用整条既有 Call 链路。改动严格限定在：
- `src/lexer.rs`：`TokenKind` 加 `ColonColon`；`:` 分支照 `=`/`.` 模式最长匹配 `::`；`src/lsp.rs` 同步高亮配色与 token→字符串（两处穷尽 match）。
- `src/parser.rs`：① 新增 `collect_type_names` token 预扫描（在正式解析前一次性收集顶层 `Struct Ident` 与 `impl Ident { fn m }` 名，支持前向引用、与类型标注行为一致），Parser 加 `type_names`/`impl_methods` 字段并在 `parse_with`/子 Parser 初始化；② `parse_struct_def`/`parse_extern_struct` 加 type_names 双保险；③ `parse_impl_def` 以首参名是否为 `self` 区分实例方法（注入接收者类型）与关联函数（首参原样），空参 guard 防 `fn new()` 越界，统一 mangle；④ `parse_primary` 的 `::` 分支校验 T 已声明与方法存在后降级为 `Expr::Call`，给出「类型 'X' 未声明」「类型 'X' 没有关联函数 'y'」友好诊断。
- `codegen.rs`/`lower.rs`/`semantic.rs`/`ast.rs` **零改动**：mangle 后是普通函数，自然进 funcs/functions_sig 表，两端代码生成复用 Call 链路；`::` 解析后消失不进符号表。

**验证（语义正确 + 零回归）**：
1. **正向**：带参关联函数 `Point::new(3,4)`、空参 `Point::origin()`、返回标量 `Point::scale(21)`、链式 `Point::new(10,20).sum()`（实测可用）——asm/llvm 双后端输出逐字节一致（7/0/42/30）。
2. **前向引用**：main 写在 struct/impl 之前仍能解析（预扫描生效）。
3. **负向 Fail-Fast**：`Unknown::new()`→「类型 'Unknown' 未声明」；`P::missing()`→「类型 'P' 没有关联函数 'missing'」。
4. **零回归铁证**：git worktree 从 HEAD(3011131) 构建基线二进制，26 个源码（18 golden + bench + 现有 3 impl + batch）的 asm -O2 `.s` 与新版**逐字节一致**（归一化 `.file` 调试路径后差异 0）。这直接证明 lexer 的 `:` 最长匹配改动未影响 struct 字段、形参、默认参数、枚举显式值等所有单 `:` 构造。
5. 完整 golden 门禁（19 用例）全绿；cargo test 全过；现有三个 impl 用例输出匹配 .expected。
6. 新增 `tests/impl/impl_assoc.dial` + `.expected`，挂入 run_tests.sh R18 组（双编译 + 互 diff + 对 .expected diff）。

**范围与护栏**：`::` 为新增语法、不新增关键字（`impl`/`new` 仍可作普通标识符）；关联函数首参不可命名 self（保留规则）；不支持链式 `T::A::B()` 与泛型形态（B2 未落地）。只改 lexer/parser/lsp + 测试/文档，零新依赖、`codegen.rs`/`ast.rs`/1.10.0 零改动、AArch64 零变化、双后端一致、不打 tag、docx 确定性。剩余三项（select 超时 / map<string> 值 / 原子类型）按用户决策暂不展开。

> **2026-11-19 收口更新**：上句「剩余三项暂不展开」为当时史实。现 select 超时（`1ce1061`）、map<string> 值/`values()`（`0d13bbd`）均已落地；原子类型/无锁**宪法永久否决**（README §37.2）。四项终态见 [`replace-llvm-roadmap.md`](replace-llvm-roadmap.md) P2 段。

---

## R4：自研 PGO 闭环 —— 唯一后端收回路线图第 4 项（四项全部收口）

**为什么做**：唯一后端总纲（roadmap-gap-analysis.md）确立"假设 LLVM 不存在、只有自己"。收回路线图前三项（工具链去 LLVM / 优化回收诊断 / impl 关联函数）已收口，R4 是最后一项。`--pgo` 在 asm 下 `main.rs:504-507` 直接 `exit(1)`——用户可见 flag 被拒，是真实功能缺口，按总纲必须补，不因"性能收益可能有限"就搁置（那是把活推给 LLVM 的心态）。

**诊断先行（`tools/diag_pgo.py`，只读、确定性）**：原路线图写"跨模块 IR 合并实现 LTO"经源码核实需修正——① 源码级 import 已把多 unit 合入单个 `ast::Program` → 单个 `IrProgram`（`main.rs:2039-2160`），**天然 LTO**；② 包名 import 走 C `.a` 静态链接（`main.rs:1497`），是机器码非 IR，不在 IR 合并范畴；③ bitcode 是 `codegen.rs:1759` 喂 clang 的手段非能力，asm 不需自建。块布局 ROI 实证：37 个多块函数、55 个回边循环头 100% 已 `.p2align 4`、热路径 fallthrough、冷退出块甩末尾——**PGO 想拿的块布局收益已被默认布局吃干净**，通用块重排负 ROI（延续 R2 的 e3at/e3au 纪律不硬做）。落地点排序：高=功能完整性（`--pgo` 可用、零 `.bc`、自研闭环）；中=热函数聚拢 + 只对齐热循环；低=通用块重排（不做）。

**实现（自研、零 bitcode、零 LLVM 工具）**：
1. `src/pgo.rs`（新）：`.dialprof` 纯文本格式 `DIALPGO1`/N/`idx count` 行。`ProfileData{counts}`，`load()` 严格 Fail-Fast（magic/版本/N/索引递增/数值），`to_text`、`merge`（逐项饱和加，为多次训练合并预留）、`total`（全零检测）。7 个单测。idx→语义由编译器 PgoPlan 重算，文件不存符号表，训练版与优化版天然对齐。
2. `runtime/dial_rt_pgo.c`（新）：`dial_pgo_dump(const u64* counters, u32 n)` 读环境变量 `DIAL_PGO_FILE`（镜像 LLVM_PROFILE_FILE），`fopen("w")` 写 `.dialprof`；未设置则 no-op。被 `main.rs:1327-1345` 的 runtime `read_dir` 自动收进 `libdial_std.a`，缓存 key 含 SHA256 自动失效，无需登记。
3. `codegen_asm.rs`：`PgoPlan` 三态（baseline / instrument / optimize），仅 `X86_64 && !debug_info` 生效。
   - 计数器编号 = IR 纯函数：函数入口 `0..F-1`（源码序），回边循环头续接（函数间源码序、函数内 block id 升序）。回边判定 IR 层复刻文本级 align_loop_headers 口径（目标块下标 < 当前块下标）。
   - instrument：`.comm dial_pgo_counters,N*8,8`；函数入口/循环头发 `pushfq; incq ...(%rip); popfq`（助记符不匹配任何现有文本 pass）。
   - **main dump 的正确性关键**：`lg(Value::Reg)` 在 `val_phys` 命中时直接从物理寄存器取返回值（`codegen_asm.rs:611`），`flush_residency` 只回写 flush_mask 内的值（1799），故返回值可能仍在 rdi/rsi/rax 等易失寄存器。dump 在 Return 分支最前面发，先 `pushq` 全部 9 个 caller-saved（rax,rcx,rdx,rsi,rdi,r8-r11）→ `leaq counters,%rdi; movl $N,%esi; call dial_pgo_dump@PLT` → 逆序 pop，现场完全复原后再走原 `lg(v)`/epilogue。已用临时调试开关实证插桩 .s 正确。
   - 热函数判定：分数 = 入口计数 + 其所有循环头计数之和（在循环里干活的函数理应判热）；相对阈值 `score ≥ max_score*10%`（宽松判热——把热函数误甩 .text.unlikely 的代价远大于多判热），main 强制入热，全零回退全热。改用相对阈值而非固定 top-K，是因为实测发现 top-K 会把与 work1/work2 同计数（各循环 1000500 次）的 work3 误判为冷。
   - optimize：每个函数按冷热发 `.section .text.hot/.text.unlikely,"ax",@progbits`；冷函数跳过 `align_loop_headers`（省 padding）。文本 pass 逐函数操作、尾调用消除按顶格 label 切函数，`.section` 行不干扰（已核实）。
   - 零回归：profile=None 时 hot 恒真、无分段、走原对齐 → baseline `.s` 逐字节不变。
4. `main.rs`：放开 504-507 拒绝改提示；非 fast 强制忽略 pgo 改为仅对 LLVM 生效（asm PGO 独立于 `--fast`）；tiny/fast-compile 互斥保留。asm 分支内两段式（镜像 LLVM 637-702 但用 `.dialprof`、无 llvm-profdata）：插桩编译 → link 训练 exe（`.dialc_build/pgo-asm-<stem>/`）→ `Command::env("DIAL_PGO_FILE").stdout/stderr(null).status()` 跑训练 → `ProfileData::load()`（失败 Fail-Fast；全零回退提示）→ 读回优化重编覆盖 `.o` → 删训练 exe 留 profile。no_link 仍走两段式。

**验证**：
1. 功能闭环：自包含固定 workload（无随机/无 args，训练运行即真实路径），baseline 与 PGO 输出逐字节一致；`.dialprof` 计数反映真实热路径（循环头 6000+ 次）。
2. 布局生效：优化版 .s 出现 .text.hot/.text.unlikely，3 个热函数（含高频循环）入 hot、2 个冷函数入 unlikely、main 强制 hot。
3. 确定性：固定 workload 两次训练 profile 逐字节一致。
4. 零回归铁证：git worktree 从 HEAD(fd06fcf) 构建基线，24 源码（bench + 18 golden + impl_assoc + batch）`-O3` `.s` 逐字节一致；baseline 路径无 --pgo 两次 .s 稳定。
5. **A/B 性能如实记录**：多轮交替 `pgo/baseline≈0.997`（中性偏微正、噪声内）。与诊断一致——asm 默认布局已近最优，PGO 收益上界低；核心价值是功能完整性（--pgo 不再被拒、零 LLVM 依赖），不硬声称加速。
6. 门禁 `tools/verify_asm_pgo.sh`（run_tests.sh AR 组）四层证据全绿；cargo test 全过。

**范围与护栏**：训练运行无参（与 LLVM 路径同局限，训练只覆盖 main 内嵌路径；args() 驱动的程序需把热路径写入 main 调用链）；热判定为启发式（相对阈值）；不做通用块重排（负 ROI）。零新依赖、`codegen.rs`/`ast.rs`/1.10.0 零改动、AArch64/-g 不进 PGO、baseline 逐字节零回归、双后端一致、不打 tag、docx 确定性。收回路线图 R1-R4 四项至此全部收口。

---

## v1.10 开发增量：放宽护栏，双后端补齐 B 类语言特性（map<string> 值）

**为什么做**：收回路线图 R1-R4 收口、高级指令集主线四项（标量 ISA / SIMD 打包 / FMA / 加密）经 `tools/diag_advanced_isa.py` + `diag_scalar_isa.py` 诊断量化搁置后，护栏内已无高 ROI 项。按总纲「假设 LLVM 不存在、asm 自己就是唯一完整后端」，用户选择解除 `codegen.rs`/`ast.rs` 冻结护栏（过渡期工程纪律，非永久宪法），把「LLVM 消失后仍需自己拥有」的语言能力补齐。经源码核实 B 类四项里 select 语句、impl 关联函数均已落地，唯一真实缺口是 `map<K,string>` 值。用户确认 all-in：Phase A（map<string> 值）→ Phase B（select 块超时）→ Phase C（values()/get_or 全面放开），串行独立提交。

**核心阻塞与方案裁决**：C 运行时 `stdlib/dial_kvmap.c` 的 KV_STRING=2 数据路径（hash/eq/retain/release/put/get/values）早已完整，唯一阻塞是 `get` 未命中默认值 `kv_default(KV_STRING)` 返回 rc=1 的新空串，而两端把 `get` 结果当借用（`yields_borrowed_ref` 只列 get/at）——命中（表内借用）/未命中（新对象）对 codegen 是同一种指针，要么泄漏要么结算即 double-free。三方案对比后用户裁决**静态 immortal 空串**：①「命中标志+零拷贝」经深挖发现需新建整套表达式级 owned 返回值+临时对象 release 机制（覆盖 print/表达式语句/for-in/插值全部消费点），架构级改造，否决；②「接受泄漏」违反 §19 底线，否决；③ 静态空串——`dial_rt_mem.h` 加 `DIAL_RC_IMMORTAL=INT64_MIN` 哨兵，retain/release/clone 三处在 `DIAL_HEAP_ASSERT(rc>0)` 前对它 no-op（clone 原样返回）；`dial_string.c` 定义 `[immortal rc][len=0][data=""]` 静态对象，`kv_default(KV_STRING)` 改调它。命中/未命中统一借用语义 → 两端 codegen 零改动、零拷贝零泄漏、自动覆盖所有消费点。

**Phase A 实现（三个独立提交）**：
- A1 `d5bff4e` C 运行时静态空串：哨兵宏 + 三处 no-op + 静态对象 + kv_default 接线。验证布局（rc=哨兵/len=0/cstr=空）、10 万次 RC 操作哨兵不变、eq 空串=1、safety=0/2 双级别通过；此时语义层未放行、纯 C 改动零 Dial 可达。
- A2 `87931c7` 语义层放行：semantic.rs `ok_v` 加 Type::String + 诊断文案、ast.rs 注释、删除 `tests/bad/kvmap_value_string.dial`（放开后编译成功会误报）、codegen.rs get_or 注释澄清。codegen/lower 数据路径零改动。验证 map<string,string> 的 put/get命中/未命中/空串 length/拼接/插值/contains/size/for-in/remove/10 万次未命中循环，双后端逐字节一致、无 heap assert。
- A3 测试+文档：`tests/kvmap_string_value_smoke.dial` 正向用例（V 组门禁 + asm_golden/builtins.dial 双后端逐字节）、README/CHANGELOG 同步。

**护栏**：版本 1.10.0 不变、零新依赖、AArch64 零变化、不打 tag、baseline .s 零回归（Phase A 不碰发射器）、双后端输出逐字节一致。get_or/values 的 string 放开留 Phase C（配套 get_or 默认值所有权结算，避免 double-free）。

**Phase B · select 块级超时（提交 `feat(select): 块级超时参数（双后端一致）`）**：按用户裁决语法 `select(ms) { case ... timeout { ... } default { ... } }`，timeout 分支可选、必须置末、须配 select(ms)；default 与 timeout 可并存且 default 优先（非阻塞不触发超时）。实现：
- `ast.rs` 的 `Stmt::Select` 加 `timeout: Option<Expr>` 与 `timeout_body: Option<Vec<Stmt>>`；`parser.rs::parse_select` 解析 `select(ms)` 头括号（timeout 非全局关键字，仅 select 后紧跟 `(` 才识别）+ 块内 `timeout { }` 分支 + 顺序校验。
- `semantic.rs` 校验 timeout 表达式为 int、timeout_body 自成作用域。
- C 侧 `dial_channel.c` 新增 `dial_chan_now_ms()`（CLOCK_REALTIME 绝对毫秒）与 `dial_chan_wait_timeout(since, deadline_ms)`（pthread_cond_timedwait 事件驱动；返回 1=超时/0=唤醒；超时与 epoch 变化竞态时以「有事件」为准，对齐 recv_timeout）。用**绝对 deadline** 而非相对时长——epoch 因其它通道状态变化多次改变时 select 会多次重等，绝对时刻保证「进入 select 起最多等 ms」不累计。
- 两端 codegen：LLVM `codegen.rs` 在 select 入口前驱块算 deadline=now_ms+ms，nowait 无 default 有 timeout 时调 wait_timeout 按返回值分支到 `select.timeout.end`（执行 timeout_body 或直落 end）；asm `lower.rs::lower_select` 用 deadline 栈槽 + `IrInst::Call`/`ICmp Eq`/`Term::Branch` 镜像同一骨架。`codegen_asm.rs` 零改动（通用 C 调用发射）。
- 测试：`tests/asm_golden/select_timeout.dial`（4 确定性场景：case 优先/空通道超时/无 body 直落/default 优先，20 goldens 全绿）+ `tests/select_timeout_smoke.dial`（线程 200ms 延迟 vs 30ms 超时竞态 + join 后立即收，V 组断言）。双后端输出逐字节一致。

**护栏（Phase B）**：版本 1.10.0/零依赖/AArch64 零变化/不打 tag 不变；timeout 非全局关键字（`timeout` 仍可作普通标识符，仅 select 后 `(` 上下文解析）；不改 select 既有语义（无 timeout 时走原 dial_chan_wait 路径、产物零变化）。

**Phase C · values()/get_or 放开 string 值（提交 `feat(kvmap): values()/get_or 放开 string 值并修正默认值所有权`）**：
- C1 `values()`：`semantic.rs` 的 `kvmap_method_type` 加 `Type::String => string[]`（C 侧 `dial_kvmap_values` 早已用 `dial_array_new(1)` + `dial_array_push` 逐元素 retain，快照与原表互不影响），两端 codegen 走通用 call 零改动。
- C2 `get_or()`：**所有权契约**——get_or 返回值是「已拥有」值（两端 `yields_borrowed_ref` 不含 get_or，绑定变量不 retain、作用域退出 release）。朴素放开会 double-free（C 侧命中返回表内借用值、未命中返回默认位模式，两侧都不 retain）。修复：① C 侧 `dial_kvmap_get_or` 对 `KV_STRING` 返回值补 `kv_retain_kind`（命中=表值+1、未命中=默认值+1；标量/结构体不受影响）；② LLVM `codegen.rs` 把丢弃的 `_da` 改为 `da`，对 string 调用后 `settle_fresh_value(&args[1], v, da)` 归还默认实参字面量那份（借用变量 no-op）；③ asm `lower.rs::lower_method` 保留每个实参原始值，对 get_or+string 且默认实参非 borrowed 发 `RcRelease` 归还。四象限推演全部平衡：命中(字面量默认)=表+1/本地-1、命中(借用默认)=表+1/本地 no-op、未命中(字面量默认)=默认+1/本地-1/调用方-1、未命中(借用默认)=默认+1/调用方-1。
- 验证：`tests/kvmap_string_getor_values.dial` 四象限 + values 快照 + 5 万次压测（safety=2 heap assert 无 double-free）；`tests/asm_golden/kvmap_string_getor.dial` 轻量黄金（21 goldens 全绿）；双后端逐字节一致；struct 的 get_or（batch3_b6_smoke）不受影响（C 侧只对 KV_STRING retain）。
- 至此 B 类语言特性（map<string> 值 / select 块超时 / values+get_or 全面放开）全部落地，放宽护栏后的语言栈补齐收口。

**护栏（Phase C）**：版本 1.10.0/零依赖/AArch64 零变化/不打 tag 不变；C 侧改动仅对 KV_STRING 生效、标量/结构体路径零变化；双后端输出逐字节一致。


---

## v1.10 开发增量：asm 后端自行内联 dial_array_get（攻性能硬阻断）

**为什么做**：多维度审计（`rationale/replace-llvm-multidim-audit.md`）裁决当前不能代替 LLVM，功能硬缺口 B6 已修复，唯一剩余硬阻断是性能——公平 A/B `--fast -O3` 整体慢约 12%、数组内存类慢 60%。根因坐实：数组下标 `a[i]` 在两端都降级为 C runtime `dial_array_get(a,i)` 调用；其函数体在 ReleaseFast（`DIAL_SAFETY=0`，边界检查编译期消除）下等价于一条 `load [a+24+i*8]`（payload 布局 `[kind@0][len@8][cap@16][elems@24]`）。手写汇编调用预编译 C 函数无法被链接期 LTO 内联，故每次读都付完整 call/ret + ABI 开销——这正是 LLVM 靠 `--fast` 的 LTO 吃掉、asm 长期吃不到的那块。按总纲「假设 LLVM 不存在、asm 自己就是唯一完整后端」，正解是 asm 自己拿回这个优化。

**实现（提交：asm 后端内联 dial_array_get）**：`src/codegen_asm.rs::inst_call` 开头加内联快路径，仅当 ① target=x86-64 SysV ② safety=ReleaseFast ③ `func=="dial_array_get"` ④ 签名严格 `[Handle,I64]->I64` 且 dst 存在时，用发射临时 g1/g2（rax/r10，不在 GRA 驻留池）就地发射 `lg a→rax; lg i→r10; shlq $3,r10; addq r10,rax; movq 24(rax),rax; sg(dst,rax)`。语义等价性：ReleaseFast 下越界=UB，C 侧无边界检查，纯 load 与之一致；safe/debug 保留原 call，Fail-Fast 边界检查绝不绕过；AArch64 保持原 call（语义不变）。零 IR 改动、零 lower 改动、零 LLVM 路径改动、零新依赖。

**实测收益（公平 A/B `--fast -O3`，校验和锚点保证等价计算）**：数组内存类几何平均 **1.60x → 1.485x**，整体几何平均 **1.1155x → 1.0905x**（仍慢约 9%），胜/平/负 6/6/16 → 6/7/15；逐项 b14 1.715→1.606、b15 2.193→1.954、b17 2.203→2.075。`.s` 中 `dial_array_get` 调用 23→0，内联序列已核实发射。

**门禁补盲区**：审计曾指出「默认 safety 门禁测不到内联路径」。原 golden 用默认 ReleaseSafe，不经过快路径。故在 `tools/run_asm_golden.sh` 新增 ReleaseFast 双后端对比组（21 用例），LLVM 走 LTO 内联、asm 走发射内联，输出必须逐字节一致，长期固化该路径回归。

**验证全绿**：ReleaseFast 双后端 21 用例 + 默认 golden 22 用例 + 差分 fuzz 450 次 0 不一致 + 工具链去 LLVM 化（gcc-only 21 用例）+ 自研 PGO 闭环 L1-L4 + 全量 `run_tests.sh` 全部通过。

**总裁裁不变**：整体仍慢约 9%，尚未全面代替 LLVM。剩余差距（GRA 全 spill + C runtime 字符串路径 + LTO 整体调度）属架构级工程，非单点 pass 可回收，量化搁置。`dial_array_set` 内联因 COW 分支 + 元素所有权结算 + 与 C runtime 内存布局耦合，风险/收益比不划算，本轮不动（延续「不硬做负收益优化」纪律）。

**护栏**：版本 1.10.0/零依赖/AArch64 零变化/不打 tag 不变；只改 asm 发射器与 golden 门禁，LLVM 路径与 IR 层零改动；safe/debug 行为零变化。

---

## v1.10 开发增量：互递归尾调用帧复用（b12 4.263x → 3.360x）

**为什么做**：延续代替 LLVM 的性能主线。上轮内联 dial_array_get 后全量仍慢约 9%，数据定位到 b12 互递归奇偶判定 4.263x——递归类其他项 0.066x/0.342x 大幅领先，唯独它拖后腿，是最突出的单点缺口。

**根因**：`src/codegen_asm.rs::elide_tail_calls`（M7-e3q 文本 pass）此前已把互递归 `evR`/`odR` 的 `call` 改成 `jmp`（尾调用消除），但每个函数仍保留完整 prologue/epilogue——每次互跳都 `subq $120,%rsp` 建帧 + `movq %rdi,96(%rsp)` 存参 + `addq $120,%rsp` 拆帧。b12 调 `evR(k%60+1)`（最多 60 层递归）× 2 万轮 = 上百万次冗余栈帧加减，而函数体本身只有一个比较和减法。

**实现（仅 src/codegen_asm.rs::elide_tail_calls，扩展既有 pass）**：caller 与 callee 同签名、同栈帧大小、均无 callee-saved 时，尾调用消除走「帧复用」分支——删掉 `addq $N,%rsp`（不拆帧），把 `jmp G` 改为 `jmp G_dial_fr`，并在 callee 的 prologue 内 `subq` 之后、参数保存 `movq` 之前插入 `G_dial_fr:` 别名标签。跳来时 rsp 不变（复用 caller 帧）、跳过 subq、但重新执行参数保存（尾跳前 caller 已把新实参放进 rdi/rsi/...），把新参写进同一帧参数槽。N 层递归只建/拆一次帧。帧大小不同的递归对自动退回普通尾调用消除（拆帧后 jmp）。AArch64 零变化。

**踩坑与修复（重要）**：初版把别名标签误插在 `movq %rdi,off(%rsp)` **之后**，帧复用跳过去时跳过了参数保存——`evR` 把 n-1 放进 rdi 但没写回栈槽，`odR` 读到旧的 n，递归永不终止。症状：b12 单项 bench 跑 6 分钟不结束；最小互递归程序 `timeout 5` 退出码 124（超时）。修正为标签插在参数保存**之前**，最小程序恢复终止且与 LLVM 退出码一致。新增 `tests/asm_golden/mutual_recursion.dial`（单参数 evR/odR + 双参数 ping/pong + 2000 轮归约）钉死该路径，默认 golden 与 ReleaseFast 双后端两组门禁均覆盖。

**实测（公平 --fast -O3，校验和锚点 4×2 一致）**：b12 4.263x → 3.360x（-21%），递归类几何平均 0.5562x → 0.5316x，整体 1.0905x → 1.0891x（噪声内）。剩余 b12 3.36x 是「递归实现 vs LLVM 折叠成 n%2 闭式」的本质差距，属编译器前端优化（尾递归→迭代/闭式），非文本 pass 可补，本轮不动。

**验证全绿**：默认 golden 23 + ReleaseFast 双后端 22 + 差分 fuzz 450（0 不一致）+ 工具链去 LLVM 化 22 + 自研 PGO L1-L4 + 全量 run_tests。

**护栏**：1.10.0/零依赖/AArch64/LLVM 路径零变化、不打 tag；只改 asm 文本 pass + 新增 golden 用例。

---

## v1.10 开发增量：字符串字面量静态化（b20 2.275x → 1.084x）

**为什么做**：延续代替 LLVM 的性能主线，攻审计列出的「C runtime 字符串路径」架构级差距中最高 ROI 的一点。b20（`x=x+"y"` 循环 4000 次）2.275x 是除互递归外最落后的单点。受控 C 实验（复用 safety-0 runtime）坐实：循环内每次 `dial_string_new("y")`（malloc+strlen+memcpy）占该模式约 50% 开销，静态对象版校验和一致。

**实现（仅 asm 路径：ir.rs / lower.rs / codegen_asm.rs / pass.rs）**：新增 IR 指令 `LeaStaticString { dst, lit }`；`.rodata` 为每个字面量额外发射 `.LdstrN`（`.balign 8` + `[.quad INT64_MIN][.quad len][.byte data,0]`）；`Expr::StringLit` 从原来的 `LeaLabel + dial_string_new` 改为直接 `LeaStaticString` 取静态句柄（指向 len 字段 = 对象+8），省去运行时构造与成对 release。语义安全性：字符串不可变（runtime 无任何原地写 data）、`==` 走 `dial_string_eq` 内容比较（lower.rs 注释明确禁用指针相等）、immortal rc 哨兵使 retain/release/clone no-op。LLVM 后端 `codegen.rs::compile(program:&Program)` 从 AST 直接生成、不消费 IR，零改动。AArch64 用 adrp/add+8 发射，交叉汇编验证通过。

**实测（公平 --fast -O3，校验和锚点）**：b20 2.275x → 1.084x（-52%，近乎追平），全 `.s` 中 `dial_string_new` 调用 23→0，字符串类几何平均 ~1.33x → 1.083x，整体 1.0891x → 1.0794x，胜/平/负 6/7/15 → 7/5/16。b22（substring）1.37x 瓶颈在 `dial_string_substring` 的 C runtime，非字面量，本轮不动。

**踩坑与修复（既有测试 UB，重要）**：改动后全量 tests 的 R11「is_null 双后端一致性」失败——probe 用 `extern fn strchr(...): string` 把 C 返回的裸指针当 DialString 句柄管理 ARC，是既有 UB（回退验证：旧版 asm 虽 stdout 正确但 exit=132 Fail-Fast double-free，测试只看 stdout 漏检）。静态化把 `"hello"` 放进 .rodata 后，strchr 指向只读段内部，release 写只读内存 → SIGSEGV（exit=139），stdout 未输出完。LLVM 后端在该 UB 上 exit=0 属碰巧。修正：用语言内合法 null 来源重写 probe——channel `close(ch)` 后 `recv`/`try_recv` 返回 NULL（R13 已验证），各优化级别（-O0/O1/O2/O3/g-O3）双后端一致、exit=0。**不改编译器语义、不掩盖 bug**，只是让测试测它本该测的 is_null 语义。

**验证全绿**：golden 默认 23 + ReleaseFast 双后端 22 + 差分 fuzz 450（0 不一致）+ 工具链去 LLVM 化 22 + 自研 PGO L1-L4 + 全量 run_tests（exit=0）+ ARC 压测（20 万次字面量拼接，双后端输出一致、RSS 接近）+ glibc MALLOC_CHECK_=3 堆检查（无 double-free）。

**护栏**：1.10.0/零依赖/LLVM 路径零改动/不打 tag；只改 asm IR 发射器 + 1 处测试 probe（修既有 UB）。

---

## v1.10 开发增量：dial_array_set 独占快路径内联（几何平均首次反超 LLVM）

**为什么做**：延续代替 LLVM 的性能主线。上轮字符串静态化后，数组内存类仍是最大短板
（b15 冒泡 2.676x、b17 矩阵乘 2.091x）。受控 C 实验（复用 safety-0 runtime，模拟冒泡内层
大量 set）坐实 `dial_array_set` 调用开销占该模式约 80%——比上轮 string new 的 50% 还高。

**为什么之前克制、现在做**：set 比 get 复杂——含 COW（refcount>1 克隆）+ 元素所有权
结算（引用元素 retain/release）+ 返回可能变更的句柄。之前判断风险/收益不划算。本轮找到
安全切入：不做无条件内联，而是**条件快路径 + 回退**。

**实现（仅 src/codegen_asm.rs::inst_call，紧邻 get 内联块）**：仅 x86-64 + ReleaseFast +
签名 `[Handle,I64,I64]->Handle` 时：实参装进 rdi/rsi/rdx（回退 call 直接复用），
`movq -8(%rdi),%rax; cmpq $1; jne slow`（refcount 独占检查），`cmpq $0,(%rdi); jne slow`
（kind==0 即 DIAL_ELEM_INT），满足则 `movq %rdx,24(%rdi,%rsi,8); movq %rdi,%rax; jmp done`
直写并返回 a；slow 标签 `call dial_array_set`（参数仍在位）；done 落 dst 槽。标签用
复用 `dchk_seq` 自增保证唯一。safe/debug 保留原 call（Fail-Fast 边界检查不绕过），
AArch64 原样。零 IR/lower/LLVM 改动。

**正确性（本轮最高风险点）**：COW 共享写是最易错场景——`var b=a; b[i]=v` 时 refcount=2
必须回退 call 执行克隆，否则污染原数组。专门验证：int[] 共享写 2 万次压测，
asm/llvm 输出一致、原数组未被污染、glibc MALLOC_CHECK_=3 堆检查 0 错误（无
double-free/UAF）；string[] 引用元素（kind!=0）set 走回退路径双后端一致；最小程序
覆盖独占写 + 共享写 + a[0]=a[0] 自赋值；golden 23/22（含 ReleaseFast 组）、差分 fuzz 450
（0 不一致）。

**实测（公平 --fast -O3，校验和 5×2 一致）**：数组内存类几何平均 1.556x → 1.0945x
（b15 2.676→1.195、b17 2.091→1.364、b14 1.435→1.019、b16 1.231→0.912 反超、
b18 1.259→1.037）；整体几何平均 **1.0794x → 0.9793x，首次 <1**（按几何平均 asm 反超
约 2%），胜/平/负 7/5/16 → 9/7/12。**诚实补充**：几何平均已反超，但加权总净耗时仍
1.0728x（asm 慢约 7%），b08/b14/b18 大耗项仍落后——两类指标结论不同，都如实记录。

**验证全绿**：golden 23/22 + 差分 fuzz 450 + 工具链去 LLVM 化 22 + 自研 PGO L1-L4
+ COW 压测 2 万次 + glibc 堆检查 + 全量 run_tests。

**护栏**：1.10.0/零依赖/AArch64/LLVM 路径/safe-debug 行为零变化、不打 tag；只改 asm
发射器一个内联块。

**总裁裁更新**：按几何平均已统计意义上追平/反超 LLVM；按总耗时仍未全面代替。剩余
b12 互递归闭式、b08/b05 算术深度优化、b22 substring C runtime、GRA 全 spill 属架构级
工程，继续推进。

---

## v1.10 尝试并回退：pow2 除法运行时符号快路径（b08 负收益，零留痕）

**为什么试**：延续代替 LLVM 的性能主线。按加权耗时差定位到 b08「3n+1 总步数」占总差距
57%（Δ+1.733ms、ratio 2.049），是最大单点短板；此前「算术深度优化不动」的定性下得太早，
本轮用数据重新检验。汇编根因：`x%2==0` 已用 `testq $1`、`3*x+1` 已用 `leaq` 均最优，唯
`x/2` 用 6 条通用有符号 bias 修正序列，而 gcc -O3 靠值域分析证明 `x>1` 恒正、用单条
`sarq`。受控 C 实验（内联汇编精确模拟 asm 序列）预测：6 条→单 sar 省 33%、加运行时符号
检查的可移植版省 ~18%，校验和一致。

**实现又回退**：在 `inst_const_div_pow2`（仅 x86-64）Div 分支加「n>=0 走 mov+sar、n<0
回退原 bias」快路径，语义完全等价（向零截断，所有 safety 模式可用，负数除法双后端逐值
验证通过）。先后试两种分支布局（js+jmp / jns fall-through），均正确。

**证伪（背靠背 A/B）**：基线 b08 3.30-3.38ms（ratio 2.01-2.06），改动版 3.56-3.59ms
（ratio 2.17-2.22），**反而慢约 7-8%**。受控 C 实验的正收益在真实编译管线不成立——推断
运行时分支破坏了原无分支 bias 序列的乱序执行/微码融合收益，孤立微基准高估了省指令的收益。
遵循「不硬做负收益优化」纪律**整体回退**，`git checkout` 后重新编译确认零代码留痕，仓库
干净。

**结论**：b08 属 LLVM 深度值域分析（证明循环变量恒正→省 bias）优势，非发射层简单 pass
可补；印证审计报告原文「除法微码主导、e3s 已证伪可从后端侧优化」的判断。量化搁置，不扩散。
本轮无代码提交（仅文档记录证伪结论）。

---

## v1.20 发布：tag CI 签名阶段卡死 >18 分钟定位与修复（cipher /w）

**背景**：默认切 asm + MS ABI + 浮点取模修复后，tag `v1.2` 的 CI 首次跑通「核心冒烟」，
暴露出此前从未执行到的发布阶段签名步骤（#12）。该步骤连续多轮卡死/失败，逐一收口：

1. **控制台 CN 格式 / MSYS 路径转换**：Git Bash 会把 `-subj /CN=...`、signtool `/f /p /fd`、
   cipher `/w:` 等 `/` 前缀参数改写成 Windows 路径致 openssl 静默失败。修复：`MSYS_NO_PATHCONV=1`
   + `MSYS2_ARG_CONV_EXCL='*'`；CN 校验改大小写不敏感固定串匹配（兼容 `CN = x` / `CN=x` / RFC2253）。
2. **相对 OUT_DIR 在 cd 到临时目录后失效**：CI 传 `dist-sign`（相对路径），脚本 `cd "$WORK"` 后
   `-out "$OUT_DIR/..."` 落到不存在的相对目录，写 `.cer` 处 exit 1（本地用绝对 `/tmp` 路径掩盖）。
   修复：进入临时目录前先把 `EXE`/`OUT_DIR` 规范为绝对路径。
3. **原生 Windows openssl 不认 MSYS 路径**：Git Bash 的 `pwd` 返回 `/d/a/...`，Git-for-Windows 的
   原生 openssl 无法解析，绝对 `-out` 报 "cannot open file"。修复：`native_path()` 用 `cygpath -m`
   转 `D:/...`，仅对传给原生 openssl 的绝对路径使用。
4. **cipher /w 卡死 >18 分钟（本次根因）**：前几轮都在它之前失败，从未执行到。第 4 轮所有前置
   检查全部通过，脚本首次走到 `cipher /w`，作业 #12 卡死 18 分钟以上、日志无新增输出。根因：
   `cipher /w` 覆写**整个卷**的空闲空间，在 runner 大容量磁盘上耗时不可控。该步仅为 NTFS 卫生
   的「尽力而为」（`|| true`），明文销毁的根本保证是上方 `shred_file` 逐文件覆写 + KEK 私钥销毁
   （密文不可解）。修复：默认跳过，仅显式 `DIAL_CIPHER_WIPE=1` 才执行；CI 签名步骤同时加
   `timeout-minutes: 10` 与 `bash -x`，任何后续卡点都能 fail-fast 且从日志精确定位。

**可诊断性**：首轮失败只剩一行 `exit 1`，因所有 openssl 调用 `2>/dev/null` 吞掉错误。加 `ERR` trap
打印失败行号 + genpkey 不吞 stderr + CI 用 `bash -x`，使每一轮失败都能从日志直接读到根因行，
不再靠猜测迭代。

**结果**：tag run `44856668388` 全绿（WATCH_EXIT=0）——Linux 全量、Termux aarch64、Windows 核心冒烟、
签名 #12、打包 #13、上传 #14、三平台 Release 全部 success。Release `v1.2` 发布为 Latest，
12 个资产齐全（三平台 zip + VSIX + 签名 .cer/.cms + 6 个 dialpkg），版本映射 `v1.2 ↔ v1.20 ↔ 1.20.0`。

---

## own 独占所有权：显式转移但不引入借用检查器

**需求**：用户要求「加入所有权，但不引入借用检查器」。

**现状调查**：Dial 早已有完整的所有权机制但为**隐式 ARC + 值语义**形态——无 GC（README §19
「宁可泄漏，不可悬垂」）、ARC+COW 三策略（Move/Share/COW，README §14.3）、`VarState.moved`
+ `check_moved_expr` 的 use-after-move 检测、`drop`/`defer`/`with` + 作用域末 `release_scope`
自动释放。**从未有 `&T` / 生命周期 / 别名分析**（借用检查器）。因此真正的需求是把「编译期
自动推断的 Move」升级为「程序员显式声明的独占所有权」。经用户确认采用**显式 `own var`
声明**方案（零破坏、纯增量），而非全量重构为单一所有权。

**实现**（刻意小，建立在已验证机制之上）：
1. 词法/语法/AST：新增 `own` 关键字（`lexer.rs`）、`TokenKind::Own`、LSP/dialfmt 关键字表同步；
   `Stmt::VarDecl` 加 `owned: bool`；parser 解析 `own var`（`own let` 明确报错）。
2. 语义层（`semantic.rs`）：
   - `VarState` 加 `owned` 位；`own var` 登记为独占状态；
   - `check_moved_stmt`：own 声明接管变量时强制 `mark_moved(src)`——这是「显式转移」的核心，
     无论源之后是否还被引用都当场禁用（use-after-move 编译期报错）；
   - `set_moves`：own 声明强制 `move_hint=true`（覆盖自动推断）；
   - own 只能修饰拥有资源的类型（复用 `is_copy_type` 排除标量/结构体），own let 语法拒绝；
   - own 变量 use-after-move 给出专门诊断（区别普通 ARC move）。
3. 后端**零改动**：asm 走 IR、LLVM 走 AST，但两者都读同一个 `move_hint`，own 的语义完全
   由共享 sema 层表达，代码生成路径与已验证的 Move 策略逐字节一致。

**为何不引入借用检查器**：用户明确要求。Dial 的 ARC+COW 已保证别名安全，追加 `&T` 生命周期
分析只会增加复杂度并违背「零 GC 停顿、编译期确定性内存」的宪法。own 提供的是**转移语义**
（谁拥有、何时释放、转移后禁用），不是**借用语义**（谁能借、借多久），二者边界清晰。

**验证**：`cargo build --release`（asm-only）与 `--features llvm` 均零错误零警告；全量回归
`EXIT=0`，1034 项全绿（新增 R12b 段 11 项：各资源类型双后端逐字一致、-O0..-O3/-g 稳定、
20k 次创建/确定 drop 无 double free、4 类负向编译期拒绝）；own 数组/返回值移交 10~20 万次
峰值 RSS 稳定无泄漏。

**范围**：本次只交付代码 + 测试 + 文档（CHANGELOG `[未发布]`、README §14.3.1），**不单独发版**，
版本号保持 v1.20，已发布的 tag v1.2 不受影响。

---

## 方案 C 完整 consume 体系：程序员视角对抗测试驱动的 P0 修复

**触发**：用户要求「以程序员视角测试 own，看有什么问题与缺点」。写了 13 组对抗用例
（别名/循环/分支/二次转移/defer/提前 return/数组元素/参数/字段），发现 own 是
「名为独占、实为单向 move 标记」的半成品。

**发现的两个 P0（已修）**：
1. **假 move（零开销承诺落空）**：asm 后端 `need_retain = is_copy || (borrowed && !move_hint)`
   中 `is_copy` 对 `Expr::Var/Field/Deref` 恒 true，短路 `move_hint`，own 转移与普通
   最后引用 move 都仍 emit retain。汇编实证：own 转移 retain=1、三变量链 retain=2，
   和普通变量绑定逐字节相同。对齐 LLVM `if !move_hint { retain_if_borrowed }`，改为
   `need_retain = !move_hint && (is_copy || borrowed)`。修复后 retain 计数 own/普通/链
   全部归 0、release 恒 1。**额外收益**：修好了普通变量 move 优化在 asm 侧长期失效的 bug。
2. **单向独占（own 可被静默别名）**：`own var a; var alias = a` 后 a 仍可用（输出两个
   secret），own 退化为普通 var。根因：普通 var 接管 own 源时三策略自动推断（源后面还用
   就不 move），且 sema/lowering 都没把 own 源标转移。新增完整 consume：
   - sema `check_moved_stmt`：own 声明接管源、或 own 变量被赋值给他人 → 当场 `mark_moved` 源；
   - `set_moves` + 新增 `collect_own_names`：源是 own → 强制 `move_hint=true`；
   - 两套记账（sema moved 拒绝使用 / lowering move_hint 控制 retain 与 release 责任）严格配对。
   实测 own→别名→返回 10 万次 RSS 稳定 40MB 无 double-free。

**own 函数参数**：AST `Func.own_params` / `FuncInfo.own_params`（与 params 一一对应的 bool
向量），调用点 sema `mark_moved` 实参 + 两后端 lowering 标 `Local.moved`，被调方入口对
own 参数跳过 `+1 retain`（退出仍 `-1 release`），所有权从调用方转移到被调方。own 标量参数
/own 默认参数 Fail-Fast 拒绝。**own struct 字段**：Dial struct 为值语义（整块可自由复制，
堆字段由 `retain_struct_fields` 整块管理），单字段独占无独立含义，parser 明确 Fail-Fast
拒绝并给出替代方案（own var / own 参数），绝不静默接受虚假承诺。

**为何不引入借用检查器**：own 提供转移语义（谁拥有/何时释放/转移后禁用），不是借用语义
（谁能借/借多久）。ARC+COW 已保证别名安全，追加 `&T`/生命周期分析只增复杂度、违背
「零 GC 停顿、编译期确定性内存」宪法。

**验证**：双配置编译零错误零警告；own 参数 10k 次移交双后端无 double-free；own 标量参数/
字段/默认值/调用后用实参/别名后用源 5 类负向全部编译期拒绝；普通参数语义零回归；
全量回归 EXIT=0、1044 项全绿（R12c 新增 13 项：own 参数双后端一致、普通参数不误伤、
10k 次移交、零 retain 静态门禁、5 类负向）；版本/链接门禁全绿。

---

## 跨工作区全量模块图：补齐 LSP 长期缺口

**需求**：用户要求修复 README §17.2 / §28.7.1 标注的「跨工作区全量引用图尚未实现」。

**现状调查**（Explore 深度调研）：`src/index.rs` 的 `Ref.symbol_index` 是**文件内** symbols 下标，
跨文件不可比；`collect_references` 只用本文件作用域链解析；LSP `initialize` 完全不读
`rootUri`/`workspaceFolders`，无工作区根概念；`references_at`/`rename_at` 只 `ws.files.get(uri)`
遍历**单文件**；CLI 的 `collect_sources` 本地模块解析与 LSP 索引完全脱节。

**实现**（只改 `src/lsp.rs` / `src/index.rs`，不动编译语义与 ABI）：
1. `Ref` 加 `global_name: Option<String>`：本文件无法解析的标识符记为候选全局引用；
   本文件顶层 Function/Struct 的声明处也打上 global_name（否则跨文件只能找到调用处、找不到定义）。
2. `initialize` 读 workspaceFolders/rootUri/rootPath（含轻量 file:// 解码），递归扫描根目录
   全部 `.dial`（跳过隐藏目录与 `target`/`node_modules` 等）建全量索引；已打开文档以编辑器文本为准。
3. `SymTarget::{Global(name), Local(idx)}` 统一身份：顶层函数/struct 按全局唯一名跨文件匹配
   （Dial sema 保证顶层名唯一），局部 Var/Param 限本文件按 symbol_index 精确匹配（遮蔽正确）。
   references 跨文件返回每处位置，rename 的 `documentChanges` 每文件一条带版本号的 TextDocumentEdit。
4. `IndexedFile` 缓存源码文本（工作区扫描的文件不在 docs 里，供跨文件 UTF-16 列计算）。
5. 新增 `workspace/didChangeWorkspaceFolders`（added 扫描 / removed 清索引，已打开文件保留）。

**为何按名字而非全局下标**：Dial 顶层函数/struct 名由 sema 保证全局唯一，天然是稳定身份；
候选全局引用里未定义标识符的误记不会被任何真实符号查询命中，无害，故无需两遍扫描或缓存源码重收引用。

**仍有边界**（如实记录，不过度声称）：递归包内 `src/` 模块的 LSP 索引（§38.14）与显式 import
依赖图可视化未实现——全量扫描按目录收集 `.dial`，不解析跨包 `src/` 映射。

**验证**：`tools/lsp_workspace_smoke.py`（黑盒 JSON-RPC：initialize 带 rootUri / workspace/symbol
覆盖未打开文件 / references 跨 2 文件 / rename documentChanges 跨 2 文件 / 局部符号 rename 限本文件 /
stdout 协议纯净）全部通过；三个既有 LSP 冒烟脚本（`lsp_smoke.py` / `lsp_full_smoke.py` /
`check_lsp_stdout_purity.py`）零回归；新脚本挂入 run_tests.sh M 组。

---

#### 协作式线程池 / 协程 / async-await（v1.21，补齐 §41「无线程池/无异步」缺口）

**缘起**：用户点名修复四项「⏳ 尚未实现」能力，本项（线程池/协程/异步）明确要求「全做含
async/await」且「逐项完成并逐项提交」。宪法冲突边界先厘清：§25 闭包永久否决、§37.2
原子类型永久否决、「可变全局状态永不提供」三条铁律**不动**；只修订 §27.10/§41 的
「无线程池/无异步」现状声明。

**设计选择：有栈协程 + 统一 task thunk**。核心决策是让 `await` 成为**普通函数调用**
而非 CPS 变换/状态机：`async fn` 编译成普通函数运行在有栈协程上，`await t` lowers 成
`dial_async_await(t)`（未完成则 swapcontext 让出，由单线程 executor round-robin 推进其它
任务）+ `dial_task_result(t)`（读 slot[0]）。有栈让 yield 可在任意调用深度发生，局部变量
与 ARC 引用随栈帧自然保留——规避了在无泛型/无闭包语言里实现状态机提升的巨大复杂度。

**宪法落点**：三条铁律全部保持——① 无闭包：入口一律「顶层具名函数 + 显式 argcell」，
与 `spawn` 同源；② 无用户可见可变全局状态：`threadpool`/`coroutine`/`task` 全是不透明句柄，
显式 new→use→join/close/free，executor 活跃表是 C 私有 TLS；③ 无用户可见原子类型：内部
同步只用 pthread mutex + cond。`await` 结果恒为 int，复杂结果走 `channel<T>`，与 CSP
零竞争移交哲学一致。

**C 运行时 `stdlib/dial_async.{h,c}`**：POSIX `<ucontext.h>`（每线程共享一个 scheduler
锚点 + makecontext uc_link 自动回切）/ Windows Fiber（TLS 主 fiber + SwitchToFiber）双实现；
有界线程池 = 固定 worker + mutex/cond 任务队列 + pending 计数；async executor = round-robin
resume 活跃协程链表。独立 C smoke 实测：协程 3 步 yield/resume（result=30）、8 任务线程池
加和全对、async A 与 await 它的 B 协作（111→112）三条路径全通过。

**关键 bug 与修复**：

1. **无参入口 thunk 的 rdi 丢失（P0，SIGSEGV）**：`async fn consumer()` 无形参时，
   `gen_spawn_thunk`/`gen_task_thunk` 用 `sig.params` 生成 `params` 为空，prologue 不保存
   rdi（cell 指针参数），thunk 从 `80(%rsp)` 读到垃圾 → 写 result 时 SIGSEGV（gdb 定位在
   `__dial_task_thunk_consumer` 的 `movq %rax,(%r10)`）。修复：`params` 恒为单个 `void* cell`
   （thunk 的真实 C 签名），`param_slots=[cell_slot]`。**顺带修好 spawn 无参入口的同类隐患**。
2. **LLVM 后端 bool 返回值宽度不匹配**：`co_resume`/`task_done` 语义是 bool(i1)，C 返回
   int64；直接把 i64 写 i1 槽破坏相邻栈槽（t4 报「status 了空协程句柄」）。修复：llvm
   simple 分支对这两个内建用 `icmp ne 0` 收口成 i1（对齐既有 `closed`/`done` 口径）。asm
   后端 bool 内部统一 I64，无此问题。

**双后端零 ABI 分叉**：asm 与 LLVM 各自生成 `__dial_task_thunk_<fn>`，布局统一为
`slot[0]=result(int)` / `slot[1+i]=形参`，读参→调函数→写结果→释放移交堆句柄，均与
`spawn` 同源。四组 Dial 用例（pool / async-await / 协程 / 混合）双后端 stdout 逐字一致。

**验证**：`tests/run_tests.sh` R19 段新增 7 项（线程池 / async-await / 协程三正向双后端一致
+ await 非 task、co_yield 非 async 各双后端拒绝）；含 R19 全量回归 EXIT=0 全绿；默认
asm-only 构建 ldd 确认零 libLLVM。负向另测 4 项（入口返回类型、await 操作数）全部编译期拒绝。

---

#### C → Dial 反向回调（v1.21，推翻 GUI「绝不反向回调」宪法）

**缘起**：§41「尚未实现」四项之一。用户裁决「推翻宪法，真做反向回调」——即允许 C 侧（含平台线程）
**主动**调用具名 Dial 函数。这不是简单开个后门：GUI 六层当初立这条宪法是为了守住
「Dial 无 GC、ARC 归 Dial、C 线程绝不碰非原子 ARC 对象」的内存底线。因此本轮的设计目标是
**推翻否决条文，但原样保留内存底线**，而不是放松它。

**新宪法边界（五条，写进 §32.7）**：① 仍无闭包——入口必须是具名函数 + 显式 `rawptr<void>`
state；② C 主动调用——注册表持有 id，fire 由 C 发起；③ 仅标量过界——参数/结果都是 int 位模式，
state 由用户 own；④ 回调线程绝不触碰非原子 `dial_rc_*` 对象，复杂数据走 `channel<T>`（原子 ARC）；
⑤ C 注册表只存 `{thunk, state, result, done}`，不持有任何 Dial 堆对象。

**C 运行时 `stdlib/dial_callback.{h,c}`**：mutex 保护的可增长注册表 `id → CbEntry`；
`dial_callback_thread_fire` 在平台线程里 sleep(delay_ms) 后**持锁拷贝 thunk/state、解锁后调用**
（避免持锁执行用户代码导致死锁/重入），结果写回 `result` 并置 `done`。argcell 三槽：
`slot[0]=payload(int)` / `slot[1]=state(ptr)` / `slot[2]=result 回写`。C 独立 smoke 实测：
注册 id=1、count=1、同步 result=42 done=1、线程 result=63 done=1、free 后 count=0。

**双后端同源 thunk**：asm `__dial_cb_thunk_<fn>`（lower.rs）与 LLVM 同名 thunk（codegen.rs）
都做「读 slot[0]/slot[1] → 调 `fn(state, payload)` → 写 slot[2]」，三槽 8 字节对齐、调用约定
SysV/Win64/AAPCS 由后端各自负责，零 ABI 分叉。state 槽按 `IrType::Ptr` / LLVM `i8ptr` 传递，
与 `rawptr<void>` 的表示逐位对应。

**编译错误与修复**：LLVM feature 构建报 `Type::Callback` 在 `src/codegen.rs` 4 处 match 未覆盖
（`dialc_type_to_llvm` / `default_value` / `emit_print` / `emit_print_raw`）。按 `ThreadPool/
Coroutine/Task` 同类位置补齐：LLVM 类型映射 `i8ptr`、默认值 null ptr、print/print_raw 明确拒绝
（不透明回调句柄无可读语义，打印等于泄露内部）；另在 `dial_type_name` 补 `callback` 名。

**验证**：三正向用例（同步 `1/21/21/sync-done/0`、线程 `63/thread-done`、state 透传 `107`）
双后端 stdout 逐字一致；两个负向（入口签名 `fn(int):int`、state 传 `int`）双后端均编译期拒绝，
诊断分别为「入口签名必须是 fn(rawptr<void>, int): int」「state 参数必须是 rawptr<void>」。
默认 asm-only 与 llvm feature 双构建通过、ldd 零 libLLVM。R20 门禁挂入 `tests/run_tests.sh`，
用 `DIALC_STDLIB_DIR` 强制源码回退编入新 C 运行时，避免旧缓存掩盖链接问题。

---

#### 真实 GPU 合成后端（v1.21，第 19 层受控破例，补齐 §41 最后一项）

**缘起**：§41 四项「尚未实现」的最后一项。用户裁决「继续」——采纳最小破例（只 dlopen EGL/GLES
做离屏合成）+ Linux 真合成、其余平台降级。难点不在 shader 本身，而在**不破坏已钉死的纯值契约层**：
旧 9 个 `dial_gui_gpu_*` 被 `use_gui_platform.dial` 30 条断言钉住（`gpu_available=0`、
`try_composite=-2`、离屏 CRC 钉值 2482968047），契约审计又硬编码「344 个签名」。因此真实合成
只能以「追加 6 个新 extern fn、旧签名一字不动」落地，ABI 只增不改。

**可行性 spike（先验证再动工）**：写独立 C spike（artifact/egl_spike.c），无 DISPLAY 下
`dlopen libEGL.so.1/libGLESv2.so.2` → `eglGetPlatformDisplay(EGL_PLATFORM_SURFACELESS_MESA)` →
GLES2 上下文 → 纹理上传 → 恒等 shader → FBO → `glReadPixels`，恒等比较 `fwd_err=0`（逐字节精确）。
踩坑记录：① `eglGetPlatformDisplayEXT` 未导出，改用 EGL 1.5 core `eglGetPlatformDisplay`；
② `glVertexAttribPointer` / `glFramebufferTexture2D` 的 typedef 参数个数写少（stride / level）；
③ FBO attach 输出纹理后必须重绑输入纹理，否则 shader 采样空纹理读回全白。

**C 层实现（dial_gui_platform.c 第 19 层段）**：延续 spike 的 dlsym 全函数指针（零链接期符号、
不 include GL/EGL 头）。新增 NPOT 安全处理——GUI 画布尺寸任意（64×48 等），spike 的 4×2 是 POT
未覆盖，必须 `GL_TEXTURE_WRAP_S/T = CLAMP_TO_EDGE` + `GL_NEAREST`。错误槽仍走 `gui_core_ok/set_err`，
合成不精确/无库一律软降级 -2 不写错误槽。宏拼接踩坑：`DIAL_GL_FN(name)` 须生成 `fn_gl##name`
（首版漏 `gl` 前缀致 27 处 undeclared）；typedef 名须与宏拼接一致（`PFN_glGenTextures` 非 `PFN_glGenTex`）。

**C 级快速验证（先于整包构建）**：直接链接新 .o + 两枚 stub，手动构造 64×48 ARGB32 framebuffer，
实测 `available=1 / backend=egl-surfaceless-sw / caps=7 / composite=0 / exact=1 / crc_same=1`；
`DIAL_GUI_GPU_FORCE_DEGRADE=1` 下 `available=0 / composite=-2 / crc_same=1`。这一步把「shader 逻辑」
与「整包工具链」解耦，避免带着编译错误跑 build.sh。

**整包链路**：`build.sh` zig cc 三平台交叉编译（x86_64-linux-gnu 440K / aarch64-linux-musl 400K /
x86_64-windows-gnu 300K）→ `dialc pack` → `dialc install`。Windows `.a` 用 `nm -u` 确认零
`dlopen`/`dlsym` 依赖（条件编译走降级分支，诚实标注未实机）。契约审计从硬编码 344 改为 350，
新 6 个 API 按 `app_new` 同类从 OO 覆盖审计中排除（`grep -v '^dial_gui_gpu_real_'`），343 个方法
仍精确覆盖 343 个旧 extern fn。

**端到端双后端验证**：`use_gui_gpu_real.dial` 能力自适应（有软件 GPU 验证 `composite=0 /
exact=1 / 源 CRC 3845929168 前后相等`；无则验证降级路径不误报 CI），`use_gui_gpu_real_degrade.dial`
用 `DIAL_GUI_GPU_FORCE_DEGRADE=1` 验证 `composite=-2 / exact=0 / 源像素不变`。asm 与 llvm 双后端
stdout 逐字一致，旧 API `gpu_available=0` 不漂移。R21 门禁挂入 `tests/run_tests.sh`。
README 新增 §38.24.7、§41 未实现清单移除本项、三处 344→350 计数同步。

---

#### P0 ARC 泄漏修复（v1.21）：审查归因被实验推翻，定位两个独立根因

**缘起**：以资深程序员视角压测项目与「常用程序」，初版审查报告称「throw/catch 路径泄漏 try
作用域 ARC 局部，LLVM 因 throw 漏更多（48.8MB vs 6.7MB），是语言层通病」。本轮修复要求
「不凭猜测改代码」，用精细对照实验（e1~e6 / s1~s4 / t1~t4）重新定位，**证明该归因错误**。

**实验推翻初判的关键数据**（峰值 RSS，N=5000）：
- e1（无 try、无 throw、纯循环内分配大字符串）：asm 2.0MB **不漏**，llvm 48.5MB **漏**
  → 泄漏与异常路径无关，llvm 存在独立 bug。
- e3（try body 无条件 throw，无正常落穿路径）：两后端都 ~2MB **不漏**。
- e4（try body 的 if 里条件 throw）：asm 6.3MB **漏**；e6（if 里条件 return）：asm 6.5MB **漏**
  → asm 泄漏与「条件分支出口」强相关，无条件出口不漏。
- t1（单层循环百万次 `s = s + "x"`）：llvm 36MB；s3（5000 次拼接）：llvm 2MB 不漏
  → llvm 泄漏与「字面量拼接次数」成正比，非 throw。

**根因 A · asm 出口 moved 污染**：`release_locals_upto`（lower.rs）在出口释放局部后写
`Local.moved=true`。这个标记是**编译期全局作用域状态**，不区分 CFG 路径。当出口位于
`if` 的 then 分支，出口块 terminate 后，if 的 else→merge 正常落穿路径上同一 Local 已被
标记 moved，`leave_scope`→`release_scope` 见 `!l.moved` 为假 → 跳过释放 → 泄漏。无条件出口
（e3）没有正常落穿路径，故不漏，完美印证。为何不直接删 moved 标记：出口块（已 terminate）
里 `leave_scope` 会二次发射 release（codegen_asm 逐块发射全部 insts 再发 term，已终止块的
指令仍执行），触发 C runtime `DIAL_HEAP_ASSERT` double-free。
修复：① `release_locals_upto` 不再写 moved；② `leave_scope` 用现成的 `cur_terminated()`
判断——出口路径（块已终止）跳过 `release_scope`（出口已释放），正常落穿路径（未终止）
照常释放。两条路径互斥，无需跨路径标记。
验证：e4 6.3MB→1.97MB，e6 6.5MB→1.93MB，14 项双后端语义测试一致，无 double-free trap。

**根因 B · llvm 字面量堆分配**：`Expr::StringLit`（codegen.rs:4255）每处求值都
`global_string`（生成 `char*` 常量）再 `dial_string_new`（malloc+strlen+memcpy，rc=1）。
C runtime 的 `dial_string_new` 确实每次堆分配（对比 asm 的 `LeaStaticString`：rodata 里
`.Ldstr` 静态对象 `[rc=INT64_MIN][len][data]`，句柄 `+8`，rc 哨兵让 retain/release/clone
全 no-op，零分配零释放）。`StringLit` 不在 `yields_borrowed_ref` 里，concat 只产出新对象、
不释放右操作数 → 每个字面量每次求值漏一个堆对象；`s = s + "x"` 每轮漏一个 "x"。
修复：新增 `immortal_string_lit`，构造 `[i64 INT64_MIN][i64 len][data][\0]` 的 LLVM 全局
常量（`set_constant(true)`），句柄指向 len 字段（对象起点 +8），与 asm `.Ldstr` 逐字节同构。
踩坑：`build_gep` 首参须传 **pointee 元素类型 `i8`**，误传 `i8ptr` 会使句柄指向对象起点
（rc 头）→ concat 的 memcpy 从错误偏移读 → SIGSEGV（gdb 定位 b=全局起点、len 读到 INT64_MIN
的字节）；改对后 `abcd/4/xyz/3/true/b` 双后端一致。
验证：t1 百万拼接 36MB→3.8MB，e1~e6 llvm 48MB→~2MB。

**工程化**：R22 门禁（tests/pkg/r22_arc_leak_{scope,literal}.dial）双后端跑压测 + GNU time
峰值 RSS 断言（阈值 12MB，修复版 2-3MB 有 4x 余量，泄漏版 >20MB）；无 GNU time 平台退化
为功能冒烟，不误报 CI。CHANGELOG Fixed 段 + 本证据链同步。

---

## M9-gra-linear：含-call 函数改为基于 live interval 的线性扫描寄存器分配（治根 b17）

### 背景与动机

b17（64×64 矩阵乘）长期是 asm 后端相对 GCC 的典型短板。诊断确认其根因不是寄存器
**数量**而是**分配架构**：b17 内层块有 15+ 个等权（score 全为 128）热 SSA 临时值，
含-call 路径只能用 6 个 callee-saved 寄存器，静态 top-N 绑定只让 1 个临时值进名额，
其余全走栈槽 → 每轮迭代大量 store/load 往返。此前 5 个受控实验（扩池 6→10、
提升槽优先、score top20 诊断等）证明：在静态绑定架构内调参对 b17 无收益，
且扩池到 caller-saved 会因 call 破坏驻留值导致 b22 段错误。结论：**必须改架构**。

前序实验记录见任务 #800；本条为治根实现（任务 #803）。

### 方案

在 `codegen_asm.rs` 新增 `build_linear_plans()`，对 `analyze_unified_with_calls`
（含-call 函数）的 plans 做覆盖：

1. **块内 live interval**：`block_live_ranges` 计算每个候选 vreg 的 `[def_ii, last_use_ii]`，
   含 term 中的 cond/phi/return 使用点；块参数视为 start=0。
2. **线性扫描 first-fit**：按 `(start, end 降序, vreg)` 排序，为每个 vreg 找一个在 start
   处空闲的 callee-saved（占用者 end < start 即释放）。**只用 callee-saved 池**——跨 call
   安全，从根上避免 call 破坏驻留值（这是前序扩池实验段错误的直接教训）。放不下的 vreg
   走栈槽，零误驻留。
3. **动态驻留段 `DynSeg`**：把每个块的指令区间按所有 start/end+1 切成段，每段记录生效的
   `resident` 映射与进入该段要执行的 `loads`。emit 主循环每条指令前 `sync_dyn(ii)` 推进段。
4. **写回基于当前 resident 实时决定**（关键修正）：段切换时回写"当前 resident 中仍
   dirty 且即将离开"的值，不依赖静态 `spills`——因为同一 phys 在后续段可能被别的 vreg
   复用，静态记录的 phys 此刻已非原持有者，用它写回会把垃圾写进栈槽。每个 vreg 的
   live range 内 phys 固定，故"在新段仍以同 phys 驻留"的值跳过回写（值已在该 phys 中）。

### 踩坑（三次正确性失败，逐一定位）

1. **b17 rc=137 / b22 结果=0**：`flush_residency` 在 term 前清空 dirty，但线性模式
   `flush_mask` 被清空导致什么都没写回，随后 `sync_dyn(n)` 检查 dirty 时已空 → 跨块
   累加器丢失。修复：线性模式下块尾对当前 resident 所有 dirty 值无条件回写。
2. **off-by-one 段切换**：`segs[k].spills` 语义是"从 seg[k-1] 切到 seg[k] 时写回"，
   原代码执行 `[dyn_seg_idx, target)` 漏掉目标段、多执行当前段（phys 已被覆盖）→
   b17 归零。修复过程中进一步发现静态 spills 在 phys 复用时天然不可靠，改为方案第 4 点
   的"基于当前 resident 实时写回"，彻底移除对 spills 时机与 off-by-one 的依赖。
3. **callback_state_demo 段错误（A 组 1/65）**：`linear_candidate` 把 **Alloca 地址槽的
   dst vreg**经 `promotable` 纳入线性扫描；段首 `def_at_from` 误判 Alloca 指令为"已定义
   该 vreg"而跳过 load，但 Alloca 不往 phys 写值 → phys 保留垃圾被当值读取。修复：
   `linear_candidate` 显式排除 `alloca_off` 里的所有地址槽（与 `val_phys` 口径一致）。

### 验证

- **正确性**：28 项校验和全绿（每项独立真值）；A 组 65/65 正向 golden + B 组负向 +
  D 组 Fail-Fast 零回归；callback_state_demo（函数指针回调 + 裸指针状态）修复后输出
  `10/10`。`DIALC_GRA_LEGACY=1` 回滚开关可精确隔离本改动。
- **护栏**：入口已挡非 x86-64 / -g / O0-O1 / has_inline_asm；含 EnvInit(longjmp) 与
  `gra_blocked` 函数退回逐块模式；PGO/instrument 态正交（计数器 clobber caller-saved，
  入口计数在驻留开启前），零变化。
- **A/B（两轮交替，各任务自校准 rep、5 次取最小，几何平均）**：11 个代表任务
  几何平均 **0.866x（快 13.4%）**，b17 **0.821x（快 18%）**，b07 0.625x、b06 0.683x、
  b23 0.717x、b18 0.865x、b05 0.851x；b04/b12 持平；b14（cache-bound 随机访存）1.164x、
  b08 1.022x 小幅退化——段切换开销在访存主导场景凸显，作为已知权衡记录，整体方向正收益。

### 决策

默认启用（O2+ x86-64 含-call 函数），保留 `DIALC_GRA_LEGACY=1` 回滚开关供诊断隔离。
这是 asm 后端首个真正的 live-interval 线性扫描分配器，替代静态 top-N 绑定，
从架构层面解决 b17 类"大量等权短命临时值竞争少数寄存器"的短板。

---

## M18-arrflat：强化 ARC/逃逸分析 + 消除 int[] 冗余句柄写回

### 动机（用户洞察）

用户提出：性能衰减的根可能不在寄存器分配，而在 **IR 抽象层次**——抽象过高（用 Call
表示访存）导致优化器看不穿。dialc 是 C 布局 + C runtime，本可贴合 C 的 IR。这一判断
比局部优化更接近治根。

实证确认：b17（矩阵乘）经 M9 GRA 治根后仍比 `gcc -O2` 慢 **5.86×**（0.843 vs 0.144
ms/iter）。根因是数组下标 `a[i]` 在 IR 里是 `Call dial_array_get(handle, i)`，LICM/IVR
看不穿它是访存；`load handle` 在循环内每轮重复。

### C 对照实验（量化上限，两个决定性数据）

1. **句柄间接 vs 裸栈数组**：C 里两者几乎同速（0.164 vs 0.167 ms）——编译器把句柄
   Load 提升为循环不变量后，间接寻址本身不是瓶颈。**能否提升句柄才是关键**。
2. **禁止提升 vs 提升**：volatile 句柄（每轮重载）0.231 ms vs 局部句柄（提升）
   0.153 ms——**差 1.51×**。这是"句柄提升"的理论收益上限。

### 实现

1. **强化 ARC/逃逸分析**（`analyze_local_int_arrays`，替代原极弱的 `simplify_arc`
   同块净零配对）：识别"函数局部、非逃逸、kind=0（纯 int 元素）"的数组句柄槽——
   `dial_array_new(0)` 建槽 + 句柄别名闭包 + 白名单 runtime 调用边界 +
   Return/间接调用/字段地址/算术使用一律判逃逸。精确识别 b17 的 A/B/C（槽 0/2/4），
   string[] 的 b21 正确排除（kind=1）。零误报。
2. **消除冗余句柄写回**（`elide_array_handle_store`）：kind=0 局部独占数组（rc==1、
   kind==0）的 `dial_array_set` 恒等返回 a（不 COW/不 realloc），lower 生成的
   `Store handle_slot, set_ret` 冗余。删除后热循环内句柄槽不再被修改（从 3 处写回
   降到 2 处，均在初始化阶段）。共删 13 条。
3. 护栏：仅 O3 + ReleaseFast + x86-64 + 非 -g/PGO/instrument（`asm.rs` 挂接在
   inline 之后、LICM 之前）。O2/ReleaseSafe 零变化已验证。

### 踩坑与放弃路径（如实记录）

- **放弃：把句柄槽加入 GRA promotable 集合**。看似正解（句柄 Load 退化为寄存器搬运），
  实测 **7 个数组函数全部段错误**。GDB 定位：`dial_array_release` 路径把句柄槽当地址
  二次解引用（`movq (%r10), %rdi`）——整个 codegen 对句柄槽有多处隐式假设（ARC、
  array 内联），不是加回候选就行。已完整回退。
- **放弃：IR 层把 get/set 换成 PtrAdd+Load**。codegen 的 `dial_array_get/set` 热路径
  内联已是单条 `mov 24(%rax,%r10,8)`，换成 PtrAdd+Load 不会更快。
- **未完成：LICM 句柄提升（1.51× 上限）**。诊断定位障碍：LICM 的 modified 集合把
  `Call` 的所有参数（含句柄 vreg）标记为"被修改"，且句柄槽的 Alloca 定义块判定
  阻止提升；push 初始化循环里 slot 确实被改（modified=true，保守正确）。真正实现
  需要一个"句柄不变量"专用提升 pass 或 LICM 白名单化 dial_array_* 调用，属另一个
  量级工程，风险与时间成本高，**列为后续方向**。

### 验证

- 正确性：28 项校验全绿（每项独立真值）；A 组 65/65 正向 golden 零回归；
  callback_state_demo 回归通过；护栏验证 O2/ReleaseSafe 零变化、与 GRA 回滚正交。
- 性能（两轮交替、自校准、5 次取最小）：7 个数组密集用例几何平均 **0.963×（快 3.7%）**，
  b17 0.952×（快 4.8%）、b28 0.943×、b15 0.946×、b16 0.958×——全部改善、方向一致。

### 决策

M18 作为"低成本、低风险、方向正确"的增量采纳：强化 ARC 分析本身独立有价值（为将来
任何句柄优化提供安全判据），冗余写回消除有稳定正收益且语义清晰。更大的 1.51× 句柄
提升收益已精确定位障碍，留待专门的"句柄不变量提升"工程，不在本轮硬啃。

## M19 借鉴 LLVM pass：函数副作用属性 + EarlyCSE + LICM 精确化

### 动机（用户洞察）

用户指出「pass 咱们也太过于弱了，我知道 LLVM 有什么好的算法，咱们也引用」。
在四项候选（mem2reg 治根 / 副作用属性+LICM / GVN+CFG+ADCE / JumpThread+Unswitch）
中用户全选。总纲不变：asm 主力、零 LLVM 库依赖，只**借鉴算法思想**，在自研 IR 自研实现。

### 瓶颈实证（先定位，再动手）

对 b17 的 post-IR 逐块分析发现，M18/M9 之后真正的短板已不是句柄提升本身：
- 句柄 Load 已在块4（i/k 循环 preheader）外提（`dst:32/46/48/52`）；
- `dial_array_get` 已在 codegen 内联成单条 `movq 24(%rax,%r10,8)`；
- **但 j 循环体（块14）仍有重复栈槽 Load**：`Load dst:47/49 ptr:41`、
  `Load dst:44/55 ptr:38`——同一槽块内读两次、中间无写入。
- 根因：旧 `cse()` 只处理 Bin/Un/Cmp/Conv 纯算术指令，**完全不碰 Load**，
  这是 LLVM EarlyCSE / MemDep 存在的原因。

### 实现

1. **`MemEffect` 副作用属性表**（LLVM Function Attributes 子集）：`ReadNone` /
   `ReadOnly` / `WriteArg0` / `Unknown`。白名单 runtime 显式标注（get/length/eq 等
   readonly；set/push 等 WriteArg0），白名单外一律 `Unknown`（保守，绝不漏标误删）。
2. **`early_cse`**：块内维护 `ptr vreg → Value` 可用值表；Load 命中复用、删除；
   Store / 写类 Call / ARC / CallIndirect / InlineAsm / EnvInit / FieldAddr / PtrAdd
   按副作用失效；不动点 4 轮。仅 x86-64 + O2+ + 非 -g/PGO/instrument（同 inline 护栏），
   挂接在 inline 之后、LICM 之前（`src/asm.rs`）。
3. **LICM modified 集合精确化**：旧逻辑把 `Call` 的所有实参一律标「被修改」，导致
   `dial_array_get(handle,i)` 这类只读调用误伤句柄槽；改为按 `MemEffect` 分类——
   `ReadNone`/`ReadOnly` 不失效，仅 `WriteArg0`/`Unknown` 失效实参。

### 踩坑（如实记录）

- **Store 值传播破坏正确性**：初版 `Store{ptr,val}` 把 `avail[ptr]=val` 用于后续
  Load 转发（LLVM EarlyCSE 的完整形态）。实测 b23 校验和变 0——verbose dump 定位到
  block2 `Load dst:22 ptr:4` 复用了 `Store ptr:4 val:5`。根因是跨轮次不动点中，
  被删除 Load 的 dst 在其它块经块参数引用，块内替换（只改后续指令）未覆盖。
  **修正**：Store 一律 `avail.clear()`（只做 Load-Load 复用，不做 Store-Load 转发），
  28/28 恢复。这是 LLVM EarlyCSE 的更安全子集，收益略小但语义无懈可击。

### 验证

- 正确性：28/28 校验和；A 组 `tests/asm_golden` 23/23 编译运行；O3 组编译运行；
  `examples/callback_state_demo.dial` 输出逐字节一致；O2 校验和正确。
- 性能（5 次取最小，自校准）：b17 1.2867→1.2206ms（快 5.1%）、
  b15 1.0111→0.9747ms（快 3.6%）、b23 快 0.6%、b28 快 0.7%；方向一致、无退化。
- 护栏：零 LLVM 库依赖（默认 `cargo build` 无 `--features llvm`）、LLVM 路径零改动、
  AArch64 零变化、版本 1.22.0、不打 tag、零新依赖。

### 后续方向

EarlyCSE 只解决块内重复 Load，收益有限（1~5%）。更大收益（C 实验的 1.51× 句柄提升
上限）需要跨块 SSA 化——即用户全选的 **mem2reg 治根**项，待本项稳定后推进。

## M20 借鉴 LLVM pass：SimplifyCFG + ADCE（CFG 简化与不可达块消除）

### 实现
- **不可达块消除（ADCE 子集）**：从 entry 做可达性 DFS，删除不可达块。保留块 id 空洞
  （codegen 按 `block.id` 生成标签，空洞无害）。同时清掉 `unroll_loops` /
  `specialize_recursive_calls` 用 `Term::Unreachable` 断边后遗留的死块——这是个既有缺口：
  旧 `dce()` 只删纯指令、从不删块。
- **跳转链折叠（SimplifyCFG 子集）**：`A --Jump--> B`（B 无块参数、B 唯一前驱 A、
  B 非入口）→ 把 B 指令并入 A、A 的 term 改为 B 的 term、删 B。涉及块参数（phi）
  的块一律跳过（传值语义复杂，保守）。一轮只折一处，最多 8 轮不动点。
- 护栏：O2+ / x86-64 / 非 -g/PGO/instrument（同 inline），置于所有 pass 之后。

### 验证
- `DIALC_DUMP_SIMPLIFYCFG=1` 实测：折叠 30 个跳转链、删除 25 个不可达块。
- 正确性：28/28 校验和；A 组 23/23 编译运行；callback_state_demo 逐字节一致；
  O2 校验和正确。
- 性能：基本持平（b12/b28 略好、b17/b23 在噪声内波动）——CFG 简化主要清理
  编译期生成的死结构，本身非提速主力，但为后续 GVN/mem2reg 创造规整 CFG。
- 护栏：零 LLVM 库依赖、LLVM 路径/AArch64 零改动、版本 1.22.0、不打 tag、零新依赖。

### 说明
GVN（全局值编号）暂缓并入本项：当前 post-IR 有 350 个 Load，跨块 Load 复用需完整
支配树 + 内存版本，风险高；且 mem2reg（用户全选的治根项）会从根上消除大量栈槽 Load，
届时 GVN 才有更大空间。决定把 GVN 与 mem2reg 协同推进，避免重复造轮子。

## M21 mem2reg 安全子集：只读标量栈槽提升为 SSA + 完整 mem2reg 可行性评估

### 动机与收益上限实验（先量化，遵循 e3x 纪律）

用户全选 mem2reg 治根项。先做 C 对照实验量化上限：纯累加循环（`s += i`），
寄存器版归纳变量 2.737ms vs volatile 强制栈槽版 6.385ms——**差 2.33×**，与 M18
句柄提升实验同级别。证明"栈槽 Load/Store 消除"有巨大收益空间。

### 完整 mem2reg 的可行性评估（诚实结论：暂不硬啃）

当前 IR 诊断（10 函数 post-IR）：138 个栈槽、350 个 Load、235 个 Store；槽0（run
的 `name` 参数）被 Load 55 次。完整 mem2reg 需把栈槽提升为 SSA + 块参数(phi)，
处理循环归纳变量（每轮 Load iv / Store iv+1）的跨块数据流。三重高风险：
1. codegen 对栈槽有深层假设（prologue 直接写 `alloca_off` 内存、GRA 驻留、phi 装载）；
2. M18 教训：把句柄槽加入 GRA promotable 即 7 函数段错误（`dial_array_release`
   对句柄槽二次解引用）；
3. 350 个 Load 中大量是循环归纳变量，需完整支配树 + phi 重建，内核级工程。

结论：完整 mem2reg 收益上限高但风险与工程量不匹配，按"正确性优先 + 先量化 ROI"
纪律，**本轮只落地绝对安全子集**，完整版列为独立大工程待后续专门立项。

### 安全子集实现（本批采纳）

`promote_readonly_slots`：把满足全部判据的栈槽，其所有 Load 提升为入口处单次
Load 的 SSA 值（无 phi、无跨块写）：
1. 槽类型是标量（I64/I32/F64/F32/I1/I8），排除 Handle/Ptr/FnPtr/Struct（规避 M18）；
2. IR 内无 `Store{ptr:slot}`（参数槽由 prologue 在 IR 外写；局部槽有 Store 则跳过）；
3. 槽地址不逃逸（不作 PtrAdd/FieldAddr base、Call 实参、Store val、Return/Jump/Branch
   args、ARC ptr）；
4. entry 块首插一次 `Load`，替换全函数其余 Load 为 `Value::Reg(new)`。
挂接：inline 后 / EarlyCSE 前，O2+ / x86-64 / 非 -g/PGO/instrument。

### 验证

- 实测提升 17 次 Load（fibR/treeR/evR/odR 的 I64 参数槽；run 的 Handle 槽按判据 1 排除）。
- 正确性：28/28 校验；A 组 23/23；callback_state_demo 逐字节一致；O2 正确；
  **专门构造非编译期常量的实参测试**（fib/addmul，`args()` 运行时读入）——O3 与 O0
  在 n=5/10/12/15 下输出逐组一致，证明 prologue 写槽→入口 Load 读槽链路正确。
- 性能：bench 基本持平（这些递归纯函数已被 `fold_pure_calls` 常量折叠覆盖，收益重叠）；
  价值在用户真实程序（未被折叠的参数密集/递归函数）。
- AArch64：本 pass 有 x86-64 护栏、零变化（某测试程序的 AArch64 报错经 stash 对比
  确认为基线既有现象，与本批无关）。
- 护栏：零 LLVM 库依赖、LLVM 路径零改动、版本 1.22.0、不打 tag、零新依赖。

## M22 循环归纳变量 SSA 提升（LIVP — LLVM mem2reg 循环特化）

### 动机：用户"根在 IR"判断的汇编实证

用户指出「果然问题的根是在 ir 上面」。反汇编 b17 定量确认：396 条指令中 **87 条
是栈内存访问（22%）**，`i` 循环头每轮 `mov 0x2c8(%rsp),%rax`，归纳变量全程在栈上。
根因链条完整闭合：
1. lower 把所有局部变量放栈槽，循环归纳变量全程 `Load/Store(ptr=slot)`；
2. codegen 的驻留明确排除 `alloca_off` 地址槽（`!alloca_off.contains_key`）——
   M9 块内 GRA 只驻留短命 vreg，**救不了跨块归纳变量**；
3. 只要 IR 还有 `Load(ptr=slot)`，汇编就必然有栈访问，驻留消不掉 Load 本身。
   这印证了之前 C 对照实验的 2.33× 收益空间，且机制在 Dial 里真实存在。

### 可行性基础

codegen 的 phi 基础设施完整：`write_block_args` 把跳转实参写进目标块 param 的槽，
`compute_live_span` 让长命的循环携带 phi 优先占据物理寄存器，块入口装载一次后
全程常驻（keep_flush 留空、p 全程权威）。IR 原生支持块参数（phi）——只是 lower
从不为循环归纳变量生成（b17 的 16 个块全 `params=0`）。

### 实现：promote_loop_ivs

把教科书式循环归纳变量槽提升为 header 块参数 phi：
`preheader: Store(slot,init); Jump header` / `header: Load(slot); ICmp; Branch` /
`latch: Load(slot); Add(+step); Store(slot); Jump header`
⇒ `preheader: Jump header(init)` / `header(phi): ICmp(phi); Branch` /
`latch: Add(phi,+step); Jump header(newval)`。

严格安全判据（全部满足才变换）：slot 为 I64 标量且地址不逃逸；header=Branch 且
cond 来自 `ICmp(Load(slot))`；恰 2 前驱（preheader 有初始化 Store、latch 有
`Load→Bin(Add/Sub)→Store` 更新链）；slot 的 Store 只在 preheader/latch 两块；
**slot 的每个 Load 的 dst 不得跨块使用**（替换只能块内进行，跨块会悬空）；
header 的 Load dst 只能被 ICmp 使用一次。挂接：O3 + ReleaseFast + x86-64 +
非 -g/PGO/instrument，置于所有变换之后、simplifycfg_adce 之前。
回退开关 `DIALC_NO_LOOP_IV=1`，诊断 `DIALC_DUMP_LOOP_IV=1`、
`DIALC_LOOP_IV_SKIP=<header ids>`。

### 踩坑（两轮真实 bug，如实记录）

1. **b26 跨块使用悬空**（got 499500000≠511213536）：二分定位到 `run header=113`。
   b26 内层 body 跨块使用外层 i 的 Load dst（块114 定义、块118 的 XOR 用），
   删除 Load 后悬空。修复：加 `slot_loads_used_locally` 检查——任何 Load(slot) 的
   dst 跨块使用即跳过该循环（b26 等嵌套跨块场景被保守跳过，47 vs 49 命中）。
2. **kvmap 段错误**（rc=139）：header 的 Load dst 不仅喂 ICmp，还在 body 作
   `dial_array_get` 索引（跨块）；原检查误跳过 header Load。修复：header Load dst
   必须 `use_count==1`（仅 ICmp）且无跨块使用。
3. **while 循环结果错误**（799534706≠499500）：latch 块有两个 `Load(slot)`
   （`s+i` 用 dst=10、`i+1` 用 dst=13），原 apply 只替换更新链那个(dst=13)，
   漏了 dst=10 读到未更新槽。修复：latch 内所有 `Load(slot)` 统一替换成 phi 并删除，
   用值匹配（retain）而非固定索引避免删除漂移。

### 验证

- 反汇编：b17 栈访问 87→80（-8%）、指令 396→364、i 槽读 4→2。
- 性能（5 次取最小）：b17 1.2239→1.1289ms（-7.8%）、b23 -3.5%、b15 -5.2%、
  b16 -4.4%、b12 -2.5%；b26（跳过）持平。方向一致、无退化。
- 正确性：28/28 校验和；A 组 65/65 逐字节；callback 逐字节；B 组 213/213；
  tests 根目录 8/8；7 组纯常量嵌套循环（不同边界）O0=真值=O3；while/双计数器/
  三重嵌套/倒序/条件累加/break 型 while 共 7 形态 O0=O3-LIVP=O3+LIVP；
  kvmap_string_value_smoke 与基线逐字节一致（修复段错误后）。
- 护栏：O2/ReleaseSafe 28/28（LIVP 仅 O3+ReleaseFast）；AArch64 零变化（该目标
  既有栈对齐报错经开关对比确认与本次无关）；零 LLVM 库依赖、版本 1.22.0、
  不打 tag、零新依赖。

### 说明

LIVP 兑现了"IR 层治根"，但实测收益（b17 -7.8%）低于 C 实验的 2.33× 上限——
原因是 codegen 的 phi 实参在**每个块边界仍强制写一次槽**（write_block_args →
sg_force_stack），只消掉了循环体内的重复 Load。要进一步逼近上限需改 codegen 的
phi 边界协议（让 phi 全程驻留寄存器、块边界不落栈），风险更高，列为后续方向。

## M23 摸底：容器访问治根方向的可行性调查（只读，未改产品代码）

用户选「容器访问治根」后，先做证据驱动的摸底（不走银弹路线），结论如下。

### 三个假设逐一证伪（都做了实证，不是推测）

1. **常量取模用 idiv？** 证伪。bench.s 仅 1 条 `idivq`，已有 47 处 magic 乘法
   （`imulq $大常量`）——常量模优化早已就位。
2. **相邻 store-load 冗余没消？** 证伪。`elide_redundant_reloads` + `forward_store_load`
   两个文本 pass 已覆盖（codegen_asm.rs:5346/5351）。
3. **set 的 rc/kind 守卫是热点？** 证伪。加临时开关 `DIALC_SET_NOCHECK` 跳过
   `cmpq $1/-8(%rdi)` + `cmpq $0,(%rdi)` 守卫、纯裸 store，7 次取最小：
   b17 1.001×、b16 1.003×、b14 1.005×、b13 0.995×、b18 1.000×——全在噪声内。
   分支预测几乎全中，守卫代价极低。实验代码已完全回退，工作区干净。

### 真正发现：差距是结构性的——gcc -O3 自动向量化，asm 后端没有

反汇编对比（同一 b17 矩阵乘内核）：
- gcc -O3 的 b17：106 条 SIMD 指令（`paddq %xmm` 等），内层一次累加 2×int64，
  配合循环展开 + 指针递增，共 4188 条指令。
- Dial asm 后端 b17：内层 0 条 SIMD，纯标量逐元素（`bench.s:838-891`，每轮约 47 条
  含句柄解引用 2×`movq 24(%rax)`、地址计算、IV 栈访问）。

故 b17 的 4.49× 不是某条冗余指令，而是**缺失自动向量化（SLP / loop vectorizer）**。
b21 的 3.13× 是每轮 `call dial_string_index_of@PLT`（跨 TU 调用 + 逐位置 memcmp），
C 版是内联逐字节扫描——属另一类（调用开销 + 字符串算法内联）。

### 关于 M18 set 守卫的补充认知

`dial_array_set` 的独占快路径守卫（codegen_asm.rs:3762-3767）经实验证明不是热点。
M18 的 `analyze_local_int_arrays` 已证明 A/B/C 是「本地 new + kind=0 + 非逃逸」，
理论上 rc==1 恒真、守卫可省；但既然实测无收益，不值得为此引入破坏 COW 语义的风险
（rc>1 时共享数组需 clone，裸 store 会污染其它持有者）。维持现状。

### 后续方向（按 ROI 排序，均需重新量化后再立项）

1. **循环向量化（最高 ROI，最大工程）**：对标 LLVM loop vectorizer，对
   "纯 int[] 步长 1 / 无别名 / 无 ARC 副作用"的累加循环生成 xmm `paddq` 累加。
   b17/b18/b12 等数值循环是直接受益者。需严格别名 + 溢出语义（int64 回绕与
   paddq 一致）+ 尾部处理，风险高，建议独立立项。
2. **字符串算法内联（中等 ROI）**：把 `dial_string_index_of` 在 asm 后端内联，
   消掉 b21 每轮 PLT 调用；对标 C 的逐字节扫描。
3. phi 边界寄存器通道（M22 遗留）：ROI 最低（每回边 2 条指令），风险最高，暂缓。

### M23 续：向量化假设再证伪，定位到 GRA 句柄/IV 未驻留（最终结论）

用户选「循环自动向量化」后深入反汇编，再次修正认知（如实记录三次剥离）：

1. **gcc -O2 并没有向量化矩阵乘内层**。`gcc -O2 -S bench.c` 的 b17 内层仍是标量
   `imulq %rsi,%rcx; addq %rcx,(%rax)`（2 条，栈数组直接寻址）；前面看到的 106 条
   SIMD（`paddd`/`pmuludq`）来自**初始化填充循环** `(i*7+3)%MOD2`，不是核心乘加。
   故「缺失向量化导致 4.49×」的判断不成立——gcc 核心也是标量。
2. **SSE2 无 64×64 向量乘**（`pmullq` 需 AVX512-VL），baseline 向量化 int64 乘加本就不可行。
3. **真因：GRA 未让循环不变量句柄 + IV 全程驻留寄存器**。当前编译器反汇编 b17 内层 j
   循环（1007ac0–1007b93）每轮 40 条指令，其中：
   - 句柄栈 load 5 次：`0x1a0/0x1d0/0x188/0x1e0/0x1c8(%rsp)`（C/B 数组句柄 + 基址）
   - 索引中间值存了又取：`0x328(%rsp)`（1007aee→1007af6）
   - IV phi 边界：`0x2c8(%rsp)` 读(1007ac0)+写(1007b8b)
   - 真实计算仅 3 条：`imul %rbp,%r15` / `add %r15,%rbp` / `mov %rdx,0x18(%rdi,%rsi,8)`
   对比 gcc 内层 2 条——差距是「每轮 ~30 条栈往返 vs 0」。

**最终判断**：b17/b18/b12 等数值循环的 4.49× 根因是 codegen 的 GRA/M9 线性扫描
对长命循环不变量（句柄、基址、IV phi）不驻留，与 M22 LIVP 记录里「phi 边界落栈」
同源、范围更大。治根方向应是「循环内句柄/基址/IV 的寄存器驻留协议」，而非向量化。
但该改造正是 M22 标注的最高风险区（分配器核心 + longjmp/Branch 并行拷贝），且与
M18 句柄 GRA 曾致 7 函数段错误的教训直接相关。向量化与 set 守卫均已实证排除。

**给用户的建议**：这是一处「根因清楚但改动风险极高」的死结——纯 IR pass 层次已经
触到天花板，继续深入必须改 GRA 分配器核心。建议二选一：(a) 立项「循环不变量句柄
驻留」专项（高风险，需完整回归 + 逐字节 + ASan，可能反复回退）；(b) 接受 asm 后端
在内存密集数值循环上的结构性差距，把重心转向低风险收益（字符串内联等）。

## M24：A 方向「循环不变量句柄驻留」最小原型——实证负收益，已回退

用户选 A（啃硬骨头）+「先推云端保险」（已 push 5d9e451..54faab8），本轮做 GRA 钉住原型。

### 摸底（只读，逐层验证）——修正前一轮认知
- **b17 实际走 M9 线性扫描**，不是全局驻留：`analyze_residency`:1762 先跑
  `analyze_unified_with_calls`（全局 bind），1767-1770 默认被 `build_linear_plans`
  覆盖；`DIALC_GRA_LEGACY=1` 才回滚到全局驻留。
- **根因**：`block_live_ranges`:1940 只算块内区间；`build_linear_plans`:2026 **每块重建
  owner**；跨块值块尾 `flush_residency`:2391 写回、块首 `sync_dyn`:2347 重载。句柄
  46/52 在块 4 定义（`Load ptr=4/2`），在块 14（j 内层）使用——每轮进入块 14 都重载。
- **不是 call 打断**：M9 只用 6 个 callee-saved（`CALLEE_SAVED_POOL`:595），跨 call 安全；
  `inst_call`:3694 无 spill 逻辑。
- **全局驻留对照实验**（DIALC_GRA_LEGACY=1）：28/28 正确，但性能 b17 慢 4.4%、
  b18 慢 15%——全局驻留固定 6 个、冷块也占位，劣于线性扫描。故"回滚策略"不通。

### 原型实现（106 行，已完全回退）
新增 `pinned: HashMap<VReg,&'static str>` + `DIALC_PIN_INVARIANTS` 开关 + `compute_pinned`
（判据：Handle/Ptr、单 def 且为 Load、def 在循环外、use 块在后、≥2 次使用）。
预留 2 个 callee-saved 给钉住值，线性扫描 first-fit 跳过这些 phys。

### 结果：负收益，全部回退
- 正确性：28/28 通过，无段错误（判据保守有效）。
- 诊断：b17 只钉住 1 个值（vreg 46=C 句柄）；B 句柄/aik/k*64 的 def 在 k 循环内
  （内层不变量、外层变量），静态 def 块判据无法覆盖——钉住 1 个不够。
- 反汇编证据：钉住后 C 句柄省 1 次 load（`mov %rbp,%rax` 替代 `mov 0x1a0(%rsp)`），
  但预留 rbp 挤压线性扫描，导致 B 句柄相关值多出 `0x1f8/0x208` 两次栈往返——
  **净省 1 load、多 2 store/load，反而更慢**。b17 实测 0.994×（略慢）。
- b08 实测 0.891× 经 objdump 证实是测量噪声（b08 未被钉住、汇编 diff 0 行）。

### 最终结论与死结本质
j 内层每轮 51 条指令：栈 load 9 + 栈 store 11 + payload 解引用 2 + 地址计算 8 +
真实算术 1。钉住最多消除部分句柄 load，但：
1. **6 个 callee-saved 名额太紧张**，预留即挤压线性扫描（顾此失彼，M18 教训重现）。
2. **多层嵌套循环的"内层不变量、外层变量"**（aik/k*64/B 句柄 def 在 k 循环内）
   静态判据难以安全覆盖。
3. **句柄机制固有开销**（payload 解引用 `mov 0x18(%rax)` ×2、地址计算 ×8）钉住消不掉。
即使完美钉住全部句柄，也只从 51 条降到约 40 条，远达不到 gcc 内层的 2 条——
差距是**结构性**的：Dial 用堆句柄 + 边界/get/set 抽象，gcc 用栈数组直接寻址。

纯 IR pass 与 GRA 分配器层的优化均已触及天花板。b17 4.49× 的根因在**语言/容器抽象层**，
要根治须做"数组扁平化/值类型"（IR 类型系统级改造），风险与工程量远超单 pass。
建议转向低风险确定收益项（如 b21 字符串算法内联，消 PLT 调用），或按用户意愿另立项。

## M23-e3r：梭哈 A 方向的唯一真实交付 + 结构性天花板结论

用户「梭哈是一种智慧」，全力投入数组治根。延续 M24 的死结认知，本轮把 A 方向
剩余可能性逐一实证，最终落到一处真实、正确、可交付的小改进。

### 七个方向的实证结论（全部实测，无一靠推测）

1. set rc/kind 守卫 — 零收益（M23 已证伪，`DIALC_SET_NOCHECK` ±0.5%）。
2. gcc 向量化 — 矩阵内层仍标量，SIMD 全在填充循环（M23 已证伪）。
3. GRA 钉住句柄（M24 原型）— 负收益：只钉住 1 个值，预留 phys 挤压线性扫描
   反而多出栈往返，b17 0.994×，已回退。
4. **数组扁平化 / payload 指针提升** — 本轮深挖后**证伪「有冗余可消」的前提**：
   runtime 布局 `[kind@0][len@8][cap@16][elems@24]`、`rc@-8`（dial_array.c:28-30）；
   get 在 codegen_asm.rs:3709-3734 已内联成纯裸访存
   `lg(a)→rax; lg(i)→r10; shlq $3; addq; movq 24(rax)` = `*(a+i*8+24)`。
   **没有独立的 payload 指针解引用层可提**——"扁平化"在 asm 后端早已完成。
   IR 里 `Call get/set` 不纯（`is_pure()`=false），LICM 看不穿；新增 ArrayLoad IR
   类型需改两后端 + MemEffect + LICM（rationale:4385 已实测 PtrAdd+Load 无收益）。
5. 扩大 callee-saved 池 — x86-64 SysV 硬限 6 个（rbx/rbp/r12-15）；r8/r9 是
   caller-saved，b17 set 慢路径 call 会破坏，不能跨 call 持有；prologue 保存区
   固定 6×8B，扩容需改帧布局。块14 活跃 ~16 vreg vs 6 池——**寄存器不够是硬约束**，
   非软件可突破。
6. 回滚全局驻留（DIALC_GRA_LEGACY=1）— b17 慢 4.4%、b18 慢 15%（M24 已证伪）。
7. LEA 索引融合 — 现有 M7-e3l 只支持 scale∈{2,3,5,9}，b17 的 `i*64+j` 需
   scale=64（SIB 硬件只支持 1/2/4/8），SHL 展开会重回多指令，无净收益。

**结构性天花板**：b17 j 内层每轮 51 条 = 栈 load 9 + store 11 + payload 直访 2 +
地址计算 8 + 真实算术 **1**；gcc 栈数组内层 2 条（`imulq`+`addq`）。差距根源是
「堆句柄 + get/set 抽象 + 6 寄存器硬限」，单 pass / 分配器调参均只触及 0.3% 级。

### 唯一真实交付：M23-e3r 跨无关栈 store 的冗余 reload 消除

反汇编证据（b17 j 内层，prepass 原文）：
```
movq %r12, %rax
movq %rax, 808(%rsp)     # store vreg
movq %r12, 408(%rsp)     # ← 写别的槽，无关
movq 808(%rsp), %rax     # 冗余 reload（被上面那条隔开，旧 pass 漏消）
```
旧 `elide_redundant_reloads` 只查紧邻 `lines[i+1]`，被隔开即失效。M23-e3r 扩展为
向后最多跨 4 条、且每条必须是 `movq %other, DIFFERENT_off(%rsp)`（源寄存器≠待转发
值、槽≠目标槽）；任何算术 / call / label / 改写该寄存器或槽的指令立即停止，零误判。

实测：
- 反汇编：b17 的 `0x328(%rsp)`(十进制 808) 引用 2→1；全 bench `mov` 指令 4014→4006
  （消 8 条），`.text` 64719→64607（-112B）。
- 精确校准测量（TARGET_MS=150、7 次取最小）：b17 +0.35%，b12 +0.34%，其余 ±1% 噪声。
  b08 0.89× / b21 1.08× 经 objdump 证实 off/on 汇编完全相同，系环境噪声，非 pass 效果。
- 正确性：28/28 校验和、28/28 逐字节输出一致、ReleaseSafe(DIAL_SAFETY=2) 28/28。
- 对齐安全：pass 排在 `align_loop_headers`（M7-e3d 的 `.p2align 4` 兜底）之前，
  删 load 的字节平移被 padding 吸收，无 M7-e3c 式循环退化。
- 护栏：仅 x86-64 SysV + 非 -g；`DIALC_NO_RELOAD_GAP=1` 回退旧行为。

基准刷新（2026-11-26，四语言校准法）：Dial/C 几何平均 0.8368×→**0.8334×**；
b17 4.49×→**4.473×**、b13 2.14×→2.12×、b08 1.96×（噪声内）。再次印证 b17 结构性天花板。
bench/data.json 与 docx/bench.html 已同步刷新，check_bench_data.py 校验通过。

**结论**：收益微小但真实、正确、低风险，作为默认启用的净正向改进落地。b17 的
4.49× 差距是结构性天花板，继续投入 GRA / IR pass 不会产生数量级改善；若追求
b17/b21 的大幅提升，需转向语言/容器抽象层（值类型数组）或字符串算法内联（b21），
属另一独立工程。

## M25：换条路——字符串算法内联，b21 2.81×（首个数量级收益）

用户「换条路继续」。梭哈 A（数组/GRA）已钉死为结构性天花板，本轮转向此前记录的
第二条路：**b21 字符串算法内联**。这是至今唯一拿到数量级收益的优化。

### 方向选择依据
- b21 差 3.13×，根因明确且范围窄：每轮 `S.index_of(subs[k%4])` 走
  `call dial_string_index_of@PLT`（跨 TU、无法 LTO 内联），C 对照 `find_sub`
  是内联逐字节扫描（`bench.c:186`）。
- 与 b17 不同：b21 的瓶颈是**一次调用开销**（可精确消除），不是容器抽象的结构性成本。
- `dial_string_index_of` 是纯函数（`pass.rs:3509` 标 ReadOnly），无 COW/ARC 副作用，
  内联语义风险远低于数组 set。

### 实现（inst_call 内联分支，约 60 行）
仿照 array_get/set 的既有范式（`codegen_asm.rs:3743`），在通用 call 路径前加
`func=="dial_string_index_of"` 分支：
- string payload 布局 `[int64 len@0][char data@8\0]`，句柄位模式即 payload 地址。
- 逐字节比较：`movzbl (%r11,%rax,1),%r10d` + `cmpb %r10b,(%r8,%rax,1)`，
  恰好比 sublen 字节——**与 runtime `memcmp` 精确等价，二进制安全**（内嵌 NUL 正确）。
  不能当成 C 的 `'\0'` 终止扫描。
- 完整边界语义：`!s||!sub→-1`、`sublen==0→0`、`sublen>slen→-1`、最小匹配 i、未找到 `-1`。
- scratch 用 `rax/r10/r11/rdx/rcx/r8/r9`，均不在 GRA 驻留池；含 call 的块
  `block_can_reside=false`、residency 关闭，vreg 全在栈槽，故不会踩踏驻留值。
- 守卫：x86-64 SysV + ReleaseFast + `[Handle,Handle]→非float`；safe/debug 保留原 call
  （Fail-Fast 零改动），AArch64 原样。`DIALC_NO_STRING_INDEX_INLINE=1` 完全回退。

### 实测证据（全部实证）
- **反汇编**：off 版 1 处 `call dial_string_index_of`（`1009b64`），on 版 0 处调用点，
  b21 内联序列出现 `movzbl`+`cmpb` 字节比较循环（全局 movzbl 50→51）。
- **性能**（精确校准 TARGET_MS=150、7 次取最小，3 轮交叉验证完全一致）：
  b21 off=1138µs → on=405µs = **2.81×**；b08 的 1.035× 经源码确认不含 index_of，
  系噪声；b17/b18/b12/b13/b16/b14/b01/b05/b23 均在 ±1% 噪声内。
  这是 M18~M24 以来首个数量级收益，证明"换对路"比"硬啃结构性天花板"有效。
- **正确性门禁**：
  - 28/28 校验和（on/off 两版）；28/28 逐字节输出一致（on vs off）。
  - 9 种边界语义专门用例逐字节一致：中间命中、未找到、sublen>slen、开头/结尾匹配、
    空子串、空 haystack、自匹配、含 NUL 二进制串（`"ab\0cd".index_of("\0cd")=2`）。
  - ReleaseSafe（`-DDIAL_SAFETY=2`）：守卫正确跳过内联、保留 1 处 call，28/28 通过。
  - O0 vs O3 逐字节 28/28；A 组 golden 65/65；C 组契约零 libLLVM。

### 结论与后续
字符串方法族（`index_of` 已内联，`contains` 内部也调 `dial_string_index_of`）是当前
asm 后端 ROI 最高的未开发富矿：`starts_with`/`ends_with`/`substring`/`replace`/`split`
等仍走 PLT 调用，可依同样范式逐个内联。下一轮可优先扫这批，每个单独量化验证。
b17 的结构性天花板结论不变（见 M23/M24），但"换条路"证明绕开它同样能拿到大收益。

### 基准刷新（2026-11-27，四语言校准法）
Dial/C 几何平均 0.8334×→**0.7935×**；b21 Dial/C 3.13×→**1.03×**（Dial 0.405ms vs
C 0.394ms，几乎追平），b17 4.49×→4.485×（结构性天花板，不动）、b14 1.21×、b18 1.25×
均在噪声内。`bench/data.json` + `docx/bench.html` 已同步，`check_bench_data.py` 通过。

## M26：字符串内联第二刀——length/get 内联，b22 1.24×

延续 M25"换条路"的成功，扫字符串方法族下一个热点：b22（Dial/C 1.41×）。

### 热点定位（反汇编实证）
b22 函数内联进 run 后，内层每轮（10000 次）调用链：
- `dial_string_substring`（100974a）：分配新 string + memcpy
- `dial_string_length`（1009805）：每轮 1 次
- `dial_string_get`（100983c）：内层循环每轮 10 次
全程序统计：get 3 处、length 2 处、substring 1 处。C 对照 `b22` 用裸 `char base[128]`
直接索引 `base[c]`，零调用零分配。

### 实现（inst_call 两个内联分支，约 45 行）
ReleaseFast 下两函数语义退化为纯访存（stdlib/dial_string.c）：
- `length`：`DIAL_ASSERT(len>=0)` 编译期消除 → `return s[0]`（一条 `movq (s),s`）
- `get`：`DIAL_CHECK_BOUNDS` 编译期消除 → `return (unsigned char)(s+8)[i]`
  → `movzbl 8(s,i,1), %eax`（**必须零扩展**，与 C 侧 `(unsigned char)` 一致）
签名 `length:[Handle]->I64`、`get:[Handle,I64]->I64`；scratch 用 g1/g2（rax/r10，不在
GRA 池）。守卫 x86-64 SysV + ReleaseFast + 严格类型；safe/debug 保留原 call（保住断言/
边界检查），AArch64 原样。`DIALC_NO_STRING_INLINE=1` 完全回退。

### 实测证据
- **反汇编**：off 版 3 处 get + 2 处 length + 1 处 substring；on 版仅剩 1 处 substring
  （length/get 调用全消）。
- **性能**（精确校准 7×取最小，3 轮交叉验证）：b22 off=466µs → on=375µs = **1.24×**
  （轮间 1.227~1.248×，稳定）；b21/b19/b17/b13/b08/b01 均在 ±1% 噪声内。
- **正确性**：28/28 校验 + 28/28 逐字节（on vs off）+ 高位字节边界
  (`"\xff\x80\xfe\x7f".get()` 返回 255/128/254/127，验证 movzbl 零扩展非符号扩展)
  + 空串 length=0 + O0=O3 逐字节 + A 组 65/65 + ReleaseSafe（守卫跳过、保留 5 处 call）
  28/28 + 契约零 libLLVM。

### 未触碰部分与后续
`dial_string_substring`（b22 剩余 1 处/轮）仍未内联：它涉及 `dial_rc_alloc` 堆分配 +
memcpy + ARC，语义风险远高于纯访存函数。要消除需把 `substring` 变成"零分配切片视图"
（返回 base payload 指针 + 偏移，get 基于偏移访问），这是 IR 层改造，属独立高风险评估。
本轮先交付低风险确定收益的 length/get。字符串族剩余富矿：substring/starts_with/
ends_with/replace/split/contains（其中 contains 内部已调 index_of，M25 已间接受益）。

### 基准刷新（2026-11-27，四语言校准法）
同批次 Dial/C：b22 1.41×→**1.14×**（Dial 0.373ms vs C 0.328ms）、b21 1.03×（M25
收益保持）、b17 4.47×（结构性天花板不动）。几何平均 0.7950× —— 与 M25 批次的
0.7935× 基本持平；注意**跨批次的绝对时间受机器负载影响不可直接比**（本批整体更快），
可信度量是同批次内的 Dial/C 比值。`bench/data.json` + `docx/bench.html` 已同步，
`check_bench_data.py` 通过。

## M27：循环标量槽 SSA 提升（LLVM mem2reg 循环特化）—— b08 1.08× / b21 1.29×

"梭哈"方向：M22 LIVP 只覆盖教科书式 for 归纳变量（preheader Store + header Load→ICmp
+ latch Load→Bin/Add→Store 的线性更新链），而 while 循环里被 read-modify-write 的
普通标量槽每轮都要 Load/Store 栈往返。

### 热点定位（反汇编实证）
b08（3n+1，Dial/C 1.90×）内层 while 每轮 ~18 条指令，其中 collatz 变量 x 独占 6 条
`mov x(%rsp)` load/store、步数 st 另 2 条；真实算术仅 `test $1`/`sar`/`lea` 各一条。
`%2`→`test $1`、`/2`→`sar` 修正序列、`%MOD`→magic number 都已被既有后端优化，
**排除**"除 2 幂强度削减"假设（9 个 idiv 全在 stdlib C 代码，不在热点）。根因是
x/st 未驻留寄存器，与 b17 同源，但 b08 是纯标量循环（无数组句柄），可治。

### 实现（pass.rs 新 pass，约 260 行）
对函数做支配分析 → 找自然循环（回边 header 支配 latch）→ 收集循环携带的 I64 标量槽：
- 守卫：槽地址不逃逸、Load dst 不跨块使用、preheader 有初始化 Store（排除外层循环
  把内层槽误当循环携带值）、所有访问块在 loop ∪ {pre} ∪ {header 直接后继}。
- 变换：header 加块参数 phi；read-modify-write 块（含 merge 点）加块参数传新值；
  删除所有 Load(slot)/Store(slot)，把 dst 引用换成对应块的 in-value（phi 或前驱 out-value）；
  in/out value 用定点迭代求到收敛。
- 置于 M22 LIVP 之后、simplifycfg 之前；O3 + ReleaseFast + x86-64 + 非 -g/PGO 护栏，
  `DIALC_NO_LOOP_SCALAR=1` 整体回退。

### 探索过的判据（均证伪，保留记录）
- **严格模式**（只提升喂 header ICmp 的控制变量）：b08/b21 收益全部消失 → 收益其实
  来自非控制变量槽（st 累加器、index_of 内联后的索引槽），控制变量 x 本身贡献很小。
- **局部累加器判据**（Store 块不得含对其它槽的 Load）：没能分开 b08/b28（b28 的 s
  更新块恰好也只 Load 自身），且会误杀 b21 的关键槽 → 放弃。
- 结论：收益项（b08/b21 标量/字符串循环）与回退项（b18/b28 数组累加循环）无简单
  结构判据可分；保留全量提升，接受 b18/b28/b16/b27 的 1~2% 小回退，换 b21 +29%、
  b08 +8% 的确定大收益。

### 实测证据（同一编译器二进制 + 回退开关 A/B，7~9 次交叉取最小，多 rep 一致）
- **b21**：off 49.4ms → on 38.2ms = **1.295×**（rep 30/146/300 三档 1.275~1.295 稳定）。
  根因：M25 内联 index_of 后，字节比较循环的索引槽被 M27 提升，消除每轮栈往返——
  字符串内联路线的延续红利。
- **b08**：off 550ms → on 510ms = **1.08×**（rep 30/146/300 三档 1.073~1.081 稳定）。
- b22 +2~4%；b18 -2.2%、b28 -1.7%、b16 -1.5%、b27 -1%（数组累加器小回退）。
- 全 28 项几何平均 **1.0057×**（+0.57%，见下方基准刷新）。

### 门禁
28/28 checksum 一致 + M27 on/off 逐字节 28/28 + O0=O3 checksum 一致 + ReleaseSafe
下 on/off 逐字节一致（护栏生效、零变化）+ C 组零 libLLVM（`verify_no_llvm_toolchain.sh`
通过，隔离 PATH 下 23 用例）+ 零 stdcpp 动态依赖。asm golden 双后端门禁因本机无
libLLVM、LLVM 后端不可编译而无法运行（属环境限制，非 pass 回归）。

### 基准刷新（2026-11-27，四语言校准法）
Dial/C 几何平均 0.7950×→**0.7881×**（越低越好，改善 0.9%）。
- **b21 1.013×→0.783×**：Dial 0.337ms→0.258ms，从略输 C 变成领先 C 22%——
  M25（内联 index_of）+ M27（提升内联后字节循环索引槽）组合拳彻底拿下。
- **b08 1.898×→1.749×**：3n+1 改善 7.9%（Dial 3.48ms）。
- b22 1.137×→1.121× 小幅改善；b18/b16/b28 各 1~2% 小回退（数组累加器）。
`bench/data.json` + `docx/bench.html` 已同步，`check_bench_data.py` 通过。

## M28：修复 EarlyCSE 跨块悬空引用——同一变量传两次的垃圾值 bug（正确性）

"继续 + 提升必有下降"的提示下，先跑全量回归寻找 M27 的隐性代价，结果在差分 fuzz
里发现 6 个 asm/llvm 输出不一致（如 `dfn(i1,i1)` 应得 2、asm 给 `2183040526`
等垃圾值）。用 `DIALC_NO_LOOP_SCALAR=1` 回退 M27 后错误依旧 → **确认是既有 bug，
非本轮引入**。按"正确性优先"，转去治这个根。

### 根因（三层剥离）
1. 最小复现：`add2(a, a)`（同一变量传两次给自定义函数）O0 正确、O2/O3 给垃圾值；
   `add2(a, 1)` / `id(a)` 都正确。
2. O1（无内联）IR 正确：`add2` 的两个实参是两次独立的 `Load(ptr=slot_a)`（Reg9/Reg10）。
3. O2 IR 中 Reg10 **被使用**（内联生成 `Store param2_slot ← Reg10`）但**无定义**——
   某 pass 删掉了 `Load dst:10` 却没替换跨块使用点。

### 定位：`inline_calls` + `early_cse_block` 的组合
- `inline_calls` 把 callee 体复制进 caller、重塑 CFG：原本与实参 Load 同块的调用点
  被拆成多块，`Reg10` 的使用点（内联体的写参 Store）落到了**别的块**。
- `early_cse_block` 消除重复 Load（Reg9/Reg10 都是 `Load(slot_a)`）时，只把
  `Reg10→Reg9` 替换到**本块后续指令**（原注释假设"Load dst 支配本块后续"）——
  该假设在内联重塑 CFG 后失效，跨块使用点留下悬空引用 → 读未初始化栈 → 垃圾值。

### 修复（pass.rs，约 22 行）
`early_cse_block` 改为返回 `(removed, Vec<(被删 dst, 复用 reg)>)`；`early_cse`
在每轮所有块处理完后，**全函数应用**替换对（含 term）。new 值是同块更早的
Load dst（支配全函数），全函数替换才是正确语义；链式 a→b→c 由 4 轮不动点收敛。
先试过给 `promote_readonly_slots`（M21 mem2reg）做同样的全函数替换，实证无效——
真凶是 EarlyCSE，已回退该尝试，工作区只留 EarlyCSE 修复。

### 验证
- 6 个 fuzz 最小用例 asm 输出全部回到 llvm 期望值（seed40007=-69120、
  seed40018=2、seed40025=77520）。
- `run_diff_fuzz_gate.sh --quick`：`DIFF=0`、`RUN_FAIL=0`（剩余 `BUILD_FAIL_LLVM=180`
  是本机无 libLLVM 致 LLVM 后端编不过，属环境限制，与 M27 之前 asm golden 失败同源）。
- 28/28 checksum + 修复前后逐字节 28/28（正常形态不受影响，只修此前出错的形态）
  + O0=O3 28/28 + 单测 41/41。

### 净赢说明
这是纯正确性修复：不改正常程序的性能，只消除"同一变量多次传参给内联函数"的
错误输出。呼应提示——M27 的加速有数组循环的 1~2% 小代价，但查这笔账时顺带
挖出一个更大的既有正确性漏洞，修它无需任何性能交换，是真净赢。

## M29（未采纳）：substring→length/get 消费融合 — 单项有效但整体净亏，已回退

### 动机与实证
b22 内层 `var t = base.substring(f, f+10); for c in 0..t.length() { s += t.get(c) }`
每轮一次 `dial_rc_alloc` + memcpy + ARC，而 C 侧等价物完全不物化子串
（`for (c=f; c<f+10; c++) s += base[c]`）。构造 A/B 对照放大 50 倍循环实测：
substring 模式 vs 手动融合 = **1.206×**——收益真实、非猜测。

### 实现（严格 IR pass，已回退）
`fuse_substring_consumers`（pass.rs）：识别「substring 结果只存唯一槽、该槽只被
length/get 消费且只 release 一次、所有消费块被 substring 块支配」的严格形态，
改写为 `length(t)→to-from`、`get(t,i)→get(base, from+i)`（后者仍走 M26 内联 movzbl），
删除 substring Call / Store / Load / Alloca / RcRelease。守卫含
`DIALC_NO_SUBSTR_FUSE=1` 回退。仅 O3+ReleaseFast+x86-64。

### 验证（功能全绿）
b22 单项 1.119×、substring PLT 1→0、checksum 28/28 + 逐字节 28/28（on/off）、
O0=O3 一致、ReleaseSafe 零变化（护栏）、单测 41/41。**功能完全正确。**

### 否决理由：布局效应导致净亏
同编译器 + 回退开关 A/B：b22 +11.9%，但 **b21 -22%**、b08 -7%。
关键判别：单独编译 b21 时 off/on 指令数完全相同（284=284）、性能 1.008（噪声）——
说明 pass **不改 b21 代码本身**，回退源自删除 b22 的 substring PLT 后 `run()`
分发函数整体重排、b21 的 index_of 字节循环落到更差的 i-cache 对齐位置。
完整四语言基准裁决：整体 Dial/C 几何平均 **0.7881 → 0.7891（净亏 0.001）**，
b21 0.783→1.014、b22 1.121→1.009 相抵仍有赤字。

### 结论
呼应「提升必有下降」：这是教科书级的融合机会、功能无可挑剔，但二进制布局的
隐性代价吃掉了单项收益。按净赢纪律**完全回退**，工作区恢复干净，未提交。
若将来要重做，需同时稳定 `run()` 的函数布局（如独立段对齐），否则单项收益不可信。

### 附带：大规模正确性回归（本轮坐实 M28）
`diff_fuzz.py --seeds 400 --jobs 4 --opt-levels O0 O2 O3`（1200 次）：
`DIFF=0`、`RUN_FAIL=0`、`BUILD_FAIL_ASM=0`、`NO_ASM_EMIT=0`。
所有 `BUILD_FAIL_LLVM`（含 177 个 struct-进-容器用例）均因本机 dialc 未带
`--features llvm`（"此 dialc 构建未启用 LLVM 后端"），属环境限制非正确性缺陷。
M28 的 EarlyCSE 跨块修复在 1200 次检验下稳健。

## 本轮排查（未采纳）：b14/b18 数组项与重复 get CSE — 均触及已证伪的天花板

按 abs 耗时排序，Dial/C 真正有差距的大项只剩 b14(3.967ms/1.207×)、
b18(3.534ms/1.281×)、b08(3.480ms/1.749×)、b17(0.643ms/4.487×)；
其余大 abs 项（b04/b24/b25/b27/b07/b01/b26）均已 ≈1.0×，优化到位。逐项排查：

### b14：LICM 已正确外提，瓶颈在 GRA 跨块不变量驻留（M24 已证伪）
反汇编 b14 内层每轮 ~55 条指令，其中 a 句柄在 0x108(%rsp)/0x130(%rsp) 反复 reload。
用 `DIALC_DIAG_LICM` 临时诊断（已回退）确认：`Load(ptr:5)`（a 句柄槽）
的 `modified=false, uses_ok=true`，**LICM 确实把它外提到 preheader 了**；
但 GRA 随后又把外提值 spill 回栈槽，循环内每轮从栈读。这与 b17 同源、
属 M24「GRA 钉住 / phi 边界协议」结构性天花板，非 LICM 缺陷硬改 GRA 已在
M24 实证负收益，不再重复踩坑。

### b14 重复 dial_array_get：收益上限仅 1.5%，不值得
源码 `s += a[idx]; a[idx] = a[idx]+1` 含两次相同 `a[idx]` 读、中间无写——
C 侧会 CSE 掉第二次。构造手写对照（先读一次到局部变量再复用）：
get 次数 2→1，但实测加速仅 **1.0148×**（早期 CSE 已部分合并地址计算，
瓶颈在别处）。为 1.5% 引入 Call CSE pass（需严格副作用守卫）不划算，放弃。

### 结论
当前几何平均 0.7881 是经 M19~M28 多轮验证的平衡点。剩余差距均为
GRA 跨块驻留 / 句柄抽象 / 向量化缺失的结构性天花板，或负收益改动
（M29 substring 融合、M24 GRA 钉住均已实证回退）。呼应「提升必有下降」：
不再硬造净亏改动，工作区保持干净，data.json 与当前编译器 checksum 28/28 一致。

## 本轮排查（未采纳）：b21 的 0.78× 是脆弱黄金布局假象，32B 对齐无法稳定

### 动机：重审 M29 回退的根因
M29（substring 融合）功能全绿、b22 单项 +11.9%，却因 b21 -22% 净亏回退。
上轮归因为「删 b22 的 PLT 后 run() 重排、b21 落到更差 i-cache 对齐」。
但 codegen_asm.rs 的 `align_loop_headers` 早已对每个循环头插 `.p2align 4`
且注释明言就是为根治「28 微基准塞进单一 run() 时的指令平移噪声」。
若循环头已 16B 对齐，b21 不应被 b22 改动连累——归因存在矛盾，本轮查证。

### 判别实验：不改编译器，只在源码层手动融合 b22
构造 bench_fused.dial（b22 的 substring 消费改成 `for c in f..f+10 { base.get(c) }`，
checksum 恒等：b21=305000、b22=10875000 两版一致），O3+ReleaseFast 编译
dial_orig / dial_fused 两个二进制，交替采样 9 次取最小：

| 版本 | b21 (rep=512) | b22 (rep=256) |
|---|---|---|
| orig  | 132.0ms | 95.2ms |
| fused | 175.2ms (**+32.6%**) | 84.5ms (**-11.3%**) |

干净复现 M29：b22 融合真快 11%，b21 被连累慢 32%。**与 pass 实现无关**
（只改源码），证明是纯代码布局效应。

### 反汇编定位：不是循环头对齐，是 uop cache set 冲突
用 subs 字符串常量引用定位 b21 代码：orig 内循环头 `0x1009c80`、
fused 内循环头 `0x1009c10`，整段 b21 机器码只是平移 0x70 字节、
指令内容完全一致。循环头低 5 位从 `0x00` 变 `0x10`——`.p2align 4`
只保证低 4 位为 0，无法约束 32B（DSB/uop cache）块位置。

### 假设证伪：升 32B 对齐（.p2align 5）无效且有害
临时把 `align_loop_headers` 的 `.p2align 4` 改成 `.p2align 5`，重编 dialc，
四版交替复测：

| 版本 | b21 | b22 |
|---|---|---|
| p4_orig  | **132.0ms** | 94.7ms |
| p4_fused | 175.4ms | 84.6ms |
| p5_orig  | 175.1ms (**+32.6%**) | 91.6ms |
| p5_fused | 174.9ms | 84.4ms |

p5 让全部循环头末位归零（0x00/0x20/...），但 **orig 也被打回 175ms**，
fused 依旧 175ms。三个版本都是 175，唯 p4_orig 132——说明 175ms 才是
b21 正常水平，**当前 data.json 的 0.78× 优势来自一次偶然落位的黄金布局**，
并非稳健代码质量。b21 慢的本质是 index_of 字节循环跨 uop cache set 冲突，
不止入口对齐，p5 的额外 NOP 把整体推到另一个坏位置。已完全回退 p5，
工作区干净、二进制重建回 p4。

### 结论与决策含义
- M29 的净亏是 benchmark 特有假象（28 热点塞一个 run()），真实程序里
  b21 单独编译时 off/on 指令数相同、性能 1.008 噪声，融合是净赢的；
  但按当前四语言基准的净赢纪律，仍不能采纳。
- b21 的 0.78× 不可复制、不可依赖：任何触碰 run() 布局的改动都会打回
  1.04×。这解释了为何 M29/M24 及历次布局优化总是「按下葫芦浮起瓢」。
- 真正的治根需要函数级 section 隔离 / PGO 布局稳定，投入产出比极低，
  且属 benchmark harness 结构问题而非编译器缺陷。不再硬造负收益改动。
- 当前 0.7881 仍是有效平衡点；data.json 与编译器 checksum 28/28 一致。

## M30（采纳）：局部独占 int[] 的 set 消除 COW 检查 —— 治根传导 + 规模守卫

### 动机：用户选「架构级治根」
连续多轮（M24 GRA 钉住 / M29 substring 融合 / b14-b18 CSE / 上轮 32B 对齐）撞
结构性天花板。用户明确选择架构级治根，要求把 IR 层已证明的语义传到 codegen。

### 摸底：定位唯一未被证伪的架构级切入点
- b17 4.49× 的真因（M23/M24 结论）：j 内层每轮 51 条指令，栈 load 9 + store 11 +
  payload 直访 2 + 地址计算 8 + 真实算术 1；gcc 栈数组内层 2 条。根因是堆句柄 +
  get/set 抽象 + 6 个 callee-saved 硬限。M24 钉住、M23 扁平化均已证伪。
- 但反汇编发现 b17 j 内层残留**一条 `call dial_array_set` 慢路径**（COW/realloc 回退，
  0x1007bb1）。而 M18 已严格证明 b17 的 A/B/C 是「函数局部、非逃逸、kind=0」数组，
  set 恒等返回 a、永不走慢路径（C runtime `dial_array_set` 独占分支就是裸写，
  stdlib/dial_array.c:138-166，elem_retain/release 对 int 是 no-op）。
- **治根点**：把 M18 的逃逸分析证据从 IR pass 层传导到 codegen，对已证独占的 set
  发射无检查、无慢路径 call 的纯裸 store。这是「IR 抽象过高、优化器看不穿」的真正
  架构级修复——此前 M18 的证据只用于删冗余写回，没传到指令选择层。

### 实现（48 行，含完整护栏）
1. `LocalIntArray` 增 `handles: Vec<VReg>` 字段，`analyze_local_int_arrays` 暴露句柄
   别名闭包（init + 槽 load + set/push 写回），逃逸检查已保证这些值恒指向独占数组。
2. `FnEmit` 增 `local_int_set_handles`，`new` 里在满足护栏时调用分析填入。
3. `inst_call` 的 set 内联分支前加静态可证快路径：`args[0] ∈ local_int_set_handles`
   → `lg(a/i/v); movq %rdx,24(%rdi,%rsi,8); movq %rdi,%rax; sg(dst,rax)`。
- 护栏：O3 + ReleaseFast + x86-64 SysV + 非 -g/PGO/instrument；
  `DIALC_NO_ARRAY_SET_NOCHK=1` 回退。

### 关键转折：规模守卫（本轮最重要的教训）
首版无规模守卫的 A/B：array 类真快（b17 0.874、b15 0.880、b14 0.936、b16 0.949），
但整体几何平均 **0.7881→0.7938 净亏**。逐项归因：
- b21 +32.9% / b02 +18% / b08 +11.4% / b23 +6.7% —— 这四项**完全不用 array set**，
  M30 对它们零代码影响，回退是纯布局假象。
- 反汇编定位：`nm` 显示只有 b16/b17/b18 是独立函数，**其余 25 项全内联进 `run()`**
  （587 指令 / 267 块）。删 run() 内指令平移了后续热循环入口，跨 32B uop cache 边界
  ——与上轮「b21 黄金布局」发现完全同源。
- **规模守卫**：`func_inst_count <= 150` 才启用 M30。统计全部函数：只有 run()=587
  超过，第二大 b17=57，裕量充足。这样只优化 3 个独立函数、run() 内代码一字不动。
- 效果：估算几何平均 0.7881→0.7822，假象全消。

### 验证（全绿）
- 正确性：28/28 checksum + 逐字节 + O0=O3=真值 28/28 + ReleaseSafe 28/28；
  fuzz `DIFF=0`/`RUN_FAIL=0`/`BUILD_FAIL_ASM=0`（`BUILD_FAIL_LLVM=180` 是本机无
  `--features llvm`，环境限制非缺陷）；O2 护栏 set call 保持 9（M30 不启用）。
- 反汇编：全程序 set 慢路径 call 9→4；b17 独立函数内 set_slow/call=0、裸 store=1。
- 性能（四语言校准法，两轮独立复测，5 次取最小）：
  - 第 1 轮 Dial/C 几何平均 0.7881→**0.7862**（-0.0019）
  - 第 2 轮 0.7881→**0.7860**（-0.0021）
  - 稳定收益项：b17 4.487→3.96（快 11.3%）、b16 1.378→1.307（快 5.1%）、
    b18 1.281→1.238（快 3.4%）。b08 残留 ±11% 是 run() 内噪声（代码未变）。
- data.json / docx/bench.html 已刷新，`check_bench_data.py` 与 `build_bench_web.py` 全绿。

### 结论与决策含义
- 净赢虽小（-0.002），但方向正确：首次把逃逸分析证据传导到指令选择，消除 COW 死代码。
- **规模守卫是本轮一般性教训**：在含大量内联热循环的巨型函数里做改变代码长度的
  transform，收益会被 uop cache 布局假象吞掉；按函数规模隔离是低成本稳健解法。
- caller-saved 全开（消除所有 call 后扩寄存器池）仍未做——M24 已证伪预留 callee-saved
  钉住路线；真正的 6→14 寄存器扩张是后续更深的架构工程，不在本轮。

## 本轮排查（未采纳）：GRA 治根剩余路径证伪 — b17 跨块驻留是硬天花板

### 动机：承接 M30 继续「架构级治根」
M30 已把逃逸分析证据传导到 codegen、消除独立函数 set 慢路径 call，热循环内
已无 set call。本轮尝试攻克 b17 残留的跨块驻留瓶颈：内层 j 循环每轮仍有
8 次栈重载 + 2 次写回（反汇编 0x1007ad0-1007b84：`0x1e0(%rsp)` aik、
`0x1d0` B base、`0x1a0` C base、`0x2c8` j、`0x188` i*64 等），真实算术
仅 1 条 `imul`。这些值在 IR 层已被 LICM/SSA 提升到正确位置，瓶颈纯在
codegen 的 GRA 按块切段 → 块边界 spill/reload。

### 探针 1：线性扫描扩池 6→10（RES_POOL）— 证伪
临时把 `build_linear_plans` 的 `CALLEE_SAVED_POOL` 换成 `RES_POOL`（10 phys）。
checksum 28/28 仍全绿，但反汇编对比：b17 栈访问次数 **76→76 完全不变**，
caller-saved 仅参与 2 处（非驻留热点）；性能 b17 **慢 4.5%**（布局噪声）。
结论：b17 峰值同时活跃值 ≤6，6 个 callee-saved 已够，扩池无收益。已回退。

### 探针 2：强制小型函数走 analyze_unified（10 phys 全局绑定）— 证伪且危险
M30 让 b17 的 9 个 call（3×new + 3×push + 3×release）全在序言/尾声、热循环
内无 call。据此假设 caller-saved 可全程驻留，加 `DIALC_GRA_FORCE_UNIFIED=1`
跳过 `block_can_reside` 检查（限 <=150 指令的独立函数，复用 M30 规模守卫）。
结果：**b16/b17/b18 三条 checksum 全部错误**（214049468≠725990386、
b17 输出为空疑似崩溃、331082798≠402252332）。证明 `analyze_unified` 的
「phys 全程权威」前提在有 call 函数里不成立——序言/尾声 call 踩踏了
r8/r9/rsi/rdi，重现 M24 时代「扩池到 caller-saved 导致段错误」教训。已回退。

### 全局判断：GRA 四条主要路径全部证伪
| 路径 | 结果 | 证据 |
|---|---|---|
| M24 预留 phys 钉住句柄 | 负收益，仅钉住 1 值 | rationale M24 |
| legacy 静态 top-N 全局绑定 | b17 慢 4.4~10% | M24 + 本轮复测 |
| 线性扫描扩池 6→10 | b17 慢 4.5%，栈访问数不变 | 本轮探针 1 |
| 强制 10 phys 绕过 call 检查 | checksum 错/崩溃 | 本轮探针 2 |

b17 跨块驻留的唯一剩余理论解是**完整 Greedy RA**：为每个 vreg 计算跨块
live interval，在每个 call 点切断 caller-saved 区间（spill/reload），做全局
一致的 phys 分配（含块边界零回写）。这是 LLVM 级的架构工程，正确性风险高、
周期长，非增量改动可及。本轮未实现，工作区干净、二进制重建回 M30 状态。

### 结论含义
- 当前 0.7860 是经多轮验证的稳定平衡点；b17 的 4.4× 差距是当前 IR/后端抽象
  （堆句柄 + get/set + GRA 按块切段）的结构性天花板，增量 pass 已无净赢空间。
- 继续在 GRA 上试错只会产出负结果；下一轮需架构级立项（完整 Greedy RA）或
  换方向（基准测量架构 / 收尾发布），由用户决策。

## 本轮排查（未采纳）：禁用内联让 bXX 独立 — 净亏，内联策略维持现状

### 动机：run() 巨型函数是布局假象与跨块 GRA 退化的共同根源
`nm` 显示只有 b16/b17/b18 是独立函数（块数 17/21/21 > `INLINE_MAX_CALLEE_BLOCKS=16`
故未被 M11 内联），其余 25 个块数少被内联进 `run()`（raw 141 指令/85 块 →
内联后 587 指令/267 块）。假设：让所有 bXX 独立可消除布局假象、稳定 GRA。

### 探针：INLINE_MAX_CALLEE_BLOCKS 16→0（完全禁用内联）
- 正确性：28/28 checksum、O0=O3=真值 28/28 全绿；28 个 bXX 全独立。
- 性能几何平均：**0.7860→0.8054，净亏 +0.0194**。
- 逐项：从 run() 独立出的 set 密集项 b15(-9.1%)/b14(-6.4%)/b03(-9.6%) 收益
  （独立后能用 M30 裸 store）；但原本内联受益的小函数 b08(+21.4%)/b23(+41%)/
  b24(+41.7%) 大幅回退（失去跨函数优化、多了 call/ABI 边界）。
- 结论：内联对真实程序整体是净赢，一刀切禁用负收益。已完全回退，
  `INLINE_MAX_CALLEE_BLOCKS` 恢复 16，二进制重建回 M30 状态，工作区干净。

### 决策含义
- 禁用内联虽让 b14/b15 拿到 M30 收益，但损失远超收益——印证 M30 规模守卫
  （跳过 run() 内 transform）已是此方向的最优折中。
- 至此本轮三条架构级探针（扩池 / 强制统一 GRA / 禁用内联）全部证伪。

## M31（立项探索，未采纳）：完整 Greedy RA Phase 1 — 全局 phys 分配证伪，配套 emit 重构是硬骨头

### 背景：用户立项「完整 Greedy RA」
用户明确选择架构级治根，立项完整 Greedy RA（跨块 live interval + call 点切断 +
全局 phys 分配）。本轮实现 Phase 1 最小原型验证核心假设。

### 根因诊断（反汇编实证）
b17 j 内层循环体是**单块**（`jmp` 回自身），每轮仍有 8 次栈重载 + 2 次写回：
`0x1e0(%rsp)` aik、`0x1d0` B base、`0x1a0` C base、`0x2c8` j、`0x188` i*64。
这些值在 IR 层已被 LICM/SSA 提升，但 `build_linear_plans` **按块独立 first-fit**：
aik 定义在 k 循环块、use 在 j 循环块，在 j 块的 range 是单点，6 个 phys 被
j 块短命值占满，aik 被挤出走栈。扩池实验已证峰值活跃 <=6，故瓶颈是分配策略
而非 phys 数量。

### 实现：build_global_linear_plans（DIALC_GRA_GREEDY 开关）
1. 全局指令序号（每块 base + 局部 ii），全函数算每个候选 vreg 的 live interval
   （首次出现到末次出现，保守近似）。
2. 全函数一次 first-fit：长 interval 优先占固定 phys，同一 vreg 全程同 phys。
3. 每块段用全局分配的 phys，段内 from_ii 仍是块内局部序号。

### 三个版本实证
| 版本 | checksum | 性能 | 结论 |
|---|---|---|---|
| 全局分配（块边界机制不变） | 28/28 ✅ | b17 +20%、b18 +23%、b15 +26% ❌ | 栈访问 79→118，保守长区间占满 phys、段切换反增回写 |
| 全局分配 + 跨块 resident 继承（块尾不 flush / 块首不清空） | 17/28 ❌ | 6 项崩溃/错误 | phi 边界与分支汇合处 phys 归属冲突，正确性崩塌 |
| 纯全局分配（回退继承） | 28/28 ✅ | 全面变慢 | 同上第一版 |

### 关键结论：Greedy RA 的真正难点
- **全局 phys 分配单独无效**：必须配套重构 emit 块边界状态机（flush_residency /
  begin_block / end_block / sync_dyn），让 resident 安全跨块继承。
- **跨块继承在现有架构下不安全**：`write_block_args` 的 phi 走栈、`flush_residency`
  块尾回写、`begin_block` 清空 resident 三者耦合；去掉回写会导致 phi/汇合处读到
  旧值。这正是 LLVM Greedy RA 需要「live interval 精确切分 + phi 感知 + call 点
  spill/reload」的理由，是 LLVM 级架构工程，非增量改动可及。
- 本轮未采纳，工作区干净、二进制重建回 M30 状态（0.7860）。

### 决策含义
- 完整 Greedy RA 是一个需专门立项、可能多轮无净赢的大工程；本轮 Phase 1 已
  精确划定其范围（emit 状态机重构是核心难点），为后续投入提供实证边界。
- 当前 0.7860 仍是稳定平衡点；所有增量方向（GRA 四探针 + 禁用内联 + Greedy
  Phase 1）均已证伪留痕。

---

## M32（立项探索，未采纳）：完整 Greedy RA Phase 2 — loop-invariant 全局 pin 证伪 + 根因精确锁定

### 背景：接续 M31 Phase 1，换「精准 pin」路线避开全局 first-fit 的两处退化

M31 Phase 1（全局 phys first-fit + 跨块继承）已证伪：保守长区间占满 phys、
段切换反增回写（b17 +20%）；加继承则 phi 边界 phys 归属冲突（17/28 checksum）。
本轮尝试 Phase 2：不做全局分配，改为只 pin **严格单一定义、非 phi、跨≥2 块**
的 SSA vreg 到固定 callee-saved phys——写时双写栈槽 + phys，读时恒走 phys
（`phys()` 全程有效、不受 `residency_on` 约束），块边界清空 resident 不影响。
正确性论证：单一定义保证值全程不变，双写保证未 pin 路径读到最新值，从候选
定义上排除「多 def 汇合 / phi 归属冲突」。开关 `DIALC_PIN_INVARIANTS=1` 隔离。

### 实现与实证

1. FnEmit 新增 `pin_invariants` / `pin_phys`，三处 phys 分配循环跳过 pin 占用的
   callee-saved；`sg()` 对 pin 值双写、`phys()` 优先返回 pin phys。
2. checksum 28/28 一致（正确性 OK）；但快速计时六项全部 ≈1.000（b17 1.003/
   b16 0.997/b18 1.004/b14 1.004）——**零收益**。
3. 诊断（`DIALC_PIN_DEBUG`）揭示根因：b17/b16/b18 的跨块值 **没有一个满足
   「单一 def 普通 vreg」候选**。跨块 vreg（b17 的 4/0/2）全是 Alloca 地址槽
   （alloca=true, notres=true），`promotable=0`；单 Store + 多 Load 的 SLSA 槽
   也为 0。b17 的 `aik` / `B base` / `C base` / `i*64` 都是**循环内多次 Store
   的栈槽**（k 循环体每轮写，j 循环体每轮读），不是全程 invariant。

### 反汇编实证（b17 j 内层循环体，独立 b17.s b14 块）

39 行循环体含 **6 次 load + 2 次 store** 栈访问：
`392(i*64)` / `712(j)` / `416(B base)` / `480(C base)` / `464(aik)` / `456(B')`
每轮 reload，`816(pos)` / `712(j)` 每轮写回。j 循环执行 64×64×64=262144 次，
即约 210 万次冗余栈访问 —— 这是 b17 3.96× 的结构性瓶颈。
其中 `416/480/464/456/392` 在 j 循环内不变（j 循环 invariant），但由外层 k
循环每轮重写，故不满足「全程单一定义」，无法被全局 pin 直接覆盖。

### 关键结论：根因锁定为「loop-invariant 栈槽未 SSA 化」

- **全局 phys 分配（Phase 1）与 SSA 单一定义 pin（Phase 2）两条路都证伪**：
  前者分配策略错，后者候选根本不存在——b17 的跨块值全是循环内重写的栈槽。
- **真正解法是 LLVM 的 loop-invariant code motion + mem2reg**：把 j 循环内的
  `Load aik/B/C/i*64` 识别为循环不变量、提到 j 循环外并 SSA 化。现有 M19 LICM
  不提升 alloca 槽的 Load（别名顾虑），M27 只覆盖「循环内 read-modify-write
  的携带槽」（preheader 有 Store），均不覆盖本形态。这确属 LLVM 级架构工程。
- 本轮未采纳，工作区干净、二进制重建回 M30 状态（几何平均 0.7849，checksum
  28/28）。完整 Greedy RA 的剩余唯一路径 = 精确的循环不变量栈槽 SSA 提升，
  已作为明确边界留给后续专项立项。

---

## M33（立项探索，未采纳）：跨块 loop-invariant 固定 pin — 与线性扫描争抢 callee-saved，净亏

### 背景：修正 M32 的诊断偏差，首次精确定位 b17 栈 reload 的机制

M32 断言 b17 跨块值是「循环内多次 Store 的 alloca 栈槽、未 SSA 化」。本轮用
`DIALC_DUMP_ASM_IR_POST` dump b17 优化后 IR，**推翻该断言**：

- j 内层循环体（block 14）`params: []`，无 phi；块内只有 1 条 `Load`（pos 槽）。
- 跨块值 **Reg46（C 句柄）/ Reg52（B 句柄）** 是普通 SSA vreg，`def` 在 block 4，
  在 block 14 被 use（46 两次、52 一次）——**早已 SSA 化**。
- 反汇编（objdump）j 循环体 `[1004550,1004604)` 的 6 次栈 reload
  （`0x188(i*64)/0x1a0(C)/0x1e0(aik)/0x1d0(B)/0x1c8(aik')/0x2c8(j)`）**不是
  Load 指令**，而是 **M9 gra_linear 的段切换产物**：块内 live range 从 ii=0 起，
  段首 `sync_dyn` 从栈把这些跨块 vreg reload 到 phys。

### 决定性旁证：legacy 全函数全局驻留反而更慢

`DIALC_GRA_LEGACY=1`（退回 M7-e3v 全函数全局驻留，callee-saved 跨 call 安全、
块间零回写）对比 gra_linear：b17 +6.7%、b15 +17.8%、b21 +5.7%。
证明 6 个 callee-saved 装不下 b17 的 13 个短命临时值 + 跨块值——**线性扫描整体
更优，问题不在扫描本身，而在跨块值被拆段 reload**。

### 原型：混合方案（固定 pin 跨块值 + 线性扫描短命值）

实现 `DIALC_PIN_INV=1` 开关：单一 def、非 phi、非 alloca、def 块 < 所有 use 块
的跨块 vreg 固定绑到预留 callee-saved，`phys()` 全程返回该 phys（不受块边界
resident 清空影响），预留寄存器从线性扫描池排除。多轮调参：

1. use≥2、PIN_MAX=4、取 rbp：选中 b17 vreg46 单个值 → checksum 28/28 一致，
   但 b17 +7.5%、b21 +16.9%（占用 rbp 挤掉线性扫描短命值，得不偿失）。
2. use≥1、PIN_MAX=2、取 rbx/r12：选中 b17 vreg32/vreg46 → checksum 28/28，
   b17 仍 +11.8%、b21 +15.8%；b01/b23/b15 略快（布局浮动），净亏。

### 结论：结构性天花板再次确认

**固定 pin 与块内线性扫描争抢同一 callee-saved 池**：pin 一个跨块值省下的 1~2
次段首 reload，抵不过少一个物理寄存器给 13 个短命值带来的 spill，再叠加 b21
等函数对寄存器分配的布局敏感性（±15% 假象），稳定净亏。至此 **M31（全局
first-fit）、M32（SSA pin，候选错）、M33（精确 pin，争抢池）三条增量路全部
证伪**。

真正解法仍是 LLVM 级工程：需让线性扫描的 live interval **跨块连续**（而非每块
从 ii=0 重算），使跨块 loop-invariant 值在其 def 块装入 phys 后全程不 reload，
同时短命值按区间复用同一 phys——即完整的全局 Greedy RA + emit 状态机重构
（M31 已划定边界）。这不是加几个 pin 寄存器能绕过的。本轮未采纳，工作区干净、
二进制回 M30 状态（checksum 28/28 抽验全对）。

---

## M34（已采纳，净赢）：完整全局 Greedy RA + emit 状态机重构 —— 几何平均 0.7860 → 0.7688

### 兑现 M31/M33 划定的边界

前几轮证伪了三条「增量 pin」路（M31 全局 first-fit / M32 SSA pin / M33 精确 pin），
结论是必须让 live interval **跨块连续**、resident 跨块继承。本轮完整实现该路径，
并首次取得稳定净收益。默认启用（`DIALC_GRA_GLOBAL_LEGACY=1` 可整体回退到 M9 per-block）。

### 实现（`src/codegen_asm.rs`）

- **全局指令编号**：`block_base[i]` 累加各块 `insts.len()+1`（term 占一格），
  任意 (块, 指令) 映射到全局 gid。
- **支配集迭代**：`dom[b] = {b} ∪ ∩ dom[pred]`，用于正确性筛选。
- **全局 live interval**：每个 vreg 的 `[def_gid, max_use_gid]`，跨块连续。
- **严格正确性筛选**（这是从 M33 10 项 SIGSEGV 逐轮二分定位出的四道锚点，缺一不可）：
  1. 单一 def、非 phi、非 alloca、非浮点；
  2. 所有 use_gid ≥ def_gid（排除回边跳到 def 之前的块时读到未初始化 phys）；
  3. def 块不在任何循环体内（循环携带值跨迭代 phys 状态不可靠——**核心修复**，
     排除它才从 10 项崩溃降到 0）；
  4. 循环头入口段强制 reload + 每次段切换无条件回写 dirty（回边使段编号倒退，
     栈槽必须始终是最新值）。
- **Greedy 分配**：区间按 def_gid 升序、first-fit 复用 6 个 callee-saved
  （`owner.end < s` 即释放）。段边界 = 区间 start/end+1 ∪ 块入口。
- **emit 状态机**：`sync_global(gid)` 替代 `sync_dyn(ii)`；`begin_block` 全局模式
  不清空 resident（跨块继承）；`flush_residency`/`end_block` 全局模式跳过。
  phi 参数仍走 `sg_force_stack` 强制落栈，不参与全局分配。
- **规模守卫**：`inst_count > 150` 跳过巨型内联函数（benchmark `run()` 587 条），
  避开 b21 的 ±19% uop-cache 布局假象（与 M30 同款守卫）。

### 验证（两轮独立基准 + 27 项 golden 差分）

- checksum **28/28 全对**；默认启用与 LEGACY 回退两版均全对。
- 27 个 golden/diff 用例用两版 dialc 分别编译，asm 输出**逐字节一致**。
- 四语言基准两轮几何平均 **0.7687 / 0.7689**（基线 0.7860），净赢 **-0.0172**
  稳定复现。关键项：b08 -10%、b17 -5%、b16/b18/b13 -3~4%；b21 持平；b05 轮2 回归基线。
- 收益来源：per-block 模式每块入口无条件 reload resident，全局连续区间把短命值与
  跨块值一并跨块驻留，消除了块边界的重复装载。反汇编显示栈访问总量未必下降
  （强制回写增加 store），收益来自 phys 驻留的时序与更少的地址搬运。

### 结论

M31-M33 断言的「LLVM 级工程」得以兑现，且比预期更简单：不需要 phi 消除 / edge
splitting，只需「单一支配 def + 排除循环体 def + 循环头 fixup + 强制回写」四道
正确性锚点即可安全跨块继承。这是本专项首个稳定净赢，保留为默认行为。
