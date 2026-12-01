
# 缺陷档案：asm 后端 struct 多句柄字段 ARC 释放 SIGSEGV（已修复）

> 状态：**已修复**（2026-12-02）。发现于 2026-12-01，第三批真实负载编写期间。
> LLVM 后端一直正确；asm 后端有确定性 SIGSEGV，三个优化级别（O0/O2/O3）均复现。
> 修复提交见 CHANGELOG [Unreleased] 段与 commit 正文。

## 最小复现

```dial
struct B { a: string[] = [], b: int[] = [] }
fn main(): int {
    var a0: string[] = []; var b0: int[] = [];
    var x: B = B{ a: a0, b: b0 };
    var t: string[] = x.a;   // 从第一字段取出
    t.push("Q");             // COW
    x.a = t;                 // 写回字段
    print("A=" + x.a.get(0));
    return 0;                // 退出作用域 → asm SIGSEGV
}
```

- asm（修复前）：`dial_array_release` 收到垃圾指针（如 `0x875faf62e69befa0`），
  `release_buffer` 读 `((int64_t *)a)[-1]` 时 SIGSEGV（gdb 栈：`main() at e1.s:132`）。
- LLVM：输出 `A=Q`，rc=0。

## 精确触发条件（实验矩阵，6 组对照）

| 实验 | struct 布局 | 写回字段 | asm 结果 |
|---|---|---|---|
| E1 | `{a:int[], b:int[]}` | a (offset 0) | **SIGSEGV** |
| E2 | `{a:int[], b:int[]}` | b (offset 8) | 正常 |
| E3 | `{a:string, b:string[]}` | b (offset 8) | 正常 |
| E4 | `{a:string[], b:int[]}` | b (offset 8) | 正常 |
| E5 | `{a:int[]}` 单字段 | a (offset 0) | 正常 |
| E6 | `{a:string[], b:int[]}` | a (offset 0) | **SIGSEGV** |

初看像"首字段为数组 + 写回 offset 0"，但 E2（写回 offset 8）在某些布局下也正常、
E4（首字段 string[]）写回 offset 8 正常——单看字段位置与类型无法解释。真正的分界是
**struct 退出作用域时连续执行 ARC 的句柄字段数 ≥ 2**。

## 根因（gdb 观察点 + 汇编对账，2026-12-02 锁定）

gdb 对 struct 第二字段槽下硬件观察点，崩溃时该槽的值**仍然正确**
（`s328=0x9af1338`），但 `release_buffer` 收到的参数却是无关的
`0x9887110a23afa6e2`。差在取基址的寄存器。修复前退出区汇编：

```asm
128: movq 112(%rsp), %r10   # r10 = 结构体基址
129: movq 0(%r10), %rdi     # 读字段0
130: call dial_array_release@PLT   # ← call 破坏 caller-saved 的 r10
131: movq 8(%r10), %rdi     # ← 用被破坏的 r10 读字段1 → 垃圾
132: call dial_array_release@PLT   # 崩溃
```

`src/codegen_asm.rs::inst_struct_arc` 把基址加载到 `self.g2()`：
- x86-64 → `r10`，AArch64 → `x10`，**两者都是 caller-saved 临时寄存器**；
- 循环里只在进入时 `lg` 一次基址，随后对每个需 ARC 的字段发
  `movq off(a), arg; do_call(arc_sym)`；
- 第一次 `do_call` 不保证保留 `a`，第二次字段读取遂从残留值取址。

**为何上一轮的"交换字段顺序/构造前 push 可规避"是假象**：这些改写改变了栈上
`a` 残留值的偶然内容——有时恰好落在可读/合法区域，看起来"正常"，但语义上仍是
从被破坏的寄存器取址，只是没崩。故不能作为规避手段，必须治根。

**为何单字段不触发**：只有一次 `do_call`，`a` 在使用后立即失效，无第二次读取。

## 修复

`src/codegen_asm.rs::inst_struct_arc`：把 `self.lg(Value::Reg(ptr), &a)` 从循环外
移进循环内、每个需 ARC 字段前重新加载。`ptr` 是跨 call 存活的 vreg（栈槽/驻留位
有效），每次 `lg` 都能取回正确基址。x86-64 与 AArch64 两分支同源受益。

- 单字段场景：指令序列与修复前**逐字节一致**，既有 checksum 门禁不受影响；
- 多字段场景：每两次字段释放之间多一条基址重载（正确性换一条 mov，性能可忽略）。

修复后退出区（`e1.s`）：

```asm
128: movq 112(%rsp), %r10
129: movq 0(%r10), %rdi
130: call dial_array_release@PLT
131: movq 112(%rsp), %r10   # ← 重新加载基址
132: movq 8(%r10), %rdi
133: call dial_array_release@PLT   # 正常
```

## 验证

- E1/E6 最小复现：asm 由 SIGSEGV 变为与 LLVM 逐字一致（`V=1` / `V=Q`）。
- 新增 `tests/run_tests.sh` **AS 门禁**（在 AQ 之后）：单个 Dial 程序同时覆盖
  ① 首字段数组写回 ② 三字段混合类型逐一写回 ③ struct 值副本多字段 retain/release；
  断言 asm 与 LLVM 输出逐字一致且等于 `.expected`。
- 全量门禁 **1159 ✅ / 0 ❌**（AS +1），28/28 checksum、CVE 8/8 全绿。

## 教训（写入工程约定）

1. 任何在 `call` 之后仍需存活的地址/句柄，绝不能放在 `g1()/g2()`（rax/r10、
   x9/x10）这类**明确的 caller-saved 临时寄存器**里；跨 call 要么从 vreg 重读，
   要么用 callee-saved 寄存器并纳入 prologue/epilogue。
2. 二分时"某改写能规避"不等于找到根因——若缺陷本质是寄存器存活/GC 生命周期，
   改写只是在扰动内存布局，必须 gdb 观察点确认值本身是否正确。
