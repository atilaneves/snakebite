module snakebite.backends.bytecode.program;


private:

import snakebite.backends.bytecode.jitsetting: JitSetting;
import snakebite.backends.bytecode.relocation: plain, setBy;
import snakebite.backends.bytecode.vm: bindHostCode,
    bindInstructionReferences, Function, prepareForExecution;
import snakebite.ffi.callplanstore: CallPlanStore;
import snakebite.host.threads: heapNew;
import snakebite.image.dependency: DependencyImage;
import snakebite.image.rootexports: RootBinding;
import snakebite.memory.arrays: GrowingArray;
import snakebite.memory.program: loadedProgramGrows, ProgramMemory;
import snakebite.native.signature: Shape, Signature, SignatureTable;
import snakebite.native.staticstore: StaticBlocks, StaticStore;
import snakebite.native.value: TypeFacts;
import snakebite.stack.tls: TlsSlots;
import snakebite.start.data: ModuleStart, StartData;


// What one process holds of a compiled program while it runs: the compiled
// functions, the signatures, the static storage, the call plans and the start
// data.
// It holds no frontend type. A slot that is not filled yet (a call site, or a
// start handle, of a function that is not compiled) holds a delegate that the
// compiler gave; the delegate fills the slot at its first use and is then
// dropped. A filled start handle holds the compiled function and the address
// of the `Runner` that runs it, and no other part of the compiler.
// A struct that its owner holds by value: its address, and the addresses of
// what it owns, do not change.
public struct Program {
    @disable this(this);

    // `image` is the dependency image that symbols resolve in, or null. The
    // owner must outlive this, and must construct it in place: the tables of
    // thread-local variables keep the address of the resolver of `plans`.
    // With `recordsAddresses`, each word of the program that holds an
    // address has a record, so that a file can hold the program.
    public this(const(DependencyImage)* image, bool recordsAddresses = false) {
        plans = CallPlanStore(image);
        const planStore = &plans;
        store = StaticStore(() => heapNew!TlsSlots(planStore), recordsAddresses);
    }

    // The program gets its dependency image after the compile (`useImage`).
    public void expectImage() @safe @nogc nothrow pure {
        plans.expectImage;
    }

    // Gives a compiled program that expects one its dependency image `image`,
    // or null for none, before the program runs. The owner must outlive this.
    public void useImage(const(DependencyImage)* image) {
        import snakebite.start.data: dependencyModulesOf;

        plans.useImage(image);
        startData.dependencyModules = dependencyModulesOf(image);
    }

    // A loaded program registers callback signatures before the image
    // resolves its references.
    public const(void)* rootCallback(
        in string name, const(RootBinding)* root,
    ) {
        import snakebite.ffi.names: GuestFunction;
        import snakebite.native.address: DatumRef;
        import std.sumtype: match;

        const defined = plans.names.definitionHere(name);
        if (defined is null)
            return null;
        return defined.definition.match!(
            (in GuestFunction guest) => plans.bindRoot(guest.code, root),
            (in DatumRef datum) => cast(const(void)*) null,
        );
    }

    // The linked symbols of a compiled program, sorted. A module that the
    // program imports counts as one with a record: that the module has none is
    // known only after an analysis of it.
    public imported!"snakebite.image.linkedsymbols".LinkedSymbol[]
    linkedSymbols(alias moduleRecordSymbol)() {
        import snakebite.image.linkedsymbols: LinkedSymbol;
        import std.algorithm.iteration: map, uniq;
        import std.algorithm.searching: canFind;
        import std.algorithm.sorting: sort;
        import std.array: array;

        // `auto`: the sort changes it.
        auto symbols = plans.names.linkedSymbols;
        const roots = startData.modules.map!(root => root.name).array;
        if (!startData.betterC)
            foreach (root; startData.modules)
                foreach (name; root.importNames)
                    if (!roots.canFind(name))
                        symbols ~= LinkedSymbol(moduleRecordSymbol(name));
        return symbols.sort.uniq.array;
    }

    // The memory of a program that a load made; a compile to RAM takes
    // none.
    @setBy("loadProgram")
    public ProgramMemory memory;

    public bool recordsAddresses() const @safe pure nothrow @nogc {
        return store.recordsAddresses;
    }

    // The signature of a function whose parameters have the shapes `shapes`
    // and that is not variadic.
    package(snakebite) const(Signature)* signatureOf(in Shape[] shapes) {
        return signatures.intern(shapes, Signature.Variadic.none);
    }

    // The interned parameter signatures of the layouts. A `Signature*` of
    // one `Program` meets only others of the same one.
    @setBy("SignatureTable.intern")
    public SignatureTable signatures;

    // The storage of the static data and constants. What fills it is
    // elsewhere: it holds no frontend type.
    @setBy("Program.this")
    public StaticStore store;

    // The call plans, the resolver of their symbols and the callback bridge.
    @setBy("wire")
    public CallPlanStore plans;

    // The start data of the program. The owner builds it at its first use
    // and the owner decides when. It needs the frontend to build, which this
    // does not.
    @plain public StartData startData;

    // Each is a heap block that never moves: the compiler and the compiled
    // code point to a `Module`. One append per module.
    @plain package Module*[] _modules;

    // An empty module for the compiler to fill. A loaded program does not
    // grow.
    public Module* newModule() @safe nothrow pure {
        if (memory.isTaken)
            loadedProgramGrows;
        auto module_ = new Module;
        _modules ~= module_;
        return module_;
    }

    // `count` empty modules, in `memory`, after the modules that the program
    // has, for a load of a file to fill. The list of the modules is a GC
    // array: a load of a file does not know how many modules the files after
    // it have.
    public void newModules(in size_t count) {
        foreach (_; 0 .. count) {
            // `auto`, not `const`: the load writes the fields of the module
            // after this function returns.
            auto module_ = memory.data.make!Module;
            module_.blocks.takeFrom(&memory);
            _modules ~= module_;
        }
    }

    public size_t functionCount() const @safe pure nothrow @nogc {
        size_t total;
        foreach (module_; _modules)
            total += module_.functions.length;
        return total;
    }

    // Each function of the program, in the order of the modules. `visit` can
    // add modules and functions; the walk reaches them too.
    public void eachFunction(scope void delegate(Function*) visit) {
        for (size_t m = 0; m < _modules.length; ++m)
            for (size_t f = 0; f < _modules[m].functions.length; ++f)
                visit(_modules[m].functions[f]);
    }

    // Makes a function in the form that the compiler builds and a file holds
    // ready to run on the runner that has `jit` and `jitInstance`: a compile
    // to RAM and a load both end with this, and a save does not call it.
    // Each word that refers to a symbol by its name (`snakebite.ffi.names`)
    // gets the address that `plans` finds for the name, and each call to a
    // name is connected to the definition of the name (`CallSite.connect`).
    // Returns null, or the reason why the function is not valid.
    public static string complete(JitInstance)(
        Function* function_, ref CallPlanStore plans, in JitSetting jit,
        JitInstance jitInstance,
    ) {
        import snakebite.backends.bytecode.vm: wordAt;

        // Each record that a compile or a load leaves is of a name.
        foreach (reloc; function_.relocs) {
            auto word = wordAt(*function_, reloc.place);
            if (word is null)
                return "a relocation has no place";
            plans.putWord(word, reloc.target);
        }
        function_.relocs = null;
        foreach (ref site; function_.callSites)
            site.connect(plans);
        plans.bindNewPlans;
        function_.fixWindowFacts;
        if (const reason = bindInstructionReferences(*function_))
            return reason;
        bindHostCode(*function_);
        prepareForExecution(function_, jit, jitInstance,
            function_.mangledName);
        return null;
    }
}


// The compiled code and the static data that one D module defines. The
// program owns it and the address does not change.
public struct Module {
    @disable this(this);

    // The `ModuleStart` of the D module: its phases and unit tests, its
    // `main`, and its imports by name. The start data points here. It is
    // filled when the start data is built.
    @plain public ModuleStart start;

    // The static data that the D module defines: its variables and their
    // initial bytes. The addresses in instructions point into the blocks.
    @setBy("Module.newModule")
    public StaticBlocks blocks;

    // Storage for a constant of a type with `facts`.
    package(snakebite) auto reserveConstant(in TypeFacts facts) {
        return blocks.reserve(facts);
    }

    // Storage for a variable of a type with `facts`, or for what the program
    // finds one with. Its bytes are zero.
    package(snakebite) auto reserveData(in TypeFacts facts) {
        return blocks.reserve(facts);
    }

    // A function never moves: a call site embeds the address of its callee
    // before the callee is filled. One append per function.
    @plain private GrowingArray!(Function*) _functions;

    package inout(Function*)[] functions() inout @safe @nogc nothrow pure {
        return _functions.items;
    }

    // An empty function for the compiler to fill. A compile that fails
    // takes it out again with `discardFunction`. A loaded program does not
    // grow: the GC does not scan `_functions` of a loaded module.
    public Function* newFunction() @safe nothrow pure {
        // `auto`: the compiler fills it.
        auto function_ = new Function;
        addFunction(function_);
        return function_;
    }

    // Adds the empty function `function_`, whose memory the caller gives.
    package(snakebite) void addFunction(Function* function_)
        @safe nothrow pure
    {
        if (blocks.isLoaded)
            loadedProgramGrows;
        _functions.append(function_);
    }

    // `count` empty functions, in `memory`, for a load to fill.
    public void newFunctions(ref ProgramMemory memory, in size_t count) {
        auto functions = memory.data.array!Function(count);
        // `auto`: the module gets it.
        auto pointers = memory.data.array!(Function*)(count);
        foreach (index, ref pointer; pointers)
            pointer = &functions[index];
        _functions = GrowingArray!(Function*)(pointers);
    }

    // Takes out the function that `newFunction` returned, for a compile that
    // failed. Functions that were made after it stay.
    public void discardFunction(Function* function_) @safe nothrow pure {
        if (blocks.isLoaded)
            loadedProgramGrows;
        foreach_reverse (i, kept; functions)
            if (kept is function_) {
                _functions.removeAt(i);
                return;
            }
    }
}
