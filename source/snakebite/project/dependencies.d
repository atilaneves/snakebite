module snakebite.project.dependencies;


private:

import snakebite.project.dub: SourceSet;


// Collects image data from a live program without resetting the frontend. For
// startup without a live program, use `prepareStartupDependencies`.
public const(imported!"snakebite.image.dependency".DependencyImage)*
prepareDependencies(
    in string directory,
    in SourceSet sources,
    imported!"snakebite.program".Program program,
    in imported!"snakebite.image.preparation".Optimise optimise
        = imported!"snakebite.image.preparation".Optimise.yes,
    in bool projectEntry = true,
) {
    const mode = projectEntry ? Mode.projectEntry : Mode.live;
    return Preparation(directory, sources, optimise, mode).ofProgram(program);
}


// As above, for a program whose image `source` is known.
public const(imported!"snakebite.image.dependency".DependencyImage)*
prepareDependencies(
    in string directory,
    in SourceSet sources,
    in imported!"snakebite.image.preparation".ImageSource source,
    in imported!"snakebite.image.preparation".Optimise optimise,
) {
    import snakebite.image.preparation: SourceFiles;

    // The program did not say which files it imports.
    return Preparation(directory, sources, optimise, Mode.projectEntry)
        .prepared(SourceFiles.init, source.defersStartup, () => Analysis(source));
}


// Startup only: no live frontend session may exist. Analysis is exclusive
// and resets all frontend modules and caches, not an entry snapshot. Only
// host-owned image data leaves analysis. Image build and load run afterwards,
// so constructors can wait for workers that use the frontend. A clean cache
// hit does not analyse or reset. Unrelated stderr writers must be absent
// during analysis because diagnostic capture redirects process-wide fd 2.
public const(imported!"snakebite.image.dependency".DependencyImage)*
prepareStartupDependencies(
    in string directory,
    SourceSet sources,
    in imported!"snakebite.image.preparation".Optimise optimise
        = imported!"snakebite.image.preparation".Optimise.yes,
) {
    import snakebite.project.loading: loadProject;

    const buildsDependencyImage = true;
    return Preparation(directory, sources, optimise, Mode.startup).atStartup(
        () => loadProject(directory, sources, buildsDependencyImage).program,
    );
}


// Whether a program of `sources` can call code that is not D source, so that it
// needs an image also when no template instance needs one.
public bool linksCode(in SourceSet sources) @safe {
    return sources.linkArguments.linksCode(sources.linkerFiles.length != 0);
}


// Whether the arguments of the native link of `sources` can decide what a
// symbol of the program means.
public bool decidesSymbols(in SourceSet sources) @safe {
    return sources.linkArguments.decideSymbols;
}


public imported!"snakebite.image.linkarguments".LinkArguments linkArguments(
    in SourceSet sources, in string directory, ref string[] generatorInputs,
) @safe {
    import snakebite.image.linkarguments: LinkArguments;

    return LinkArguments(sources.linkerFlags, directory, generatorInputs,
        sources.dependencies.executableDirectory);
}


private imported!"snakebite.image.linkarguments".LinkArguments linkArguments(
    in SourceSet sources, in string directory = null,
) @safe {
    string[] generatorInputs;
    return sources.linkArguments(directory, generatorInputs);
}


// What the image needs to know of a program.
private struct Analysis {
    import snakebite.image.preparation: ImageSource;

    ImageSource source;
    // The files that the compile of `source` can read. A source with no
    // declarations imports no module of the program, so it has none.
    string[] inputs;
}


// The image source of `program`: what the image of a project entry needs
// from the root code, in the module of `sourceModuleName`.
public imported!"snakebite.image.preparation".ImageSource imageSource(
    imported!"snakebite.program".Program program,
    in imported!"std.typecons".Flag!"withLinkedSymbols" withLinkedSymbols,
    in imported!"std.typecons".Flag!"withRootExports" withRootExports,
) {
    import snakebite.frontend.compiler: withCompilerLock;
    import snakebite.image.preparation: ImageSource;
    import snakebite.project.imagesource: imageNeeds;

    ImageSource source;
    withCompilerLock({
        const needs = imageNeeds(program, withLinkedSymbols, withRootExports);
        source = ImageSource(
            sourceModuleName(program),
            defersStartup(program),
            needs.declarations,
            needs.linkedSymbols,
            needs.rootExports,
        );
    });
    return source;
}


// The name of the module of the image source of `program`. The image
// compiles the image sources of all the compiles of a build together, and
// each compile has other root modules.
private string sourceModuleName(imported!"snakebite.program".Program program) {
    import snakebite.frontend.dmd.functions: prettyNameOf;
    import std.algorithm.iteration: map;
    import std.algorithm.sorting: sort;
    import std.array: array, join;
    import std.conv: text;
    import std.digest.sha: sha1Of;
    import std.digest: toHexString;

    // `auto`: `sort` reorders the names in place.
    auto rootNames = program.rootModules.map!prettyNameOf.array;
    const digest = rootNames.sort.join("\n").sha1Of.toHexString;
    return text("snakebite_image_source_", digest);
}


// Whether the image of a project entry defers the start of its modules.
private bool defersStartup(imported!"snakebite.program".Program program) {
    return program.hasCEntryPoint && !program.checks.betterC;
}


private enum Mode { live, projectEntry, startup }


private struct Preparation {
    import snakebite.image.dependency: DependencyImage;
    import snakebite.image.preparation: ImageBuild, Optimise;

    private const(SourceSet) _sources;
    private ImageBuild _build;
    private Mode _mode;
    private string _imageDirectory;

    private this(in string directory, in SourceSet sources,
        in Optimise optimise, in Mode mode,
    ) {
        import snakebite.image.preparation: defaultCompiler;
        import snakebite.project.state: projectStateDirectory;
        import std.path: buildPath;

        _sources = sources;
        _build = ImageBuild(
            defaultCompiler,
            sources.importPaths,
            sources.stringImportPaths,
            sources.flags.compilerArguments,
            sources.linkerFiles,
            sources.linkArguments(directory),
            optimise,
        );
        _mode = mode;
        _imageDirectory = buildPath(projectStateDirectory(directory), "images");
    }

    private const(DependencyImage)* ofProgram(
        imported!"snakebite.program".Program program,
    ) {
        return prepared(
            filesOf(program),
            defersStartOf(program),
            () => analysisOf(program),
        );
    }

    // The image of a project that `load` analyses, only when the record does
    // not say the image source.
    private const(DependencyImage)* atStartup(
        scope imported!"snakebite.program".Program delegate() load,
    ) {
        import snakebite.frontend.compiler: withScratchFrontend;
        import snakebite.image.preparation: SourceFiles;

        // `auto`: the loader changes the image.
        auto image = new DependencyImage;
        const restored = cache.restoreUnanalysed(*image, _sources.files, &loadImage);
        if (!restored.isNull)
            return restored.get ? image : null;
        // End scratch analysis before the cache can build or load an image:
        // its constructors can wait for frontend workers.
        SourceFiles files;
        // `auto`: `prepared` gets a copy that can change.
        auto analysis = withScratchFrontend({
            // `auto`: the walk of the program changes it.
            auto program = load();
            files = filesOf(program);
            return analysisOf(program);
        });
        return prepared(files, analysis.source.defersStartup, () => analysis);
    }

    // The image of a program with the source files `files`. `analyse` runs only
    // when the record does not say the image source of these files.
    private const(DependencyImage)* prepared(
        in imported!"snakebite.image.preparation".SourceFiles files,
        in bool defersStartup,
        scope Analysis delegate() analyse,
    ) {
        import snakebite.image.preparation: prepareImage, ProjectImageCache;

        // `auto`: the loader changes the image.
        auto image = new DependencyImage;
        Analysis analysis;
        const hasImage = cache.prepare(*image, files, defersStartup, {
            analysis = analyse();
            return analysis.source;
        }, {
            _sources.dependencies.build;
            ProjectImageCache.Prepared built;
            if (analysis.source.declarations.length || _build.linksCode)
                built = prepareImage(_build, analysis.source, analysis.inputs,
                    _imageDirectory, &loadImage);
            built.inputs ~= _sources.dependencies.inputs;
            return built;
        }, &loadImage);
        return hasImage ? image : null;
    }

    // Relative loader paths use the directory where dub runs the program.
    private DependencyImage loadImage(in string path) const {
        import snakebite.image.dependency: openImage = loadImage;
        import snakebite.project.loading: ProjectDirectory;

        if (!_sources.workingDirectory.length)
            return openImage(path);
        scope entered = ProjectDirectory(_sources.workingDirectory);
        return openImage(path);
    }

    private imported!"snakebite.image.preparation".ProjectImageCache cache()
            const {
        import snakebite.image.preparation: ProjectImageCache;
        import std.path: buildPath;

        return ProjectImageCache(
            buildPath(_imageDirectory, "project.json"), settings);
    }

    private imported!"snakebite.image.preparation".SourceFiles filesOf(
        imported!"snakebite.program".Program program,
    ) const {
        import snakebite.image.preparation: SourceFiles;
        import snakebite.project.imagesource: importedFiles;

        return SourceFiles(_sources.files.dup, importedFiles(program));
    }

    private Analysis analysisOf(
        imported!"snakebite.program".Program program,
    ) const {
        import snakebite.image.preparation: ImageSource;
        import snakebite.project.imagesource: imageInputs, imageNeeds;
        import std.typecons: Flag;

        const withLinkedSymbols =
            cast(Flag!"withLinkedSymbols") _build.decidesSymbols;
        const withRootExports = cast(Flag!"withRootExports") _build.linksCode;
        const needs = imageNeeds(program, withLinkedSymbols, withRootExports);
        const source = ImageSource(
            ImageSource.soleModuleName,
            defersStartOf(program),
            needs.declarations,
            needs.linkedSymbols,
            needs.rootExports,
        );
        const hasDeclarations = source.declarations.length != 0;
        return Analysis(source, hasDeclarations ? imageInputs(program) : null);
    }

    // Whether the image defers the start of its modules for `program`. A
    // session runs no C entry point.
    private bool defersStartOf(
        imported!"snakebite.program".Program program,
    ) const {
        return isProjectEntry && defersStartup(program);
    }

    private bool isProjectEntry() const {
        final switch (_mode) with (Mode) {
            case projectEntry:
                return true;
            case live, startup:
                return false;
        }
    }

    // What decides the image, apart from its source and the files that its
    // build reads. The text of `_build` holds each of its fields.
    private string settings() const {
        import std.conv: text;
        import std.json: JSONValue;
        import std.process: environment;

        return text(_build, JSONValue(_sources.sourceOverrides),
            _sources.dependencies.identity, environment.get("DFLAGS", ""),
            environment.get("LFLAGS", ""));
    }
}
