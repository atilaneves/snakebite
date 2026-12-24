module snakebite.driver.cli;


private:


public struct Options {
    import snakebite.backends: BackendName;
    import snakebite.build: Build;

    import snakebite.driver.options: ProjectOptions;

    public ProjectOptions project;
    alias project this;
    public BackendName backend;
    public Frontend frontend;
    public string projectDirectory;
    public bool showHelp;
    public bool jitPerfMap;
    // Real `bin/sb` use keeps optimisation: a guest run pays the image's
    // run time, not just its build time. This flag trades that away for
    // faster image builds, for a caller that only checks behaviour.
    public bool noOptimiseImage;
    // The file that `--save` writes the compiled program to, or empty.
    public string save;
    // The file that `--load` reads the compiled program from, or empty.
    public string load;
    public Build build;
}


// What reads the D source of the program.
public enum Frontend {
    dmd,
    fused,
}


// `bin/sb`: run a project's unit tests and its `main` on one backend.
public int run(string[] args) {
    import snakebite.backends: BackendName;
    import snakebite.image.dependency: testHooksOf;
    import snakebite.image.preparation: Optimise;
    import snakebite.project.dub: fetchProject;
    import snakebite.driver.execution:
        CheckedProgram, executeBackend, executeBuilt, executeFused,
        executeLoaded, prepareFused, PreparationReport, prepareSources,
        runProject, saveProgram;
    import snakebite.failure.report: internalFailure;
    import snakebite.project.loading: EndsProcess;
    import snakebite.backends.bytecode.jitsetting: JitSetting;
    import snakebite.build: Build, buildProject, isCommand, runCommand;
    import snakebite.memory.gc: selectFrontendMemory;
    import std.file: exists, isDir;
    import std.path: absolutePath, baseName, buildNormalizedPath;
    import std.stdio: stderr, stdout, write;
    import std.typecons: nullable;

    if (isCommand(args))
        return failureReported(() => runCommand(args));
    const parsed = parseArgs(args);
    if (parsed.diagnostic.length)
        (parsed.status == 0 ? stdout : stderr)
            .write(parsed.diagnostic);
    if (parsed.status != 0 || parsed.options.showHelp)
        return parsed.status;
    return failureReported(() {
        if (parsed.options.load.length) {
            // Nothing was prepared: the report shows those phases as taking
            // no time.
            const report = executeLoaded(
                parsed.options.load,
                [parsed.options.load] ~ parsed.options.programArguments,
                JitSetting(
                    !parsed.options.noJit,
                    /*eager*/ false,
                    parsed.options.jitPerfMap,
                ),
            );
            _statistics = Statistics(true, PreparationReport.init, report);
            return report.status;
        }
        selectFrontendMemory(parsed.options.lowmem);
        // The project directory is where the compile runs: a relative path
        // of the caller must be absolute before that.
        const savePath = parsed.options.save.length
            ? parsed.options.save.absolutePath : "";
        string projectDirectory = parsed.options.projectDirectory;
        if (!projectDirectory.exists || !projectDirectory.isDir)
            projectDirectory = fetchProject(projectDirectory);
        if (parsed.options.build != Build.off) {
            const directory = projectDirectory.absolutePath.buildNormalizedPath;
            auto ninja = buildProject(directory, parsed.options.build);
            if (ninja.isNull)
                return 1;
            // `auto`: `executeBuilt` takes the run mutable, to close its
            // files.
            auto built = ninja.get;
            const report = executeBuilt(
                built,
                [directory.baseName] ~ parsed.options.programArguments,
                JitSetting(!parsed.options.noJit),
                built.imagePath,
            );
            _statistics = Statistics(
                true,
                PreparationReport.init,
                report,
                nullable(built.duration),
            );
            return report.status;
        }
        return runProject(
            projectDirectory,
            parsed.options.importPaths,
            parsed.options.stringImportPaths,
            parsed.options.versions,
            EndsProcess.yes,
            (directory, sources, discovery, enterWorkingDirectory) {
                const usesFused = parsed.options.frontend == Frontend.fused;
                if (usesFused) {
                    // `auto`: the sources in it go to a mutable parameter.
                    auto checked = CheckedProgram(directory, sources);
                    stopAtFrontendOption(parsed.options);
                    // `auto`: a run changes the program.
                    auto fused = prepareFused(
                        checked,
                        discovery,
                        JitSetting(!parsed.options.noJit),
                    );
                    if (!fused.program.isNull) {
                        enterWorkingDirectory();
                        const report = executeFused(
                            fused.program.get,
                            [directory.baseName]
                                ~ parsed.options.programArguments,
                        );
                        _statistics = Statistics(true, fused.report, report);
                        return report.status;
                    }
                }
                // After the fused frontend found that a program is not valid,
                // this throws the errors that dmd finds in it.
                auto preparation = prepareSources(
                    directory,
                    sources,
                    discovery,
                    parsed.options.backend != BackendName.ctfe,
                    parsed.options.noOptimiseImage ? Optimise.no : Optimise.yes,
                );
                if (usesFused)
                    internalFailure("the fused frontend refused a program "
                        ~ "that dmd accepts");
                if (savePath.length) {
                    saveProgram(
                        preparation.project.program,
                        savePath,
                        JitSetting(
                            !parsed.options.noJit,
                            /*eager*/ false,
                            parsed.options.jitPerfMap,
                        ),
                    );
                    return 0;
                }
                enterWorkingDirectory();
                const report = executeBackend(
                    parsed.options.backend,
                    preparation.project.program,
                    [preparation.project.directory.baseName]
                        ~ parsed.options.programArguments,
                    preparation.project.program.dependencyImage.testHooksOf,
                    collectGarbage: false,
                    endsProcess: true,
                    jit: JitSetting(
                        !parsed.options.noJit,
                        /*eager*/ false,
                        parsed.options.jitPerfMap,
                    ),
                );
                _statistics = Statistics(true, preparation, report);
                return report.status;
            },
        );
    });
}


// Ends the process with the "not implemented" message when `options` has an
// option that changes what the dmd frontend does: the fused frontend does not
// have these, and the program can give another result without them.
private void stopAtFrontendOption(in Options options) {
    import snakebite.frontends.syntax.source: notImplemented;

    if (options.importPaths.length)
        notImplemented("the option `--import-path`");
    if (options.stringImportPaths.length)
        notImplemented("the option `--string-import-path`");
    if (options.versions.length)
        notImplemented("the option `--version`");
    if (options.lowmem)
        notImplemented("the option `--lowmem`");
}


// The status of `work`, or 1 when it throws, after the message of what it
// threw.
private int failureReported(scope int delegate() work) {
    import std.stdio: stderr, write;

    try
        return work();
    catch (Exception exception) {
        stderr.write("snakebite: ", exception.msg, "\n");
        return 1;
    }
}


// The report comes after everything the program prints. The module
// destructors of the program run when the process ends, so the report waits
// for the destructors of the host, which run after the program's.
private struct Statistics {
    bool pending;
    imported!"snakebite.driver.execution".PreparationReport preparation;
    imported!"snakebite.driver.execution".ExecutionReport report;
    // The ninja run of `--build`, or null without one.
    NinjaDuration ninja;
}


// The duration of a ninja run, or null.
private alias NinjaDuration =
    imported!"std.typecons".Nullable!(imported!"core.time".Duration);


private __gshared Statistics _statistics;


shared static ~this() {
    if (_statistics.pending)
        printStatistics(_statistics.preparation, _statistics.report,
            _statistics.ninja);
}


private void printStatistics(
    in imported!"snakebite.driver.execution".PreparationReport preparation,
    in imported!"snakebite.driver.execution".ExecutionReport report,
    in NinjaDuration ninja,
) {
    import snakebite.driver.execution: discoveryLabel;
    import std.stdio: writefln;

    if (!ninja.isNull)
        writefln("%-20s %8.1f ms", "ninja run:", milliseconds(ninja.get));

    // Two one-off costs before any backend runs: finding out what to run
    // the frontend on, then the frontend itself.
    writefln(
        "%-20s %8.1f ms",
        discoveryLabel(preparation) ~ ":",
        milliseconds(preparation.discovery),
    );
    writefln(
        "%-20s %8.1f ms",
        "frontend time:",
        milliseconds(preparation.duration),
    );
    writefln(
        "%-20s %8.1f ms",
        "image time:",
        milliseconds(preparation.imageDuration),
    );
    // The backend's own cost. Each line below it is a part of it that no
    // other line includes, and `other` is the rest.
    const compile = report.compilation.duration;
    const other = report.latency - compile - report.moduleInfoDuration
        - report.constructorDuration - report.programDuration;
    writefln("%-20s %8.1f ms", "backend latency:", milliseconds(report.latency));
    if (report.compilation.hasCompiler)
        writefln("%-20s %8.1f ms", "  compile:", milliseconds(compile));
    writefln(
        "%-20s %8.1f ms",
        "  ModuleInfo:",
        milliseconds(report.moduleInfoDuration),
    );
    writefln(
        "%-20s %8.1f ms",
        "  module ctors:",
        milliseconds(report.constructorDuration),
    );
    writefln(
        "%-20s %8.1f ms",
        "  tests and main:",
        milliseconds(report.programDuration),
    );
    writefln("%-20s %8.1f ms", "  other:", milliseconds(other));
}


private double milliseconds(in imported!"core.time".Duration duration) {
    return duration.total!"hnsecs" / 10_000.0;
}


public struct CliResult {
    public int status;
    public string diagnostic;
    public Options options;
}


public CliResult parseArgs(string[] args) {
    import snakebite.backends: parseBackendName, validBackendNames;
    import snakebite.build: parseBuildName, validBuildNames;
    import snakebite.driver.options: backendOption, parseProjectOptions;
    import std.getopt: GetOptException;

    CliResult result;
    string backendName = "bytecode";
    string buildName = "off";
    string frontendName = "dmd";

    typeof(parseProjectOptions(args, result.options.project)) helpInfo;
    try {
        helpInfo = parseProjectOptions(
            args,
            result.options.project,
            backendOption(backendName).expand,
            "frontend", frontendHelp, &frontendName,
            "jit-perf-map", jitPerfMapHelp, &result.options.jitPerfMap,
            "no-optimise-image", "Build the dependency image without optimisation (faster build, slower run).",
                &result.options.noOptimiseImage,
            "save", saveHelp, &result.options.save,
            "load", loadHelp, &result.options.load,
            "build", buildHelp, &buildName,
        );
    } catch (GetOptException exception) {
        return CliResult(1, exception.msg);
    }

    if (helpInfo.helpWanted) {
        result.options.showHelp = true;
        result.diagnostic = helpText;
        return result;
    }

    if (!parseBackendName(backendName, result.options.backend))
        return CliResult(
            1,
            "unknown backend: " ~ backendName ~ "\n" ~
                "valid backends: " ~ validBackendNames,
        );

    if (!parseFrontendName(frontendName, result.options.frontend))
        return CliResult(
            1,
            "unknown frontend: " ~ frontendName ~ "\n" ~
                "valid frontends: " ~ validFrontendNames,
        );

    if (!parseBuildName(buildName, result.options.build))
        return CliResult(
            1,
            "unknown build mode: " ~ buildName ~ "\n" ~
                "valid build modes: " ~ validBuildNames,
        );

    if (const diagnostic = optionConflict(result.options, args.length))
        return CliResult(1, diagnostic ~ "\n" ~ helpText);

    if (result.options.load.length == 0)
        result.options.projectDirectory = args[1];
    if (const diagnostic = buildConflict(result.options))
        return CliResult(1, diagnostic ~ "\n" ~ helpText);
    return result;
}


// Sets `frontend` to the one that `name` spells, or returns false.
private bool parseFrontendName(in string name, out Frontend frontend) {
    import std.conv: text;
    import std.traits: EnumMembers;

    foreach (member; EnumMembers!Frontend)
        if (name == text(member)) {
            frontend = member;
            return true;
        }
    return false;
}


private enum validFrontendNames = {
    import std.array: join;

    return [__traits(allMembers, Frontend)].join(", ");
}();


// Why `--build` cannot build the project with these options, or null. The
// values of a compile come from the dub recipe (ADR-0021).
private string buildConflict(in Options options) {
    import snakebite.backends: BackendName;
    import snakebite.build: Build, buildName;
    import snakebite.project.loading: isDubProject;
    import std.file: exists, isDir;

    if (options.build == Build.off)
        return null;
    const option = "--build=" ~ buildName(options.build);
    if (options.save.length || options.load.length)
        return option ~ " cannot be used with --save or --load";
    if (options.lowmem)
        return option ~ " cannot be used with --lowmem: the values of "
            ~ "a build are fixed when build.ninja is made";
    if (options.backend != BackendName.bytecode)
        return option ~ " works with the bytecode backend only";
    if (options.importPaths.length || options.stringImportPaths.length
            || options.versions.length || options.noOptimiseImage
            || options.jitPerfMap)
        return option ~ " takes none of the options that change the "
            ~ "compile: they come from the dub recipe";
    const directory = options.projectDirectory;
    if (directory.exists && directory.isDir && !isDubProject(directory))
        return option ~ " needs a dub project: " ~ directory
            ~ " has no dub recipe";
    return null;
}


// Why the options cannot be used together, or null. A loaded program is
// already compiled, so the options that describe a compile have no meaning
// with `--load`, and only the bytecode backend has a compiled program to
// save or load.
private string optionConflict(in Options options, in size_t argumentCount) {
    import snakebite.backends: BackendName;
    import snakebite.build: Build;

    const saves = options.save.length != 0;
    const loads = options.load.length != 0;
    if (saves && loads)
        return "--save and --load cannot be used together";
    if ((saves || loads) && options.backend != BackendName.bytecode)
        return "--save and --load work with the bytecode backend only";
    if (options.frontend == Frontend.fused
            && (saves || loads || options.build != Build.off
                || options.jitPerfMap
                || options.backend != BackendName.bytecode))
        return "--frontend=fused only runs a program on the bytecode backend: "
            ~ "it takes no --save, --load, --build or --jit-perf-map";
    if (!loads)
        return argumentCount == 2 ? null : "expected one project directory";
    if (argumentCount != 1)
        return "--load takes no project directory";
    if (options.importPaths.length || options.stringImportPaths.length
            || options.versions.length || options.noOptimiseImage
            || options.lowmem)
        return "--load takes none of the options that describe a compile";
    return null;
}


private enum saveHelp = "Compile the program and write it to FILE; do not run it.";
private enum loadHelp = "Run the program that FILE holds; no project directory.";
private enum buildHelp = "MODE is one of "
    ~ imported!"snakebite.build".validBuildNames ~ " (default off). With a"
    ~ " mode other than off, ninja compiles the dub project, each of its"
    ~ " source files or each of its D packages when a file changed, and sb"
    ~ " loads the program.";

private enum frontendHelp = "What reads the D source: "
    ~ validFrontendNames ~ " (default dmd). fused runs a program of one file"
    ~ " and does not have all of D yet.";

private enum jitPerfMapHelp = "Write JIT symbols to /tmp/perf-<pid>.map.";

private enum helpText =
    "Usage: sb [options] <directory> [-- program arguments...]\n" ~
    "\n" ~
    "Run `main` of the D program in a project directory.\n" ~
    "The program is built with -unittest.\n" ~
    "Pass arguments after -- to the program (for example: -- -d).\n" ~
    "\n" ~
    "Options:\n" ~
    "  -b, --backend <name>      Select the backend (default: bytecode)\n" ~
    "                            valid: "
        ~ imported!"snakebite.backends".validBackendNames ~ "\n" ~
    "  --frontend=NAME           " ~ frontendHelp ~ "\n" ~
    "  -I, --import-path <path>  Add an import path for a bare directory\n" ~
    "  -J, --string-import-path <path>\n" ~
    "                            Add a string import path for a bare directory\n" ~
    "  --version=<identifier>    Define a version identifier (repeatable)\n" ~
    "  --no-optimise-image       Build the dependency image without\n" ~
    "                            optimisation (faster build, slower run)\n" ~
    "  --save=FILE               " ~ saveHelp ~ "\n" ~
    "  --load=FILE               " ~ loadHelp ~ "\n" ~
    "  --build=MODE              " ~ buildHelp ~ "\n" ~
    "  --lowmem                  "
        ~ imported!"snakebite.memory.gc".lowmemHelp ~ "\n" ~
    "  --no-jit                  "
        ~ imported!"snakebite.driver.options".noJitHelp ~ "\n" ~
    "  --jit-perf-map            " ~ jitPerfMapHelp ~ "\n" ~
    "  -h, --help                Show this help\n";
