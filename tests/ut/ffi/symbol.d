module ut.ffi.symbol;


import ut;
import snakebite.ffi: Resolver;
import snakebite.image.preparation: ImageSource, ProjectImageCache,
    SourceFiles, defaultCompiler, generatorKey;
import snakebite.image.dependency: DependencyImage, loadImage, TestHooks;
import core.thread: Thread;
import snakebite.backends: backendIdentity;
import snakebite.driver.execution: prepareProject, executeBackend;
import snakebite.project.dependencies: prepareDependencies;
import snakebite.image.preparation: Optimise;
import snakebite.program: Program;
import snakebite.frontend.compiler: parseSnippet;
import snakebite.frontend.dmd.functions: findFunction;
import snakebite.project.imagesource: imageInputs, imageNeeds;
import ut.backends;
import std.file: setTimes, timeLastModified, write;
import std.path: buildPath;


// A shared object that the build of `bin/ut` made (tests/fixtures/native):
// no test here starts a compiler. The tests of what a built image holds are
// in tests/run_cli.py, which runs the real `bin/sb`.
private enum emptyImageSource = imageSourceOf("enum empty = 0;\n");

private string imageDeclarations(Program program) {
    import std.typecons: No;

    return imageNeeds(program, No.withLinkedSymbols).declarations;
}

private ImageSource imageSourceOf(in string declarations) {
    const defersStartup = false;
    return ImageSource("image", defersStartup, declarations);
}

// Prepares the image of `source`, which `files` decided. Gives whether the
// project needs an image.
private bool prepareKnown(
    in ProjectImageCache cache,
    ref DependencyImage image,
    ImageSource source,
    in SourceFiles files,
    scope ProjectImageCache.Prepared delegate() coldPreparation,
) {
    return cache.prepare(
        image, files, source.defersStartup, () => source, coldPreparation);
}

private string symbolsLibrary() {
    return nativeFixture("symbols.so");
}

@("image.symbolSurvivesImageScope")
unittest {
    alias Answer = extern(C) int function();
    Answer answer;
    {
        auto image = loadImage(symbolsLibrary);
        answer = cast(Answer) image.resolve("retainedAnswer");
    }
    answer.should.not == null;
    answer().should == 381;
}

@("image.symbolSurvivesLoadingThread")
unittest {
    alias Answer = extern(C) int function();
    Answer answer;
    const library = symbolsLibrary;
    auto thread = new Thread({
        auto image = loadImage(library);
        answer = cast(Answer) image.resolve("threadRetainedAnswer");
    });
    thread.start;
    thread.join;
    answer.should.not == null;
    answer().should == 381;
}


@("resolved.once")
unittest {
    import snakebite.ffi.callplanstore: CallPlanStore;

    auto store = CallPlanStore(null);

    foreach (_; 0 .. 100)
        store.addressIfPresent(store.names.named("abs")).should.not == null;

    store.resolver.lookups.should == 1;
}


@("missing.resolved.once")
unittest {
    import snakebite.ffi.callplanstore: CallPlanStore;

    auto store = CallPlanStore(null);

    foreach (_; 0 .. 100)
        store.addressIfPresent(store.names.named(
            "snakebite_symbol_that_does_not_exist",
        )).should == null;

    store.resolver.lookups.should == 1;
}


// `bin/ut` (`--export-dynamic`) exports this under the same linker name a
// separately loaded shared object below also defines. A guest-declared
// symbol must resolve to the loaded shared object's copy, not to this one:
// snakebite itself can hold a native instantiation of a template a guest
// program also calls (`dirEntries` in `snakebite.project.loading`, see
// docs/adr/0008), built with the host compiler's own closure layout, and a
// guest backend reading that layout back would see garbage.
export extern(C) int snakebite_symbol_dual_definition_test() { return 999; }

@("symbolAddress.loadedSharedObjectAnswersBeforeExecutable")
unittest {
    import core.sys.posix.dlfcn: dlclose, dlopen, RTLD_GLOBAL, RTLD_NOW;
    import std.string: toStringz;

    enum name = "snakebite_symbol_dual_definition_test";
    auto image = loadImage(symbolsLibrary);

    // `RTLD_GLOBAL` is what puts a shared object's symbols into the
    // process-wide scope the fix searches (`RTLD_NEXT` in `symbolAddress`);
    // `loadImage` keeps the image `RTLD_LOCAL` so it never
    // answers a lookup this way, only through the `DependencyImage` it
    // returns (a separate, already-tested tier). This second `dlopen` on
    // the same path does not load a second copy: it promotes the same
    // already-loaded object into the global scope.
    auto handle = dlopen(image.path.toStringz, RTLD_NOW | RTLD_GLOBAL);
    handle.should.not == null;
    scope(exit) dlclose(handle);

    Resolver resolver;
    alias Answer = extern(C) int function();
    const answer = cast(Answer) resolver.resolve(name);
    answer.should.not == null;
    answer().should == 511;
}

// Nothing but `bin/ut` itself defines this symbol: the executable is still
// the answer when no dependency image and no other loaded shared object
// has it, the same as any native fixture `bin/ut`/`bin/at` build straight
// into the test binary.
export extern(C) int snakebite_symbol_executable_only_test() { return 733; }

// `export` does not designate a native fixture. This includes data and TLS,
// whose addresses must obey the same host boundary as function addresses.
export extern(C) int snakebite_symbol_unlisted_function() { return 811; }
export __gshared int snakebite_symbol_unlisted_data = 812;
export int snakebite_symbol_unlisted_tls = 813;

@("symbolAddress.unlistedHostDefinitionsArePrivate")
unittest {
    Resolver resolver;
    resolver.resolve(snakebite_symbol_unlisted_function.mangleof)
        .should == null;
    resolver.resolve(snakebite_symbol_unlisted_data.mangleof).should == null;
    resolver.resolveThreadLocal(snakebite_symbol_unlisted_tls.mangleof)
        .should == null;
}

@("symbolAddress.fallsBackToExecutableWhenNothingElseHasIt")
unittest {
    Resolver resolver;
    alias Answer = extern(C) int function();
    const answer = cast(Answer)
        resolver.resolve("snakebite_symbol_executable_only_test");
    answer.should.not == null;
    answer().should == 733;
}

// The image source must import the module that names a template argument
// (`Thread`), or the instantiation `atomicLoad!(MemoryOrder.seq,
// shared(Thread))`, whose body has inline assembler, cannot be spelled in the
// image. Nothing here needs the built image: only the text that is made for
// it.
@("image.templateArgumentImports")
unittest {
    // Program requires a mutable AST.
    auto module_ = parseSnippet(q{
        import core.atomic: atomicLoad;
        import core.thread.osthread: Thread;
        shared Thread thread;
        Thread current() { return cast(Thread) atomicLoad(thread); }
    });
    const source = imageDeclarations(Program([module_]));
    "import core.thread.osthread;".should.be in source;
}


// A source file that the program imports but does not own is an input of the
// built image, so that changing it invalidates the cache.
@("image.inputsNameImportedFiles")
unittest {
    // Program requires a mutable AST.
    auto module_ = parseSnippet(q{
        import core.thread.osthread: Thread;
        Thread allocate() { return null; }
    });
    import std.algorithm: any, endsWith;

    imageInputs(Program([module_]))
        .any!(path => path.endsWith("osthread.d")).should == true;
}


// `store`'s first instantiation nests a root-owned type (`Thing`) two
// levels deep: inside `Bucket`'s own template arguments, inside a delegate
// parameter type. A walk that only follows pointer, array, and
// delegate-return-type links (dmd's `nextOf` chain) never reaches `Thing`,
// so it wrongly treats the instantiation as fully resolvable from the
// dependency module alone and emits it with `Thing` unqualified - a
// spelling that cannot resolve, and that the dmd 2.113.0 frontend segfaults
// on while trying to report as such. The instantiation must instead be
// excluded and left to the normal guest fallback. `store`'s second
// instantiation is the positive control: every type it nests (`string`,
// `int`, `Bucket` itself) is either built in or dependency-owned, so it
// must still resolve and be emitted with its correctly qualified spelling.
// An over-broad fix that excludes every nested-template-argument
// instantiation, not just root-owned ones, would pass the first assertion
// but fail the second.
@("image.nestedTemplateArgumentRootType")
unittest {
    const sandbox = Sandbox();
    enum moduleName = "image_nested_root_type";
    sandbox.writeFile("deps/" ~ moduleName ~ ".d",
        "module " ~ moduleName ~ ";\n" ~ q{
            struct Bucket(K, V) { K key; V value; }
            void store(T)(T value) { asm { nop; } }
        });
    sandbox.writeFile("app/root_" ~ moduleName ~ ".d",
        "module root_" ~ moduleName ~ ";\nimport " ~ moduleName ~ ";\n" ~ q{
        class Thing {}
        void trigger() {
            Bucket!(string, void delegate(Thing)) bucket;
            store(bucket);
            Bucket!(string, void delegate(int)) other;
            store(other);
        }
    });
    const imports = [sandbox.inSandboxPath("deps")];
    // Nothing here needs the built image: only the source that is made for it.
    auto project = prepareProject(sandbox.inSandboxPath("app"), imports, null, false, optimise: Optimise.no).project;
    const source = imageDeclarations(project.program);
    "Thing".should.not.be in source;
    (moduleName ~ ".store!(" ~ moduleName ~ ".Bucket!(string, void delegate(int)))")
        .should.be in source;
}


// `apply!(plain)`'s only template argument is an alias to `plain`, a
// module-level dependency function - a normal dependency, not a local one.
// A walk that treats the aliased symbol itself as "function-local" merely
// because it is a `FuncDeclaration` (rather than checking its *ancestors*
// for an enclosing function, see `imagesource.d`'s
// `hasFunctionLocalType`) wrongly drops this instantiation from the image.
@("image.aliasArgumentDependencyFunction")
unittest {
    const sandbox = Sandbox();
    enum moduleName = "image_alias_argument";
    sandbox.writeFile("deps/" ~ moduleName ~ ".d",
        "module " ~ moduleName ~ ";\n" ~ q{
            void apply(alias f)() { asm { nop; } f(); }
            void plain() {}
        });
    sandbox.writeFile("app/root_" ~ moduleName ~ ".d",
        "module root_" ~ moduleName ~ ";\nimport " ~ moduleName ~ ";\n" ~ q{
        void trigger() {
            apply!(plain)();
        }
    });
    const imports = [sandbox.inSandboxPath("deps")];
    // `plain` is not itself part of a linkable dependency library in this
    // sandbox, so building the real dependency image would fail to link;
    // this test only checks what `imageDeclarations` generates, not that it links.
    auto project = prepareProject(sandbox.inSandboxPath("app"), imports, null, false, optimise: Optimise.no).project;
    const source = imageDeclarations(project.program);
    "apply!".should.be in source;
}


// `apply!(pick!Thing)`'s alias argument names `pick!Thing`, a dependency
// template function instance whose own template argument (`Thing`) is
// root-owned. `pick!Thing.getModule` resolves to the dependency module (dmd
// homes an instantiated symbol on its template declaration's module), so
// checking only the aliased symbol's own module misses the root-owned type
// nested inside *its* template arguments - the same class of hole that
// `image.nestedTemplateArgumentRootType` covers for a type argument, but
// reached here through an alias argument instead (see `imagesource.d`'s
// `eachFoundSymbol`, used from both `eachTemplateArgumentSymbol`'s
// `toDsymbol` path and `eachTemplateArgument`'s `isDsymbol` path). The
// instantiation must not leak an unresolvable, unqualified `Thing` spelling
// into the image.
@("image.aliasArgumentNestedRootType")
unittest {
    const sandbox = Sandbox();
    enum moduleName = "image_alias_nested_root";
    // `apply`'s body never calls `f`: the aliased `pick!Thing` instance is
    // therefore never itself visited (and so never itself directly marked
    // as needing root through the ordinary call-graph propagation). Only
    // the alias-argument walk over `apply!(pick!Thing)`'s own tiargs can
    // discover that `Thing` is root-owned.
    sandbox.writeFile("deps/" ~ moduleName ~ ".d",
        "module " ~ moduleName ~ ";\n" ~ q{
            void apply(alias f)() { asm { nop; } }
            void pick(T)() {}
        });
    sandbox.writeFile("app/root_" ~ moduleName ~ ".d",
        "module root_" ~ moduleName ~ ";\nimport " ~ moduleName ~ ";\n" ~ q{
        class Thing {}
        void trigger() {
            apply!(pick!Thing)();
        }
    });
    const imports = [sandbox.inSandboxPath("deps")];
    auto project = prepareProject(sandbox.inSandboxPath("app"), imports, null, false, optimise: Optimise.no).project;
    const source = imageDeclarations(project.program);
    "apply!".should.not.be in source;
}


// `image.aliasArgumentNestedRootType` uses a single-member eponymous
// template (`pick(T)()`), so dmd collapses `pick!Thing` in `apply`'s tiargs
// down to the member `pick!Thing.pick` before it ever reaches
// `eachFoundSymbol` - the enclosing `TemplateInstance` is already
// `symbol.parent`, so climbing ancestors starting there finds it. A
// multi-member dependency template is not collapsed: the alias argument
// *is* the `TemplateInstance` itself, whose `.parent` is the module, so a
// climb starting at `symbol.parent` never reaches its tiargs and the
// root-owned `Thing` nested inside leaks through unresolved. The climb in
// `eachFoundSymbol` must therefore start at `symbol` itself, not
// `symbol.parent`. `apply!(pick!int)()` is the positive control: every type
// it nests is dependency-owned or built in, so it must still resolve.
@("image.aliasArgumentTemplateInstanceRootType")
unittest {
    const sandbox = Sandbox();
    enum moduleName = "image_alias_instance_root";
    sandbox.writeFile("deps/" ~ moduleName ~ ".d",
        "module " ~ moduleName ~ ";\n" ~ q{
            void apply(alias f)() { asm { nop; } }
            template pick(T) {
                void one() {}
                void two() {}
            }
        });
    sandbox.writeFile("app/root_" ~ moduleName ~ ".d",
        "module root_" ~ moduleName ~ ";\nimport " ~ moduleName ~ ";\n" ~ q{
        class Thing {}
        void trigger() {
            apply!(pick!Thing)();
            apply!(pick!int)();
        }
    });
    const imports = [sandbox.inSandboxPath("deps")];
    auto project = prepareProject(sandbox.inSandboxPath("app"), imports, null, false, optimise: Optimise.no).project;
    const source = imageDeclarations(project.program);
    // The registry holds the guest mangle of `pick!Thing`'s members, so the
    // name `Thing` appears. The alias argument must not.
    "apply!(__T4pickTC".should.not.be in source;
    "apply!".should.be in source;
}


// The image source of a program with one root module.
private string snippetImageSource(in string code) {
    // Program requires a mutable AST.
    return imageDeclarations(Program([parseSnippet(code)]));
}


// `atomicLoad` has inline assembler, so only its native instance runs. The
// image compiles it over a stand-in for the root type `Pair`, which the image
// cannot name, and still registers it under the guest's name, which holds
// `Pair`.
@("image.opaqueInstance.pointee")
unittest {
    const source = snippetImageSource(q{
        import core.atomic: atomicLoad;
        struct Pair { int first, second; }
        shared Pair pair;
        int answer() { shared(Pair*) pointer = &pair; return atomicLoad(pointer).first; }
    });
    "struct SnakebiteOpaque0;".should.be in source;
    "atomicLoad!(MemoryOrder.seq, shared(SnakebiteOpaque0)*)".should.be in source;
    "4Pair".should.be in source;
    "shared(Pair".should.not.be in source;
}


@("image.opaqueInstance.classReference")
unittest {
    const source = snippetImageSource(q{
        import core.atomic: atomicLoad;
        class Node { int value; }
        int answer() { shared Node node; return atomicLoad(node).value; }
    });
    // A class stand-in has a member list: it has a size.
    "class SnakebiteOpaque0 {}".should.be in source;
}


@("image.opaqueInstance.interfaceReference")
unittest {
    const source = snippetImageSource(q{
        import core.atomic: atomicLoad;
        interface Face {}
        int answer() { shared Face face; return atomicLoad(face) is null; }
    });
    "interface SnakebiteOpaque0;".should.be in source;
}


@("image.opaqueInstance.enumValue")
unittest {
    const source = snippetImageSource(q{
        import core.atomic: atomicLoad, atomicStore;
        enum Color : ubyte { red, green }
        int answer() { shared Color color; atomicStore(color, Color.green); return atomicLoad(color); }
    });
    "atomicLoad!(MemoryOrder.seq, ubyte)".should.be in source;
    "SnakebiteOpaque".should.not.be in source;
}


@("image.opaqueInstance.oneStandInPerRootType")
unittest {
    const source = snippetImageSource(q{
        import core.atomic: atomicLoad, atomicStore;
        struct Pair { int first, second; }
        shared Pair pair;
        shared(Pair*) pointer;
        void answer() {
            atomicLoad(pointer);
            atomicStore(pointer, &pair);
        }
    });
    "atomicExchange!(MemoryOrder.seq, false, shared(SnakebiteOpaque0)*)".should.be in source;
    "atomicLoad!(MemoryOrder.seq, shared(SnakebiteOpaque0)*)".should.be in source;
    "SnakebiteOpaque1".should.not.be in source;
}


// A backend executes an instance of a dependency template that root code
// instantiates (docs/adr/0009), so the image does not hold one whose body a
// backend can execute.
@("image.executableInstanceIsNotInTheImage")
unittest {
    const source = snippetImageSource(q{
        import std.algorithm.comparison: max;
        int answer() { return max(3, 4); }
    });
    "max!".should.not.be in source;
}


// `atomicOp` has an ordinary body that calls `atomicFetchAdd`, whose body has
// inline assembler: a backend executes the first, and only the image runs
// the second.
@("image.onlyTheInstanceWithInlineAsmIsInTheImage")
unittest {
    const source = snippetImageSource(q{
        import core.atomic: atomicOp;
        shared int counter;
        int answer() { return atomicOp!"+="(counter, 5); }
    });
    "core.internal.atomic.atomicFetchAdd!(MemoryOrder.seq, true, int)".should.be in source;
    "atomicOp!".should.not.be in source;
}


// The image source of a root module that calls `first(0)`, an instance of a
// template of a dependency module whose body is `body_`.
private string nestedInstanceImageSource(in string moduleName, in string body_) {
    const sandbox = Sandbox();
    sandbox.writeFile("deps/" ~ moduleName ~ ".d",
        "module " ~ moduleName ~ ";\nint first(T)(T value) {\n" ~ body_ ~ "\n}\n");
    sandbox.writeFile("app/root_" ~ moduleName ~ ".d",
        "module root_" ~ moduleName ~ ";\nimport " ~ moduleName ~ ";\n"
        ~ "int trigger() { return first(0); }\n");
    auto project = prepareProject(
        sandbox.inSandboxPath("app"), [sandbox.inSandboxPath("deps")], null,
        false, optimise: Optimise.no).project;
    return imageDeclarations(project.program);
}


// A nested function and a function literal exist only as part of the body
// that holds them, so the instance that holds one with inline assembler is
// native: no copy of the nested function exists to call.
@("image.inlineAsmInNestedFunction")
unittest {
    const source = nestedInstanceImageSource("image_asm_nested", q{
        int inner() { asm { nop; } return 42; }
        return inner() + cast(int) value;
    });
    "image_asm_nested.first!int".should.be in source;
}


@("image.inlineAsmInStaticNestedFunction")
unittest {
    const source = nestedInstanceImageSource("image_asm_static_nested", q{
        static int inner() { asm { nop; } return 42; }
        return inner() + cast(int) value;
    });
    "image_asm_static_nested.first!int".should.be in source;
}


@("image.inlineAsmInFunctionLiteral")
unittest {
    const source = nestedInstanceImageSource("image_asm_literal", q{
        auto inner = () { asm { nop; } return 42; };
        return inner() + cast(int) value;
    });
    "image_asm_literal.first!int".should.be in source;
}


// A local alias of the enclosing function must not send the walk of the body
// round in a circle.
@("image.localAliasOfTheEnclosingFunction")
unittest {
    const source = nestedInstanceImageSource("image_alias_self", q{
        alias self = first!T;
        return cast(int) value;
    });
    "image_alias_self.first!int".should.not.be in source;
}


// An instance without inline assembler keeps its guest body: the template
// decides from the enum at compile time, which a stand-in would change.
@("image.rootTypedInstanceStaysInGuest")
unittest {
    const source = snippetImageSource(q{
        import std.conv: text;
        enum Color : ubyte { red, green }
        int answer() { return cast(int) text(Color.green).length; }
    });
    "Color".should.not.be in source;
}


// A delegate type is callable as `T()` for the frontend. The image must
// not call the lambda that SetFunctionAttributes uses to define a type.
@("image.templateYieldingTypeSource")
unittest {
    const source = snippetImageSource(q{
        import std.traits: SetFunctionAttributes;
        int answer() {
            return SetFunctionAttributes!(int delegate(), `D`, 0).sizeof
                == (int delegate()).sizeof;
        }
    });
    "SetFunctionAttributes".should.not.be in source;
}


static foreach (backend; Matrix!()) {
    @("image.hashWithCtfeHelper." ~ backend.stringof)
    unittest {
        enum code = q{
            import core.internal.hash: hashOf;
            struct Value { int number; }
            int answer() {
                auto value = Value(17);
                return hashOf(value) == hashOf(Value(17)) ? 17 : 0;
            }
        };
        static if (is(backend == Native)) {
            mixin(code);
            answer.should == 17;
        } else {
            auto module_ = parseSnippet(code);
            auto program = Program([module_]);
            imageDeclarations(program);
            auto instance = ownedBackend!backend(program);
            int result;
            instance.call(findFunction(module_, "answer"), &result, []);
            result.should == 17;
        }
    }
}


// A live program remains executable after image analysis, also when the project
// needs no image.
static foreach (backend; Matrix!()) {
    @("image.livePreparationKeepsProgram." ~ backend.stringof)
    unittest {
        enum code = "int main() { return 42; }";
        static if (is(backend == Native)) {
            mixin(code);
            main().should == 42;
        } else {
            const sandbox = Sandbox();
            sandbox.writeFile("app/live_preparation.d",
                "module live_preparation;\n" ~ code);
            auto project = prepareProject(sandbox.inSandboxPath("app"),
                nativeDependencies: false).project;
            const cold = prepareDependencies(project.directory,
                project.sources, project.program, Optimise.no);
            (cold is null).should == true;
            executeBackend(
                backendIdentity!backend,
                project.program,
                ["live_preparation"],
                TestHooks.init,
                collectGarbage: false,
                isSnippet: true,
            ).status.should == 42;

            const warm = prepareDependencies(project.directory,
                project.sources, project.program, Optimise.no);
            (warm is null).should == true;
            executeBackend(
                backendIdentity!backend,
                project.program,
                ["live_preparation"],
                TestHooks.init,
                collectGarbage: false,
                isSnippet: true,
            ).status.should == 42;

            // The settings of an entry differ from those of a live session,
            // which must preserve this program too.
            const live = prepareDependencies(project.directory,
                project.sources, project.program, Optimise.no, projectEntry: false);
            (live is null).should == true;
            const liveHit = prepareDependencies(project.directory,
                project.sources, project.program, Optimise.no, projectEntry: false);
            (liveHit is null).should == true;
            executeBackend(
                backendIdentity!backend,
                project.program,
                ["live_preparation"],
                TestHooks.init,
                collectGarbage: false,
                isSnippet: true,
            ).status.should == 42;
        }
    }
}


// The image source, the settings and the files that the build of the image
// reads decide the image: a change of one prepares the image again, and
// nothing else does.
@("image.projectCacheSkipsPreparation")
unittest {
    const sandbox = Sandbox();
    sandbox.writeFile("dependency.d", "before");
    const dependency = sandbox.inSandboxPath("dependency.d");
    const record = buildPath(sandbox.sandboxPath, "project.json");
    DependencyImage image;
    size_t builds;
    ProjectImageCache.Prepared makeImage() {
        ++builds;
        return ProjectImageCache.Prepared(
            loadImage(symbolsLibrary), [dependency.idup]);
    }
    void prepare(in string settings, in ImageSource source) {
        ProjectImageCache(record, settings)
            .prepareKnown(image, source, SourceFiles.init, &makeImage).should == true;
    }

    prepare("settings", emptyImageSource);
    builds.should == 1;
    const path = image.path;
    image = DependencyImage.init;
    prepare("settings", emptyImageSource);
    builds.should == 1;
    image.path.should == path;

    prepare("other settings", emptyImageSource);
    builds.should == 2;

    // A preserved mtime and size must not hide a changed dependency.
    const stamp = timeLastModified(dependency);
    sandbox.writeFile("dependency.d", "after!");
    setTimes(dependency, stamp, stamp);
    prepare("other settings", emptyImageSource);
    builds.should == 3;

    prepare("other settings", imageSourceOf("enum changedSource = 1;\n"));
    builds.should == 4;
}


// "No image" is an answer like an image is: unchanged inputs give it back
// without a preparation, and a changed input asks again, whichever way the
// answer then goes.
@("image.projectCacheRemembersNoImage")
unittest {
    const sandbox = Sandbox();
    sandbox.writeFile("dependency.d", "before");
    const dependency = sandbox.inSandboxPath("dependency.d");
    const record = buildPath(sandbox.sandboxPath, "project.json");
    const noDeclarations = imageSourceOf("");
    size_t preparations;
    DependencyImage image;
    bool prepare(in string settings, in ImageSource source) {
        return ProjectImageCache(record, settings)
            .prepareKnown(image, source, SourceFiles.init, {
                ++preparations;
                DependencyImage made;
                if (source.declarations.length)
                    made = loadImage(symbolsLibrary);
                return ProjectImageCache.Prepared(made, [dependency.idup]);
            });
    }

    prepare("settings", noDeclarations).should == false;
    prepare("settings", noDeclarations).should == false;
    preparations.should == 1;

    // A program that now calls a dependency template, and back again.
    prepare("settings", emptyImageSource).should == true;
    image.path.length.should.not == 0;
    preparations.should == 2;
    prepare("settings", noDeclarations).should == false;
    preparations.should == 3;

    // A dependency edit asks again.
    sandbox.writeFile("dependency.d", "after");
    prepare("settings", emptyImageSource).should == true;
    preparations.should == 4;

    // Settings are an input of the answer too.
    prepare("settings", noDeclarations).should == false;
    prepare("other settings", noDeclarations).should == false;
    preparations.should == 6;
}


// A caller that did not analyse the project gets the recorded image only while
// the files that decided the image source are the same and unchanged. A record
// from a program that did not say which files it imports does not say it.
@("image.projectCacheRestoresUnanalysed")
unittest {
    const sandbox = Sandbox();
    sandbox.writeFile("root.d", "root");
    sandbox.writeFile("imported.d", "imported");
    sandbox.writeFile("added.d", "added");
    const root = sandbox.inSandboxPath("root.d");
    const imported = sandbox.inSandboxPath("imported.d");
    const added = sandbox.inSandboxPath("added.d");
    const cache = ProjectImageCache(
        buildPath(sandbox.sandboxPath, "project.json"), "settings");
    const files = SourceFiles([root], [imported]);
    DependencyImage image;
    void prepare(in ImageSource source, in SourceFiles files) {
        cache.prepareKnown(image, source, files,
            () => ProjectImageCache.Prepared(loadImage(symbolsLibrary)));
    }
    bool isRestored(in string[] roots) {
        return !cache.restoreUnanalysed(image, roots).isNull;
    }

    isRestored([root]).should == false;
    prepare(emptyImageSource, SourceFiles([root]));
    isRestored([root]).should == false;

    prepare(emptyImageSource, files);
    isRestored([root]).should == true;
    // The files still decide the same source, whoever asks for its image.
    prepare(emptyImageSource, SourceFiles([root]));
    isRestored([root]).should == true;

    // Another set of root files.
    isRestored([root, added]).should == false;
    isRestored([root, imported]).should == false;
    isRestored([imported]).should == false;

    foreach (name; ["root.d", "imported.d"]) {
        sandbox.writeFile(name, "changed");
        isRestored([root]).should == false;
        prepare(emptyImageSource, files);
        isRestored([root]).should == true;
    }

    const defersStartup = true;
    prepare(ImageSource("image", defersStartup, ""), files);
    isRestored([root]).should == false;
}


// Only a change of the files that decided the image source, or of the kind of
// `main`, makes a walk of the program necessary to find it. A source that is
// then the same keeps the image.
@("image.projectCacheAsksForSourceAfterChange")
unittest {
    const sandbox = Sandbox();
    foreach (name; ["root.d", "imported.d", "text.txt"])
        sandbox.writeFile(name, name);
    const root = sandbox.inSandboxPath("root.d");
    const imported = sandbox.inSandboxPath("imported.d");
    const text = sandbox.inSandboxPath("text.txt");
    const cache = ProjectImageCache(
        buildPath(sandbox.sandboxPath, "project.json"), "settings");
    size_t walks;
    size_t builds;
    void prepare(in SourceFiles files, in bool defersStartup) {
        DependencyImage image;
        cache.prepare(image, files, defersStartup, {
            ++walks;
            return ImageSource("image", defersStartup, "enum empty = 0;\n");
        }, {
            ++builds;
            return ProjectImageCache.Prepared(loadImage(symbolsLibrary));
        }).should == true;
    }
    const files = SourceFiles([root], [imported, text]);
    const starts = false;
    const defers = true;

    foreach (_; 0 .. 2) {
        prepare(files, starts);
        walks.should == 1;
    }
    foreach (i, name; ["root.d", "imported.d", "text.txt"]) {
        sandbox.writeFile(name, "changed");
        foreach (_; 0 .. 2) {
            prepare(files, starts);
            walks.should == i + 2;
        }
    }
    foreach (_; 0 .. 2) {
        prepare(SourceFiles([root], [imported]), starts);
        walks.should == 5;
    }
    builds.should == 1;

    foreach (_; 0 .. 2) {
        prepare(files, defers);
        walks.should == 6;
        builds.should == 2;
    }
}


// A file that does not hold a record is no record: the image is prepared again
// and the file is written again.
static foreach (contents; ["", "{", "[]", "{}", `{"settings": 1}`, "\0\0"]) {
    @("image.projectCacheReplacesUnreadableRecord." ~ contents.stringof)
    unittest {
        const sandbox = Sandbox();
        const compiler = defaultCompiler;
        const generator = symbolsLibrary;
        const cache = ProjectImageCache(
            buildPath(sandbox.sandboxPath, "project.json"),
            "settings", compiler, generator);
        size_t preparations;
        DependencyImage image;
        void prepare() {
            cache.prepareKnown(image, emptyImageSource, SourceFiles.init, {
                ++preparations;
                return ProjectImageCache.Prepared(loadImage(symbolsLibrary));
            }).should == true;
        }
        const record = buildPath(sandbox.sandboxPath,
            "project-" ~ generatorKey(generator) ~ ".json");

        prepare;
        record.write(contents);
        prepare;
        preparations.should == 2;
        prepare;
        preparations.should == 2;
    }
}


// The recorded image is a function of the generator that built it, not
// only of its inputs: a new snakebite binary must not reuse an image an
// older binary produced, even when nothing about the project changed.
@("image.projectCacheDetectsChangedGenerator")
unittest {
    const sandbox = Sandbox();
    const directory = sandbox.sandboxPath;
    const record = buildPath(directory, "project.json");
    sandbox.writeFile("generator-stand-in", "generator v1");
    const generator = sandbox.inSandboxPath("generator-stand-in");
    size_t builds;
    DependencyImage image;
    void prepare() {
        ProjectImageCache(record, "settings", defaultCompiler, generator)
            .prepareKnown(image, emptyImageSource, SourceFiles.init, {
                ++builds;
                return ProjectImageCache.Prepared(loadImage(symbolsLibrary));
            }).should == true;
    }

    prepare;
    const path = image.path;
    image = DependencyImage.init;

    // Same generator, unchanged: the recorded image is restored.
    prepare;
    image.path.should == path;
    builds.should == 1;

    // A rebuilt generator at the same path must be treated as a cache
    // miss: the recorded image was produced by a binary that no longer
    // exists in that form.
    sandbox.writeFile("generator-stand-in", "generator v2, rebuilt");
    prepare;
    builds.should == 2;
}


// Two different generators that share a record path, as two builds of
// snakebite do on one project, never accept each other's image. Each keeps
// its own record, so alternating between them rebuilds nothing.
@("image.projectCacheKeepsGeneratorsApart")
unittest {
    const sandbox = Sandbox();
    const directory = sandbox.sandboxPath;
    const record = buildPath(directory, "project.json");
    sandbox.writeFile("generator-a", "generator a");
    sandbox.writeFile("generator-b", "generator b, a different build");
    const generatorA = sandbox.inSandboxPath("generator-a");
    const generatorB = sandbox.inSandboxPath("generator-b");
    ProjectImageCache.Prepared makeImage() {
        return ProjectImageCache.Prepared(loadImage(symbolsLibrary));
    }

    size_t builds;
    void prepare(in string generator) {
        const cache = ProjectImageCache(
            record, "settings", defaultCompiler, generator);
        DependencyImage image;
        cache.prepareKnown(image, emptyImageSource, SourceFiles.init, () {
                ++builds;
                return makeImage;
            }).should == true;
    }

    prepare(generatorA);
    builds.should == 1;
    prepare(generatorB);
    builds.should == 2;
    prepare(generatorA);
    prepare(generatorB);
    builds.should == 2;
}
