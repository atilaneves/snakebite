module snakebite.project.dub;

private:

// Guest source facts and dependency preparation share one DUB description.
// Callers do not need its package records, target records, or cache format.
public struct DubDependencies {
    private string _directory;
    private imported!"snakebite.project.dubcache".DubDescription _description;
    private string[] _linkerFiles;

    private this(
        in string directory,
        imported!"snakebite.project.dubcache".DubDescription description,
        string[] linkerFiles,
    ) {
        _directory = directory;
        _description = description;
        _linkerFiles = linkerFiles;
    }

    public string identity() const {
        import snakebite.project.dubcache: toJson;

        return _directory.length ? toJson(_description).toString : null;
    }

    public void build() const {
        import snakebite.project.state: projectStateDirectory;

        if (_directory.length && _linkerFiles.length)
            buildDubDependencies(_directory, projectStateDirectory(_directory),
                _description, _linkerFiles);
    }

    public string[] inputs() const {
        return _directory.length ? dubInputs(_directory, _description) : null;
    }

    // The directory where Dub puts the native executable.
    public string executableDirectory() const @safe {
        import std.path: buildPath;

        if (!_directory.length)
            return null;
        const project = _description.project;
        if (const target = project.rootPackage in project.targetLookup) {
            const settings = project.targets[*target].buildSettings;
            return buildPath(_directory, settings.targetPath);
        }
        foreach (ref package_; project.packages)
            if (package_.name == project.rootPackage
                    && package_.configuration == project.configuration)
                return buildPath(package_.path, package_.targetPath);
        return _directory;
    }

    // The linker files that dub's build makes: the libraries of the targets.
    // The other linker files (a `.o`, a `.a` or a `.so` that a recipe names)
    // exist before the build.
    public string[] targets() const {
        import std.algorithm.iteration: filter;
        import std.algorithm.searching: canFind;
        import std.array: array;

        const artifacts = cacheArtifacts(_description.project).values;
        return _linkerFiles.filter!(file => artifacts.canFind(file)).array.dup;
    }
}


public struct SourceSet {
    import snakebite.frontend.compiler: FrontendFlags;

    public string[] files;
    public string[] importPaths;
    public string[] stringImportPaths;
    // The arguments of the native link, in the order of dub: the files that
    // the project names, then the flags. The libraries of the D dependencies
    // are not in it.
    public string[] linkerFlags;
    public FrontendFlags flags;
    public string[string] sourceOverrides;
    // The libraries of the D dependencies, which dub makes.
    public string[] linkerFiles;
    public DubDependencies dependencies;
    // Where `dub test` runs the test binary; empty when the recipe sets no
    // `workingDirectory`, and for a bare directory.
    public string workingDirectory;
    // A bare directory is built as `dmd -i` builds it, which compiles a C
    // module that a D module imports. A dub recipe names its C files in
    // `sourceFiles`, and dub does not compile one that it does not name.
    public bool importedCFilesAreRoots;

    // The directory where `dub test` runs the test binary of the project in
    // `projectDirectory`: the `workingDirectory` of the recipe, else the
    // project directory.
    public string runDirectory(in string projectDirectory) const {
        return workingDirectory.length ? workingDirectory : projectDirectory;
    }
}


public SourceSet dubSources(
    in string directory, in string[] versions = null,
) {
    return dubSources(
        directory,
        dubDescribeProject(directory, versions),
        resolvesLibraries: true,
    );
}


// The files and the directories whose change can change the build of the
// project of `description`, as reggae names them for its `build.ninja`: the
// recipe files and `dub.selections.json` of each package that exist, and the
// directory of each source file that the build compiles. `rootFiles` are the
// source files of the root package. A file that does not exist is no input.
public string[] dubBuildInputs(
    in imported!"snakebite.project.dubcache".DubDescription description,
    in string[] rootFiles,
) {
    import dub.description: SourceFileRole;
    import std.algorithm.iteration: filter, map, uniq;
    import std.algorithm.sorting: sort;
    import std.array: array;
    import std.file: exists;
    import std.path: buildNormalizedPath, buildPath, dirName;

    const project = description.project;
    string[] recipes;
    string[] sources = rootFiles.dup;
    foreach (package_; project.packages) {
        if (!package_.active)
            continue;
        foreach (name; ["dub.sdl", "dub.json", "package.json", "dub.selections.json"])
            recipes ~= buildPath(package_.path, name);
        if (package_.name == project.rootPackage)
            continue;
        foreach (file; package_.files)
            if (file.role == SourceFileRole.source && !file.path.isLinkerFile)
                sources ~= buildPath(package_.path, file.path);
    }
    return (recipes.filter!(path => path.exists).array
            ~ sources.map!dirName.array)
        .map!buildNormalizedPath.array.sort.uniq.array;
}


// A file of a recipe's `sourceFiles` that goes to the linker.
public bool isLinkerFile(in string path) @safe pure {
    import std.algorithm.searching: endsWith;

    return path.endsWith(".a", ".o", ".so") != 0;
}


public struct DubTestProduct {
    public string path;
    public string workingDirectory;
}


public DubTestProduct dubTestProduct(in string directory) {
    import std.path: buildPath;

    const settings = dubDescribeProject(directory).project.rootBuildSettings;
    if (settings.targetPath.length == 0 || settings.targetName.length == 0)
        throw new Exception(
            "dub describe did not say where the test binary of "
            ~ directory ~ " is");
    return DubTestProduct(buildPath(settings.targetPath, settings.targetName),
        settings.workingDirectory);
}


// The build settings of the root package, which dub merges from the
// dependencies that the root package is built with.
private imported!"dub.compilers.buildsettings".BuildSettings rootBuildSettings(
    in imported!"dub.description".ProjectDescription project,
) {
    return project.lookupTarget(project.rootPackage).buildSettings.dup;
}


// A package that is on disk is used as it is. The registry is asked only for
// a package that is not there, because `dub fetch` without a version always
// asks the registry for the latest one, over the network, even when the
// package is already on disk. `name@version` names exactly that version: a
// different cached version never stands in for it.
public string fetchProject(
    in string packageName,
    in string rootDirectory = ".",
    in imported!"std.typecons".Nullable!(imported!"dub.dub".SkipPackageSuppliers) suppliers
        = imported!"std.typecons".Nullable!(imported!"dub.dub".SkipPackageSuppliers).init,
) {
    import dub.dependency: PackageName, VersionRange;
    import dub.dub: Dub;
    import std.algorithm.searching: findSplit;

    auto parts = packageName.findSplit("@");
    if (parts[1].length == 0)
        parts = packageName.findSplit("=");
    const name = PackageName(parts[0]);
    const range = parts[1].length == 0 ? VersionRange.Any : VersionRange.fromString(parts[2]);

    silenceDubLog;
    auto dub = new Dub(rootDirectory, null, suppliers);
    auto package_ = dub.packageManager.getBestPackage(name, range);
    if (package_ is null)
        package_ = dub.fetch(name, range);
    return package_.path.toString;
}


public imported!"snakebite.project.dubcache".DubDescription dubDescribeProject(
    in string directory, in string[] versions = null,
) {
    import snakebite.image.preparation: defaultCompiler;
    import snakebite.project.dubcache: DubDescription, cachedDubDescription;

    return cachedDubDescription(directory, defaultCompiler, versions, {
        auto dub = loadedDub(directory);
        const binary = compilerBinary(directory, versions);
        ensureCompilerWrapper(binary);
        auto settings = platformSettings(dub, binary, versions);
        settings.buildType = "unittest";
        settings.config = "unittest";
        DubDescription description;
        description.versions = versions.dup;
        // dub's test runner configuration needs no `unittest` configuration
        // of the recipe; a project without a target to test has none.
        const testConfiguration = dub.project.addTestRunnerConfiguration(settings);
        if (testConfiguration.length) {
            description.requestedConfiguration = "unittest";
            settings.config = testConfiguration;
        } else {
            settings.buildType = "debug";
            settings.config = dub.project.getDefaultConfiguration(settings.platform);
            description.requestedConfiguration = settings.config;
        }
        description.project = dub.project.describe(settings);
        runPreBuildCommands(dub, settings, description.project);
        return description;
    });
}

// A dependency that is not on disk is fetched, as `dub test` does. When all
// dependencies are on disk, dub asks no package supplier.
private auto loadedDub(in string directory) {
    import dub.dub: Dub, UpgradeOptions;

    silenceDubLog;
    auto dub = new Dub(directory);
    dub.loadPackage;
    if (!dub.project.hasAllDependencies)
        dub.upgrade(UpgradeOptions.select);
    return dub;
}

private void silenceDubLog() {
    import dub.internal.logging: LogLevel, setLogLevel;

    setLogLevel(LogLevel.error);
}

// The platform is what the compiler reports, as in `dub describe`.
private auto platformSettings(
    imported!"dub.dub".Dub dub, in string compilerBinary, in string[] versions,
) {
    import dub.compilers.buildsettings: BuildOption;
    import dub.compilers.compiler: getCompiler;
    import dub.generators.generator: GeneratorSettings;
    import dub.internal.vibecompat.inet.path: NativePath;
    import snakebite.image.preparation: defaultCompiler;

    GeneratorSettings settings;
    settings.compiler = getCompiler(defaultCompiler);
    settings.platform = settings.compiler.determinePlatform(
        settings.buildSettings, compilerBinary, dub.defaultArchitecture);
    settings.buildSettings.options = BuildOption.none;
    settings.buildSettings.addVersions(versions);
    settings.cache = NativePath(dubCacheDirectory);
    return settings;
}

private string dubCacheDirectory() {
    import snakebite.project.dubcache: dubHomeDirectory;
    import std.path: buildPath;

    return buildPath(dubHomeDirectory, "cache");
}


// dub runs the pre-build commands of a project when its target is out of
// date, before it compiles. The front end reads the project without dub's
// build, so run the commands here, in the lambda that describes the project:
// the cache of the description keeps its record while its watched inputs are
// unchanged, and then the project is up to date and nothing runs. When the
// cache is stale or off, they run. dub runs the pre-generate commands itself
// when it describes the project, so they are not run here. The description
// and its file list are already read when the commands run: a file they write
// is there for the front end to import, but the description does not list it.
// They run in the root package directory, with the variables that dub gives
// them.
private void runPreBuildCommands(
    imported!"dub.dub".Dub dub,
    in imported!"dub.generators.generator".GeneratorSettings settings,
    in imported!"dub.description".ProjectDescription project,
) {
    import dub.generators.generator: CommandType, makeCommandEnvironmentVariables;
    import dub.project: processVars;
    import snakebite.failure.report: SnakebiteException;
    import std.conv: text;
    import std.process: Config, environment, executeShell;

    if (project.rootPackage !in project.targetLookup)
        return;
    const buildSettings = project.rootBuildSettings;
    if (buildSettings.preBuildCommands.length == 0)
        return;

    const package_ = dub.project.rootPackage;
    const variables = makeCommandEnvironmentVariables(
        CommandType.preBuild, package_, dub.project, settings, buildSettings);
    auto commandEnvironment = environment.toAA;
    foreach (layer; variables)
        foreach (name, value; layer)
            commandEnvironment[name] = value;
    const directory = package_.path.toString;
    foreach (command; processVars(
            dub.project, package_, settings, buildSettings.preBuildCommands,
            false, variables)) {
        const run = executeShell(command, commandEnvironment, Config.none,
            size_t.max, directory);
        if (run.status != 0)
            throw new SnakebiteException(text(
                "Pre-build command failed with exit code ", run.status, ": ",
                command, "\n", run.output));
    }
}


// Runs dub's build of the dependencies (`runDubBuild`) unless the record in
// `stateDirectory` shows that their inputs and libraries did not change.
public void buildDubDependencies(
    in string directory, in string stateDirectory,
    in imported!"snakebite.project.dubcache".DubDescription description,
    in string[] linkerFiles,
) {
    import std.algorithm: all;
    import std.file: exists, mkdirRecurse, readText, write;
    import std.path: buildPath;

    const statePath = buildPath(stateDirectory, "dub-dependencies");
    const fingerprint = dependencyFingerprint(directory, description);
    const before = fileFingerprint(linkerFiles);
    if (linkerFiles.all!exists && statePath.exists
            && statePath.readText == fingerprint ~ before)
        return;

    runDubBuild(directory, description, linkerFiles);
    stateDirectory.mkdirRecurse;
    statePath.write(fingerprint ~ fileFingerprint(linkerFiles));
}

// dub's build of the dependencies of the project in `directory`, which makes
// `linkerFiles`. Let dub decide which targets are stale, including the full
// dependency chain of static-library roots. The shared image needs position-
// independent archives, which both host compilers emit by default on the
// supported platform. The build must not add a PIC flag through `DFLAGS`:
// dub keys its build-cache artifacts by `DFLAGS` too, so a build with an
// environment that the description did not see produces artifacts at paths
// the description does not name. For the same reason the build gets the
// compiler binary of the description.
public void runDubBuild(
    in string directory,
    in imported!"snakebite.project.dubcache".DubDescription description,
    in string[] linkerFiles,
) {
    import snakebite.failure.report: SnakebiteException;
    import std.algorithm: all;
    import std.conv: text;
    import std.file: exists;

    const binary = compilerBinary(directory, description.versions);
    installCompilerWrapper(binary, description);
    auto dub = loadedDub(directory);
    auto settings = platformSettings(dub, binary, description.versions);
    settings.config = description.requestedConfiguration;
    settings.buildType = description.project.buildType;
    settings.buildDeep = true;

    // A build that succeeds is silent, as `dub test` is with its compiler
    // output kept; the output of a compiler that fails is in the error.
    string failedOutput;
    void keepFailure(int status, string output) {
        if (status != 0)
            failedOutput ~= output;
    }
    settings.compileCallback = &keepFailure;
    settings.linkCallback = &keepFailure;
    try
        dub.generateProject("build", settings);
    catch (Exception exception)
        throw new SnakebiteException(text(
            "Dub dependency build failed for ", description.project.rootPackage,
            ": ", exception.msg, "\n", failedOutput));
    if (!linkerFiles.all!exists)
        throw new SnakebiteException("Dub build did not produce all dependency libraries");
}

// dub keeps the compiler binary in the build identity of every target, so the
// description and the build have to name the same one. With ldc2 it is a
// script in the state directory of the project, at a place that depends only
// on what the description is made from. The script of a description is
// written when the build knows the description.
private string compilerBinary(in string directory, in string[] versions) {
    import snakebite.image.preparation: defaultCompiler;
    import snakebite.project.state: projectStateDirectory;
    import std.digest.sha: sha256Of;
    import std.digest: toHexString;
    import std.path: absolutePath, buildPath;
    import std.conv: text;

    if (defaultCompiler != "ldc2")
        return defaultCompiler;
    const key = text(versions.length, versions).sha256Of.toHexString.idup;
    return buildPath(projectStateDirectory(directory).absolutePath,
        "dub-compiler-" ~ key[0 .. 16], defaultCompiler);
}

// The description starts the compiler to learn its platform.
private void ensureCompilerWrapper(in string binary) {
    import snakebite.project.dubcache: DubDescription;
    import std.file: exists;

    if (!binary.exists)
        installCompilerWrapper(binary, DubDescription.init);
}

// Only the ldc2 binary is a script; dmd runs as it is.
private void installCompilerWrapper(
    in string binary, in imported!"snakebite.project.dubcache".DubDescription description,
) {
    import core.sys.posix.fcntl: O_CLOEXEC, O_CREAT, O_TRUNC, O_WRONLY, open;
    import core.sys.posix.unistd: close, write;
    import std.conv: octal;
    import std.exception: errnoEnforce;
    import std.file: mkdirRecurse, rename;
    import std.path: dirName, isAbsolute;
    import std.string: toStringz;
    import std.uuid: randomUUID;

    if (!binary.isAbsolute)
        return;
    const script = compilerWrapperScript(binary, description);
    binary.dirName.mkdirRecurse;
    // The file is closed before it gets its name, and no child process keeps
    // it open: a file that is open for writing cannot be started.
    const temporary = binary ~ "." ~ randomUUID.toString;
    const descriptor = open(temporary.toStringz,
        O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, octal!700);
    errnoEnforce(descriptor >= 0, temporary);
    const written = write(descriptor, script.ptr, script.length);
    const closed = close(descriptor);
    errnoEnforce(written == script.length && closed == 0, temporary);
    temporary.rename(binary);
}

// Keep dub's compiler identity and dependency cache paths. Only the root
// output gets translated flags; dependencies retain their own checks.
// A real build lets dub run its hooks and report every build failure. A
// script that has nothing to translate starts the compiler as it is.
private string compilerWrapperScript(
    in string binary, in imported!"snakebite.project.dubcache".DubDescription description,
) {
    import snakebite.image.preparation: defaultCompiler;
    import snakebite.frontend.checks: isCheckFlag, ldcArguments;
    import std.algorithm: canFind, startsWith;
    import std.json: JSONValue;
    import std.path: buildPath, dirName;
    import std.process: escapeShellCommand;
    import std.string: replace;

    enum passthrough = "#!/bin/bash\nexec " ~ defaultCompiler ~ " \"$@\"\n";
    const project = description.project;
    if (project.rootPackage !in project.targetLookup)
        return passthrough;
    const target = project.lookupTarget(project.rootPackage);
    const flags = target.buildSettings.dflags.dup;
    const translatedFlags = ldcArguments(flags);
    if (flags == translatedFlags)
        return passthrough;
    const output = target.cacheArtifactPath;
    string responseArgument(in string argument) {
        return argument.canFind(' ') || argument.canFind('\t') || argument.canFind('"')
            ? "\"" ~ argument.replace("\\", "\\\\").replace("\"", "\\\"") ~ "\""
            : argument;
    }
    string rewrite = "BEGIN {\n";
    foreach (flag; flags)
        rewrite ~= "remove[" ~ JSONValue(responseArgument(flag)).toString ~ "] = 1;\n";
    rewrite ~= "}\n!($0 in remove) { print }\nEND {\n";
    foreach (flag; translatedFlags)
        rewrite ~= "print " ~ JSONValue(responseArgument(flag)).toString ~ ";\n";
    rewrite ~= "}\n";
    string[] outputArguments;
    foreach (suffix; ["", ".o"])
        foreach (prefix; ["-of", "-of=", "--of="])
            outputArguments ~= ["-e", responseArgument(prefix ~ output ~ suffix)];
    string[] checkArguments;
    foreach (flag; flags)
        if (isCheckFlag(flag) || flag.startsWith("@"))
            checkArguments ~= ["-e", responseArgument(flag)];
    const directory = binary.dirName;
    return "#!/bin/bash\n"
        // dub serializes one argument per line in its compiler response
        // file. Replace those records, not the response-file grammar.
        ~ "for arg in \"$@\"; do\ncase \"$arg\" in @*)\nfile=${arg:1}\n"
        ~ "if grep -Fxq " ~ escapeShellCommand(outputArguments) ~ " -- \"$file\""
        ~ " && grep -Fxq " ~ escapeShellCommand(checkArguments) ~ " -- \"$file\"; then\n"
        ~ "temporary=$(mktemp " ~ escapeShellCommand([buildPath(directory, "arguments.XXXXXX")]) ~ ") || exit 1\n"
        ~ "trap 'rm -f -- \"$temporary\"' EXIT\nawk " ~ escapeShellCommand([rewrite])
        ~ " \"$file\" > \"$temporary\" || exit 1\n"
        ~ "args=()\nfor original in \"$@\"; do\n"
        ~ "if [[ $original == \"$arg\" ]]; then args+=(\"@$temporary\"); else args+=(\"$original\"); fi\ndone\n"
        ~ "ldc2 \"${args[@]}\"\nexit $?\nfi\n;;\nesac\ndone\n"
        ~ "root=false\nfor arg in \"$@\"; do\ncase \"$arg\" in\n"
        ~ escapeShellCommand(["-of" ~ output]) ~ "|"
        ~ escapeShellCommand(["-of=" ~ output]) ~ "|"
        ~ escapeShellCommand(["--of=" ~ output]) ~ "|"
        ~ escapeShellCommand(["-of" ~ output ~ ".o"]) ~ "|"
        ~ escapeShellCommand(["-of=" ~ output ~ ".o"]) ~ "|"
        ~ escapeShellCommand(["--of=" ~ output ~ ".o"])
        ~ ") root=true;;\nesac\ndone\n"
        ~ "if $root; then\nargs=(\"$@\")\nflags=(" ~ escapeShellCommand(flags) ~ ")\n"
        ~ "for ((i=0; i<=${#args[@]}-${#flags[@]}; ++i)); do\nmatch=true\n"
        ~ "for ((j=0; j<${#flags[@]}; ++j)); do\n"
        ~ "if [[ ${args[i+j]} != \"${flags[j]}\" ]]; then match=false; break; fi\ndone\n"
        ~ "if $match; then\nexec ldc2 \"${args[@]:0:i}\" "
        ~ escapeShellCommand(translatedFlags)
        ~ " \"${args[@]:i+${#flags[@]}}\"\nfi\ndone\nfi\nexec ldc2 \"$@\"\n";
}


// The full description provides dependency sources that the root's flat
// import-files list does not contain. Root source contents are excluded:
// editing a guest module must not cause another native build.
public string dependencyFingerprint(
    in string directory, in imported!"snakebite.project.dubcache".DubDescription description,
) {
    import snakebite.project.dubcache: toJson;
    import std.conv: text;
    import std.digest.sha: sha256Of;
    import std.digest: toHexString;
    import std.process: environment;
    import snakebite.image.preparation: defaultCompiler;

    return text("snakebite-dub-v3", defaultCompiler, __VERSION__,
        environment.get("DFLAGS", ""), environment.get("LFLAGS", ""),
        toJson(description).toString,
        fileFingerprint(dubInputs(directory, description))).sha256Of.toHexString.idup;
}


public string[] dubInputs(
    in string directory, in imported!"snakebite.project.dubcache".DubDescription description,
) {
    import dub.description: SourceFileRole;
    import std.path: buildPath;

    const project = description.project;
    string[] files = [buildPath(directory, "dub.selections.json")];
    foreach (package_; project.packages) {
        if (!package_.active)
            continue;
        files ~= [buildPath(package_.path, "dub.json"), buildPath(package_.path, "dub.sdl"),
            buildPath(package_.path, "dub.selections.json")];
        if (package_.name == project.rootPackage)
            continue;
        foreach (file; package_.files)
            with (SourceFileRole)
                if (file.role == source || file.role == import_
                        || file.role == stringImport)
                    files ~= buildPath(package_.path, file.path);
    }
    foreach (target; project.targets)
        files ~= target.buildSettings.extraDependencyFiles;
    return files;
}


private string fileFingerprint(in string[] files) {
    import std.digest.sha: sha256Of;
    import std.digest: toHexString;
    import std.file: exists, isFile, read;
    import std.conv: text;

    string result;
    foreach (file; files)
        result ~= text(file.length, ":", file, ":",
            file.exists && file.isFile ? read(file).sha256Of.toHexString.idup : "missing");
    return result.sha256Of.toHexString.idup;
}


public SourceSet dubSources(
    in string directory,
    imported!"snakebite.project.dubcache".DubDescription description,
    in bool resolvesLibraries = false,
) {
    import snakebite.frontend.compiler: FrontendFlags;
    import std.algorithm.iteration: filter, map;
    import std.algorithm.searching: canFind, startsWith;
    import std.array: array;
    import std.conv: text;
    import dub.compilers.buildsettings:
        BuildOption, BuildSettings, TargetType;
    import dub.compilers.utils: resolveLibs;
    import dub.platform: BuildPlatform;
    import dub.description: SourceFileRole;
    import std.path: buildNormalizedPath, buildPath;
    import std.traits: EnumMembers;

    const project = description.project;
    const packageSettings = project.rootPackage in project.targetLookup;
    BuildSettings settings;
    string[] options;
    if (packageSettings) {
        settings = project.rootBuildSettings;
        static foreach (option; EnumMembers!BuildOption)
            static if (option != BuildOption.none)
                if (settings.options.values & option)
                    options ~= text(option);
    } else {
        foreach (package_; project.packages)
            if (package_.name == project.rootPackage
                    && package_.configuration == project.configuration) {
                settings.dflags = package_.dflags.dup;
                settings.lflags = package_.lflags.dup;
                settings.libs = package_.libs.dup;
                settings.versions = package_.versions.dup;
                settings.debugVersions = package_.debugVersions.dup;
                options = package_.options.map!(option => text(option)).array;
            }
    }

    // Without a target, the files and paths of the active packages are all
    // that dub describes.
    string[] sourceFiles = settings.sourceFiles.dup;
    string[] importPaths = settings.importPaths.dup;
    string[] stringImportPaths = settings.stringImportPaths.dup;
    if (!packageSettings)
        foreach (package_; project.packages) {
            if (!package_.active)
                continue;
            importPaths ~= package_.importPaths.map!(path => buildPath(package_.path, path)).array;
            stringImportPaths ~= package_.stringImportPaths
                .map!(path => buildPath(package_.path, path)).array;
            if (package_.name != project.rootPackage)
                continue;
            foreach (file; package_.files)
                if (file.role == SourceFileRole.source)
                    sourceFiles ~= buildPath(package_.path, file.path);
        }
    const files = sourceFiles.filter!(path => !path.isLinkerFile).array;
    // dub names each dependency by the copy it leaves in the package's
    // target path, and whichever compiler built that package last owns the
    // copy (issue #401). The artifact in dub's build cache is keyed by
    // compiler and build settings, so that is what the image links.
    const artifacts = cacheArtifacts(project);
    const allLinkerFiles = settings.linkerFiles
        ~ sourceFiles.filter!(isLinkerFile).array;
    bool isArtifact(in string file) {
        return (file.buildNormalizedPath in artifacts) !is null;
    }
    const dependencyLibraries = allLinkerFiles
        .filter!isArtifact
        .map!(file => artifacts[file.buildNormalizedPath])
        .array;
    string[] otherFiles;
    foreach (file; allLinkerFiles)
        // Two times the same object file defines its symbols two times.
        if (!isArtifact(file) && !otherFiles.canFind(file))
            otherFiles ~= file;

    if (files.length == 0)
        throw new Exception(text("dub describe found no sources in ", directory));

    string[] compilerArguments = settings.dflags.dup;
    compilerArguments ~= settings.versions
        .map!(version_ => "-version=" ~ version_)
        .array;
    compilerArguments ~= settings.debugVersions
        .map!(debugVersion => "-debug=" ~ debugVersion)
        .array;
    compilerArguments ~= options
        .map!(dmdFlagsForOption)
        .filter!(flag => flag.length > 0)
        .array;

    import snakebite.frontend.checks: expandedCompilerArguments;

    if (resolvesLibraries) {
        // DUB uses pkg-config for an executable. Its resolver sorts the array
        // of library names in place, so keep the description's order.
        settings.targetType = TargetType.executable;
        settings.libs = settings.libs.dup;
        // The resolver reads the platform only for a library target.
        const BuildPlatform platform;
        settings.resolveLibs(platform);
    }
    const flags = settings.lflags.filter!(flag => flag.length > 0).array
        ~ settings.libs.map!(library => "-l" ~ library).array;
    const linkerFlags = otherFiles ~ flags.map!(flag => "-L" ~ flag).array
        ~ settings.dflags.filter!(flag => flag.startsWith("-L", "-Xcc=")).array;

    auto sources = SourceSet(
        files.dup,
        importPaths.dup,
        stringImportPaths.dup,
        linkerFlags.dup,
        FrontendFlags(expandedCompilerArguments(compilerArguments)),
        null,
        dependencyLibraries.dup,
        DubDependencies(
            directory, description, (dependencyLibraries ~ otherFiles).dup,
        ),
    );
    // dub describe makes the directory absolute and leaves it empty when
    // the recipe names none.
    sources.workingDirectory = settings.workingDirectory;
    return sources;
}


// Each target's build-cache artifact, keyed by the path of the copy dub
// makes of it in the package's target path.
private string[string] cacheArtifacts(
    in imported!"dub.description".ProjectDescription project,
) {
    import std.path: baseName, buildNormalizedPath;

    string[string] packagePaths;
    foreach (package_; project.packages)
        packagePaths[package_.name] = package_.path;
    string[string] artifacts;
    foreach (target; project.targets) {
        const copy = buildNormalizedPath(
            packagePaths[target.rootPackage],
            target.buildSettings.targetPath, target.cacheArtifactPath.baseName);
        artifacts[copy] = target.cacheArtifactPath;
    }
    return artifacts;
}


private string dmdFlagsForOption(in string option) {
    switch (option) {
        case "debugMode": return "-debug";
        case "releaseMode": return "-release";
        case "coverage": return "-cov";
        case "coverageCTFE": return "-cov=ctfe";
        case "debugInfo": return "-g";
        case "debugInfoC": return "-g";
        case "alwaysStackFrame": return "-gs";
        case "stackStomping": return "-gx";
        case "inline": return "-inline";
        case "noBoundsCheck": return "-noboundscheck";
        case "optimize": return "-O";
        case "profile": return "-profile";
        case "unittests": return "-unittest";
        case "verbose": return "-v";
        case "ignoreUnknownPragmas": return "-ignore";
        case "syntaxOnly": return "-o-";
        case "warnings": return "-wi";
        case "warningsAsErrors": return "-w";
        case "ignoreDeprecations": return "-d";
        case "deprecationWarnings": return "-dw";
        case "deprecationErrors": return "-de";
        case "property": return "-property";
        case "profileGC": return "-profile=gc";
        case "betterC": return "-betterC";
        case "lowmem": return "-lowmem";
        case "color": return "-color";
        default: return null;
    }
}
