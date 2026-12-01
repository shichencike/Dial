# 缺陷档案：asm 后端 struct 首字段为数组时字段写回双重释放

> 状态：**未修复（待下一轮治根）**。发现于 2026-12-01，第三批真实负载编写期间。
> LLVM 后端一直正确；asm 后端有确定性 SIGSEGV，三个优化级别（O0/O2/O3）均复现。

## 最小复现

```dial
struct B { tags: string[] = [], nums: int[] = [] }
fn main(): int {
    var t0: string[] = [];
    var n0: int[] = [];
    var b: B = B{ tags: t0, nums: n0 };
    var t: string[] = b.tags;   // 从「第一字段（offset 0）」取出数组
    t.push("A");                // COW
    b.tags = t;                 // 写回字段 → asm 退出时 SIGSEGV
    print(b.tags.get(0));
    return 0;
}
```

- asm：`dial_array_release` 收到垃圾指针（如 `0x64909dafaff56730`），`release_buffer`
  读 `((int64_t*)a)[-1]` 时 SIGSEGV（gdb 栈：`main() at np_f.s:133`）。
- LLVM：输出 `A`，rc=0。

## 定位结论（二分 + 汇编对账）

1. **跟随字段位置，不跟随类型**：交换字段顺序为
   `struct B { nums: int[] = [], tags: string[] = [] }` 后 asm 正常；
   单字段 struct（`tags: string[]` 或 `nums: int[]` 单独）均正常。
   故缺陷绑定「**第一字段（offset 0）为数组类型 + 该字段被取出→push→写回**」。
2. **规避模式**（均验证双后端一致）：
   - 构造前把数组备好再放进 StructLit（不在构造后写回字段）；
   - 或把数组字段放在非首位。
3. **汇编对账**：崩溃用例中 `t` 的栈槽与 struct 内容区尾部相邻，退出作用域时
   `release_scope` 对 `t` 与 struct 各字段逐一 `dial_array_release`；
   ARC 计数在「COW 新数组 / 旧数组 / 另一字段数组」三者间出现一次多余释放，
   具体是 `AssignField` 写回路径的 `RcRelease(old) → Store(new) → RcRetain(new)`
   与 `leave_scope` 释放叠加时，offset 0 字段的旧值被提前释放后又经别名释放。
   精确的根因（哪一条 retain/release 多配一次）尚未最终锁定，需继续审计
   `src/lower.rs` 的 `AssignField`（1040~1094）与 `store_value`（922~934）语义。

## 影响面

- 触发条件较具体（struct 首字段为数组 + 字段级写回），但这是真实业务代码的常见形态。
- `realworld/nested.dial` 刻意采用安全模式（首字段 string + 构造前 push），门禁绿；
  这不是"掩盖 bug"，本档案即为显性留痕。

## 建议治根方向（下一轮）

- 对照 LLVM `codegen.rs:3990` 的 `AssignField` 语义，逐指令核对 asm 侧
  `AssignField` 与 `leave_scope` 对数组字段的 retain/release 配对；
- 优先怀疑 `Expr::Var`/`Expr::Field` 的 `is_copy` 在"字段取值为数组"时的返回值
  （`src/lower.rs:1840~1850` 恒返回 `is_copy=true`）是否与借用语义冲突；
- 修复后须把本档案的最小复现加入 AQ/AR 双后端门禁，验证 asm 不再崩且与 LLVM 逐字一致。
