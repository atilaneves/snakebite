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
   as "not implemented" (ADR 0022, items 3 and 5).
4. A compound assignment on integers gives the result that dmd gives at
   compile time, also where a program that runs gets a different result. The
   same source can thus have two results, as with dmd.
5. A run stops, and does not guess, where an address alone does not show what
   dmd does: a by-name pointer to a struct or to a static array of a call that
   ended, a by-name pointer to a variable of a function that a later call runs
   again, and a pointer into a static array parameter of a call that ended.

## Where a run stops for now

The owner requires the same observable behaviour as dmd. dmd and native code
disagree on each of these, and one emission gives the native result. A run
that comes to one of them stops as "not implemented", and the same code still
runs when the program does.

- The address of a struct or a static array that a loop body declares. dmd
  makes a new one in each iteration; native code uses the storage again.
- A copy of a static array that something else can still use. After
  `int[2] c = b; c[0] = 9;` the value of `b[0]` is 9 while dmd compiles, and 1
  in a program that runs.
- An assignment to a full static array that has an address. dmd gives the
  variable new elements, and an older slice keeps the old ones.
- A `ref` or a pointer to a variable of a call, in a later call of the same
  function that is inside the first one. dmd refuses some of these programs
  although they are valid.
- A comparison of `void*`. dmd says that a struct and its first field have two
  addresses.
- An expression whose later part changes what an earlier part reads. Native
  code can find a place after the code beside it ran, or a second time.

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
