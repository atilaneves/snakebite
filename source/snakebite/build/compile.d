module snakebite.build.compile;


private:


// The command of the compile statement:
//
//   sb --compile=FILE DIR [--dflag=ARGUMENT]... [-IPATH]... [-JPATH]...
//      [--c-imports-are-roots] [--lflag=ARGUMENT]... [LIBRARY]... ROOT-FILE...
//
// It runs in the project directory DIR, where a compiler finds the
// configuration of the project, as `bin/sb DIR` does. It runs the frontend on
// the root files, loads no dependency image, and writes the program to FILE
// with the save of `--save`. Beside FILE it writes the image source of the
// program (`imageSourcePath`) only when it changed, and `FILE.dep`, the
// files that the frontend read. The link arguments and library paths say
// which symbols the image needs from the program. The compile reads no library.
public int compile(string[] args) {
    import snakebite.backends.bytecode.jitsetting: JitSetting;
    import snakebite.build: imageSourcePath, writeChanged;
    import snakebite.build.dependencyfile: writeDependencyFile;
    import snakebite.driver.execution: loadedProject, saveProgram;
    import snakebite.frontend.compiler: FrontendFlags;
    import snakebite.image.linkarguments: LinkArguments;
    import snakebite.project.dependencies: imageSource;
    import snakebite.project.dub: isLinkerFile, SourceSet;
    import snakebite.project.loading: ProjectDirectory;
    import std.algorithm.iteration: filter;
    import std.array: array;
    import std.getopt: getopt;
    import std.typecons: Flag;

    string output;
    string[] compilerArguments;
    string[] linkerArguments;
    string[] importPaths;
    string[] stringImportPaths;
    bool cImportsAreRoots;
    getopt(
        args,
        "compile", &output,
        "dflag", &compilerArguments,
        "lflag", &linkerArguments,
        "I", &importPaths,
        "J", &stringImportPaths,
        "c-imports-are-roots", &cImportsAreRoots,
    );

    if (args.length < 2)
        throw new Exception("--compile needs the project directory");
    const directory = args[1];
    // `SourceSet.files` takes an array of strings with mutable elements.
    auto files = args[2 .. $];
    SourceSet sources;
    sources.files = files.filter!(file => !file.isLinkerFile).array;
    sources.importPaths = importPaths;
    sources.stringImportPaths = stringImportPaths;
    sources.flags = FrontendFlags(compilerArguments);
    sources.importedCFilesAreRoots = cImportsAreRoots;
    scope entered = ProjectDirectory(directory);
    const link = LinkArguments(linkerArguments);
    const hasDependencyLibraries = files.length != sources.files.length;
    // The image that the load uses exists, so the frontend accepts what only
    // the image runs.
    const buildsDependencyImage = true;
    auto project = loadedProject(directory, sources, buildsDependencyImage);
    saveProgram(project.program, output, JitSetting.init);
    const source = imageSource(
        project.program,
        cast(Flag!"withLinkedSymbols") link.decideSymbols,
        cast(Flag!"withRootExports") link.linksCode(hasDependencyLibraries),
    );
    writeChanged(imageSourcePath(output), source.text);
    writeDependencyFile(output ~ ".dep", output, directory);
    return 0;
}
