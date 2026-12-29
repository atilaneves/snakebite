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
        in string[] native,
        in string directory,
        ref string[] generatorInputs,
        in string executableDirectory,
    ) @safe {
        readArguments(native, directory, generatorInputs, executableDirectory);
    }

    // The dependency libraries and other link arguments can both give the
    // image code that can refer to the root program.
    public bool linksCode(in bool hasDependencyLibraries)
            const @safe pure nothrow @nogc {
        return hasDependencyLibraries || decideSymbols;
    }

    private void readArguments(
        in string[] native,
        in string directory,
        ref string[] generatorInputs,
        in string executableDirectory = null,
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
            const joinedValue = name.length > 2 && name.startsWith("-z", "-R");
            const option = joinedValue ? name[0 .. 2] : name;
            // The value of an option is after `=` or is the next argument.
            const hasNext = !joinedValue && parts[1].length == 0
                && index + 1 < expanded.length && optionsWithValue.canFind(option);
            const value = joinedValue
                ? word[2 .. $]
                : (hasNext ? forLinker(expanded[index + 1]) : parts[2]);
            if (hasNext)
                ++index;
            if (isOnlyForExecutable(option, value))
                continue;
            if (option == "-init")
                initializer = value;
            const valueFile = existingPath(value, directory);
            // With a file argument, -R gives the linker symbols to resolve.
            const readsSymbols = option == "-R" && valueFile.length != 0;
            const loaderPath = option == "-rpath" || (option == "-R" && !readsSymbols)
                ? withExecutableOrigin(value, executableDirectory)
                : value;
            if (hasNext) {
                const pathArgument = loaderPath == value
                    ? expanded[index] : "-L=" ~ loaderPath;
                arguments ~= argument;
                arguments ~= pathArgument;
            } else if (loaderPath != value) {
                const prefix = joinedValue ? option : parts[0] ~ "=";
                arguments ~= "-L=" ~ prefix ~ loaderPath;
            } else
                arguments ~= argument;
            decideSymbols = decideSymbols || readsSymbols || !isOnlySetting(option);
            addFile(word, directory);
            if (valueFile.length)
                files ~= valueFile;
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


// A dependency image can be loaded from a private path. The project's
// runtime search path still uses the directory of its native executable.
private string withExecutableOrigin(string value, in string directory)
        @safe pure {
    import std.algorithm.searching: find, startsWith;
    import std.array: Appender;
    import std.ascii: isAlphaNum;

    if (!directory.length)
        return value;
    enum plain = "$ORIGIN";
    enum braced = "${ORIGIN}";
    Appender!string result;
    for (;;) {
        const token = value.find('$');
        if (!token.length)
            return result[].length ? result[] ~ value : value;
        result.put(value[0 .. $ - token.length]);
        if (token.startsWith(braced)) {
            result.put(directory);
            value = token[braced.length .. $];
        } else if (token.startsWith(plain) && (token.length == plain.length
                || !(token[plain.length].isAlphaNum
                    || token[plain.length] == '_'))) {
            result.put(directory);
            value = token[plain.length .. $];
        } else {
            result.put('$');
            value = token[1 .. $];
        }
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
        || option.startsWith("-L");
}
