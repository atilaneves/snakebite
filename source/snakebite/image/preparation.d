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
    import std.file: mkdirRecurse, rmdirRecurse, write;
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
    const stamps = ProjectImageCache(
        directory.buildPath(sourceDigest(stampKey) ~ ".json"), stampKey,
        identity.executable);
    const recorded = stamps.restore(source);
    if (!recorded.isNull)
        return loadImage(recorded.get);

    directory.mkdirRecurse;
    const destination = directory.buildPath(
        identity.fingerprint.sha256Of.toHexString ~ ".so");
    if (!destination.isWritten) {
        const staging = directory.buildPath(text("build-", randomUUID));
        staging.mkdirRecurse;
        scope(exit) staging.rmdirRecurse;
        const sourcePath = staging.buildPath(ImageBuild.sourceFileName);
        sourcePath.write(source.text);
        build.make([sourcePath], staging, destination);
    }
    auto image = loadImage(destination); // Returned as mutable: its handle is.
    stamps.save(destination, source, identity.files);
    return image;
}


// Whether the file `path` holds the data that its writer gave it. The rename
// that makes a file visible can reach the disk before the data of the file, so
// a computer that stops leaves a file with no data, or one of zeros.
private bool isWritten(in string path) {
    import std.file: exists, read;

    if (!path.exists)
        return false;
    enum size_t numBytes = 1;
    const start = cast(const(ubyte)[]) path.read(numBytes);
    return start.length != 0 && start[0] != 0;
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

    // The image source of a program with no instance that the image must hold.
    public static ImageSource withNoInstance(in bool defersStartup) {
        enum noDeclarations = "";
        return ImageSource(soleModuleName, defersStartup, noDeclarations);
    }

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
        const objectPath = staging.buildPath(objectName);
        const dependencyFlag = makeDependencies.length
            ? ["-makedeps=" ~ makeDependencies] : null;
        Commands result;
        result.imageModule = imageModuleText(
            sources.map!(source => source.moduleName).array, deferStartup);
        result.compile = [_executable] ~ _compileFlags ~ _importFlags
            ~ dependencyFlag ~ [modulePath(staging)] ~ sourcePaths
            ~ ["-of=" ~ objectPath];
        result.linkerResponse = _dependencyFlags.map!(argument =>
            "\"" ~ argument.replace("\\", "\\\\").replace("\"", "\\\"")
            ~ "\"").join("\n");
        // A linker that resolves symbols in order, such as GNU ld with
        // `--as-needed`, drops a library named before the objects that
        // need it. Libraries therefore follow every object; the other
        // linker arguments keep their place before them.
        bool isLibrary(string argument) { return argument.startsWith("-L-l"); }
        const otherArguments = _linkerArguments
            .filter!(argument => !isLibrary(argument)).array;
        const libraryArguments = _linkerArguments.filter!isLibrary.array;
        result.link = [_executable] ~ _linkFlags ~ startupFlags
            ~ otherArguments
            ~ ["-Xcc=-Wl,@" ~ linkerResponseName]
            ~ [objectPath] ~ libraryArguments
            ~ ["-of=" ~ staging.buildPath(imageName)];
        return result;
    }
}


// The commands that one build of an image runs, and the text of the files
// that it writes. `ImageBuild.make` runs them and `ImageBuild.identity` reads
// them, so that no input of the build is in one and not in the other.
private struct Commands {
    string[] compile;
    string[] link;
    // The dependency flags, which the link reads from a file in the staging
    // directory.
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


// The files whose contents decided an image source. Without `imported`, the
// program that gave the source did not say which files it imports.
public struct SourceFiles {
    // The files of the root modules.
    public string[] roots;
    // The files of the other modules of the program, and the text files that a
    // module imports.
    public string[] imported;
}


// The record of the image of a project: which image belongs to an image source,
// the build settings and the files that the build of the image reads. Nothing
// else decides the image, so each frontend uses the one record, and an edit of
// the root code that keeps the image source keeps the image. A project that
// needs no image is recorded the same way, so the answer "no image" is as cheap
// to give again as an image is.
//
// An image is a function of the generator that built it (this running
// executable) too. The generator's file stamp is part of the record's name: a
// different or rebuilt generator reads and writes its own record and never
// accepts another's, and generators that take turns on one project each keep a
// record. An unchanged image needs only metadata checks and a loader reference:
// file stamps for the compiler and every input stand in for their contents.
public struct ProjectImageCache {
    import std.typecons: Nullable;

    private string _path;
    private string _settings;
    private string _compiler;

    public this(
        in string recordPath,
        in string settings,
        in string compiler = defaultCompiler,
        in string generator = runningExecutable,
    ) {
        import std.conv: text;
        import std.path: extension, stripExtension;

        _path = text(recordPath.stripExtension, "-", generatorKey(generator),
            recordPath.extension);
        _settings = sourceDigest(text("snakebite-project-image-v2", __VERSION__, settings));
        _compiler = compilerPath(compiler);
    }

    public struct Prepared {
        public DependencyImage image;
        public string[] inputs;
    }

    // The image of `source` in `image`, and whether the project needs one.
    // `files` decided `source` (`restoreBySourceFiles`). Cold preparation owns
    // its build order and returns host data.
    public bool prepare(
        ref DependencyImage image,
        in ImageSource source,
        in SourceFiles files,
        scope Prepared delegate() coldPreparation,
    ) const {
        const recorded = restore(source, files);
        if (!recorded.isNull)
            return load(recorded.get, image);

        // The image contains mutable loader addresses.
        auto prepared = coldPreparation();
        image = prepared.image;
        save(image.path, source, prepared.inputs, files);
        return image.path.length != 0;
    }

    // As `prepare`, for a caller that knows the files of its program and not
    // the image source, which only a walk of the program finds. The recorded
    // source is the one of the program while the same files decide it, none of
    // them changed, and `defersStartup` (`ImageSource`) is the same. Null when
    // the record does not say it.
    public Nullable!bool restoreBySourceFiles(
        ref DependencyImage image,
        in SourceFiles files,
        in bool defersStartup,
    ) const {
        // `auto`: D compares no associative array that is `const` with a
        // mutable one.
        auto record = validRecord;
        if (record.isNull || files.imported.length == 0
                || record.get.defersStartup != defersStartup
                || record.get.rootFiles != fileStamps(files.roots)
                || record.get.importedFiles != fileStamps(files.imported))
            return Nullable!bool.init;
        return Nullable!bool(load(record.get.image, image));
    }

    // As `restoreBySourceFiles`, for a caller that has not analysed the project
    // with the root files `roots`, so that the record says which files these
    // import. The caller starts no program with a C entry point.
    public Nullable!bool restoreUnanalysed(
        ref DependencyImage image,
        in string[] roots,
    ) const {
        // `auto`: `SourceFiles` holds mutable arrays.
        auto record = ImageRecord.read(_path);
        if (record.isNull)
            return Nullable!bool.init;
        const files = SourceFiles(roots.dup, record.get.importedFiles.keys);
        const defersStartup = false;
        return restoreBySourceFiles(image, files, defersStartup);
    }

    // Loads the image `path` to `image`. An empty path says that the project
    // needs no image.
    private static bool load(in string path, ref DependencyImage image) {
        if (path.length)
            image = loadImage(path);
        return path.length != 0;
    }

    // The path of the recorded image of `source`: empty when the project needs
    // no image, null when the record is of another image.
    private Nullable!string restore(
        in ImageSource source, in SourceFiles files = SourceFiles.init,
    ) const {
        // `auto`: the record gets the stamps of the files of this analysis.
        auto record = validRecord;
        if (record.isNull || record.get.source != sourceDigest(source.text))
            return Nullable!string.init;
        if (files.imported.length) {
            // `auto`: the record keeps both.
            auto roots = fileStamps(files.roots);
            auto imported = fileStamps(files.imported);
            if (roots != record.get.rootFiles
                    || imported != record.get.importedFiles) {
                record.get.rootFiles = roots;
                record.get.importedFiles = imported;
                record.get.write(_path);
            }
        }
        return Nullable!string(record.get.image);
    }

    // The record, or null when the settings or a file that the build of the
    // image reads changed.
    private Nullable!ImageRecord validRecord() const {
        // `auto`: `restore` changes it.
        auto record = ImageRecord.read(_path);
        const isValid = !record.isNull
            && record.get.settings == _settings
            && record.get.compiler == _compiler
            && record.get.inputs.areUnchanged;
        return isValid ? record : Nullable!ImageRecord.init;
    }

    // `path` is empty for a project that needs no image.
    private void save(
        in string path,
        in ImageSource source,
        in string[] inputs,
        in SourceFiles files = SourceFiles.init,
    ) const {
        const image = path.length ? [path] : null;
        ImageRecord(
            _settings,
            _compiler,
            sourceDigest(source.text),
            source.defersStartup,
            path,
            fileStamps(inputs ~ [_compiler] ~ image),
            fileStamps(files.roots),
            fileStamps(files.imported),
        ).write(_path);
    }
}


// The contents of the file of a `ProjectImageCache`.
private struct ImageRecord {
    import std.json: JSONValue;
    import std.typecons: Nullable;

    string settings;
    string compiler;
    // The digest of the text of the image source.
    string source;
    // As in `ImageSource`.
    bool defersStartup;
    // The path of the image, or empty for a project that needs none.
    string image;
    // The stamp of each file that the build reads, and of the image.
    string[string] inputs;
    // The stamps of the `SourceFiles` of the image source. They do not decide
    // if the image is valid: they say what the image source is, so that no
    // walk of the program has to find it.
    string[string] rootFiles;
    string[string] importedFiles;

    // The record in the file `path`, or null when there is none. A file that
    // does not hold a record is none, as one that a computer that stopped did
    // not finish: the project is prepared again and that writes the file.
    static Nullable!ImageRecord read(in string path) {
        import std.file: exists, readText;
        import std.json: parseJSON;

        if (!path.exists)
            return typeof(return).init;
        // The parser and the readers of its values have no other answer for
        // a text that is not a record than an exception.
        try {
            const json = path.readText.parseJSON;
            ImageRecord result;
            foreach (i, ref field; result.tupleof) {
                enum name = __traits(identifier, result.tupleof[i]);
                field = valueOf!(typeof(field))(json[name]);
            }
            return Nullable!ImageRecord(result);
        } catch (Exception)
            return typeof(return).init;
    }

    private static T valueOf(T)(in JSONValue json) {
        static if (is(T == string[string])) {
            string[string] result;
            foreach (key, value; json.object)
                result[key] = value.str;
            return result;
        } else
            return json.get!T;
    }

    void write(in string path) const {
        JSONValue json;
        foreach (i, ref field; this.tupleof)
            json[__traits(identifier, this.tupleof[i])] = JSONValue(field);
        replaceFile(path, json.toString);
    }
}


private bool areUnchanged(in string[string] stamps) {
    foreach (path, stamp; stamps)
        if (fileStamp(path) != stamp)
            return false;
    return true;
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


private string[string] fileStamps(in string[] paths) {
    import std.path: absolutePath;

    string[string] result;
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
