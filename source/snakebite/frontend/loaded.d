// What dmd read for a whole program, and where it looked for what it read.
module snakebite.frontend.loaded;


private:


// What decided the declarations of the modules that a program imports. As long
// as it does not change, dmd gives the same declarations again and gives no
// output. The paths are those that dmd used: a relative one is relative to the
// working directory.
public struct LoadedFiles {
    import std.typecons: Nullable;

    // The path of the file of each imported module that dmd checked: it
    // analysed all declarations of the module and reported each error.
    public string[] checkedFiles;
    // The path of each other file that dmd read, without the root files. One
    // is the file of a string import, or of a module that has an error in a
    // part that dmd analysed only for a `__traits(compiles)` or an `is()`,
    // where it reports no error.
    public string[] otherFiles;
    // Each path where dmd looked for a file and found none. When a directory
    // of the path does not exist, the path is that of the directory.
    public string[] emptyPaths;
    // The indexes of the root modules that an imported module imports, itself
    // or through other modules.
    public size_t[] reachedRoots;
    // The statements in the root modules that decide too: those that dmd read
    // before it finished the last imported module, and what has a name with a
    // number that the parser of dmd counts.
    public RootPosition[] decidingStatements;
    // What in the root modules decides with its line or its column too: what
    // dmd took a position from before it finished the last imported module.
    public RootPosition[] decidingPositions;
    // Whether the unit tests decide that have no name and that nothing uses.
    public bool dependsOnUnitTests;
    // Where dmd was in its last pass over the declarations of the root modules
    // when it finished the last imported module. dmd goes through them in the
    // order of the modules and of the text, and it reads the function bodies
    // in this pass. Null when it was not in this pass.
    public Nullable!RootPosition lastDeclaration;
}


// A byte in the text of the root module with the index `root`.
public struct RootPosition {
    public size_t root;
    public uint offset;

    // The offset of what is in no text: dmd comes to it after all that the
    // text of the module declares.
    public enum afterText = uint.max;
}


// Collects `LoadedFiles` while dmd loads a whole program.
//
// dmd is deterministic: when it gets the same input in the same order up to a
// point, it finds the same up to that point. So after an edit of the program,
// all that dmd found before it first read the changed text is found again.
// Nothing is known of what it found later, also of what does not name the
// changed text: the analysis has state, such as which instances exist and how
// far each function is analysed.
//
// dmd analyses the declarations of the root modules first, with the modules
// that they import. Then it reads the function bodies that the declarations
// did not need, in the order of the text. A body can make it load a module
// that it did not load before: a late module. So the text that decides the
// imported modules is what dmd read before it finished the last late module.
// The function bodies that it read after that decide nothing in them.
//
// The positions in the text decide too when the analysis takes a value from
// one, such as a line number. The text does not say if it does: an imported
// module can take the position of a declaration of the program. So `Observer`
// of dmd says it, at the places where a position becomes a value. While it says
// nothing, the analysis is the same again when the text moves.
//
// A name that the program looks for is such a value too, also when the search
// finds nothing: `__traits(hasMember, m, "__unittest_L7_C1")` gives another
// result when a unit test moves to line 7. What the program looks for is in
// the table of names of dmd, because dmd makes each name from a text there.
package struct Loading {
    import core.stdc.stdarg: va_list;
    import dmd.dmodule: Module;
    import dmd.dscope: Scope;
    import dmd.dsymbol: Dsymbol;
    import dmd.func: FuncDeclaration;
    import dmd.location: Loc, SourceLoc;
    import dmd.statement: Statement;
    import snakebite.frontend.madenames: MadeNames;
    import std.array: Appender;
    import std.container.array: Array;
    import std.typecons: Nullable;

    // A member of a root module that dmd comes to in its last pass.
    private static struct Member {
        private const(char)[] _fileName;
        // More than the number of members when dmd is done with all of them.
        private size_t _index;
    }

    // What dmd read of the root modules up to a point.
    private static struct Prefix {
        private size_t _numStatements;
        private size_t _numPositions;
        private bool _hasUnitTests;
        // The member that dmd was in. It has no file name before the last pass.
        private Member _member;
        // Whether dmd left a function of an imported module for later.
        private bool _isWorkLeft;
    }

    // A statement of each function body of a root module that dmd read, in the
    // order of dmd. A body can be here more than one time.
    private Appender!(Loc[]) _statements;
    // The function of the last one.
    private FuncDeclaration _lastFunction;
    // The locations whose position dmd took. It is not a GC array: dmd is
    // `@nogc` where it calls `notePosition`.
    private Array!Loc _observedPositions;
    private MadeNames _madeNames;
    // What has a name with a number that the parser of dmd counts.
    private Appender!(Loc[]) _numberedNames;
    // Whether the program got the unit tests of something, or a value that has
    // their number.
    private bool _hasUnitTests;
    // Whether the program got the time of the compile.
    private bool _hasTime;
    private Member _member;
    // The member that dmd was in when it finished a module that is not in
    // `_deciding` yet.
    private Nullable!Member _finished;
    // What dmd read before it finished the last imported module.
    private Prefix _deciding;
    // The files of the modules of which dmd analysed a part without a report of
    // the errors.
    private bool[const(char)[]] _unreportedFiles;
    // The files where dmd found an error that it did not report.
    private bool[const(char)[]] _wrongFiles;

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

    package Nullable!LoadedFiles loaded() {
        return _loaded;
    }

    package void startStatement(Statement statement, Scope* scope_) {
        // A statement in a `typeof` is in no function.
        const isKnown = scope_.func && scope_.func is _lastFunction;
        if (isKnown || !scope_._module.isRoot)
            return;
        // dmd starts to read a function body. What it did up to now does not
        // depend on that body.
        if (!_finished.isNull)
            endPrefix;
        _lastFunction = scope_.func;
        _statements.put(statement.loc);
    }

    // The declarations are analysed. dmd goes on with the function bodies.
    package void startBodies() {
        _finished = Member.init;
        endPrefix;
    }

    // Takes all that dmd read up to now as what decides.
    private void endPrefix() {
        _deciding = Prefix(
            _statements[].length,
            _observedPositions.length,
            _hasUnitTests,
            _finished.get,
            isWorkLeft,
        );
        _finished.nullify;
    }

    // Whether dmd left a part of the analysis of an imported module for the
    // time after the function bodies. An instance can be such a part too, when
    // a declaration of an imported module made it.
    private static bool isWorkLeft() {
        import dmd.dsymbol: PASS;
        import dmd.dtemplate: TemplateInstance;
        import std.algorithm.searching: any;

        static bool isOfImported(Dsymbol symbol) {
            // `auto`: dmd gives the instance as a mutable one.
            auto instance = symbol.isTemplateInstance;
            if (instance is null)
                instance = symbol.isInstantiated;
            // A mixin is a part of the module that has it. The type information
            // that dmd adds is in no module, but it has the scope of its use.
            if (instance is null || instance.isTemplateMixin) {
                // `auto`: `isRoot` takes a mutable one.
                auto module_ = symbol.getModule;
                if (module_ is null && symbol._scope)
                    module_ = symbol._scope._module;
                return module_ is null || !module_.isRoot;
            }
            return !instance.gagged
                && (instance.minst is null || !instance.minst.isRoot);
        }
        static bool isInstanceLeft(Dsymbol member) {
            return member.isTemplateInstance
                && member.semanticRun < PASS.semantic3
                && isOfImported(member);
        }
        return Module.deferred.length != 0
            || Module.deferred3[].any!isOfImported
            || Module.amodules[].any!(module_ => module_.isRoot
                && module_.members
                && (*module_.members)[].any!isInstanceLeft);
    }

    // dmd took a value from the position of `location`.
    package void notePosition(Loc location) nothrow @nogc {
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

    // The parser of dmd made a name from the next number, for what is at
    // `location`. It reads the root modules first, so each such name of these
    // changes the ones of the imported modules.
    package void noteNumberedName(Loc location) nothrow {
        _numberedNames.put(location);
    }

    // The program got the time or the date of the compile.
    package void noteTime() @safe @nogc nothrow pure {
        _hasTime = true;
    }

    // dmd starts a part of the analysis of the module in the file `fileName`
    // and will not report an error in it.
    package void noteUnreported(const(char)[] fileName) nothrow {
        _unreportedFiles[fileName] = true;
    }

    // dmd analysed all declarations of an imported module.
    package void noteFinishedModule() @safe @nogc nothrow pure {
        _finished = _member;
    }

    // dmd comes to the member `index` of the root module in the file
    // `fileName`, in its last pass.
    package void noteRootMember(const(char)[] fileName, in size_t index)
        @safe @nogc nothrow pure
    {
        _member = Member(fileName, index);
    }

    // The program got the unit tests of something.
    package void noteUnitTests() @safe @nogc nothrow pure {
        _hasUnitTests = true;
    }

    // The program gets the value `text`.
    package void noteText(in char[] text) nothrow {
        _madeNames.findIn(text, _observedPositions);
        _hasUnitTests = _hasUnitTests || MadeNames.hasMixin(text);
    }

    // Finds what in the root modules decided the declarations of the imported
    // modules.
    private void findDecidingText(
        Module[] rootModules,
        ref LoadedFiles loaded,
    ) {
        import std.algorithm.iteration: filter, map;
        import std.algorithm.searching: any;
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
        // `auto`: a slice of an `Array` needs a mutable one.
        auto names = searched;
        loaded.decidingStatements =
            positionsOf(_statements[][0 .. _deciding._numStatements])
            ~ positionsOf(_numberedNames[]);
        loaded.decidingPositions =
            positionsOf(_observedPositions[][0 .. _deciding._numPositions])
            ~ positionsOf(names._locations[]);
        loaded.dependsOnUnitTests =
            _deciding._hasUnitTests || names._hasMixin;
        const member = _deciding._member;
        if (const root = member._fileName in roots)
            loaded.lastDeclaration = RootPosition(
                *root,
                offsetOf(rootModules[*root], member._index),
            );
    }

    // What the program looked for by a name that dmd makes.
    private static struct Searched {
        // Where the declarations are that can have one of these names.
        private Array!Loc _locations;
        private bool _hasMixin;
    }

    // The names that the program looked for after the last imported module are
    // among them: the worst is a check that is not needed.
    private Searched searched() {
        import dmd.identifier: Identifier;

        Searched result;
        static if (hasObserver)
            Identifier.eachUsedName((const(char)[] name) {
                _madeNames.findSearched(name, result._locations);
                result._hasMixin =
                    result._hasMixin || MadeNames.hasMixin(name);
            });
        return result;
    }

    // How far dmd is in the text of `module_` when it comes to the member
    // `index`. What dmd adds to the module is behind the members from the text.
    private static uint offsetOf(Module module_, in size_t index) {
        import std.algorithm.comparison: max;
        import std.algorithm.iteration: filter, fold, map;

        if (index >= module_.members.length)
            return RootPosition.afterText;
        const fileName = module_.srcfile.toString;
        // `auto`: a range.
        auto places = (*module_.members)[0 .. index + 1].map!placeOfMember;
        if (places[index]._fileName != fileName)
            return RootPosition.afterText;
        return places
            .filter!(place => place._fileName == fileName)
            .map!(place => place._offset)
            .fold!max(0u);
    }

    // Where `member` is, or a place in no file for an instance, which dmd adds.
    private static Place placeOfMember(Dsymbol member) {
        if (member.isTemplateInstance && !member.isTemplateMixin)
            return Place.init;
        // `auto`: dmd gives a mutable one.
        auto block = member.isAttribDeclaration;
        return block is null || block.decl is null || block.decl.length == 0
            ? placeOf(member.loc)
            : placeOfMember((*block.decl)[0]);
    }

    // A module or a file that dmd does not find in a `__traits(compiles)` or
    // an `is()` is no error of the program, and only this message of dmd
    // shows that dmd looked for it. A message that is about a file or an import
    // and that is not known here can be about such a search, so the check is
    // then not saved. The messages are those of one version: with another one,
    // compare them, and the searches of `Search`, with the source of dmd.
    static assert(import("VERSION") == "v2.113.0");
    package void noteGaggedError(
        const ref SourceLoc location,
        const(char)* format,
        va_list arguments,
    ) nothrow {
        import core.stdc.stdarg: va_arg, va_copy, va_end;
        import std.algorithm.searching:
            any, canFind, findSplitBefore, startsWith;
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

        // The name of a string mixin has the name of its file before this.
        enum mixinMark = "-mixin-";
        _wrongFiles[location.filename.findSplitBefore(mixinMark)[0]] = true;

        const message = format.fromC;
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

        // What dmd did after the function bodies can depend on each of them.
        // It does not finish a module that it loads then.
        const hasUnfinished = Module.amodules[].any!(
            module_ => !module_.isRoot && !isFinished(module_),
        );
        if (_deciding._isWorkLeft || hasUnfinished)
            _finished = _member;
        if (!_finished.isNull)
            endPrefix;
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
        // Without it, dmd does not say all that decided.
        if (hasObserver)
            _loaded = loaded.nullable;
    }

    // The files of the imported modules that need no check when a function body
    // imports them. dmd analyses a module one time only, so it does nothing in
    // these again, and it reported each error in them.
    private bool[const(char)[]] checkedFiles() {
        bool[const(char)[]] result;
        foreach (module_; Module.amodules) {
            const fileName = module_.srcfile.toString;
            const isWrong = fileName in _unreportedFiles
                && fileName in _wrongFiles;
            if (!module_.isRoot && !isWrong && isFinished(module_))
                result[fileName] = true;
        }
        return result;
    }

    private static bool isFinished(in Module module_) {
        import dmd.dsymbol: PASS;

        return module_.semanticRun >= PASS.semantic2done;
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
        import dmd.location: Loc;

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

        void onNumberedName(Loc location) {
            _loading.noteNumberedName(location);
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

        void onFinishedModule() {
            _loading.noteFinishedModule;
        }

        void onRootMember(const(char)[] fileName, size_t index) {
            _loading.noteRootMember(fileName, index);
        }

        void onUnitTests() {
            _loading.noteUnitTests;
        }
    }
}
