module ut.bench.timing;


import bench.benchmark: benchmark;
import snakebite.backends: backendIdentity, Program;
import snakebite.backends.bytecode: Bytecode;
import snakebite.frontend.compiler: parseSnippets;
import std.conv: text;
import ut;


// Only the bytecode backend has a compilation phase that the benchmark can
// time apart from the run, so the other backends do not reach this check.
@("benchmark.runTime.includesCompilation")
unittest {
    string source = "module benchmarkTiming; void main() { if (false) {";
    foreach (i; 0 .. 1_000)
        source ~= text("int local", i, " = ", i, ";");
    source ~= "}}";

    auto module_ = parseSnippets([source])[0];
    auto program = Program([module_]);

    const report = benchmark(
        Bytecode.stringof,
        backendIdentity!Bytecode,
        program,
        warmup: 0,
        runs: 1,
        enterWorkingDirectory: null,
        arguments: ["benchmark"],
        isSnippet: true,
    );

    report.passed.should == true;
    report.hasCompile.should == true;
    (report.runTime.minimum >= report.compileTime.minimum).shouldBeTrue;
}
