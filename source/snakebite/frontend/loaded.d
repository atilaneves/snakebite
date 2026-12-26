// What dmd read for a whole program, and where it looked for what it read.
module snakebite.frontend.loaded;


private:


import dmd.dmodule: Module;


// What decided the declarations of the modules that a program imports. The
// paths are those that dmd used: a relative one is relative to the working
// directory.
public struct LoadedFiles {
    // The path of each file that dmd read. The root files are not here.
    public string[] fileNames;
    // Each path where dmd looked for a file and found none. When a directory
    // of the path does not exist, the place is that directory.
    public string[] places;
    // The indexes of the root modules that an imported module imports, itself
    // or through other modules.
    public size_t[] reachedRoots;
    // Places in function bodies of the root modules. An edit of such a body
    // can change what dmd finds in the imported modules. An edit of another
    // body changes it only if dmd then loads a module that it did not load,
    // or loads modules that import each other in another order.
    public RootPlace[] decidingPlaces;
    // Whether each function body of the root modules can be such a body.
    public bool dependsOnAllBodies;
    // Whether dmd gives the same declarations again as long as the files, the
    // places and the reached root files do not change, and gives no output.
    public bool isComplete;
}


// A byte in the text of the root module with the index `root`.
public struct RootPlace {
    public size_t root;
    public uint offset;
}


// Collects `LoadedFiles` while dmd loads a whole program.
//
// dmd analyses the declarations of the root modules first, and then the
// function bodies that the declarations did not need. The first part is the
// same again when the same text decides it: the declarations, and the bodies
// that dmd read for them. After it, dmd is done with each module that it
// loaded, so a body can only decide what a module that dmd loads later finds.
package struct Loading {
    import core.stdc.stdarg: va_list;
    import dmd.dscope: Scope;
    import dmd.func: FuncDeclaration;
    import dmd.location: Loc;
    import dmd.statement: Statement;
    import std.array: Appender;

    // A statement in the analysis of dmd, and the function that has it.
    private static struct Analysed {
        private Loc _place;
        private FuncDeclaration _function;
    }

    // The modules that dmd loaded for one statement, as indexes in its list
    // of modules, and the places that made dmd load them.
    private static struct LateLoad {
        private size_t _start;
        private size_t _end;
        private Loc[] _causes;
    }

    // The statements that dmd is in, the outer ones first.
    private Appender!(Analysed[]) _statements;
    private bool _isInDeclarations = true;
    // The statements of root modules that dmd read for the declarations.
    private Appender!(Loc[]) _neededStatements;
    private size_t _numKnownModules;
    private LateLoad[] _lateLoads;

    private bool _isComplete = true;
    // The modules that dmd did not find, as the names of their files with no
    // extension.
    private const(char)[][] _missingModules;
    private const(char)[][] _missingStringImports;
    private LoadedFiles _loaded;

    package LoadedFiles loaded() {
        return _loaded;
    }

    package void startStatement(Statement statement, Scope* scope_) {
        noteLoads;
        _statements.put(Analysed(statement.loc, scope_.func));
        if (_isInDeclarations && scope_._module.isRoot)
            _neededStatements.put(statement.loc);
    }

    package void endStatement() {
        noteLoads;
        _statements.shrinkTo(_statements[].length - 1);
    }

    // The declarations are analysed. dmd goes on with the function bodies.
    package void startBodies() {
        noteLoads;
        _isInDeclarations = false;
    }

    // Notes the modules that dmd loaded since the last call: the statements
    // did not change since then.
    private void noteLoads() {
        const numModules = Module.amodules.length;
        if (numModules == _numKnownModules)
            return;
        if (!_isInDeclarations)
            _lateLoads ~= LateLoad(_numKnownModules, numModules, causes);
        _numKnownModules = numModules;
    }

    // The places of the statements that dmd is in, and of the instances of the
    // templates that have them: dmd can analyse the body of an instance after
    // the statement that made the instance.
    private Loc[] causes() {
        Loc[] places;
        foreach (analysed; _statements[]) {
            places ~= analysed._place;
            // A statement in a `typeof` is in no function.
            if (analysed._function is null)
                continue;
            // `auto`: the loops go to the outer symbols and instances.
            auto symbol = analysed._function.parent;
            for (; symbol; symbol = symbol.parent) {
                auto instance = symbol.isTemplateInstance;
                for (; instance; instance = instance.tinst)
                    places ~= instance.loc;
            }
        }
        return places;
    }

    // Finds the bodies that decided the declarations of the imported modules.
    private void findDecidingPlaces(Module[] rootModules) {
        import dmd.location: SourceLoc;
        import std.algorithm.searching: any;

        size_t[const(char)[]] roots;
        foreach (index, module_; rootModules)
            roots[module_.srcfile.toString] = index;
        // A place in the text of a string mixin has another file name.
        bool addPlace(in Loc place) {
            const root = SourceLoc(place).filename in roots;
            if (root is null)
                return false;
            _loaded.decidingPlaces ~= RootPlace(*root, place.fileOffset);
            return true;
        }
        foreach (place; _neededStatements[])
            addPlace(place);
        foreach (load; _lateLoads) {
            // What a module finds depends on the order only if it imports
            // itself through other modules, which are late ones too.
            const first = _lateLoads[0]._start;
            const hasOrder = Module.amodules[load._start .. load._end]
                .any!(module_ => importsItself(module_, first));
            if (!hasOrder)
                continue;
            size_t numPlaces;
            foreach (place; load._causes)
                numPlaces += addPlace(place);
            if (numPlaces == 0)
                _loaded.dependsOnAllBodies = true;
        }
    }

    // Whether `module_` imports itself through modules that have at least the
    // index `first` in the list of dmd.
    private static bool importsItself(Module module_, in size_t first) {
        bool[Module] late;
        foreach (loaded; Module.amodules[first .. Module.amodules.length])
            late[loaded] = true;
        bool visitImportsOf(Module importer) {
            foreach (imported_; importer.aimports) {
                if (imported_ is module_)
                    return true;
                if (late.remove(imported_) && visitImportsOf(imported_))
                    return true;
            }
            return false;
        }
        return visitImportsOf(module_);
    }

    // A module or a file that dmd does not find in a `__traits(compiles)` or
    // an `is()` is no error of the program, and only this message of dmd
    // shows that dmd looked for it.
    package void noteGaggedError(
        const(char)* format,
        va_list arguments,
    ) nothrow {
        import core.stdc.stdarg: va_arg, va_copy, va_end;
        import std.algorithm.searching: startsWith;
        import std.path: stripExtension;

        const message = format.fromC;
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
            const name = unquoted(va_arg!(const(char)*)(copy).fromC);
            if (name is null)
                _isComplete = false;
            else
                _missingStringImports ~= name;
        // A file that dmd found and could not read.
        } else if (message.startsWith("importing package '%s' requires")
                || message.startsWith("cannot read file `%s`"))
            _isComplete = false;
    }

    // The text of a string literal of D that has no escape sequence, or null
    // for another literal.
    private static const(char)[] unquoted(const(char)[] literal) nothrow {
        import std.algorithm.searching: canFind, endsWith, skipOver;
        import std.utf: byCodeUnit;

        enum quote = '"';
        auto rest = literal.byCodeUnit; // `auto`: `skipOver` changes it
        if (!rest.skipOver(quote) || !rest.endsWith(quote)
                || rest.canFind('\\'))
            return null;
        return rest.source[0 .. $ - quote.sizeof];
    }

    // Collects what dmd loaded for the valid program of `rootModules`. The
    // import paths of the program must still be in effect. `isSilent` says
    // that dmd printed nothing, such as the text of a `pragma(msg)`.
    package void finish(Module[] rootModules, in bool isSilent) {
        import dmd.astenums: FileType, PKG;
        import dmd.dmodule: Package;
        import std.algorithm.iteration: uniq;
        import std.algorithm.searching: any;
        import std.algorithm.sorting: sort;
        import std.array: array;
        import snakebite.frontend.compiler: filesRead;

        noteLoads;
        findDecidingPlaces(rootModules);
        Search search;
        // The files that dmd found with a search that is repeated here.
        bool[const(char)[]] explained;
        bool[Package] seenPackages;
        foreach (module_; Module.amodules) {
            // The files that the C preprocessor read are not known.
            if (module_.filetype == FileType.c)
                _isComplete = false;
            foreach (fileName; module_.contentImportedFiles) {
                search.foundStringImport(fileName.fromC);
                explained[fileName.fromC] = true;
            }
            if (module_.isRoot)
                continue;

            const fileName = module_.srcfile.toString;
            search.foundModule(searchNameOf(module_), fileName);
            explained[fileName] = true;
            for (auto parent = module_.parent; parent; parent = parent.parent) {
                // `auto`: the key of `seenPackages` is mutable.
                auto package_ = parent.isPackage;
                if (package_ is null || package_ in seenPackages)
                    continue;
                seenPackages[package_] = true;
                // dmd looked for the module of the package and found none.
                if (package_.isPkgMod == PKG.package_)
                    search.foundModule(searchNameOf(package_), null);
            }
        }
        foreach (name; _missingModules)
            search.missingModule(name);
        foreach (name; _missingStringImports)
            search.missingStringImport(name);

        _loaded.fileNames = filesRead.sort.uniq.array;
        // dmd read a file of a module and then did not keep the module.
        const readsUnexplained =
            _loaded.fileNames.any!(fileName => fileName !in explained);
        _loaded.reachedRoots = reachedRoots(rootModules);
        const rootDependsOnTime = _loaded.reachedRoots
            .any!(index => rootModules[index].src.dependsOnTime);
        const fileDependsOnTime = _loaded.fileNames
            .any!(fileName => fileName.textOf.dependsOnTime);

        _loaded.places = search._places.sort.uniq.array;
        _loaded.isComplete = _isComplete && isSilent && !search._differs
            && !readsUnexplained && !rootDependsOnTime && !fileDependsOnTime;
    }
}


// Repeats the searches for files of dmd, to find the places where dmd found
// none. dmd gives the file that a search found, but not the places that it
// tried before that, so the order of the places is a copy of the one in dmd
// (`FileManager.lookForSourceFile`, `FileName.searchPath`). The copy cannot be
// wrong without notice: each search here must end as the one of dmd did, with
// the same file or with none. If one does not, `_differs` is set, and the
// check of the program is not saved.
private struct Search {
    import dmd.root.filename: FileName;

    private string[] _places;
    private bool _differs;

    // dmd found `fileName` for the module with the search name `name`, or
    // null for none.
    private void foundModule(in char[] name, in char[] fileName) {
        if (moduleFileName(name) != fileName)
            _differs = true;
    }

    // dmd did not find the module. It can have looked for the module of each
    // package of its name too.
    private void missingModule(in char[] name) {
        foreach (index, c; name)
            if (c == '/')
                moduleFileName(name[0 .. index]);
        foundModule(name, null);
    }

    // The path of the file of the module with the search name `name`, or null.
    private const(char)[] moduleFileName(in char[] name) {
        import dmd.globals: global;
        import std.algorithm.iteration: map;
        import std.range: chain, only;

        static immutable endings =
            [".di", ".d", "/package.di", "/package.d", ".i", ".h", ".c"];

        const(char)[] workingDirectory = null;
        // dmd tries the working directory after the import paths.
        foreach (directory; global.path[]
                .map!(entry => entry.path.fromC)
                .chain(workingDirectory.only)) {
            foreach (ending; endings) {
                const candidate = FileName.combine(directory, name ~ ending);
                if (FileName.exists(candidate) == isFile)
                    return candidate;
                addPlace(candidate);
            }
        }
        return null;
    }

    // dmd found `fileName` for a string import. It is not in a string import
    // path before the one that has it.
    private void foundStringImport(in char[] fileName) {
        import dmd.globals: global;
        import std.algorithm.searching: endsWith, startsWith;

        bool isFound;
        // The name in the import expression is what follows the path. More
        // than one path can be the start of `fileName`: each gives a name.
        foreach (index, path; global.filePath[]) {
            const separator = path.fromC.endsWith("/") ? "" : "/";
            const directory = path.fromC ~ separator;
            if (!fileName.startsWith(directory))
                continue;
            const name = fileName[directory.length .. $];
            // The first of these paths is taken for the one of dmd. If it is
            // not, the worst is that `_differs` is set with no need.
            addEmptyPlaces(global.filePath[][0 .. index], name, !isFound);
            isFound = true;
        }
        if (!isFound)
            _differs = true;
    }

    private void missingStringImport(in char[] name) {
        import dmd.globals: global;

        addEmptyPlaces(global.filePath[], name, /*mustBeEmpty*/ true);
    }

    private void addEmptyPlaces(
        const(char*)[] directories,
        in char[] name,
        in bool mustBeEmpty,
    ) {
        foreach (directory; directories) {
            const candidate = FileName.combine(directory.fromC, name);
            if (mustBeEmpty && FileName.exists(candidate) != isMissing)
                _differs = true;
            addPlace(candidate);
        }
    }

    private void addPlace(in char[] fileName) {
        import std.path: dirName;

        const(char)[] place = fileName;
        while (true) {
            const directory = place.dirName;
            if (directory == "." || FileName.exists(directory) != isMissing)
                break;
            place = directory;
        }
        _places ~= place.idup;
    }

    // Two results of `FileName.exists`.
    private enum isMissing = 0, isFile = 1;
}


private const(char)[] fromC(const(char)* text) nothrow {
    import dmd.root.string: toDString;

    return text.toDString;
}


// What dmd looks for to find the file of the module or package `package_`: the
// name of the file with no extension.
private const(char)[] searchNameOf(imported!"dmd.dmodule".Package package_) {
    const(char)[] name = package_.ident.toString;
    for (auto parent = package_.parent; parent; parent = parent.parent)
        name = parent.ident.toString ~ "/" ~ name;
    return name;
}


// The text of the file `fileName`, which dmd read.
private const(ubyte)[] textOf(in char[] fileName) {
    import dmd.globals: global;
    import dmd.root.filename: FileName;

    return global.fileManager.getFileContents(FileName(fileName));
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
