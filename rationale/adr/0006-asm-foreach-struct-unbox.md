# ADR-0006：asm foreach struct 元素解箱 + 借用字段不释放

- **状态**：✅ 采纳（缺陷修复，非可选优化）
- **批次**：v1.23 后真实负载发现
- **日期**：2026-12-01
- **完整论证**：`CHANGELOG.md` → Unreleased Fixed 段；`tests/run_tests.sh` → AQ 组

## 背景

v1.23 发布后按「真实应用负载」补充多领域项目，`realworld/grades.dial`（struct 数组
统计）在 asm 后端输出 AVG/MIN/MAX/SORTED 全为垃圾，LLVM 后端正确。最小二分
（`/tmp/rwdiag/t1~t4.dial`）锁定：单 struct 字段读、struct 数组下标读均正确，唯
`for (s in arr) { s.score }` 与函数内 foreach 求和出错。

根因两层：

1. **字段基址多一层间接**：`Stmt::ForEach` 把迭代变量槽固定 `emit_alloca(I64)`，
   只存 `dial_array_get` 返回的元素 box payload 指针位模式。而 `Expr::Var` 对
   `Type::Struct` 返回 `Value::Reg(l.ptr)`（变量槽即内容区地址）。于是 `s.score`
   的基址是「存指针的槽」，而不是指针指向的内容区，读到的是位模式/栈垃圾。
2. **借用字段被误释放**（修 1 后才暴露）：struct 元素内容是数组 box 的借用副本，
   memcpy 只复制字段指针、未 +1。若 `Local.moved=false`，`leave_scope` 的
   `release_scope` 会 `StructRelease` 掉数组 box 持有的那份引用；动态 string 字段
   随即在后续迭代读到被复用内存（AQ 用例第二项 tag 输出成前一次求和值 180）。

## 决策

对齐 LLVM `codegen.rs`（ForEach 在 3271/3301/3298）两处同时修：

- struct 元素槽改为 `emit_alloca(reg_ir(elem_dt))`（结构体实际字节大小），
  `dial_array_get` 的 bits 经 `bits_as_ptr` 转成指针后整块 `memcpy` 进值槽。
- 迭代变量 `Local.moved = elem_is_struct`：借用副本生命周期结束不释放字段，
  由数组 box 自己持有引用。

非 struct 元素（标量/句柄/set 快照键）保持原 8 字节槽 + Store 路径，零改动。

## 备选方案

| 选项 | 正确性 | 代价 | 结论 |
|---|---|---|---|
| 给 `Local` 加 `struct_indirect` 标志，`Expr::Var` 对间接 struct 先 Load 指针 | 字段读可修，但所有用 `l.ptr` 的路径（赋值/字段写/ARC/返回）都要分支处理 | 影响面大、易漏路径 | ❌ 拒绝 |
| 值槽 + 解箱 memcpy + moved 标记 | 字段读与 ARC 两处一次修对，与 LLVM 同构 | 每次迭代多一次 memcpy（struct 元素本就是值拷贝语义） | ✅ 采纳 |

## 证据

- 修复前：`grades.dial` asm AVG/MIN/MAX/SORTED 垃圾、LLVM 正确；AQ 用例 asm 第二项
  tag=180（悬垂）、LLVM=92。
- 修复后：5 个 realworld 程序 asm 全部输出正确；AQ 用例 asm 与 LLVM 逐字节一致。
- 全量门禁 1139 ✅ / 0 ❌（含新增 AQ 组），28/28 checksum 一致、跨 9 次编译确定性、
  CVE 8/8 全绿。

## 后果

- **代价（本方案的下降面）**：struct 元素每次迭代多一次 `memcpy`（结构体字节大小），
  相对原「只存指针」多一次内存拷贝；这是值语义 struct 的正确性必需成本，与 LLVM 同口径。
- **收获**：补上 asm 主力后端相对 LLVM 的一处真实功能对等缺口；教训固化为 AQ 门禁，
  以后任何改动 foreach lower 的提交都会被双后端比对拦截。
- 连带：暴露「真实负载是 golden 用例覆盖不到的语义组合」——此后补多领域 realworld
  程序作为常规验证手段，而非只靠合成单测。
