---
status: proposed
---

# A run at compile time uses the code of the program

D runs functions while it compiles, for example for the value of an `enum`.
dmd has an interpreter for that, which has other rules than a program that
runs. The fused frontend (ADR 0022) has the rule "same observable behaviour".
The owner also asked for one emission of code for the run at compile time and
for the program, and for a design for speed.

Terms. A **run** is one execution of functions while the program compiles. A
pointer is **by name** when the program takes it with `&v` or by a `ref` to a
whole variable `v`. dmd keeps the variable in such a pointer. Each other
address into a variable is **by object**: dmd keeps the value in it.

## Decision

1. A run uses a copy of the bytecode of the program. The copy has a check at
   each operation that D can refuse at compile time.
2. Storage of a run that an address can refer to stays until the result of the
   run is a constant. No address of a run can refer to storage with another
   use, so an invalid program cannot make the compiler read wrong memory.
3. A run gives the result of dmd, or it refuses what dmd refuses, or it stops
   as "not implemented" (ADR 0022, items 3 and 5). The list below has the only
   exceptions.
4. A compound assignment on integers gives the result that dmd gives at
   compile time, also where a program that runs gets a different result. The
   same source can thus have two results, as with dmd.
5. A run stops, and does not guess, where an address alone does not show what
   dmd does: a by-name pointer to a struct or to a static array of a call that
   ended, a by-name pointer to a variable of a function that a later call runs
   again, and a pointer into a static array parameter of a call that ended.

## Accepted differences from dmd

The owner has not confirmed these. The issue of the work (#1216) has the
questions.

- A struct or a static array that a loop body declares has the same storage in
  each iteration, as in native code. dmd makes a new one each time. A pointer
  from an earlier iteration sees the new value. The program has undefined
  behaviour when it runs. An exact answer needs a second form of the code.
- dmd refuses some valid programs that give a `ref` parameter to a recursive
  call. The run accepts them. To find them needs work at each call.
- After a copy of a static array, dmd uses one array for both at compile time:
  after `int[2] c = b; c[0] = 9;` the value of `b[0]` is 9. The same is true
  for a static array as an argument. The specification says that the copy is a
  different array, and a program that runs has two. A run has two. In the
  other direction, an assignment to a full static array separates it from its
  older slices in dmd, and does not do so in a run or in native code.
- dmd says that the address of a struct and that of its first field are
  different. In a run they are the same, as in native code.

## Considered options

- An interpreter with the memory model of dmd. It is a second implementation
  of each operation, it needs a tree that the fused frontend does not have,
  and its speed is that of dmd.
- A mark in each pointer that says how the program took it. It makes the
  layout of a pointer different from that of native code.
- Give the storage back at the end of each call, and check each address when
  the run uses it. A new call can use the storage before the check, so a wrong
  address is not found.

## Consequences

- A run needs memory for each call whose variables have an address, until it
  ends. A run that needs more than the reserved address space stops.
- A new kind of instruction must say what a run checks before it.
