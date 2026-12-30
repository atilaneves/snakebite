---
status: proposed
---

# A run at compile time uses the code of the program

D runs functions while it compiles, for example for the value of an `enum`.
dmd has an interpreter for that, which has other rules than a program that
runs. ADR 0022 sets the compatibility rule for the fused frontend.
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
3. Follow ADR 0022 for results, refusals and compile-time stops. The
   cases below propose how to match dmd. This proposal makes no exception
   for a dmd defect.
4. A compound assignment on integers gives the result that dmd gives at
   compile time, also where a program that runs gets a different result. The
   same source can thus have two results, as with dmd.
5. In a run, a by-name pointer is not an address. It is the number of the
   variable, with a mark that no address has. The run knows where the last call
   that made the variable has it, as dmd does, and it refuses the use of a
   variable that no call has. Each other pointer of a run is an address.
6. The copy has the order of evaluation of dmd. In a few cases native code finds
   a place after the code beside it ran, and dmd finds it before.
7. In a run, a static array that is a full variable is not at a fixed place. The
   variable says where its array is, and each instruction finds the array
   through the variable. In dmd `int[2] c = b;` gives `c` the array of `b`, so
   after `c[0] = 9;` the value of `b[0]` is 9 while dmd compiles, and 1 in a
   program that runs. A run does this for a first value, an assignment, an
   argument, a result and a part of a static array. An address that the program
   took before an assignment stays in the array that the variable had.
8. The place of a static array in a struct or in another array is fixed, because
   the layout is that of native code. When such an array gets the array of a
   variable, the array moves there, and the variables that had it find it there.
9. In a run, a function that gives a struct or a static array has a variable of
   its own for it, and the caller gets the value when the call ends. Native code
   writes the result directly to the place of the caller, so the caller could
   see a result that is not complete. In dmd it cannot.
10. In a run, the address that a function takes of its `this` has a mark. dmd
    takes that address for one of the value and not of the variable: it is not
    equal to `&s`, and dmd refuses to give `s` a new value through it. Reads,
    and writes to fields, go to the variable.
11. dmd destroys a value that no variable has only in code for a program that
    runs. A run thus skips that destructor call, and it does the postblits and
    the other destructor calls.

## Where a run stops for now

In each case below, dmd and native code disagree and one emission gives
the native result. This alone does not establish a dmd defect. A run
that comes to one of them stops as "not implemented", and the same code still
runs when the program does.

- One static array for two parts of variables, as after `s.a = t.a;`. Decision 8
  has one place for an array.
- A copy to a static array in a struct or in another array when the program has
  an address in one of the two arrays, or when a `ref` names the target. The
  array cannot move then, or dmd has another rule that depends on what the `ref`
  is of.
- An assignment to a static array of structs when the program has an address in
  one of its structs, or when another variable has the structs. dmd makes new
  structs, and what had the old ones keeps them.
- A copy between elements that are static arrays. dmd gives each element of the
  target the array of the source.
- A copy of a static array that is not storage of the program and not the result
  of a call.
- An assignment to elements of what a call or an assignment gives. dmd finds
  that array one more time after the value.
- The return of a slice with a by-name pointer in an element, when dmd refuses
  that pointer in an array. An address does not say if the pointer is in an
  array or in a slice of one.
- A call that gives a `ref` parameter another parameter of the same function,
  which gets its value in the same call. dmd takes that value away.
- A comparison of `void*`. dmd says that a struct and its first field have two
  addresses.
- A comparison of two pointers to fields that have equal values. dmd says that
  the pointers are equal, also when the fields are of two variables.
- A comparison of the address of a `this` that is a field with a pointer to that
  field. dmd says that they are equal.
- A second value in a temporary while the program has an address in the first
  one. In dmd each value has storage of its own.
- A struct in a function that uses variables of that function.
- The value of an assignment to the elements of a slice that is a variable. In
  dmd the value is new elements, and not those of the variable.

## Considered options

- An interpreter with the memory model of dmd. It is a second implementation
  of each operation, it needs a tree that the fused frontend does not have,
  and its speed is that of dmd.
- A mark in each pointer of a program and of a run. It makes the layout of a
  pointer different from that of native code. The mark of decision 5 is only in
  a run, and no pointer that is not null leaves a run.
- An address for each by-name pointer, and a search for the variable that it is
  in. dmd reads the variable of the last call, which can have another address,
  so an address cannot give the result of dmd.
- A place for each static array in a struct or in another array that the run can
  change, as for a variable. Each access to a struct as a whole must then
  collect its parts, and an address in it does not have the layout of D.
- Give the storage back at the end of each call, and check each address when
  the run uses it. A new call can use the storage before the check, so a wrong
  address is not found.

## Consequences

- An access to a static array in a run reads one more address. A static array
  that no copy and no address has a part in stays at a fixed place.
- A run needs memory for each call that has an address in a struct, a static
  array or a temporary, until the run ends. A by-name pointer to another
  variable needs none. A run that needs more than the reserved address space
  stops.
- A new kind of instruction must say what a run checks before it.
