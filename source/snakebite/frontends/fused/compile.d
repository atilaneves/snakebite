module snakebite.frontends.fused.compile;


private:


import snakebite.backends.bytecode.program: Program;
import snakebite.backends.bytecode.runner: Runner;
import snakebite.frontends.fused.modules: Modules;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.parser: Validity;
import snakebite.language.call.druntimehook: DruntimeHook;
import snakebite.native.address: Address;
import snakebite.native.value: TypeFacts;


// Compiles the program whose one source file is `path` into `program`, which
// `runner` runs. `fileName` is the name of that file as the program sees it.
// The files of the modules that it imports are in `importPaths`, and
// `versionIdentifiers` are the ones that the compile defines. It calls
// `onImportedFile` with the name of the file of each imported module before it
// reads the file, or with null when no file has the module. It calls
// `onMessage` when it finds a `pragma(msg)`, to print what dmd prints for
// the program. The result says whether the program is valid; `program` is
// complete only when it is.
package(snakebite) Validity compile(
    in string path,
    in string fileName,
    in string[] importPaths,
    in string[] versionIdentifiers,
    void delegate(string) onImportedFile,
    void delegate() onMessage,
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
        onImportedFile,
        onMessage,
    );
    return Compilation(modules, fileName, &program, &runner)
        .compileProgram;
}


// One compile. It is the `Lookup` of the rules: see `Elaboration`. What it does
// not have itself, the modules answer.
private struct Compilation {
    import snakebite.backends.bytecode.program: Module;
    import snakebite.ffi.callplan: NativeSignature;
    import snakebite.ffi.plan: PlanCache;
    import snakebite.backends.bytecode.guarded:
        Guard, GuardedFunction, GuardedHost, Run;
    import snakebite.backends.bytecode.vm: Arg, Function;
    import snakebite.backends.bytecode.writer: CodeWriter, FunctionArrays;
    import snakebite.frontends.rules.elaboration: Elaboration, Scope;
    import snakebite.frontends.rules.functions: DeclaredFunction;
    import snakebite.frontends.syntax.column: Column;
    import snakebite.frontends.rules.meanings: FunctionIndex;
    import snakebite.frontends.rules.typetable: Type;
    import snakebite.frontends.syntax.numbers:
        ModuleIndex, NodeIndex, TextIndex;
    import snakebite.memory.arrays: Arrays;
    import snakebite.native.signature: Shape;
    import snakebite.stack.hostcall: HostCallLayout;

    private Program* _program;
    private Runner* _runner;
    private Module* _module;
    // The plans of the calls of druntime.
    private PlanCache _plans;
    private Modules* _modules;
    alias modules this;

    // Storage for the arrays that the functions and their calls have.
    private Arrays!Arg _arguments;
    private Arrays!(HostCallLayout.Argument) _hostArguments;
    private Arrays!char _functionNames;
    private FunctionArrays _functionArrays;
    // Writers that no function uses now. One function can start another one
    // before it ends, so there can be more than one.
    private Column!CodeWriter _writers;
    // The shapes of the parameters of one function.
    private Column!Shape _shapes;
    // The names of the source files that a check can print, or null.
    private Column!(Address, ModuleIndex) _fileNames;
    // The texts of the string literals that the functions use, or null.
    private Column!(Address, TextIndex) _texts;

    // The guards of each function that has one. Few functions do.
    private const(Guard)[][const(Function)*] _guards;
    // The copies of the functions that ran while the program compiled, or
    // null.
    private Column!(GuardedFunction*, FunctionIndex) _guardedFunctions;
    private GuardedHost _host;

    // The name of the source file of the program as the program sees it.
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
        _plans = PlanCache(&program.plans);
        _modules = modules;
    }

    package(snakebite.frontends) ref inout(Modules) modules() inout {
        return *_modules;
    }

    private Validity compileProgram() {
        import snakebite.frontends.rules.checks: checkModule;

        if (modules.parseProgram == Validity.invalid)
            return Validity.invalid;
        // `auto`: the rules change it.
        auto elaboration = Elaboration!Compilation(&this);
        return checkModule(elaboration, Modules.root) == Validity.invalid
            ? Validity.invalid
            : addStartData(elaboration);
    }

    // What the rules ask: see `Elaboration`.

    package(snakebite.frontends) CodeWriter newWriter() {
        return _writers.length == 0
            ? CodeWriter(_program)
            : _writers.takeLast;
    }

    package(snakebite.frontends) Function* newFunction() {
        return _module.newFunction;
    }

    package(snakebite.frontends) Arg[] arguments(in size_t numArguments) {
        return _arguments.take(numArguments);
    }

    package(snakebite.frontends) auto planOf(
        in DruntimeHook hook,
    ) {
        static import snakebite.language.call.druntimehook;

        return snakebite.language.call.druntimehook.planOf(_plans, hook);
    }

    // How to call the compiled function with the linker symbol `symbol`.
    package(snakebite.frontends) auto planOf(
        NativeSignature signature,
        in char[] symbol,
        in char[] declaredBy,
    ) {
        return _plans.store.planOfSymbol(signature, symbol, declaredBy);
    }

    // How to call a function with the signature `signature` that is known only
    // when the program runs.
    package(snakebite.frontends) auto planOf(NativeSignature signature) {
        return _plans.store.plan(signature);
    }

    package(snakebite.frontends) Address addressOfSymbol(in char[] symbol) {
        import snakebite.native.address: Target;

        // `auto`: the plans find the address in it.
        auto name = _program.plans.names.named(symbol);
        const word = _program.plans
            .wordOf(Target(Target.Kind.hostSymbol, cast(size_t) name));
        return Address(Target.Kind.hostSymbol, word);
    }

    package(snakebite.frontends) const(void)* entryOf(
        in DeclaredFunction function_,
        NativeSignature signature,
    ) {
        // `auto`: it gets the function.
        auto callbacks = _program.plans.callbacks;
        callbacks.register(function_.code, signature);
        return callbacks.entryOf(function_.code);
    }

    package(snakebite.frontends) string newText(in char[] text) {
        import std.exception: assumeUnique;
        import std.string: representation;

        // `auto`: it gets the bytes, with a zero after them.
        auto copy = cast(char[]) _program.store.newString(text.length + 1);
        copy[0 .. text.length] = text;
        return copy[0 .. text.length].assumeUnique;
    }

    // The parameters of `function_` as a call finds them. That of an object is
    // no part of it.
    package(snakebite.frontends) auto signatureOf(
        ref Elaboration!Compilation elaboration,
        in DeclaredFunction function_,
    ) {
        import snakebite.frontends.rules.layouts: factsOf;

        _shapes.truncate(0);
        const scope_ = elaboration.scopeOf(function_.instance);
        const parameters = elaboration.parametersOf(function_);
        foreach (parameter; parameters[function_.hasObject .. $]) {
            const facts = factsOf(elaboration, scope_, parameter);
            _shapes.put(shapeOf(elaboration, parameter, facts));
        }
        return _program.signatureOf(_shapes.items);
    }

    // Gives `function_` the code of `writer`.
    package(snakebite.frontends) void complete(
        ref Elaboration!Compilation elaboration,
        ref DeclaredFunction function_,
        ref CodeWriter writer,
    ) {
        import snakebite.frontends.rules.layouts: factsOf;
        import snakebite.frontends.rules.types: factsOfBasic = factsOf;
        import snakebite.frontends.syntax.representation: BasicType;

        HostCallLayout layout;
        layout.name = nameOf(elaboration, function_);
        const scope_ = elaboration.scopeOf(function_.instance);
        const parameters = elaboration.parametersOf(function_);
        if (function_.hasObject) {
            layout.hasHiddenThis = true;
            layout.hiddenThis = HostCallLayout.Argument.of(
                parameters[0].offset,
                TypeFacts.pointer,
            );
        }
        layout.parameters = _hostArguments
            .take(function_.numParameters - function_.hasObject);
        _shapes.truncate(0);
        foreach (i, parameter; parameters[function_.hasObject .. $]) {
            const facts = factsOf(elaboration, scope_, parameter);
            layout.parameters[i] =
                HostCallLayout.Argument.of(parameter.offset, facts);
            _shapes.put(shapeOf(elaboration, parameter, facts));
        }
        const type = function_.returnType;
        const returnFacts = function_.returnsPlace
            ? TypeFacts.pointer
            : (type.isAny(BasicType.void_)
                ? factsOfBasic(BasicType.void_)
                : factsOf(elaboration, scope_, type));
        const guards = writer.completeInto(
            function_.code,
            returnFacts,
            _program.signatureOf(_shapes.items),
            layout,
            *_runner,
            _functionArrays,
        );
        if (guards.length != 0)
            _guards[function_.code] = guards;
        putBack(writer);
    }

    private static Shape shapeOf(
        ref Elaboration!Compilation elaboration,
        in DeclaredFunction.Parameter parameter,
        in TypeFacts facts,
    ) {
        import snakebite.frontends.rules.typetable: TypeTable;

        if (parameter.hasAddress)
            return Shape.of(facts, Shape.Class.integer);
        final switch (elaboration.kindOf(parameter.type))
                with (TypeTable.Kind) {
            case basic, pointer, class_, interface_, associativeArray:
                return Shape.of(facts, Shape.Class.integer);
            case dynamicArray, staticArray, enum_, struct_, union_,
                    functionLiteral, placeholder:
                return Shape.of(facts, Shape.Class.other);
        }
    }

    package(snakebite.frontends) void putBack(ref CodeWriter writer) {
        writer.clear;
        _writers.put(writer);
    }

    // Functions that run while the program compiles.

    package(snakebite.frontends) GuardedFunction* guardedCopyOf(
        ref Elaboration!Compilation elaboration,
        in FunctionIndex index,
    ) {
        while (_guardedFunctions.length <= index.value)
            _guardedFunctions.put(null);
        // `auto`: the run changes it.
        auto known = _guardedFunctions[index];
        if (known !is null)
            return known;
        const function_ = elaboration.functionAt(index);
        const facts = factsForRun(
            elaboration,
            index,
            _guards.get(function_.code, null),
            function_.returnsPlace ? Type.init : function_.returnType,
        );
        // `auto`: as above.
        auto made = GuardedFunction.copyOf(function_.code, facts, &_host);
        _guardedFunctions[index] = made;
        return made;
    }

    // What a run needs to know of the function `index`, or of an expression for
    // none, that has the guards `guards` and gives a value of `type`.
    private GuardedFunction.Facts factsForRun(
        ref Elaboration!Compilation elaboration,
        in FunctionIndex index,
        const(Guard)[] guards,
        in Type type,
    ) {
        import snakebite.frontends.rules.layouts: canHoldAddress, factsOf;
        import snakebite.frontends.rules.typetable: TypeTable;
        import std.algorithm.iteration: map;
        import std.array: array;

        if (index.isNone)
            return GuardedFunction.Facts(
                guards: guards,
                key: index.value,
                givesPointers: canHoldAddress(elaboration, type),
                isExpression: true,
            );
        // `auto`: a range of them has no other name.
        auto parameters =
            elaboration.parametersOf(elaboration.functionAt(index));
        const scope_ =
            elaboration.scopeOf(elaboration.functionAt(index).instance);
        uint sizeOfArray(Parameter)(in Parameter parameter) {
            const isArray = !parameter.isRef
                && elaboration.kindOf(parameter.type)
                    == TypeTable.Kind.staticArray;
            return isArray
                ? cast(uint) factsOf(elaboration, scope_, parameter.type).size
                : 0;
        }
        return GuardedFunction.Facts(
            guards,
            index.value,
            canHoldAddress(elaboration, type),
            parameters.map!(parameter => parameter.isRef).array,
            parameters.map!(parameter => sizeOfArray(parameter)).array,
        );
    }

    package(snakebite.frontends) Run newRun(
        ref Elaboration!Compilation elaboration,
    ) {
        if (_host.functionFor is null)
            _host = hostOf(elaboration);
        return Run(&_host, *_runner);
    }

    // Executes the code of `writer`, which is that of an expression with a
    // value of `type`, in `run`. The value goes to `result`. False when D
    // refuses it.
    package(snakebite.frontends) bool execute(
        ref Elaboration!Compilation elaboration,
        ref Run run,
        ref CodeWriter writer,
        in Type type,
        scope void[] result,
    ) {
        import snakebite.frontends.rules.layouts: factsOf;

        Function code;
        const guards = writer.completeInto(
            &code,
            factsOf(elaboration, elaboration.running.scope_, type),
            _program.signatureOf(/*parameters*/ null),
            HostCallLayout.init,
            *_runner,
            _functionArrays,
        );
        // `auto`: the run changes it.
        auto guarded = GuardedFunction(
            code,
            factsForRun(elaboration, FunctionIndex.init, guards, type),
            &_host,
        );
        return run.execute(guarded, result);
    }

    // What a run asks this compile for.
    private GuardedHost hostOf(ref Elaboration!Compilation elaboration)
        return
    {
        import snakebite.frontends.rules.evaluation:
            areIdentical, eachPointer, guardedFunction, stopAt, stopIn,
            StoppedOperation;

        // `auto`: the rules change it.
        auto rules = &elaboration;
        Scope scopeOf(in uint key) {
            const index = FunctionIndex(key);
            return index.isNone
                ? rules.running.scope_
                : rules.scopeOf(rules.functionAt(index).instance);
        }
        GuardedHost host;
        host.functionFor = (in uint callee) =>
            guardedFunction(*rules, FunctionIndex(callee));
        host.stopAt = (in uint key, in uint node, in ubyte operation) {
            scopeOf(key).stopAt(
                NodeIndex(node),
                cast(StoppedOperation) operation,
            );
        };
        host.stop = (in uint key, in string construct) =>
            stopIn(*rules, FunctionIndex(key), construct);
        host.eachPointer = (
            in uint key,
            ref const Run run,
            const(ubyte)* value,
            scope GuardedHost.PointerVisitor visit,
        ) {
            const index = FunctionIndex(key);
            const type = index.isNone
                ? rules.running.type
                : rules.functionAt(index).returnType;
            eachPointer(
                *rules,
                run,
                scopeOf(key),
                type,
                value,
                /*isElement*/ false,
                visit,
            );
        };
        host.areIdentical = (
            in uint key,
            in uint type,
            const(ubyte)* left,
            const(ubyte)* right,
        ) => areIdentical(
            *rules,
            scopeOf(key),
            type,
            left,
            right,
        );
        return host;
    }

    // The name of the function. It is a copy: the storage of the identifiers
    // can change, and the program keeps the name.
    private string nameOf(
        ref Elaboration!Compilation elaboration,
        in DeclaredFunction function_,
    ) {
        import std.exception: assumeUnique;

        const instance = elaboration.instance(function_.instance);
        const syntax = modules.syntaxOf(instance.module_);
        const name = syntax.template_(instance.template_).name;
        const spelling = name.isNone
            ? "function literal"
            : modules.spellingOf(syntax.identifierOf(name));
        return _functionNames.keep(spelling).assumeUnique;
    }

    // The address of a constant with the layout `facts`, whose bytes `write`
    // sets. They are zero before.
    package(snakebite.frontends) Address constant(Write)(
        in TypeFacts facts,
        scope Write write,
    ) {
        import snakebite.native.address: Target;

        // `auto`: it gets its bytes.
        auto placed = _module.reserveConstant(facts);
        write(cast(ubyte[]) placed.bytes);
        return Address(Target.Kind.constantPool, placed.ptr, placed.where);
    }

    // The name of the source file of `module_` with the byte `position` as the
    // program sees it.
    package(snakebite.frontends) string fileNameOf(
        in ModuleIndex module_,
        in uint position,
    ) {
        return modules.syntaxOf(module_)
            .source
            .fileNameAt(position, fileNameOf(module_));
    }

    private string fileNameOf(in ModuleIndex module_) {
        return module_ == Modules.root
            ? _fileName
            : modules.syntaxOf(module_).fileName;
    }

    // The address of the name of the source file, as a C string.
    package(snakebite.frontends) Address fileNameAddress(
        in ModuleIndex module_,
    ) {
        return keptText(_fileNames, module_, fileNameOf(module_));
    }

    // The address of a copy of `text`, which the rules have at `index`.
    package(snakebite.frontends) Address textAddress(
        in TextIndex index,
        in char[] text,
    ) {
        return keptText(_texts, index, text);
    }

    // The address of the copy of `text` that `addresses` has, or gets, at
    // `index`.
    private Address keptText(Index)(
        ref Column!(Address, Index) addresses,
        in Index index,
        in char[] text,
    ) {
        import snakebite.native.address: Target;
        import std.string: representation;

        while (addresses.length <= index.value)
            addresses.put(Address.init);
        if (addresses[index] == Address.init) {
            // Native code has a zero after each literal, as wide as the widest
            // character.
            // `auto`: it gets the bytes of the text, and then the zeros.
            auto copy = _program.store.newString(text.length + dchar.sizeof);
            copy[0 .. text.length] = text.representation;
            addresses[index] = Address(Target.Kind.adoptedString, copy.ptr);
        }
        return addresses[index];
    }

    // The start data of the program, whose functions are compiled.
    private Validity addStartData(ref Elaboration!Compilation elaboration) {
        import snakebite.backends.bytecode.runner: StartFunction;
        import snakebite.frontends.rules.checks: mainOf;
        import snakebite.frontends.rules.mangling: hasPlainSymbol;
        import snakebite.frontends.syntax.representation: BasicType;
        import snakebite.start.data: MainStart;

        _module.start.name = moduleName;
        // It has nothing that must run before or after another module.
        _module.start.standalone = true;
        _program.startData.modules ~= &_module.start;

        const index = mainOf(elaboration, Modules.root);
        if (index.isNone)
            modules.syntaxOf(Modules.root)
                .notImplementedAt(/*position*/ 0, "a program with no `main`");
        // `auto`: the start of the program refers to its code.
        auto function_ = &elaboration.functionAt(index);
        const type = function_.returnType;
        const isVoid = type.isAny(BasicType.void_);
        if (function_.numParameters != 0)
            modules.syntaxOf(Modules.root)
                .notImplementedAt(/*position*/ 0, "`main` with parameters");
        if (function_.returnsPlace
                || (!isVoid && !type.isAny(BasicType.int_)))
            return Validity.invalid;
        if (function_.isCompiled)
            modules.syntaxOf(Modules.root)
                .notImplementedAt(/*position*/ 0, "a `main` with no body");
        const linkage =
            elaboration.templateOf(function_.instance).attributes.linkage;
        _module.start.main = MainStart(
            cLinkage: hasPlainSymbol(linkage),
            returnsVoid: isVoid,
            function_: new StartFunction(_runner, function_.code),
        );
        return Validity.valid;
    }

    private string moduleName() {
        import std.array: join;
        import std.algorithm.iteration: map;

        return modules.nameOf(Modules.root)
            .map!(part => modules.spellingOf(part).idup)
            .join(".");
    }
}
