---
status: accepted
---

# The saved check holds while dmd reads the same text first

dmd analyses each declaration of each module that a program imports. It
rejects the program when one of them has an error, also when nothing uses the
declaration. The fused frontend (issue #1203) reads a declaration only when
something needs it, so it does not find such an error. The owner requires the
same observable behaviour as dmd, with no exceptions, and accepts a result that
is computed one time and saved on disk. This is the **Saved check**: dmd checks
the program, and a record says that the imported modules are valid. While the
record holds, dmd does not run.

The analysis of dmd has state: which modules and instances exist, how far each
function is analysed, and the numbers in the names that dmd makes. The result
of one step can depend on all steps before it. Two modules that import each
other can be valid from one side and invalid from the other. Two functions that
call each other can have a type only when dmd starts at one of them. So an edit
can change what dmd says of text that did not change.

Only one thing about this state is certain. dmd is deterministic: when it gets
the same input in the same order up to a point, it finds the same up to that
point.

## Decision

1. The record holds only when dmd would be done with all imported modules
   before it first reads something that changed. All that it found up to then is
   found again. For each other edit, dmd checks the program again.
2. dmd reads the declarations first, then the function bodies in the order of
   the modules and of the text. A function body can make it load a module: a
   **Late module**. So an edit of a body needs a check when a late module comes
   after that body, and it needs none when each late module comes before it.
   It is of no importance if dmd reported the errors of the module.
3. The record says nothing of the function bodies and of the instances that
   they make. The fused frontend must analyse these as dmd does, or stop
   (ADR-0022). The record is exact only where it does so: a record cannot
   correct another result of the fused frontend. dmd reads the body of a
   function for its return type as soon as something names the function. It
   reports errors in that body also in a test for errors. So does the fused
   frontend (#1289).
   The fused frontend uses the order of dmd for names that a module gets while
   dmd analyses it, for example from a `static if` or a mixin. It stops where
   it does not know that order (#1290).
4. When the fused frontend comes to an import of a module that dmd did not check
   for the record, or of one with an error that dmd did not report, dmd checks
   the program before the fused frontend goes on.
5. dmd itself says what it read and when, and from which positions in the source
   it took a value. No search in the text of the program decides it. The
   embedded dmd has a small patch for this, and a dmd without the patch makes no
   record.
6. A comment or a line that moves text needs no check when dmd took no value
   from a position that moved. All positions go through a few functions of dmd,
   and the patch is in these.
7. dmd numbers some names while it parses: first those of the root modules,
   then those of the imported ones. dmd says which function bodies have
   something with such a name, and an edit of one of these needs a check. An
   edit can also add such a thing to a body. The fused frontend has none of
   them and stops there, so dmd checks the program (decision 11). It also stops
   when a program looks for a name that only the compiler can declare. Who adds
   one of these things to the fused frontend must replace this rule.
8. A new unit test needs no check when it comes after the last late module, its
   attributes name nothing, and dmd gave the program no unit tests and no value
   that has their number.
9. The contents of a file decide, not its time stamp. The stamp only saves the
   read of a file that has the same one.
10. A program for which dmd prints something at compile time has no record, so
    that dmd prints it each time.
11. Before the fused frontend stops at something that it does not have, dmd
    checks the program if it did not check the same text. So the user sees the
    errors of an invalid program, and not that a part of it is not implemented.

## Considered options

- The owner accepted one difference on 2026-12-24: the order in which function
  bodies reach modules that import each other. The owner then took it back: the
  requirement is no difference from dmd.
- A late module that does not depend on the order of the imports needs no
  check. Rejected: to show it, dmd analysed the modules a second time in a copy
  of the process and in another order. Two orders can both be consistent and
  find different modules, so this proves nothing. The state that a module can
  depend on is not only the order of the imports.
- Only the import declarations of the root modules decide. Rejected: a
  declaration that is no import can decide the order too. A variable with a
  type of an imported module makes dmd analyse that type first.
- The full text of the root modules decides. Rejected: each edit of a function
  body then makes a slow run.
- The position of each declaration decides. Rejected: an edit that adds a line
  to a unit test then makes a slow run.
- A search in the text for what can take a position or the time. Rejected: it
  cannot be complete. A program can make such a text at compile time, and an
  imported module can take the position of a symbol of the program.
- The bodies that the text of the declarations can reach by name. Rejected: a
  template of a library can find a function of the program by reflection, with
  no name in the text of the program.
- The output of dmd in the record. Rejected: the output of the root modules
  can come from a function body that did not decide the check.
- dmd on each run. Rejected: the time of dmd is the time that the fused
  frontend must remove.

## Consequences

- A program whose last function body loads a late module gets a slow run after
  each edit of a body. A test runner in the last root module can make this so.
- A change of a declaration in a root module makes one slow run, also when the
  program stays valid.
- An edit of a function body that has a class with no name, a bit field with no
  name, an invariant, or a function literal with a parameter with no type makes
  one slow run.
- While the fused frontend stops at something in a program, dmd runs after each
  edit of that program.
- The record needs a digest of each imported file, so the first check of a
  program costs more than with no record.
- A program that takes a line number at compile time outside a function body
  makes a slow run after each edit that adds or removes a line. A program that
  takes the time of the compile makes a slow run each time.
- An update of dmd needs the patch again, and a new look at the places where
  dmd takes a value from a position or a clock, numbers a name while it parses,
  or uses a unit test that nothing names.
