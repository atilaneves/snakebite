module snakebite.image.preparation;


private:


import snakebite.failure.report: internalFailure;
import snakebite.image.dependency: DependencyImage, loadImage;
import snakebite.host.files: replaceFile;
import snakebite.host.runtimeentry: RuntimeEntry;


// Whether the image build spends time on compiler optimisation. Real
// `bin/sb` use keeps it on: a guest run pays the image's run time, not
// just its build time. A test that only checks behaviour pays build time
// on every run and gets nothing back from optimisation, so it turns this
// off. DMD and LDC each map the intent to their own flags below.
public alias Optimise = imported!"std.typecons".Flag!"optimise";


// Builds and loads the image of the image source `source` with the build
// `build`. `inputs` lists every imported source or other file that the
// caller supplies, so edits invalidate the cache. The compiler installation is
// assumed immutable at a given path and version. No shell interprets source
// paths or compiler arguments.
public DependencyImage prepareImage(
    in ImageBuild build,
    in ImageSource source,
    in string[] inputs,
    in string cacheDirectory,
) {
    import std.conv: text;
    import std.digest.sha: sha256Of;
    import std.digest: toHexString;
    import std.file: exists, mkdirRecurse, rmdirRecurse, write;
    import std.path: absolutePath, buildPath;
    import std.uuid: randomUUID;

    const identity = build.identity(source, inputs);
    // An unchanged compiler, input set and source hits the stamp record
    // without a compiler probe or a content hash: the record was written
    // after a successful build, and a compiler whose stamp is unchanged is
    // the one whose binary that build recorded. A CLI run pays this path once
    // per invocation, so it has to cost a few stats, not a hash of the whole
    // compiler executable.
    const directory = cacheDirectory.absolutePath;
    const stampKey = identity.stampKey;
    auto stamps = ProjectImageCache(
        directory.buildPath(sourceDigest(stampKey) ~ ".json"), stampKey, null,
        identity.executable);
    // Every record written here names the image it was saved with.
    const sourceText = source.text;
    const recorded = stamps.restore(() => sourceText);
    if (!recorded.isNull)
        return loadImage(recorded.get);

    directory.mkdirRecurse;
    const destination = directory.buildPath(
        identity.fingerprint.sha256Of.toHexString ~ ".so");
    if (!destination.exists) {
        const staging = directory.buildPath(text("build-", randomUUID));
        staging.mkdirRecurse;
        scope(exit) staging.rmdirRecurse;
        const sourcePath = staging.buildPath(ImageBuild.sourceFileName);
        sourcePath.write(sourceText);
        build.make([sourcePath], staging, destination);
    }
    auto image = loadImage(destination); // Returned as mutable: its handle is.
    stamps.save(destination, sourceText, identity.files);
    return image;
}


// An image source: a module of the declarations that one compile gives the
// image. The image compiles the image sources of all the compiles of a build,
// together with the image module (`imageModuleText`), which imports each
// image source by its module name.
public struct ImageSource {
    // The name of the module: a different one for each image source of an
    // image.
    public string moduleName;
    // Whether the program of the compile defers the start of the modules of
    // the image: it has a C entry point.
    public bool defersStartup;
    // The declarations of the module, with no module declaration.
    public string declarations;

    // The module name of the only image source of an image that the cache
    // builds, so that the root modules of a project do not change its identity.
    public enum soleModuleName = "snakebite_image_source";

    // The module declaration of the text of the file is `keyword`, the module
    // name and `end`.
    private enum keyword = "module ", end = ";";

    // The text of the file of the image source: the line of `startupFact`,
    // the module declaration, then the declarations.
    public string text() const {
        return startupFact(defersStartup) ~ "\n" ~ keyword ~ moduleName ~ end
            ~ "\n" ~ declarations;
    }

    // The image source of the file text `fileText` (`text`).
    public static ImageSource parse(in string fileText) {
        import std.algorithm.searching: endsWith, findSplit, startsWith;

        // The parts of a result of `findSplit` before and after the line end.
        enum before = 0, after = 2;
        const startupLine = fileText.findSplit("\n");
        const moduleLine = startupLine[after].findSplit("\n");
        const fact = startupLine[before];
        const defers = fact == startupFact(deferStartup: true);
        if (fact != startupFact(defers))
            internalFailure("an image source has no line of the startup fact");
        const declaration = moduleLine[before];
        if (!declaration.startsWith(keyword) || !declaration.endsWith(end))
            internalFailure("an image source has no module declaration");
        const moduleName = declaration[keyword.length .. $ - end.length];
        return ImageSource(moduleName, defers, moduleLine[after]);
    }
}


// The first line of the file of an image source, which says whether the
// program of its compile defers the start of the modules of the image.
private string startupFact(in bool deferStartup) {
    return "// defers startup: " ~ (deferStartup ? "yes" : "no");
}


// The commands that compile the image sources of an image to one object file
// and link it with the libraries of the dependencies to the image.
public struct ImageBuild {
    // The names of the files of a build in its staging directory.
    private enum sourceFileName = "source.d", objectName = "image.o",
        imageName = "image.so", linkerResponseName = "linker.rsp";

    private string _executable;
    private string[] _compileFlags;
    private string[] _linkFlags;
    private string[] _importFlags;
    private string[] _dependencyFlags;
    private string[] _linkerFiles;
    private string[] _linkerArguments;

    public this(
        in string compiler,
        in string[] importPaths,
        in string[] stringImportPaths,
        in string[] compilerArguments,
        in string[] linkerFiles,
        in string[] linkerArguments,
        in Optimise optimise,
    ) {
        import std.algorithm.iteration: map;
        import std.array: array;
        import std.path: absolutePath;

        string imageArgument(string argument) {
            version (LDC) {
                import std.algorithm: startsWith;
                if (argument == "-debug" || argument.startsWith("-version=")
                        || argument.startsWith("-debug="))
                    return "-d" ~ argument;
            }
            return argument;
        }
        string[] imageArguments() {
            version (LDC) {
                import snakebite.frontend.checks: ldcArguments;
                return ldcArguments(compilerArguments);
            } else {
                import snakebite.frontend.checks: expandedCompilerArguments;
                return expandedCompilerArguments(compilerArguments);
            }
        }
        const arguments = imageArguments;
        _importFlags = arguments.map!imageArgument.array
            ~ importPaths.map!(path => "-I" ~ path).array
            ~ stringImportPaths.map!(path => "-J" ~ path).array;
        _executable = compilerPath(compiler);

        // The only image compile flag that exists solely for optimisation is
        // `-O`: `-allinst`/`-linkonce-templates` below are for correctness
        // (a guest object supplies no template bodies of its own), not speed.
        const optimiseFlags = optimise ? ["-O"] : null;
        import snakebite.frontend.checks: Checks;

        Checks checks;
        foreach (argument; arguments)
            checks.accept(argument);

        // A BetterC object has no ModuleInfo section for the DSO startup object.
        // Keep the same runtime choice for compilation and linking.
        const runtimeFlags = checks.betterC ? ["-betterC"] : null;

        // The image must emit transitive template bodies too, including runtime
        // helpers introduced by assertion lowering. No guest object supplies them.
        version (DigitalMars) {
            _compileFlags = ["-c", "-fPIC", "-allinst"] ~ optimiseFlags;
            _linkFlags = ["-shared", "-defaultlib=libphobos2.so",
                "-L--no-undefined"] ~ runtimeFlags;
        } else version (LDC) {
            // -allinst also analyzes unused template members, which can fail
            // under the project's compiler options. Emit referenced bodies instead.
            _compileFlags = ["-c", "-relocation-model=pic",
                "-linkonce-templates"] ~ optimiseFlags;
            _linkFlags = ["-shared", "-link-defaultlib-shared",
                "-L--no-undefined"] ~ runtimeFlags;
        } else {
            static assert(false, "Dependency images require DMD or LDC");
        }
        // A linker response file stops DMD from moving archives
        // outside the whole-archive pair. Guest calls do not create undefined
        // symbols in image.o, so ordinary archive extraction loses their code.
        import std.algorithm: endsWith;
        const named = namedLibraries(linkerArguments);
        _linkerFiles = linkerFiles.map!(file => file.absolutePath).array;
        bool[string] linked;
        foreach (path; _linkerFiles ~ named.archives) {
            if (path in linked)
                continue;
            linked[path] = true;
            if (path.endsWith(".a"))
                _dependencyFlags ~= ["--whole-archive", path,
                    "--no-whole-archive"];
            else
                _dependencyFlags ~= path;
        }
        // The files that the arguments name are inputs of the build too.
        _linkerFiles ~= named.archives;
        _linkerArguments = named.linkerArguments;
    }

    // Writes the image module of the image sources at `sourcePaths` to
    // `modulePath(staging)`, compiles it and the image sources to one object
    // file, so that the compiler emits each template instance one time, and
    // links that to `destination`. The existing directory `staging` holds the
    // intermediate files. With `makeDependencies`, the compiler writes there
    // the files that it read, the image module too, for its output, the
    // object file that this returns.
    public string make(
        in string[] sourcePaths,
        in string staging,
        in string destination,
        in string makeDependencies = null,
    ) const {
        import std.algorithm.iteration: map;
        import std.array: array;
        import std.file: readText, rename, write;
        import std.path: buildPath;

        const sources = sourcePaths
            .map!(path => ImageSource.parse(path.readText))
            .array;
        const commands = this.commands(sources, sourcePaths, staging,
            makeDependencies);
        modulePath(staging).write(commands.imageModule);
        runCompiler("compilation", commands.compile);
        staging.buildPath(linkerResponseName).write(commands.linkerResponse);
        runCompiler("linking", commands.link, staging);
        // Readers must never observe a partially linked image. Concurrent
        // builders publish equivalent complete files with atomic rename.
        rename(staging.buildPath(imageName), destination);
        return staging.buildPath(objectName);
    }

    // The path in the directory `staging` of the image module that `make`
    // writes.
    public static string modulePath(in string staging) @safe pure nothrow {
        import std.path: buildPath;

        return staging.buildPath("image.d");
    }

    // The identity of the image of `source` whose build also reads the
    // files `inputs`.
    private ImageIdentity identity(
        in ImageSource source,
        in string[] inputs,
    ) const {
        import std.algorithm.iteration: map;
        import std.array: array;
        import std.conv: text;
        import std.path: absolutePath;

        // With no staging directory, the paths in the commands are relative
        // and hold no random name. The text of `Commands` holds each of its
        // fields, so a new one is part of the identity too.
        enum noStaging = "";
        const commands = this.commands([source], [sourceFileName], noStaging);
        return ImageIdentity(
            text(ImageIdentity.formatTag, commands, "\n", source.text),
            _executable,
            inputs.map!(input => input.absolutePath).array ~ _linkerFiles,
        );
    }

    private Commands commands(
        in ImageSource[] sources,
        in string[] sourcePaths,
        in string staging,
        in string makeDependencies = null,
    ) const {
        import std.algorithm.iteration: map;
        import std.algorithm.searching: any;
        import std.array: array, join;
        import std.path: buildPath;
        import std.string: replace;

        // The image source of each compile says whether the program of the
        // compile has a C entry point. In a build of each module, only the
        // compile of the module that defines that entry point says yes, and
        // the image of the program defers the start of its modules when one
        // does.
        const deferStartup = sources.any!(source => source.defersStartup);
        const startupFlags = deferStartup
            ? ["-L--wrap=_d_dso_registry", "-L-Bsymbolic-functions"]
                ~ RuntimeEntry.symbols
                    .map!(symbol => "-L--wrap=" ~ symbol).array
            : null;
        const objectPath = staging.buildPath(objectName);
        const dependencyFlag = makeDependencies.length
            ? ["-makedeps=" ~ makeDependencies] : null;
        Commands result;
        result.imageModule = imageModuleText(
            sources.map!(source => source.moduleName).array, deferStartup);
        result.compile = [_executable] ~ _compileFlags ~ _importFlags
            ~ dependencyFlag ~ [modulePath(staging)] ~ sourcePaths
            ~ ["-of=" ~ objectPath];
        const linkerArguments = _dependencyFlags ~ _linkerArguments;
        result.linkerResponse = linkerArguments.map!(argument =>
            "\"" ~ argument.replace("\\", "\\\\").replace("\"", "\\\"")
            ~ "\"").join("\n");
        result.link = [_executable] ~ _linkFlags ~ startupFlags
            ~ ["-Xcc=-Wl,@" ~ linkerResponseName]
            ~ [objectPath]
            ~ ["-of=" ~ staging.buildPath(imageName)];
        return result;
    }
}


// Whether `linkerArguments`, the arguments of a project for the linker, name a
// library.
public bool nameLibrary(in string[] linkerArguments) {
    const named = namedLibraries(linkerArguments);
    return named.archives.length != 0 || named.hasOthers;
}


// The libraries that a project names for the linker, and how the linker finds
// them. This is all that the link of an image takes from the arguments of a
// project: the others, such as `-static`, `-pie` or a version script, say what
// the executable is, and the image is not the executable.
private struct NamedLibraries {
    // `-L` and `-rpath` with their directories.
    string[] searchPaths;
    // The paths of static libraries.
    string[] archives;
    // The other libraries, by name or by path, with the options that say which
    // file a name after them means.
    string[] others;

    enum kindOptions = ["-Bstatic", "-Bdynamic", "-dn", "-dy"];

    bool hasOthers() @safe @nogc nothrow pure const {
        import std.algorithm.searching: any, canFind;

        static immutable options = kindOptions;
        return others.any!(argument => !options.canFind(argument));
    }

    string[] linkerArguments() @safe pure const {
        // The program that the backends run is not in the link. So a library
        // that only the program needs looks unused here, and the linker must
        // take it, and each member of a static one, all the same. The linker
        // then takes them in any order.
        return hasOthers
            ? searchPaths
                ~ ["--push-state", "--no-as-needed", "--whole-archive"]
                ~ others ~ "--pop-state"
            : searchPaths.dup;
    }
}


// The libraries that `linkerArguments` name. Each argument is for the compiler,
// which gives the linker what comes after `-L` or `-L=`. A relative path is
// relative to the working directory: the link of an image runs in another one.
private NamedLibraries namedLibraries(in string[] linkerArguments) {
    import std.algorithm.iteration: map, splitter;
    import std.algorithm.searching: canFind, findSplit, startsWith;
    import std.array: join;
    import std.path: absolutePath, baseName, extension;
    import std.string: chompPrefix;

    // The linker takes a long option with one or two dashes.
    enum searchPathOptions = ["-library-path", "-rpath", "-rpath-link"];
    // Each has a value that can look like the path of a library.
    enum otherOptionsWithValue = [
        "-soname", "-h", "-dynamic-linker", "-I", "-filter", "-F",
        "-auxiliary", "-f", "-o", "-Map",
    ];

    // The linker reads a directory that starts with `=` itself.
    static string absolute(in string directories) {
        return directories
            .splitter(':')
            .map!(path => path.startsWith("=") ? path : path.absolutePath)
            .join(":");
    }

    static string forLinker(in string argument) {
        return argument.chompPrefix("-L").chompPrefix("=");
    }

    NamedLibraries result;
    void addLibrary(in string argument) {
        // A static library that is there two times defines its symbols two
        // times.
        if (!result.others.canFind(argument))
            result.others ~= argument;
    }
    for (size_t i; i < linkerArguments.length; ++i) {
        const argument = forLinker(linkerArguments[i]);
        // The value of an option is after `=` or is the next argument.
        string next() {
            return ++i < linkerArguments.length
                ? forLinker(linkerArguments[i])
                : null;
        }
        const parts = argument.findSplit("=");
        const option = parts[0].startsWith("--") ? parts[0][1 .. $] : parts[0];
        if (searchPathOptions.canFind(option)) {
            const directories = parts[1].length ? parts[2] : next;
            result.searchPaths ~= ["-" ~ option, absolute(directories)];
        } else if (argument.startsWith("-L"))
            result.searchPaths ~= "-L" ~ absolute(argument.chompPrefix("-L"));
        else if (option == "-library")
            addLibrary("-l" ~ (parts[1].length ? parts[2] : next));
        else if (argument.startsWith("-l"))
            addLibrary(argument);
        else if (result.kindOptions.canFind(argument))
            result.others ~= argument;
        else if (otherOptionsWithValue.canFind(option)) {
            if (parts[1].length == 0)
                next;
        } else if (!argument.startsWith("-")) {
            if (argument.extension == ".a")
                result.archives ~= argument.absolutePath;
            else if (argument.extension == ".so"
                    || argument.baseName.canFind(".so."))
                addLibrary(argument.absolutePath);
        }
    }
    return result;
}


// The commands that one build of an image runs, and the text of the files
// that it writes. `ImageBuild.make` runs them and `ImageBuild.identity` reads
// them, so that no input of the build is in one and not in the other.
private struct Commands {
    string[] compile;
    string[] link;
    // The dependency flags and the linker arguments, which the link reads from
    // a file in the staging directory.
    string linkerResponse;
    string imageModule;
}


// What identifies an image: the text of its build, and the files that the
// build reads. The stamp level of the cache keys on the paths of the files,
// the content level on their digests.
private struct ImageIdentity {
    // Changes when the way that `description` is made changes.
    enum formatTag = "snakebite-image-v1\n";

    // The format tag, the commands and the text of the files that the build
    // writes.
    string description;
    // The compiler, which the stamp record keeps apart from the inputs.
    string executable;
    // The input files and the linker files, as absolute paths.
    string[] files;

    string stampKey() @safe pure const {
        import std.conv: text;

        return text(description, "\n", files);
    }

    string fingerprint() const {
        import std.conv: text;

        string result = description;
        foreach (file; executable ~ files)
            result ~= text("\n", file.length, ":", file, ":", fileDigest(file));
        return result;
    }
}


// The D module that the image compiles together with the image sources of
// the modules `sourceModuleNames`: the registry, which asks the part of the
// registry of each image source in turn
// (`DependencyImage.registryPartName`), the code that defers the start of
// the modules of the image when `deferStartup`, and a check that the image
// compiler is the host compiler.
private string imageModuleText(
    in string[] sourceModuleNames,
    in bool deferStartup,
) {
    import std.conv: text;
    import std.format: format;

    // The lines of the registry that ask the part of the registry `%2$s` of
    // the image source of the module `%1$s`. The image source of a program
    // that needs no native template instance has no part of the registry.
    enum partQuery = "    static if (__traits(hasMember, %1$s, \"%2$s\"))\n"
        ~ "        if (auto address = %1$s.%2$s(name))\n"
        ~ "            return address;\n";
    string imports;
    string registry = "export extern(C) void* "
        ~ DependencyImage.registrySymbol ~ "(const(char)[] name) {\n";
    foreach (name; sourceModuleNames) {
        imports ~= "static import " ~ name ~ ";\n";
        registry ~= format(partQuery, name, DependencyImage.registryPartName);
    }
    registry ~= "    return null;\n}\n";
    return "module snakebite_dependency_image;\n" ~ imports ~ registry
        ~ (deferStartup ? DependencyImage.entryStartupSettings : "")
        ~ text("\nstatic assert(__VERSION__ == ", __VERSION__,
            ", \"Image compiler must match the host compiler version\");\n");
}




version (DigitalMars)
    public enum defaultCompiler = "dmd";
else version (LDC)
    public enum defaultCompiler = "ldc2";


private void runCompiler(
    in string phase, in string[] command, in string directory = null,
) {
    import std.process: Config, execute;
    import std.conv: text;

    const result = execute(command, null, Config.none, size_t.max, directory);
    if (result.status != 0) {
        import snakebite.failure.report: SnakebiteException;

        throw new SnakebiteException(text("Dependency image ", phase,
            " failed\nCommand: ", command, "\n", result.output));
    }
}


// The absolute path of the host compiler `compiler`, a path or a name that
// `PATH` finds.
public string compilerPath(in string compiler) {
    import std.file: exists;
    import std.path: absolutePath, buildPath;
    import std.process: environment;
    import std.string: split;
    import std.algorithm: canFind;

    if (compiler.canFind('/')) {
        require(compiler.exists, "Image compiler does not exist: " ~ compiler);
        return compiler.absolutePath;
    }
    foreach (directory; environment.get("PATH", "").split(":")) {
        const candidate = buildPath(directory, compiler);
        if (candidate.exists)
            return candidate.absolutePath;
    }
    require(false, "Image compiler not found on PATH: " ~ compiler);
    internalFailure();
}


private void require(in bool condition, in string message) {
    import snakebite.failure.report: SnakebiteException;

    if (!condition)
        throw new SnakebiteException(message);
}


// An image is a function of the generator that built it (this running
// executable) and its inputs. The generator's file stamp is part of the
// record's name: a different or rebuilt generator reads and writes its
// own record and never accepts another's, and generators that take turns
// on one project each keep a record. An unchanged image needs only
// metadata checks and a loader reference: file stamps for the compiler
// and every input stand in for their contents. A root edit
// can reuse the same image if it requests the same templates. A project
// that needs no image is recorded the same way, so the answer "no image"
// is as cheap to give again as an image is.
public struct ProjectImageCache {
    private string _path;
    private string _settings;
    private string[] _roots;
    private string _compiler;

    public this(
        in string recordPath,
        in string settings,
        in string[] roots,
        in string compiler = defaultCompiler,
        in string generator = runningExecutable,
    ) {
        import std.conv: text;
        import std.path: extension, stripExtension;

        _path = text(recordPath.stripExtension, "-", generatorKey(generator),
            recordPath.extension);
        _settings = sourceDigest(text("snakebite-project-image-v2", __VERSION__, settings));
        _roots = roots.dup;
        _compiler = compilerPath(compiler);
    }

    public struct Prepared {
        public DependencyImage image;
        public string[] inputs;
    }

    // Source is requested only to check a changed root or save a cold
    // record. Cold preparation owns its build order and returns host data.
    public bool prepare(
        ref DependencyImage image,
        scope string delegate() source,
        scope Prepared delegate() coldPreparation,
    ) {
        string generated;
        bool generatedOnce;
        string generateSource() {
            if (!generatedOnce) {
                generated = source();
                generatedOnce = true;
            }
            return generated;
        }
        const recorded = restore(&generateSource);
        if (!recorded.isNull) {
            if (recorded.get.length)
                image = loadImage(recorded.get);
            return recorded.get.length != 0;
        }

        // The image contains mutable loader addresses.
        auto prepared = coldPreparation();
        image = prepared.image;
        save(image.path, generateSource(), prepared.inputs);
        return image.path.length != 0;
    }

    // The recorded image's path while the record holds for the current
    // inputs: empty when the project needs no image, null when the record
    // does not hold.
    private imported!"std.typecons".Nullable!string restore(
        scope string delegate() source,
    ) {
        import std.file: exists, readText;
        import std.json: parseJSON;
        import std.typecons: Nullable;

        if (!_path.exists)
            return Nullable!string.init;
        auto record = parseJSON(_path.readText);
        if (record["settings"].str != _settings
                || record["compiler"].str != _compiler)
            return Nullable!string.init;
        foreach (path, stamp; record["inputs"].object)
            if (fileStamp(path) != stamp.str)
                return Nullable!string.init;
        const roots = fileStamps(_roots);
        const rootChanged = roots != record["roots"];
        if (rootChanged && sourceDigest(source()) != record["source"].str)
            return Nullable!string.init;
        if (rootChanged) {
            record["roots"] = roots;
            replaceFile(_path, record.toString);
        }
        return Nullable!string(record["image"].str);
    }

    // `path` is empty for a project that needs no image.
    private void save(in string path, in string source, in string[] inputs) const {
        import std.json: JSONValue;

        const image = path.length ? [path] : null;
        JSONValue record;
        record["settings"] = _settings;
        record["compiler"] = _compiler;
        record["roots"] = fileStamps(_roots);
        record["inputs"] = fileStamps(inputs ~ [_compiler] ~ image);
        record["source"] = sourceDigest(source);
        record["image"] = path;
        replaceFile(_path, record.toString);
    }
}


// The path of this running executable. On Linux the kernel resolves it to
// the running file even after that file is replaced or removed; a path
// from `thisExePath` then names the missing file.
public string runningExecutable() {
    version (linux)
        return "/proc/self/exe";
    else
        return imported!"std.file".thisExePath;
}


// Names the build of snakebite that is running. A different or rebuilt
// executable gives a different key; so does a copy, which costs one miss
// and is never wrong. A stat stands in for hashing the executable, which
// is megabytes.
public string generatorKey(in string generator = runningExecutable) {
    return sourceDigest(fileStamp(generator))[0 .. 16];
}


// The digest of a file's contents, read in chunks. Compilers and
// libraries are megabytes; reading one whole would leave that much
// garbage in the process GC heap, which the guest shares.
private string fileDigest(in string path) {
    import std.digest.sha: SHA256;
    import std.digest: toHexString;
    import std.stdio: File;

    SHA256 digest;
    foreach (chunk; File(path, "rb").byChunk(64 * 1024))
        digest.put(chunk);
    return digest.finish.toHexString.idup;
}


private string sourceDigest(in string source) @safe pure nothrow {
    import std.digest.sha: sha256Of;
    import std.digest: toHexString;

    return source.sha256Of.toHexString.idup;
}


private imported!"std.json".JSONValue fileStamps(in string[] paths) {
    import std.json: JSONValue;
    import std.path: absolutePath;

    // An empty set must remain an object so a reader can iterate its keys.
    string[string] empty;
    auto result = JSONValue(empty);
    foreach (path; paths) {
        const absolute = path.absolutePath;
        result[absolute] = fileStamp(absolute);
    }
    return result;
}


private string fileStamp(in string path) {
    import core.stdc.errno: errno, ENOENT, ENOTDIR;
    import snakebite.host.files: FileStamp;
    import std.exception: errnoEnforce;
    import std.format: format;

    const stamp = FileStamp.of(path);
    if (stamp.isNull && (errno == ENOENT || errno == ENOTDIR))
        return "missing";
    errnoEnforce(!stamp.isNull, "Cannot inspect image input " ~ path);
    return format!"%(%s:%)"([stamp.get.tupleof]);
}
