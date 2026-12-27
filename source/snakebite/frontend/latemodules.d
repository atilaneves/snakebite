// The late modules: those that dmd loads for an inner import, after it analysed
// the declarations. An inner import is one that is not at module level: in a
// function body, or in an instance of a template.
//
// What dmd finds in a module can depend on the modules that it analysed before.
// With `static if (__traits(compiles, x)) enum y = 1;` a module has `y` only if
// the module that has `x` is complete. The order of the inner imports, which
// each edit of a function body can change, decides which modules are complete.
module snakebite.frontend.latemodules;


private:


// The searches for a name while dmd analyses modules.
//
// A search that finds the same as a search in the complete modules does not
// depend on what was complete at the time. When this is so for each search, the
// analysis gives one result: that of the complete modules. Two such analyses
// that start from the same state give the same for each module that both have,
// and one that finds more modules complete at its start gives the same too.
package struct Searches {
    import dmd.dsymbol: Dsymbol, SearchOptFlags;
    import dmd.identifier: Identifier;
    import dmd.rootobject: RootObject;
    import std.container.array: Array;

    @disable this(this);

    private static struct Search {
        private Dsymbol _scope;
        private Identifier _name;
        private SearchOptFlags _flags;
        private Dsymbol _found;
    }

    // A line of a file.
    package static struct Place {
        package const(char)[] fileName;
        package uint line;
    }

    // It is not a GC array: dmd calls `add` from its analysis (ADR-0015).
    private Array!Search _searches;
    // Whether the program got something of a part that is not complete, and
    // not with a search.
    private bool _hasPartial;
    // The places where the analysis of a declaration came to the same
    // declaration again. What dmd finds there depends on where it started.
    private bool[Place] _cycles;

    // dmd searched for `name` in `scope_` and found `found`, or null.
    package void add(
        RootObject scope_,
        Identifier name,
        in uint flags,
        RootObject found,
    ) nothrow {
        // `auto`: a later search changes it.
        auto symbol = cast(Dsymbol) cast(void*) scope_;
        if (name !is null && canGetNames(symbol))
            _searches.insertBack(Search(
                symbol,
                name,
                flags,
                cast(Dsymbol) cast(void*) found,
            ));
    }

    // Whether the program can see that `scope_` gets more names: a block in a
    // function has only the names before the search.
    private static bool canGetNames(Dsymbol scope_) nothrow {
        return scope_.isPackage || scope_.isAggregateDeclaration
            || scope_.isEnumDeclaration || scope_.isTemplateMixin
            || scope_.isNspace;
    }

    package void addPartial() @safe @nogc nothrow pure {
        _hasPartial = true;
    }

    package void addCycle(in Place place) nothrow {
        _cycles[place] = true;
    }

    // Where dmd came to a declaration again in one of `fileNames`. Two analyses
    // with the same places started at the same declarations.
    package string[] cyclesIn(in bool[const(char)[]] fileNames) const {
        import std.algorithm.iteration: filter, map;
        import std.algorithm.sorting: sort;
        import std.array: array;
        import std.conv: text;

        // `auto`: `sort` changes it.
        auto places = _cycles.byKey
            .filter!(place => place.fileName in fileNames)
            .map!(place => text(place.fileName, "(", place.line, ")"))
            .array;
        places.sort;
        return places;
    }

    package void clear() {
        _searches.clear;
        _hasPartial = false;
        _cycles = null;
    }

    // Whether each search finds the same in the complete modules.
    package bool areFinal() {
        import dmd.dmodule: Module;
        import dmd.dsymbol: SearchOpt;
        import dmd.dsymbolsem: search;
        import dmd.location: Loc;
        import std.algorithm.searching: all;

        Module.clearCache;
        // The searches below add to the list.
        const numSearches = _searches.length;
        foreach (index; 0 .. numSearches) {
            // `auto`: the search changes it.
            auto before = _searches[index];
            auto found = before._scope.search(
                Loc.initial,
                before._name,
                before._flags | SearchOpt.ignoreErrors,
            );
            if (!isSame(before._found, found))
                return false;
        }
        return !_hasPartial;
    }

    // Each search makes a new `OverloadSet`.
    private static bool isSame(Dsymbol one, Dsymbol other) {
        if (one is other)
            return true;
        if (one is null || other is null)
            return false;
        auto ones = one.isOverloadSet;
        auto others = other.isOverloadSet;
        return ones !is null && others !is null
            && ones.a[] == others.a[];
    }
}


// Analyses the module with the search name `name` (`searchNameOf`) as dmd does
// at an inner import in `importer`, and the modules that it imports. The
// result says whether dmd has the module.
package bool importModule(
    in char[] name,
    imported!"dmd.dmodule".Module importer,
) {
    import dmd.dimport: Import;
    import dmd.dsymbolsem:
        addDeferredSemantic2,
        dsymbolSemantic,
        importAll,
        load,
        runDeferredSemantic2;
    import dmd.identifier: Identifier;
    import dmd.location: Loc;
    import std.algorithm.iteration: map, splitter;
    import std.array: array;

    auto parts = name.splitter('/').map!(part => Identifier.idPool(part)).array;
    const isStatic = false;
    auto import_ = new Import(
        Loc.initial,
        parts[0 .. $ - 1],
        parts[$ - 1],
        /*aliasId*/ null,
        isStatic,
    );
    if (import_.load(null) || import_.mod is null)
        return false;
    // With no scope, dmd does not know for which root module it loads it.
    import_.mod.importedFrom = importer.importedFrom;
    import_.mod.importAll(null);
    import_.mod.dsymbolSemantic(null);
    addDeferredSemantic2(import_);
    runDeferredSemantic2;
    return true;
}


// The files that decide what the module `module_` declares, with their stamps.
package string filesOf(imported!"dmd.dmodule".Module module_) {
    import dmd.root.string: toDString;
    import snakebite.host.files: FileStamp;
    import std.array: Appender;
    import std.conv: to;

    Appender!string text;
    void put(in char[] fileName) {
        text.put(fileName);
        text.put(FileStamp.of(fileName).to!string);
    }
    put(module_.srcfile.toString);
    foreach (fileName; module_.contentImportedFiles)
        put(fileName.toDString);
    return text[];
}
