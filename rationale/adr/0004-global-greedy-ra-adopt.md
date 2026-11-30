# ADR-0004：完整全局 Greedy RA + emit 状态机重构

- **状态**：✅ 采纳，已默认启用（M34）
- **批次**：M34（已采纳，净赢）
- **日期**：2026-11-28
- **前置决策**：取代 [ADR-0001](0001-global-first-fit-greedy-ra.md) / [0002](0002-loop-invariant-ssa-pin.md) / [0003](0003-cross-block-invariant-pin.md) 的证伪结论
- **完整论证**：`rationale/unreleased-dev.md` → M34 条

## 背景

ADR-0001~0003 证伪三条增量路后，结论明确：必须兑现 M31 划定的边界——让 live
interval 跨块连续、resident 跨块继承。用户确认立项完整全局 Greedy RA + emit
状态机重构。

## 决策

实现全局连续 live interval + 跨块 resident 继承，默认启用，`DIALC_GRA_GLOBAL_LEGACY=1`
可整体回退。核心实现（`src/codegen_asm.rs`）：

- 全局指令编号：`block_base[i]` 累加各块 `insts.len()+1`，(块, 指令) → 全局 gid。
- 支配集迭代：`dom[b] = {b} ∪ ∩ dom[pred]`。
- 全局 live interval：每 vreg 的 `[def_gid, max_use_gid]`，跨块连续。
- Greedy first-fit：区间按 def_gid 升序，复用 6 个 callee-saved（`owner.end < s` 释放）。
- emit 状态机：`sync_global(gid)` 替代 `sync_dyn(ii)`；`begin_block` 不清空 resident；
  `flush_residency`/`end_block` 跳过；phi 参数仍强制落栈。

## 正确性锚点（从 M33 的 10 项 SIGSEGV 逐轮二分得出，缺一不可）

1. 单一 def、非 phi、非 alloca、非浮点；
2. 所有 use_gid ≥ def_gid（排除回边跳到 def 之前读到未初始化 phys）；
3. def 块不在任何循环体内（循环携带值跨迭代 phys 状态不可靠——**核心修复**）；
4. 循环头入口段强制 reload + 每次段切换无条件回写 dirty（回边使段编号倒退）。

另有规模守卫 `inst_count > 150` 跳过巨型内联函数，规避 b21 的 ±19% uop-cache 布局假象。

## 证据

- checksum 28/28；默认启用与 LEGACY 回退两版均全对。
- 27 个 golden/diff 用例两版分别编译，asm 输出逐字节一致。
- 四语言基准两轮几何平均 0.7687 / 0.7689（基线 0.7860），净赢 -0.0172 稳定复现。
- 关键项：b08 -10%、b17 -5%、b16/b18/b13 -3~4%；b21 持平。

## 后果

- **代价（本方案的下降面）**：强制回写增加 store，反汇编栈访问总量未必下降；收益来自
  phys 驻留时序与更少的地址搬运，而非栈访问数减少。实现复杂度显著提升（四道锚点 +
  规模守卫），回退开关是必要的安全阀。
- **收获**：比预期更简单——不需要 phi 消除 / edge splitting，只需四道正确性锚点即可
  安全跨块继承。这是性能专项首个稳定净赢，成为默认行为。
- 发布后 v1.23 实测几何平均收口到 0.7793×（含 M21 护栏修复后重测，同一噪声带）。
