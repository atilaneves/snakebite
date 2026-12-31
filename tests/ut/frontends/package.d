module ut.frontends;


public import snakebite.driver.execution: FusedSource;
public import snakebite.frontends.stop:
    NotImplementedException, RefusedException;
public import ut;

import snakebite.backends.api: Owned;
import snakebite.backends.bytecode: Bytecode;
import snakebite.backends.statistics: CompilationStatistics;
import snakebite.driver.execution: compileFused, LoadedProgram;
import snakebite.frontend.compiler: parseSnippet;
import snakebite.frontend.hostcompiler: hostCompiler, hostImportPaths;
import snakebite.program: Program;
import snakebite.run.program: runProgram = run;
import std.conv: text;
import std.typecons: Nullable;


private enum defaultArguments = ["snakebite"];
private enum defaultFileName = "app.d";

// The host compiler's druntime and Phobos import paths, computed once before
// any test runs and shared read-only across parallel test threads.
private immutable string[] _hostImportPaths;

shared static this() {
    _hostImportPaths = hostCompiler.hostImportPaths.idup;
}


// Owns a fused-compiled program and ends its runner on scope exit.
// `isValid` is false when the fused frontend found the program invalid.
public struct FusedOwner {
    @disable this(this);

    private Nullable!LoadedProgram _loaded;

    public this(Nullable!LoadedProgram loaded) @safe @nogc nothrow pure {
        _loaded = loaded;
    }

    public ~this() {
        if (!_loaded.isNull && _loaded.get.runner !is null)
            _loaded.get.runner.end;
    }

    public bool isValid() const @safe @nogc nothrow pure {
        return !_loaded.isNull;
    }

    public int run(in string[] arguments = defaultArguments) {
        CompilationStatistics compilation;
        return runProgram(
            _loaded.get.program.startData,
            compilation,
            arguments,
        );
    }
}


// Compiles `sources` in memory with the fused frontend.
public FusedOwner compileFusedProgram(
    in FusedSource[] sources,
    in JitSetting jit = testJit,
) {
    return FusedOwner(compileFused(sources, jit, _hostImportPaths));
}


// Compiles one in-memory module `code` with the fused frontend.
public FusedOwner compileFusedProgram(
    in string code,
    in JitSetting jit = testJit,
    in string fileName = defaultFileName,
) {
    return compileFusedProgram([FusedSource(fileName, code)], jit);
}


// Compiles and runs `sources` with the fused frontend, returning the exit
// status. Fails the test if the fused frontend finds the program invalid.
public int runFused(
    in FusedSource[] sources,
    in JitSetting jit = testJit,
    in string[] arguments = defaultArguments,
    in string file = __FILE__,
    in size_t line = __LINE__,
) {
    // `auto`: `FusedOwner` is non-copyable and its `run` mutates start data.
    auto owner = compileFusedProgram(sources, jit);
    if (!owner.isValid)
        throw new UnitTestException(
            "the fused frontend found the program invalid",
            file,
            line,
        );
    return owner.run(arguments);
}


// Single-module overload of `runFused`.
public int runFused(
    in string code,
    in JitSetting jit = testJit,
    in string[] arguments = defaultArguments,
    in string fileName = defaultFileName,
    in string file = __FILE__,
    in size_t line = __LINE__,
) {
    return runFused(
        [FusedSource(fileName, code)],
        jit,
        arguments,
        file,
        line,
    );
}


// UFCS assertion: checks that `code` exits with `expected` on the fused
// frontend.
public void shouldBeFusedStatusOf(
    in int expected,
    in string code,
    in JitSetting jit = testJit,
    in string[] arguments = defaultArguments,
    in string file = __FILE__,
    in size_t line = __LINE__,
) {
    const actual = runFused(code, jit, arguments, file: file, line: line);
    if (actual != expected)
        throw new UnitTestException(
            text("fused frontend status ", actual, " != ", expected),
            file,
            line,
        );
}


// Checks that the fused frontend finds `code` invalid without exiting.
public void shouldBeInvalidInFused(
    in string code,
    in JitSetting jit = testJit,
    in string file = __FILE__,
    in size_t line = __LINE__,
) {
    // `auto`: `FusedOwner` is non-copyable.
    auto owner = compileFusedProgram(code, jit);
    if (owner.isValid)
        throw new UnitTestException(
            "expected the fused frontend to find the program invalid",
            file,
            line,
        );
}


// Runs `code` on both the dmd frontend (bytecode backend) and the fused
// frontend with `jit`, checking that both return `expected`.
public void shouldAgreeOnFrontends(
    in int expected,
    in string code,
    in JitSetting jit = testJit,
    in string file = __FILE__,
    in size_t line = __LINE__,
) {
    // `auto`: `Program` holds mutable frontend modules.
    auto program = Program([parseSnippet(code)]);
    // `auto`: `Owned!Bytecode` is non-copyable and its `startData` is mutable.
    auto backend = Owned!Bytecode(new Bytecode(program, jit));
    const dmdStatus = runProgram(
        backend.startData,
        backend.compilationStatistics,
        defaultArguments,
    );
    if (dmdStatus != expected)
        throw new UnitTestException(
            text("dmd frontend status ", dmdStatus, " != ", expected),
            file,
            line,
        );
    expected.shouldBeFusedStatusOf(code, jit, defaultArguments, file, line);
}
