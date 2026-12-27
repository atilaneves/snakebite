module snakebite.frontends.fused.startorder;


private:


import snakebite.frontends.fused.modules: Modules;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, ImportIndex, ModuleIndex;
import snakebite.start.data: ModuleStart;


// Where the constructors and the destructors of a root module are.
package struct OwnFunctions {
    // The byte of the text where the first one is that is in no struct, or the
    // largest number.
    package uint first = uint.max;
    // Whether a struct has one: dmd can analyse a struct before its place in
    // the text.
    package bool areInStruct;
}


// Gives the start data of each root module of `modules` what druntime sorts the
// modules with: the names of the modules that it imports, and whether druntime
// orders the module at all. druntime itself does the sort, and refuses a cycle.
//
// dmd writes into the record of a module whether druntime orders it, and leaves
// out the imports of modules that it does not order. For two modules that
// import each other, dmd decides that while its analysis goes over the modules,
// so the answer depends on the order of the analysis.
//
// `starts` has the functions that the start of the program calls, `own` says
// where they are, and `elaboration` is what the rules know of the modules.
package void setOrder(Elaboration)(
    ref Elaboration elaboration,
    ref Modules modules,
    ModuleStart[] starts,
    in OwnFunctions[] own,
) {
    import std.algorithm.searching: count;

    // `auto`: the walks below change it.
    auto order = Order(&modules, starts, own);
    order.readImports(elaboration);
    foreach (ref start; starts)
        start.standalone = !start.hasPhaseFunctions;
    // One module alone has no order.
    enum minOrdered = 2;
    if (starts.count!(start => start.hasPhaseFunctions) < minOrdered)
        return;
    order.findGroups;
    order.setStandalone;
    order.checkLocalImports;
}


private struct Order {
    // An import of a root module in the text of another one.
    private static struct Edge {
        private ModuleIndex _imported;
        private uint _position;
        private bool _isSelective;
    }

    private static struct Item {
        private Edge[] _edges;
        private bool _importsLibrary;
        // The number of the group of root modules that import each other, or
        // zero before the walk gave it one. A module of another group that it
        // imports has a smaller number.
        private uint _group;
        // Of the walk that finds the groups: the number of the module in the
        // order of the walk, and the smallest one that it reaches.
        private uint _number;
        private uint _smallest;
        // Whether the module, or one that it reaches, has something to run.
        private bool _canNeed;
    }

    private Modules* _modules;
    private ModuleStart[] _starts;
    private const(OwnFunctions)[] _own;
    private Item[] _items;
    // The number of modules in each group.
    private uint[] _groupSizes = [0];
    private uint _numVisited;
    private ModuleIndex[] _open;

    @disable this();

    private this(
        Modules* modules,
        ModuleStart[] starts,
        const(OwnFunctions)[] own,
    ) {
        _modules = modules;
        _starts = starts;
        _own = own;
        _items = new Item[starts.length];
    }

    private ref Item itemOf(in ModuleIndex root) return {
        return _items[root.value];
    }

    private bool hasOwn(in ModuleIndex root) const {
        return _starts[root.value].hasPhaseFunctions;
    }

    private void readImports(Elaboration)(ref Elaboration elaboration) {
        import snakebite.frontends.rules.names: isActive;

        foreach (root; _modules.roots) {
            const scope_ = elaboration.scopeOf(root);
            // Each module imports `object` first.
            _starts[root.value].importNames ~=
                spelled([Identifiers.WellKnown.object_]);
            const syntax = _modules.syntaxOf(root);
            foreach (index; syntax.importIndices) {
                const import_ = syntax.import_(index);
                if (!import_.isLocal
                        && isActive(elaboration, scope_, import_.condition))
                    add(root, index);
            }
        }
    }

    // The name of a module as D writes it.
    private string spelled(in IdentifierNumber[] parts) {
        import std.algorithm.iteration: map;
        import std.array: join;

        return parts.map!(part => _modules.spellingOf(part).idup).join(".");
    }

    private void add(in ModuleIndex root, in ImportIndex index) {
        const syntax = _modules.syntaxOf(root);
        _starts[root.value].importNames ~= spelled(syntax.pathOf(index));
        const imported = importedRoot(root, index);
        if (imported.isNone) {
            itemOf(root)._importsLibrary = true;
            return;
        }
        const import_ = syntax.import_(index);
        const position = syntax.source.placeInFile(import_.start);
        itemOf(root)._edges ~= Edge(imported, position, import_.isSelective);
    }

    // The root module that the import names, or none.
    private ModuleIndex importedRoot(
        in ModuleIndex root,
        in ImportIndex index,
    ) {
        const imported = _modules.loadedModule(_modules.pathOf(root, index));
        return !imported.isNone && _modules.isRoot(imported)
            ? imported
            : ModuleIndex.init;
    }

    private void findGroups() {
        foreach (root; _modules.roots)
            if (itemOf(root)._number == 0)
                visit(root);
    }

    // Tarjan's algorithm: a group is complete when the walk leaves the first
    // module of it.
    private void visit(in ModuleIndex root) {
        import std.algorithm.comparison: min;

        // `auto`: the walk changes it.
        auto item = &itemOf(root);
        item._number = item._smallest = ++_numVisited;
        item._canNeed = hasOwn(root);
        const firstOpen = _open.length;
        _open ~= root;
        foreach (edge; item._edges) {
            // `auto`: the walk changes it.
            auto imported = &itemOf(edge._imported);
            if (imported._number == 0)
                visit(edge._imported);
            if (imported._group == 0)
                item._smallest = min(item._smallest, imported._smallest);
            item._canNeed = item._canNeed || imported._canNeed;
        }
        if (item._smallest != item._number)
            return;
        const group = cast(uint) _groupSizes.length;
        const members = _open[firstOpen .. $];
        _groupSizes ~= cast(uint) members.length;
        foreach (member; members) {
            itemOf(member)._group = group;
            // It reaches each module that the first one reaches.
            itemOf(member)._canNeed = item._canNeed;
        }
        _open = _open[0 .. firstOpen];
    }

    private bool isInCycle(in ModuleIndex root) {
        return _groupSizes[itemOf(root)._group] > 1;
    }

    private bool areInOneGroup(in ModuleIndex a, in ModuleIndex b) {
        return itemOf(a)._group == itemOf(b)._group;
    }

    private void setStandalone() {
        import std.algorithm.searching: any;

        foreach (root; _modules.roots)
            checkOrderOfEdges(root);
        const surely = sureNeeds;
        bool isUnsure(in ModuleIndex root) {
            // The answer has no effect for a module that reaches nothing to
            // run.
            return itemOf(root)._canNeed && !surely[root.value];
        }
        const isKnown = !_modules.roots.any!isUnsure;
        const needs = isKnown ? surely : analysedNeeds;
        foreach (root; _modules.roots)
            _starts[root.value].standalone = !needs[root.value];
    }

    // The message of druntime for a cycle depends on the order of the imports
    // of a module. dmd analyses a selective import early when something uses a
    // name of it before.
    private void checkOrderOfEdges(in ModuleIndex root) {
        if (!isInCycle(root))
            return;
        // Whether an earlier import is of another module of the group.
        bool hasEarlier;
        ModuleIndex first;
        foreach (edge; itemOf(root)._edges) {
            if (!areInOneGroup(root, edge._imported) || edge._imported == root)
                continue;
            hasEarlier = !first.isNone && first != edge._imported;
            if (hasEarlier && edge._isSelective)
                stop(root, edge._position);
            if (first.isNone)
                first = edge._imported;
        }
    }

    private noreturn stop(in ModuleIndex root, in uint position) {
        _modules.syntaxOf(root).notImplementedAt(
            position,
            "the start order of modules that import each other",
        );
    }

    // Whether each module needs an order, whatever the order of the analysis
    // is: it has something to run, or it imports a module that has, or one of
    // another group that needs an order.
    private bool[] sureNeeds() {
        import std.algorithm.searching: any;
        import std.algorithm.sorting: sort;
        import std.array: array;

        // `auto`: it gets the answers.
        auto result = new bool[_items.length];
        // Not `const`: the sort changes it.
        auto roots = _modules.roots.array;
        roots.sort!((a, b) => itemOf(a)._group < itemOf(b)._group);
        foreach (root; roots)
            result[root.value] = hasOwn(root) || itemOf(root)._edges.any!(edge =>
                hasOwn(edge._imported)
                    || (!areInOneGroup(root, edge._imported)
                        && result[edge._imported.value]));
        return result;
    }

    // Whether each module needs an order, for the order of the analysis of dmd.
    private bool[] analysedNeeds() {
        foreach (root; _modules.roots) {
            if (!isInCycle(root) || !itemOf(root)._canNeed)
                continue;
            if (_own[root.value].areInStruct)
                stop(root, /*position*/ 0);
            foreach (edge; itemOf(root)._edges) {
                // One mixin has the import and the first function.
                const isInOneMixin = edge._position == _own[root.value].first;
                const isHard = edge._isSelective || isInOneMixin;
                if (isHard && areInOneGroup(root, edge._imported))
                    stop(root, edge._position);
            }
        }
        const needsAtMost = needsWhen(/*needsLibrary*/ true);
        const needsAtLeast = needsWhen(/*needsLibrary*/ false);
        foreach (root; _modules.roots) {
            const isKnown = needsAtMost[root.value] == needsAtLeast[root.value];
            if (itemOf(root)._canNeed && !isKnown)
                stop(root, /*position*/ 0);
        }
        return needsAtMost.dup;
    }

    // The two walks of dmd over the modules that set whether one needs an
    // order. Each walk goes into an imported module at its import. The first one
    // finds a constructor or a destructor at its place in the text; the second
    // one goes over the imports only. Each module of a library needs an order
    // when `needsLibrary`, and none does when not.
    private bool[] needsWhen(in bool needsLibrary) {
        // `auto`: the walks change them.
        auto needs = new bool[_items.length];
        foreach (isFirst; [true, false]) {
            auto isSeen = new bool[_items.length];
            void analyse(in ModuleIndex root) {
                if (isSeen[root.value])
                    return;
                isSeen[root.value] = true;
                const item = itemOf(root);
                const own = _own[root.value].first;
                foreach (edge; item._edges) {
                    if (isFirst && own < edge._position)
                        needs[root.value] = true;
                    analyse(edge._imported);
                    if (needs[edge._imported.value])
                        needs[root.value] = true;
                }
                const needsOther = needsLibrary && item._importsLibrary;
                if (hasOwn(root) || needsOther)
                    needs[root.value] = true;
            }
            foreach (root; _modules.roots)
                analyse(root);
        }
        return needs;
    }

    // Stops at an import in a function, a struct or a template that can give
    // druntime an import, or a module to order, that the imports of the module
    // do not give it: dmd counts such an import only when it analyses the text
    // around it.
    private void checkLocalImports() {
        import std.algorithm.searching: canFind;

        foreach (root; _modules.roots) {
            const syntax = _modules.syntaxOf(root);
            foreach (index; syntax.importIndices) {
                const import_ = syntax.import_(index);
                if (!import_.isLocal)
                    continue;
                const imported = importedRoot(root, index);
                const isUnordered = itemOf(root)._canNeed
                    && _starts[root.value].standalone;
                const isKnown = imported.isNone
                    ? !isUnordered
                    : imported == root || !itemOf(imported)._canNeed
                        || (!areInOneGroup(root, imported)
                            && itemOf(root)._edges
                                .canFind!(edge => edge._imported == imported));
                if (!isKnown)
                    syntax.notImplementedAt(
                        import_.start,
                        "an import in a function, of a module with a constructor",
                    );
            }
        }
    }
}
