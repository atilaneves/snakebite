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

1. The record holds a hash of the text of the root modules outside the function
   bodies, and of the import declarations in the function bodies. A change of
   this text makes dmd check the program again.
2. A function body can decide what is at module level: dmd can run a function
   to know the text of a mixin, the condition of a `static if` or the range of
   a `static foreach`. If a root module has one of these at module level, the
   hash is of the full text of all root modules.
3. The record does not hold the order of the imports that dmd reaches through
   function bodies and template instances. This is a known difference from
   dmd, which the owner accepted on 2026-12-24. For example, a root module
   calls a template function with another argument, and the new instance
   imports the other module of a pair. The record then holds, and the program
   is not rejected if the new order makes an imported module invalid.
4. The record names the modules that the check saw. It says nothing about
   another module, so a program that reaches one needs a new check.
5. When it is not known if the record would say all that decided the check,
   there is no record.

## Considered options

- A hash of only the import declarations of the root modules. Rejected: a
  declaration that is no import can decide the order too. A variable with a
  type of an imported module makes dmd analyse that type first.
- The first module of each group of modules that import each other, in the
  record. Rejected: the fused frontend then has to compute the order in which
  dmd analyses modules, for a program that it does not analyse in that order.
- The full text of the root modules for each program. Rejected: each edit of a
  function body then makes a slow run.
- dmd on each run. Rejected: the time of dmd is the time that the fused
  frontend must remove.

## Consequences

- The accepted difference needs modules that import each other and whose
  declarations test each other. It is not known if a real library has such
  modules.
- A change of a declaration in a root module makes one slow run, also when the
  program stays valid. A change of a function body does not, unless point 2
  applies.
- A new build of `sb` makes a new record (ADR-0020), which removes a wrong
  result of this kind. A change of a flag or of an imported file does too.
