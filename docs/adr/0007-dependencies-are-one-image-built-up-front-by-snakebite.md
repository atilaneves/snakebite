---
status: accepted
---

# Dependencies are one image, built up front by snakebite

The resolver calls `dlsym` on the running process (see ADR-0008 for the
order that search now follows). A dub dependency ships as a static
archive (`.a`); nothing loads that into the process, so `dlsym` cannot
reach it at all, loaded shared object or not. A dub project's
dependencies, for example unit-threaded's nine archives for
`examples/rt`, are unreachable today. Issue #36 proposed relinking
dub's archives into one shared object, loaded on first dependency
symbol request. Umbrella #100 decision 4 requires guest native code to
come from the same compiler family as the host. dmd and LDC order
`extern(D)` parameters differently. They also order `this` and the
hidden return pointer differently. The classifier in
`source/snakebite/ffi/argumentplan.d` switches on the host compiler. `bin/ut`
is built with dmd, `bin/sb` is built with LDC, and a user's dub
defaults to dmd.

snakebite builds one shared object, the dependency image, from a
project's dub dependency archives and other inputs to its native link.
It builds this image itself, before any guest code runs, the same way
`dub test` builds dependencies up front. This matches Umbrella #100
decision 4. The image always comes from the same compiler family as the
host, regardless of the user's dub compiler setting. The user never sees
the image.

snakebite caches the image. It rebuilds the image when its inputs change.
These include the compiler, build settings, the dependency set from dub
and the files the linker reads. A second run with the same inputs does
not build the image again. snakebite never
builds the image lazily, on first dependency symbol request. With the
`--build` option, build statements build the image and ninja's rule
decides when (ADR-0021 item 14).

Whether a program is valid comes before its image: the constructors of a
dependency run when the image loads, and a compiler runs nothing of a program
that is not valid. With the dmd frontend, the analysis of the program finds
each error before the image. With the fused frontend, the compile does, so the
program is compiled first and gets its image then.

A project has one image, which each frontend uses. The dependencies,
the arguments of the native link, the instances that no backend can
execute and the kind of entry point decide it. When the native link
can decide which definition a reference uses, the image gives the linker
the references from the program. This lets the linker select archive
members and apply options that change symbol resolution. The image
is a shared library and must allow the dynamic loader to open it.

When the image needs a root function, the native link can use a callable
entry for the root definition. The function body still runs in the
backend. That run loads its own instance of the image. Its native
addresses stay bound to that runner while a library can use them, also
when another run starts. The entries and linked addresses are ready
before the image's initializers run.

It takes time to find these references and instances in an analysed
program, so the record of the image also says which files decided them.
While these files are the same, the recorded references and instances
are the ones of the program. This saves the time to find them. The
image's validity also depends on its link and build inputs.

The image links against the same shared druntime as the host
(ADR-0008). Image build time gets its own row in the bench table. It
is neither frontend time nor run time.

## Considered options

**`dlopen` an arbitrary library the user supplies.** Rejected. A D
library built with its own static druntime brings a second GC and a
second set of `TypeInfo`. Two of each break identity checks across
the barrier.

**Require the user's dub compiler to match the host compiler.**
Rejected. A compiled test binary runs without the user configuring
anything. snakebite must do the same.

**Compile the project's own modules into the image.** Rejected. This
reintroduces the compile step snakebite exists to remove.

## Consequences

Each compiler family needs its own dependency build on disk.
`snakebite.project.dub` must ask `dub describe` for `linker-files`.
Module constructors of dependencies must run in one order with those of the
program's own modules, as in the native binary that `dub test` builds, where
the dependencies are linked statically. They do not yet: they run when the
image loads, before each constructor of the program (#1282). For a program with
a C `main` they run when the program starts the D runtime, and not when the
image loads. A program that never starts it runs none of them, as its native
binary does.

## Supersedes

The "built lazily on first dependency symbol request" plan in #36.
