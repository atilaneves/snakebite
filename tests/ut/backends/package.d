module ut.backends;

public import ut;
public import snakebite.backends.bytecode: Bytecode;
public import snakebite.backends.ctfe: Ctfe;
public import snakebite.backends.interpreter: Interpreter;
public import snakebite.backends.api: Owned;
public import std.meta: AliasSeq;

import core.sync.mutex: Mutex;
import snakebite.failure.druntimelist: HostExceptions;
import snakebite.frontend.ast: FuncDeclaration, Module;
import snakebite.program: Program;
import snakebite.run.program: run;
import snakebite.frontend.compiler: parseSnippet, parseSnippets;
import snakebite.frontend.dmd.functions: findFunction, findStruct;
import std.conv: text;
import std.meta: Filter, staticIndexOf;
import std.traits: isInstanceOf;
import ut.loaded: LoadedOwner, SavedFile, saveProgram;


// The native oracle, as a matrix entry. Not a snakebite backend: `code` is
// mixed in and compiled by dmd when `bin/ut` itself is built, so this runs
// regular compiled D and is the expectation every real backend must agree
// with. It sits in the matrix so the oracle runs as its own named, tagged
// test - a snippet that is wrong natively then fails as `Native`, instead
// of being recomputed inside every backend's test and reported against
// whichever backend happened to run first.
public struct Native {}

// Every implementation a guest program can run on in a test: the native
// oracle, every real backend, and the `Bytecode` backend after a save and a
// load.
public alias TestBackends = AliasSeq!(Native, Backends, LoadedBytecode);

// Why a backend is missing from a test's `Matrix!(...)`. Every `Omit!(...)`
// names one of these so the omission is documentation, not silence.
public enum Because {
    inexpressible, // the backend can never run the construct (note required)
    diverges,      // pinned in a sibling test that asserts the actual
                   // behaviour (note required)
    unconfirmed,   // never tried, or deliberately not implemented yet
                   // (note optional)
}

// Removes `B` from a test's `Matrix!(...)`, with a reason. `B` must be one of
// `Backends`, otherwise it is a typo since it could never have been in the
// matrix to begin with.
public struct Omit(B, Because why, string note = "") {
    static assert(staticIndexOf!(B, TestBackends) != -1,
        "Omit!(" ~ B.stringof ~ ", ...): `" ~ B.stringof ~
        "` is not in `TestBackends` - typo?");
    // A `Native` arm never starts a compiler. A program the mixin cannot
    // express, such as a dub project or several modules, thus has no `Native`
    // arm. `Because.diverges` is the other way out: a sibling `Native`
    // unittest checks what compiled D gives.
    static assert(!is(B == Native) || why == Because.diverges
            || why == Because.inexpressible,
        "Omit!(Native, ...): the native oracle is only omitted with " ~
        "`Because.inexpressible` (the mixin cannot express the program) " ~
        "or with `Because.diverges` pinning a sibling `Native` unittest");
    static assert(note.length > 0 || why == Because.unconfirmed,
        "Omit!(" ~ B.stringof ~ ", Because." ~ text(why) ~
        ", ...): a non-empty `note` is required for this reason");

    public alias Backend = B;
    public enum reason = why;
    public enum note_ = note;
}

// The backends a test runs on: `TestBackends` minus every `Omit!(...)`.
// Usable directly as `static foreach (backend; Matrix!(...))`.
public template Matrix(specs...) {
    static foreach (spec; specs)
        static assert(isInstanceOf!(Omit, spec),
            "Matrix!(...): `" ~ spec.stringof ~ "` is not an `Omit!(...)`");

    private template Omitted(specs...) {
        static if (specs.length == 0)
            alias Omitted = AliasSeq!();
        else
            alias Omitted = AliasSeq!(specs[0].Backend, Omitted!(specs[1 .. $]));
    }

    // A test without the `Bytecode` arm has no `LoadedBytecode` arm: the
    // second runs what the first compiles, after a save and a load.
    private enum bool notOmitted(B) = staticIndexOf!(B, Omitted!specs) == -1
        && (!is(B == LoadedBytecode)
            || staticIndexOf!(Bytecode, Omitted!specs) == -1);

    public alias Matrix = Filter!(notOmitted, TestBackends);
}


// An `Interpreter` whose program owns exactly `module_`, for tests that
// call one parsed guest function directly rather than running a whole
// program.
public Owned!Interpreter interpreter(Module module_) {
    return Owned!Interpreter(Program([module_]));
}


// Renders one expression on one matrix entry and returns the result, for
// the test to assert on: `eval!(backend, "2 + 3").should == "5"`.
//
// On `Native` the expression is regular compiled D, mixed in when `bin/ut`
// itself is built. On a backend it is parsed as a guest snippet, wrapped in
// a `string`-returning function that renders the value in the guest, and
// handed to that backend. Neither arm knows about the other: each returns
// what it computed, so a disagreement fails as whichever entry was wrong.
//
// The optional middle argument is `declarations` in scope for `code`.
// Natively they nest in the delegate below; in the guest they are static
// members of the snippet's struct. dmd constant-folds literal-only
// expressions during semantic analysis, so a test that wants a backend to
// do the arithmetic itself keeps an operand behind a function declared
// there. One template rather than a two- and a three-argument overload:
// with `module_` defaulted, `eval!(backend, a, b)` would match both.
public string eval(
    BackendType,
    string first,
    string second = null,
    string module_ = __MODULE__,
)(
    in string file = __FILE__,
    in size_t line = __LINE__,
) {
    enum declarations = second is null ? "" : first;
    enum code = second is null ? first : second;

    return evaluate!(module_, BackendType, declarations, code)(file, line);
}

// UFCS assertion: `42.shouldBeStatusOf!(backend, code)` parses `code` as a
// whole guest program, runs it on the backend the way compiled D would run
// it, and checks the exit status against `expected`.
//
// `code` is registered under the caller's module (`__MODULE__`, resolved at
// the call site as a template default, the same trick `__FILE__`/`__LINE__`
// already rely on below) the same way `eval` snippets register through
// `SnippetTests`. The first `shouldBeStatusOf`/`shouldBeRetOf` call from a
// given test module parses every program that module registered in one
// batch, so dmd's per-batch setup cost is paid once per module, not once
// per test.
public void shouldBeStatusOf(
    BackendType, string code, string module_ = __MODULE__,
)(
    in int expected,
    in string file = __FILE__,
    in size_t line = __LINE__,
) {
    static if (is(BackendType == Native)) {
        alias Source = GuestSource!code;
        nativeMainStatus!(Source.text, Source.id).should == expected;
    } else {
        enum program_ = RegisterProgram!(module_, code).program;
        auto program = Program([parsedProgram(program_)]);
        auto backend = ownedBackend!BackendType(program);
        asTestFailure(
            run(
                backend.startData,
                backend.compilationStatistics,
                ["snakebite"],
            ),
            file,
            line,
        ).should == expected;
    }
}

// As `shouldBeStatusOf`, and where the bytecode backend runs with the JIT on,
// also checks that each function in `jitted` ended with JIT code. A program
// that gives the right status on handlers only would otherwise pass.
public void shouldBeStatusOfWithJitCode(
    BackendType, string code, string[] jitted, string module_ = __MODULE__,
)(
    in int expected,
    in string file = __FILE__,
    in size_t line = __LINE__,
) {
    static if (!is(BackendType == Bytecode)
            && !is(BackendType == LoadedBytecode))
        shouldBeStatusOf!(BackendType, code, module_)(expected, file, line);
    else {
        import snakebite.backends.bytecode.inspection: isJitCompiled;
        import snakebite.backends.bytecode.vm: Function;

        enum program_ = RegisterProgram!(module_, code).program;
        auto program = Program([parsedProgram(program_)]);
        auto backend = ownedBackend!BackendType(program);
        asTestFailure(
            run(
                backend.startData,
                backend.compilationStatistics,
                ["snakebite"],
            ),
            file,
            line,
        ).should == expected;
        if (!testJit.enabled)
            return;
        foreach (name; jitted) {
            bool found;
            bool compiled;
            void visit(const(Function)* function_) {
                found = true;
                compiled = isJitCompiled(function_);
            }
            static if (is(BackendType == Bytecode))
                backend.eachCompiled((declaration, function_) {
                    if (declaration.ident.toString == name)
                        visit(function_);
                });
            else
                backend.eachLoaded(name, &visit);
            if (!found)
                throw new UnitTestException(
                    text("`", name, "` was not compiled"), file, line);
            if (!compiled)
                throw new UnitTestException(
                    text("`", name, "` has no JIT code"), file, line);
        }
    }
}

// `main`'s exit status, run natively, mirroring the backend-side semantics
// documented on `snakebite.run.program.run`: `void main` is status 0,
// an escaping `Throwable` is status 1, and no `main` at all is status 0.
//
// `code` is mixed into a struct, the same isolation `batchSource` gives the
// guest side, so `hasMember` only ever finds a `main` `code` itself declared
// - an unqualified lookup would instead walk out to this module's public
// imports and could silently resolve to an unrelated `main`.
//
// See `GuestSource` for the template parameters.
private int nativeMainStatus(alias source, ulong sourceId)() {
    struct Guest {
        static:
        mixin(source());
    }

    static if (!__traits(hasMember, Guest, "main"))
        return 0;
    else {
        // When an exception out of a cleanup goes on in place of another one,
        // druntime keeps the first one in the list of the thread. An exception
        // of the test runner would meet it there after the GC collected it.
        const ofTestRunner = HostExceptions.putAway;
        static if (__traits(compiles, Guest.main())) {
            try {
                static if (is(typeof(Guest.main()) == void)) {
                    Guest.main();
                    return 0;
                } else
                    return Guest.main();
            } catch (Throwable) {
                return 1;
            }
        } else {
            static assert(__traits(compiles, Guest.main(["snakebite"])),
                "nativeMainStatus only supports `main()` and "
                ~ "`main(string[] args)`");

            try {
                static if (is(typeof(Guest.main(["snakebite"])) == void)) {
                    Guest.main(["snakebite"]);
                    return 0;
                } else
                    return Guest.main(["snakebite"]);
            } catch (Throwable) {
                return 1;
            }
        }
    }
}

// The result of guest statements that end in a `return`, run natively. See
// `GuestSource` for the template parameters.
private auto nativeResult(alias statements, ulong statementsId)() {
    mixin(statements());
}

// Guest source in a form that the native oracle can take as template
// arguments: `text` gives the source and `id` identifies it.
//
// A guest `extern(C++)` declaration gets a C++ mangled name that includes
// the arguments of the template instance it is in. dmd can put a function or
// an integer in that name, but not a `string`. Each `text` has the same C++
// name, so `id` is the only part that keeps the C++ symbols of two guests
// apart; without it the linker merges them.
//
// The name of each symbol of the guest contains the mangled name of `text`.
// The `pragma` keeps the full source out of that name.
private template GuestSource(string source) {
    enum ulong id = fnv1a(source);

    pragma(mangle, "snakebite_guest_source_" ~ id.stringof)
    string text() @safe @nogc nothrow pure {
        return source;
    }
}

private ulong fnv1a(in string text) @safe @nogc nothrow pure {
    ulong result = 0xcbf29ce484222325;
    foreach (const char character; text)
        result = (result ^ character) * 0x100000001b3;
    return result;
}

// UFCS assertion: `42.shouldBeRetOf!(backend, code, "answer")` invokes one
// guest function through the backend's `call` and checks its result against
// `expected`, whose type states the guest function's return type. Further
// template arguments are passed to that guest function. The guest's actual
// return type must match it in size, so a lying test fails loudly instead of
// reading garbage bytes.
//
// `code` is registered and batch-parsed the same way `shouldBeStatusOf`'s
// is; see there.
public template shouldBeRetOf(
    BackendType, string code, string functionName, Args...,
) {
    public void shouldBeRetOf(T)(
        in T expected,
        in string file = __FILE__,
        in size_t line = __LINE__,
    ) {
        import snakebite.frontend.ast: nextOf, size;

        enum call = callExpression!(functionName, Args);

        static if (is(BackendType == Native)) {
            alias Source = GuestSource!(code ~ "\nreturn " ~ call ~ ";");
            nativeResult!(Source.text, Source.id).should == expected;
        } else {
            enum entryPoint = "__snakebite_test_entry";
            enum programCode = Args.length == 0
                ? code ~ "\n"
                    ~ "auto " ~ entryPoint ~ "() { return " ~ call
                    ~ "; }\n"
                : "auto " ~ entryPoint ~ "() {\n"
                    ~ code ~ "\nreturn " ~ call ~ ";\n}\n";
            enum program_ = RegisterProgram!(__MODULE__, programCode).program;
            auto program = Program([parsedProgram(program_)]);
            auto function_ = findFunction(program.rootModules[0], entryPoint);
            if (function_ is null)
                throw new UnitTestException(
                    text("No function `", entryPoint,
                        "` in the guest program"),
                    file, line,
                );

            // The expectation's own type states what the guest returns, and
            // `call` writes that many bytes into `&result`, so a mismatch
            // would scribble past it or read bytes the guest never wrote.
            // Caught here, naming both types, rather than as a corrupt-looking
            // value later.
            auto returnType = function_.type.nextOf;
            if (T.sizeof != returnType.size)
                throw new UnitTestException(
                    text("`", functionName, "` returns `",
                        returnType.toString,
                        "` (", returnType.size,
                        " bytes), but the expected value",
                        " is `", T.stringof, "` (", T.sizeof, " bytes)"),
                    file, line,
                );

            T result;
            auto backend = ownedBackend!BackendType(program);
            asTestFailure(
                backend.call(function_, &result, []),
                file, line,
            );
            result.should == expected;
        }
    }
}

private string callExpression(string functionName, Args...)() {
    string result = functionName ~ "(";
    foreach (index, argument; Args) {
        if (index != 0)
            result ~= ", ";
        result ~= argument.stringof;
    }
    return result ~ ")";
}

// Reports a backend's own failure as the test failure it is, at the test's
// own file and line.
//
// unit-threaded prints a full stack trace for any throwable that is not a
// `UnitTestException`. For a backend refusing a guest construct, every
// frame in that trace is the backend's own visitor recursion, which says
// nothing the message does not already say and buries it. The refusal is a
// result about the guest program, not a crash in the host.
//
// Only an `Exception` is converted. An `Error` means the host itself is
// broken, and there the trace is the whole point, so it propagates
// untouched.
private T asTestFailure(T)(
    lazy T expression,
    in string file,
    in size_t line,
) {
    import std.string: strip;

    try
        return expression;
    catch (Exception exception)
        // dmd renders a statement with its trailing newline, so a message
        // quoting one would otherwise break the failure across lines.
        throw new UnitTestException(exception.msg.strip, file, line);
}

private string evaluate(
    string module_,
    BackendType,
    string declarations,
    string code,
)(
    in string file,
    in size_t line,
) {
    // Instantiating the struct runs its static constructor at startup, which
    // is how the snippet gets registered without any extra syntax in tests.
    enum snippet = Register!(module_, declarations, code).snippet;

    // Each matrix entry renders the snippet its own way and hands the result
    // straight back for the test to assert on, so a wrong expectation fails
    // as the entry that produced it. The native oracle is one such entry
    // rather than an extra comparison every backend re-runs.
    static if (is(BackendType == Native)) {
        alias Source = GuestSource!(
            declarations ~ "\nreturn " ~ code ~ "\n;");
        return text(nativeResult!(Source.text, Source.id));
    } else {
        auto function_ = parsedFunction(snippet);
        auto program = Program([function_.getModule]);
        auto backend = ownedBackend!BackendType(program);
        return asTestFailure(backend.eval(function_), file, line);
    }
}


private struct Snippet {
    string module_;
    string declarations;
    string code;
}

private struct Register(string module_, string declarations, string code) {
    enum snippet = Snippet(module_, declarations, code);

    shared static this() {
        _registered[module_] ~= snippet;
    }
}

// Every snippet each test module will evaluate, filled in before `main`.
private __gshared Snippet[][string] _registered;
// Filled in one module at a time by `parsedFunction`.
private __gshared FuncDeclaration[Snippet] _parsed;
private __gshared bool[string] _parsedModules;
private __gshared Mutex _mutex;

shared static this() {
    _mutex = new Mutex;
}

private FuncDeclaration parsedFunction(in Snippet snippet) {
    _mutex.lock;
    scope(exit) _mutex.unlock;

    if (snippet.module_ !in _parsedModules)
        parseModuleSnippets(snippet.module_);

    // The map keys by value, and `in` makes the lookup key const.
    auto found = cast(Snippet) snippet in _parsed;
    assert(found !is null, text("Snippet was not registered: ", snippet));
    return *found;
}

private void parseModuleSnippets(in string module_) {
    const snippets = _registered[module_];
    auto guestModule = parseSnippet(batchSource(snippets));
    foreach (index, snippet; snippets)
        _parsed[cast(Snippet) snippet] = findFunction(
            findStruct(guestModule, snippetStructName(index)),
            "__eval",
        );
    _parsedModules[module_] = true;
}

// Each snippet is a struct with static members so that declarations from
// different snippets cannot collide.
private string batchSource(in Snippet[] snippets) {
    string source;
    foreach (index, snippet; snippets)
        source ~= text(
            "struct ", snippetStructName(index), " {\n",
            "    static:\n",
            snippet.declarations, "\n",
            "    string __eval() {\n",
            "        import std.conv: text;\n",
            "        return text(", snippet.code, ");\n",
            "    }\n",
            "}\n",
        );
    return source;
}

private string snippetStructName(in size_t index) {
    return text("__snippet_", index);
}


// A whole guest program registered by `run`/`shouldBeRetOf`, keyed by the
// test module that declared it (unlike `Snippet`, there is no
// `declarations`/`code` split: the program is already a complete module).
private struct GuestProgram {
    string module_;
    string code;
}

private struct RegisterProgram(string module_, string code) {
    enum program = GuestProgram(module_, code);

    shared static this() {
        _registeredPrograms[module_] ~= program;
    }
}

// Registers each of `sources` as its own whole guest program under
// `module_`, the same way `shouldBeRetOf`/`shouldBeStatusOf` register one,
// and returns their parsed `Module`s in `sources`' order. For a test that
// calls `parseSnippets([...])` directly on two or more compile-time
// sources (typically a guest module plus a shared host-callback-
// declarations module): `registeredSnippets!(sources)()` registers every
// source at module-ctor time via `RegisterProgram!`, so `prewarmFrontend`
// parses it in the serial pre-pass instead of the first backend that
// reaches this test racing 15 others onto the frontend mutex. `sources`
// must be a compile-time array (a `static foreach` below unrolls it), so
// this only fits a test whose source text does not depend on anything
// computed at run time - one that builds its source from a loop or from
// `args` still calls `parseSnippets` directly.
public Module[] registeredSnippets(string[] sources, string module_ = __MODULE__)() {
    Module[] result;
    static foreach (source; sources)
        result ~= parsedProgram(RegisterProgram!(module_, source).program);
    return result;
}

// Every program each test module will run or call, filled in before `main`.
private __gshared GuestProgram[][string] _registeredPrograms;
// A parsed guest program, and the saved form of it once a test on
// `LoadedBytecode` needs it. The file lives as long as the parsed program.
private struct Parsed {
    Module module_;
    SavedFile* saved;
}

// Filled in one module at a time by `parsedProgram`.
private __gshared Parsed[GuestProgram] _parsedPrograms;
private __gshared bool[string] _parsedProgramModules;

// A handle on a new backend of type `B` for `program`. A `Bytecode` backend
// and a `LoadedBytecode` get the JIT setting of this run of `bin/ut`. Each
// `LoadedBytecode` loads the file that one save of the program wrote.
public auto ownedBackend(B)(const Program program) {
    static if (is(B == Bytecode))
        return Owned!B(new Bytecode(program, testJit));
    else static if (is(B == LoadedBytecode))
        return LoadedOwner(savedFileOf(program, testJit));
    else
        return Owned!B(program);
}

// A `LoadedBytecode` for `program` that loads the file in parts of
// `partSize` bytes.
public LoadedOwner loadedInParts(const Program program, in size_t partSize) {
    return LoadedOwner(savedFileOf(program, testJit), partSize);
}

// The saved form of `program` for `jit`. A program that is one parsed guest
// program keeps its file with it, so a save happens once for each program and
// JIT setting. Any other program saves each time.
private const(SavedFile)* savedFileOf(
    const Program program, in JitSetting jit,
) {
    if (program.rootModules.length != 1)
        return savedOnHeap(program, jit);

    // The save runs outside the lock: it takes the frontend lock, and a
    // thread that holds that lock can wait for this one. Two threads that
    // save the same program at the same time both save; the first to store
    // wins.
    const(SavedFile)* stored() {
        _mutex.lock;
        scope(exit) _mutex.unlock;

        foreach (ref parsed; _parsedPrograms)
            if (parsed.module_ is program.rootModules[0])
                return parsed.saved is null || parsed.saved.jit != jit
                    ? null : parsed.saved;
        return null;
    }
    if (auto saved = stored)
        return saved;
    if (auto saved = unregisteredSaved(cast(Module) program.rootModules[0], jit))
        return saved;

    auto saved = savedOnHeap(program, jit);
    _mutex.lock;
    scope(exit) _mutex.unlock;

    foreach (ref parsed; _parsedPrograms) {
        if (parsed.module_ !is program.rootModules[0])
            continue;
        if (parsed.saved is null || parsed.saved.jit != jit)
            parsed.saved = saved;
        return parsed.saved;
    }
    // A module that no registration parsed: a test that parses its own
    // source. Arena memory is never freed, so the module is never replaced
    // by another at its address.
    auto own = cast(Module) program.rootModules[0] in _savedOfUnregistered;
    if (own is null || (*own).jit != jit) {
        _savedOfUnregistered[cast(Module) program.rootModules[0]] = saved;
        return saved;
    }
    return *own;
}

// The file of a module that no registration parsed, or null.
private const(SavedFile)* unregisteredSaved(
    Module module_, in JitSetting jit,
) {
    _mutex.lock;
    scope(exit) _mutex.unlock;

    auto saved = module_ in _savedOfUnregistered;
    return saved is null || (*saved).jit != jit ? null : *saved;
}

private __gshared SavedFile*[Module] _savedOfUnregistered;

private SavedFile* savedOnHeap(const Program program, in JitSetting jit) {
    auto saved = new SavedFile;
    *saved = saveProgram(program, jit);
    return saved;
}

private Module parsedProgram(in GuestProgram program) {
    _mutex.lock;
    scope(exit) _mutex.unlock;

    if (program.module_ !in _parsedProgramModules)
        parseModulePrograms(program.module_);

    // The map keys by value, and `in` makes the lookup key const.
    auto found = cast(GuestProgram) program in _parsedPrograms;
    assert(found !is null, text("Program was not registered: ", program));
    return found.module_;
}

private void parseModulePrograms(in string module_) {
    import std.algorithm.iteration: map;
    import std.array: array;

    const programs = _registeredPrograms[module_];
    const sources = programs.map!(program => program.code).array;
    auto guestModules = parseSnippets(sources);
    foreach (index, program; programs)
        _parsedPrograms[cast(GuestProgram) program] = Parsed(guestModules[index]);
    _parsedProgramModules[module_] = true;
}

// Parses every registered snippet and program batch that `selectors`
// reaches, in one serial pass, before unit-threaded starts its parallel
// phase. Without this, `parsedFunction`/`parsedProgram` parse lazily on
// each test module's first touch, so the worker threads that run tests
// in parallel race onto the single frontend mutex
// (`snakebite.frontend.compiler.Compiler`) instead of running backends
// over an already-parsed AST. The frontend mutex still exists and still
// guards every parse call here; this only moves all the calls into one
// thread so later, real per-test parses under it never happen.
//
// `selectors` is unit-threaded's own `Options.testsToRun` (the test
// names/packages left after `getopt` strips recognised flags from
// `args`), so a subset run such as `bin/ut ut.backends.call.pointers`
// prewarms only the modules that selection can reach, not every
// registered module.
public void prewarmFrontend(in string[] selectors) {
    foreach (module_, snippets; _registered)
        if (wantsModule(module_, selectors))
            parsedFunction(snippets[0]);

    foreach (module_, programs; _registeredPrograms)
        if (wantsModule(module_, selectors))
            parsedProgram(programs[0]);
}

// Whether `selectors` reaches any test in `module_`. Mirrors
// `unit_threaded.runner.factory.isWantedNonTagTest`'s
// `matchesExactly`/`matchesPackage`, checked in both directions: a
// selector can name `module_` itself, an ancestor package of it, or one
// specific test inside it. A `@tag`/`~@tag` selector (the other branch
// of `isWantedTest`) cannot be resolved here without each test's own
// tags, so it always prewarms every module - a safe, cheap fallback.
private bool wantsModule(in string module_, in string[] selectors) {
    import std.algorithm.searching: any, startsWith;

    if (selectors.length == 0)
        return true;

    bool reaches(in string selector) {
        if (selector.length == 0 || selector[0] == '@'
                || selector.startsWith("~@"))
            return true;
        if (selector == module_)
            return true;
        if (module_.length > selector.length && module_.startsWith(selector)
                && module_[selector.length] == '.')
            return true;
        if (selector.length > module_.length && selector.startsWith(module_)
                && selector[module_.length] == '.')
            return true;
        return false;
    }

    return selectors.any!reaches;
}
