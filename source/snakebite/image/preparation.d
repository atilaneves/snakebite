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


public alias ImageLoader = DependencyImage delegate(in string path);


public DependencyImage prepareImage(
    in ImageBuild build,
    in ImageSource source,
    in string[] inputs,
    in string cacheDirectory,
) {
    return prepareImage(
        build, source, inputs, cacheDirectory, (in string path) => loadImage(path),
    ).image;
}


// Builds and loads the image of the image source `source` with the build
// `build`. `inputs` lists every imported source or other file that the
// caller supplies, so edits invalidate the cache. The compiler installation is
// assumed immutable at a given path and version. No shell interprets source
// paths or compiler arguments.
public ProjectImageCache.Prepared prepareImage(
    in ImageBuild build,
    in ImageSource source,
    in string[] inputs,
    in string cacheDirectory,
    scope ImageLoader loader,
) {
    import snakebite.image.rootexports: providerPath;
    import std.conv: text;
    import std.file: exists, mkdirRecurse, rmdirRecurse, write;
    import std.path: absolutePath, buildPath;
    import std.uuid: randomUUID;

    // The linker can add inputs when it reads the arguments of the project.
    auto identity = build.identity(source, inputs);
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
    const recorded = stamps.validRecord;
    if (!recorded.isNull && recorded.get.isOf(source))
        return ProjectImageCache.Prepared(
            loader(recorded.get.image), recorded.get.inputs.keys);

    directory.mkdirRecurse;
    // The stamp record also names the provider, if the linker selected one.
    // After a miss, link again when the image could need that file.
    const canSelectProvider = build.linksCode && source.rootExports.length != 0;
    string destination = build.decidesSymbols || canSelectProvider
        ? null : identity.pathIn(directory);
    if (!destination.length || !destination.isWritten) {
        const staging = directory.buildPath(text("build-", randomUUID));
        staging.mkdirRecurse;
        scope(exit) staging.rmdirRecurse;
        const sourcePath = staging.buildPath(ImageBuild.sourceFileName);
        sourcePath.write(source.text);
        const numInputs = identity.files.length;
        const linked = build.make([sourcePath], staging, (in string[] linkedFiles) {
            identity.files ~= linkedFiles;
            if (!destination.length)
                destination = identity.pathIn(directory);
            return destination;
        });
        identity.files = identity.files[0 .. numInputs];
        identity.files ~= linked;
    }
    const provider = providerPath(destination);
    if (provider.exists)
        identity.files ~= provider;
    auto image = loader(destination); // Returned as mutable: its handle is.
    stamps.save(destination, source, identity.files);
    return ProjectImageCache.Prepared(image, identity.files);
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
    import snakebite.image.linkedsymbols: LinkedSymbol;
    import snakebite.image.rootexports: RootExport;

    // The name of the module: a different one for each image source of an
    // image.
    public string moduleName;
    // Whether the program of the compile defers the start of the modules of
    // the image: it has a C entry point.
    public bool defersStartup;
    // The declarations of the module, with no module declaration.
    public string declarations;
    // The linked symbols of the program of the compile, sorted. None for a
    // program whose linker arguments decide no symbol.
    public const(LinkedSymbol)[] linkedSymbols;
    // The root definitions that the image compiler can forward.
    public const(RootExport)[] rootExports;

    // The module name of the only image source of an image that the cache
    // builds, so that the root modules of a project do not change its identity.
    public enum soleModuleName = "snakebite_image_source";

    // The image source of a program with no instance that the image must hold.
    public static ImageSource withNoInstance(
        in bool defersStartup,
        const(LinkedSymbol)[] linkedSymbols,
    ) {
        enum noDeclarations = "";
        return ImageSource(
            soleModuleName, defersStartup, noDeclarations, linkedSymbols,
        );
    }

    // The module declaration of the text of the file is `keyword`, the module
    // name and `end`.
    private enum keyword = "module ", end = ";";

    // The lines of the linked symbols start with one of these.
    private enum linkedLine = "// linked symbol: ",
        threadLocalLine = "// linked thread-local symbol: ",
        weakLine = "// linked weak symbol: ",
        rootExportLine = "// root export: ";

    // The text of the file of the image source: the line of `startupFact`, a
    // line for each linked symbol, the module declaration, then the
    // declarations.
    public string text() const {
        string result = startupFact(defersStartup) ~ "\n";
        foreach (symbol; linkedSymbols) {
            const prefix = symbol.isThreadLocal ? threadLocalLine
                : symbol.isWeakReference ? weakLine : linkedLine;
            result ~= prefix ~ symbol.name ~ "\n";
        }
        foreach (exported; rootExports)
            result ~= rootExportLine ~ exported.text ~ "\n";
        return result ~ keyword ~ moduleName ~ end ~ "\n" ~ declarations;
    }

    // The image source of the file text `fileText` (`text`).
    public static ImageSource parse(in string fileText) {
        import std.algorithm.searching: endsWith, findSplit, startsWith;

        string rest = fileText;
        string line;
        void readLine() {
            const parts = rest.findSplit("\n");
            line = parts[0];
            rest = parts[2];
        }
        readLine;
        const defers = line == startupFact(deferStartup: true);
        if (line != startupFact(defers))
            internalFailure("an image source has no line of the startup fact");
        LinkedSymbol[] linkedSymbols;
        RootExport[] rootExports;
        for (readLine;; readLine) {
            if (line.startsWith(linkedLine))
                linkedSymbols ~= LinkedSymbol(line[linkedLine.length .. $]);
            else if (line.startsWith(threadLocalLine))
                linkedSymbols ~= LinkedSymbol(
                    line[threadLocalLine.length .. $], /*isThreadLocal*/ true);
            else if (line.startsWith(weakLine))
                linkedSymbols ~= LinkedSymbol(line[weakLine.length .. $],
                    /*isThreadLocal*/ false, /*isWeakReference*/ true);
            else if (line.startsWith(rootExportLine))
                rootExports ~= RootExport.parse(line[rootExportLine.length .. $]);
            else
                break;
        }
        if (!line.startsWith(keyword) || !line.endsWith(end))
            internalFailure("an image source has no module declaration");
        const moduleName = line[keyword.length .. $ - end.length];
        return ImageSource(moduleName, defers, rest, linkedSymbols, rootExports);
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
    import snakebite.image.linkarguments: LinkArguments;
    import snakebite.image.linkedsymbols: LinkedSymbol;
    import snakebite.image.rootexports: RootExport;

    // The names of the files of a build in its staging directory.
    private enum sourceFileName = "source.d", objectName = "image.o",
        imageName = "image.so", linkerResponseName = "linker.rsp",
        symbolsSourceName = "symbols.d", symbolsObjectName = "symbols.o",
        linkerDependenciesName = "image.so.dep",
        rootDependenciesName = "root-forwarders.dep";

    private string _executable;
    private string[] _compileFlags;
    private string[] _linkFlags;
    private string[] _importFlags;
    private string[] _dependencyFlags;
    private string[] _linkerFiles;
    private LinkArguments _linkArguments;

    public this(
        in string compiler,
        in string[] importPaths,
        in string[] stringImportPaths,
        in string[] compilerArguments,
        in string[] linkerFiles,
        in string[] linkerArguments,
        in Optimise optimise,
    ) {
        this(
            compiler,
            importPaths,
            stringImportPaths,
            compilerArguments,
            linkerFiles,
            LinkArguments(linkerArguments),
            optimise,
        );
    }

    // `linkerFiles` are the libraries of the D dependencies. The image takes
    // each member of them, so that the first use of another function of a
    // dependency does not need another image. `linkerArguments` are the other
    // arguments of the native link, in their order.
    public this(
        in string compiler,
        in string[] importPaths,
        in string[] stringImportPaths,
        in string[] compilerArguments,
        in string[] linkerFiles,
        LinkArguments linkerArguments,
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
        // outside the whole-archive pair.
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
        _linkArguments = linkerArguments;
        _linkerFiles ~= _linkArguments.files;
    }

    // Whether the link can give the program code, so that it needs an image
    // also when no template instance does.
    public bool linksCode() const @safe pure nothrow @nogc {
        return _linkArguments.linksCode(_dependencyFlags.length != 0);
    }

    // Whether the arguments of the native link can decide what a symbol of
    // the program means, so that the image needs the linked symbols.
    public bool decidesSymbols() const @safe pure nothrow @nogc {
        return _linkArguments.decideSymbols;
    }

    // Writes the image module of the image sources at `sourcePaths` to
    // `modulePath(staging)`, compiles it and the image sources to one object
    // file, so that the compiler emits each template instance one time, and
    // links that to the path that `destinationOf` gives for the files that
    // the link reads. The existing directory `staging` holds the
    // intermediate files. With `makeDependencies`, the compiler writes there
    // the files that it read, the image module too, for its output, the
    // intermediate object file. Returns the files that the link reads.
    public string[] make(
        in string[] sourcePaths,
        in string staging,
        scope string delegate(in string[] inputs) destinationOf,
        in string makeDependencies = null,
    ) const {
        import std.algorithm.iteration: map;
        import std.array: array;
        import std.file: exists, readText, remove, rename, write;
        import std.path: buildPath;
        import snakebite.image.rootexports: providerName, providerPath;

        const sources = sourcePaths
            .map!(path => ImageSource.parse(path.readText))
            .array;
        const commands = this.commands(sources, sourcePaths, staging,
            makeDependencies);
        modulePath(staging).write(commands.imageModule);
        runCompiler("compilation", commands.compile);
        staging.buildPath(linkerResponseName).write(commands.linkerResponse);
        link(commands, sources, staging);
        // The caller takes ownership of the array.
        auto dependencies = decidesSymbols
            ? linkedInputs(staging.buildPath(linkerDependenciesName), staging)
            : null;
        const rootDependencies = staging.buildPath(rootDependenciesName);
        if (rootDependencies.exists)
            dependencies ~= forwarderInputs(rootDependencies, staging);
        const destination = destinationOf(dependencies);
        // Readers must never observe a partially linked image. Concurrent
        // builders publish equivalent complete files with atomic rename.
        const provider = staging.buildPath(providerName);
        const companion = providerPath(destination);
        // Ninja must see an output even when the linker selects no root.
        if (makeDependencies.length && linksCode && !provider.exists)
            provider.write(null);
        if (provider.exists)
            rename(provider, companion);
        else if (companion.exists)
            companion.remove;
        rename(staging.buildPath(imageName), destination);
        return dependencies;
    }

    // The output for which the host compiler wrote its dependency file.
    public static string objectPath(in string staging) @safe pure nothrow {
        import std.path: buildPath;

        return staging.buildPath(objectName);
    }

    // Links the image. A program that refers to a symbol that nothing defines
    // is an error only when it uses that symbol (ADR-0009), and the native link
    // has no reference at all to a symbol of code that the compiler drops. So
    // the image leaves out each linked symbol that the linker does not find.
    private void link(
        in Commands commands,
        in ImageSource[] sources,
        in string staging,
    ) const {
        import std.algorithm.iteration: joiner, map, uniq;
        import std.algorithm.searching: any;
        import std.algorithm.sorting: sort;
        import std.array: array;
        import std.file: write;
        import std.path: buildPath;
        import snakebite.image.linkedsymbols:
            definedOf, linkedSymbolsModule, undefinedSymbols;
        import snakebite.image.rootexports: RootExport;
        import snakebite.image.rootexports: activationName;

        if (!commands.compileSymbols.length
                && !(linksCode && sources.any!(source => source.rootExports.length != 0))) {
            runCompiler("linking", commands.link);
            return;
        }
        // The arguments of the project can make the linker accept an undefined
        // symbol. The loader then refuses the image. The last of two such
        // options counts.
        enum reportUndefined = ["-L--no-undefined", "-L--no-demangle"];
        // Each link that fails gives a shorter list.
        const(LinkedSymbol)[] symbols = sources
            .map!(source => source.linkedSymbols.dup)
            .joiner
            .array
            .sort
            .uniq!((a, b) => a.name == b.name)
            .array;
        const(RootExport)*[string] candidates;
        foreach (ref source; sources)
            foreach (ref exported; source.rootExports)
                candidates[exported.symbol] = &exported;
        RootExport[] exports;
        string[] arguments = commands.link.dup;
        for (;;) {
            if (commands.compileSymbols.length) {
                staging.buildPath(symbolsSourceName)
                    .write(linkedSymbolsModule(symbols));
                runCompiler("compilation", commands.compileSymbols);
            }
            const linked = compilerResult(arguments ~ reportUndefined);
            if (linked.status == 0)
                return;
            const previous = exports.length;
            foreach (name; undefinedSymbols(linked.output).keys)
                if (const found = name in candidates) {
                    exports ~= **found;
                    candidates.remove(name);
                }
            if (exports.length != previous) {
                exports.sort!((a, b) => a.symbol < b.symbol);
                arguments = commands.link[0 .. 1].dup
                    ~ rootArguments(exports, staging)
                    ~ commands.link[1 .. $].dup
                    ~ ["-L-init=" ~ activationName];
                continue;
            }
            const defined = symbols.definedOf(linked.output);
            if (defined.length == symbols.length)
                break;
            symbols = defined;
        }
        runCompiler("linking", arguments);
    }

    // Emit the root definitions in a separate object, so that the linker
    // can wrap the references. The aliases name the original definitions.
    private string[] rootArguments(
        in RootExport[] exports,
        in string staging,
    ) const {
        import snakebite.image.rootexports:
            activationSource, forwarderSource, originalName, providerName,
            providerSource;
        import std.array: Appender;
        import std.file: write;
        import std.format: formattedWrite;
        import std.path: buildPath;

        const forwarders = staging.buildPath("root-forwarders.d");
        const forwarderObject = staging.buildPath("root-forwarders.o");
        const aliasedObject = staging.buildPath("root-aliases.o");
        const providerSourceFile = staging.buildPath("root-provider.d");
        const provider = staging.buildPath(providerName);
        const activate = staging.buildPath("root-activation.c");
        const activateObject = staging.buildPath("root-activation.o");
        const locals = staging.buildPath("root-symbols.map");

        forwarders.write(forwarderSource(exports));
        runCompiler("compilation", [_executable] ~ _compileFlags ~ _importFlags
            ~ ["-betterC", forwarders, "-of=" ~ forwarderObject,
                "-makedeps=" ~ staging.buildPath(rootDependenciesName)]);
        string[] aliases;
        Appender!string visibility;
        visibility.put("{ local:\n");
        foreach (index, exported; exports) {
            aliases ~= ["-Xlinker", "--defsym=" ~ originalName(index) ~ "="
                ~ exported.symbol];
            visibility.formattedWrite!"    %(%s%);\n"([exported.symbol]);
        }
        visibility.put("};\n");
        locals.write(visibility[]);
        runCompiler("root export alias link", ["cc", "-r", "-nostdlib"]
            ~ aliases ~ [forwarderObject, "-o", aliasedObject]);
        providerSourceFile.write(providerSource(exports));
        runCompiler("root export provider link", [_executable, "-betterC",
            "-shared", "-L-soname=$ORIGIN/" ~ providerName,
            providerSourceFile, "-of=" ~ provider]);
        activate.write(activationSource(_linkArguments.initializer));
        runCompiler("root export activation compilation", ["cc", "-fPIC", "-c",
            "-Wno-prio-ctor-dtor", activate, "-o", activateObject]);
        return [activateObject, aliasedObject, provider,
            "-L--version-script=" ~ locals];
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
        import std.algorithm.searching: any, countUntil, startsWith;
        import std.array: array, join;
        import std.path: absolutePath, buildPath, relativePath;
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
        const objectFile = objectPath(staging);
        const dependencyFlag = makeDependencies.length
            ? ["-makedeps=" ~ makeDependencies] : null;
        Commands result;
        result.imageModule = imageModuleText(
            sources.map!(source => source.moduleName).array, deferStartup);
        result.compile = [_executable] ~ _compileFlags ~ _importFlags
            ~ dependencyFlag ~ [modulePath(staging)] ~ sourcePaths
            ~ ["-of=" ~ objectFile];
        result.linkerResponse = _dependencyFlags.map!(argument =>
            "\"" ~ argument.replace("\\", "\\\\").replace("\"", "\\\"")
            ~ "\"").join("\n");
        const refersToSymbols = decidesSymbols
            && sources.any!(source => source.linkedSymbols.length != 0);
        const symbolsObject = staging.buildPath(symbolsObjectName);
        if (refersToSymbols)
            result.compileSymbols = [_executable] ~ _compileFlags ~ [
                "-betterC",
                staging.buildPath(symbolsSourceName),
                "-of=" ~ symbolsObject,
            ];
        // The compiler gives the linker the path of the response file after a
        // comma, where a comma of the path would end it. The link runs in the
        // current directory, as dub runs the native one, so that a relative
        // path in an argument means the same file.
        const responseDirectory =
            staging.length ? staging.absolutePath.relativePath : staging;
        // dub gives the linker the files first, then this option, then the
        // flags.
        const arguments = _linkArguments.arguments;
        const numFiles = arguments.countUntil!(
            argument => argument.startsWith("-"));
        const firstFlag = numFiles < 0 ? arguments.length : numFiles;
        result.link = [_executable] ~ _linkFlags ~ startupFlags
            ~ ["-Xcc=-Wl,@" ~ responseDirectory.buildPath(linkerResponseName)]
            ~ [objectFile]
            ~ (refersToSymbols ? [symbolsObject] : null)
            ~ arguments[0 .. firstFlag]
            ~ ["-L--no-as-needed"]
            ~ arguments[firstFlag .. $]
            ~ (decidesSymbols ? [
                "-L--dependency-file=" ~ staging.buildPath(linkerDependenciesName),
            ] : null)
            ~ ["-of=" ~ staging.buildPath(imageName)];
        return result;
    }
}


// Each input has a phony rule after the main rule. BFD and mold can put
// unescaped spaces in a name, so the main rule cannot be split into words.
private string[] linkedInputs(in string depfile, in string staging) {
    import std.algorithm.iteration: uniq;
    import std.algorithm.searching: endsWith, startsWith;
    import std.algorithm.sorting: sort;
    import std.array: array;
    import std.file: exists, isFile, readText;
    import std.path: absolutePath, buildNormalizedPath, dirSeparator;
    import std.string: lineSplitter;

    const intermediate = staging.absolutePath.buildNormalizedPath ~ dirSeparator;
    string[] files;
    bool inPhonyRules;
    foreach (line; depfile.readText.lineSplitter) {
        if (!inPhonyRules) {
            inPhonyRules = line.length == 0;
            continue;
        }
        if (!line.endsWith(":"))
            continue;
        // LLD escapes names in the phony rules as well.
        auto file = line[0 .. $ - 1];
        if (!file.exists)
            file = unescapedMakePath(file);
        const path = file.absolutePath.buildNormalizedPath;
        if (!path.startsWith(intermediate) && path.exists && path.isFile) {
            files ~= path;
            files ~= thinArchiveMembers(path);
        }
    }
    return files.sort.uniq.array;
}


// The host D compiler writes one escaped path per line of its make rule.
private string[] forwarderInputs(in string depfile, in string staging) {
    import std.algorithm.searching: startsWith;
    import std.file: readText;
    import std.path: absolutePath, buildNormalizedPath, dirSeparator;
    import std.string: chomp, lineSplitter;

    const intermediate = staging.absolutePath.buildNormalizedPath ~ dirSeparator;
    string[] files;
    foreach (line; depfile.readText.lineSplitter) {
        enum indent = "  ";
        if (!line.startsWith(indent))
            continue;
        const file = line[indent.length .. $].chomp(" \\").unescapedMakePath
            .absolutePath.buildNormalizedPath;
        if (!file.startsWith(intermediate))
            files ~= file;
    }
    return files;
}


private string unescapedMakePath(in string path) {
    import std.string: replace;

    return path.replace("\\ ", " ").replace("\\#", "#")
        .replace("$$", "$").replace("\\\\", "\\");
}


// A GNU thin archive holds paths to its members. BFD and LLD report the
// archive in the depfile but leave out those paths. Read the member headers
// after the link, so the linker decides whether an archive is valid.
private string[] thinArchiveMembers(in string archive) {
    import std.algorithm.searching: all, findSplit, startsWith;
    import std.ascii: isDigit;
    import std.conv: to;
    import std.file: exists, isFile;
    import std.path: absolutePath, buildNormalizedPath, dirName;
    import std.stdio: File;
    import std.string: chomp, stripRight;

    enum signature = "!<thin>\n";
    scope file = File(archive, "rb");
    const archiveLength = file.size;
    char[signature.length] signatureBytes;
    if (archiveLength < signature.length
            || file.rawRead(signatureBytes[]) != signature)
        return null;

    // GNU uses the ar header layout from ar.h. Only the symbol and name
    // tables have data in the archive. Their data ends on an even offset.
    enum nameWidth = 16, sizeOffset = 48, sizeEnd = 58, headerSize = 60;
    const directory = archive.dirName;
    // `auto`: the slice advances across the archive.
    auto remaining = file.rawRead(new char[archiveLength - signature.length]);
    const(char)[] names;
    string[] members;
    while (remaining.length >= headerSize) {
        const header = remaining[0 .. headerSize];
        remaining = remaining[headerSize .. $];
        if (header[sizeEnd .. headerSize] != "`\n")
            break;
        const name = header[0 .. nameWidth].stripRight;
        if (name == "/" || name == "/SYM64/" || name == "//") {
            const digits = header[sizeOffset .. sizeEnd].stripRight;
            if (digits.length == 0 || !digits.all!isDigit)
                break;
            const length = digits.to!ulong;
            if (length > remaining.length)
                break;
            if (name == "//")
                names = remaining[0 .. cast(size_t) length];
            const paddedLength = length + (length % 2);
            if (paddedLength > remaining.length)
                break;
            remaining = remaining[cast(size_t) paddedLength .. $];
            continue;
        }

        // An old GNU thin archive can add an offset into a regular archive
        // after the name offset. The other archive is the input in that case.
        const(char)[] member;
        if (name.startsWith("/")) {
            const digits = name[1 .. $].findSplit(":")[0];
            if (digits.length == 0 || !digits.all!isDigit)
                continue;
            const offset = digits.to!ulong;
            if (offset >= names.length)
                continue;
            member = names[cast(size_t) offset .. $].findSplit("/\n")[0];
        } else
            member = name.chomp("/");
        if (member.length != 0) {
            const path = member.idup.absolutePath(directory).buildNormalizedPath;
            // BFD permits a missing member when the link does not use it.
            if (path.exists && path.isFile)
                members ~= path;
        }
    }
    return members;
}


// The commands that one build of an image runs, and the text of the files
// that it writes. `ImageBuild.make` runs them and `ImageBuild.identity` reads
// them, so that no input of the build is in one and not in the other.
private struct Commands {
    string[] compile;
    // Compiles the references to the linked symbols, or is empty for a build
    // with none.
    string[] compileSymbols;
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

    string pathIn(in string directory) const {
        import std.digest.sha: sha256Of;
        import std.digest: toHexString;
        import std.path: buildPath;

        return directory.buildPath(fingerprint.sha256Of.toHexString ~ ".so");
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


private void runCompiler(in string phase, in string[] command) {
    import std.conv: text;

    const result = compilerResult(command);
    if (result.status != 0) {
        import snakebite.failure.report: SnakebiteException;

        throw new SnakebiteException(text("Dependency image ", phase,
            " failed\nCommand: ", command, "\n", result.output));
    }
}


private auto compilerResult(in string[] command) {
    import std.process: execute;

    return execute(command);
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

    // The image of the program with the source files `files` in `image`, and
    // whether the project needs one. While the recorded files are the ones of
    // the program, none of them changed, and `defersStartup` (`ImageSource`) is
    // the same, the recorded image source is the one of the program. Else
    // `source` finds it, which can be a walk of the program. Cold preparation
    // comes after that. It owns its build order and returns host data.
    public bool prepare(
        ref DependencyImage image,
        in SourceFiles files,
        in bool defersStartup,
        scope ImageSource delegate() source,
        scope Prepared delegate() coldPreparation,
        scope ImageLoader loader = null,
    ) const {
        // `auto`: the record keeps the new stamps.
        auto record = validRecord;
        auto roots = fileStamps(files.roots);
        auto imported = fileStamps(files.imported);
        if (!record.isNull
                && record.get.isDecidedBy(roots, imported, defersStartup))
            return load(record.get.image, image, loader);

        const known = source();
        if (!record.isNull && record.get.isOf(known)) {
            if (imported.length) {
                record.get.rootFiles = roots;
                record.get.importedFiles = imported;
                record.get.write(_path);
            }
            return load(record.get.image, image, loader);
        }

        // The image contains mutable loader addresses.
        auto prepared = coldPreparation();
        image = prepared.image;
        save(image.path, known, prepared.inputs, roots, imported);
        return image.path.length != 0;
    }

    // As `prepare`, for a caller that has not analysed the project with the
    // root files `roots`, so that the record says which files these import. The
    // caller starts no program with a C entry point. Null when the record does
    // not say the image source.
    public Nullable!bool restoreUnanalysed(
        ref DependencyImage image,
        in string[] roots,
        scope ImageLoader loader = null,
    ) const {
        const defersStartup = false;
        // `auto`: D compares no associative array that is `const` with a
        // mutable one.
        auto record = validRecord;
        if (record.isNull)
            return Nullable!bool.init;
        auto imported = fileStamps(record.get.importedFiles.keys);
        return record.get.isDecidedBy(
                fileStamps(roots), imported, defersStartup)
            ? Nullable!bool(load(record.get.image, image, loader))
            : Nullable!bool.init;
    }

    // Loads the image `path` to `image`. An empty path says that the project
    // needs no image.
    private static bool load(
        in string path, ref DependencyImage image, scope ImageLoader loader,
    ) {
        if (path.length)
            image = loader is null ? loadImage(path) : loader(path);
        return path.length != 0;
    }

    // The record, or null when the settings or a file that the build of the
    // image reads changed.
    private Nullable!ImageRecord validRecord() const {
        // `auto`: `prepare` changes it.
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
        string[string] rootFiles = null,
        string[string] importedFiles = null,
    ) const {
        const image = path.length ? [path] : null;
        ImageRecord(
            _settings,
            _compiler,
            sourceDigest(source.text),
            source.defersStartup,
            path,
            fileStamps(inputs ~ [_compiler] ~ image),
            rootFiles,
            importedFiles,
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

    bool isOf(in ImageSource source) const {
        return this.source == sourceDigest(source.text);
    }

    // Whether the source files with the stamps `roots` and `imported` decided
    // the image source, for a program with this `defersStartup`.
    bool isDecidedBy(
        string[string] roots,
        string[string] imported,
        in bool defersStartup,
    ) {
        return imported.length != 0
            && this.defersStartup == defersStartup
            && rootFiles == roots
            && importedFiles == imported;
    }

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
    import std.file: exists, isFile;
    import std.stdio: File;

    if (!path.exists || !path.isFile)
        return "missing";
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
