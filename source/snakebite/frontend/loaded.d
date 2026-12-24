// What dmd read for a whole program, and where it looked for what it read.
module snakebite.frontend.loaded;


private:


import dmd.dmodule: Module;


// What decided the declarations of the modules that a program imports. The
// paths are those that dmd used: a relative one is relative to the working
// directory.
public struct LoadedFiles {
    // The names of the modules that are no root modules and that dmd loaded,
    // or looked for and did not find. Sorted.
    public string[] modules;
    // Each file that dmd read. The root files are not here.
    public string[] files;
    // Each place where dmd looked for a file and found none. When a directory
    // of the path of the file does not exist, the place is that directory.
    public string[] places;
    // The indexes of the root modules that an imported module imports, itself
    // or through other modules.
    public size_t[] reachedRoots;
    // Whether dmd gives the same declarations again as long as the files, the
    // places and the reached root files do not change.
    public bool isComplete;
}


// Collects `LoadedFiles` while dmd loads a whole program.
package struct Loading {
    private bool _isActive;
    private bool _isComplete;
    // The modules that dmd did not find, as the names of their files with no
    // extension.
    private const(char)[][] _missingModules;
    private const(char)[][] _missingStringImports;
    private LoadedFiles _loaded;

    // Until `stop`, dmd gives the errors that it does not report to the
    // diagnostic handler too, which gives them to `noteGaggedError`.
    package void start() {
        import dmd.globals: global;

        this = Loading.init;
        _isActive = true;
        _isComplete = true;
        global.params.v.showGaggedErrors = true;
    }

    package void stop() {
        import dmd.globals: global;

        global.params.v.showGaggedErrors = false;
        _isActive = false;
    }

    package bool isActive() const @safe @nogc nothrow pure {
        return _isActive;
    }

    package LoadedFiles loaded() {
        return _loaded;
    }

    // A module or a file that dmd does not find in a `__traits(compiles)` or
    // an `is()` is no error of the program, and only this message of dmd
    // shows that dmd looked for it.
    package void noteGaggedError(
        const(char)* format, imported!"core.stdc.stdarg".va_list arguments,
    ) nothrow {
        import core.stdc.stdarg: va_arg, va_copy, va_end, va_list;
        import dmd.root.string: toDString;
        import std.algorithm.searching: canFind, startsWith;
        import std.path: stripExtension;
        import std.utf: byCodeUnit;

        const message = format.toDString;
        va_list copy;
        va_copy(copy, arguments);
        scope(exit) va_end(copy);

        // `Module.onFileReadError`, after "unable to read module".
        if (message.startsWith("Expected '%.*s' or '%.*s' in one of")) {
            const length = va_arg!int(copy);
            const name = va_arg!(const(char)*)(copy)[0 .. length];
            _missingModules ~= name.stripExtension;
        // The visit of `ImportExp`.
        } else if (message.startsWith("file `%s` cannot be found")) {
            const literal = va_arg!(const(char)*)(copy).toDString;
            // The name with quotes, as D source text. A name with an escape
            // sequence is not read back here.
            if (literal.byCodeUnit.canFind('\\') || literal.length < 2)
                _isComplete = false;
            else
                _missingStringImports ~= literal[1 .. $ - 1];
        // A file that dmd found and could not read.
        } else if (message.startsWith("importing package '%s' requires")
                || message.startsWith("cannot read file `%s`"))
            _isComplete = false;
    }

    // Collects what dmd loaded for the valid program of `rootModules`. The
    // import paths of the program must still be in effect.
    package void finish(Module[] rootModules) {
        import dmd.astenums: FileType, PKG;
        import dmd.dmodule: Package;
        import std.algorithm.iteration: uniq;
        import std.algorithm.searching: any;
        import std.algorithm.sorting: sort;
        import std.array: array;
        import snakebite.frontend.compiler: filesRead;

        Search search;
        // The files that dmd found with a search that is repeated here.
        bool[const(char)[]] explained;
        bool[Package] seenPackages;
        foreach (module_; Module.amodules) {
            // The files that the C preprocessor read are not known.
            if (module_.filetype == FileType.c)
                _isComplete = false;
            foreach (file; module_.contentImportedFiles)
                explained[search.stringImportFound(file)] = true;
            if (module_.isRoot)
                continue;

            const name = fileNameOf(module_);
            const file = module_.srcfile.toString;
            if (search.module_(name) != file)
                _isComplete = false;
            explained[file] = true;
            for (auto parent = module_.parent; parent; parent = parent.parent) {
                auto package_ = parent.isPackage;
                if (package_ is null || package_ in seenPackages)
                    continue;
                seenPackages[package_] = true;
                // dmd looked for the module of the package and found none.
                if (package_.isPkgMod == PKG.package_)
                    search.module_(fileNameOf(package_));
            }
        }
        foreach (name; _missingModules)
            search.missingModule(name);
        foreach (name; _missingStringImports)
            search.missingStringImport(name);

        _loaded.files = filesRead.sort.uniq.array;
        foreach (file; _loaded.files)
            // dmd read a file of a module and then did not keep the module.
            if (file !in explained)
                _isComplete = false;
        _loaded.reachedRoots = reachedRoots(rootModules);
        const rootDependsOnTime = _loaded.reachedRoots
            .any!(index => rootModules[index].src.dependsOnTime);
        if (rootDependsOnTime
                || _loaded.files.any!(file => file.textOf.dependsOnTime))
            _isComplete = false;

        _loaded.modules = search.modules.sort.uniq.array;
        _loaded.places = search.places.sort.uniq.array;
        _loaded.isComplete = _isComplete;
    }
}


// Repeats the searches for files of dmd, to find the places where dmd found
// none.
private struct Search {
    import dmd.root.filename: FileName;

    private string[] modules;
    private string[] places;

    // The file of the module whose file name with no extension is `name`, or
    // null. dmd searches in this order (`FileManager.lookForSourceFile`).
    private const(char)[] module_(in char[] name) {
        import dmd.globals: global;
        import std.array: replace;

        static immutable endings =
            [".di", ".d", "/package.di", "/package.d", ".i", ".h", ".c"];

        modules ~= name.replace("/", ".").idup;
        // dmd tries the working directory after the import paths.
        foreach (index; 0 .. global.path.length + 1) {
            const directory = index < global.path.length
                ? global.path[index].path.fromC : null;
            foreach (ending; endings) {
                const candidate = FileName.combine(directory, name ~ ending);
                if (FileName.exists(candidate) == isFile)
                    return candidate;
                addPlace(candidate);
            }
        }
        return null;
    }

    // As `module_`, for a module that dmd did not find. dmd can have looked
    // for the module of each package of its name too.
    private void missingModule(in char[] name) {
        foreach (index, c; name)
            if (c == '/')
                module_(name[0 .. index]);
        module_(name);
    }

    // `file` is the file that dmd found for a string import, which is not in
    // a string import path before the one that has it. Returns `file`.
    private const(char)[] stringImportFound(const(char)* file) {
        import dmd.globals: global;
        import std.algorithm.searching: endsWith, startsWith;

        const found = file.fromC;
        // The name in the import expression is what follows the path. More
        // than one path can be the start of `found`: each gives a name.
        foreach (index, path; global.filePath[]) {
            const directory =
                path.fromC ~ (path.fromC.endsWith("/") ? "" : "/");
            if (found.startsWith(directory))
                foreach (earlier; global.filePath[][0 .. index])
                    addPlace(FileName.combine(
                        earlier.fromC, found[directory.length .. $]));
        }
        return found;
    }

    private void missingStringImport(in char[] name) {
        import dmd.globals: global;

        foreach (path; global.filePath[])
            addPlace(FileName.combine(path.fromC, name));
    }

    private void addPlace(in char[] file) {
        import std.path: dirName;

        const(char)[] place = file;
        while (true) {
            const directory = place.dirName;
            if (directory == "." || FileName.exists(directory) != isMissing)
                break;
            place = directory;
        }
        places ~= place.idup;
    }

    // Two results of `FileName.exists`.
    private enum isMissing = 0, isFile = 1;
}


private const(char)[] fromC(const(char)* text) {
    import dmd.root.string: toDString;

    return text.toDString;
}


// The name of the file of the module or package `package_`, with no
// extension, that dmd looks for.
private const(char)[] fileNameOf(
    imported!"dmd.dmodule".Package package_,
) {
    const(char)[] name = package_.ident.toString;
    for (auto parent = package_.parent; parent; parent = parent.parent)
        name = parent.ident.toString ~ "/" ~ name;
    return name;
}


// The text of `file`, which dmd read.
private const(ubyte)[] textOf(in char[] file) {
    import dmd.globals: global;
    import dmd.root.filename: FileName;

    return global.fileManager.getFileContents(FileName(file));
}


// Whether `text` can have a value that is different in each compile. A word in
// a comment counts too.
private bool dependsOnTime(in ubyte[] text) {
    import std.algorithm.searching: any, canFind;
    import std.string: representation;

    static immutable words = ["__DATE__", "__TIME__", "__TIMESTAMP__"];
    return words.any!(word => text.canFind(word.representation));
}


private size_t[] reachedRoots(Module[] rootModules) {
    import std.algorithm.searching: canFind;

    bool[Module] reached;
    void visitImportsOf(Module importer) {
        foreach (module_; importer.aimports)
            if (module_.isRoot && module_ !in reached) {
                reached[module_] = true;
                visitImportsOf(module_);
            }
    }
    foreach (module_; Module.amodules)
        if (!module_.isRoot)
            visitImportsOf(module_);

    size_t[] indexes;
    foreach (index, module_; rootModules)
        if (module_ in reached)
            indexes ~= index;
    return indexes;
}
