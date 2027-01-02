module ut.runner;


static import ut.backends.run.main,
    ut.backends.run.addresses,
    ut.backends.run.arrays,
    ut.backends.run.associative,
    ut.backends.run.classes,
    ut.backends.run.cpp_classes,
    ut.backends.run.constructor_variadic,
    ut.backends.run.control,
    ut.backends.run.declarations,
    ut.backends.run.delegates,
    ut.backends.run.enums,
    ut.backends.run.exceptions,
    ut.backends.run.finalizers,
    ut.backends.run.hostfrontend,
    ut.backends.run.inlineasm,
    ut.backends.run.nativestack,
    ut.backends.run.operators,
    ut.backends.run.staticarrayfromslice,
    ut.backends.run.staticarrays,
    ut.backends.run.stringliterals,
    ut.backends.run.structcopy,
    ut.backends.run.structs,
    ut.backends.run.templates,
    ut.backends.run.tryjumps,
    ut.backends.run.virtual_variadic,
    ut.backends.call.func,
    ut.backends.call.locals,
    ut.backends.call.scope_,
    ut.backends.call.loop,
    ut.backends.call.compare,
    ut.backends.call.arithmetic,
    ut.backends.call.shifts,
    ut.backends.call.compoundconversion,
    ut.backends.call.floatingtointegral,
    ut.backends.call.assign,
    ut.backends.call.cast_,
    ut.backends.call.discard,
    ut.backends.call.pointers,
    ut.backends.call.places,
    ut.backends.call.ref_,
    ut.backends.call.wrap,
    ut.backends.call.inlining,
    ut.backends.call.window,
    ut.backends.call.windowtierup,
    ut.backends.call.ffi,
    ut.backends.call.intrinsics,
    ut.backends.call.arrayoperations,
    ut.backends.call.routing,
    ut.backends.call.arrays,
    ut.backends.call.rtPerf,
    ut.backends.call.aa,
    ut.backends.call.accessors,
    ut.backends.call.leancalls,
    ut.backends.call.nested,
    ut.backends.call.control_flow,
    ut.backends.call.exceptions,
    ut.backends.call.invariant_,
    ut.backends.eval.expressions.arithmetic,
    ut.backends.interpreter.cost,
    ut.backends.interpreter.classes,
    ut.backends.interpreter.concurrency,
    ut.backends.bytecode.concurrency,
    ut.backends.bytecode.handlertable,
    ut.backends.bytecode.jit,
    ut.backends.concurrency,
    ut.backends.bytecode.vm,
    ut.backends.bytecode.relocation,
    ut.backends.casts,
    ut.backends.staticchain,
    ut.backends.program,
    ut.backends.threadstate,
    ut.backends.flags,
    ut.ffi.call,
    ut.ffi.callback,
    ut.ffi.aggregates,
    ut.ffi.concurrency,
    ut.ffi.cpp,
    ut.ffi.plan,
    ut.ffi.symbol,
    ut.ffi.sysv,
    ut.druntimelist,
    ut.framestack,
    ut.growingarray,
    ut.cli,
    ut.projectoptions,
    ut.project,
    ut.dub,
    ut.bench.timing,
    ut.bench.report,
    ut.bench.oracle,
    ut.repl.cli,
    ut.repl.cell,
    ut.repl.session,
    ut.process,
    ut.frontend.functions,
    ut.frontend.checks,
    ut.frontend.hostcompiler,
    ut.frontends.fused;

import unit_threaded.runner.runner: disableDefaultRunner, runTests;
import unit_threaded.runner.factory: isWantedTest;
import unit_threaded.runner.options: Options;
import unit_threaded.runner.reflection: TestData, allTestData;
import std.algorithm.iteration: filter;
import std.algorithm.searching: canFind;
import std.array: array;
import std.meta: AliasSeq;
import ut: TestSandbox;

mixin disableDefaultRunner;
mixin TestSandbox!"snakebite-ut";

// `bin/ut`: prepare the frontend for the selected tests, then run them.
int run(string[] args) {
    import snakebite.frontend.compiler: Snippets, initialize;
    import ut.backends: prewarmFrontend;
    import std.file: rmdirRecurse;
    import ut: selectFrontendMemoryFromArguments, selectJitFromArguments;

    scope(exit) rmdirRecurse(testSandboxPath);
    args = selectFrontendMemoryFromArguments(args);
    args = selectJitFromArguments(args);
    initialize(Snippets.yes);

    auto options = Options(args.dup); // The finalizer pass changes its worker count.
    if (!options.exit)
        prewarmFrontend(options.testsToRun);
    // One instantiation of `allTestData` for each module. For each
    // instantiation that is not inside a template, dmd keeps one list of the
    // nested template instances whose semantic analysis waits. It searches
    // that list linearly before it adds an instance, so one instantiation for
    // all modules compiles in time quadratic in the number of tests.
    const(TestData)[] tests;
    static foreach (moduleName; AliasSeq!(
        "ut.backends.run.main",
        "ut.backends.run.addresses",
        "ut.backends.run.arrays",
        "ut.backends.run.associative",
        "ut.backends.run.classes",
        "ut.backends.run.cpp_classes",
        "ut.backends.run.constructor_variadic",
        "ut.backends.run.control",
        "ut.backends.run.declarations",
        "ut.backends.run.delegates",
        "ut.backends.run.enums",
        "ut.backends.run.exceptions",
        "ut.backends.run.finalizers",
        "ut.backends.run.hostfrontend",
        "ut.backends.run.inlineasm",
        "ut.backends.run.jit",
        "ut.backends.run.nativestack",
        "ut.backends.run.operators",
        "ut.backends.run.staticarrayfromslice",
        "ut.backends.run.staticarrays",
        "ut.backends.run.stringliterals",
        "ut.backends.run.structcopy",
        "ut.backends.run.structs",
        "ut.backends.run.templates",
        "ut.backends.run.tryjumps",
        "ut.backends.run.virtual_variadic",
        "ut.backends.call.func",
        "ut.backends.call.locals",
        "ut.backends.call.scope_",
        "ut.backends.call.loop",
        "ut.backends.call.compare",
        "ut.backends.call.arithmetic",
        "ut.backends.call.shifts",
        "ut.backends.call.compoundconversion",
        "ut.backends.call.floatingtointegral",
        "ut.backends.call.assign",
        "ut.backends.call.cast_",
        "ut.backends.call.discard",
        "ut.backends.call.pointers",
        "ut.backends.call.places",
        "ut.backends.call.ref_",
        "ut.backends.call.wrap",
        "ut.backends.call.inlining",
        "ut.backends.call.window",
        "ut.backends.call.windowtierup",
        "ut.backends.call.ffi",
        "ut.backends.call.intrinsics",
        "ut.backends.call.arrayoperations",
        "ut.backends.call.routing",
        "ut.backends.call.arrays",
        "ut.backends.call.rtPerf",
        "ut.backends.call.aa",
        "ut.backends.call.accessors",
        "ut.backends.call.leancalls",
        "ut.backends.call.nested",
        "ut.backends.call.control_flow",
        "ut.backends.call.exceptions",
        "ut.backends.call.invariant_",
        "ut.backends.eval.expressions.arithmetic",
        "ut.backends.interpreter.cost",
        "ut.backends.interpreter.classes",
        "ut.backends.interpreter.concurrency",
        "ut.backends.bytecode.concurrency",
        "ut.backends.bytecode.handlertable",
        "ut.backends.bytecode.jit",
        "ut.backends.concurrency",
        "ut.backends.bytecode.vm",
        "ut.backends.bytecode.relocation",
        "ut.backends.casts",
        "ut.backends.staticchain",
        "ut.backends.program",
        "ut.backends.threadstate",
        "ut.backends.flags",
        "ut.ffi.call",
        "ut.ffi.callback",
        "ut.ffi.aggregates",
        "ut.ffi.concurrency",
        "ut.ffi.cpp",
        "ut.ffi.plan",
        "ut.ffi.symbol",
        "ut.ffi.sysv",
        "ut.druntimelist",
        "ut.framestack",
        "ut.growingarray",
        "ut.cli",
        "ut.projectoptions",
        "ut.project",
        "ut.dub",
        "ut.bench.timing",
        "ut.bench.report",
        "ut.bench.oracle",
        "ut.repl.cli",
        "ut.repl.cell",
        "ut.repl.session",
        "ut.process",
        "ut.frontend.functions",
        "ut.frontend.checks",
        "ut.frontend.hostcompiler",
        "ut.frontends.fused",
    ))
        tests ~= allTestData!moduleName;
    return runSelectedTests(options, tests);
}

// A module-local @Serial still shares the heap with other test modules.
// Run forced library-unload scans before starting any guest worker, not
// after a parallel pass whose guest threads could still be ending. A test
// that changes the working directory of the process runs alone as well:
// the directory belongs to all threads.
// A test with the measures-process-heap tag compares the heap size of the
// whole process before and after a run, so any other running test disturbs it.
// A test with the requires-jit-code tag needs an idle JIT lock because
// tier-up can defer compilation when another test holds that lock.
// A test with the captures-stderr tag redirects fd 2, which belongs to the
// whole process.
private int runSelectedTests(
    Options options,
    in TestData[] tests,
) {
    if (options.exit)
        return runTests(options, tests);

    const forced = tests.filter!(test =>
        runsAlone(test)
        && isWantedTest(test, options.testsToRun)).array;
    if (forced.length == 0)
        return runTests(options, tests);

    auto serialOptions = options; // The forced pass needs a mutable worker count.
    serialOptions.numThreads = 1;
    const forcedStatus = runTests(serialOptions, forced);
    const remaining = tests.filter!(test =>
        !runsAlone(test)
        && isWantedTest(test, options.testsToRun)).array;
    return remaining.length == 0 ? forcedStatus
        : forcedStatus | runTests(options, remaining);
}

private bool runsAlone(in TestData test) {
    return test.tags.canFind("forced-finalizers")
        || test.tags.canFind("changes-working-directory")
        || test.tags.canFind("measures-process-heap")
        || test.tags.canFind("requires-jit-code")
        || test.tags.canFind("captures-stderr");
}
