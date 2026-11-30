# ADR-0002：loop-invariant SSA 值全局 pin（Greedy RA Phase 2）

- **状态**：❌ 拒绝（未采纳）
- **批次**：M32（立项探索）
- **日期**：2026-11-28
- **取代关系**：诊断假设被 [ADR-0003](0003-cross-block-invariant-pin.md) 修正
- **完整论证**：`rationale/unreleased-dev.md` → M32 条

## 背景

接续 ADR-0001：全局 phys first-fit 已证伪（保守长区间占满 phys、段切换反增回写；
加跨块继承则 checksum 17/28）。本轮换「精准 pin」路线，试图避开全局分配的两处
退化：不做全局分配，只 pin **严格单一定义、非 phi、跨 ≥2 块**的 SSA vreg 到固定
callee-saved phys。写时双写栈槽 + phys，读时恒走 phys（`phys()` 全程有效），
块边界清空 resident 不影响。正确性论证：单一定义保证值全程不变，双写保证未 pin
路径读到最新值。开关 `DIALC_PIN_INVARIANTS=1` 隔离。

## 决策

不采纳。实现原型（FnEmit 新增 `pin_invariants` / `pin_phys`，三处分配循环跳过
pin 占用的 callee-saved，`sg()` 对 pin 值双写），但**零收益**且候选不存在。

## 证据

- checksum 28/28 一致（正确性 OK）。
- 快速计时六项全部 ≈1.000：b17 1.003 / b16 0.997 / b18 1.004 / b14 1.004——零收益。
- `DIALC_PIN_DEBUG` 诊断：b17/b16/b18 的跨块值**没有一个满足「单一 def 普通 vreg」候选**。
  跨块 vreg 全是 Alloca 地址槽（`alloca=true, notres=true`, `promotable=0`）；
  b17 的 `aik`/`B base`/`C base`/`i*64` 都是**循环内多次 Store 的栈槽**（k 循环每轮写、
  j 循环每轮读），不是全程 invariant。
- 反汇编：b17 j 循环体 39 行含 6 次 load + 2 次 store；j 循环执行 64³=262144 次，
  约 210 万次冗余栈访问，是 b17 3.96× 的结构性瓶颈。

## 后果

- **代价（本方案的下降面）**：实现复杂度上升但零性能收益；伪实现对 pin 候选的
  定义假设错误。
- **收获（含对自身诊断的修正）**：本轮断言「跨块值是未 SSA 化 alloca 栈槽」——
  后续 ADR-0003 用 IR dump **推翻**此断言（实际是 SSA vreg，reload 来自 M9 段切换）。
  真正根因锁定为「loop-invariant 栈槽未 SSA 化」，解法需 LLVM 级 LICM + mem2reg。
- 工作区回退到 M30 状态（几何平均 0.7849，checksum 28/28）。
