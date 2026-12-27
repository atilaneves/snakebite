---
status: accepted
---

# The saved check holds for each order of the imports in bodies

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
of these. They can also depend on which modules dmd analysed before, and the
importing program decides that. An example is two modules that import each
other, and each declares a name only if the other one does not have its name.
Such a pair can be valid from one side and invalid from the other. The modules
do not have to import each other: the order of the declarations in one module
can have the same effect.

dmd analyses the declarations of the program first, and then the function
bodies. An import in a function body, or in an instance that a body uses, can
load a module at that late time. The edit of a body can thus change which late
module dmd loads first.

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
7. The import declarations in function bodies do not decide the record. When
   the fused frontend comes to one, the record says if the module is checked,
   and if the module is the same in each order of the late imports. If not, dmd
   checks the program again.
8. dmd itself proves that a late module is the same in each order. At the
   check, a copy of the process, in the state before the function bodies,
   analyses the module as if the program imports it first. The module is proven
   when dmd finds no error, and when each search for a name finds the same as
   in the complete modules. The check of the program itself must also have only
   such searches. Where the analysis of a declaration needs the same
   declaration again, both must come to this at the same places. A proof stays
   valid while the files that the module reaches stay the same.
9. A new unit test does not end the record when no declaration can see it. dmd
   says if a declaration got the unit tests of something or looked for the name
   of one. This is only for a unit test that dmd analyses with no search for a
   name before the function bodies. Another one, such as one in a template or
   with an attribute of the program, is a declaration as each other one.
10. A new time stamp of an imported file does not end the record when the text
    is the same.

There is no known difference from dmd.

## Considered options

- Only the import declarations of the root modules decide. Rejected: a
  declaration that is no import can decide the order too. A variable with a
  type of an imported module makes dmd analyse that type first.
- The first late module of each group of modules, in the record. Rejected: the
  fused frontend then has to compute the order in which dmd analyses modules,
  for a program that it does not analyse in that order.
- No proof, and a difference from dmd for an edit that changes the order of the
  late imports. Rejected: the owner requires the behaviour of dmd with no
  exception. An earlier version of this record had this difference.
- A new check for each edit of the body that loads a late module first.
  Rejected: it makes a slow run for a usual edit, and an edit of an earlier
  body can still change the order.
- A comparison of what the late modules declare, for each order that is
  possible. Rejected: the number of orders is too large, and dmd analyses some
  declarations only when something uses them.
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

- The first check is slower, because each late module that a body or an instance
  names needs a proof. The next checks use the same proofs.
- A program that uses a late module with no proof makes a slow run after each
  edit.
- A change of a declaration in a root module makes one slow run, also when the
  program stays valid. So does each change of the text of an imported module,
  also in a function body: dmd reads the full text for errors of the syntax.
- When an imported module imports a root module, each edit of that root module
  makes a slow run.
- A program that takes a line number at compile time outside a function body
  makes a slow run after each edit that adds or removes a line. A program that
  takes the time of the compile makes a slow run each time.
- An update of dmd needs the patch again, and a new look at the places where
  dmd takes a value from a position or a clock, gets the unit tests, searches
  for a name, or uses a declaration that is not complete.
