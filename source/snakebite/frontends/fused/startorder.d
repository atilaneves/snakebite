module snakebite.frontends.fused.startorder;


private:


import snakebite.frontends.fused.modules: Modules;
import snakebite.frontends.syntax.numbers: ImportIndex, ModuleIndex;
import snakebite.start.data: ModuleStart;


// Gives the start data of each root module of `modules` the names of the
// modules that it imports, and whether druntime orders it. `starts` has the
// functions that the start of the program calls, and `elaboration` is what the
// rules know of the modules.
package void setOrder(Elaboration)(
    ref Elaboration elaboration,
    ref Modules modules,
    ModuleStart[] starts,
) {
    import std.algorithm.iteration: filter;
    import std.algorithm.searching: count;

    // `auto`: the walk below changes it.
    auto order = Order!Elaboration(&elaboration, &modules, starts);
    order.readImports;
    // Only the order of two modules that have something to run can go wrong.
    enum minOrdered = 2;
    const canFail =
        starts.count!(start => start.hasPhaseFunctions) >= minOrdered;
    // dmd reads a constructor and the imports in the order of the text, so the
    // place of a constructor counts too.
    const needsWith =
        order.needs(/*needsLibrary*/ true, /*isConstructorFirst*/ true);
    const needsWithout =
        order.needs(/*needsLibrary*/ false, /*isConstructorFirst*/ false);
    foreach (root; modules.roots) {
        const isKnown = needsWith[root.value] == needsWithout[root.value];
        if (canFail && order.hasCycle && !isKnown)
            modules.syntaxOf(root).notImplementedAt(
                /*position*/ 0,
                "the start order of modules that import each other",
            );
        starts[root.value].standalone = !needsWith[root.value];
    }
    foreach (root; modules.roots)
        order.checkLocalImports(root, needsWith);
}


// Which modules druntime orders, as dmd decides it. dmd analyses an imported
// module before the rest of the module that imports it. A module needs an
// order when it has a constructor or a destructor, or when an import of it is
// of a module that dmd knows to need one then. So in a cycle of imports the
// answer depends on the module that dmd analyses first.
private struct Order(Elaboration) {
    private enum State : ubyte {
        unread,
        inProgress,
        done,
    }

    private Elaboration* _elaboration;
    private Modules* _modules;
    private ModuleStart[] _starts;
    // The root modules that each root module imports, in the order of the text.
    private ModuleIndex[][] _imported;
    // Whether each root module imports a module of a library.
    private bool[] _importsLibrary;
    private State[] _states;
    // Whether root modules import each other.
    private bool hasCycle;

    private void readImports() {
        import snakebite.frontends.rules.names: isActive;

        _imported.length = _starts.length;
        _importsLibrary.length = _starts.length;
        foreach (root; _modules.roots) {
            const scope_ = _elaboration.scopeOf(root);
            // `auto`: it gets the names.
            auto start = &_starts[root.value];
            // Each module imports `object` first.
            start.importNames ~= "object";
            const syntax = _modules.syntaxOf(root);
            foreach (index; syntax.importIndices) {
                const import_ = syntax.import_(index);
                if (import_.isLocal
                        || !isActive(*_elaboration, scope_, import_.condition))
                    continue;
                add(root, index);
            }
        }
    }

    private void add(in ModuleIndex root, in ImportIndex index) {
        import std.algorithm.iteration: map;
        import std.array: join;

        _starts[root.value].importNames ~= _modules
            .syntaxOf(root)
            .pathOf(index)
            .map!(part => _modules.spellingOf(part).idup)
            .join(".");
        const imported = _modules.loadedModule(_modules.pathOf(root, index));
        if (!imported.isNone && _modules.isRoot(imported))
            _imported[root.value] ~= imported;
        else
            _importsLibrary[root.value] = true;
    }

    // Whether druntime orders each root module. Each module of a library needs
    // an order when `needsLibrary`, and none does when not. The constructors of
    // a module are before all its imports, or after them.
    private bool[] needs(in bool needsLibrary, in bool isConstructorFirst) {
        // `auto`: the walk changes it.
        auto result = new bool[_starts.length];
        _states = new State[_starts.length];
        foreach (root; _modules.roots)
            analyse(root, needsLibrary, isConstructorFirst, result);
        return result;
    }

    private void analyse(
        in ModuleIndex root,
        in bool needsLibrary,
        in bool isConstructorFirst,
        bool[] needs,
    ) {
        // `auto`: the walk changes it.
        auto state = &_states[root.value];
        hasCycle = hasCycle || *state == State.inProgress;
        if (*state != State.unread)
            return;
        *state = State.inProgress;
        const hasOwn = _starts[root.value].hasPhaseFunctions;
        needs[root.value] = hasOwn && isConstructorFirst;
        foreach (imported; _imported[root.value]) {
            analyse(imported, needsLibrary, isConstructorFirst, needs);
            if (needs[imported.value])
                needs[root.value] = true;
        }
        if (hasOwn || (needsLibrary && _importsLibrary[root.value]))
            needs[root.value] = true;
        *state = State.done;
    }

    // Stops at an import in a function of a root module that druntime orders.
    // It counts only when dmd analyses the function.
    private void checkLocalImports(in ModuleIndex root, in bool[] needs) {
        const syntax = _modules.syntaxOf(root);
        foreach (index; syntax.importIndices) {
            const import_ = syntax.import_(index);
            if (!import_.isLocal)
                continue;
            const imported =
                _modules.loadedModule(_modules.pathOf(root, index));
            const isOrdered = !imported.isNone && imported != root
                && _modules.isRoot(imported) && needs[imported.value]
                && _starts[imported.value].hasPhaseFunctions;
            if (isOrdered)
                syntax.notImplementedAt(
                    import_.start,
                    "an import in a function, of a module with a constructor",
                );
        }
    }
}
