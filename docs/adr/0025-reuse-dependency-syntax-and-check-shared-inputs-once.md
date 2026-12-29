---
status: proposed
---

# Reuse dependency syntax and check shared inputs once

An edit to a program usually leaves its dependencies unchanged. Each
fresh compile still reads some of their declarations and works out what
their templates mean. The goal is to shorten the time from the edit to
the unit test result. Reuse must preserve the observable behaviour of a
fresh compile under ADR 0022.

In #1313, supplying known answers to ten questions about ranges reduced
frontend time from 11.1 ms to 7.8 ms. Other uses of the same templates
still required some of the work. This experiment measured the effect of
having the answers available. It did not measure the cost of proving
that they were still correct.

## Decision

A **frontend image** is an immutable record of work that a frontend can
reuse across compilations. The same rules apply to Phobos, druntime and
DUB dependencies. A fresh process and an incremental compiler daemon
can share an image. Each request sees the sources for its own revision.

1. Reuse a module's declaration index independently of its parsed
   declarations and bodies. Each needs the same source and conditions
   that affected its parse. A compile sees a declaration or body only
   when it would have read it from source. Prior use gives it no earlier
   visibility.
2. Treat the meaning of that syntax as a separate question. An unchanged
   template with the same arguments can give a different answer when a
   name that was absent becomes visible.
3. Group answers that depend on the same stable inputs. Check those
   inputs once per request, when the first answer is needed. Each use
   still has to match the question and any conditions that can change
   as analysis proceeds. Checking an answer must not make a declaration
   visible or cause an import before its time.
4. Reuse an answer only if the current compile would get that answer and
   skipping the work preserves all required checks and observable effects.
   This includes work that the answer depends on indirectly. If the
   evidence is incomplete, the frontend does the work as usual. A saved
   value must preserve its type and any identity or shared storage that
   the program can observe.
5. The saved check (ADR 0023) still applies. It establishes the validity
   of imported modules under its own conditions. Each template answer
   needs its own evidence. A saved answer cannot stand in for executable
   code.
6. Keep compiled template instances with the existing saved bytecode
   (ADRs 0017, 0020 and 0021). The declaring module owns the instance.
   Reuse must preserve body checks, binding, shared data and the checks
   for execution at compile time. A frontend image must not introduce a
   second copy of the code or a second set of linking rules.

## Alternatives

- Save only syntax. This avoids repeated parsing but leaves the repeated
  analysis that accounted for much of the cost in #1313.
- Accept all results of an unchanged package. An import can resolve to
  a different module, and the importing program can affect a result.
- Check every dependency again for every instance. Many instances ask
  the same questions about the same sources. Repeating those checks can
  consume the time that reuse was meant to save.

## Consequences

An edit can change the order of analysis. An answer can then become
invalid while its syntax and arguments stay the same.

The first compile can cost more. Judge reuse by the time to the test
result after an edit, including the cost of checking and reading the
image and any work that other callers still require.
