module snakebite.frontends.fused.compile;


private:


import snakebite.backends.bytecode.program: Program;
import snakebite.backends.bytecode.runner: Runner;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.parser: Validity;
import snakebite.frontends.syntax.representation: Node, Representation;
import snakebite.native.address: Address;
import snakebite.native.value: TypeFacts;


// Compiles the program whose one source file is `fileName` into `program`,
// which `runner` runs. The files of the modules that it imports are in
// `importPaths`, and `versionIdentifiers` are the ones that the compile
// defines. The result says whether the program is valid; `program` is complete
// only when it is.
package(snakebite) Validity compile(
    in string fileName, in string[] importPaths,
    in string[] versionIdentifiers, ref Program program, ref Runner runner,
) {
    auto compilation = new Compilation(&program, &runner);
    compilation.prepare(fileName, importPaths, versionIdentifiers);
    return compilation.compileProgram;
}


// One compile. It is the host of the rules.
private struct Compilation {
    import snakebite.backends.bytecode.program: Module;
    import snakebite.backends.bytecode.writer: CodeWriter;
    import snakebite.frontends.fused.modules: Modules;
    import snakebite.frontends.rules.elaboration: Elaboration, Scope;
    import snakebite.frontends.rules.functions: FunctionType;
    import snakebite.frontends.rules.value: Value;
    import snakebite.frontends.syntax.numbertable: NumberTable;

    package(snakebite.frontends) alias Code = CodeWriter;

    private Program* _program;
    private Runner* _runner;
    private Module* _module;
    private Identifiers* _identifiers;
    private Modules* _modules;
    private Elaboration!Modules* _elaboration;
    // The module of the program.
    private Representation* _root;
    // The functions that something demanded, and the index of each by the
    // node of its declaration.
    private FunctionType*[] _functions;
    private NumberTable _functionAt;

    private this(Program* program, Runner* runner) {
        _program = program;
        _runner = runner;
        _module = program.newModule;
    }

    private void prepare(
        in string fileName, in string[] importPaths,
        in string[] versionIdentifiers,
    ) {
        // An estimate for a program that imports a module of traits.
        enum numExpectedIdentifiers = 4096;

        _identifiers = new Identifiers(numExpectedIdentifiers);
        _modules = new Modules(
            _identifiers, fileName, importPaths, versionIdentifiers);
        _root = _modules.syntaxOf(Modules.root);
        _elaboration = new Elaboration!Modules(_modules);
    }

    private Validity compileProgram() {
        import snakebite.frontends.rules.checks: checkModule;
        import snakebite.frontends.syntax.parser: parseModule;
        import snakebite.frontends.syntax.representation: Block;

        if (parseModule(_root, _identifiers) == Validity.invalid
                || checkModule(*_elaboration, rootScope) == Validity.invalid)
            return Validity.invalid;
        // A program has the functions that nothing calls too, and D checks
        // each of them. The loop adds no function.
        foreach (index; 0 .. _root.blocks.length)
            if (_root.blocks[index].kind == Block.Kind.functionBody
                    && compileBody(index) == Validity.invalid)
                return Validity.invalid;
        return addStartData;
    }

    private Scope rootScope() {
        return Scope(_root, Modules.root);
    }

    private Validity compileBody(in uint block) {
        import snakebite.frontends.rules.functions: readBody;
        import snakebite.frontends.rules.reading: Reading;
        import snakebite.frontends.rules.types: factsOf;
        import snakebite.frontends.syntax.parser: parseBody;
        import snakebite.native.signature: Shape, Signature;
        import snakebite.stack.hostcall: HostCallLayout;
        import std.algorithm.iteration: map;
        import std.array: array;

        const declaration = _root.blocks[block].declaration;
        const type = functionAt(declaration);
        if (type is null
                || parseBody(_root, _identifiers, block) == Validity.invalid)
            return Validity.invalid;

        auto reading = Reading!Compilation(
            &this, _root, CodeWriter(_program));
        const body_ = _root.blocks[block].firstNode;
        if (readBody(reading, type, body_) == Validity.invalid)
            return Validity.invalid;

        const shapes = type.parameters.map!((in parameter) {
            const facts = parameter.type.factsOf;
            return Shape(facts.size, facts.alignment, Shape.Class.integer);
        }).array;
        HostCallLayout layout;
        layout.name = nameAt(declaration + 2); // the node after the type
        layout.parameters = type.parameters.map!(parameter =>
            HostCallLayout.Argument(
                parameter.offset, parameter.type.factsOf.size)).array;
        reading.code.completeInto(
            _functions[_functionAt.find(declaration)].code,
            type.returnType.factsOf,
            _program.signatures.intern(shapes, Signature.Variadic.none),
            layout,
            *_runner,
        );
        return Validity.valid;
    }

    // The type of the function that is declared at `declaration`, or null
    // when its declaration is not valid.
    private const(FunctionType)* functionAt(in uint declaration) {
        import snakebite.frontends.rules.functions: functionType;

        const known = _functionAt.find(declaration);
        if (known != NumberTable.none)
            return _functions[known];
        _functionAt.add(declaration, cast(uint) _functions.length);
        _functions ~= functionType(_root, declaration, _module.newFunction);
        return _functions[$ - 1];
    }

    // What the rules ask: see `Reading`.

    package(snakebite.frontends) const(FunctionType)* functionOf(
        in uint name, in uint node,
    ) {
        const declaration = functionNamed(name, node);
        return declaration == Node.noName ? null : functionAt(declaration);
    }

    // The node of the function with the name whose index is `name`, or
    // `Node.noName` when a module does not have one.
    private uint functionNamed(in uint name, in uint node) const {
        import snakebite.frontends.syntax.representation: Declaration;

        const first = _root.members.find(name);
        if (first == NumberTable.none)
            return Node.noName;
        const declaration = _root.declarations[first];
        if (_root.nodes[declaration.node].kind != Node.Kind.function_)
            return Node.noName;
        if (declaration.next != Declaration.none)
            _root.notImplemented(node, "two functions with one name");
        return declaration.node;
    }

    package(snakebite.frontends) Value valueAt(in uint node) {
        import snakebite.frontends.rules.checking: valueOf;
        import snakebite.frontends.rules.compiletime: meaningOf;

        return valueOf(*_elaboration, rootScope,
            meaningOf(*_elaboration, rootScope, node), node);
    }

    package(snakebite.frontends) Address constant(
        in ulong value, in TypeFacts facts,
    ) {
        import snakebite.native.address: Target;

        auto placed = _module.blocks.reserve(facts);
        // The low bytes of the value come first in memory.
        placed.bytes[] = (() @trusted => cast(const(void)[])
            (&value)[0 .. 1])()[0 .. facts.size];
        return Address(Target.Kind.constantPool, placed.ptr, placed.where);
    }

    private string nameAt(in uint node) const {
        return _identifiers
            .spellingOf(_root.names[_root.nodes[node].operand]).idup;
    }

    // The start data of the program, whose functions are compiled.
    private Validity addStartData() {
        import snakebite.backends.bytecode.runner: StartFunction;
        import snakebite.frontends.syntax.identifiers: Identifiers;
        import snakebite.frontends.syntax.representation: BasicType;
        import snakebite.start.data: MainStart;

        _module.start.name = moduleName;
        // It has nothing that must run before or after another module.
        _module.start.standalone = true;
        _program.startData.modules ~= &_module.start;

        const declaration = functionNamed(
            _root.nameOf(Identifiers.WellKnown.main_), /*node*/ 0);
        if (declaration == Node.noName)
            _root.source.notImplemented(0, "a program with no `main`");
        auto type = _functions[_functionAt.find(declaration)];
        if (type.parameters.length != 0
                || (type.returnType != BasicType.int_
                    && type.returnType != BasicType.void_))
            return Validity.invalid;
        MainStart main = {
            returnsVoid: type.returnType == BasicType.void_,
            function_: new StartFunction(_runner, type.code),
        };
        _module.start.main = main;
        return Validity.valid;
    }

    // The name that the module declares, or the one of its file.
    private string moduleName() const {
        import std.path: baseName, stripExtension;

        string name;
        foreach (index; 0 .. _root.nodes.length) {
            if (_root.nodes[index].kind != Node.Kind.name)
                break;
            name ~= (name.length ? "." : "") ~ nameAt(index);
        }
        return name.length
            ? name : _root.source.fileName.baseName.stripExtension;
    }
}
