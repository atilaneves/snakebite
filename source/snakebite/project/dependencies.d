module snakebite.project.dependencies;


private:

import snakebite.project.dub: SourceSet;


// Collects image data from a live program without resetting the frontend.
// For startup without a live program, use `prepareStartupDependencies`.
public const(imported!"snakebite.image.dependency".DependencyImage)* prepareDependencies(
    in string directory,
    in SourceSet sources,
    scope imported!"snakebite.program".Program delegate() program,
    in imported!"snakebite.image.preparation".Optimise optimise
        = imported!"snakebite.image.preparation".Optimise.yes,
    in bool projectEntry = true,
) {
    return Preparation(directory, sources, optimise, projectEntry
        ? Mode.projectEntry : Mode.live).run(() => imageFacts(program()));
}


// As above, for a program whose `facts` are known.
public const(imported!"snakebite.image.dependency".DependencyImage)*
prepareDependencies(
    in string directory,
    in SourceSet sources,
    ImageFacts facts,
    in imported!"snakebite.image.preparation".Optimise optimise,
) {
    return Preparation(directory, sources, optimise, Mode.projectEntry)
        .run(() => facts);
}


// Startup only: no live frontend session may exist. Analysis is exclusive
// and resets all frontend modules and caches, not an entry snapshot. Only
// host-owned image data leaves analysis. Image build and load run afterwards,
// so constructors can wait for workers that use the frontend. A clean cache
// hit does not analyse or reset. Unrelated stderr writers must be absent
// during analysis because diagnostic capture redirects process-wide fd 2.
public const(imported!"snakebite.image.dependency".DependencyImage)* prepareStartupDependencies(
    in string directory,
    SourceSet sources,
    in imported!"snakebite.image.preparation".Optimise optimise
        = imported!"snakebite.image.preparation".Optimise.yes,
) {
    import snakebite.project.loading: loadProject;

    const buildsDependencyImage = true;
    return Preparation(directory, sources, optimise, Mode.startup).run(
        () => imageFacts(
            loadProject(directory, sources, buildsDependencyImage).program,
        ),
    );
}


// What the dependency image of a program needs to know of the program.
public struct ImageFacts {
    import snakebite.image.preparation: ImageSource;

    public ImageSource source;
    // The files of the modules that the program imports, or null when the
    // maker of the facts does not know them.
    private string[] _importedFiles;

    // The files that the compile of `source` can read. A source with no
    // declarations imports no module of the program.
    private const(string)[] imageInputs() const return {
        return source.declarations.length ? _importedFiles : null;
    }

    // The facts of a program with no instance that the image must hold.
    // `defersStartup` is as in `ImageSource`.
    public static ImageFacts withNoInstance(in bool defersStartup) {
        enum noDeclarations = "";
        return ImageFacts(ImageSource(
            ImageSource.soleModuleName,
            defersStartup,
            noDeclarations,
        ));
    }
}


private ImageFacts imageFacts(
    imported!"snakebite.program".Program program,
) {
    import snakebite.frontend.compiler: withCompilerLock;
    import snakebite.image.preparation: ImageSource;
    import snakebite.project.imagesource: imageInputs;

    ImageFacts result;
    withCompilerLock({
        result = ImageFacts(
            imageSourceNamed(program, ImageSource.soleModuleName),
            imageInputs(program),
        );
    });
    return result;
}


// The image source of `program`: what the image of a project entry needs
// from the root code, in the module of `sourceModuleName`.
public imported!"snakebite.image.preparation".ImageSource imageSource(
    imported!"snakebite.program".Program program,
) {
    import snakebite.frontend.compiler: withCompilerLock;
    import snakebite.image.preparation: ImageSource;

    ImageSource source;
    withCompilerLock({
        source = imageSourceNamed(program, sourceModuleName(program));
    });
    return source;
}


// The image source of `program` in the module `moduleName`. The caller holds
// the compiler lock.
private imported!"snakebite.image.preparation".ImageSource imageSourceNamed(
    imported!"snakebite.program".Program program,
    in string moduleName,
) {
    import snakebite.image.preparation: ImageSource;
    import snakebite.project.imagesource: imageDeclarations;

    return ImageSource(
        moduleName,
        defersStartup(program),
        imageDeclarations(program),
    );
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
            sources.linkerFlags,
            optimise,
        );
        _mode = mode;
        _imageDirectory = buildPath(projectStateDirectory(directory), "images");
    }

    private const(DependencyImage)* run(scope ImageFacts delegate() facts) {
        import snakebite.image.preparation: ProjectImageCache;
        import snakebite.frontend.compiler: withScratchFrontend;
        import std.path: buildPath;

        const cache = ProjectImageCache(
            buildPath(_imageDirectory, "project.json"), settings);
        auto image = new DependencyImage;
        const isStartup = _mode == Mode.startup;
        // Only a startup asks the record before an analysis: a session does
        // not analyse the project for anything else. Each other caller has
        // the program that it is about to run, which says the image source.
        if (isStartup) {
            const restored = cache.restoreUnanalysed(*image);
            if (!restored.isNull)
                return restored.get ? image : null;
        }
        // End scratch analysis before the cache can build or load an image:
        // its constructors can wait for frontend workers.
        // `auto`: a session runs no C entry point.
        auto analysis = isStartup ? withScratchFrontend(facts) : facts();
        analysis.source.defersStartup =
            analysis.source.defersStartup && isProjectEntry;
        const sourceFiles = analysis._importedFiles.length
            ? _sources.files ~ analysis._importedFiles
            : null;
        const prepared = cache.prepare(*image, analysis.source, sourceFiles, {
            _sources.dependencies.build;
            DependencyImage built;
            if (analysis.source.declarations.length
                    || _sources.linkerFiles.length)
                built = buildImage(analysis);
            return ProjectImageCache.Prepared(built,
                watchedInputs(analysis.imageInputs));
        });
        return prepared ? image : null;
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

    private DependencyImage buildImage(in ImageFacts analysis) const {
        import snakebite.image.preparation: prepareImage;

        return prepareImage(_build, analysis.source, analysis.imageInputs,
            _imageDirectory);
    }

    private string[] watchedInputs(in string[] imageInputs) const {
        return imageInputs ~ _sources.linkerFiles
            ~ _sources.dependencies.inputs;
    }
}
