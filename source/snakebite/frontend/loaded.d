// What dmd read for a whole program, and where it looked for what it read.
module snakebite.frontend.loaded;


private:


// What decided the declarations of the modules that a program imports. As long
// as it does not change, dmd gives the same declarations again and gives no
// output. The paths are those that dmd used: a relative one is relative to the
// working directory.
public struct LoadedFiles {
    import snakebite.host.files: ContentDigest;

    // The path of the file of each imported module that dmd checked: it
    // analysed all declarations of the module and reported each error.
    public string[] checkedFiles;
    // Those of `checkedFiles` whose module dmd loads for an inner import and in
    // which it can find something else, or an error, when an inner import names
    // the module first. An inner import of another checked module changes
    // nothing that dmd finds in the imported modules.
    public string[] orderedFiles;
    // What dmd showed for the inner imports of the other late modules, as
    // digests: see `Loading`.
    public ContentDigest[] provenImports;
    // The path of each other file that dmd read, without the root files. One
    // is the file of a string import, or of a module that dmd analysed only
    // for a `__traits(compiles)` or an `is()`, where it reports no error.
    public string[] otherFiles;
    // Each path where dmd looked for a file and found none. When a directory
    // of the path does not exist, the path is that of the directory.
    public string[] emptyPaths;
    // The indexes of the root modules that an imported module imports, itself
    // or through other modules.
    public size_t[] reachedRoots;
    // The statements in the root modules that decide too: dmd read them for the
    // declarations.
    public RootPosition[] decidingStatements;
    // What in the root modules decides with its line or its column too: dmd
    // took a position from it while it analysed the declarations.
    public RootPosition[] decidingPositions;
    // Whether a new `unittest` block in a root module can decide: the
    // declarations got the unit tests of something, or looked for the name of
    // one.
    public bool dependsOnUnitTests;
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
// loaded, so a body can only decide what a late module finds: one that dmd
// loads for an inner import (`latemodules.d`).
//
// The bodies decide which inner import comes first. A copy of the process, as
// it is before the analysis of the bodies, says if that matters: for each inner
// import, it analyses the late module as if this import is the first one. When
// dmd finds no error, and nothing depends on a part that is not complete, there
// and in the analysis of the program itself, the module is the same in each
// order of such imports (`Searches`).
//
// That is a large part of the cost of a check. So a digest of all that decides
// it stays valid for the next check: the files of the modules that the import
// reaches, and which of them are late.
//
// The positions in the text decide too when the analysis takes a value from
// one, such as a line number. The text does not say if it does: an imported
// module can take the position of a declaration of the program. So `Observer`
// of dmd says it, at the places where a position becomes a value. While it says
// nothing, the first part does not depend on the positions, and it is the same
// again when the text moves.
//
// A name that the program looks for is such a value too, also when the search
// finds nothing: `__traits(hasMember, m, "__unittest_L7_C1")` gives another
// result when a unit test moves to line 7. What the declarations look for is in
// the table of names of dmd, because dmd makes each name from a text there.
package struct Loading {
    import core.stdc.stdarg: va_list;
    import dmd.dmodule: Module;
    import dmd.dscope: Scope;
    import dmd.location: Loc;
    import dmd.identifier: Identifier;
    import dmd.rootobject: RootObject;
    import dmd.statement: Statement;
    import snakebite.frontend.latemodules: Searches;
    import snakebite.frontend.madenames: MadeNames;
    import snakebite.host.files: ContentDigest;
    import snakebite.host.snapshot: Snapshot;
    import std.array: Appender;
    import std.container.array: Array;
    import std.typecons: Nullable;

    private bool _isInDeclarations = true;
    // The statements of root modules that dmd read for the declarations.
    private Appender!(Loc[]) _neededStatements;
    // The locations whose position dmd took for the declarations. It is not a
    // GC array: dmd is `@nogc` where it calls `notePosition`.
    private Array!Loc _observedPositions;
    private MadeNames _madeNames;
    // Whether the analysis of the declarations took a name with a number.
    private bool _hasNumberedName;
    // Whether the analysis of the declarations can see a unit test.
    private bool _seesUnitTests;
    // Whether the program got the time of the compile.
    private bool _hasTime;
    // The modules that dmd is done with after the declarations. A function
    // body cannot make dmd analyse one of them again.
    private bool[Module] _modulesOfDeclarations;
    // The files of the modules of which dmd analysed a part for a function body
    // and did not report the errors, with `global.gag` at that time. dmd does
    // each part only one time.
    private uint[const(char)[]] _unreportedFiles;
    // The process before the analysis of the function bodies.
    private Snapshot _beforeBodies;
    // `LoadedFiles.provenImports` of an earlier check with the same settings.
    private const(ContentDigest)[] _knownProofs;
    // The files of the modules that inner imports name after the declarations.
    private bool[const(char)[]] _innerImports;
    private Searches _searchesOfDeclarations;
    private Searches _searchesOfBodies;

    private bool _isComplete = true;
    // The modules that dmd did not find, as the names of their files with no
    // extension.
    private const(char)[][] _missingModules;
    // How many times dmd said that it did not find a module.
    private size_t _numUnreadModules;
    private const(char)[][] _missingStringImports;
    // Null when it is not known if it would say all that decided, or when dmd
    // printed something.
    private Nullable!LoadedFiles _loaded;

    package this(in ContentDigest[] knownProofs) nothrow pure {
        _knownProofs = knownProofs.dup;
    }

    package Nullable!LoadedFiles loaded() {
        return _loaded;
    }

    package void startStatement(Statement statement, Scope* scope_) {
        if (_isInDeclarations && scope_._module.isRoot)
            _neededStatements.put(statement.loc);
    }

    // The declarations are analysed. dmd goes on with the function bodies.
    package void startBodies() {
        noteSearchedNames;
        foreach (module_; Module.amodules)
            if (isAnalysed(module_))
                _modulesOfDeclarations[module_] = true;
        _isInDeclarations = false;
        _beforeBodies.take(&isSameInEachOrder);
    }

    // Finds the names that the program looked for and that depend on a
    // position. The names in the text of the function bodies are among them:
    // the worst is a check that is not needed.
    private void noteSearchedNames() {
        static if (hasObserver)
            Identifier.eachUsedName((const(char)[] name) {
                const hasNumbered =
                    _madeNames.findSearched(name, _observedPositions);
                _hasNumberedName = _hasNumberedName || hasNumbered;
                _seesUnitTests =
                    _seesUnitTests || MadeNames.isOfUnitTest(name);
            });
    }

    private static bool isAnalysed(in Module module_) {
        import dmd.dsymbol: PASS;

        return module_.semanticRun >= PASS.semantic2done;
    }

    // dmd took a value from the position of `location`.
    package void notePosition(Loc location) nothrow @nogc {
        if (_isInDeclarations)
            _observedPositions.insertBack(location);
    }

    // dmd made a name from `prefix` and `location`, which is at `line` and
    // `column`.
    package void noteLocatedName(
        in Loc location,
        string prefix,
        in uint line,
        in uint column,
    ) nothrow {
        _madeNames.addLocated(location, prefix, line, column);
    }

    // dmd made the name `name`, which ends with a number of its counter.
    package void noteNumberedName(in char[] name) nothrow {
        _madeNames.addNumbered(name);
    }

    // The program got the time or the date of the compile.
    package void noteTime() @safe @nogc nothrow pure {
        _hasTime = true;
    }

    // dmd starts a part of the analysis of the module in the file `fileName`
    // and will not report an error in it.
    package void noteUnreported(const(char)[] fileName) nothrow {
        import dmd.globals: global;

        if (!_isInDeclarations && fileName !in _unreportedFiles)
            _unreportedFiles[fileName] = global.gag;
    }

    // The program gets the value `text`.
    package void noteText(in char[] text) nothrow {
        if (!_isInDeclarations)
            return;
        const hasNumbered = _madeNames.findIn(text, _observedPositions);
        _hasNumberedName = _hasNumberedName || hasNumbered;
    }

    // The program gets the unit tests of a module or of an aggregate.
    package void noteUnitTests() @safe @nogc nothrow pure {
        _seesUnitTests = _seesUnitTests || _isInDeclarations;
    }

    // dmd comes to an inner import of the module in the file `fileName`.
    package void noteInnerImport(const(char)[] fileName) nothrow {
        if (!_isInDeclarations)
            _innerImports[fileName] = true;
    }

    // dmd searched for `name` in `scope_` and found `found`, or null.
    package void noteSearch(
        RootObject scope_,
        Identifier name,
        in uint flags,
        RootObject found,
    ) nothrow {
        currentSearches.add(scope_, name, flags, found);
    }

    // The program gets something of a declaration that is not complete.
    package void notePartial() @safe @nogc nothrow pure {
        currentSearches.addPartial;
    }

    private ref Searches currentSearches() return @safe @nogc nothrow pure {
        return _isInDeclarations ? _searchesOfDeclarations : _searchesOfBodies;
    }

    // Only in a copy of the process: analyses a late module. The parts of
    // `question` are the search name of the module, the files of the late
    // modules that it can load, and the places in them where the analysis of a
    // declaration came to the same declaration again. The result says whether
    // dmd finds the same in the modules in each order.
    private bool isSameInEachOrder(in char[] question) {
        import dmd.globals: global;
        import snakebite.frontend.latemodules: importModule;
        import std.algorithm.iteration: splitter;
        import std.algorithm.searching: all, find;
        import std.array: join, split;

        _searchesOfBodies.clear;
        const numModules = Module.amodules.length;
        const numMissing = _missingModules.length + _numUnreadModules
            + _missingStringImports.length;
        const parts = question.split(partSeparator);
        bool[const(char)[]] files;
        foreach (file; parts[1].splitter('\n'))
            files[file] = true;
        // `auto`: dmd takes mutable nodes.
        auto importer = Module.amodules[].find!(module_ => module_.isRoot)[0];
        if (!importModule(parts[0], importer) || global.errors != 0)
            return false;
        const hasAll = Module.amodules[numModules .. Module.amodules.length]
            .all!(module_ => isAnalysed(module_)
                && module_.srcfile.toString in files);
        // The searches for files that the record has are those of the process.
        const areAllFound = numMissing == _missingModules.length
            + _numUnreadModules + _missingStringImports.length;
        return hasAll && areAllFound && _isComplete && !_hasTime
            && _searchesOfBodies.areFinal
            && _searchesOfBodies.cyclesIn(files).join("\n") == parts[2];
    }

    private enum partSeparator = "\n\n";

    // Finds `orderedFiles` and `provenImports`, for the files `checked` that
    // the record has.
    private void findOrder(
        in bool[const(char)[]] checked,
        ref LoadedFiles loaded,
    ) {
        import snakebite.frontend.latemodules: filesOf;
        import snakebite.host.files: ContentHash;
        import std.algorithm.iteration: filter, map;
        import std.algorithm.searching: any, canFind;
        import std.algorithm.sorting: sort;
        import std.array: array, join;
        import std.digest: digest;
        import std.range: zip;

        bool isLate(Module module_) {
            return !module_.isRoot && module_ !in _modulesOfDeclarations;
        }
        // One that imports no late module finds only complete modules.
        // `auto` in this function: dmd takes mutable nodes.
        auto users = Module.amodules[]
            .filter!(module_ => isLate(module_)
                && module_.srcfile.toString in checked
                && module_.aimports[].any!isLate)
            .array;
        auto named = users
            .filter!(module_ => module_.srcfile.toString in _innerImports)
            .array;
        bool[Module] areSame;
        if (named.length != 0 && _searchesOfBodies.areFinal) {
            // Another edit of the declarations gives the same state again only
            // when no order decided it.
            const isStateSame = _searchesOfDeclarations.areFinal;
            string[Module] files;
            const(char)[][] questions;
            Module[] asked;
            ContentDigest[] proofs;
            foreach (module_; named) {
                auto reached = reachedFrom!(_ => true)([module_]);
                reached[module_] = true;
                const decidingFiles = reached.byKey
                    .map!(needed => files.require(needed, filesOf(needed)))
                    .array
                    .sort
                    .join("\n");
                bool[const(char)[]] lateFiles;
                foreach (late; reached.byKey.filter!isLate)
                    lateFiles[late.srcfile.toString] = true;
                const question = [
                    searchNameOf(module_),
                    lateFiles.byKey.array.sort.join("\n"),
                    _searchesOfBodies.cyclesIn(lateFiles).join("\n"),
                ].join(partSeparator);
                const proof = [question, decidingFiles]
                    .join(partSeparator)
                    .digest!ContentHash;
                if (isStateSame && _knownProofs.canFind(proof)) {
                    areSame[module_] = true;
                    loaded.provenImports ~= proof;
                    continue;
                }
                questions ~= question;
                asked ~= module_;
                proofs ~= proof;
            }
            const answers = _beforeBodies.ask(questions);
            foreach (module_, proof, isSame; zip(asked, proofs, answers)) {
                if (!isSame)
                    continue;
                areSame[module_] = true;
                if (isStateSame)
                    loaded.provenImports ~= proof;
            }
        }
        loaded.orderedFiles = users
            .filter!(module_ => module_ !in areSame)
            .map!(module_ => module_.srcfile.toString.idup)
            .array;
    }

    // Finds what in the root modules decided the declarations of the imported
    // modules.
    private void findDecidingText(
        Module[] rootModules,
        ref LoadedFiles loaded,
    ) {
        import std.algorithm.iteration: filter, map;
        import std.array: array;

        size_t[const(char)[]] roots;
        foreach (index, module_; rootModules)
            roots[module_.srcfile.toString] = index;
        RootPosition[] positionsOf(Locations)(Locations locations) {
            return locations
                .map!placeOf
                .filter!(place => place._fileName in roots)
                .map!(place => RootPosition(
                    roots[place._fileName],
                    place._offset,
                ))
                .array;
        }
        loaded.decidingStatements = positionsOf(_neededStatements[]);
        loaded.decidingPositions = positionsOf(_observedPositions[]);
        // The number of a name depends on all that dmd read before it.
        loaded.dependsOnAllText = _hasNumberedName;
        loaded.dependsOnUnitTests = _seesUnitTests;
    }

    // A module or a file that dmd does not find in a `__traits(compiles)` or
    // an `is()` is no error of the program, and only this message of dmd
    // shows that dmd looked for it. A message that is about a file or an import
    // and that is not known here can be about such a search, so the check is
    // then not saved. The messages are those of one version: with another one,
    // compare them, and the searches of `Search`, with the source of dmd.
    static assert(import("VERSION") == "v2.113.0");
    package void noteGaggedError(
        const(char)[] fileName,
        in uint line,
        const(char)* format,
        va_list arguments,
    ) nothrow {
        import core.stdc.stdarg: va_arg, va_copy, va_end;
        import dmd.globals: global;
        import std.algorithm.searching: any, canFind, startsWith;
        import std.path: stripExtension;

        // These say that dmd looked for a file.
        static immutable aboutFiles = ["file", "import", "package", "read mod"];
        // These do not depend on a file that dmd did not read.
        static immutable aboutText = [
            "cannot take address of imported symbol",
            "%s `%s` import `%s` not found",
            "`%s` is not defined, perhaps `import",
            "no property `%s` for type `%s`, perhaps `import",
            "undefined identifier `%s` in %s `%s`, perhaps add `static import",
            "%s %s is not accessible here, perhaps add 'static import",
            "need `-J` switch to import text file",
            "absolute path is not allowed in import expression",
            "`%s` is not a valid filename on this platform",
            "variable `%s` is imported here from: `%s`",
            "forward reference of import `%s`",
            "%s `%s` does not bind to one of ancestor packages of module",
            "static import `%s` cannot have an import bind list",
            "identifier expected following `import`",
            "identifier expected following `package`",
            "declaration expected following attribute, not end of file",
            "closing `}` of unittest not found before end of file",
            "matching `}` expected, not end of file",
            "found end of file instead of initializer",
            "premature end of file",
        ];

        const message = format.fromC;
        // The analysis of a declaration needs the same declaration. A template
        // instance with an error has the last message too: see
        // `Observer.unfinishedMembers`.
        static immutable aboutCycles = ["forward", "circular", "recursive"];
        const isCycle = aboutCycles.any!(word => message.canFind(word))
            && !message.canFind("cannot resolve forward reference");
        if (isCycle)
            currentSearches.addCycle(Searches.Place(fileName, line));
        // dmd analyses a part of the module for the first time where it reports
        // no error, and the module itself does not ask if this is an error.
        const unreported = fileName in _unreportedFiles;
        const isHidden = unreported !is null && global.gag <= *unreported;
        if (isHidden)
            notePartial;
        va_list copy;
        va_copy(copy, arguments);
        scope(exit) va_end(copy);

        // `Module.onFileReadError`. The next message has the name of the file.
        if (message.startsWith("unable to read module"))
            ++_numUnreadModules;
        else if (message.startsWith("Expected '%.*s' or '%.*s' in one of")) {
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
        } else if (aboutFiles.any!(word => message.canFind(word))
                && !aboutText.any!(start => message.startsWith(start)))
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
        import std.algorithm.iteration: filter, uniq;
        import std.algorithm.searching: any;
        import std.algorithm.sorting: sort;
        import std.array: array;
        import std.typecons: nullable;
        import snakebite.frontend.compiler: filesRead;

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
        const areAllNamed = _missingModules.length == _numUnreadModules;
        if (!_isComplete || !areAllNamed || !isSilent || !search.matchesDmd
                || readsUnexplained || _hasTime)
            return;

        const checked = checkedFiles;
        LoadedFiles loaded = {
            checkedFiles:
                fileNames.filter!(name => name in checked).array.dup,
            otherFiles:
                fileNames.filter!(name => name !in checked).array.dup,
            emptyPaths: search.emptyPaths,
            reachedRoots: reachedRootsOf(rootModules),
        };
        findDecidingText(rootModules, loaded);
        findOrder(checked, loaded);
        // Without it, dmd does not say all that decided.
        if (hasObserver)
            _loaded = loaded.nullable;
    }

    // The files of the imported modules that need no check when a function body
    // imports them: dmd reported each error in the module, and in each module
    // that it imports.
    private bool[const(char)[]] checkedFiles() {
        import std.algorithm.iteration: filter;
        import std.algorithm.searching: any;

        bool[Module] unchecked;
        foreach (module_; Module.amodules)
            if (!module_.isRoot && !isReported(module_))
                unchecked[module_] = true;
        size_t numFound;
        do {
            numFound = unchecked.length;
            foreach (module_; Module.amodules)
                if (module_.aimports[].any!(
                        imported_ => (imported_ in unchecked) !is null))
                    unchecked[module_] = true;
        } while (unchecked.length != numFound);

        bool[const(char)[]] result;
        foreach (module_; Module.amodules[]
                .filter!(module_ => !module_.isRoot && module_ !in unchecked))
            result[module_.srcfile.toString] = true;
        return result;
    }

    // Whether dmd reported each error in the declarations of `module_`.
    private bool isReported(Module module_) const {
        return module_ in _modulesOfDeclarations
            || (isAnalysed(module_)
                && module_.srcfile.toString !in _unreportedFiles);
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


// Whether this build of dmd says what it takes from a position or a clock. A
// build for an LDC target does (`vendor/ldc-frontend`), and one for a dmd
// target has the frontend as it is in its package.
package enum hasObserver =
    __traits(compiles, imported!"dmd.location".Observer.init);


// A byte in the text of a file that dmd read.
private struct Place {
    private const(char)[] _fileName;
    private uint _offset;
}


// Where `location` is. What is in the text of a string mixin has the place of
// the mixin: dmd computes that text from the same declarations and bodies, so
// it does not change without them.
private Place placeOf(in imported!"dmd.location".Loc location) {
    static if (hasObserver) {
        const origin = location.origin;
        return Place(origin.filename, origin.fileOffset);
    } else {
        import dmd.location: SourceLoc;

        return Place(SourceLoc(location).filename, location.fileOffset);
    }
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


static if (hasObserver) {
    // Gives what dmd says of its analysis to a `Loading`.
    package final class LoadingObserver: imported!"dmd.location".Observer {
        import dmd.identifier: Identifier;
        import dmd.location: Loc;
        import dmd.rootobject: RootObject;

        private Loading* _loading;

        package this(Loading* loading) @safe @nogc nothrow pure {
            _loading = loading;
        }

    override nothrow:

        void onPosition(Loc location) @nogc {
            _loading.notePosition(location);
        }

        void onLocatedName(
            Loc location,
            string prefix,
            uint line,
            uint column,
        ) {
            _loading.noteLocatedName(location, prefix, line, column);
        }

        void onNumberedName(const(char)[] name) {
            _loading.noteNumberedName(name);
        }

        void onText(const(char)[] text) {
            _loading.noteText(text);
        }

        void onTime() {
            _loading.noteTime;
        }

        void onGaggedAnalysis(const(char)[] fileName) {
            _loading.noteUnreported(fileName);
        }

        void onUnitTests() {
            _loading.noteUnitTests;
        }

        void onInnerImport(const(char)[] fileName) {
            _loading.noteInnerImport(fileName);
        }

        void onSearch(
            RootObject scope_,
            Identifier name,
            uint flags,
            RootObject found,
        ) {
            _loading.noteSearch(scope_, name, flags, found);
        }

        void onUnfinishedMembers() {
            _loading.notePartial;
        }
    }
}
