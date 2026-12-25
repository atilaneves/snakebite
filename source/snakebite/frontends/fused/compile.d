module snakebite.frontends.fused.compile;


private:


import snakebite.backends.bytecode.program: Program;
import snakebite.backends.bytecode.runner: Runner;
import snakebite.frontends.fused.modules: Modules;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.parser: Validity;
import snakebite.frontends.syntax.representation: Representation;
import snakebite.native.address: Address;
import snakebite.native.value: TypeFacts;


// Compiles the program whose one source file is `path` into `program`, which
// `runner` runs. `fileName` is the name of that file as the program sees it.
// The files of the modules that it imports are in `importPaths`, and
// `versionIdentifiers` are the ones that the compile defines. The result says
// whether the program is valid; `program` is complete only when it is.
package(snakebite) Validity compile(
    in string path,
    in string fileName,
    in string[] importPaths,
    in string[] versionIdentifiers,
    ref Program program,
    ref Runner runner,
) {
    // An estimate for a program that imports a module of traits.
    enum numExpectedIdentifiers = 4096;

    // `auto`: the compile changes the modules.
    auto modules = new Modules(
        new Identifiers(numExpectedIdentifiers),
        path,
        importPaths,
        versionIdentifiers,
    );
    return Compilation(modules, fileName, &program, &runner)
        .compileProgram;
}


// One compile. It is the `Lookup` of the rules: see `Reading`.
private struct Compilation {
    import snakebite.backends.bytecode.program: Module;
    import snakebite.backends.bytecode.vm: Arg;
    import snakebite.backends.bytecode.writer: CodeWriter;
    import snakebite.frontends.rules.elaboration: Elaboration;
    import snakebite.frontends.rules.functions: FunctionType;
    import snakebite.frontends.rules.reading: Reading;
    import snakebite.frontends.rules.value: Value;
    import snakebite.frontends.syntax.column: Arrays, Column;
    import snakebite.frontends.syntax.numbers:
        BlockIndex, NodeIndex, Number;
    import snakebite.frontends.syntax.numbertable: NumberTable;
    import snakebite.native.signature: Shape, Signature;
    import snakebite.stack.hostcall: HostCallLayout;

    private Program* _program;
    private Runner* _runner;
    private Module* _module;
    private Modules* _modules;
    private Elaboration!Modules _elaboration;
    // The module of the program.
    private const(Representation)* _root;

    // The functions that something demanded, and the index of each by the
    // node of its declaration.
    private alias FunctionIndex = Number!"function";
    private Column!(FunctionType, FunctionIndex) _functions;
    private NumberTable!(NodeIndex, FunctionIndex) _functionAt;

    // Storage for the arrays that the functions and their calls have.
    private Arrays!(FunctionType.Parameter) _parameters;
    private Arrays!Arg _arguments;
    private Arrays!(HostCallLayout.Argument) _hostArguments;
    // The shapes of the parameters of one function.
    private Column!Shape _shapes;

    // The name of the source file as the program sees it.
    private string _fileName;

    private this(
        Modules* modules,
        in string fileName,
        Program* program,
        Runner* runner,
    ) {
        _fileName = fileName;
        _program = program;
        _runner = runner;
        _module = program.newModule;
        _modules = modules;
        _elaboration = Elaboration!Modules(modules);
        _root = modules.syntaxOf(Modules.root);
    }

    private Validity compileProgram() {
        import snakebite.frontends.rules.checks: checkModule;

        if (_modules.parseProgram == Validity.invalid
                || checkModule(_elaboration, Modules.root) == Validity.invalid)
            return Validity.invalid;
        // Each function has a block, so the column does not grow, and a
        // pointer to an item of it stays valid.
        const numBlocks = _root.numBlocks;
        _functions = typeof(_functions)(numBlocks);

        // `auto`: it reads each body.
        auto reading = Reading!(Compilation, CodeWriter)(&this, _root);
        // A program has the functions that nothing calls too, and D checks
        // each of them. The loop adds no block.
        foreach (i; 0 .. numBlocks)
            if (compileBody(reading, BlockIndex(i)) == Validity.invalid)
                return Validity.invalid;
        return _elaboration.hasEndlessTemplate
            ? Validity.invalid
            : addStartData;
    }

    private Validity compileBody(
        ref Reading!(Compilation, CodeWriter) reading,
        in BlockIndex block,
    ) {
        import snakebite.frontends.rules.functions: readBody;
        import snakebite.frontends.rules.types: factsOf;

        const declaration = _root.block(block).declaration;
        // The block of a template has none.
        if (declaration.isNone)
            return Validity.valid;
        // `auto`: the code goes to its function.
        auto type = functionAt(declaration);
        if (type is null || _modules.parseBody(block) == Validity.invalid)
            return Validity.invalid;
        const body_ = _root.block(block).firstNode;
        const validity = readBody(
            reading,
            CodeWriter(_program),
            type,
            body_,
            _fileName,
        );
        if (validity == Validity.invalid)
            return Validity.invalid;

        reading.completeInto(
            type.code,
            type.returnType.factsOf,
            signatureOf(*type),
            hostCallOf(*type),
            *_runner,
        );
        return Validity.valid;
    }

    private const(Signature)* signatureOf(in FunctionType type) {
        import snakebite.frontends.rules.types: factsOf;

        _shapes.truncate(0);
        foreach (parameter; type.parameters)
            // Each basic type that the frontend has goes in an integer
            // register.
            _shapes.put(Shape.of(parameter.type.factsOf, Shape.Class.integer));
        return _program.signatureOf(_shapes.items);
    }

    // What the host needs to call the function of `type`.
    private HostCallLayout hostCallOf(in FunctionType type) {
        import snakebite.frontends.rules.types: factsOf;

        HostCallLayout layout;
        layout.name = nameAt(_root.nameNodeOf(type.declaration));
        layout.parameters = _hostArguments.take(type.parameters.length);
        foreach (i, parameter; type.parameters)
            layout.parameters[i] = HostCallLayout.Argument.of(
                parameter.offset,
                parameter.type.factsOf,
            );
        return layout;
    }

    // What the rules ask: see `Reading`.

    // The type of the function that is declared at `declaration`, or null
    // when its declaration is not valid.
    package(snakebite.frontends) FunctionType* functionAt(
        in NodeIndex declaration,
    ) {
        import snakebite.frontends.rules.functions: functionType;

        const known = _functionAt.find(declaration);
        if (!known.isNone)
            return &_functions[known];
        // `auto`: it goes into a column whose items have mutable parts.
        auto type = functionType(
            _root,
            declaration,
            _module.newFunction,
            _parameters,
        );
        if (type.isNull)
            return null;
        const index = _functions.put(type.get);
        _functionAt.add(declaration, index);
        return &_functions[index];
    }

    package(snakebite.frontends) Value valueAt(in NodeIndex node) {
        import snakebite.frontends.rules.checking: valueInFunction;

        const scope_ = _elaboration.scopeOf(Modules.root);
        return valueInFunction(_elaboration, scope_, node);
    }

    package(snakebite.frontends) Arg[] arguments(in size_t numArguments) {
        return _arguments.take(numArguments);
    }

    package(snakebite.frontends) Address constant(
        in ulong value,
        in TypeFacts facts,
    ) {
        import snakebite.native.address: Target;

        // `auto`: it gets its bytes.
        auto placed = _module.reserveConstant(facts);
        // The low bytes of the value come first in memory.
        // Not `auto`: the value is seen as bytes.
        const(void)[] bytes = (&value)[0 .. 1];
        placed.bytes[] = bytes[0 .. facts.size];
        return Address(Target.Kind.constantPool, placed.ptr, placed.where);
    }

    // The text of the name at `node`. It is a copy: the storage of the
    // identifiers can change, and the program keeps the name.
    private string nameAt(in NodeIndex node) const {
        const name = _root.node(node).name;
        return _modules.spellingOf(_root.identifierOf(name)).idup;
    }

    // The start data of the program, whose functions are compiled.
    private Validity addStartData() {
        import snakebite.backends.bytecode.runner: StartFunction;
        import snakebite.frontends.rules.functions: canBeMain, functionNode;
        import snakebite.frontends.syntax.representation: BasicType;
        import snakebite.start.data: MainStart;

        _module.start.name = moduleName;
        // It has nothing that must run before or after another module.
        _module.start.standalone = true;
        _program.startData.modules ~= &_module.start;

        const declaration = functionNode(
            _root,
            _root.declarationOf(Identifiers.WellKnown.main_),
        );
        if (declaration.isNone)
            _root.notImplementedAt(/*position*/ 0, "a program with no `main`");
        // `auto`: the start of the program refers to its code.
        auto type = functionAt(declaration);
        if (!canBeMain(*type))
            return Validity.invalid;
        // `auto`: the start data gets it.
        auto main = MainStart(
            returnsVoid: type.returnType == BasicType.void_,
            function_: new StartFunction(_runner, type.code),
        );
        _module.start.main = main;
        return Validity.valid;
    }

    // The name that the module declares, or the one of its file.
    private string moduleName() const {
        import std.array: join;
        import std.algorithm.iteration: map;
        import std.path: baseName, stripExtension;

        const declared = _root.moduleName.map!(node => nameAt(node)).join(".");
        return declared.length
            ? declared
            : _root.source.fileName.baseName.stripExtension;
    }
}
