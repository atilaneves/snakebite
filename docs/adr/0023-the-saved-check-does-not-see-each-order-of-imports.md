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
   input than the positions of point 4, so with the same text it reads the same
   bodies and gives the same result. No rule about the text says which bodies
   count: dmd itself says it.
   A block that is not surely a function body, such as one in the value of a
   variable, counts as a declaration.
2. After the first part, dmd is done with each module that it loaded. A body
   can then change the result for an imported module only if it makes dmd load
   a module. If such a module belongs to a group of modules that import each
   other, the body that made dmd load it is in the hash too, with its position.
3. The record holds the names of the files that dmd read. If the fused
   frontend finds in its own work that the program imports a module that is not
   one of them, dmd checks the program again before the fused frontend goes on.
   This is so for each import that the fused frontend comes to: one in a
   template instance, in the taken branch of a `static if` or a `version`, in
   the text of a string mixin, or in a function body that nothing uses.
4. The position of the text decides when the analysis takes a value from it: a
   line number, the location of a symbol, or a name that dmd makes from a line
   or a counter. A search in the text for what does this cannot be complete,
   because an imported module can take the position of a declaration of the
   program, also from a string that it makes. So dmd itself says it. A patch of
   the dmd source reports each time that a position becomes a value.
   This is complete for three reasons:
   - dmd holds a position as a number that only one module of dmd can read. In
     that module, each way from the number to a file name, a line or a column
     reports. The exceptions are few and each one names its reason: the text of
     an error message, debug information, the choice of the declaration that a
     documentation comment is for, and the making of the names below.
   - A name that has a line, a column or a counter in it can decide only when
     the program gets it as text, or when the program has the same name. Both
     report.
   - Something in a string mixin has the position of the mixin in the file.
   The first part of the analysis is a computation. Until it takes a position,
   it does the same with the same text at other positions, so it comes to the
   same first position, or to none.
   When nothing reported a position, the text can move and the record holds.
   When the position was in a function body, the record has that body with its
   position. When it was in another place, the record has the position of all
   that is not in a function body. When it was a name with a counter, the
   record has the full text, because the counter counts in all files.
   A frontend with no patch reports nothing, so its record always has the full
   text.
5. A program for which dmd prints something at compile time, such as the text
   of a `pragma(msg)`, has no record. dmd runs each time and prints it. An edit
   of a function body can add such a message while the record holds. The fused
   frontend then finds the message in its own work, and dmd analyses the
   program one time to print it.
6. The record does not hold the instances of the templates of imported modules,
   and a new instance does not end it. An instance is in full the work of the
   fused frontend: when it makes one, it analyses each declaration and each
   function body in it, used or not, as dmd does. It rejects the program for an
   error in one, and it stops at a thing that it does not have yet. It never
   passes over a part of an instance.
7. When it is not known if the record would say all that decided the check,
   there is no record. An error message of dmd about a file or an import that
   has no known meaning is such a case.
8. The record has a checksum of all of it. When the checksum is wrong, there is
   no record.

## The accepted difference from dmd

The owner accepted one difference on 2026-12-24: the order of the imports that
dmd reaches through function bodies and template instances. There is no other
known one.

What remains of it after points 1 and 2 is this case. At the check, one
function body makes dmd load a group of modules that import each other. Then an
edit of a body that dmd analyses earlier makes that body load the same group,
and from another module of it. For example, the last function of a program uses
an instance that imports the first module of a pair. The edit makes the first
function use an instance that imports the second module of the pair, and the
pair is not valid from that side. The record still holds, so the fused frontend
does not reject the program, and dmd does.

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
- The position of each declaration, for each program. Rejected: an edit that
  adds a line to a unit test then makes a slow run.
- A search in the text of the root modules for what can take a position, such
  as a line number, a mixin or a function literal. Rejected: it is not
  complete, because an imported module can take the position of a symbol of the
  program. It also makes slow runs with no reason, because most mixins and
  function literals do not give their position to a value.
- The set of instances of imported templates that dmd made at the check, with a
  new check for each new instance. Rejected: the fused frontend analyses the
  new instance itself, so dmd would do the same work a second time.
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
  that body, its imports change, or it moves something and the record has the
  positions.
- A program that takes a position at compile time outside a function body, such
  as an `enum` with the value of a call that has its line as a default
  argument, makes a slow run after each edit that adds or removes a line. A
  call in a function body that runs only at run time does not do this.
- An update of dmd must apply the patch again. The list of exceptions in the
  patch must then be compared with the new source.
- A new build of `sb` makes a new record (ADR-0020), which removes a wrong
  result of this kind. A change of a flag or of an imported file does too.
