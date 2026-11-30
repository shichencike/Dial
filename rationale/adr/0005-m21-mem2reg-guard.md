# ADR-0005：发版 correctness — M21 mem2reg 跨块悬空引用护栏

- **状态**：✅ 采纳（缺陷修复，非可选优化）
- **批次**：v1.23 发版门禁发现
- **日期**：2026-11-29
- **完整论证**：`CHANGELOG.md` → v1.23 Fixed 段；`rationale/unreleased-dev.md` → M21 / M28 条

## 背景

v1.23 发版跑全量门禁时，GUI 信号槽层出现 28 项运行时状态错乱（`signal_*_sig=bad`）。
用 v1.22 worktree 基线二进制对照 + 逐提交二分，定位到 `e8a44fe`（M21
`promote_readonly_slots`）是引入点：v1.22 发布包未含 M21，故不受影响。

根因：`promote_readonly_slots` 删除 `Load(slot)` 后只做块内 dst 替换（`subst_inst`
仅扫本块），若该 Load 的 dst 经块参数 / term args **跨块使用**则留下悬空引用，
读到未初始化栈。这与 M28 修过的 EarlyCSE 跨块悬空 bug 同类，但 M21 漏了护栏。

## 决策

两个选项：(a) 整体回退 M21 pass；(b) 修候选筛选。选择 **(b)**：新增
`slot_loads_local_only` 护栏——任一 Load 的 dst 跨块使用即拒绝提升该槽。

## 备选方案

| 选项 | 正确性 | 代价 | 结论 |
|---|---|---|---|
| 回退 M21 pass（删调用） | GUI 恢复 bad=0 ✅ | 损失 mem2reg 微小收益、放弃既有优化 | 保守但放弃收益 |
| 修候选筛选（护栏） | GUI 恢复 bad=0 ✅ | 拒绝少数不该提升的槽，性能实测在噪声内 | ✅ 采纳 |

## 证据

- v1.22 基线 bad=0；引入提交 e8a44fe bad=28；禁用 mem2reg 后 bad=0（坐实唯一根因）。
- 修复后：全量回归 1136 项全绿、GUI 0 项 bad、28/28 checksum、112/112 校验和一致。
- 性能：修复版正式基准几何平均 0.7793×，与此前复测 0.7745/0.7784 同一噪声带，无回退。

## 后果

- **代价（本方案的下降面）**：护栏使跨块使用的槽不再被提升（本就不该提升，理论无损失）；
  修复期增加了约一轮发版延迟与根因调查成本。
- **收获**：正确性回归在发版前被拦截；教训固化为两项门禁——
  (1) `slot_loads_local_only` 的 9 项单元测试（ADR 目录外的 `pass.rs` `#[test]`），
  (2) asm 跨 9 次独立编译确定性门禁（同次发版暴露的 HashSet 顺序漂移问题）。
- 连带修复：M21 候选槽来自 HashSet、`insert(0)` 顺序漂移令 Load 顺序跨进程不确定，
  曾使 tag CI「默认与 -O2 逐字节一致」偶发红、发布 job 被 skip；`cands.sort()` 按 vreg 定序解决。
