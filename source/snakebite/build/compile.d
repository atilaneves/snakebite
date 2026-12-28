module snakebite.build.compile;


private:


// The command of the compile statement:
//
//   sb --compile=FILE DIR [--dflag=ARGUMENT]... [-IPATH]... [-JPATH]...
//      [--c-imports-are-roots] [--linker-decides-symbols] ROOT-FILE...
//
// It runs in the project directory DIR, where a compiler finds the
// configuration of the project, as `bin/sb DIR` does. It runs the frontend on
// the root files, loads no dependency image, and writes the program to FILE
// with the save of `--save`. Beside FILE it writes the image source of the
// program (`imageSourcePath`), with the linked symbols when the option for that
// is there, only when it changed, and `FILE.dep`: the
// files that the frontend read.
public int compile(string[] args) {
    import snakebite.backends.bytecode.jitsetting: JitSetting;
    import snakebite.build: imageSourcePath, writeChanged;
    import snakebite.build.dependencyfile: writeDependencyFile;
    import snakebite.driver.execution: loadedProject, saveProgram;
    import snakebite.frontend.compiler: FrontendFlags;
    import snakebite.project.dependencies: imageSource;
    import snakebite.project.dub: SourceSet;
    import snakebite.project.loading: ProjectDirectory;
    import std.getopt: getopt;
    import std.typecons: Flag;

    string output;
    string[] compilerArguments;
    string[] importPaths;
    string[] stringImportPaths;
    bool cImportsAreRoots;
    bool linkerDecidesSymbols;
    getopt(
        args,
        "compile", &output,
        "dflag", &compilerArguments,
        "I", &importPaths,
        "J", &stringImportPaths,
        "c-imports-are-roots", &cImportsAreRoots,
        "linker-decides-symbols", &linkerDecidesSymbols,
    );

    if (args.length < 2)
        throw new Exception("--compile needs the project directory");
    const directory = args[1];
    SourceSet sources;
    sources.files = args[2 .. $];
    sources.importPaths = importPaths;
    sources.stringImportPaths = stringImportPaths;
    sources.flags = FrontendFlags(compilerArguments);
    sources.importedCFilesAreRoots = cImportsAreRoots;
    scope entered = ProjectDirectory(directory);
    // The image that the load uses exists, so the frontend accepts what only
    // the image runs.
    const buildsDependencyImage = true;
    auto project = loadedProject(directory, sources, buildsDependencyImage);
    saveProgram(project.program, output, JitSetting.init);
    const source = imageSource(
        project.program,
        cast(Flag!"withLinkedSymbols") linkerDecidesSymbols,
    );
    writeChanged(imageSourcePath(output), source.text);
    writeDependencyFile(output ~ ".dep", output, directory);
    return 0;
}
