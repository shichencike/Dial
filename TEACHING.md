# Dial 编译器 · 阅读路径

> 这份文档回答一个问题：**想学编译器工程的人，该从哪里下手？**
>
> 它不是语言规范（那是 [`README.md`](README.md)，8800+ 行，当字典查），也不是贡献指南。
> 它是一张**导览图**：把仓库里散落的源码、决策记录、缺陷复盘组织成一条可走的路径。
> 建议先花 30 分钟走完这份导览，再决定深挖哪一块。

---

## 0. 这个项目能教什么

Dial 是一个真实的、发布到 v1.23 的编译型语言实现。它的教学价值不在语法新奇，而在**工程纪律**——以下每一条都有可追溯的代码和文档证据：

| 主题 | 为什么值得学 | 去哪里看 |
|---|---|---|
| **双后端对等** | LLVM 与自研 asm 两个后端逐字节比对，LLVM 当正确性 oracle | [案例 3](#案例-3双后端对等把-llvm-当标尺) |
| **确定性** | 28/28 checksum、跨 9 次独立编译逐字节一致、候选集强制排序 | `tests/run_tests.sh` 的 checksum 组 |
| **缺陷复盘** | 用 gdb 观察点推翻错误假设、ADR 记录"为什么拒绝" | [案例 4](#案例-4三份缺陷复盘看-correctness-是怎么被逼出来的) |
| **无 GC 的内存管理** | ARC + 编译期分析 + COW 兜底 + 裸指针显式契约 | [案例 2](#案例-2内存宪法没有-gc-怎么活) |
| **端到端门禁** | 6699 行脚本、1159 项检查、三平台 CI | [§4 测试门禁](#4-测试门禁1159-项怎么组织) |
| **负结果留痕** | 被证伪的优化方案也写进 ADR，避免重复踩坑 | [ADR 0001~0003](rationale/adr/README.md) |

---

## 1. 五分钟跑起来

```bash
git clone https://github.com/shichencike/Dial.git && cd Dial

# 默认构建 = asm-only、零 libLLVM 依赖（这是发布产物口径）
cargo build --release

# 跑全套门禁需要 LLVM 后端作为 oracle（测试/CI 口径）
cargo build --release --features llvm
export LD_LIBRARY_PATH=/usr/lib/llvm-18/lib:$LD_LIBRARY_PATH

# 编译并运行一个最小示例（asm 后端，不依赖 LLVM）
./target/release/dialc build examples/thread_scalar.dial --backend asm -o /tmp/hello
/tmp/hello                                  # 期望输出：42

# 一条命令跑通全部 1159 项门禁（几分钟到十几分钟）
bash tests/run_tests.sh
```

> **关键区分**：`cargo build` 默认**不链接 LLVM**（`Cargo.toml` 里 `default = []`）；
> `--features llvm` 才打开 LLVM 后端。前者是给用户的发布产物，后者是给开发者的正确性标尺。
> 这个"双轨"设计本身就是重要的一课：**编译器自身的依赖与用户产物的依赖必须切开**。

---

## 2. 分层阅读路线

不要按字母序读源码。按下面五层走，每层都有明确的产出。

### 第 1 层：先读"宪法"，不读代码（30 分钟）

先理解这个项目的**不可妥协项**，否则后面所有代码都会显得莫名其妙：

1. [`README.md` §1 设计原则](README.md) — 10 条铁律，尤其"静态强类型无推断""C 承担一切容器"
2. [`README.md` §19 内存宪法](README.md) — 为什么永远拒绝 GC
3. [`README.md` §20 Fail-Fast](README.md) — 为什么宁可崩溃也不静默损坏
4. [`README.md` §21 代码编写纪律](README.md) — 拒绝过度抽象、允许安全冗余

这几节解释了"为什么这个项目长成这样"。跳过它们直接读 `codegen`，你会以为那些安全检查是多余的。

### 第 2 层：沿一个函数走完编译管线（1~2 小时）

拿 `examples/thread_scalar.dial` 或 `realworld/wordfreq.dial` 当标本，跟着它走：

```
.dial 源文本
  │
  ├─ src/lexer.rs       词法：字符流 → Token
  ├─ src/parser.rs      语法：递归下降 + 优先级 → AST
  ├─ src/ast.rs         AST 与类型定义
  ├─ src/semantic.rs    语义分析 + 数据流（移动/共享判定、借用检查）
  ├─ src/preprocess.rs  条件编译 / AST 宏（v1.21 起）
  ├─ src/lower.rs       AST → IR（Alloca/Load/Store、块参数 phi、ARC 插入）
  ├─ src/pass.rs        IR 优化（mem2reg、CSE、LICM、SCCP、死代码消除…）
  ├─ src/codegen_asm.rs IR → x86-64/AArch64 汇编（主力后端）
  └─ src/codegen.rs     IR → LLVM IR → .o（oracle 后端）
```

**读法**：不要试图一次读懂整个文件。先读每个模块的入口函数（`fn compile` / `fn lower_stmt` / `fn emit_*`），跟着一个 `print(...)` 语句从 Token 走到机器码，就够理解骨架了。

### 第 3 层：读决策，不读结论（1 小时）

[`rationale/adr/README.md`](rationale/adr/README.md) 是 7 条架构决策的索引。**按编号顺序读**，因为它记录了思路的演进：

| 编号 | Decision | 读它的理由 |
|---|---|---|
| 0001~0003 | ❌ 三个被拒绝的寄存器分配方案 | 学会"负结果也是资产"：证伪方案留痕，避免重复踩坑 |
| 0004 | ✅ 完整全局 Greedy RA | 看一个被采纳的大方案如何论证代价 |
| 0005 | ✅ mem2reg 跨块悬空引用修复 | 一个"看起来是优化、其实是 correctness"的陷阱 |
| 0006 | ✅ foreach struct 元素解箱 | 双后端不一致如何暴露真实负载 bug |
| 0007 | ✅ struct ARC 基址跨 call 存活 | **最值得读的一份**，含完整方法论教训 |

每条 ADR 都有固定的五段式：背景 / 决策 / 备选方案 / 证据 / 后果。特别看**后果段的代价**——项目铁律是"提升一面必下降一面"，不报喜不报忧。

### 第 4 层：读缺陷复盘（1 小时，最有价值）

[`rationale/defect-asm-struct-array-field-rc.md`](rationale/defect-asm-struct-array-field-rc.md) 是一份完整的"误判→推翻→治根"记录，建议逐字读。它展示了：

- 6 组实验矩阵如何推翻一个"看起来对"的假设
- gdb 硬件观察点如何区分"值被写坏"和"取址寄存器被破坏"
- "某改写能规避"为什么**不等于**找到根因

这份文档比任何教科书都能说明：**调试是一种可训练的纪律，不是灵感**。

### 第 5 层：按兴趣深挖

到这里你已经有了地图。按兴趣选一条：

- **性能工程**：`rationale/replace-llvm-roadmap.md`、`unreleased-dev.md` 里的 M 系列优化（M9-linrec、M18-arrflat…）
- **运行时**：`stdlib/*.c`、`runtime/*.c` — ARC、COW、Fail-Fast 陷阱的 C 实现
- **工程化**：`tests/run_tests.sh`、`tools/`、`editors/vscode/` — 门禁、发布、LSP、编辑器插件
- **生态**：`rationale/dialpkg-roadmap.md`、`src/package.rs`、`src/pkgbuild.rs` — 包管理从专用格式升为通用 C 包管理标准的尝试

---

## 3. 源码模块地图

按规模排序（行数），标注入门难度：

| 模块 | 行数 | 职责 | 入门建议 |
|---|---:|---|---|
| `codegen.rs` | 7648 | LLVM IR 生成 | 后读；先看 `codegen_asm.rs` 理解 IR 语义 |
| `semantic.rs` | 6781 | 语义分析 + 数据流 | 核心难点；从类型检查入口读起 |
| **`codegen_asm.rs`** | 5913 | **自研 asm 后端（主力）** | **重点**：读 `inst_struct_arc`、寄存器分配 |
| `lower.rs` | 5298 | AST → IR + ARC 插入 | 重点：读 `ForEach`、`AssignField` 的 lowering |
| `pass.rs` | 4810 | IR 优化 pass | 配合 ADR-0005 读 mem2reg 护栏 |
| `main.rs` | 3412 | 驱动：emit .o / 链接 / CLI | 先读，理解全局流程 |
| `parser.rs` | 2812 | 递归下降解析 | 标准教科书结构，易读 |
| `lsp.rs` | 2391 | 语言服务器 | 独立子系统，可跳过 |
| `package.rs` / `pkgbuild.rs` | 3279 | 包分发与构建 | 生态方向再读 |
| `lexer.rs` / `ast.rs` / `ir.rs` | 2307 | 词法 / AST / IR 定义 | 早期读，`ir.rs` 是理解后端的关键 |

> **记忆锚点**：整个编译器约 5 万行 Rust。前 5 个模块占了 3 万行——读懂这 5 个，就读懂了 60%。

---

## 4. 测试门禁：1159 项怎么组织

[`tests/run_tests.sh`](tests/run_tests.sh) 是 6699 行的端到端门禁，按字母分组（A→Z 再 AA→AR）：

| 组 | 验什么 |
|---|---|
| A / B / C | 正向输出逐字节比对 / 负向必须编译失败 / 产物不得依赖 libLLVM |
| D / E / F | Fail-Fast 陷阱 / `--fast` 对照组 / C Runtime 并发压测 |
| G / H / I / J | 异常 / 包分发 SHA256 / LSP 协议往返 / 包安装硬规则 |
| R7 / R28~R35 | asm 分级检查 / 借用检查 / 各类优化 pass 的 O0~O3 逐字一致 |
| **AF / AG** | **自研 asm 后端黄金门禁 / 双后端差分 fuzz** |
| **AQ / AS** | **foreach struct 双后端 / struct 多句柄字段 ARC 回归** |
| **AR** | **16 个真实负载：预期输出 + 双后端一致 + 并发稳定性** |
| AI / AJ / AP3~AP5 | AArch64 qemu 实机语义、DWARF、PGO、内联汇编、常量折叠 |
| AK~AP2 | dialpkg 全套：编 C 源、依赖解析、lockfile、下载层、代码签名 |
| AP3(CVE) | 8 个已登记漏洞，每例重复 10 次 |

**读法**：不要通读脚本。看组标题（`grep '^echo "== ' tests/run_tests.sh`）了解覆盖面，需要时跳到具体组看用例。

---

## 5. 最值得学的 5 个案例

### 案例 1：一次编译的完整旅程
**路径**：`src/lexer.rs` → `parser.rs` → `lower.rs` → `pass.rs` → `codegen_asm.rs`
**学什么**：编译器前端到后端的数据流。跟着 `examples/thread_scalar.dial` 走一遍，理解每个中间表示长什么样。

### 案例 2：内存宪法，没有 GC 怎么活
**路径**：`README.md` §19/§20 → `src/semantic.rs`（数据流分析）→ `stdlib/dial_*.c`（ARC/COW）
**学什么**：编译期分析如何尽可能消除引用计数，静态分析失效时 C Runtime 的 COW 如何兜底，以及"绝不引入可变全局状态"如何简化并发。

### 案例 3：双后端对等，把 LLVM 当标尺
**路径**：`tests/run_tests.sh` 的 AF/AG 组 → `rationale/adr/0006-asm-foreach-struct-unbox.md`
**学什么**：如何让一个自研后端可信——不是靠自信，而是靠和成熟后端逐字节比对 + 差分 fuzz 自动生成用例。

### 案例 4：三份缺陷复盘，看 correctness 是怎么被逼出来的
**路径**：[ADR-0005](rationale/adr/0005-m21-mem2reg-guard.md) → [0006](rationale/adr/0006-asm-foreach-struct-unbox.md) → [0007](rationale/adr/0007-asm-struct-arc-base-liveness.md) + [缺陷档案](rationale/defect-asm-struct-array-field-rc.md)
**学什么**：三个 bug 分别来自优化跨块引用、真实负载语义组合、caller-saved 寄存器存活。0007 的教训尤其 Universal：**"能规避"不等于"找到根因"**。

### 案例 5：负结果也是资产
**路径**：`rationale/adr/0001~0003` + `rationale/unreleased-dev.md` 的 "尝试并回退" 条目（如 pow2 除法快路径）
**学什么**：为什么拒绝全局 first-fit、为什么拒绝 loop-invariant pinning。学会用数据否决方案，并把失败原因写下来。

---

## 6. 文档索引（按用途查）

| 文档 | 规模 | 什么时候读 |
|---|---:|---|
| [`README.md`](README.md) | 8800+ 行 | 查语法/API 规范时**检索**，不要从头读 |
| [`TEACHING.md`](TEACHING.md) | 本文件 | 第一次接触项目时读 |
| [`rationale/adr/README.md`](rationale/adr/README.md) | 索引 | 想知道"为什么这么定"时读 |
| [`rationale/unreleased-dev.md`](rationale/unreleased-dev.md) | 5400 行 | 按标题查某个优化/修复的原始论证 |
| [`rationale/defect-asm-struct-array-field-rc.md`](rationale/defect-asm-struct-array-field-rc.md) | 102 行 | 学调试方法时**逐字读** |
| [`rationale/replace-llvm-roadmap.md`](rationale/replace-llvm-roadmap.md) | 249 行 | 理解自研 asm 后端的动机 |
| [`rationale/dialpkg-roadmap.md`](rationale/dialpkg-roadmap.md) | 281 行 | 理解包管理战略 |
| [`ROADMAP.md`](ROADMAP.md) / [`CHANGELOG.md`](CHANGELOG.md) | 中 | 看当前状态锚点与版本历史 |
| [`examples/`](examples/) | 65 个 | 找某个特性的最小用法示例 |
| [`realworld/`](realworld/) | 16 个 | 看真实语义组合（暴露过多个 bug） |

---

## 7. 不要一开始就读这些

- ❌ **`README.md` 从头到尾**：8800 行，是规范不是教程。查的时候用 Ctrl+F。
- ❌ **`rationale/unreleased-dev.md` 从头到尾**：5400 行原始论证，按标题查具体条目。
- ❌ **`codegen.rs` 全文**：7648 行 LLVM 生成，先看 `codegen_asm.rs` 理解 IR 语义再回来看。
- ❌ **`README.md` §38 GUI 层**：18 层架构，是独立子系统，最后读。

---

## 一句话总结

> 这个项目最值得带走的不是"一门语言怎么写"，而是**一套可复现的工程纪律**：
> 每个决策有 ADR、每个 bug 有复盘、每个后端有 oracle、每次提交有 1159 项门禁。
> 这套东西比语法本身稀缺得多——它教的是**怎么让一个编译器长期不出错**。
