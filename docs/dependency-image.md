# Dependency image preparation

`snakebite.image.preparation.prepareImage` compiles generated D source into a
position-independent object, links a shared library, and loads it through
druntime. It supports the Linux DMD and LDC builds used by Snakebite.

## Project execution

`prepareProject` prepares an image before `bin/sb` or `bin/bench` constructs a
backend that calls native code. Runs with only CTFE or the native compiler skip
this step. The frontend walks function bodies and collects the dependency
function template instances whose body no backend can compile or execute
(ADR-0009, decision 1): a body with inline assembler, or one that calls an
operation that only the code generator makes and that no wrapper of the
backends takes. A backend executes every other instance, so the image does not
hold it. Generated source takes the addresses of the collected instances,
which retains the original D symbols in the image. There are no forwarding
wrappers or changes to the calling convention. Overloaded templates are
instantiated separately with `__traits(getOverloads)`.

With the fused frontend (`--frontend=fused`), the program is compiled before its
image is prepared, so that a program that is not valid builds no image and runs
no constructor of a dependency. That frontend stops at a function that no
backend can execute, so the image of each program that it compiles holds no such
instance. Its image source depends on the root code only through the kind of
`main`: a C `main` does not start the D runtime.

Root-defined templates stay in the guest. Instances that require private names,
guest-local types, or a captured context cannot be compiled in the image and
keep the normal backend fallback.

An instance of a dependency template can have root types as arguments, which
the image source cannot name, because it cannot import a root module. The image
compiles such an instance over stand-ins when it holds the root type only as a
pointee, a class reference, or an enum value, and when no other template
argument names a root symbol. A root struct, union, or class that is a pointee
or a class reference becomes an aggregate with no fields, declared in the image
source (a class has an empty body). A root enum becomes its base type. The
registry returns the compiled instance under the mangled name of the guest's
instance, so a call reaches native code that moves the same bits. The instance
keeps its guest body when it uses a root struct or union by value. Nothing in
the image describes the layout of a root type.

For dub projects, the same `dub describe` call supplies root sources and the
full dependency description. Snakebite uses the host compiler with `dub build
--deep` to build missing or changed dependencies. The image links each
dependency's artifact in dub's build cache, which dub keys by compiler and
build settings, not the copy dub leaves in the package's target path: any
compiler's build of that package replaces the copy. For the same reason
Snakebite runs every dub command in the process environment as it is. A flag
added through `DFLAGS` for the build alone would move the artifacts to paths
the description does not name. Both host compilers emit position-independent
code by default on the supported platform, which the shared image needs. The
image includes every member of every static archive in the transitive link
dependency chain, including members that no template reference uses. The root
package is not linked into the image.

The link also gets the other arguments of the native link of the project, all of
them and in the order of dub: the files of `sourceFiles`, `lflags`, `libs`, and
the linker arguments in `dflags`. dub itself finds the flags of a library that
pkg-config knows. The linker decides what these arguments mean. The link runs
in the current directory, so a relative path is relative to the project.

Three kinds of argument are left out, because the image is a shared library and
not the executable of the project:

- `-static`, `-pie` and the like say what kind of executable it is;
- `--version-script`, `--dynamic-list`, `--export-dynamic` and the like say
  which symbols the executable shows, and the backends need those of the image;
- some values of `-z` say how the loader maps the executable, and one of them
  stops the load of an image.

A project has an image when it has a D dependency, or when it has a linker
argument that is not one of these and that does more than say where a library
is. An option that Snakebite does not know counts, because it can change what a
symbol means.

The linker takes from a static library only the members that something refers
to, and `--wrap` and `--defsym` give another meaning to a reference. So the image
of a project with such arguments refers to each linked symbol: each symbol that
the program uses and does not define. The linker puts the addresses in a table
of the image, and a backend finds a symbol there first. The walk that collects
the template instances also collects the linked symbols, and the fused frontend
has them from its compile. The first use of another such symbol thus makes
another image. The libraries of the D dependencies are complete in the image, so
a project with no other linker argument does not have this cost, and has no
table.

A symbol that nothing defines is an error where the program uses it (ADR-0009).
When the linker reports such a symbol, the image is linked again without it.

Snakebite records hashes of dependency sources, recipes, build settings, and
archives in the project's hashed state partition under `.snakebite` in the
current working directory. An unchanged dependency set
skips `dub build`. A change to root source contents alone also skips that build.
A missing archive, changed dependency, or changed build setting makes dub check
and build the project again. The first run also makes this check to establish
archives for the host compiler and shared image. Dub build hooks run when dub
builds the project; they do not run on a dependency cache hit.

The CLI changes its working directory to the project before preparation, so
its cache partition is under the project directory. Direct calls to
`prepareProject` use the caller's working directory.

The image remains mapped until the executable exits, including after the
loading thread exits. `Project`, `Program`, and `Resolver` hold descriptions of
that image. The benchmark reports image preparation time separately from
frontend and execution time.

## Direct use

Callers can also prepare an image explicitly:

```d
import snakebite.image.preparation: prepareImage;

auto image = prepareImage(q{
    import core.atomic: MemoryOrder;
    import core.internal.atomic: atomicLoad;
    export __gshared auto retained = &atomicLoad!(MemoryOrder.seq, int);
}, cacheDirectory);

auto program = Program(rootModules);
program.dependencyImage = &image;
scope backend = new Bytecode(program);
// Run the program with the prepared image.
```

The source is the declarations of one image source, with no module
declaration: `prepareImage` gives the image source its module. Guest code
imports and calls `core.internal.atomic.atomicLoad` directly. The retained
pointer causes the compiler to emit its D symbol. The resolver finds
that symbol and the normal FFI path calls it.

Prepare the image before constructing any backend. Each backend searches the
image handle first, then the process symbols. Symbol misses and call plans stay
cached. There is no compile step on symbol lookup.

The image handle search has three steps. The table of the linked symbols goes
first, for an image that has one. Then `dlsym` looks up the mangled name
in the image. If that misses, the lookup asks the image's function registry,
the exported `extern(C)` function `snakebite_dependency_image_symbols_v1`. It
returns the address of the retained function for a mangled name, or `null`.
Each image source defines a part of the registry, a function in its own
module. The image module defines the registry: it asks each part in turn. The
image compiles the image module and all image sources to one object, so the
compiler emits each template instance one time. A build with `--build=module`
has one image source for each compile. The registry is needed because LDC
images use `--linkonce-templates`. A template body then has no name that
`dlsym` can find, but the address that the generated source takes still reaches
the body. DMD images keep `-allinst`.

The registry key is the exact mangle of the frontend function declaration, the
same value that the call plan uses. It is not the `.mangleof` of the template
expression that the generated source writes. For an eponymous template, such as
`f!int`, `.mangleof` can name the template instance and not the function that
`&f!int` returns. Such a name does not match what the backend looks up.
Overloads of one template are selected with `__traits(getOverloads)`, in the
same order as the frontend, so each overload keeps its own key. The registry
does not hold delegate values.

`DependencyImage` is a copyable description. Its scope does not control the
image lifetime. The native loader retains the image with `RTLD_NODELETE`, while
druntime still performs D module initialization and thread cleanup.

## Compiler and runtime

The default compiler is `dmd` for a DMD host and `ldc2` for an LDC host. Callers
can supply its path. Use the same compiler installation as the host. Preparation
does not run the compiler to check its family or version. A compiler of the
wrong family fails when it compiles the image. The image module holds a
`static assert` on the frontend version, so a compiler with a different
frontend version also fails when it compiles the image. A compiler that is a
wrapper script is identified by the path and the content of the wrapper only.
Nothing proves that two installations use the same runtime build.

All Reggae executable configurations link druntime and Phobos shared. The image
does the same. The loader runs D module constructors and registers the image
with druntime. The compiler's shared libraries must be available to the system
loader.

## Cache and errors

Project images are cached in the current working directory under
`.snakebite/<project-path-hash>/images`. For CLI runs, the current working
directory is the project directory. Startup images and DUB dependency
state use the same project partition. The project path hash is the SHA-256
hash of the normalized absolute project path. Project preparation supplies
imported source files as cache inputs.

Every image has two cache levels. A stamp record, keyed on the build flags,
import paths, generated source, frontend version, compiler path, linker
arguments, and the paths of `inputs` and `linkerFiles`, holds file metadata
for the compiler, every input, and the image. If all of them are unchanged,
preparation loads the image directly: it does not run the compiler, read the
compiler executable, or read an input. Only a stamp miss computes the content
key, which adds the compiler executable content and the contents of `inputs`
and `linkerFiles`. Callers must list any extra
source or configuration files used by the generated source. The compiler's
runtime headers and libraries are assumed unchanged within an installation.

Before those levels, project preparation checks the partition's
`images/project.json`. This records the image path, the digest of the image
source, the build settings, and file metadata for the compiler, dependency
inputs, archives, and the image. An imported source file is an input only when
the image source has declarations, because a source with none imports no module
of the program. If the image source is the same and all these are unchanged,
preparation loads the existing image directly. It does not probe the compiler,
or read and hash input contents. File identity, size, modification time, and
change time detect replaced files and same-size edits with restored
modification times.

Each frontend uses this one record. The fused frontend finds the image source
while it compiles. For the dmd frontend a walk of the program finds it, which
costs time, so the record also has the metadata of the files that decided it:
the root files, the imported source files, and the text files that `import(...)`
reads. The linked symbols are part of the image source, so this holds for them
too. While the program has the same files, none of them changed, and the kind
of `main` is the same, the recorded image source is the one of the program and
there is no walk. After a change, the walk finds the image source again, and an
image source that is the same keeps the image. A run with the fused frontend
does not say these files.

The REPL is another executable (`bin/sb-repl`), so it has its own record: a run
of `bin/sb` does not change the next start of the REPL. A start of the REPL
reads its record before an analysis of the project, and does no analysis while
the files are unchanged.

A record that cannot be read is no record, and an image file with no data is no
image: preparation makes them again.

Builds use unique temporary directories and publish completed libraries with an
atomic rename. A failed build does not publish an image. Concurrent builders can
duplicate work but cannot expose a partially linked library.

Compiler errors name the failed phase. Their exception cause retains the command
and compiler output. Loader errors include the library path. The cache directory
must be writable and owned by the caller. Cache eviction is left to the caller.

## Verification

`ut.ffi.symbol` runs in the DMD unit runner. It covers direct native calls and
calls through the interpreter and bytecode backends, cache reuse, source and
input changes, compiler and linker failure, compiler family failure, and D
module construction. The atomic tests call
druntime's real `atomicLoad!int` and `atomicFetchAdd!int`. They also check
automatic project preparation, image lifetime, and cache reuse. CTFE cannot
execute loaded native code. The dub fixture checks the full backend matrix,
transitive archive members, paths with spaces, missing archives, changed
dependency sources, and reuse after a root source edit.
The LDC acceptance runner checks the parts that depend on the host compiler:
the `extern(D)` parameter order and the hidden return pointer of a method,
the spelling of version and debug flags for the image compiler, that an
image accepts a dependency with an unused template member that fails under
`-preview=dip1000`, that an image with an undefined symbol fails to build, and
that an image build with a DMD compiler fails. Other LDC acceptance tests also
use these host choices, for example the `extern(D)` variadic arguments.
