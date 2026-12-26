---
status: accepted
---

# The saved check does not see each order of imports

dmd analyses each declaration of each module that a program imports. It
rejects the program when one of them has an error, also when nothing uses the
declaration. The fused frontend (issue #1203) reads a declaration only when
something needs it, so it does not find such an error. The owner requires the
same observable behaviour as dmd, and accepts a result that is computed one
time and saved on disk. This is the **Saved check**: dmd checks the program,
and a record says that the imported modules are valid. While the record holds,
dmd does not run.

The declarations of an imported module depend on its text, the flags, the
paths, the working directory and the files that it reads. The record holds all
of these. For modules that import each other, they can also depend on which of
the modules dmd analyses first, and the importing program decides that. An
example is two modules in which each declares a name only if the other one does
not have its name. Such a pair can be valid from one side and invalid from the
other.

## Decision

1. dmd analyses the declarations of the root modules first, and the function
   bodies that the declarations did not need after them. When it checks the
   program, it notes which function bodies it read for the declarations: those
   that it ran at compile time, those with an inferred type, and so on. The
   record holds a hash of the declarations, of the imports in all function
   bodies, and of the bodies that dmd noted.
   This is sufficient for the first part. It is a computation with no other
   input, so with the same text it reads the same bodies and gives the same
   result. No rule about the text says which bodies count: dmd itself says it.
2. After the first part, dmd is done with each module that it loaded. A body
   can then change the result for an imported module only if it makes dmd load
   a module. If such a module belongs to a group of modules that import each
   other, the body that made dmd load it is in the hash too.
3. The record holds the names of the files that dmd read. If the fused
   frontend finds in its own work that the program needs a module that is not
   one of them, dmd checks the program again before the fused frontend reads
   that module.
4. A program for which dmd prints something at compile time, such as the text
   of a `pragma(msg)`, has no record. dmd runs each time and prints it.
5. When it is not known if the record would say all that decided the check,
   there is no record.

## Known differences from dmd

In each of these cases the record still holds, so the fused frontend does not
reject the program, and dmd does.

- The owner accepted this one on 2026-12-24: the order of the imports that dmd
  reaches through function bodies and template instances. What remains of it
  after points 1 and 2 is this case. At the check, one function body makes dmd
  load a group of modules that import each other. Then an edit of a body that
  dmd analyses earlier makes that body load the same group, and from another
  module of it. For example, the last function of a program uses an instance
  that imports the first module of a pair. The edit makes the first function
  use an instance that imports the second module of the pair, and the pair is
  not valid from that side.
- The owner did not decide on this one: an edit of a function body makes a new
  template instance that imports a module with an error, and the program needs
  no name of that module. dmd loads each module that an instance imports. The
  fused frontend looks only for the names that it needs, so it does not find
  that the module is new. Now it stops at an import of a full module in a
  template of the program, so the program does not run. When it reads such an
  import, it must do point 3 for the import too.
- The number of a line in a declaration can decide an import. An edit of a
  body above the declaration then changes the number, and not the hash.

## Considered options

- A hash of only the import declarations of the root modules. Rejected: a
  declaration that is no import can decide the order too. A variable with a
  type of an imported module makes dmd analyse that type first.
- The first module of each group of modules that import each other, in the
  record. Rejected: the fused frontend then has to compute the order in which
  dmd analyses modules, for a program that it does not analyse in that order.
- The full text of the root modules, for each program or for each one with a
  mixin, a `static if` or a `static foreach` at module level. Rejected: each
  edit of a function body then makes a slow run. Cerealed has such
  declarations in its tests.
- The bodies that the text of the declarations can reach by name. Rejected: a
  template of a library can find a function of the program by reflection, with
  no name in the text of the program.
- The output of dmd in the record. Rejected: the output of the root modules
  can come from a function body, which the record does not hold.
- dmd on each run. Rejected: the time of dmd is the time that the fused
  frontend must remove.

## Consequences

- The order that remains matters only for modules that import each other and
  whose declarations test each other. It is not known if a real library has
  such modules.
- A change of a declaration in a root module makes one slow run, also when the
  program stays valid. A change of a function body does not, unless dmd noted
  that body, or its imports change.
- A new build of `sb` makes a new record (ADR-0020), which removes a wrong
  result of this kind. A change of a flag or of an imported file does too.
