---
status: accepted
---

# A second frontend is fused with the bytecode compiler

The goal of snakebite is a short time from an edit to the result of the unit
tests. The frontend of dmd is a large part of that time. It makes a tree of
the program, changes the tree in several passes, and keeps all of it. The
bytecode compiler then walks the tree. For a small program most of that work
is for declarations that the program does not use.

Issue #1203 is the specification of a frontend with a different structure. The
owner gave the rule for it: "same observable behaviour". On the point that it
cannot use the bytecode compiler that exists, the owner said: "that's the
whole point. There is no \"walk\", which is also the whole point."

Terms. A frontend is **fused** when it writes the bytecode of a function while
it reads the function, with no tree between the two. **Observable behaviour**
is what a user of dmd sees: whether a program compiles, the errors, and what
the program does when it runs.

## Decision

1. There is a second frontend, the fused frontend. An option of `bin/sb`
   selects it. The dmd frontend stays the default.
2. The observable behaviour of dmd is the rule. Where the D specification and
   dmd differ, the fused frontend does what dmd does.
3. The fused frontend stops at compile time at a construct that it does not
   implement, with a message that names the construct. It does not continue
   with the dmd frontend. The program does not start.
4. An error is reported only by the dmd frontend. When the fused frontend
   finds that a program is not valid D, the dmd frontend compiles the same
   program and prints its errors. If dmd accepts that program, this is a
   defect of the fused frontend, and it is reported as an internal failure.
5. When the fused frontend cannot be sure that dmd accepts or refuses a
   program, item 3 applies: it says that the construct is not implemented. It
   does not guess.
6. The fused frontend uses no code of dmd. It shares with the dmd path all
   that does not depend on a frontend: how instructions are written, the
   layout of a frame, how an operator on integers runs, and the bytecode
   virtual machine.
7. A construct that the fused frontend implements stays implemented.

## Considered options

- Make the dmd frontend faster. Its tree and its passes are its structure, so
  the cost that this decision removes stays.
- Go to the dmd frontend for a construct that is not implemented. The program
  runs, but no one sees that the fused frontend did not do the work, and a
  measurement of its time has no meaning.
- Print errors from the fused frontend. It needs a second copy of each message
  of dmd, and each difference is a defect. The time to report an error is not
  the time that this decision makes shorter.

## Consequences

- Until the fused frontend is complete, most programs do not run with it. This
  is the reason that it is an option.
- An invalid program costs the time of both frontends.
- The rules of D are now in two places: in dmd, and in the fused frontend.
  Each new version of dmd needs a comparison of the two on the same programs.
- The time gain is not known before the fused frontend compiles a real
  project. The owner set an aim of 10 times faster and said that it is
  possible that this cannot be reached: "Nobody knows." The time is measured
  at each step.
