// What dmd read for a whole program, and where it looked for what it read.
module snakebite.frontend.loaded;


private:


// What decided the declarations of the modules that a program imports. As long
// as it does not change, dmd gives the same declarations again and gives no
// output. The paths are those that dmd used: a relative one is relative to the
// working directory.
public struct LoadedFiles {
    // The path of each file that dmd read. The root files are not here.
    public string[] fileNames;
    // Each path where dmd looked for a file and found none. When a directory
    // of the path does not exist, the path is that of the directory.
    public string[] emptyPaths;
    // The indexes of the root modules that an imported module imports, itself
    // or through other modules.
    public size_t[] reachedRoots;
    // The statements in the root modules that decide too. An edit of a
    // function body that has one can change what dmd finds in the imported
    // modules. An edit of another body changes it only if dmd then loads a
    // module that it did not load, or loads modules that import each other in
    // another order.
    public RootPosition[] decidingStatements;
    // What in the root modules decides with its line or its column too: the
    // template instances that have their own line, or the name of the function
    // around them, as an argument, and what made dmd load modules that import
    // each other.
    public RootPosition[] decidingPositions;
    // Whether each byte of the root modules can decide.
    public bool dependsOnAllText;
}


// A byte in the text of the root module with the index `root`.
public struct RootPosition {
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
    import dmd.dmodule: Module;
    import dmd.dscope: Scope;
    import dmd.func: FuncDeclaration;
    import dmd.location: Loc;
    import dmd.statement: Statement;
    import std.array: Appender;
    import std.typecons: Nullable;

    // A statement in the analysis of dmd, and the function that has it.
    private static struct Analysed {
        private Loc _location;
        private FuncDeclaration _function;
    }

    // The modules that dmd loaded for one statement, as indexes in its list
    // of modules, and the locations that made dmd load them.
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
    // The functions that dmd analysed for the declarations.
    private bool[FuncDeclaration] _neededFunctions;
    // The template instances for the declarations that have their own location
    // as an argument.
    private Loc[] _locatedInstances;
    // Whether an instance for the declarations can ask for the position of
    // each symbol.
    private bool _asksForPositions;
    private size_t _numKnownModules;
    private LateLoad[] _lateLoads;

    private bool _isComplete = true;
    // The modules that dmd did not find, as the names of their files with no
    // extension.
    private const(char)[][] _missingModules;
    private const(char)[][] _missingStringImports;
    // Null when it is not known if it would say all that decided, or when dmd
    // printed something.
    private Nullable!LoadedFiles _loaded;

    package Nullable!LoadedFiles loaded() {
        return _loaded;
    }

    package void startStatement(Statement statement, Scope* scope_) {
        noteLoads;
        _statements.put(Analysed(statement.loc, scope_.func));
        if (_isInDeclarations && scope_._module.isRoot)
            _neededStatements.put(statement.loc);
        if (_isInDeclarations && scope_.func)
            _neededFunctions[scope_.func] = true;
    }

    package void endStatement() {
        noteLoads;
        _statements.shrinkTo(_statements[].length - 1);
    }

    // The declarations are analysed. dmd goes on with the function bodies.
    package void startBodies() {
        noteLoads;
        _isInDeclarations = false;
        noteInstances;
    }

    // Notes what the templates of the instances say of positions.
    private void noteInstances() {
        import dmd.dtemplate: TemplateDeclaration, TemplateStats;
        import std.algorithm.searching: any;

        foreach (address, ref made; TemplateStats.stats) {
            // `auto`: dmd reads it as mutable.
            auto template_ = cast(TemplateDeclaration) address;
            // An instance can have an argument of its own for the parameter:
            // then the worst is a check that is not needed.
            const isLocated = (*template_.parameters)[].any!((parameter) {
                auto value = parameter.isTemplateValueParameter;
                return value && value.defaultValue
                    && value.defaultValue.hasLocation;
            });
            // A call of a function template makes an instance at the call.
            auto function_ = template_.onemember
                ? template_.onemember.isFuncDeclaration
                : null;
            if (isLocated || (function_ && function_.takesCallLocation))
                foreach (instance; (*made.allInstances)[])
                    _locatedInstances ~= instance.loc;
            _asksForPositions =
                _asksForPositions || template_.asksForPositions;
        }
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

    // The locations of the statements that dmd is in, and of the instances of
    // the templates that have them: dmd can analyse the body of an instance
    // after the statement that made the instance.
    private Loc[] causes() {
        Loc[] locations;
        foreach (analysed; _statements[]) {
            locations ~= analysed._location;
            // A statement in a `typeof` is in no function.
            if (analysed._function is null)
                continue;
            // `auto`: the loops go to the outer symbols and instances.
            auto symbol = analysed._function.parent;
            for (; symbol; symbol = symbol.parent) {
                auto instance = symbol.isTemplateInstance;
                for (; instance; instance = instance.tinst)
                    locations ~= instance.loc;
            }
        }
        return locations;
    }

    // Finds what in the root modules decided the declarations of the imported
    // modules.
    private void findDecidingText(
        Module[] rootModules,
        ref LoadedFiles loaded,
    ) {
        import dmd.location: SourceLoc;
        import std.algorithm.iteration: filter, map;
        import std.algorithm.searching: any;
        import std.array: array;

        size_t[const(char)[]] roots;
        foreach (index, module_; rootModules)
            roots[module_.srcfile.toString] = index;
        // A location in the text of a string mixin has another file name. dmd
        // computes that text from the same declarations and bodies, so it does
        // not change without them.
        RootPosition[] positionsOf(in Loc[] locations) {
            return locations
                .filter!(location => SourceLoc(location).filename in roots)
                .map!(location => RootPosition(
                    roots[SourceLoc(location).filename],
                    location.fileOffset,
                ))
                .array;
        }
        loaded.decidingStatements = positionsOf(_neededStatements[]);
        loaded.decidingPositions = positionsOf(_locatedInstances);
        // The location of a call is known only for a function template
        // (`noteInstances`). Another call can be anywhere.
        loaded.dependsOnAllText = _asksForPositions
            || _neededFunctions.byKey.any!(
                function_ => !function_.isFromTemplate
                    && function_.takesCallLocation,
            );
        foreach (load; _lateLoads) {
            // What a module finds depends on the order only if it imports
            // itself through other modules, which are late ones too.
            const first = _lateLoads[0]._start;
            const hasOrder = Module.amodules[load._start .. load._end]
                .any!(module_ => importsItself(module_, first));
            if (!hasOrder)
                continue;
            const positions = positionsOf(load._causes);
            if (positions.length == 0)
                loaded.dependsOnAllText = true;
            // A call or an instance there can have its line as an argument.
            loaded.decidingPositions ~= positions;
        }
    }

    // Whether `module_` imports itself through modules that have at least the
    // index `first` in the list of dmd.
    private static bool importsItself(Module module_, in size_t first) {
        bool[Module] late;
        foreach (loaded; Module.amodules[first .. Module.amodules.length])
            late[loaded] = true;
        return (module_ in reachedFrom!(
            imported_ => (imported_ in late) !is null,
        )([module_])) !is null;
    }

    // A module or a file that dmd does not find in a `__traits(compiles)` or
    // an `is()` is no error of the program, and only this message of dmd
    // shows that dmd looked for it. The messages are those of one version: with
    // another one, compare them, and the searches of `Search`, with the source
    // of dmd.
    static assert(import("VERSION") == "v2.113.0");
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
        import std.typecons: nullable;
        import snakebite.frontend.compiler: filesRead;

        noteLoads;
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

        const fileNames = filesRead.sort.uniq.array;
        // dmd read a file of a module and then did not keep the module.
        const readsUnexplained =
            fileNames.any!(fileName => fileName !in explained);
        const reachedRoots = reachedRootsOf(rootModules);
        const rootDependsOnTime =
            reachedRoots.any!(index => rootModules[index].src.dependsOnTime);
        const fileDependsOnTime =
            fileNames.any!(fileName => fileName.textOf.dependsOnTime);
        if (!_isComplete || !isSilent || !search.matchesDmd || readsUnexplained
                || rootDependsOnTime || fileDependsOnTime)
            return;

        LoadedFiles loaded = {
            fileNames: fileNames.dup,
            emptyPaths: search.emptyPaths,
            reachedRoots: reachedRoots.dup,
        };
        findDecidingText(rootModules, loaded);
        _loaded = loaded.nullable;
    }
}


// Repeats the searches for files of dmd, to find the paths where dmd found
// none. dmd gives the file that a search found, but not the paths that it
// tried before that, so the order of the paths is a copy of the one in dmd
// (`FileManager.lookForSourceFile`, `FileName.searchPath`). The copy cannot be
// wrong without notice: each search here must end as the one of dmd did, with
// the same file or with none. If one does not, the check of the program is not
// saved.
private struct Search {
    import dmd.root.filename: FileName;

    private string[] _emptyPaths;
    private bool _matchesDmd = true;

    // Each path where a search found no file. Sorted.
    private string[] emptyPaths() {
        import std.algorithm.iteration: uniq;
        import std.algorithm.sorting: sort;
        import std.array: array;

        return _emptyPaths.sort.uniq.array;
    }

    // Whether each search ended as the one of dmd did.
    private bool matchesDmd() const {
        return _matchesDmd;
    }

    // dmd found `fileName` for the module with the search name `name`, or
    // null for none.
    private void foundModule(in char[] name, in char[] fileName) {
        if (moduleFileName(name) != fileName)
            _matchesDmd = false;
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
                addEmptyPath(candidate);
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
            // not, the worst is that the check is not saved with no need.
            addEmptyPaths(global.filePath[][0 .. index], name, !isFound);
            isFound = true;
        }
        if (!isFound)
            _matchesDmd = false;
    }

    private void missingStringImport(in char[] name) {
        import dmd.globals: global;

        addEmptyPaths(global.filePath[], name, /*mustBeEmpty*/ true);
    }

    private void addEmptyPaths(
        const(char*)[] directories,
        in char[] name,
        in bool mustBeEmpty,
    ) {
        foreach (directory; directories) {
            const candidate = FileName.combine(directory.fromC, name);
            if (mustBeEmpty && FileName.exists(candidate) != isMissing)
                _matchesDmd = false;
            addEmptyPath(candidate);
        }
    }

    private void addEmptyPath(in char[] fileName) {
        import std.path: dirName;

        // `auto` would be `const`: the loop goes to the outer directories.
        const(char)[] path = fileName;
        while (true) {
            const directory = path.dirName;
            if (directory == "." || FileName.exists(directory) != isMissing)
                break;
            path = directory;
        }
        _emptyPaths ~= path.idup;
    }

    // Two results of `FileName.exists`.
    private enum isMissing = 0, isFile = 1;
}


// Whether `function_` is the function of an instance of a function template.
private bool isFromTemplate(
    imported!"dmd.func".FuncDeclaration function_,
) {
    // `auto`: dmd gives the instance of a mutable symbol.
    auto instance = function_.parent
        ? function_.parent.isTemplateInstance
        : null;
    return instance && instance.aliasdecl is function_;
}


// Whether a call of `function_` can have its own location as an argument.
private bool takesCallLocation(
    imported!"dmd.func".FuncDeclaration function_,
) {
    // `auto`: dmd reads it as mutable.
    auto type = function_.type.isTypeFunction;
    // Nothing calls a function whose type has an error.
    if (type is null)
        return false;
    foreach (index; 0 .. type.parameterList.length) {
        auto parameter = type.parameterList[index];
        if (parameter.defaultArg && parameter.defaultArg.hasLocation)
            return true;
    }
    return false;
}


// Whether the default argument `value` depends on where in a file dmd puts it.
// The text of dmd for it has the tokens of the source.
private bool hasLocation(imported!"dmd.expression".Expression value) {
    import std.algorithm.searching: any, canFind;

    static immutable tokens =
        ["__LINE__", "__FUNCTION__", "__PRETTY_FUNCTION__"];
    const text = value.toChars.fromC;
    return tokens.any!(token => text.canFind(token));
}


// Whether `template_` can ask for the position of a symbol.
private bool asksForPositions(
    imported!"dmd.dtemplate".TemplateDeclaration template_,
) {
    import dmd.location: SourceLoc;
    import snakebite.frontends.syntax.imports:
        declarationAsksForPositions, positionTraits;
    import std.algorithm.searching: any, canFind;
    import std.string: representation;

    // `auto`: dmd gives the module of a mutable symbol.
    auto module_ = template_.getModule;
    const isPossible = positionTraits
        .any!(trait => module_.src.canFind(trait.representation));
    if (!isPossible)
        return false;
    // The offset in the text of a string mixin is not one in the file.
    const fileName = module_.srcfile.toString;
    return SourceLoc(template_.loc).filename != fileName
        || declarationAsksForPositions(
            fileName.idup,
            cast(string) module_.src.idup,
            template_.loc.fileOffset,
        );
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
private bool dependsOnTime(in ubyte[] text) @safe pure nothrow @nogc {
    import std.algorithm.searching: any, canFind;
    import std.string: representation;

    static immutable words = ["__DATE__", "__TIME__", "__TIMESTAMP__"];
    return words.any!(word => text.canFind(word.representation));
}


// The indexes of the root modules that an imported module imports, itself or
// through other modules.
private size_t[] reachedRootsOf(
    imported!"dmd.dmodule".Module[] rootModules,
) {
    import dmd.dmodule: Module;
    import std.algorithm.iteration: filter;
    import std.array: array;
    import std.range: iota;

    auto importers = Module.amodules[].filter!(module_ => !module_.isRoot);
    const reached = reachedFrom!(module_ => module_.isRoot)(importers.array);
    return iota(rootModules.length)
        .filter!(index => (rootModules[index] in reached) !is null)
        .array;
}


// The modules that one of `importers` imports, itself or through other modules
// of the result. Each has the property `isWanted`.
private bool[imported!"dmd.dmodule".Module] reachedFrom(alias isWanted)(
    imported!"dmd.dmodule".Module[] importers,
) {
    import dmd.dmodule: Module;

    bool[Module] reached;
    // `auto`: the loop adds to it.
    auto queue = importers;
    for (size_t i = 0; i != queue.length; ++i)
        foreach (module_; queue[i].aimports)
            if (module_ !in reached && isWanted(module_)) {
                reached[module_] = true;
                queue ~= module_;
            }
    return reached;
}
