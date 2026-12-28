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
    // The files that the arguments name by path or can find in a search
    // directory they name. A library can appear after the current link.
    public string[] files;
    // A project can replace the linker's usual initializer.
    public string initializer;

    // `native` has the arguments of the host compiler for the native link. The
    // host compiler gives the linker what comes after `-L` or `-L=`.
    public this(in string[] native, in string directory = null) @safe {
        string[] generatorInputs;
        readArguments(native, directory, generatorInputs);
    }

    // The inputs of a build generator also include response files and the
    // directories where a link argument can find a new library.
    public this(
        in string[] native, in string directory, ref string[] generatorInputs,
    ) @safe {
        readArguments(native, directory, generatorInputs);
    }

    private void readArguments(
        in string[] native, in string directory, ref string[] generatorInputs,
    ) @safe {
        import std.algorithm.searching: canFind, findSplit, startsWith;
        import std.path: buildNormalizedPath;

        const expanded = expandedLinkArguments(native, directory, files);
        generatorInputs ~= files;
        string[] searchDirectories;
        string[] libraries;
        for (size_t index; index < expanded.length; ++index) {
            const argument = expanded[index];
            if (!argument.startsWith("-L")) {
                decideSymbols = true;
                arguments ~= argument;
                addFile(argument, directory);
                continue;
            }
            const word = forLinker(argument);
            const parts = word.findSplit("=");
            // The linker takes a long option with one or two dashes.
            const name = parts[0].startsWith("--")
                ? parts[0][1 .. $]
                : parts[0];
            const joinedLoaderValue = name.startsWith("-z") && name.length > 2;
            const option = joinedLoaderValue ? "-z" : name;
            // The value of an option is after `=` or is the next argument.
            const hasNext = !joinedLoaderValue && parts[1].length == 0
                && index + 1 < expanded.length && optionsWithValue.canFind(option);
            const value = joinedLoaderValue
                ? name[2 .. $]
                : (hasNext ? forLinker(expanded[index + 1]) : parts[2]);
            if (hasNext)
                ++index;
            if (isOnlyForExecutable(option, value))
                continue;
            if (option == "-init")
                initializer = value;
            arguments ~= argument;
            if (hasNext)
                arguments ~= expanded[index];
            decideSymbols = decideSymbols || !isOnlySetting(option);
            addFile(word, directory);
            addFile(value, directory);
            if (option == "-L" || option == "-library-path")
                searchDirectories ~= projectPath(value, directory);
            else if (word.startsWith("-L"))
                searchDirectories ~= projectPath(word[2 .. $], directory);
            else if (option == "-l" || option == "-library")
                libraries ~= value;
            else if (word.startsWith("-l"))
                libraries ~= word[2 .. $];
        }
        if (libraries.length)
            generatorInputs ~= searchDirectories;
        foreach (searchDirectory; searchDirectories)
            foreach (library; libraries)
                if (library.startsWith(":"))
                    files ~= buildNormalizedPath(searchDirectory, library[1 .. $]);
                else
                    foreach (extension; [".so", ".a"])
                        files ~= buildNormalizedPath(
                            searchDirectory, "lib" ~ library ~ extension,
                        );
    }

    private void addFile(in string word, in string directory) @safe {
        if (const path = existingPath(word, directory))
            files ~= path;
    }
}


private string forLinker(in string argument) @safe pure nothrow {
    import std.string: chompPrefix;

    return argument.chompPrefix("-L").chompPrefix("=");
}


private string existingPath(in string name, in string directory) @safe {
    import std.file: exists, isFile;

    if (!name.length)
        return null;
    const path = projectPath(name, directory);
    return path.exists && path.isFile ? path : null;
}


private string projectPath(in string name, in string directory) @safe {
    import std.file: getcwd;
    import std.path: absolutePath, buildNormalizedPath;

    return name.absolutePath(directory.length ? directory : getcwd)
        .buildNormalizedPath;
}


// GCC gives the linker the words after `-Wl,`. The linker reads more words
// from each response file, relative to the command's directory.
private string[] expandedLinkArguments(
    in string[] native, in string directory, ref string[] files,
) @safe {
    import std.algorithm.searching: startsWith;
    import std.algorithm.iteration: splitter;
    import std.file: readText;

    enum driverPrefix = "-Xcc=-Wl,";
    string[] expanded;
    bool[string] openResponses;
    void append(in string word) @safe {
        if (word.startsWith("@")) {
            // The associative array's remove operation takes a mutable key.
            auto path = existingPath(word[1 .. $], directory);
            if (path.length && path !in openResponses) {
                files ~= path;
                openResponses[path] = true;
                scope(exit) openResponses.remove(path);
                foreach (item; responseWords(path.readText))
                    append(item);
                return;
            }
        }
        expanded ~= "-L=" ~ word;
    }
    foreach (argument; native) {
        if (argument.startsWith("-L"))
            append(forLinker(argument));
        else if (argument.startsWith(driverPrefix))
            foreach (word; argument[driverPrefix.length .. $].splitter(','))
                append(word);
        else
            expanded ~= argument;
    }
    return expanded;
}


// The linker's response syntax groups single- and double-quoted text and
// takes the byte after a backslash literally.
private string[] responseWords(in string response) @safe pure {
    import std.array: Appender;
    import std.ascii: isWhite;

    string[] words;
    Appender!string word;
    char quote = 0;
    bool escaped;
    bool active;
    foreach (character; response) {
        if (escaped) {
            word.put(character);
            escaped = false;
        } else if (character == '\\') {
            escaped = true;
        } else if (quote) {
            if (character == quote)
                quote = 0;
            else
                word.put(character);
        } else if (character == '\'' || character == '"') {
            quote = character;
        } else if (character.isWhite) {
            if (active) {
                words ~= word[];
                word = Appender!string.init;
                active = false;
            }
            continue;
        } else {
            word.put(character);
        }
        active = true;
    }
    if (active)
        words ~= word[];
    return words;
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
    "-L", "-l", "-library", "-z", "-version-script", "-dynamic-list",
    "-export-dynamic-symbol",
    "-export-dynamic-symbol-list", "-init",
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
