// Benchmark harness for snakebite backends. Point it at a benchmark - a name
// under `examples/`, like `ct-easy`, or a path to any other project - and it
// runs the backends that benchmark declares in its `bench.backends` file
// (dmd, bytecode, and interpreter if it has none), which `--backend` and
// `--exclude` still override. The frontend parses and semantically analyses
// the project once, reported as `frontend` in the header so it never pollutes
// per-backend numbers. Each backend then runs the whole program through
// `Backend.run` - the backend does whatever compiled D would do, the
// harness never collects or runs tests itself - and the table reports the
// verdict, run-time statistics, the backend's own compile time (for
// backends that have a compile step) and peak resident memory. A `dmd`
// row (bench.oracle) benchmarks the real workflow as subprocesses, its
// cells split the same way and its own per-cycle frontend and overhead
// reported under the table, and doubles as the correctness oracle.
module bench.benchmark;


import bench.report: BackendReport;
import core.time: Duration;
import snakebite.driver.options: ProjectOptions;


struct Options {
    uint runs = 10;
    uint warmup = 1;
    string[] backends;
    string[] excluded;
    string[] declared;          // what the benchmark itself asks for
    ProjectOptions project;
    alias project this;
    string projectDirectory;
    bool helpWanted;
}

public int run(string[] args) {
    import bench.report: printTable;
    import std.stdio: stderr, writeln;
    import snakebite.driver.execution:
        PreparationReport, prepareSources, runProject;
    import snakebite.project.loading: EndsProcess;
    import snakebite.memory.gc: selectFrontendMemory;

    Options options;
    try
        options = parseOptions(args);
    catch (Exception exception) {
        stderr.writeln(exception.msg);
        return 1;
    }

    if (options.helpWanted)
        return 0;
    selectFrontendMemory(options.lowmem);

    if (const error = validate(options)) {
        stderr.writeln(error);
        return 1;
    }

    PreparationReport preparation;
    BackendReport[] reports;
    try {
        runProject(
            options.projectDirectory,
            options.importPaths,
            options.stringImportPaths,
            options.versions,
            EndsProcess.no,
            (directory, sources, discovery, enterWorkingDirectory) {
                preparation = prepareSources(
                    directory,
                    sources,
                    discovery,
                    selected(options, "interpreter")
                        || selected(options, "bytecode"),
                );
                reports = benchmarkAll(
                    preparation.project, options, enterWorkingDirectory,
                );
                return 0;
            },
        );
        foreach (ref report; reports)
            if (!report.isOracle)
                measureMemory(report, options);
    } catch (Exception exception) {
        stderr.writeln(exception.msg);
        return 1;
    }

    writeln(headerLine(preparation, options));
    writeln;
    printTable(reports);

    // A failing backend fails the process: build/ci.sh runs the bench as a
    // smoke test, and an exit status of 0 next to a FAIL row once let a
    // real regression through unreported.
    import std.algorithm.searching: all;
    return reports.all!(report => report.passed) ? 0 : 1;
}

private Options parseOptions(string[] args) {
    import snakebite.driver.options: parseProjectOptions;
    import std.getopt: defaultGetoptPrinter;

    Options options;
    auto result = parseProjectOptions(
        args,
        options.project,
        "runs|r", "How many measured runs (default 10).", &options.runs,
        "warmup|w", "How many warmup runs (default 1).", &options.warmup,
        "backend|b", "Benchmark only this backend; repeatable (default: "
        ~ "what the benchmark declares, else dmd, bytecode, and interpreter).",
        &options.backends,
        "exclude|e", "Do not benchmark this backend; repeatable. Applies "
        ~ "after --backend.", &options.excluded,
    );

    if (result.helpWanted) {
        defaultGetoptPrinter(
            "usage: bench [options] [benchmark] [-- program arguments...]\n\n"
            ~ "A benchmark is a name under examples/ (default "
            ~ defaultBenchmark ~ "), a project directory, or a Dub package.",
            result.options,
        );
        options.helpWanted = true;
        return options;
    }

    options.projectDirectory =
        projectDirectory(args.length > 1 ? args[1] : defaultBenchmark);
    options.declared = declaredBackends(options.projectDirectory);
    if (options.declared is null)
        options.declared = ["dmd", "bytecode", "interpreter"];

    return options;
}

// A benchmark name first means a directory under `examples/`, then an
// existing directory, then a package fetched from the Dub registry.
private string projectDirectory(in string nameOrPath) {
    import std.array: join;
    import std.conv: text;
    import std.file: exists, isDir;
    import std.path: absolutePath, buildNormalizedPath;

    const candidate = buildNormalizedPath(examplesDirectory, nameOrPath);
    if (candidate.exists && candidate.isDir)
        return candidate;

    if (nameOrPath.exists && nameOrPath.isDir)
        return nameOrPath.absolutePath.buildNormalizedPath;

    import snakebite.project.dub: fetchProject;
    try
        return fetchProject(nameOrPath);
    catch (Exception exception)
        throw new Exception(text(
            "unknown benchmark `", nameOrPath, "`; known: ",
            benchmarkNames.join(", "), "\n", exception.msg,
        ));
}

// Not every benchmark suits every backend - a backend that cannot run one
// yet would only ever report FAIL there. Each benchmark says which backends
// to run in a `bench.backends` file, one name per line, `#` comments and
// blank lines ignored. No file means dmd, bytecode, and interpreter.
private string[] declaredBackends(in string directory) {
    import std.algorithm.iteration: filter, map, splitter;
    import std.algorithm.searching: canFind, startsWith;
    import std.array: array, join;
    import std.conv: text;
    import std.file: exists, readText;
    import std.path: buildPath;
    import std.string: strip;

    const file = buildPath(directory, backendsFileName);
    if (!file.exists)
        return null;

    // `const` would not convert back to the mutable `string[]` returned.
    auto names = file
        .readText
        .splitter('\n')
        .map!strip
        .filter!(line => line.length && !line.startsWith("#"))
        .array;

    foreach (name; names)
        if (!knownBackendNames.canFind(name))
            throw new Exception(text(
                file, ": unknown backend `", name, "`; known: ",
                knownBackendNames.join(", "),
            ));

    return names;
}

private enum backendsFileName = "bench.backends";

private string validate(in Options options) {
    import std.algorithm.searching: canFind;
    import std.array: join;
    import std.conv: text;

    if (options.runs == 0)
        return "need at least one measured run";

    foreach (name; options.backends ~ options.excluded)
        if (!knownBackendNames.canFind(name))
            return text(
                "unknown backend `", name, "`; known: ",
                knownBackendNames.join(", "),
            );

    if (!knownBackendNames.canFind!(name => selected(options, name)))
        return "no backends left to benchmark";

    return null;
}

private BackendReport[] benchmarkAll(
    imported!"snakebite.project.loading".Project project,
    in Options options,
    in void delegate() enterWorkingDirectory,
) {
    import bench.oracle: oracleName, oracleReport;
    import snakebite.backends: Backends, backendIdentity;
    import std.path: baseName;

    BackendReport[] reports;
    static foreach (BackendType; Backends)
        if (selected(options, backendName!BackendType)) {
            reports ~= benchmark(
                backendName!BackendType,
                backendIdentity!BackendType,
                project.program,
                options.warmup,
                options.runs,
                enterWorkingDirectory,
                [project.directory.baseName] ~ options.programArguments,
                imported!"snakebite.backends.bytecode.jitsetting".JitSetting(
                    !options.noJit),
            );
        }

    if (selected(options, oracleName))
        reports ~= oracleReport(
            project.sources,
            project.directory,
            options.warmup,
            options.runs,
            options.programArguments,
        );

    return reports;
}

private bool selected(in Options options, in string name) {
    import std.algorithm.searching: canFind;

    if (options.excluded.canFind(name))
        return false;

    // `--backend` overrides what the benchmark declares; both filter down
    // from every known backend, so an empty list means all of them.
    const wanted = options.backends.length ? options.backends : options.declared;
    return wanted.length == 0 || wanted.canFind(name);
}

// `arguments` are the arguments of the program, its name first. `isSnippet`
// is as for `executeBackend`.
public BackendReport benchmark(
    in string name,
    in imported!"snakebite.backends".BackendName backendName_,
    imported!"snakebite.backends".Program program,
    in uint warmup,
    in uint runs,
    in void delegate() enterWorkingDirectory,
    in string[] arguments,
    in imported!"snakebite.backends.bytecode.jitsetting".JitSetting jit =
        imported!"snakebite.backends.bytecode.jitsetting".JitSetting.init,
    in bool isSnippet = false,
) {
    import bench.capture: captureStdout;
    import bench.report: timingStatistics, updateTestCounts;
    import snakebite.driver.execution: executeBackend, ExecutionReport;
    import snakebite.image.dependency: testHooksOf;

    BackendReport report;
    report.name = name;
    report.passed = true;

    // A failing backend's diagnostics go to stderr, repeated over warmup +
    // measured runs. Noisy, but silencing them left failures with no
    // explanation at all; the noise is the lesser evil.
    Duration[] times;
    Duration[] compileTimes;
    foreach (round; 0 .. warmup + runs) {
        // Each round throws away a whole backend's worth of garbage in this
        // same long-lived process. Left where it falls, that garbage
        // accumulates until the GC's own threshold trips mid-round, and
        // whichever round that lands on pays for every prior round's
        // litter - turning a stop-the-world pause into that round's
        // reported run/compile time instead of a steady per-round cost.
        // Collecting up front, before the timer starts, resets every round
        // to the same clean heap so a collection - if this round's own
        // allocation needs one - happens on every round alike rather than
        // on an unlucky one in ten.
        import core.memory: GC;
        GC.collect();

        if (enterWorkingDirectory !is null)
            enterWorkingDirectory();
        ExecutionReport execution;
        const result = captureStdout(() {
            execution = executeBackend(
                backendName_,
                program,
                arguments,
                program.dependencyImage.testHooksOf,
                jit: jit,
                isSnippet: isSnippet,
            );
            return execution.status;
        });
        const compilation = execution.compilation;
        report.hasCompile = report.hasCompile || compilation.hasCompiler;
        if (round >= warmup) {
            report.passed = report.passed && result.status == 0;
            times ~= execution.latency;
            if (compilation.hasCompiler)
                compileTimes ~= compilation.duration;
            report.updateTestCounts(result.output);
        }
    }

    report.runTime = timingStatistics(times);
    if (report.hasCompile)
        report.compileTime = timingStatistics(compileTimes);

    return report;
}

private enum backendName(BackendType) =
    imported!"std.uni".toLower(BackendType.stringof);

private enum knownBackendNames = () {
    import snakebite.backends: Backends;
    import bench.oracle: oracleName;

    string[] names;
    static foreach (BackendType; Backends)
        names ~= backendName!BackendType;
    names ~= oracleName;
    return names;
}();

private string headerLine(
    in imported!"snakebite.driver.execution".PreparationReport preparation,
    in Options options,
) {
    import bench.report: milliseconds;
    import snakebite.driver.execution: discoveryLabel;
    import std.conv: text;
    import std.path: baseName;

    // Both one-off costs a user pays before any backend runs: finding out
    // what to run the frontend on, then the frontend itself.
    return text(
        preparation.project.directory.baseName,
        "   ", discoveryLabel(preparation), " ",
        milliseconds(preparation.discovery),
        "   frontend ", milliseconds(preparation.duration),
        "   dep img ", milliseconds(preparation.imageDuration),
        "   ", hostCompiler,
        "   ", options.warmup, "+", options.runs, " runs",
    );
}

// The compiler that built this binary, and thereby the backends: the numbers
// mean little without knowing whether the backends were optimised.
private string hostCompiler() {
    import std.conv: text;

    version (LDC)
        enum compiler = "LDC";
    else version (DigitalMars)
        enum compiler = "DMD";
    else version (GNU)
        enum compiler = "GDC";
    else
        enum compiler = "D";

    version (D_Optimized)
        enum flags = " -O";
    else
        enum flags = "";

    return text(compiler, " ", __VERSION__, flags);
}

private enum defaultBenchmark = "ct-easy";

private string examplesDirectory() {
    import std.file: thisExePath;
    import std.path: buildNormalizedPath, dirName;

    return thisExePath.dirName.buildNormalizedPath("..", "examples");
}

private string[] benchmarkNames() {
    import std.algorithm.iteration: filter, map;
    import std.algorithm.sorting: sort;
    import std.array: array;
    import std.file: dirEntries, SpanMode;
    import std.path: baseName;

    return examplesDirectory
        .dirEntries(SpanMode.shallow)
        .filter!(entry => entry.isDir)
        .map!(entry => entry.name.baseName)
        .array
        .sort
        .release;
}

// Measure once outside the timing loop. A fresh process cannot retain
// allocations from earlier rounds or from another backend.
private void measureMemory(ref BackendReport report, in Options options) {
    import bench.capture: captureProcess;
    import std.file: thisExePath;
    import std.stdio: stderr;

    string[] command = [thisExePath, "--memory-run", "--backend", report.name];
    foreach (path; options.importPaths)
        command ~= ["--import-path", path];
    foreach (path; options.stringImportPaths)
        command ~= ["--string-import-path", path];
    foreach (identifier; options.versions)
        command ~= ["--version", identifier];
    if (options.lowmem)
        command ~= "--lowmem";
    if (options.noJit)
        command ~= "--no-jit";
    command ~= options.projectDirectory;
    command ~= "--" ~ options.programArguments;

    const sample = captureProcess(command);
    report.ramBytes = sample.ramBytes;
    if (sample.status != 0) {
        report.passed = false;
        stderr.writeln(report.name, " memory run failed:\n",
            sample.stderr_, sample.stdout_);
    }
}
