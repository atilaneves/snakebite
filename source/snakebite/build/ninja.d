module snakebite.build.ninja;


private:


// Writes the `build.ninja` of mode `build` of the dub project in the
// absolute directory `directory`, only when its text differs from the file,
// and the list of the program files that the build writes. The build reads
// the description of the dub project only here and in the command of the
// dependencies statement, which runs dub's build.
public void writeBuildFile(
    in string directory,
    in imported!"snakebite.build".Build build,
) {
    import snakebite.build: buildFiles, writeChanged;
    import snakebite.host.files: FileStamp;
    import snakebite.project.dub: dubBuildInputs, dubDescribeProject, dubSources;
    import std.algorithm.iteration: map;
    import std.algorithm.searching: any;
    import std.array: join;
    import std.datetime: Clock;
    import std.file: mkdirRecurse, setTimes;

    const started = Clock.currTime;
    auto description = dubDescribeProject(directory);
    const sources = dubSources(directory, description, resolvesLibraries: true);
    const files = buildFiles(directory, build);
    const compiles = compilesOf(files, directory, build, sources);
    const inputs = dubBuildInputs(description, sources.files);
    const text = buildFileText(
        files,
        directory,
        build,
        sources,
        compiles,
        inputs,
    );
    files.directory.mkdirRecurse;
    writeChanged(files.workingDirectoryFileName, sources.runDirectory(directory));
    writeChanged(
        files.programListFileName,
        compiles.map!(compile => compile.program ~ "\n").join,
    );
    if (writeChanged(files.ninjaFile, text))
        return;
    // Dub can create a missing input, such as its test runner, after ninja
    // checks the inputs. Record that it is already in the graph. Otherwise
    // ninja's restat preserves the image when the graph is the same.
    const createdInput = inputs.any!((path) {
        const stamp = FileStamp.of(path);
        return !stamp.isNull && stamp.get.isChangedSince(started);
    });
    if (createdInput) {
        const finished = Clock.currTime;
        setTimes(files.ninjaFile, finished, finished);
    }
}


// `files`, the configuration files of a compiler, as a command in `directory`
// finds them: a compiler looks in the directory of the command first.
private string[] configurationFiles(
    in string directory, lazy string[] files,
) {
    import snakebite.project.loading: ProjectDirectory;

    scope entered = ProjectDirectory(directory);
    return files;
}


// One compile statement.
private struct Compile {
    string program;
    string[] sources;
}


// The compiles of mode `build` (`Build` says which source files go into one
// compile). The program file of a compile is in the build files `files`, at
// the path in the project directory `directory` of its first source file.
// reggae names the object of a D package for the path of the package and the
// name of its first source file, joined with `_`; the program file is the
// path of that source file, because two packages can give one name with `_`,
// as `x/y_z` with `w` and `x/y` with `z_w`.
private Compile[] compilesOf(
    in imported!"snakebite.build".BuildFiles files,
    in string directory,
    in imported!"snakebite.build".Build build,
    in imported!"snakebite.project.dub".SourceSet sources,
) {
    import snakebite.build: Build;
    import snakebite.failure.report: internalFailure;
    import std.path: absolutePath, buildNormalizedPath, dirName;

    // The compiles of the compilation units: the source files that have one
    // key are one compilation unit. The compiles keep the order in which dub
    // gives the first source file of each compilation unit, because the
    // order of the program files decides which of two weak definitions is
    // kept and the order of the module constructors of modules that do not
    // import each other. The key is made from the normalised absolute path of
    // a source file, so that one directory has one key, whatever the spelling
    // of the path of the source file.
    Compile[] compilesOfKeys(alias keyOfPath)() {
        Compile[] compiles;
        size_t[string] indexOfKey;
        foreach (sourceFile; sources.files) {
            const path = sourceFile.absolutePath(directory).buildNormalizedPath;
            const key = keyOfPath(path);
            if (const index = key in indexOfKey)
                compiles[*index].sources ~= sourceFile;
            else {
                indexOfKey[key] = compiles.length;
                compiles ~= Compile(
                    programOfFirstSource(files.directory, directory, path),
                    [sourceFile],
                );
            }
        }
        return compiles;
    }

    final switch (build) with (Build) {
        case off:
            internalFailure("a build of mode off has no compile");
        case project:
            return [Compile(files.projectProgram, sources.files.dup)];
        case module_:
            return compilesOfKeys!(path => path);
        case package_:
            return compilesOfKeys!(path => path.dirName);
    }
}


// The program file in `buildDirectory` of the compile whose first source
// file is at the absolute path `firstSource`: its path relative to the
// project directory `directory`. A source file outside the project directory
// has a part `..`, which the path of the program file spells `_`; a part
// that starts with `_` has one more `_`, so that no two source files have
// one program file.
private string programOfFirstSource(
    in string buildDirectory,
    in string directory,
    in string firstSource,
) @safe {
    import std.algorithm.iteration: map;
    import std.algorithm.searching: startsWith;
    import std.path: buildPath, pathSplitter, relativePath, setExtension;

    static string spelled(in string part) {
        if (part == "..")
            return "_";
        return part.startsWith("_") ? "_" ~ part : part;
    }

    const relative = firstSource.relativePath(directory);
    const spelledPath = relative.pathSplitter.map!spelled.buildPath;
    return buildDirectory.buildPath(spelledPath).setExtension("sbc");
}


// The build statements: `build.ninja` itself, the compiles `compiles` of the
// source files of the root package, each to a program file and an image
// source, the libraries of the dub dependencies, and the dependency image of
// the image sources of all the compiles. `buildInputs` are the inputs of
// `build.ninja`: the paths whose change can change `sources`.
private string buildFileText(
    in imported!"snakebite.build".BuildFiles files,
    in string directory,
    in imported!"snakebite.build".Build build,
    in imported!"snakebite.project.dub".SourceSet sources,
    in Compile[] compiles,
    in string[] buildInputs,
) {
    import snakebite.build: Build, buildName, dubDependenciesOption,
        imageSourcePath;
    import snakebite.frontend.hostcompiler: compilerConfigurationFiles, hostCompiler,
        hostConfigurationFiles;
    import snakebite.image.preparation: compilerPath, defaultCompiler;
    import snakebite.image.rootexports: providerPath;
    import snakebite.project.dependencies: linkArguments;
    import std.algorithm.iteration: filter, map, uniq;
    import std.algorithm.searching: canFind;
    import std.algorithm.sorting: sort;
    import std.array: array, join;
    import std.file: exists, isFile, thisExePath;

    const sb = thisExePath;
    // The frontend of the compile reads the configuration of the compiler
    // that built `sb`. dub's build and the image run `compiler`.
    const compiler = compilerPath(defaultCompiler);
    const frontendConfiguration = configurationFiles(directory,
        hostConfigurationFiles(hostCompiler));
    const compilerConfiguration = configurationFiles(directory,
        compilerConfigurationFiles(compiler));
    // A configuration file changes the text: the statements name it. When it
    // is removed, `build.ninja` is made again without it.
    string[] linkerGeneratorInputs;
    const link = sources.linkArguments(directory, linkerGeneratorInputs);
    const linkOptions = link.arguments.map!(flag => "--lflag=" ~ flag).array;
    const generatorInputs = [sb] ~ buildInputs ~ frontendConfiguration
        ~ compilerConfiguration
        ~ linkerGeneratorInputs.map!existingAncestor.array;
    const variables = [
        "flags": sources.flags.compilerArguments
            .map!(argument => "--dflag=" ~ argument).array,
        "includes": sources.importPaths.map!(path => "-I" ~ path).array,
        "stringImports": sources.stringImportPaths
            .map!(path => "-J" ~ path).array,
    ];
    string text = "builddir = " ~ files.directory.ninjaValue ~ "\n";
    // ninja runs the commands in the directory that `sb` started in, which
    // the project state directory depends on. Each command gets the project
    // directory as an argument.
    text ~= rule(
        "generate",
        [sb, "--build=" ~ buildName(build), "--generate", directory],
        ["generator = 1", "restat = 1", "pool = console"],
    );
    text ~= rule(
        "dependencies",
        [sb, dubDependenciesOption, directory],
        ["$out"],
        ["restat = 1", "pool = console"],
    );
    // The one compile of the whole project gets the console, so that its
    // output reaches the terminal as `bin/sb` writes it. The other compiles
    // run at the same time, as the compiles of a native ninja build do: ninja
    // shows the output of each when it ends.
    const consolePool = build == Build.project ? ["pool = console"] : null;
    text ~= rule(
        "compile",
        [sb, directory],
        ["--compile=$out"] ~ commandVariables,
        ["depfile = $out.dep", "deps = gcc", "restat = 1"] ~ consolePool,
    );
    // ninja quotes the path of `$out` for the shell.
    text ~= rule(
        "image",
        [sb, directory],
        ["--image=$out"] ~ commandVariables,
        ["depfile = $out.dep", "deps = gcc", "pool = console"],
    );

    const namedFiles = link.files.filter!(path => path.exists && path.isFile)
        .array;
    // The outputs are the libraries that dub's build makes. A linker file
    // that exists before the build is an input of the image. `inputs` names
    // each name that the recipe of a package can have: only the files that
    // exist are inputs.
    const libraries = sources.dependencies.targets;
    const dependencyInputs = [sb, compiler] ~ compilerConfiguration
        ~ sources.dependencies.inputs.filter!(path => path.exists).array;
    // As reggae does for the inputs of `build.ninja`: a phony statement names
    // each input that no statement makes, so that a removed input is not an
    // error.
    const sourceInputs = (generatorInputs ~ (libraries.length ? dependencyInputs : null)
            ~ sources.files ~ frontendConfiguration ~ sources.linkerFiles
            ~ namedFiles)
        .filter!(path => !libraries.canFind(path)).array.dup.sort.uniq.array;

    text ~= statement(
        [
            files.ninjaFile,
            files.workingDirectoryFileName,
            files.programListFileName,
        ],
        "generate",
        null,
        generatorInputs,
    );
    text ~= statement(sourceInputs, "phony", null, null);
    const compileOptions =
        (sources.importedCFilesAreRoots ? ["--c-imports-are-roots"] : null)
        ~ linkOptions ~ sources.linkerFiles;
    // The compile statements depend on no other statement: an edit of an
    // imported module starts each compile whose dependency file names it.
    foreach (compile; compiles) {
        text ~= "\n" ~ statement(
            [compile.program],
            "compile",
            compile.sources,
            [sb] ~ frontendConfiguration,
            [imageSourcePath(compile.program)],
        );
        foreach (name; compilerVariables)
            text ~= statementVariable(name, variables[name]);
        text ~= statementVariable("options", compileOptions);
    }
    if (libraries.length)
        text ~= "\n" ~ statement(
            libraries,
            "dependencies",
            inputs: null,
            implicitInputs: dependencyInputs,
        );
    const imageSources = compiles
        .map!(compile => imageSourcePath(compile.program))
        .array;
    text ~= "\n" ~ statement(
        [files.image],
        "image",
        imageSources ~ sources.linkerFiles,
        [sb, compiler] ~ compilerConfiguration ~ namedFiles
            ~ (linkerGeneratorInputs.length ? [files.ninjaFile] : null),
        implicitOutputs: link.linksCode(sources.linkerFiles.length != 0)
            ? [providerPath(files.image)] : null,
    );
    foreach (name; compilerVariables)
        text ~= statementVariable(name, variables[name]);
    text ~= statementVariable("options", linkOptions);
    const defaults = compiles.map!(compile => compile.program).array
        ~ files.image;
    text ~= "\ndefault " ~ defaults.map!ninjaPath.join(" ") ~ "\n";
    return text;
}


// The creation of a search directory changes the first directory above it
// that exists. Until then there is no library inside it for ninja to watch.
private string existingAncestor(string path) @safe {
    import std.file: exists;
    import std.path: dirName;

    while (!path.exists)
        path = path.dirName;
    return path;
}


// The variables of a statement that hold the arguments of the compiler.
private enum compilerVariables = ["flags", "includes", "stringImports"];


// The variables that the compile and the image statements set.
private enum commandVariables =
    ["$flags", "$includes", "$stringImports", "$options", "$in"];


// A rule whose command is `words`, each one word for the shell.
private string rule(
    in string name,
    in string[] words,
    in string[] settings,
) {
    return rule(name, words, null, settings);
}


// A rule whose command is `words`, each one word for the shell, then the
// ninja variables `variables`, which ninja expands to words.
private string rule(
    in string name,
    in string[] words,
    in string[] variables,
    in string[] settings,
) {
    import std.algorithm.iteration: map;
    import std.array: array, join;

    const command = words.map!(word => word.shellQuoted.ninjaValue).array
        ~ variables;
    return "\nrule " ~ name ~ "\n"
        ~ "  command = " ~ command.join(" ") ~ "\n"
        ~ settings.map!(setting => "  " ~ setting ~ "\n").join;
}


private string shellQuoted(in string word) {
    import std.algorithm.searching: all, canFind;
    import std.string: replace;

    const plain = word.length && word.all!(c =>
        (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
        || (c >= '0' && c <= '9') || "-_=+/.,:@%".canFind(c));
    return plain ? word : "'" ~ word.replace("'", `'\''`) ~ "'";
}


// A build statement. `implicitOutputs` are outputs that `$out` does not
// name.
private string statement(
    in string[] outputs,
    in string rule,
    in string[] inputs,
    in string[] implicitInputs,
    in string[] implicitOutputs = null,
) {
    import std.algorithm.iteration: map;
    import std.array: join;

    const implicitOutputsText = implicitOutputs.length
        ? " |" ~ implicitOutputs.map!(output => " " ~ output.ninjaPath).join
        : "";
    const implicitInputsText = implicitInputs.length
        ? " |" ~ implicitInputs.map!(input => " " ~ input.ninjaPath).join
        : "";
    return "build " ~ outputs.map!ninjaPath.join(" ") ~ implicitOutputsText
        ~ ": " ~ rule ~ inputs.map!(input => " " ~ input.ninjaPath).join
        ~ implicitInputsText ~ "\n";
}


// A variable of a build statement whose value is the words of a command.
private string statementVariable(in string name, in string[] words) {
    import std.algorithm.iteration: map;
    import std.array: join;

    return "  " ~ name ~ " = "
        ~ words.map!shellQuoted.join(" ").ninjaValue ~ "\n";
}


// `path` in a build line: `$`, the space and the colon are ninja's.
private string ninjaPath(in string path) {
    import std.string: replace;

    return path.ninjaValue.replace(" ", "$ ").replace(":", "$:");
}


private string ninjaValue(in string text) {
    import std.algorithm.searching: canFind;
    import std.string: replace;

    if (text.canFind('\n'))
        throw new Exception("a name in a build of ninja has a new line: " ~ text);
    return text.replace("$", "$$");
}
