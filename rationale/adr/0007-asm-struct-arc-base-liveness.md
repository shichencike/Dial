
# ADR-0007：asm struct ARC 基址寄存器跨 call 存活修复

- **状态**：✅ 采纳（缺陷修复，非可选优化）
- **批次**：v1.23 后真实负载发现（第三批 nested.dial 暴露）
- **日期**：2026-12-02
- **完整论证**：`rationale/defect-asm-struct-array-field-rc.md`；
  `CHANGELOG.md` → Unreleased Fixed 段；`tests/run_tests.sh` → AS 组

## 背景

补第三批真实负载时，`realworld/nested.dial` 一开始触发 asm SIGSEGV，LLVM 正确。
上一轮二分误判为「struct 首字段为数组 → ARC 双重释放 / offset 0」，并以"交换字段
顺序、构造前 push 可规避"草草登记待修。本轮重查：
- 6 组精确实验矩阵（E1~E6）推翻字段位置/类型假设——真正的分界是**退出作用域时
  连续 ARC 的句柄字段数 ≥ 2**。
- gdb 对第二字段槽下硬件观察点，崩溃时该槽值仍正确，但 `release_buffer` 收到的
  是无关垃圾——差值在取基址的寄存器。

## 根因

`src/codegen_asm.rs::inst_struct_arc` 把结构体基址加载到 `self.g2()`：
x86-64 为 `r10`、AArch64 为 `x10`，**均为 caller-saved 临时寄存器**。循环里只在
进入时加载一次，随后对每个需 ARC 字段发 `movq off(a), arg; call arc_sym`。第一次
`call` 不保留 `a`，第二次字段读取从残留值取址 → 把垃圾当数组句柄释放 → SIGSEGV。
单字段只有一次 `call`，无第二次读取，故不复现。上一轮观察到的"规避"只是在扰动
栈上残留值，并非稳定根因。

## 决策

把基址 `self.lg(Value::Reg(ptr), &a)` 从循环外移进循环内，**每个需 ARC 字段前
重新加载**。`ptr` 是跨 call 存活的 vreg（栈槽/驻留位有效），每次 `lg` 都能取回
正确基址。x86-64 与 AArch64 两分支同源受益，无需各自特判。

## 备选方案

| 选项 | 正确性 | 代价 | 结论 |
|---|---|---|---|
| 换用 callee-saved 寄存器持有基址并纳入 prologue/epilogue | 正确 | 要改 ABI 帧布局、感染所有函数的保存/恢复路径，回归面大 | ❌ 拒绝（过度工程） |
| 把 `g2()` 当作跨 call 可信寄存器（现状） | 错误 | 0 | ❌ 拒绝（本次 bug 根源） |
| 每字段前从 vreg 重新 `lg` 基址 | 正确，与 LLVM 同构 | 多字段场景每两次字段释放间多一条 mov | ✅ 采纳 |

## 证据

- 修复前：`E1/E6` asm 退出时 SIGSEGV（`release_buffer(a=垃圾)`，gdb 栈 `e1.s:132`），
  LLVM 输出 `V=1` / `V=Q`。
- 修复后：E1/E6 asm 与 LLVM 逐字一致；退出区每次字段释放前多一条
  `movq 112(%rsp), %r10` 基址重载。
- 新增 AS 门禁（首字段数组写回 + 三字段混合类型 + struct 值副本 retain/release），
  全量门禁 **1159 ✅ / 0 ❌**，28/28 checksum 不变、CVE 8/8 全绿。
- 单字段场景指令序列逐字节不变，既有 checksum 门禁零影响——验证"最小侵入"成立。

## 后果

- **代价（本方案的下降面）**：多句柄字段 struct 的 release/retain 循环里，每两次
  字段 ARC 调用之间多一条基址重载 `mov`（x86-64）/ `ldr`（AArch64）。对 struct
  释放这类冷路径可忽略，但确为额外指令，不谎称"零成本"。
- **收获**：补上 asm 主力后端一处会导致真实代码崩溃的 correctness 缺口；教训
  （caller-saved 临时寄存器不可跨 call 存活）固化为 AS 门禁与缺陷档案，后续任何
  改动 ARC emit 的提交都会被双后端比对 + 多字段用例拦截。
- **工程约定**：任何需在 `call` 之后继续使用的地址/句柄，要么从 vreg 重读，要么
  用 callee-saved 寄存器并纳入 prologue/epilogue；禁止依赖 `g1()/g2()` 跨 call 存活。
- 方法论教训：二分中"某改写能规避"不等于找到根因；寄存器存活/GC 生命周期类缺陷
  必须用 gdb 观察点确认**值本身**是否正确，单纯扰动内存布局会骗人。
