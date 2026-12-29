module snakebite.program;


private:


// The root modules of the guest program, parsed and semantically analysed by
// the frontend, and its entry point. A dub project is not special: a
// dub-aware driver asks dub for import paths and flags and builds one of
// these.
public struct Program {
    import snakebite.image.dependency: DependencyImage;
    import snakebite.frontend.ast: Dsymbol, FuncDeclaration, Module;
    import snakebite.failure.halt: HaltAction, HostActions;
    import snakebite.frontend.checks: Checks;
    import snakebite.frontend.dmd.linking: LinkMap;
    import snakebite.language.definition: Definition;

    // `func` is null when the program has no `main`, which is not an error: a
    // bare directory of `.d` files can be a library.
    struct Main {
        FuncDeclaration func;
    }

    Module[] rootModules;
    // Built once from `rootModules`, for the `O(1)` lookup of `isRootOwned`
    // and `whereDefined`; see `snakebite.frontend.dmd.functions.isRootOwned`.
    private bool[Module] _rootModuleSet;
    // Built once from `rootModules`; see `linkedFunctionOf`.
    private LinkMap _links;
    Main main;
    private Checks _checks;
    private HostActions _actions;
    // Prepared for this project's execution before any guest code runs.
    const(DependencyImage)* dependencyImage;

    // The entry point is the module-level `main` of the root modules, which
    // can be one at most. `checks` are the ones the frontend analysed
    // `rootModules` under, and `actions` are what `-checkaction=halt` does
    // here: the default halt ends the process, as compiled code does.
    this(
        Module[] rootModules,
        in Checks checks = Checks(),
        in HostActions actions = HostActions(),
    ) {
        import snakebite.frontend.compiler: withCompilerLock;
        import snakebite.frontend.dmd.functions: findFunction, prettyNameOf;
        import std.conv: text;
        import snakebite.failure.report: SnakebiteException;

        this.rootModules = rootModules;
        _checks = checks;
        _actions = actions;
        // The walks read the frontend's global state, which a thread that
        // evaluates a literal changes under the lock at the same time.
        withCompilerLock({
            _links = LinkMap(rootModules);
            foreach (module_; rootModules) {
                _rootModuleSet[module_] = true;
            }

            Module mainModule;
            foreach (module_; rootModules) {
                auto found = findFunction(module_, "main");
                if (found is null)
                    continue;
                // As a compiler does, two `main` functions are an error.
                if (mainModule !is null)
                    throw new SnakebiteException(text(
                        "only one entry point `main` is allowed: found in `",
                        prettyNameOf(mainModule), "` and `",
                        prettyNameOf(module_), "`"));
                mainModule = module_;
                main = Main(found);
            }
        });
    }

    public Checks checks() const {
        return _checks;
    }

    // What a backend that can hold a function pointer stores.
    public HaltAction haltAction() const {
        return _actions.halt;
    }

    public noreturn halt() const {
        _actions.halt();
    }

    // The root definition that the linker makes of the declaration
    // `function_`, or `function_` itself. Backends ask this once for each
    // function, through `CallSelection.definitionOf`, not for each call.
    public FuncDeclaration linkedFunctionOf(
        FuncDeclaration function_,
    ) const {
        import snakebite.frontend.dmd.mangle: mangledNameOf;

        // DMD declarations are mutable.
        auto definition = _links.definitionOf(function_);
        if (definition !is function_ && dependencyImage !is null) {
            if (dependencyImage.needsRootEntries)
                return function_;
            if (dependencyImage.redirected(mangledNameOf(function_)))
                return function_;
        }
        return definition;
    }

    public bool definesLinkableFunctions() const {
        return _links.definesLinkableFunctions;
    }

    // The root functions that another object can reach by name.
    public void eachLinkableFunction(
        scope void delegate(string, FuncDeclaration) visit,
    ) const {
        _links.eachFunction(visit);
    }

    public FuncDeclaration linkableFunctionNamed(in string name) const {
        return _links.functionNamed(name);
    }

    // As `linkedFunctionOf`, for an `extern` variable.
    public imported!"snakebite.frontend.ast".VarDeclaration linkedVariableOf(
        imported!"snakebite.frontend.ast".VarDeclaration variable,
    ) const {
        import snakebite.frontend.dmd.mangle: nativeSymbolName;

        // DMD declarations are mutable.
        auto definition = _links.definitionOf(variable);
        if (definition !is variable && dependencyImage !is null
                && dependencyImage.redirected(nativeSymbolName(variable)))
            return variable;
        return definition;
    }

    // Whether the `main` of the program is the C entry point. The choice of
    // the dependency image needs the answer before any compile, so before the
    // start data (see "Start data" in `CONTEXT.md`) exists.
    public bool hasCEntryPoint() const {
        import snakebite.frontend.dmd.functions: hasCLinkage;

        return main.func !is null && hasCLinkage(cast() main.func);
    }

    // Whether `declaration` belongs to one of this program's own root
    // modules, rather than one dmd only reached through an `import`. A
    // declaration with no body or an `extern` one is root-owned too, and
    // `whereDefined` says it is defined elsewhere. The source of the
    // dependency image asks it, where that difference matters.
    public bool isRootOwned(
        Dsymbol declaration,
    ) const {
        import snakebite.frontend.dmd.functions:
            frontendIsRootOwned = isRootOwned;

        return frontendIsRootOwned(declaration, _rootModuleSet);
    }

    // Where `declaration` is defined: the one decision that the call
    // selection and the static data, TypeInfo and class information take
    // for a declaration (`snakebite.frontend.dmd.functions`).
    public Definition whereDefined(Dsymbol declaration) const {
        import snakebite.frontend.dmd.functions:
            frontendWhereDefined = whereDefined;

        return frontendWhereDefined(declaration, _rootModuleSet);
    }
}
