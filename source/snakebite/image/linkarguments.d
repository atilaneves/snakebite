module snakebite.image.linkarguments;


private:


// The arguments of the native link of a project, as the link of its dependency
// image gets them. The linker decides which code a symbol means, so it gets
// each argument, in the order of the native link, but not the ones that an
// image cannot have.
public struct LinkArguments {
    // For the host compiler, which runs the linker.
    public const(string)[] arguments;
    // Whether an argument can decide what a symbol of the program means. Each
    // argument that is not known not to do so counts: that costs an image, and
    // never gives a wrong result.
    public bool decideSymbols;
    // The files that the arguments name by their path.
    public string[] files;

    // `native` has the arguments of the host compiler for the native link. The
    // host compiler gives the linker what comes after `-L` or `-L=`.
    public this(in string[] native) @safe {
        import std.algorithm.searching: canFind, findSplit, startsWith;
        import std.string: chompPrefix;

        for (size_t i; i < native.length; ++i) {
            const argument = native[i];
            if (!argument.startsWith("-L")) {
                decideSymbols = true;
                arguments ~= argument;
                addFile(argument);
                continue;
            }
            static string forLinker(in string argument) @safe {
                return argument.chompPrefix("-L").chompPrefix("=");
            }
            const word = forLinker(argument);
            const parts = word.findSplit("=");
            // The linker takes a long option with one or two dashes.
            const option = parts[0].startsWith("--")
                ? parts[0][1 .. $]
                : parts[0];
            // The value of an option is after `=` or is the next argument.
            const hasNext = parts[1].length == 0 && i + 1 < native.length
                && optionsWithValue.canFind(option);
            const value = hasNext ? forLinker(native[i + 1]) : parts[2];
            if (hasNext)
                ++i;
            if (isOnlyForExecutable(option, value))
                continue;
            arguments ~= argument;
            if (hasNext)
                arguments ~= native[i];
            decideSymbols = decideSymbols || !isOnlySetting(option);
            addFile(word);
            addFile(value);
        }
    }

    private void addFile(in string word) @safe {
        import std.file: exists, isFile;
        import std.path: absolutePath;
        import std.string: chompPrefix;

        // The linker reads more arguments from the file after `@`.
        const path = word.chompPrefix("@");
        if (path.length && path.exists && path.isFile)
            files ~= path.absolutePath;
    }
}


// They say what kind of executable the link makes. The image is a shared
// library.
private enum kindsOfExecutable = [
    "-static", "-static-pie", "-pie", "-no-pie", "-pic-executable",
];

// They say which symbols the executable shows to the dynamic loader. The
// backends need those of the image.
private enum shownSymbols = [
    "-version-script", "-dynamic-list", "-export-dynamic-symbol",
    "-export-dynamic-symbol-list", "-export-dynamic", "-E",
];

// Values of `-z`: they say how the loader maps the executable and when it
// looks up the symbols. With `nodlopen` the image would not load.
private enum loaderSettings = [
    "nodlopen", "defs", "now", "lazy", "relro", "norelro", "execstack",
    "noexecstack",
];

// They say where the linker and the loader find a library that another
// argument names.
private enum searchPaths = ["-library-path", "-rpath", "-rpath-link", "-R"];

// They say how the linker reads the libraries after them.
private enum librarySettings = [
    "-as-needed", "-no-as-needed", "-Bstatic", "-Bdynamic", "-dn", "-dy",
    "-push-state", "-pop-state", "-start-group", "-end-group", "-(", "-)",
];

// The options that take the next argument when they have no `=`, of those that
// this module knows.
private enum optionsWithValue = searchPaths ~ [
    "-L", "-z", "-version-script", "-dynamic-list", "-export-dynamic-symbol",
    "-export-dynamic-symbol-list",
];


private bool isOnlyForExecutable(in string option, in string value)
        @safe pure nothrow {
    import std.algorithm.searching: canFind;

    return kindsOfExecutable.canFind(option)
        || shownSymbols.canFind(option)
        || option == "-z" && loaderSettings.canFind(value);
}


private bool isOnlySetting(in string option) @safe pure {
    import std.algorithm.searching: canFind, startsWith;

    return searchPaths.canFind(option) || librarySettings.canFind(option)
        || option.startsWith("-L", "-R/");
}
