module snakebite.driver.execution;


private:


public struct ExecutionReport {
    import core.time: Duration;
    import snakebite.backends.statistics: CompilationStatistics;

    public int status;
    // Everything from making the backend to the end of the program. The
    // durations below do not overlap and do not include compilation.
    public Duration latency;
    public Duration constructorDuration;
    public Duration moduleInfoDuration;
    // The unit tests and `main`.
    public Duration programDuration;
    public CompilationStatistics compilation;
}


public struct PreparationReport {
    import core.time: Duration;
    import snakebite.project.loading: Project;

    public Project project;
    // Finding out what to run the frontend on: `dub describe` for a dub
    // project, a directory scan otherwise.
    public Duration discovery;
    // The frontend itself: initialisation, parsing, semantic analysis.
    public Duration duration;
    public Duration imageDuration;
}


// What `PreparationReport.discovery` timed, for reports: dub itself for a
// dub project, a directory scan otherwise.
public string discoveryLabel(in PreparationReport report) {
    import snakebite.project.loading: isDubProject;

    return isDubProject(report.project.directory)
        ? "dub ovrhd"
        : "src scan";
}


// Runs `body` the way `dub test` runs the project: the frontend in the
// project directory, where dub builds, and the guest in the working
// directory of the recipe, or the project directory when it names none.
// Every front end that runs a project's code goes through here, and none
// chooses a directory. The directory is state of the whole process, so only
// a front end, never a function that a test calls on a thread, may set it.
// Paths of the caller become absolute first: they are relative to where the
// caller is. `body` gets the absolute project directory and a function that
// enters the working directory: it calls it before each run of the guest.
// `EndsProcess.yes` leaves the directory in place: the module destructors of
// the program run when the process ends and see the directory that its
// constructors and `main` saw.
public int runProject(
    in string projectDirectory,
    in string[] callerImportPaths,
    in string[] callerStringImportPaths,
    in string[] versions,
    in imported!"snakebite.project.loading".EndsProcess endsProcess,
    in int delegate(
        string,
        imported!"snakebite.project.dub".SourceSet,
        imported!"core.time".Duration,
        void delegate(),
    ) body,
) {
    import snakebite.project.loading: ProjectDirectory, sourceSet;
    import std.datetime.stopwatch: AutoStart, StopWatch;
    import std.algorithm.iteration: map;
    import std.array: array;
    import std.path: absolutePath;

    const directory = projectDirectory.absolutePath;
    const importPaths = callerImportPaths.map!(path => path.absolutePath).array;
    const stringImportPaths =
        callerStringImportPaths.map!(path => path.absolutePath).array;
    auto stopWatch = StopWatch(AutoStart.yes);
    auto sources = sourceSet(directory, importPaths, stringImportPaths, versions);
    const discovery = stopWatch.peek;
    scope entered = ProjectDirectory(
        directory,
        sources.runDirectory(directory),
        endsProcess,
    );
    return body(directory, sources, discovery, &entered.enterWorking);
}


// Does not change the working directory: `runProject` does.
public PreparationReport prepareProject(
    in string directory,
    in string[] importPaths = null,
    in string[] stringImportPaths = null,
    in bool nativeDependencies = true,
    in string[] versions = null,
    in imported!"snakebite.image.preparation".Optimise optimise
        = imported!"snakebite.image.preparation".Optimise.yes,
) {
    import snakebite.project.loading: sourceSet;
    import std.datetime.stopwatch: AutoStart, StopWatch;

    // Finding the sources is not frontend work (for a dub project it is the dub
    // library, which starts the compiler too) and once
    // counted as frontend time it inflated that number by up to half.
    auto stopWatch = StopWatch(AutoStart.yes);
    auto sources = sourceSet(directory, importPaths, stringImportPaths, versions);
    return prepareSources(
        directory, sources, stopWatch.peek, nativeDependencies, optimise,
    );
}


public PreparationReport prepareSources(
    in string directory,
    imported!"snakebite.project.dub".SourceSet sources,
    in imported!"core.time".Duration discovery,
    in bool nativeDependencies = true,
    in imported!"snakebite.image.preparation".Optimise optimise
        = imported!"snakebite.image.preparation".Optimise.yes,
) {
    import snakebite.project.dependencies: prepareDependencies;
    import std.datetime.stopwatch: AutoStart, StopWatch;

    auto stopWatch = StopWatch(AutoStart.yes);
    auto project = loadedProject(directory, sources, nativeDependencies);
    const frontendDuration = stopWatch.peek;
    stopWatch.reset;
    if (nativeDependencies)
        project.program.dependencyImage = prepareDependencies(
            project.directory, project.sources, project.program, optimise,
        );
    return PreparationReport(project, discovery, frontendDuration, stopWatch.peek);
}


// The frontend result of the project that `sources` describe, ready to run as
// a project.
public imported!"snakebite.project.loading".Project loadedProject(
    in string directory,
    imported!"snakebite.project.dub".SourceSet sources,
    in bool nativeDependencies,
) {
    import snakebite.frontend.compiler: Snippets, initialize;
    import snakebite.project.loading: loadProject;

    initialize(Snippets.no);
    return loadProject(directory, sources, nativeDependencies);
}


// Runs `program` with the arguments `hostArguments`, its name first. A
// program that is not a snippet runs its unit tests under the runner that
// `testHooks` hold: the ones of its dependency image, if it has one. A
// snippet is a program from the REPL or from a unit test of `sb`, which has
// no native equivalent: it runs its module constructors and `main` directly,
// with no unit tests.
public ExecutionReport executeBackend(
    in imported!"snakebite.backends".BackendName name,
    imported!"snakebite.backends".Program program,
    in string[] hostArguments,
    in imported!"snakebite.image.dependency".TestHooks testHooks,
    in bool collectGarbage = true,
    in bool endsProcess = false,
    in imported!"snakebite.backends.bytecode.jitsetting".JitSetting jit =
        imported!"snakebite.backends.bytecode.jitsetting".JitSetting.init,
    in bool isSnippet = false,
) {
    import snakebite.backends: makeBackend;
    import snakebite.image.dependency: attachRootEntries, DependencyImage;
    import std.datetime.stopwatch: AutoStart, StopWatch;

    import std.stdio: stdin, stdout, stderr;

    // Guest runners can replace thread-local streams. Host reports must
    // use the host's streams after execution, including exceptional exits.
    auto savedInput = stdin; // File references must remain mutable.
    auto savedOutput = stdout;
    auto savedError = stderr;
    scope(exit) {
        stdin = savedInput;
        stdout = savedOutput;
        stderr = savedError;
    }

    auto stopWatch = StopWatch(AutoStart.yes);
    DependencyImage* instance;
    if (program.dependencyImage !is null && program.dependencyImage.needsRootEntries) {
        instance = new DependencyImage;
        *instance = cast(DependencyImage) *program.dependencyImage;
        program.dependencyImage = instance;
    }
    auto backend = makeBackend(name, program, jit);
    import snakebite.backends.statistics: ExecutionClock;
    const running = ExecutionClock.start(backend.compilationStatistics);
    if (instance !is null)
        attachRootEntries(*instance, &backend.rootCallback);
    auto start = &backend.startData();
    return runStartData(
        *start,
        backend.compilationStatistics,
        running,
        stopWatch,
        instance is null ? testHooks : instance.testHooks,
        isSnippet,
        hostArguments,
        collectGarbage,
        endsProcess,
    );
}

// Compiles all of `program` and writes it to `path`; it runs nothing.
public void saveProgram(
    imported!"snakebite.backends".Program program,
    in string path,
    in imported!"snakebite.backends.bytecode.jitsetting".JitSetting jit,
) {
    import snakebite.backends.api: Owned;
    import snakebite.backends.bytecode: Bytecode;

    const recordsAddresses = true;
    auto backend = Owned!Bytecode(new Bytecode(program, jit, recordsAddresses));
    backend.save(path);
}


// Loads the program that the file `path` holds and runs it as
// `executeBackend` runs a compiled one: the same `runStartData`, on a
// `Program` and a `Runner` that the file fills instead of a compiler. The
// program gets `arguments`, its name first, and runs in the working
// directory of the process, as an executable does. The file names the
// dependency image of the program, if it has one.
public ExecutionReport executeLoaded(
    in string path,
    in string[] arguments,
    in imported!"snakebite.backends.bytecode.jitsetting".JitSetting jit,
) {
    import std.stdio: File;

    return runLoaded([File(path, "rb")], arguments, jit, &imagePathOfHeader);
}


// As `executeLoaded`, for the program files that the ninja run `built`
// wrote, in its working directory. The build names the dependency image.
public ExecutionReport executeBuilt(
    imported!"snakebite.build".NinjaRun built,
    in string[] arguments,
    in imported!"snakebite.backends.bytecode.jitsetting".JitSetting jit,
) {
    import snakebite.project.loading: EndsProcess, ProjectDirectory;

    scope entered = ProjectDirectory(
        built.workingDirectory,
        built.workingDirectory,
        EndsProcess.yes,
    );
    const imagePath = built.imagePath;
    return runLoaded(
        built.programs,
        arguments,
        jit,
        (in Header header) => imagePath,
        &built.rootFiles,
    );
}


private alias Header = imported!"snakebite.backends.bytecode.file".Header;


// The dependency image that a program file names, empty for none.
private string imagePathOfHeader(in Header header) {
    return header.imagePath;
}


// Runs the program of the open files `files`, each from its start.
// `imagePathOf` says where the dependency image of the program is.
private ExecutionReport runLoaded(ImagePathOf)(
    imported!"std.stdio".File[] files,
    in string[] arguments,
    in imported!"snakebite.backends.bytecode.jitsetting".JitSetting jit,
    ImagePathOf imagePathOf,
    imported!"snakebite.image.dependency".RootImageFiles* rootFiles = null,
) {
    import std.datetime.stopwatch: AutoStart, StopWatch;

    auto stopWatch = StopWatch(AutoStart.yes);
    auto loaded = loadFiles(files, jit, imagePathOf, rootFiles);
    if (rootFiles !is null)
        rootFiles.close;
    foreach (ref file; files)
        file.close;
    return runOnce(loaded, arguments, stopWatch);
}


// Runs `loaded` in the process that ends with it, and ends its runner.
// `latency` began before the program was made.
private ExecutionReport runOnce(
    LoadedProgram loaded,
    in string[] arguments,
    ref imported!"std.datetime.stopwatch".StopWatch latency,
) {
    import snakebite.backends.statistics: CompilationStatistics, ExecutionClock;
    import snakebite.image.dependency: testHooksOf;
    import std.stdio: stdin, stdout, stderr;

    scope(exit) loaded.runner.end;

    auto savedInput = stdin;
    auto savedOutput = stdout;
    auto savedError = stderr;
    scope(exit) {
        stdin = savedInput;
        stdout = savedOutput;
        stderr = savedError;
    }

    CompilationStatistics compilation;
    const running = ExecutionClock.start(compilation);
    const isSnippet = false;
    const collectGarbage = false;
    const endsProcess = true;
    return runStartData(
        loaded.program.startData,
        compilation,
        running,
        latency,
        loaded.image.testHooksOf,
        isSnippet,
        arguments,
        collectGarbage,
        endsProcess,
    );
}


// The program that the fused frontend made of a project, or none when the
// project is not valid D.
public struct FusedPreparation {
    import std.typecons: Nullable;

    public Nullable!LoadedProgram program;
    public PreparationReport report;
}


// A program whose imported modules have no error that dmd finds
// (`SavedCheck`): the constructor throws such an error, or the compile does
// when it finds a module that dmd did not check. So the error comes before
// each message about what the fused frontend does not have in that module.
public struct CheckedProgram {
    import core.time: Duration;
    import snakebite.backends.bytecode.jitsetting: JitSetting;
    import snakebite.image.dependency: DependencyImage;
    import snakebite.image.preparation: Optimise;
    import snakebite.project.dub: SourceSet;
    import snakebite.project.savedcheck: SavedCheck;
    import std.datetime.stopwatch: StopWatch;

    private string _directory;
    private SourceSet _sources;
    private const(string)[] _hostImportPaths;
    private SavedCheck _check;
    // Runs since the start of the check.
    private StopWatch _stopWatch;

    public this(in string directory, SourceSet sources) {
        import snakebite.frontend.hostcompiler: hostCompiler, hostImportPaths;
        import std.datetime.stopwatch: AutoStart;

        _stopWatch = StopWatch(AutoStart.yes);
        _directory = directory;
        _sources = sources;
        _hostImportPaths = hostCompiler.hostImportPaths;
        // As the dmd frontend loads the program (`prepareSources`).
        const nativeDependencies = true;
        _check = SavedCheck(
            directory,
            sources,
            _hostImportPaths,
            () => cast(void) loadedProject(
                directory,
                sources,
                nativeDependencies,
            ),
        );
        _check.ensure;
    }

    // Compiles the program with the fused frontend. The caller lets dmd print
    // the errors of the program.
    public FusedPreparation prepareFused(
        in Duration discovery,
        in JitSetting jit,
        in Optimise optimise,
    ) {
        import snakebite.frontends.fused.compile: compile;
        import snakebite.frontends.syntax.parser: Validity;
        import snakebite.frontends.stop: FusedStopException;
        import snakebite.project.dependencies: linksCode;
        import snakebite.project.loading: Project;
        import core.memory: GC;
        import std.datetime.stopwatch: AutoStart;

        try {
            // `auto`: it gets the two delegates.
            auto input = fusedInput(_directory, _sources, _hostImportPaths);
            input.onImportedFile = &_check.ensureModule;
            input.onMessage = &_check.ensureProgram;
            // The constructors of the dependencies can run when their image
            // loads, and a program that is not valid runs nothing: so the image
            // comes after the compile. A project with no code to link needs
            // none.
            const hasImage = _sources.linksCode;
            enum DependencyImage* noImage = null;
            // `auto`: the compile and the run change the program.
            auto made = newProgram(noImage, jit);
            scope(failure) made.runner.end;
            if (hasImage)
                made.program.expectImage;
            const validity = () {
                // The compile keeps almost all that it allocates until its end,
                // so a collection would cost time and give almost no memory
                // back. The program runs with the GC on.
                GC.disable;
                scope(exit) GC.enable;
                return compile(input, *made.program, *made.runner);
            }();
            // The report has the time of the image apart.
            _stopWatch.stop;
            const imageWatch = StopWatch(AutoStart.yes);
            FusedPreparation result;
            if (validity == Validity.valid) {
                if (hasImage)
                    addImage(made, optimise);
                result.program = made;
            } else
                made.runner.end;
            result.report = PreparationReport(
                Project(_directory, _sources),
                discovery,
                _stopWatch.peek,
                imageWatch.peek,
            );
            return result;
        } catch (FusedStopException exception) {
            // dmd prints the errors of a program that also has something that
            // the fused frontend does not have.
            _check.ensureProgram;
            throw exception;
        }
    }

    // Gives the compiled program `made` its dependency image.
    private void addImage(ref LoadedProgram made, in Optimise optimise) {
        import snakebite.frontends.rules.manglednames: moduleRecordSymbol;
        import snakebite.image.preparation: ImageSource;
        import snakebite.project.dependencies:
            decidesSymbols, prepareDependencies;

        // The compile stops at each function that no backend can execute, so
        // the program calls no instance that only the image can hold.
        const source = ImageSource.withNoInstance(
            defersStartup: made.program.startData.hasCEntryPoint,
            linkedSymbols: _sources.decidesSymbols
                ? made.program.linkedSymbols!moduleRecordSymbol
                : null,
        );
        made.image = prepareDependencies(_directory, _sources, source, optimise);
        made.program.useImage(made.image);
    }
}


// One in-memory D source module for `compileFused`.
public struct FusedSource {
    public string fileName;
    public string text;
}


// Compiles in-memory root modules `sources` directly through the fused
// frontend without `SavedCheck` (for in-process unit testing of the fused
// frontend; full driver checks use `CheckedProgram`), wired to a runner with
// `jit`. Returns null when the program is not valid D. Throws
// `NotImplementedException` or `RefusedException` when the fused frontend
// stops at compile time. Touches no working directory, so callers can run it
// in parallel; `pragma(msg)` invokes dmd under the frontend lock to print
// compile-time messages as dmd does.
public imported!"std.typecons".Nullable!LoadedProgram compileFused(
    in FusedSource[] sources,
    in imported!"snakebite.backends.bytecode.jitsetting".JitSetting jit,
    in string[] hostImportPaths,
) {
    import snakebite.frontends.fused.compile: compile;
    import snakebite.frontends.fused.modules: RootFile;
    import snakebite.frontends.syntax.parser: Validity;
    import snakebite.image.dependency: DependencyImage;
    import std.typecons: Nullable;

    // `auto`: root files and delegates are added to it.
    auto input = baseFusedInput(hostImportPaths);
    foreach (source; sources)
        input.roots ~= RootFile(source.fileName, source.fileName, source.text);
    const roots = input.roots;
    // Only host import paths are given here, with no unverified project import
    // paths, so imported library modules need no `SavedCheck`.
    input.onImportedFile = (string) {};
    bool printedMessages;
    input.onMessage = {
        if (printedMessages)
            return;
        printedMessages = true;
        printMessagesWithDmd(roots);
    };

    enum DependencyImage* noImage = null;
    // `auto`: the compile fills the program and the runner.
    auto made = newProgram(noImage, jit);
    scope(failure) made.runner.end;
    if (compile(input, *made.program, *made.runner) == Validity.invalid) {
        made.runner.end;
        return Nullable!LoadedProgram.init;
    }
    return Nullable!LoadedProgram(made);
}


// Runs dmd on the in-memory `roots` so `pragma(msg)` prints the exact same
// compile-time messages as dmd.
private void printMessagesWithDmd(
    in imported!"snakebite.frontends.fused.modules".RootFile[] roots,
) {
    import snakebite.frontend.compiler: initialize, parseSnippets, Snippets;
    import std.algorithm.iteration: map;
    import std.array: array;

    initialize(Snippets.yes);
    cast(void) parseSnippets(roots.map!(root => root.text).array);
}


// The host-defined part of a fused compile input: import paths and predefined
// version identifiers, with `unittest` enabled as in the dmd frontend.
private imported!"snakebite.frontends.fused.compile".Input baseFusedInput(
    in string[] hostImportPaths,
    in string[] importPaths = null,
) @safe pure {
    import snakebite.frontend.hostcompiler: hostCompiler;
    import snakebite.frontend.inlineasm: inlineAsmVersion;
    import snakebite.frontends.fused.compile: Input;
    import std.algorithm.iteration: filter;
    import std.array: array;

    const host = hostCompiler;
    Input input;
    // The order is the one that the dmd frontend has.
    input.importPaths = hostImportPaths ~ importPaths;
    // The unit tests of the program are on, as with the dmd frontend.
    input.versionIdentifiers = host.versionIdentifiers
        .filter!(identifier => identifier != inlineAsmVersion)
        .array ~ "unittest";
    input.libraryVersionIdentifiers = host.versionIdentifiers
        .filter!(identifier => identifier == inlineAsmVersion)
        .array;
    return input;
}


// What the fused frontend compiles for `sources`. Stops at an option of the
// compiler that changes what a program means and that this frontend does not
// have.
private imported!"snakebite.frontends.fused.compile".Input fusedInput(
    in string directory,
    imported!"snakebite.project.dub".SourceSet sources,
    in string[] hostImportPaths,
) {
    import snakebite.frontend.checks: Checks;
    import snakebite.frontend.compiler: checksOf, rootFileName;
    import snakebite.frontends.fused.modules: RootFile;
    import snakebite.frontends.stop: notImplemented;
    import std.algorithm.searching: canFind, startsWith;
    import std.conv: text;

    // Each has no effect on what a program means, or it is on already. dmd has
    // warnings only for the documentation of D source, which it makes for `-D`,
    // so `-w` refuses no program here. `-de` is not one of these: this frontend
    // does not find each deprecation.
    enum withNoEffect = [
        "-c", "-d", "-dw", "-fPIC", "-g", "-gf", "-gs", "-gx", "-inline",
        "-lowmem", "-O", "-unittest", "-v", "-vcolumns", "-verrors=0", "-w",
        "-wi",
    ];
    // The options for rules of D that are on already or for constructs that
    // this frontend stops at when the option changes their meaning.
    enum withKnownRules = [
        "-preview=bitfields", "-preview=dip25", "-preview=dtorfields",
        "-preview=fixAliasThis",
        "-preview=inclusiveincontracts", "-preview=intpromote",
        "-preview=shortenedMethods",
    ];
    enum versionOption = "-version=";
    enum debugOption = "-debug=";

    // `auto`: root files and options are added to it.
    auto input = baseFusedInput(hostImportPaths, sources.importPaths);
    foreach (path; sources.files) {
        const own = path in sources.sourceOverrides;
        input.roots ~= RootFile(
            path,
            rootFileName(path, sources.importPaths, directory),
            own is null ? null : *own,
        );
    }
    if (sources.stringImportPaths.length)
        notImplemented("a path for the files of `import(...)`");
    if (checksOf(sources.flags) != Checks())
        notImplemented("an option of the compiler for run-time checks");
    foreach (argument; sources.flags.compilerArguments) {
        if (argument.startsWith(versionOption))
            input.versionIdentifiers ~= argument[versionOption.length .. $];
        else if (argument.startsWith(debugOption))
            input.debugIdentifiers ~= argument[debugOption.length .. $];
        else if (argument == "-debug")
            input.isDebug = true;
        else if (argument == "-preview=dip1000")
            input.previews.dip1000 = true;
        else if (argument == "-revert=dip1000")
            input.previews.dip1000 = false;
        else if (argument == "-preview=dip1008")
            input.previews.dip1008 = true;
        // An argument for the linker is for the image.
        else if (!argument.startsWith("-L", "-Xcc=")
                && !withNoEffect.canFind(argument)
                && !withKnownRules.canFind(argument))
            notImplemented(text("the compiler option `", argument, "`"));
    }
    return input;
}


// Runs the program that `CheckedProgram.prepareFused` made, as `executeLoaded`
// runs one from a file.
public ExecutionReport executeFused(
    LoadedProgram program,
    in string[] arguments,
) {
    import std.datetime.stopwatch: AutoStart, StopWatch;

    // `auto`: the run reads it as a `ref`.
    auto stopWatch = StopWatch(AutoStart.yes);
    return runOnce(program, arguments, stopWatch);
}


// A program with no compiler: `loadProgramFile` read it, or the fused
// frontend made it. Its owner ends the runner (`Runner.end`) when the program
// has run.
public struct LoadedProgram {
    import snakebite.backends.bytecode.program: Program;
    import snakebite.backends.bytecode.runner: Runner;
    import snakebite.image.dependency: DependencyImage;

    // Null when the program runs on no dependency image.
    public const(DependencyImage)* image;
    public Program* program;
    public Runner* runner;
}


// Reads the program file `file`, from its start, into a new program wired to
// a new runner with `jit`. It does not change the working directory. The
// program runs on the dependency image that the file names, if it names one.
public LoadedProgram loadProgramFile(
    imported!"std.stdio".File file,
    in imported!"snakebite.backends.bytecode.jitsetting".JitSetting jit,
) {
    return loadFiles([file], jit, &imagePathOfHeader);
}


// Reads the program files `files`, each from its start, into one new
// program, as `loadParts` does.
private LoadedProgram loadFiles(ImagePathOf)(
    imported!"std.stdio".File[] files,
    in imported!"snakebite.backends.bytecode.jitsetting".JitSetting jit,
    ImagePathOf imagePathOf,
    in imported!"snakebite.image.dependency".RootImageFiles* rootFiles = null,
) {
    import std.algorithm.iteration: map;
    import std.array: array;
    import std.stdio: File;

    // Each file goes through a buffer of this size.
    enum bufferBytes = 64 * 1024;
    const sizes = files.map!programFileSize.array;
    // `auto`: the ranges are set in the loop below, and `loadParts` reads
    // them. The parts of a file go one after the other through its buffer.
    alias Parts = typeof(File.init.byChunk(new ubyte[1]));
    auto parts = new Parts[files.length];
    foreach (index, ref file; files)
        parts[index] = file.byChunk(new ubyte[bufferBytes]);
    return loadParts(parts, sizes, jit, imagePathOf, rootFiles);
}


// The number of bytes of the program file `file`.
private size_t programFileSize(imported!"std.stdio".File file) {
    import snakebite.failure.report: SnakebiteException;

    // `File.size` gives `ulong.max` for a file that cannot seek, such as a
    // pipe: the load checks each count against the size.
    const size = file.size;
    if (size == ulong.max)
        throw new SnakebiteException(
            "the program file has no size: it is not a file that can seek");
    static if (size_t.sizeof < ulong.sizeof)
        if (size > size_t.max)
            throw new SnakebiteException("the program file is too large");
    return cast(size_t) size;
}


// Reads the program file whose bytes are `contents` into a new program wired
// to a new runner with `jit`. It does not change the working directory.
public LoadedProgram loadProgramFile(
    const(ubyte)[] contents,
    in imported!"snakebite.backends.bytecode.jitsetting".JitSetting jit,
) {
    import std.range: only;

    return loadProgramFile(only(contents), contents.length, jit);
}


// Reads the program file of `size` bytes that the input range `parts` gives,
// part after part, into a new program wired to a new runner with `jit`. A
// part stays valid until the range is advanced. The program runs on the
// dependency image that the file names (`--save` writes it, as an executable
// names its libraries), or on none.
public LoadedProgram loadProgramFile(Parts)(
    Parts parts,
    in size_t size,
    in imported!"snakebite.backends.bytecode.jitsetting".JitSetting jit,
) {
    return loadParts([parts], [size], jit, &imagePathOfHeader);
}


// Reads the program files whose bytes the input ranges `parts` give, of
// `sizes` bytes, into one new program wired to a new runner with `jit`. The
// dependency image of the program is the one that `imagePathOf` gives for
// the header of the first file.
private LoadedProgram loadParts(Parts, ImagePathOf)(
    Parts[] parts,
    in size_t[] sizes,
    in imported!"snakebite.backends.bytecode.jitsetting".JitSetting jit,
    ImagePathOf imagePathOf,
    in imported!"snakebite.image.dependency".RootImageFiles* rootFiles = null,
) {
    import core.memory: GC;
    import snakebite.backends.bytecode.file: load, ProgramReader;
    import snakebite.failure.report: SnakebiteException;
    import snakebite.image.dependency: attachRootEntries, DependencyImage,
        loadImage;
    import snakebite.image.preparation: generatorKey;

    // The part that `next` gave stays valid until the next call.
    static struct Source {
        Parts parts;
        bool started;

        const(ubyte)[] next() {
            if (started)
                parts.popFront;
            started = true;
            return parts.empty ? null : parts.front;
        }
    }

    // A load starts no GC collection. The file gives the size of the memory
    // of the program, and the program keeps what the load takes, so a
    // collection would give back almost nothing. The GC collects when it
    // needs a new pool until its first collection has set its thresholds.
    GC.disable;
    scope(exit) GC.enable;
    // `auto` for both: each element is set in the loop below, and a reader
    // cannot be copied. Neither array grows: a reader keeps the address of
    // its source.
    auto sources = new Source[parts.length];
    auto readers = new ProgramReader[parts.length];
    Header first;
    foreach (index, ref reader; readers) {
        sources[index] = Source(parts[index]);
        reader = ProgramReader(&sources[index].next, sizes[index]);
        const header = reader.header;
        if (header.buildKey != generatorKey)
            throw new SnakebiteException(
                "the program file was written by another build of snakebite",
            );
        if (index == 0)
            first = header;
    }

    // On the GC heap, as the image of a compile is: the program and its call
    // plans and tables of thread-local variables refer to it until the
    // module destructors have run, after a run returns.
    DependencyImage* image;
    const imagePath = imagePathOf(first);
    if (imagePath.length) {
        image = new DependencyImage;
        *image = loadImage(imagePath, rootFiles);
    }
    auto loaded = newProgram(image, jit);
    scope(failure) loaded.runner.end;
    if (image !is null && image.needsRootEntries) {
        load(readers, *loaded.program, *loaded.runner, loaded.image,
            (scope complete) => attachRootEntries(
                *image, &loaded.program.rootCallback, complete, rootFiles,
            ));
        loaded.program.startData.dependencyModules = image.deferredModules;
    } else
        load(readers, *loaded.program, *loaded.runner, loaded.image);
    return loaded;
}


// An empty program on `image`, wired to a new runner with `jit`.
private LoadedProgram newProgram(
    const(imported!"snakebite.image.dependency".DependencyImage)* image,
    in imported!"snakebite.backends.bytecode.jitsetting".JitSetting jit,
) {
    import core.memory: GC;
    import snakebite.backends.bytecode.program: Program;
    import snakebite.backends.bytecode.runner: Runner, wire;

    // On the GC heap, as the backend of a compile is: the module destructors
    // run when the process ends, after a run returns, and callback entries
    // reach the program and the runner until then.
    // `wire` makes the runner in the memory that it gets here: `new` would
    // make one first, and a `Runner` has no default value.
    auto result = LoadedProgram(
        image,
        new Program(image),
        cast(Runner*) GC.calloc(Runner.sizeof),
    );
    wire(*result.program, *result.runner, jit);
    return result;
}


// Runs the program of `start` and reports on it. `running` began before the
// backend made `start`, and `latency` before the backend was made. It takes
// no backend: whatever made `start` and `compilation`, compiled or loaded,
// can call it. A program that is not a snippet runs its unit tests under the
// runner that `testHooks` hold. The function holds the `GuestModules.Entry`
// of `start` until it returns, as the runtime of a program with a C entry
// point ends with it.
ExecutionReport runStartData(
    ref imported!"snakebite.start.data".StartData start,
    ref const imported!"snakebite.backends.statistics".CompilationStatistics
        compilation,
    in imported!"snakebite.backends.statistics".ExecutionClock running,
    ref imported!"std.datetime.stopwatch".StopWatch latency,
    in imported!"snakebite.image.dependency".TestHooks testHooks,
    in bool isSnippet,
    in string[] hostArguments,
    in bool collectGarbage,
    in bool endsProcess,
) {
    import core.memory: GC;
    import snakebite.run.modules: GuestModules;
    import snakebite.run.program: run, StartupReport, runDruntimeMain;

    const entry = GuestModules.Entry(start, compilation);
    StartupReport startup;
    int status;
    // A program with a C `main` runs no unit tests either.
    if (isSnippet || start.hasCEntryPoint || start.betterC)
        status = run(start, compilation, hostArguments);
    else {
        startup = runDruntimeMain(
            start, compilation, testHooks, hostArguments, endsProcess);
        status = startup.status;
    }
    const programDuration = running.peek
        - startup.constructorDuration - startup.moduleInfoDuration;
    // Native objects can hold callback entries for guest destructors. Run
    // their finalizers while the backend and the frontend declarations that
    // those entries name are still alive.
    if (collectGarbage)
        GC.collect;
    return ExecutionReport(
        status,
        latency.peek,
        startup.constructorDuration,
        startup.moduleInfoDuration,
        programDuration,
        compilation,
    );
}
