# ADR-0001：全局 phys 优先分配（Greedy RA Phase 1）

- **状态**：❌ 拒绝（未采纳）
- **批次**：M31（立项探索）
- **日期**：2026-11-28
- **完整论证**：`rationale/unreleased-dev.md` → M31 条

## 背景

用户立项「架构级治根」——实现完整 Greedy RA（跨块 live interval + call 点切断 +
全局 phys 分配）。本轮做 Phase 1 最小原型，验证核心假设：把 M9 的**每块独立
first-fit** 换成**全函数一次 first-fit**，能否消除 b17 内层循环每轮 8 次栈重载。

反汇编根因：b17 j 内层循环体是单块（`jmp` 回自身），每轮仍有 8 次栈访问。
这些值在 IR 层已被 LICM/SSA 提升，但 `build_linear_plans` 按块独立分配——
aik 定义在 k 循环块、use 在 j 循环块，在 j 块的 range 是单点，6 个 phys 被
j 块短命值占满，aik 被挤出走栈。扩池实验证明峰值活跃 ≤6，瓶颈是分配策略而非
phys 数量。

## 决策

不采纳「全局 phys 分配 + 保留现有块边界机制」。实现 `build_global_linear_plans`
（`DIALC_GRA_GREEDY` 开关）：全局指令序号 → 全函数 live interval → 一次 first-fit
→ 同一 vreg 全程同 phys，但**块边界 emit 状态机不变**。

## 备选方案（实证）

| 版本 | checksum | 性能 | 结论 |
|---|---|---|---|
| 全局分配（块边界机制不变） | 28/28 ✅ | b17 +20%、b18 +23%、b15 +26% ❌ | 栈访问 79→118，保守长区间占满 phys、段切换反增回写 |
| 全局分配 + 跨块 resident 继承（块尾不 flush / 块首不清空） | 17/28 ❌ | 6 项崩溃/错误 | phi 边界与分支汇合处 phys 归属冲突，正确性崩塌 |
| 纯全局分配（回退继承） | 28/28 ✅ | 全面变慢 | 同第一版 |

## 证据

- 反汇编：b17 j 循环体 `0x1e0/0x1d0/0x1a0/0x2c8/0x188(%rsp)` 逐轮 reload。
- 三版本 A/B 数据如上表；正确性由 checksum 28/28 一票否决第二版。

## 后果

- **代价（本方案的下降面）**：全局分配单独用反而更慢；加继承则正确性崩塌。
- **收获**：精确划定真正难点 = **emit 块边界状态机重构**（`flush_residency` /
  `begin_block` / `end_block` / `sync_dyn` 的耦合）。这是 LLVM Greedy RA 需要
  「live interval 精确切分 + phi 感知 + call 点 spill/reload」的架构工程，非增量可及。
- 工作区回退到 M30 状态（几何平均 0.7860），二进制重建、零残留。
