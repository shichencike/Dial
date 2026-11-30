# ADR-0003：跨块 invariant 固定 pin + 线性扫描混合

- **状态**：❌ 拒绝（未采纳）
- **批次**：M33（立项探索）
- **日期**：2026-11-28
- **修正关系**：修正 ADR-0002 的诊断偏差
- **完整论证**：`rationale/unreleased-dev.md` → M33 条

## 背景

ADR-0002 断言 b17 跨块值是「循环内多次 Store 的 alloca 栈槽、未 SSA 化」。
本轮用 `DIALC_DUMP_ASM_IR_POST` dump b17 优化后 IR，**推翻该断言**：跨块值确实是
SSA vreg，reload 来自 M9 每块线性扫描的段切换（每块入口无条件 reload resident），
不是栈槽未 SSA 化。于是改做精确 pin：把单一支配 def、非 phi、def 块 < 所有 use 块
的跨块 vreg 固定绑到预留 callee-saved，`phys()` 全程返回该 phys，预留寄存器从线性
扫描池排除。开关 `DIALC_PIN_INV=1` 隔离。

## 决策

不采纳。多轮调参均为净亏。

## 备选方案（实证）

| 配置 | checksum | 性能 | 结论 |
|---|---|---|---|
| use≥2、PIN_MAX=4、取 rbp（选中 b17 vreg46） | 28/28 ✅ | b17 +7.5%、b21 +16.9% ❌ | 占 rbp 挤掉短命值 |
| use≥1、PIN_MAX=2、取 rbx/r12（选中 vreg32/46） | 28/28 ✅ | b17 +11.8%、b21 +15.8% ❌ | 净亏，b01/b23/b15 略快属布局浮动 |
| LEGACY 全函数全局驻留（对照） | — | b17 +6.7%、b15 +17.8%、b21 +5.7% ❌ | 6 个 callee-saved 装不下 13 个短命值 + 跨块值 |

## 证据

- 决定性旁证：`DIALC_GRA_LEGACY=1`（M7-e3v 全函数全局驻留）对比 gra_linear 全面更慢，
  证明线性扫描整体更优，问题不在扫描本身而在跨块值被拆段 reload。
- 核心机制：**固定 pin 与块内线性扫描争抢同一 callee-saved 池**——pin 一个跨块值
  省下的 1~2 次段首 reload，抵不过少一个物理寄存器给 13 个短命值带来的 spill。

## 后果

- **代价（本方案的下降面）**：b17/b21 稳定退化 7~16%；b21 对寄存器分配布局敏感
  （±15% 假象），进一步放大净亏。
- **收获**：至此 M31（全局 first-fit）/M32（SSA pin，候选错）/M33（精确 pin，争抢池）
  三条增量路全部证伪。结论升级为：真正解法必须让 live interval **跨块连续**、resident
  跨块继承——即完整全局 Greedy RA + emit 状态机重构（ADR-0004）。
- 工作区回退到 M30 状态（checksum 28/28 抽验全对）。
