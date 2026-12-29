module snakebite.frontends.fused.compile;


private:


import snakebite.backends.bytecode.program: Program;
import snakebite.backends.bytecode.runner: Runner;
import snakebite.frontends.fused.modules: Modules, RootFile;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.parser: Validity;
import snakebite.frontends.syntax.versions: Previews;
import snakebite.language.call.druntimehook: DruntimeHook;
import snakebite.native.address: Address;
import snakebite.native.staticstore: Placed;
import snakebite.native.value: TypeFacts;


// What a compile gets.
package(snakebite) struct Input {
    package(snakebite) RootFile[] roots;
    // Where the files of the modules that the program imports are.
    package(snakebite) const(string)[] importPaths;
    // The identifiers of `version` and `debug` that the compile defines.
    package(snakebite) const(string)[] versionIdentifiers;
    package(snakebite) const(string)[] debugIdentifiers;
    // The identifiers of `version` that a module of the program does not have,
    // and a module that it imports has.
    package(snakebite) const(string)[] libraryVersionIdentifiers;
    // Whether a `debug` with no identifier is true.
    package(snakebite) bool isDebug;
    package(snakebite) Previews previews;
    // Called with the name of the file of each imported module before the
    // compile reads the file, or with null when no file has the module.
    package(snakebite) void delegate(string) onImportedFile;
    // Called for a `pragma(msg)`, to print what dmd prints for the program.
    package(snakebite) void delegate() onMessage;
}


// Compiles the program of `input` into `program`, which `runner` runs. The
// result says whether the program is valid; `program` is complete only when it
// is.
package(snakebite) Validity compile(
    Input input,
    ref Program program,
    ref Runner runner,
) {
    import snakebite.frontends.syntax.versions: Versions;

    // An estimate for a program that imports a module of traits.
    enum numExpectedIdentifiers = 4096;

    // `auto`: the modules add to them.
    auto identifiers = new Identifiers(numExpectedIdentifiers);
    // `auto`: it gets the identifiers.
    auto versions = new Versions.Common(isDebug: input.isDebug);
    foreach (spelling; input.versionIdentifiers)
        versions.identifiers[Versions.Kind.version_]
            .add(identifiers.numberOf(spelling));
    foreach (spelling; input.debugIdentifiers)
        versions.identifiers[Versions.Kind.debug_]
            .add(identifiers.numberOf(spelling));
    foreach (spelling; input.libraryVersionIdentifiers)
        versions.ofLibraries.add(identifiers.numberOf(spelling));
    // `auto`: the compile changes the modules.
    auto modules = new Modules(
        identifiers,
        input.importPaths,
        versions,
        input.onImportedFile,
        input.onMessage,
    );
    if (modules.parseProgram(input.roots) == Validity.invalid)
        return Validity.invalid;
    return Compilation(modules, &program, &runner)
        .compileProgram(input.previews);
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
    import snakebite.frontends.rules.variables: DeclaredVariable;
    import snakebite.frontends.syntax.column: Column;
    import snakebite.frontends.fused.startorder: OwnFunctions;
    import snakebite.frontends.rules.meanings: FunctionIndex;
    import snakebite.frontends.rules.typetable: Type;
    import snakebite.frontends.syntax.numbers:
        ModuleIndex, NodeIndex, TextIndex;
    import snakebite.memory.arrays: Arrays;
    import snakebite.native.signature: Shape;
    import snakebite.stack.hostcall: HostCallLayout;
    import snakebite.start.data: isPhase, ModuleStart, StartRole;

    private static struct StartCall {
        private ModuleIndex _module;
        // The place of the function in the source file.
        private uint _position;
        private bool _isInStruct;
        private StartRole _role;
        private Function* _code;
    }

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
    // The memory of the functions themselves.
    private Arrays!Function _functions;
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
    // As `_texts`, for the ones that code has as pointers.
    private Column!(Address, TextIndex) _pointedTexts;
    private uint _numPointedTexts;
    // Whether the code has one of them at more than one place.
    private bool _isTextRepeated;

    // The start data of each root module.
    private ModuleStart[] _starts;
    // The functions that the start of the program calls, in the order of the
    // rules.
    private Column!StartCall _startCalls;

    // The guards of each function that has one. Few functions do.
    private const(Guard)[][const(Function)*] _guards;
    // The copies of the functions that ran while the program compiled, or
    // null.
    private Column!(GuardedFunction*, FunctionIndex) _guardedFunctions;
    private GuardedHost _host;

    private this(
        Modules* modules,
        Program* program,
        Runner* runner,
    ) {
        _starts = new ModuleStart[modules.roots.length];
        _program = program;
        _runner = runner;
        _module = program.newModule;
        _plans = PlanCache(&program.plans);
        _modules = modules;
    }

    package(snakebite.frontends) ref inout(Modules) modules() inout {
        return *_modules;
    }

    private Validity compileProgram(in Previews previews) {
        import snakebite.frontends.rules.checks: checkModules;

        // `auto`: the rules change it.
        auto elaboration = Elaboration!Compilation(&this);
        elaboration.previews = previews;
        if (checkModules(elaboration, modules.roots) == Validity.invalid)
            return Validity.invalid;
        if (canForgetText)
            elaboration.stopAtComparison(
                "a comparison of addresses in a program with so many strings",
            );
        return addStartData(elaboration);
    }

    // Whether equal texts that code has as pointers can have two addresses. dmd
    // remembers the last 16 of them (`el_convstring` in `elem.d`), in the order
    // in which it makes the code of the functions.
    private bool canForgetText() const @safe @nogc nothrow pure {
        enum numRemembered = 16;

        return _isTextRepeated && _numPointedTexts > numRemembered;
    }

    // What the rules ask: see `Elaboration`.

    // Sets `writer`, which is where the caller keeps it: a writer is large, and
    // each function needs one.
    package(snakebite.frontends) void lendWriter(ref CodeWriter writer) {
        writer = _writers.length == 0
            ? CodeWriter(_program)
            : _writers.takeLast;
    }

    package(snakebite.frontends) Function* newFunction() {
        // `auto`: the compile fills it.
        auto function_ = &_functions.take(numItems: 1)[0];
        _module.addFunction(function_);
        return function_;
    }

    package(snakebite.frontends) Arg[] arguments(in size_t numArguments) {
        return _arguments.take(numArguments);
    }

    package(snakebite.frontends) auto throwableInfo() {
        return _plans.throwableInfo;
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

    package(snakebite.frontends) auto planOf(NativeSignature signature) {
        return _plans.store.plan(signature);
    }

    package(snakebite.frontends) Address addressOfSymbol(
        in char[] symbol,
        in char[] declaredBy,
    ) {
        import snakebite.native.address: Target;

        // `auto`: the store changes the name.
        auto name = _plans.store.names
            .named(symbol.idup, startOfSymbol, declaredBy.idup);
        return Address(Target.Kind.hostSymbol, name);
    }

    // Of a name in its symbol: each one is of the start.
    private enum startOfSymbol = 0;

    package(snakebite.frontends) Address addressOfGuest(
        in Function* code,
        NativeSignature signature,
    ) {
        import snakebite.native.address: Target;

        // The program can store the pointer in data that native code reads, so
        // its value is the entry that native code calls, as for the dmd
        // frontend (`StaticWorld.callableAddress`).
        // `auto`: the store changes the bridge.
        auto callbacks = _plans.store.callbacks;
        callbacks.register(code, signature);
        return Address(Target.Kind.callbackEntry, callbacks.entryOf(code));
    }

    // The parameters of `function_` as a call finds them. That of an object is
    // no part of it.
    package(snakebite.frontends) auto signatureOf(
        ref Elaboration!Compilation elaboration,
        in Scope scope_,
        in ref DeclaredFunction function_,
    ) {
        import snakebite.frontends.rules.nativecalls: shapeOf;

        _shapes.truncate(0);
        const parameters = elaboration.parametersOf(function_);
        foreach (parameter; parameters[function_.hasObject .. $])
            _shapes.put(shapeOf(elaboration, scope_, parameter));
        return _program.signatureOf(_shapes.items);
    }

    // Gives `function_` the code of `writer`.
    package(snakebite.frontends) void complete(
        ref Elaboration!Compilation elaboration,
        ref DeclaredFunction function_,
        ref CodeWriter writer,
    ) {
        const guards =
            completeInto(elaboration, function_, writer, function_.code);
        if (guards.length != 0)
            _guards[function_.code] = guards;
        putBack(writer);
    }

    // Gives `code` the code of `writer`, which is that of `function_`. Returns
    // its guards. The other use of it is rare, and must not make this one a
    // call.
    pragma(inline, true)
    private const(Guard)[] completeInto(
        ref Elaboration!Compilation elaboration,
        in ref DeclaredFunction function_,
        ref CodeWriter writer,
        Function* code,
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
        foreach (i, parameter; parameters[function_.hasObject .. $])
            layout.parameters[i] = HostCallLayout.Argument.of(
                parameter.offset,
                factsOf(elaboration, scope_, parameter),
            );
        const type = function_.returnType;
        const returnFacts = function_.returnsPlace
            ? TypeFacts.pointer
            : (type.isAny(BasicType.void_)
                ? factsOfBasic(BasicType.void_)
                : factsOf(elaboration, scope_, type));
        return writer.completeInto(
            CodeWriter.Kind.function_,
            code,
            returnFacts,
            signatureOf(elaboration, scope_, function_),
            layout,
            *_runner,
            _functionArrays,
        );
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
        import snakebite.frontends.rules.closures: openCodeOf;

        while (_guardedFunctions.length <= index.value)
            _guardedFunctions.put(null);
        // `auto`: the run changes it.
        auto known = _guardedFunctions[index];
        if (known !is null)
            return known;
        const function_ = elaboration.functionAt(index);
        // Not `auto`: another function can have the code.
        const(Function)* code = function_.code;
        // Not `const`: as above.
        const(Guard)[] guards = _guards.get(function_.code, null);
        if (auto open = openCodeOf(elaboration, index)) {
            // `auto`: it gets the code.
            auto early = new Function;
            auto writer = open.copy;
            guards = completeInto(elaboration, function_, writer, early);
            code = early;
        }
        const facts = factsForRun(
            elaboration,
            index,
            guards,
            function_.returnsPlace ? Type.init : function_.returnType,
        );
        // `auto`: as above.
        auto made = GuardedFunction.copyOf(code, facts, &_host);
        _guardedFunctions[index] = made;
        return made;
    }

    // What a run needs to know of the function `index`, which has the guards
    // `guards` and gives a value of `type`.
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
        import snakebite.frontends.rules.layouts: canHoldAddress, factsOf;

        enum kind = CodeWriter.Kind.expression;

        Function code;
        const guards = writer.completeInto(
            kind,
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
            GuardedFunction.Facts(
                guards: guards,
                key: FunctionIndex.init.value,
                givesPointers: canHoldAddress(elaboration, type),
                kind: kind,
            ),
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
        in ref DeclaredFunction function_,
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

    // Storage of the program for a variable with the layout `facts`. Its bytes
    // are zero.
    package(snakebite.frontends) auto staticData(in TypeFacts facts) {
        return _module.reserveData(facts);
    }

    // Makes type information: the `Data` of
    // `snakebite.language.statics.typedata`.
    package(snakebite.frontends) auto typeData() {
        import snakebite.frontends.fused.typedata: TypeData;

        return TypeData(_program, _module);
    }

    // The address of the type information that `typeData` made at `start`.
    // `symbol` is its name when another object can also have it, and else null.
    package(snakebite.frontends) Address addressOfTypeInfo(
        in char[] symbol,
        in void* start,
    ) {
        import snakebite.native.address: Target;

        if (symbol is null)
            return Address(Target.Kind.staticData, start);
        // Each name is of the start of its symbol.
        enum distance = 0;
        // No declaration states the type information.
        const declaredBy = string.init;
        // `auto`: the store changes the name.
        auto name = _plans.store.names
            .namedWithOwn(symbol.idup, distance, declaredBy, start);
        return Address(Target.Kind.hostSymbol, name);
    }

    // What an instruction finds the storage of `variable` with: its address,
    // or that of a `TlsDescriptor` for a thread-local one. `own` is the storage
    // that the program has for it, or none when only another object has it.
    package(snakebite.frontends) Address addressOfStorage(
        ref Elaboration!Compilation elaboration,
        in DeclaredVariable variable,
        in Placed own,
    ) {
        import snakebite.frontends.rules.layouts: factsOf;
        import snakebite.frontends.rules.mangling: symbolOf;
        import snakebite.native.address: Target;
        import snakebite.stack.tls: TlsDescriptor;

        const symbol =
            variable.hasSymbol ? symbolOf(elaboration, variable).idup : null;
        const declaredBy = variable.hasSymbol
            ? modules.spellingOf(variable.name).idup
            : null;
        if (variable.isThreadLocal) {
            if (symbol.length && own.ptr is null)
                _plans.store.names.referToThreadLocal(symbol);
            const facts = factsOf(
                elaboration,
                elaboration.scopeOf(variable),
                variable.type,
            );
            // `auto`: it gets the descriptor.
            auto placed = _module.reserveData(
                TypeFacts(TlsDescriptor.sizeof, TlsDescriptor.alignof),
            );
            // The reserved bytes are untyped; this is their one view as the
            // descriptor.
            *cast(TlsDescriptor*) placed.ptr = TlsDescriptor(
                own.ptr,
                facts.size,
                facts.alignment,
                symbol,
                declaredBy,
            );
            return Address(Target.Kind.staticData, placed.ptr, placed.where);
        }
        if (!variable.hasSymbol)
            return Address(Target.Kind.staticData, own.ptr, own.where);
        // `auto`: a new name goes into them.
        auto names = &_plans.store.names;
        // `auto`: the store changes the name.
        auto name = own.ptr is null
            ? names.named(symbol, startOfSymbol, declaredBy)
            : names.namedWithOwn(symbol, startOfSymbol, declaredBy, own.ptr);
        return Address(Target.Kind.hostSymbol, name);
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
        return modules.programFileName(module_);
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

    // As `textAddress`, for a text that code has as a pointer.
    package(snakebite.frontends) Address pointedTextAddress(
        in TextIndex index,
        in char[] text,
    ) {
        const isKnown = index.value < _pointedTexts.length
            && _pointedTexts[index] != Address.init;
        if (isKnown)
            _isTextRepeated = true;
        else
            ++_numPointedTexts;
        return keptText(_pointedTexts, index, text);
    }

    // The address of the copy of `text` that `addresses` has, or gets, at
    // `index`.
    private Address keptText(Index)(
        ref Column!(Address, Index) addresses,
        in Index index,
        in char[] text,
    ) {
        while (addresses.length <= index.value)
            addresses.put(Address.init);
        if (addresses[index] == Address.init)
            addresses[index] = newText(text);
        return addresses[index];
    }

    // The address of a new copy of `text`.
    package(snakebite.frontends) Address newText(in char[] text) {
        import snakebite.native.address: Target;
        import std.string: representation;

        // Native code has a zero after each literal, as wide as the widest
        // character.
        // `auto`: it gets the bytes of the text, and then the zeros.
        auto copy = _program.store.newString(text.length + dchar.sizeof);
        copy[0 .. text.length] = text.representation;
        return Address(Target.Kind.adoptedString, copy.ptr);
    }

    // Adds the function with the code `code`, which is at the byte `position` of
    // the source file, and maybe in a struct, to those that the start of the
    // program calls.
    package(snakebite.frontends) void addStart(
        in ModuleIndex module_,
        in StartRole role,
        Function* code,
        in uint position,
        in bool isInStruct,
    ) {
        _startCalls.put(
            StartCall(module_, position, isInStruct, role, code),
        );
    }

    // Puts the functions that the start of the program calls into the start
    // data: those of a module in the order of the text.
    private void addStartCalls() {
        import snakebite.backends.bytecode.runner: StartFunction;
        import std.algorithm.sorting: sort;

        // The rules read a struct before the functions of the module.
        _startCalls.items.sort!((a, b) => a._module == b._module
            ? modules.syntaxOf(a._module)
                .source
                .isBefore(a._position, b._position)
            : a._module.value < b._module.value);
        foreach (call; _startCalls.items)
            _starts[call._module.value]
                .add(call._role, new StartFunction(_runner, call._code));
    }

    // Where the constructors and the destructors of each root module are.
    private OwnFunctions[] ownFunctions() const {
        import std.algorithm.comparison: min;

        // `auto`: it gets the places.
        auto result = new OwnFunctions[_starts.length];
        foreach (call; _startCalls.items) {
            if (!call._role.isPhase)
                continue;
            // `auto`: it gets the place.
            auto own = &result[call._module.value];
            if (call._isInStruct)
                own.areInStruct = true;
            else
                own.first = min(own.first, placeInFile(call));
        }
        return result;
    }

    // The byte of the file that has the function, or the mixin around it.
    private uint placeInFile(in StartCall call) const {
        return modules.syntaxOf(call._module)
            .source
            .placeInFile(call._position);
    }

    // The start data of the program, whose functions are compiled.
    private Validity addStartData(ref Elaboration!Compilation elaboration) {
        import snakebite.frontends.fused.startorder: setOrder;

        addStartCalls;
        setOrder(elaboration, *_modules, _starts, ownFunctions);
        // Whether an earlier module has a `main`.
        bool hasMain;
        foreach (root; modules.roots) {
            // `auto`: the start of the program gets it.
            auto start = &_starts[root.value];
            start.name = moduleName(root);
            if (addMain(elaboration, root, *start) == Validity.invalid)
                return Validity.invalid;
            // D permits one in a program.
            if (hasMain && !start.main.isNull)
                return Validity.invalid;
            hasMain = hasMain || !start.main.isNull;
            _program.startData.modules ~= start;
        }
        return Validity.valid;
    }

    // Gives `start` the `main` of the module `root`, if it has one.
    private Validity addMain(
        ref Elaboration!Compilation elaboration,
        in ModuleIndex root,
        ref ModuleStart start,
    ) {
        import snakebite.backends.bytecode.runner: StartFunction;
        import snakebite.frontends.rules.checks: isMainParameter, mainOf;
        import snakebite.frontends.rules.mangling: hasPlainSymbol;
        import snakebite.frontends.syntax.representation: BasicType;
        import snakebite.start.data: MainStart;

        const index = mainOf(elaboration, root);
        if (index.isNone)
            return Validity.valid;
        // `auto`: the start of the program refers to its code.
        auto function_ = &elaboration.functionAt(index);
        const type = function_.returnType;
        const isVoid = type.isAny(BasicType.void_);
        const linkage =
            elaboration.templateOf(function_.instance).attributes.linkage;
        const isC = hasPlainSymbol(linkage);
        if (isC && function_.numParameters != 0)
            modules.syntaxOf(root).notImplementedAt(
                /*position*/ 0,
                "a `main` of C with parameters",
            );
        foreach (parameter; elaboration.parametersOf(*function_))
            if (!isMainParameter(elaboration, parameter))
                modules.syntaxOf(root).notImplementedAt(
                    /*position*/ 0,
                    "this parameter of `main`",
                );
        if (function_.numParameters > 1
                || (!isVoid && !type.isAny(BasicType.int_)))
            return Validity.invalid;
        // dmd accepts it, and the status of the program is a part of the
        // address.
        if (function_.returnsPlace)
            modules.syntaxOf(root)
                .notImplementedAt(/*position*/ 0, "a `main` that returns `ref`");
        if (function_.isCompiled)
            modules.syntaxOf(root)
                .notImplementedAt(/*position*/ 0, "a `main` with no body");
        start.main = MainStart(
            cLinkage: isC,
            returnsVoid: isVoid,
            parameterCount: function_.numParameters,
            function_: new StartFunction(_runner, function_.code),
        );
        return Validity.valid;
    }

    // The name of the module as D writes it.
    package(snakebite.frontends) string moduleName(in ModuleIndex module_) {
        import std.array: join;
        import std.algorithm.iteration: map;

        return modules.nameOf(module_)
            .map!(part => modules.spellingOf(part).idup)
            .join(".");
    }
}
