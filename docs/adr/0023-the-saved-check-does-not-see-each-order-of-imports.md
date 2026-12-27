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

1. The record holds as long as all that decided the check stays the same. An
   edit that can change the result for an imported module makes dmd check the
   program again. When it is not known if an edit can do that, dmd checks
   again. A check that was not necessary costs time only; a record that holds
   when it must not gives a wrong program.
2. The edit of a function body that did not decide the check does not end the
   record. This is the edit that the feedback cycle is for.
3. dmd itself says what decided the check: which function bodies, which
   positions in the source, which searches for a name, and if the time of the
   compile did. No search in the text of the program decides it. The embedded
   dmd has a small patch for this, and a dmd without the patch makes no record.
4. The record is for the modules that dmd checked with a report of their
   errors. When the fused frontend comes to an import of another module, dmd
   checks the program before the fused frontend goes on.
5. A program for which dmd prints something at compile time has no record, so
   that dmd prints it each time.
6. The record does not hold the instances of the templates of imported modules,
   and a new instance does not end it. The fused frontend analyses an instance
   in full, as dmd does, or it stops.
7. The order in which function bodies and template instances reach modules that
   import each other is not in the record in full. This is the difference from
   dmd that the next section states.

## The accepted difference from dmd

The owner accepted one difference on 2026-12-24: the order of the imports that
dmd reaches through function bodies and template instances. There is no other
known one.

What remains of it is this case. At the check, one function body makes dmd load
a group of modules that import each other. Then an edit of a body that dmd
analyses earlier makes that body load the same group, and from another module
of it. For example, the last function of a program uses an instance that
imports the first module of a pair. The edit makes the first function use an
instance that imports the second module of the pair, and the pair is not valid
from that side. The record still holds, so the fused frontend does not reject
the program, and dmd does.

The reason to accept it: to know this order, the fused frontend would have to
analyse the program in the order of dmd, which is the work that it is there to
avoid.

## Considered options

- Only the import declarations of the root modules decide. Rejected: a
  declaration that is no import can decide the order too. A variable with a
  type of an imported module makes dmd analyse that type first.
- The first module of each group of modules that import each other, in the
  record. Rejected: the fused frontend then has to compute the order in which
  dmd analyses modules, for a program that it does not analyse in that order.
- The full text of the root modules decides. Rejected: each edit of a function
  body then makes a slow run.
- The position of each declaration decides. Rejected: an edit that adds a line
  to a unit test then makes a slow run.
- A search in the text for what can take a position or the time. Rejected: it
  cannot be complete. A program can make such a text at compile time, and an
  imported module can take the position of a symbol of the program.
- The set of instances of imported templates that dmd made at the check, with a
  new check for each new instance. Rejected: the fused frontend analyses the
  new instance itself, so dmd would do the same work a second time.
- The bodies that the text of the declarations can reach by name. Rejected: a
  template of a library can find a function of the program by reflection, with
  no name in the text of the program.
- The output of dmd in the record. Rejected: the output of the root modules
  can come from a function body that did not decide the check.
- dmd on each run. Rejected: the time of dmd is the time that the fused
  frontend must remove.

## Consequences

- The order that remains matters only for modules that import each other and
  whose declarations test each other. It is not known if a real library has
  such modules.
- A change of a declaration in a root module makes one slow run, also when the
  program stays valid.
- A program that takes a line number at compile time outside a function body
  makes a slow run after each edit that adds or removes a line. A program that
  takes the time of the compile makes a slow run each time.
- An update of dmd needs the patch again, and a new look at the places where
  dmd takes a value from a position or a clock.
