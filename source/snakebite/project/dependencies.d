module snakebite.project.dependencies;


private:

import snakebite.project.dub: SourceSet;


// Collects image data from a live program without resetting the frontend.
// `program` runs at most once, only when cache validation needs image source.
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


// As above, for a program that is compiled already, so that its `facts` are
// known.
public const(imported!"snakebite.image.dependency".DependencyImage)* prepareDependencies(
    in string directory,
    in SourceSet sources,
    ImageFacts facts,
    in imported!"snakebite.image.preparation".Optimise optimise,
) {
    return Preparation(directory, sources, optimise, Mode.compiled)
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
    // The files of the modules that the program imports: a change of one can
    // change the code of an instance that `source` declares.
    public string[] inputs;

    // The facts of a program with no instance that the image must hold.
    // `defersStartup` is as in `ImageSource`. The image source then imports
    // no module of the program, so there are no `inputs`.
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


// `compiled` is a project entry whose program is compiled before its image is
// prepared.
private enum Mode { live, projectEntry, compiled, startup }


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

        ImageFacts analysed;
        bool analysedOnce;
        ImageFacts analysis() {
            if (!analysedOnce) {
                // End scratch analysis before the cache can build or load an
                // image: its constructors can wait for frontend workers.
                analysed = _mode == Mode.startup
                    ? withScratchFrontend(facts)
                    : facts();
                analysed.source.defersStartup =
                    analysed.source.defersStartup && isProjectEntry;
                analysedOnce = true;
            }
            return analysed;
        }

        // The image source of a compiled program is known, so its record has
        // that in place of the root files. The other record says that the
        // instances of a program did not change since dmd found them, which a
        // compiled program cannot say, so each has its own file.
        const isCompiled = _mode == Mode.compiled;
        const recordName = isCompiled ? "compiled.json" : "project.json";
        const knownSource = isCompiled ? analysis.source.text : null;
        auto cache = ProjectImageCache(
            buildPath(_imageDirectory, recordName),
            settings ~ knownSource,
            isCompiled ? null : _sources.files,
        );
        auto image = new DependencyImage;
        const prepared = cache.prepare(*image,
            () => analysis.source.text,
            () {
                _sources.dependencies.build;
                DependencyImage built;
                if (analysis.source.declarations.length
                        || _sources.linkerFiles.length)
                    built = buildImage(analysis);
                return ProjectImageCache.Prepared(built,
                    watchedInputs(analysis.inputs));
            });
        return prepared ? image : null;
    }

    private bool isProjectEntry() const {
        final switch (_mode) with (Mode) {
            case projectEntry, compiled:
                return true;
            case live, startup:
                return false;
        }
    }

    // What decides the record of the project before any analysis. The text
    // of `_build` holds each of its fields.
    private string settings() const {
        import std.conv: text;
        import std.json: JSONValue;
        import std.process: environment;

        return text(_build, JSONValue(_sources.sourceOverrides),
            _sources.dependencies.identity, environment.get("DFLAGS", ""),
            environment.get("LFLAGS", ""),
            "\nprojectEntry:", isProjectEntry);
    }

    private DependencyImage buildImage(in ImageFacts analysis) const {
        import snakebite.image.preparation: prepareImage;

        return prepareImage(_build, analysis.source, analysis.inputs,
            _imageDirectory);
    }

    private string[] watchedInputs(in string[] analysisInputs) const {
        return analysisInputs ~ _sources.linkerFiles
            ~ _sources.dependencies.inputs;
    }
}
