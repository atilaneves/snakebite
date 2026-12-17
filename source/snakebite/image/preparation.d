module snakebite.image.preparation;


private:


import snakebite.failure.report: internalFailure;
import snakebite.image.dependency: DependencyImage, loadImage;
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
    // The stamp key holds everything that the content fingerprint holds,
    // minus file contents. An unchanged compiler, input set and source hits
    // there without a compiler probe or a content hash: the record was
    // written after a successful build, and a compiler whose stamp is
    // unchanged is the one whose binary that build recorded. A CLI run pays
    // this path once per invocation, so it has to cost a few stats, not a
    // hash of the whole compiler executable.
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
        const sourcePath = staging.buildPath(ImageIdentity.sourceFileName);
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
// and link it with the libraries of the dependencies to the image. Whether the
// image defers the start of its modules is a fact of its image sources, so
// the build decides it where it makes the commands.
public struct ImageBuild {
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
        bool[string] linked;
        foreach (file; linkerFiles) {
            const path = file.absolutePath;
            _linkerFiles ~= path;
            if (path in linked)
                continue;
            linked[path] = true;
            if (path.endsWith(".a"))
                _dependencyFlags ~= ["--whole-archive", path,
                    "--no-whole-archive"];
            else
                _dependencyFlags ~= path;
        }
        _linkerArguments = linkerArguments.dup;
    }

    // The text of every fact of the build that does not depend on the image
    // sources: the compiler, the flags, the linker files and the linker
    // arguments. A change of any one of them changes the images of all image
    // sources.
    public string recipe() const {
        import std.conv: text;

        return text("snakebite-image-v1\n", _executable, "\n", _compileFlags,
            "\n", _linkFlags, "\n", _importFlags, "\n", _dependencyFlags,
            "\n", _linkerArguments);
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
        commands.imageModulePath.write(commands.imageModule);
        runCompiler("compilation", commands.compile);
        staging.buildPath(Commands.linkerResponseName)
            .write(commands.linkerResponse);
        runCompiler("linking", commands.link, staging);
        // Readers must never observe a partially linked image. Concurrent
        // builders publish equivalent complete files with atomic rename.
        rename(commands.imagePath, destination);
        return commands.objectPath;
    }

    // The path in the directory `staging` of the image module that `make`
    // writes.
    public static string modulePath(in string staging) @safe pure nothrow {
        import std.path: buildPath;

        return staging.buildPath("image.d");
    }

    // What identifies the image of the image source `source` and the extra
    // input files `inputs`: the text of the commands that `make` runs for it
    // and of the files that it writes, and the files that it reads.
    private ImageIdentity identity(
        in ImageSource source,
        in string[] inputs,
    ) const {
        import std.algorithm.iteration: map;
        import std.array: array;
        import std.conv: text;
        import std.path: absolutePath;

        // An empty staging directory makes the paths of the commands
        // relative, so that no random name is in the text.
        const sourcePath = ImageIdentity.sourceFileName;
        const commands = this.commands([source], [sourcePath], "");
        return ImageIdentity(
            text("snakebite-image-v1\n", commands.compile, "\n",
                commands.link, "\n", commands.linkerResponse, "\n",
                commands.imageModule, "\n", source.text),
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
        import std.algorithm.iteration: filter, map;
        import std.algorithm.searching: any, startsWith;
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
        Commands commands;
        commands.imageModulePath = modulePath(staging);
        commands.objectPath = staging.buildPath("image.o");
        commands.imagePath = staging.buildPath("image.so");
        commands.imageModule = imageModuleText(
            sources.map!(source => source.moduleName).array, deferStartup);
        const dependencyFlag = makeDependencies.length
            ? ["-makedeps=" ~ makeDependencies] : null;
        commands.compile = [_executable] ~ _compileFlags ~ _importFlags
            ~ dependencyFlag ~ [commands.imageModulePath] ~ sourcePaths
            ~ ["-of=" ~ commands.objectPath];
        commands.linkerResponse = _dependencyFlags.map!(argument =>
            "\"" ~ argument.replace("\\", "\\\\").replace("\"", "\\\"")
            ~ "\"").join("\n");
        // A linker that resolves symbols in order, such as GNU ld with
        // `--as-needed`, drops a library named before the objects that
        // need it. Libraries therefore follow every object; the other
        // linker arguments keep their place before them.
        bool isLibrary(string argument) { return argument.startsWith("-L-l"); }
        const otherArguments = _linkerArguments.filter!(a => !isLibrary(a)).array;
        const libraryArguments = _linkerArguments.filter!isLibrary.array;
        commands.link = [_executable] ~ _linkFlags ~ startupFlags
            ~ otherArguments
            ~ ["-Xcc=-Wl,@" ~ Commands.linkerResponseName]
            ~ [commands.objectPath] ~ libraryArguments
            ~ ["-of=" ~ commands.imagePath];
        return commands;
    }
}


// The commands and the text of the files that one build of an image runs and
// writes. `ImageBuild.make` runs them and `ImageBuild.identity` reads them, so
// that no input of the build is in one and not in the other.
private struct Commands {
    // The name, in the staging directory, of the file that the linker reads
    // the dependency flags from. The link command runs in that directory.
    enum linkerResponseName = "linker.rsp";

    string[] compile;
    string[] link;
    string linkerResponse;
    string imageModule;
    string imageModulePath;
    string objectPath;
    string imagePath;
}


// What identifies an image: the text of its build, and the files that the
// build reads. The two levels of the cache differ in what they do with the
// files only: the cheap level keys on the paths and checks file stamps, the
// content level hashes the files.
private struct ImageIdentity {
    // The name of the file of the image source in the staging directory.
    enum sourceFileName = "source.d";

    // The commands and the generated files, as text. The format tag at its
    // start changes when the way that this text is made changes.
    string description;
    // The compiler. It is also the first word of each command.
    string executable;
    // The input files and the linker files, as absolute paths.
    string[] files;

    string stampKey() const {
        import std.conv: text;

        return text(description, "\n", files);
    }

    string fingerprint() const {
        import std.conv: text;

        string result = text(description, "\n", executable.length, ":",
            executable, ":", fileDigest(executable));
        foreach (file; files)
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

    // Source is requested only to check a changed root or prepare a cold
    // record. Cold preparation owns its build order and returns host data.
    public bool prepare(
        ref DependencyImage image,
        scope string delegate() source,
        scope Prepared delegate(scope string delegate()) coldPreparation,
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
        auto prepared = coldPreparation(&generateSource);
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
            publish(record.toString);
        }
        return Nullable!string(record["image"].str);
    }

    private void publish(in string contents) const {
        import std.file: mkdirRecurse, rename, write;
        import std.path: dirName;
        import std.uuid: randomUUID;
        import std.conv: text;

        _path.dirName.mkdirRecurse;
        const temporary = text(_path, ".", randomUUID);
        temporary.write(contents);
        rename(temporary, _path);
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
        publish(record.toString);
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


// ctime and inode catch same-size edits with restored mtimes and atomic
// replacements. Access time is excluded because reads must not invalidate us.
private string fileStamp(in string path) {
    import core.sys.posix.sys.stat: stat, stat_t;
    import core.stdc.errno: errno, ENOENT, ENOTDIR;
    import std.exception: errnoEnforce;
    import std.string: toStringz;
    import std.conv: text;

    stat_t info;
    const status = stat(path.toStringz, &info);
    if (status != 0 && (errno == ENOENT || errno == ENOTDIR))
        return "missing";
    errnoEnforce(status == 0, "Cannot inspect image input " ~ path);
    return text(info.st_dev, ":", info.st_ino, ":", info.st_size, ":",
        info.st_mtim.tv_sec, ":", info.st_mtim.tv_nsec, ":",
        info.st_ctim.tv_sec, ":", info.st_ctim.tv_nsec);
}
