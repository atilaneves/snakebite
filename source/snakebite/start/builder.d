module snakebite.start.builder;


private:


import snakebite.frontend.dmd.functions: hasCLinkage;
import snakebite.program: Program;
import snakebite.start.data:
    dependencyModulesOf, FunctionHandle, GateStorage, MainStart, ModuleStart,
    StartData, StartRole;


// What the builder asks of a backend.
alias CompiledFunction =
    FunctionHandle delegate(imported!"snakebite.frontend.ast".FuncDeclaration);
alias StaticStorage =
    imported!"snakebite.native.staticstore".Placed delegate(imported!"snakebite.frontend.ast".VarDeclaration);
alias ModuleStorage =
    ModuleStart* delegate(imported!"snakebite.frontend.ast".Module);


// Reads the frontend one time and builds the start data of `program`: one
// `ModuleStart` for each root module, each made from its module alone. The
// functions in it are the ones `compiledFunction` names; it compiles them
// when it likes. `staticStorage` gives the bytes of a static variable.
// `moduleStorage` gives the storage of the `ModuleStart` of a root module; the
// builder overwrites it. A failure throws before the caller has a value to
// keep, and can leave `ModuleStart`s half filled.
public StartData buildStartData(
    Program program,
    CompiledFunction compiledFunction,
    StaticStorage staticStorage,
    ModuleStorage moduleStorage,
) {
    StartData data;
    data.betterC = program.checks.betterC;
    if (!data.betterC)
        data.dependencyModules = dependencyModulesOf(program.dependencyImage);
    foreach (module_; program.rootModules) {
        // `auto`: the code writes through the pointer, so it cannot be const.
        auto start = moduleStorage(module_);
        *start = startOf(module_, data.betterC, compiledFunction, staticStorage);
        data.modules ~= start;
    }
    return data;
}


// The `ModuleStart` of `module_`, from that module alone. Under `-betterC`
// dmd makes no `ModuleInfo`: it has the name and `main` only.
private ModuleStart startOf(
    imported!"snakebite.frontend.ast".Module module_,
    in bool betterC,
    CompiledFunction compiledFunction,
    StaticStorage staticStorage,
) {
    import snakebite.frontend.dmd.functions:
        findFunction, findModuleFunctions, prettyNameOf;
    import snakebite.frontend.ast: FuncDeclaration;

    ModuleStart start;
    start.name = prettyNameOf(module_);
    if (auto main_ = findFunction(module_, "main"))
        start.main = mainStartOf(main_, compiledFunction);
    if (betterC)
        return start;

    start.standalone = !module_.needmoduleinfo;
    foreach (imported; module_.aimports)
        start.importNames ~= prettyNameOf(imported);

    auto functions = findModuleFunctions(module_);
    void add(FuncDeclaration[] declared, in StartRole role) {
        foreach (function_; declared)
            start.add(role, compiledFunction(function_));
    }
    with (StartRole) {
        add(functions.independentConstructors, independentConstructor);
        add(functions.sharedConstructors, sharedConstructor);
        add(functions.threadConstructors, threadConstructor);
        add(functions.sharedDestructors, sharedDestructor);
        add(functions.threadDestructors, threadDestructor);
        add(functions.unittests, unitTest);
        add(functions.crtConstructors, crtConstructor);
        add(functions.crtDestructors, crtDestructor);
    }
    start.sharedGates = gatesOf(staticStorage, functions.sharedDestructors);
    start.threadGates = gatesOf(staticStorage, functions.threadDestructors);
    return start;
}


private MainStart mainStartOf(
    imported!"snakebite.frontend.ast".FuncDeclaration main_,
    CompiledFunction compiledFunction,
) {
    import snakebite.frontend.dmd.functions: typeFunctionOf;
    import snakebite.frontend.ast: nextOf, Tvoid;
    import snakebite.frontend.typefacts: baseType;

    MainStart start;
    start.cLinkage = hasCLinkage(main_);
    start.returnsVoid = main_.type.nextOf.baseType.ty == Tvoid;
    start.parameterCount = typeFunctionOf(main_).parameterList.length;
    start.function_ = compiledFunction(main_);
    return start;
}


private GateStorage[] gatesOf(
    StaticStorage staticStorage,
    imported!"snakebite.frontend.ast".FuncDeclaration[] destructors,
) {
    GateStorage[] gates;
    foreach (destructor; destructors)
        if (auto gate = destructor.isStaticDtorDeclaration.vgate)
            if (auto storage = staticStorage(gate))
                if (storage.length)
                    gates ~= storage;
    return gates;
}
