# 架构决策记录（ADR）

> 本目录把散落在 `rationale/unreleased-dev.md` 长文里的关键架构裁决，按标准 ADR
> 格式（背景 / 决策 / 备选方案 / 证据 / 后果）重组为**可检索的决策单元**。
> 这里是「为什么这么定」的索引；完整论证过程与原始数据仍在 `unreleased-dev.md` 对应批次。
> 一条 ADR 一旦写入即不改写——若决策被推翻，新增一条并在状态里标注「取代 ADR-XXXX」。

## 索引

| 编号 | 决策 | 状态 | 批次 | 日期 |
|---|---|---|---|---|
| [0001](0001-global-first-fit-greedy-ra.md) | 全局 phys 优先分配（Greedy RA Phase 1） | ❌ 拒绝 | M31 | 2026-11-28 |
| [0002](0002-loop-invariant-ssa-pin.md) | loop-invariant SSA 值全局 pin（Phase 2） | ❌ 拒绝 | M32 | 2026-11-28 |
| [0003](0003-cross-block-invariant-pin.md) | 跨块 invariant 固定 pin + 线性扫描混合 | ❌ 拒绝 | M33 | 2026-11-28 |
| [0004](0004-global-greedy-ra-adopt.md) | 完整全局 Greedy RA + emit 状态机重构 | ✅ 采纳并默认启用 | M34 | 2026-11-28 |
| [0005](0005-m21-mem2reg-guard.md) | 发版 correctness：M21 mem2reg 护栏修复 | ✅ 采纳（缺陷修复） | v1.23 门禁 | 2026-11-29 |
| [0006](0006-asm-foreach-struct-unbox.md) | asm foreach struct 元素解箱 + 借用字段不释放 | ✅ 采纳（缺陷修复） | v1.23 后真实负载 | 2026-12-01 |
| [0007](0007-asm-struct-arc-base-liveness.md) | asm struct ARC 基址寄存器跨 call 存活修复 | ✅ 采纳（缺陷修复） | v1.23 后真实负载 | 2026-12-02 |

## 裁决口径（贯穿全部 ADR）

- **正确性优先**：任何方案若 checksum 非 28/28 或 golden 差分不一致，一票否决。
- **几何平均 + 逐项回退**：以四语言 Dial/C 几何平均裁决，单项回退也如实记录。
- **「提升一面必下降一面」**：每条 ADR 的「后果」段必须写明代价，不报喜不报忧。
- **负结果也是资产**：证伪方案留痕，避免后续重复踩坑（这正是 0001~0003 存在的意义）。
