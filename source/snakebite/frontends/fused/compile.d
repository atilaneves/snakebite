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
    in string fileName,
    in string objectFileName,
    ref Program program,
    ref Runner runner,
) {
    return Compilation(fileName, objectFileName, &program, &runner)
        .compileProgram;
}


// One compile. It is the `Lookup` of the rules: see `Reading`.
private struct Compilation {
    import snakebite.backends.bytecode.program: Module;
    import snakebite.backends.bytecode.vm: Arg;
    import snakebite.frontends.rules.functions: FunctionType;
    import snakebite.frontends.rules.reading: Reading;
    import snakebite.frontends.syntax.column: Arrays, Column;
    import snakebite.frontends.syntax.numbers:
        BlockIndex, NameIndex, NodeIndex, Number;
    import snakebite.frontends.syntax.numbertable: NumberTable;
    import snakebite.frontends.syntax.parser: Parser;
    import snakebite.native.signature: Shape;
    import snakebite.stack.hostcall: HostCallLayout;

    private Program* _program;
    private Runner* _runner;
    private Module* _module;
    private Identifiers* _identifiers;
    // The module of the program, and the module `object`, which each module
    // imports.
    private Representation* _root;
    private Representation* _object;
    private Parser _parser;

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

    private this(
        in string fileName,
        in string objectFileName,
        Program* program,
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
        _parser = Parser(_root, _identifiers);
    }

    private Validity compileProgram() {
        import snakebite.frontends.syntax.parser: skim;
        import snakebite.frontends.syntax.representation: Block;

        if (_parser.parseModule == Validity.invalid)
            return Validity.invalid;
        skim(_object, _identifiers);
        // Each function has a block, so the column does not grow, and a
        // pointer to an item of it stays valid.
        const numBlocks = _root.blocks.length;
        _functions = typeof(_functions)(numBlocks);

        // `auto`: it reads each body.
        auto reading = Reading!Compilation(&this, _root);
        // A program has the functions that nothing calls too, and D checks
        // each of them. The loop adds no block.
        foreach (i; 0 .. numBlocks) {
            const block = BlockIndex(i);
            if (_root.blocks[block].kind == Block.Kind.functionBody
                    && compileBody(reading, block) == Validity.invalid)
                return Validity.invalid;
        }
        return addStartData;
    }

    private Validity compileBody(
        ref Reading!Compilation reading,
        in BlockIndex block,
    ) {
        import snakebite.backends.bytecode.writer: CodeWriter;
        import snakebite.frontends.rules.functions: readBody;
        import snakebite.frontends.rules.types: factsOf;

        // `auto`: the code goes to its function.
        auto type = functionAt(_root.blocks[block].declaration);
        if (type is null || _parser.parseBody(block) == Validity.invalid)
            return Validity.invalid;
        const body_ = _root.blocks[block].firstNode;
        if (readBody(reading, CodeWriter(_program), type, body_)
                == Validity.invalid)
            return Validity.invalid;

        reading.completeInto(
            type.code,
            type.returnType.factsOf,
            signatureOf(*type),
            hostCallOf(*type, _root.blocks[block].declaration),
            *_runner,
        );
        return Validity.valid;
    }

    private const(imported!"snakebite.native.signature".Signature)*
    signatureOf(in FunctionType type) {
        import snakebite.frontends.rules.types: factsOf;
        import snakebite.native.signature: Signature;

        _shapes.truncate(0);
        foreach (parameter; type.parameters)
            // Each basic type that the frontend has goes in an integer
            // register.
            _shapes.put(Shape.of(parameter.type.factsOf, Shape.Class.integer));
        return _program.signatures
            .intern(_shapes.items, Signature.Variadic.none);
    }

    // What the host needs to call the function of `type`, which is declared at
    // `declaration`.
    private HostCallLayout hostCallOf(
        in FunctionType type,
        in NodeIndex declaration,
    ) {
        import snakebite.frontends.rules.types: factsOf;
        import snakebite.frontends.syntax.representation: Node;
        import std.algorithm.iteration: filter;

        HostCallLayout layout;
        layout.name = nameAt(_root.children(declaration)
            .filter!(child => _root.node(child).kind == Node.Kind.name)
            .front);
        layout.parameters = _hostArguments.take(type.parameters.length);
        foreach (i, parameter; type.parameters)
            layout.parameters[i] = HostCallLayout.Argument.of(
                parameter.offset,
                parameter.type.factsOf,
            );
        return layout;
    }

    // The type of the function that is declared at `declaration`, or null
    // when its declaration is not valid.
    private FunctionType* functionAt(in NodeIndex declaration) {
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

    // What the rules ask: see `Reading`.

    package(snakebite.frontends) const(FunctionType)* functionOf(
        in NameIndex name,
        in NodeIndex node,
    ) {
        const declaration = _root.declarationOf(name);
        if (!declaration.isNone)
            return functionAt(declaration);
        const identifier = _root.identifierOf(name);
        if (_object.hasName(identifier))
            _root.notImplemented(node, "a name of the module `object`");
        if (_identifiers.isReserved(identifier))
            _root.notImplemented(node, "a name that the compiler can declare");
        return null;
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
        auto placed = _module.blocks.reserve(facts);
        // The low bytes of the value come first in memory.
        const(void)[] bytes = (&value)[0 .. 1];
        placed.bytes[] = bytes[0 .. facts.size];
        return Address(Target.Kind.constantPool, placed.ptr, placed.where);
    }

    // The text of the name at `node`. It is a copy: the storage of the
    // identifiers can change, and the program keeps the name.
    private string nameAt(in NodeIndex node) const {
        const name = _root.node(node).name;
        return _identifiers.spellingOf(_root.identifierOf(name)).idup;
    }

    // The start data of the program, whose functions are compiled.
    private Validity addStartData() {
        import snakebite.backends.bytecode.runner: StartFunction;
        import snakebite.frontends.syntax.representation: BasicType;
        import snakebite.start.data: MainStart;

        _module.start.name = moduleName;
        // It has nothing that must run before or after another module.
        _module.start.standalone = true;
        _program.startData.modules ~= &_module.start;

        const declaration = _root.declarationOf(
            _root.nameOf(Identifiers.WellKnown.main),
        );
        if (declaration.isNone)
            _root.notImplementedAt(/*position*/ 0, "a program with no `main`");
        // `auto`: the start of the program refers to its code.
        auto type = functionAt(declaration);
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
        import std.array: join;
        import std.algorithm.iteration: map;
        import std.path: baseName, stripExtension;

        const declared = _root.moduleName.map!(node => nameAt(node)).join(".");
        return declared.length
            ? declared
            : _root.source.fileName.baseName.stripExtension;
    }
}


private imported!"snakebite.frontends.syntax.source".Source sourceOf(
    in string fileName,
) {
    import snakebite.frontends.syntax.source: notImplemented, Source;
    import std.stdio: File;

    // `auto`: a read changes it.
    auto file = File(fileName, "rb");
    // An index of the representation has 32 bits.
    if (file.size >= uint.max)
        notImplemented("a source file of 4 GiB", fileName);
    // `auto`: it gets the bytes of the file.
    auto text = new char[cast(size_t) file.size + 1];
    const read = file.rawRead(text[0 .. $ - 1]);
    text[read.length .. $] = Source.end;
    return Source(fileName, text);
}
