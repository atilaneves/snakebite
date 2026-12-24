module snakebite.frontends.fused.compile;


private:


import snakebite.backends.bytecode.program: Program;
import snakebite.backends.bytecode.runner: Runner;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.parser: Validity;
import snakebite.frontends.syntax.representation: Representation;
import snakebite.native.address: Address;
import snakebite.native.value: TypeFacts;


// Compiles the program whose one source file is `fileName` into `program`,
// which `runner` runs. `objectFileName` is the file of the module `object`.
// The result says whether the program is valid; `program` is complete only
// when it is.
package(snakebite) Validity compile(
    in string fileName, in string objectFileName,
    ref Program program, ref Runner runner,
) {
    return Compilation(fileName, objectFileName, &program, &runner)
        .compileProgram;
}


// One compile. It is the host of the rules.
private struct Compilation {
    import snakebite.backends.bytecode.program: Module;
    import snakebite.frontends.rules.functions: FunctionType;
    import snakebite.frontends.syntax.numbertable: NumberTable;

    private Program* _program;
    private Runner* _runner;
    private Module* _module;
    private Identifiers* _identifiers;
    // The module of the program, and the module `object`, which each module
    // imports.
    private Representation* _root;
    private Representation* _object;
    // The functions that something demanded, and the index of each by the
    // node of its declaration.
    private FunctionType*[] _functions;
    private NumberTable _functionAt;

    private this(
        in string fileName, in string objectFileName, Program* program,
        Runner* runner,
    ) {
        // An estimate for a small program, with the names of `object` that
        // are not in a block.
        enum numExpectedIdentifiers = 1024;

        _program = program;
        _runner = runner;
        _module = program.newModule;
        _identifiers = new Identifiers(numExpectedIdentifiers);
        _root = new Representation(sourceOf(fileName));
        _object = new Representation(sourceOf(objectFileName));
    }

    private Validity compileProgram() {
        import snakebite.frontends.syntax.parser: parseModule, skim;
        import snakebite.frontends.syntax.representation: Block;

        if (parseModule(_root, _identifiers) == Validity.invalid
                || skim(_object, _identifiers) == Validity.invalid)
            return Validity.invalid;
        // A program has the functions that nothing calls too, and D checks
        // each of them. The loop adds no block.
        foreach (index; 0 .. _root.blocks.length)
            if (_root.blocks[index].kind == Block.Kind.functionBody
                    && compileBody(index) == Validity.invalid)
                return Validity.invalid;
        return addStartData;
    }

    private Validity compileBody(in uint block) {
        import snakebite.backends.bytecode.writer: CodeWriter;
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
        const declaration = _root.members.find(name);
        if (declaration != NumberTable.none)
            return functionAt(declaration);
        if (_object.hasName(_root.names[name]))
            _root.notImplemented(node, "a name of the module `object`");
        return null;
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

        const declaration =
            _root.members.find(_root.nameOf(Identifiers.WellKnown.main));
        if (declaration == NumberTable.none)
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
        import snakebite.frontends.syntax.representation: Node;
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


package(snakebite) imported!"snakebite.frontends.syntax.source".Source sourceOf(
    in string fileName,
) {
    import snakebite.frontends.syntax.source: notImplemented, Source;
    import std.stdio: File;

    auto file = File(fileName, "rb");
    // An index of the representation has 32 bits.
    if (file.size >= uint.max)
        notImplemented("a source file of 4 GiB", fileName);
    auto text = new char[cast(size_t) file.size + 1];
    const read = file.rawRead(text[0 .. $ - 1]);
    text[read.length .. $] = Source.end;
    return Source(fileName, text);
}
