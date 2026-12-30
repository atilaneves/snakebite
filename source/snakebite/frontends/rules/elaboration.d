module snakebite.frontends.rules.elaboration;


private:


// A function here with `pragma(inline, true)` and no other reason is a short
// read: see `CONTEXT.md`.


import snakebite.backends.bytecode.vm: Function;
import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.ffi.callplan: NativeSignature;
import snakebite.frontends.rules.aggregates: Aggregate, Field;
import snakebite.frontends.rules.analysisorder: AnalysisPlace;
import snakebite.frontends.rules.arrayliterals: HeldNumber;
import snakebite.frontends.rules.classes: ClassRecord;
import snakebite.frontends.rules.closures:
    OpenFunction, OuterContext, OuterUse, SiblingCall;
import snakebite.frontends.rules.enums: EnumMember;
import snakebite.frontends.rules.importedmodules:
    ImportedModules, OnlyPublic;
import snakebite.frontends.rules.jumps: Goto, Label, Target;
import snakebite.frontends.rules.lifetimes: Live;
import snakebite.frontends.rules.knownattributes: KnownAttributes;
import snakebite.frontends.rules.manglednames: MangledName;
import snakebite.frontends.rules.functions: DeclaredFunction;
import snakebite.frontends.rules.reading: OpenCall;
import snakebite.frontends.rules.instances:
    Instance, Instances, RequestIndex;
import snakebite.frontends.rules.meanings:
    DefaultIndex, FieldIndex, FunctionIndex, InstanceIndex, LocalIndex,
    Meaning, Meanings, Symbol, TypedValue, VariableIndex;
import snakebite.frontends.rules.mixins: MixedTexts;
import snakebite.frontends.rules.namelists:
    DeclaredNodes, MixedNames, NotedUses;
import snakebite.frontends.rules.nesting: Nesting, Origin;
import snakebite.frontends.rules.ranges: Range;
import snakebite.frontends.rules.modulepaths: ModulePath;
import snakebite.frontends.rules.switches: Case, CaseJump, Switch;
import snakebite.frontends.rules.symbols: OutsideSymbol;
import snakebite.frontends.rules.typetable: DeclaredIndex, Type, TypeTable;
import snakebite.frontends.rules.unwinding: Unwinding;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.rules.variables: DeclaredVariable;
import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbers:
    ConditionIndex, DeclarationIndex, IdentifierNumber, ImportIndex,
    MemberSlot, ModuleIndex, NameIndex, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    Condition, FunctionAttributes, Representation, SlotUse, Template;
import snakebite.frontends.syntax.versions: Previews;
import snakebite.language.call.druntimehook: DruntimeHook, ObjectMember;
import snakebite.native.address: Address;
import std.bitmanip: bitfields;
import std.typecons: Nullable;
import snakebite.frontends.syntax.restored: Restored;


// What is missing for a use of a meaning that is not known yet because it needs
// itself.
package enum orderOfAnalysis =
    "a compile-time test that depends on the order of analysis";


// Whether D reads both operands of `&&` and `||`. In the condition of a `static
// if`, for example, it does not read the right one when the left one decides.
package enum Reads : bool {
    all,
    whatDecides,
}


// The current read for an early selective import.
package enum SelectionRead : ubyte {
    ordinary,
    looking,
    pending,
}


// Where the source of a node is, for the rules: the names in it mean what
// they mean in this module and this instance.
package(snakebite.frontends) struct Scope {
    package const(Representation)* syntax;
    // The rules read the source through the scope.
    alias syntax this;
    // None at the level of the module.
    package InstanceIndex instance;
    // Each rule takes a scope by value. With these things in one number it has
    // 16 bytes, so it is in registers and not a copy in memory.
    mixin(bitfields!(
        uint, "_module", 28,
        bool, "_readsWhatDecides", 1,
        // What follows is for the count of the instances: see `Origin`.
        // Whether the source is in the body of a function.
        bool, "isInCode", 1,
        // Whether the source is in a test, but not in a `typeof` in that test.
        bool, "isInTest", 1,
        // Whether dmd does not see that the instance asks for something.
        bool, "isDetached", 1,
    ));

    // The rules make and read a scope at each step, so there is no call for it.
    pragma(inline, true)
    package this(
        const(Representation)* syntax,
        in ModuleIndex module_,
        in InstanceIndex instance = InstanceIndex.init,
        in Reads reads = Reads.all,
    ) @safe @nogc nothrow pure
    in (!module_.isNone)
    {
        this.syntax = syntax;
        this.instance = instance;
        _module = module_.value;
        _readsWhatDecides = reads == Reads.whatDecides;
    }

    pragma(inline, true)
    package ModuleIndex module_() const @safe @nogc nothrow pure {
        return ModuleIndex(_module);
    }

    pragma(inline, true)
    package Reads reads() const @safe @nogc nothrow pure {
        return _readsWhatDecides ? Reads.whatDecides : Reads.all;
    }

    // The same place, in a part of the source where D reads what `reads` says.
    package Scope reading(in Reads reads) const @safe @nogc nothrow pure {
        // Not `auto`, which is `const` here: it reads another part.
        Scope result = this;
        result._readsWhatDecides = reads == Reads.whatDecides;
        return result;
    }

    // The same place, in the body of the function that the instance is.
    package Scope inCode() const @safe @nogc nothrow pure {
        // Not `auto`, as above.
        Scope result = this;
        result.isInCode = true;
        return result;
    }

    // The same place, in a `static assert` or a constraint.
    package Scope detached() const @safe @nogc nothrow pure {
        // Not `auto`, as above.
        Scope result = this;
        result.isDetached = true;
        return result;
    }

    // The same place, in what an `is()` or a `__traits(compiles)` tests.
    package Scope inTest() const @safe @nogc nothrow pure {
        // Not `auto`, as above.
        Scope result = detached;
        result.isInTest = true;
        return result;
    }

    // The same place, in a `typeof`. dmd reads the instances in it as it does
    // outside a test (`Scope.fullinst`).
    package Scope inTypeof() const @safe @nogc nothrow pure {
        // Not `auto`, as above.
        Scope result = this;
        result.isInTest = false;
        return result;
    }

    // The identifier that the name at `index` is.
    pragma(inline, true)
    package IdentifierNumber identifierAt(in NodeIndex index) const
        @safe @nogc nothrow pure
    {
        return syntax.identifierOf(syntax.node(index).name);
    }
}


// The rules of D for declarations and for what is known at compile time read
// the source when something asks for it. This is the state of that work.
//
// `Lookup` is the type of what the rules ask for the source. It has:
//   `syntaxOf(module_)`: the representation of a module;
//   `importedModule(module_, import_)`: the module that an import names;
//   `hasImported(module_, import_)`: whether there is such a module;
//   `objectModule`: the module that each module imports;
//   `modulesNaming(identifier)`: the modules whose text gives the identifier a
//     meaning at the level of the module: see `Representation.names`;
//   `canBeLoaded(path)`: whether there can be a module with the name `path`,
//     or one in the package `path`;
//   `onMessage`: called for a `pragma(msg)`, prints what dmd prints for the
//   program;
//   `isInPackageOf(user, module_)`: whether `user` is in the package of
//   `module_`, or in one inside that package;
//   `isInPackageOf(user, module_, numNameParts)`: as above, for the package
//   around `module_` that has this number of parts in its name;
//   `isPackage(module_)`: whether the module is the `package.d` of a package;
//   `spellingOf(identifier)`: the text of an identifier;
//   `nameOf(module_)`: the identifiers of the name of a module;
//   `isRoot(module_)`: whether the module is one of the program;
//   `isReserved(identifier)`: whether D keeps it for the compiler;
//   `pathOf(name)`, `pathIn(package_, name)`, `packageOf(path)`,
//   `isIn(path, outer)`: see `ModulePaths`;
//   `pathOf(module_)`: the name of a module as a module path;
//   `pathOf(module_, import_)`: the name of the module that an import names;
//   `loadedModule(path)`: the module with the name `path` that the compile
//     read, or none;
//   `moduleAt(path)`: as `loadedModule`, but reads the module; none when no
//     file has it;
//   `canHaveModule(path)`: whether the compile read the module with the name
//     `path`, or a file has it;
//   `addStart(module_, role, function_, position, isInStruct)`: adds a function
//     that the start of the program calls, which is at a byte of the source
//     file;
//   `demandDeclaration(module_, declaration)`,
//   `demandCondition(module_, condition)`,
//   `demandBody(module_, template_)`: read the text of an item if nothing
//     did before;
//   `chainOverload(module_, template_, next)`: makes `next` the overload after
//     `template_`;
//   `readMixed(module_, mixin_, around, text)`: what the text of the mixin at
//     `mixin_` is; the mixin is in the template `around`;
//   `readBody(module_, template_)`: as `demandBody`, for a module of the
//     program; the result says whether the text is valid.
// It has also what the code of the functions needs:
//   `lendWriter(writer)`: makes `writer` one for the code of one function;
//   `newFunction`: a function with no code yet;
//   `complete(elaboration, function_, writer)`: gives a function its code;
//   `putBack(writer)`: takes back a writer whose code nothing needs;
//   `newRun(elaboration)`: what keeps the storage of one execution of the code
//     of an expression while the program compiles;
//   `execute(elaboration, run, writer, type, result)`: executes that code;
//   `guardedCopyOf(elaboration, function_)`: the copy of a function for such a
//     run;
//   `constant(facts, write)`: the address of a constant, whose bytes `write`
//     sets;
//   `staticData(facts)`: storage for a variable, with its address;
//   `typeData`: what makes type information;
//   `addressOfTypeInfo(symbol, start)`: the address of what it made;
//   `addressOfStorage(variable, own)`: the address of the storage of a
//     variable, for which the program has the storage `own` or none;
//   `arguments(numArguments)`: storage for the arguments of a call;
//   `throwableInfo`: the class information of `Throwable`;
//   `planOf(hook)`: how to call a hook of druntime;
//   `planOf(signature, symbol, declaredBy)`: how to call the compiled function
//     that the linker knows as `symbol`; `declaredBy` is for a message;
//   `fileNameOf(module_, position)`: the name of the source file of a byte as
//     the program sees it;
//   `fileNameAddress(module_)`: the address of the name of a source file;
//   `lineOf(module_, position)`: the line of a byte of a source file.
//
// It is a template because the rules do not know which frontend asks them.
package(snakebite.frontends) struct Elaboration(Lookup) {
    private Lookup* _lookup;
    // The rules make types and values through the elaboration.
    package(snakebite.frontends) Meanings meanings;
    alias meanings this;
    private Instances _instances;
    private MixedTexts _mixedTexts;
    // The names that the mixins declare.
    private MixedNames _mixedNames;
    private DeclaredNodes _declaredNodes;
    private KnownAttributes _knownAttributes;
    // The attributes of the source whose arguments the rules are reading, the
    // innermost last.
    private Column!(KnownAttributes.Key) _openAttributes;
    // Whether a declaration has asked for attributes, which is before dmd
    // demands their values.
    package bool hasEarlyRequest;
    private Column!InstanceIndex _moduleMixins;
    // What the rules that are at work hold, such as the arguments of a
    // request. The innermost is last.
    private Column!Meaning _held;
    private uint _numWalks;
    // What the names of each module mean at its level.
    private Column!(Names*, ModuleIndex) _names;
    private AnalysisPlace _analysisPlace;
    private uint _numOrderedUses;
    private Column!(DeclaredType, DeclaredIndex) _declaredTypes;
    // Of the structs and the unions whose fields something read.
    private Column!(Field, FieldIndex) _fields;
    // Where the type information is of each type that the code refers to.
    package imported!"snakebite.native.address".Address[Type] typeInfos;
    // Those of each enum follow each other.
    private Column!EnumMember _enumMembers;
    // Whether an enum of the program has no members. Nearly no program has
    // one, and to look for it in each type costs 0.5 % of the instructions of
    // a module of functions.
    private bool _hasOpaqueEnum;
    // The functions that something asked for.
    private Column!(DeclaredFunction, FunctionIndex) _functions;
    // See `knownFunctionOf`. The key is the number of the type.
    private FunctionIndex[uint] _functionsOfTypes;
    // An address of a function that the code at `node` of `scope_` takes.
    private static struct TakenAddress {
        private Scope scope_;
        private NodeIndex node;
    }
    // By the type of the function: see `noteInferred`.
    private TakenAddress[uint] _inferred;
    // See `DeclaredFunction.firstParameter`.
    private Column!(DeclaredFunction.Parameter) _parameters;
    private Column!(DeclaredVariable, VariableIndex) _variables;
    // See `checkSymbols`.
    private Column!OutsideSymbol _outsideSymbols;
    // The values of the default arguments of those parameters.
    private Column!(Value, DefaultIndex) _defaults;
    // The functions whose body D checks after what asked for them.
    private Column!FunctionIndex _queue;
    private uint _numDone;
    // See `noteImportedTwice`.
    private Column!Meaning _importedTwice;
    // The parameters and the variables of the functions that the rules are
    // reading, the innermost last.
    package Column!(Local, LocalIndex) locals;
    // The arguments of the calls that the rules are reading, the innermost
    // last.
    package Column!CallArgument callArguments;
    // The numbers of the array literals that the rules are reading, the
    // innermost last.
    package Column!HeldNumber heldNumbers;
    // What each of them means, or `Meaning.unset` when nothing asked yet.
    package Meaning[ObjectMember.max + 1] objectMembers = Meaning.unset;
    // The parameters of the function types that the rules are reading, the
    // innermost last.
    package Column!(TypeTable.ParameterType) typeParameters;
    // What the functions that the rules are reading have to destroy, the
    // innermost last.
    package Column!Live lives;
    // Of the functions that the rules are reading, the innermost last.
    package Column!Target targets;
    package Column!Label labels;
    package Column!Goto gotos;
    package Column!Switch switches;
    package Column!Case cases;
    package Column!CaseJump caseJumps;
    // How the functions that the rules are reading use the ones around them.
    package Column!OuterUse outerUses;
    package Column!SiblingCall siblingCalls;
    package Column!OuterContext outerContexts;
    // Those whose code is not final: see `OpenFunction`.
    package Column!OpenFunction openFunctions;
    // Those that no function uses now.
    private Column!(Unwinding*) _unwindings;
    // The calls of functions that were not read at the call: see `OpenCall`.
    package Column!OpenCall openCalls;
    // The `with` statements that the rules are reading, the innermost last.
    package Column!With withs;

    // The rules read the body of `with_` until the result goes.
    package auto startWith(in With with_) return @safe nothrow pure {
        // `auto`: the result moves out.
        auto truncated = withs.truncatedAtEnd;
        withs.put(with_);
        return truncated;
    }

    package bool isInWith() const @safe @nogc nothrow pure {
        return withs.length != 0;
    }
    // The attributes of the function or the function literal that the rules are
    // reading, or none for an instance that is not in it. An expression that
    // only a test reads has to keep them, but not in a `typeof`.
    package FunctionAttributes promises;
    package bool isInTypeof;
    // Whether the rules read an operand of `typeof` or of a trait: see
    // `stopAtLaterName`.
    package bool isInOperand;
    package SelectionRead selectionRead;
    // The linker symbol that a rule is writing.
    package MangledName!() mangledName;
    // Whether the rules are reading a default argument of a function, or what
    // one asks for.
    package bool isInDefault;
    // How many tests are at work for which an error is an answer.
    package uint numTests;
    // Whether an error in a function that a test asked for is an error of the
    // program, and not only the answer of the test.
    package bool hasErrorOutsideTests;
    // The sequence whose length `$` is, or no meaning.
    package Meaning indexedSequence;
    // The last expression that is not valid because it is a template, a module
    // or a package that stands alone: see `stopAtTemplate`.
    package NodeIndex loneTemplate;
    // How many mixins of templates at the level of a module the rules read now.
    package uint numModuleMixinsInProgress;
    // The blocks of declarations that the rules read now, the innermost last.
    private Column!OpenBlock _openBlocks;
    // How many of them were open when the rules started to read what they read
    // now: see `readLater`.
    private size_t _numBlocksOutside;
    // See `noteUse`.
    private NotedUses _notedUses;
    // What dmd is reading.
    package Nesting nesting;
    // How many functions that are no templates the rules are reading, each of
    // them for the one before it.
    package uint numFunctionsRead;
    // How many mixins of templates the rules are reading, each of them for the
    // one before it.
    package uint numMixinsRead;
    // The most sizes that dmd can be reading for each other in the aggregate
    // whose declaration the rules are reading: see `countSize`.
    package uint numSizes;
    // Whether the rules are reading the values that the declaration of an
    // aggregate gives its fields.
    package bool isReadingInitials;
    package(snakebite.frontends) Previews previews;
    // The address of the stack where the compile started.
    private size_t _stackStart;
    // An expression of `addComparison`.
    private static struct Comparison {
        private Scope scope_;
        private NodeIndex node;
    }
    private Nullable!Comparison _comparison;
    // As `_comparison`, where the types do not permit a text.
    private Nullable!Comparison _otherComparison;
    // Whether a cast can give the address of a text another type.
    package bool hasCastOfText;

    // What the names of one module mean.
    private static struct Names {
        private Column!(Meaning, NameIndex) _meanings;
        // Whether a lookup in the public imports of the module is not done
        // yet.
        private bool _isSearched;
        // For a lookup from the module, and for one from another module, which
        // only the public imports count for.
        private ImportedModules _imported;
        private ImportedModules _publiclyImported;

        private Meaning meaningOf(in NameIndex name) const
            @safe @nogc nothrow pure
        {
            return _meanings.length <= name.value
                ? Meaning.unset
                : _meanings[name];
        }

        private void bind(in NameIndex name, in Meaning meaning)
            @safe nothrow pure
        {
            while (_meanings.length <= name.value)
                _meanings.put(Meaning.unset);
            _meanings[name] = meaning;
        }
    }

    @disable this(this);
    @disable this();

    package(snakebite.frontends) this(Lookup* lookup) {
        // Estimates for a program that imports a module of traits.
        enum numExpectedTypes = 1024;
        enum numExpectedInstances = 4096;
        // Most programs have none.
        enum numExpectedMixins = 16;

        _lookup = lookup;
        _stackStart = stackAddress;
        meanings = Meanings(numExpectedTypes);
        _instances = Instances(numExpectedInstances);
        _mixedTexts = MixedTexts(numExpectedMixins);
        _mixedNames = MixedNames(numExpectedMixins);
        _notedUses = NotedUses(numExpectedMixins);
        _declaredNodes = DeclaredNodes(numExpectedMixins);
        _knownAttributes = KnownAttributes(numExpectedMixins);
    }

    // What the code of the functions needs.

    package void lendWriter(Writer)(ref Writer writer) {
        _lookup.lendWriter(writer);
    }

    package void complete(Writer)(in FunctionIndex index, ref Writer writer) {
        _lookup.complete(this, _functions[index], writer);
    }

    // The state for the exceptions of a function, with nothing in it.
    package Unwinding* newUnwinding() @safe nothrow pure {
        return _unwindings.length == 0
            ? new Unwinding
            : _unwindings.takeLast;
    }

    // Takes back one that nothing needs any more.
    package void putBack(Unwinding* unwinding) @safe nothrow pure {
        unwinding.clear;
        _unwindings.put(unwinding);
    }

    // Takes back a writer whose code nothing needs any more.
    package void putBack(Writer)(ref Writer writer) {
        _lookup.putBack(writer);
    }

    // The expression whose code runs now, while the program compiles.
    package(snakebite.frontends) struct Running {
        package(snakebite.frontends) Scope scope_;
        package(snakebite.frontends) NodeIndex node;
        package(snakebite.frontends) Type type;
    }

    package(snakebite.frontends) Running running;

    // What keeps the storage of one execution of the code of an expression.
    package auto newRun() {
        return _lookup.newRun(this);
    }

    // Executes the code of `writer`, which gives a value of `type`, in `run`.
    // The value goes to `result`. False when D refuses it.
    package bool execute(Run, Writer)(
        ref Run run,
        ref Writer writer,
        in Type type,
        scope void[] result,
    ) {
        return _lookup.execute(this, run, writer, type, result);
    }

    // The copy of the compiled function `index` that such a run calls.
    package auto guardedCopyOf(in FunctionIndex index) {
        return _lookup.guardedCopyOf(this, index);
    }

    package auto arguments(in size_t numArguments) {
        return _lookup.arguments(numArguments);
    }

    // The class information of what each cleanup catches.
    package auto throwableInfo() {
        return _lookup.throwableInfo;
    }

    package auto planOf(in DruntimeHook hook) {
        return _lookup.planOf(hook);
    }

    package auto planOf(
        imported!"snakebite.ffi.callplan".NativeSignature signature,
        in char[] symbol,
        in char[] declaredBy,
    ) {
        return _lookup.planOf(signature, symbol, declaredBy);
    }

    // How to call native code whose address only the program knows.
    package auto planOf(NativeSignature signature) {
        return _lookup.planOf(signature);
    }

    package auto addressOfSymbol(in char[] symbol, in char[] declaredBy) {
        return _lookup.addressOfSymbol(symbol, declaredBy);
    }

    // The address of `code` as the program has it. `signature` is for a call
    // from native code.
    package auto addressOfGuest(
        in Function* code,
        NativeSignature signature,
    ) {
        return _lookup.addressOfGuest(code, signature);
    }

    // The parameters of `function_`, which the code of the function of `scope_`
    // calls, as a call through a pointer compares them.
    package auto signatureOf(in Scope scope_, in DeclaredFunction function_) {
        return _lookup.signatureOf(this, scope_, function_);
    }

    // The address of the class information of the class `type`. A program that
    // has it can call the functions of the class.
    package Address classInfoOf(in Type type) {
        import snakebite.frontends.rules.classdata: classInfoOf;

        return classInfoOf(this, type);
    }

    // Stops at the declaration of the enum or the type with members `type`:
    // this frontend does not have `construct`.
    package noreturn notImplementedAt(in Type type, in string construct) {
        scopeOfDeclared(type)
            .notImplemented(declaredType(type).node, construct);
    }

    // The parameter for `this` of `function_`, which has one: it comes before
    // the ones in the source.
    package auto thisParameterOf(in DeclaredFunction function_)
    in (function_.hasThis)
    {
        return parametersOf(function_)[0];
    }

    // A copy of `text` that the program keeps.
    package Address newText(in char[] text) {
        return _lookup.newText(text);
    }

    package auto fileNameAddress(in Scope scope_, in NodeIndex node) {
        if (!scope_.source.isMixed(scope_.positionOf(node)))
            return _lookup.fileNameAddress(scope_.module_);
        const name = fileNameOf(scope_, node);
        return _lookup.textAddress(ofText(name), name);
    }

    package string fileNameOf(in Scope scope_, in NodeIndex node) {
        return _lookup.fileNameOf(scope_.module_, scope_.positionOf(node));
    }

    package size_t lineOf(in Scope scope_, in NodeIndex node) {
        return _lookup.lineOf(scope_.module_, scope_.positionOf(node));
    }

    // Whether the rules for functions have values of `type`.
    package bool isOfFunctions(in Type type) {
        import snakebite.frontends.rules.layouts: isOfFunctions;

        return isOfFunctions(this, type);
    }

    // The address of the constant `value` in the function of `scope_`.
    // `isExact` says whether each floating point number in it keeps its value.
    package Address constantOf(
        in Scope scope_,
        in Value value,
        out bool isExact,
    ) {
        import snakebite.frontends.rules.images: makeNative;
        import snakebite.frontends.rules.initials: writeImage, writeWord;
        import snakebite.frontends.rules.layouts: factsOf;
        import snakebite.frontends.rules.meanings: TypedValue;

        return _lookup.constant(
            factsOf(this, scope_, value.type),
            (scope ubyte[] bytes) {
                // Most constants are integers, so they get the short way.
                isExact = true;
                if (value.isInteger)
                    return writeWord(value.constant, bytes);
                const constant = TypedValue(value.type, value.constant);
                writeImage(this, scope_, constant, bytes);
                isExact = makeNative(this, scope_, value.type, bytes);
            },
        );
    }

    // The address of a new constant with the layout `facts`, whose bytes
    // `write` gets.
    package Address constantOf(Write)(
        in imported!"snakebite.native.value".TypeFacts facts,
        scope Write write,
    ) {
        return _lookup.constant(facts, write);
    }

    // The address of the text at `text`.
    package auto addressOfText(
        in imported!"snakebite.frontends.syntax.numbers".TextIndex text,
    ) {
        return _lookup.textAddress(text, textAt(text));
    }

    // The address of the text at `text` where code has it as a pointer. dmd
    // keeps those apart from the ones of slices and of static data.
    package auto addressOfPointedText(
        in imported!"snakebite.frontends.syntax.numbers".TextIndex text,
    ) {
        return _lookup.pointedTextAddress(text, textAt(text));
    }

    // The code of the expression at `node` can show how two addresses compare.
    // `isOfText` says whether the types permit that they are of texts.
    package void addComparison(
        in Scope scope_,
        in NodeIndex node,
        in bool isOfText,
    ) @safe @nogc nothrow pure {
        // `auto`: it gets the first one.
        auto comparison = isOfText ? &_comparison : &_otherComparison;
        if (comparison.isNull)
            *comparison = Comparison(scope_, node);
    }

    // Stops at an expression that can show how the addresses of two texts
    // compare, if there is one.
    package(snakebite.frontends) void stopAtComparison(in string construct) {
        const comparison = _comparison.isNull && hasCastOfText
            ? _otherComparison
            : _comparison;
        if (!comparison.isNull)
            comparison.get.scope_.notImplemented(
                comparison.get.node,
                construct,
            );
    }

    // The address of a copy of `text` that no other use of it has.
    package auto addressOfOwnText(
        in imported!"snakebite.frontends.syntax.numbers".TextIndex text,
    ) {
        return _lookup.newText(textAt(text));
    }

    // Variables that are not in the frame of a function: see
    // `DeclaredVariable`.

    package VariableIndex addVariable(DeclaredVariable variable)
        @safe nothrow pure
    {
        return _variables.put(variable);
    }

    package(snakebite.frontends) ref DeclaredVariable variableAt(
        in VariableIndex index,
    ) return @safe @nogc nothrow pure {
        return _variables[index];
    }

    // Notes that the code takes `symbol`, the linker symbol of the declaration
    // at `node`, from another object.
    package void noteOutside(
        in char[] symbol,
        in ModuleIndex module_,
        in NodeIndex node,
    ) {
        _outsideSymbols.put(OutsideSymbol(numberOf(symbol), module_, node));
    }

    package const(OutsideSymbol)[] outsideSymbols() const
        @safe @nogc nothrow pure
    {
        return _outsideSymbols.items;
    }

    package auto variableIndices() const @safe @nogc nothrow pure {
        return _variables.indices;
    }

    package auto staticData(
        in imported!"snakebite.native.value".TypeFacts facts,
    ) {
        return _lookup.staticData(facts);
    }

    package auto typeData() {
        return _lookup.typeData;
    }

    package auto addressOfTypeInfo(in char[] symbol, in void* start) {
        return _lookup.addressOfTypeInfo(symbol, start);
    }

    package string moduleNameOf(in ModuleIndex module_) {
        return _lookup.moduleName(module_);
    }

    // What an instruction finds the storage of the variable at `index` with,
    // for which the program has the storage `own` or none.
    package auto addressOfStorage(
        in VariableIndex index,
        in imported!"snakebite.native.staticstore".Placed own,
    ) {
        return _lookup.addressOfStorage(this, _variables[index], own);
    }

    // Functions: see `DeclaredFunction`.

    package FunctionIndex addFunction(DeclaredFunction function_) {
        function_.code = _lookup.newFunction;
        return _functions.put(function_);
    }

    // Keeps that `type` is the one of a function whose address the code at
    // `node` of `scope_` takes, and that dmd can have found a `scope` for its
    // parameters that the type does not show.
    package void noteInferred(
        in Type type,
        in Scope scope_,
        in NodeIndex node,
    ) @safe nothrow pure {
        _inferred[type.number] = TakenAddress(scope_, node);
    }

    // Stops at such an address when `type` is the one of such a function.
    package void stopAtInferred(in Type type) const {
        if (const taken = type.number in _inferred)
            taken.scope_.notImplemented(
                taken.node,
                "a function with this type for one with a `scope` parameter",
            );
    }

    // The function that `functionOfType` made for the function type `type`, or
    // none.
    package FunctionIndex knownFunctionOf(in Type type) const
        @safe nothrow pure
    {
        const known = type.number in _functionsOfTypes;
        return known is null ? FunctionIndex.init : *known;
    }

    package void setFunctionOf(in Type type, in FunctionIndex index)
        @safe nothrow pure
    {
        _functionsOfTypes[type.number] = index;
    }

    package(snakebite.frontends) ref DeclaredFunction functionAt(
        in FunctionIndex index,
    ) return @safe @nogc nothrow pure {
        return _functions[index];
    }

    package auto functionIndices() const @safe @nogc nothrow pure {
        return _functions.indices;
    }

    // Makes room for the parameters of a function: the rules can make other
    // functions between two of them. Returns the place of the first one.
    package uint addParameters(in uint numParameters) @safe nothrow pure {
        const first = _parameters.next;
        _parameters.extend(numParameters);
        return first;
    }

    // Makes room for `numParameters` parameters of a function that has room for
    // fewer of them. The first `numDone` ones are at `first`, and go to the new
    // place.
    package uint moveParameters(
        in uint first,
        in uint numDone,
        in uint numParameters,
    ) @safe nothrow pure {
        const moved = addParameters(numParameters);
        foreach (i; 0 .. numDone)
            _parameters[moved + i] = _parameters[first + i];
        return moved;
    }

    package void setParameter(
        in uint place,
        in DeclaredFunction.Parameter parameter,
    ) @safe @nogc nothrow pure {
        _parameters[place] = parameter;
    }

    package(snakebite.frontends)
    const(DeclaredFunction.Parameter)[] parametersOf(
        in DeclaredFunction function_,
    ) const return @safe @nogc nothrow pure {
        const first = function_.firstParameter;
        return _parameters.items[first .. first + function_.numParameters];
    }

    // The parameter `this` of `function_`, which has one.
    package DeclaredFunction.Parameter thisParameterOf(
        in DeclaredFunction function_,
    ) const @safe @nogc nothrow pure
    in (function_.hasThis)
    {
        return _parameters.items[function_.firstParameter];
    }

    package DefaultIndex addDefault(in Value value) @safe nothrow pure {
        return _defaults.put(value);
    }

    package Value defaultOf(in DeclaredFunction.Parameter parameter) const
        @safe @nogc nothrow pure
    {
        return _defaults[parameter.defaultValue];
    }

    package void enqueue(in FunctionIndex index) @safe nothrow pure {
        _queue.put(index);
    }

    // The next function of the queue, or none.
    package FunctionIndex dequeue() @safe @nogc nothrow pure {
        return _numDone == _queue.length
            ? FunctionIndex.init
            : _queue[_numDone++];
    }

    // Scopes and the slots of instances.

    pragma(inline, true)
    package(snakebite.frontends) Scope scopeOf(in ModuleIndex module_) {
        return Scope(_lookup.syntaxOf(module_), module_);
    }

    // The rules make a scope for each member that they look up.
    pragma(inline, true)
    // The scope of `instance`, or of `module_` when there is no instance.
    package Scope scopeIn(in ModuleIndex module_, in InstanceIndex instance) {
        return instance.isNone ? scopeOf(module_) : scopeOf(instance);
    }

    // The rules read the arguments of the attribute `key` until the result
    // goes.
    package auto startAttribute(in KnownAttributes.Key key) return
        @safe nothrow pure
    {
        // `auto`: the result moves out.
        auto truncated = _openAttributes.truncatedAtEnd;
        _openAttributes.put(key);
        return truncated;
    }

    package bool isInAttribute() const @safe @nogc nothrow pure {
        return _openAttributes.length != 0;
    }

    package bool isReading(in KnownAttributes.Key attribute) const
        @safe @nogc nothrow pure
    {
        import std.algorithm.searching: canFind;

        return _openAttributes.items.canFind(attribute);
    }

    // What the arguments of the attribute `key` mean, as a sequence, or
    // `Meaning.unset` when nothing asked for them.
    package Meaning knownArguments(in KnownAttributes.Key key) const
        @safe @nogc nothrow pure
    {
        return _knownAttributes.find(key);
    }

    package void addKnownArguments(
        in KnownAttributes.Key key,
        in Meaning arguments,
    ) {
        _knownAttributes.add(key, arguments);
    }

    package(snakebite.frontends) Scope scopeOf(in InstanceIndex index) {
        const module_ = _instances.instance(index).module_;
        return Scope(_lookup.syntaxOf(module_), module_, index);
    }

    // Where the names in the declaration of `variable` mean what they mean.
    package(snakebite.frontends) Scope scopeOf(in DeclaredVariable variable) {
        const syntax = _lookup.syntaxOf(variable.module_);
        return Scope(syntax, variable.module_, variable.instance);
    }

    // The instance stays where it is only until a new one comes.
    package(snakebite.frontends) ref const(Instance) instance(
        in InstanceIndex index,
    ) const return @safe @nogc nothrow pure {
        return _instances.instance(index);
    }

    // The template of the instance `index`.
    // It is two reads, so there is no call for it.
    pragma(inline, true)
    package(snakebite.frontends) ref const(Template) templateOf(
        in InstanceIndex index,
    ) {
        const item = &_instances.instance(index);
        return scopeOf(item.module_).template_(item.template_);
    }

    // The templates that `symbol` stands for.
    package Overloads overloadsOf(in Symbol symbol) {
        return Overloads(
            scopeOf(symbol.module_),
            symbol.template_,
            symbol.isAlone,
        );
    }

    // Whether `symbol` stands for all the templates of its name and there is
    // only one.
    package bool hasOneTemplate(in Symbol symbol) {
        return !symbol.isAlone && scopeOf(symbol.module_)
            .template_(symbol.template_).nextOverload.isNone;
    }

    // The instance that has the slot of `use` in `scope_`.
    package InstanceIndex ownerOf(in Scope scope_, in SlotUse use) const
        @safe @nogc nothrow pure
    {
        return _instances.outerOf(scope_.instance, use.depth);
    }

    package Meaning meaningOfUse(in Scope scope_, in SlotUse use) const
        @safe @nogc nothrow pure
    {
        return _instances.meaningOf(ownerOf(scope_, use), use.slot);
    }

    // What the slot `slot` of the instance of `scope_` means.
    package Meaning meaningIn(in Scope scope_, in MemberSlot slot) const
        @safe @nogc nothrow pure
    {
        return _instances.meaningOf(scope_.instance, slot);
    }

    package void bind(
        in Scope scope_,
        in MemberSlot slot,
        in Meaning meaning,
    ) @safe @nogc nothrow pure {
        _instances.bind(scope_.instance, slot, meaning);
    }

    // Instances and the requests for them: see `Instances`.

    package InstanceIndex addInstance(
        Instance instance,
        in uint numSlots,
        in Origin origin,
    ) @safe nothrow pure {
        return _instances.addInstance(instance, numSlots, origin);
    }

    package Origin originOf(in InstanceIndex instance) const
        @safe @nogc nothrow pure
    {
        return _instances.originOf(instance);
    }

    package void setOrigin(in InstanceIndex instance, in Origin origin)
        @safe @nogc nothrow pure
    {
        _instances.setOrigin(instance, origin);
    }

    package auto addMixin(
        in imported!"snakebite.frontends.rules.instances".Mixin mixin_,
    ) @safe nothrow pure {
        return _instances.addMixin(mixin_);
    }

    // Whether something made an instance for a mixin.
    package bool hasMixins() const @safe @nogc nothrow pure {
        return _instances.hasMixins;
    }

    // What the rules know of `index`, an instance that a mixin made.
    package auto mixinOf(in InstanceIndex index) const
        @safe @nogc nothrow pure
    {
        return _instances.mixinOf(index);
    }

    // The names of the instance of `scope_` that are `identifier`, the last one
    // first.
    package auto namesWith(in Scope scope_, in IdentifierNumber identifier) {
        return _lookup
            .syntaxOf(scope_.module_)
            .namesWith(instance(scope_.instance).template_, identifier);
    }

    // Adds a name that a mixin gives to the instance `outer`, or to the level
    // of `module_` when that is none.
    package void addMixedName(
        in ModuleIndex module_,
        in InstanceIndex outer,
        in IdentifierNumber identifier,
        in MixedNames.Place place,
    ) @safe nothrow pure {
        _mixedNames.add(module_, outer, identifier, place);
    }

    // The mixins that give `identifier` to the instance `outer`, or to the
    // level of `module_` when that is none, the last one first.
    package auto mixinsWith(
        in ModuleIndex module_,
        in InstanceIndex outer,
        in IdentifierNumber identifier,
    ) const return @safe @nogc nothrow pure {
        return _mixedNames.of(module_, outer, identifier);
    }

    // What the text of a mixin at `place` is, or null when nothing read it.
    package auto mixedTextAt(in MixedTexts.Place place) const return
        @safe @nogc nothrow pure
    {
        return _mixedTexts.find(place);
    }

    package void addMixedText(
        in MixedTexts.Place place,
        in imported!"snakebite.frontends.syntax.mixins".MixedText text,
    ) @safe nothrow pure {
        _mixedTexts.add(place, text);
    }

    // Says that the rules came to the declaration at `node`, which has `slot`
    // in the instance of `scope_`. Returns the last one before it with this
    // slot, or none.
    package NodeIndex declareNode(
        in Scope scope_,
        in MemberSlot slot,
        in NodeIndex node,
    ) @safe nothrow pure {
        return _declaredNodes.add(scope_.instance, slot, node);
    }

    // The rules read the declarations in the block of the instance of `scope_`,
    // or the ones of its module, in the order of the text until the result
    // goes: D reads them at the same time.
    package auto openBlock(in Scope scope_) return @safe nothrow pure {
        // `auto`: such a guard cannot be a copy.
        auto open = _openBlocks.truncatedAtEnd;
        _openBlocks.put(OpenBlock(scope_.module_, scope_.instance));
        return open;
    }

    // Until the result goes, the rules read something that D reads after the
    // declarations around it, such as the body of a function. Nothing changes
    // when `isLater` is false.
    package auto readLater(in bool isLater = true)
        return @safe @nogc nothrow pure
    {
        import snakebite.frontends.syntax.restored: setUntilEnd;

        return _numBlocksOutside
            .setUntilEnd(isLater ? _openBlocks.length : _numBlocksOutside);
    }

    // The rules came to the declaration at `node` of the innermost open block.
    package void reach(in NodeIndex node) @safe @nogc nothrow pure {
        _openBlocks.items[$ - 1].reached = node;
    }

    // Whether D reads the block of `instance` at the same time as the rules read
    // something in it. Something that does not say so is not in order.
    package bool readsInOrder(in InstanceIndex instance) const
        @safe @nogc nothrow pure
    {
        return _openBlocks.length > _numBlocksOutside
            && openIndex(instance) >= _numBlocksOutside;
    }

    // As above, for the declarations of the module.
    package bool readsInOrder(in ModuleIndex module_) const
        @safe @nogc nothrow pure
    {
        import std.algorithm.searching: any;

        return _openBlocks.length > _numBlocksOutside
            && _openBlocks.items[_numBlocksOutside .. $]
                .any!(block => block.isOf(module_));
    }

    // Whether the innermost open block is that of `instance`.
    package bool isInnermost(in InstanceIndex instance) const
        @safe @nogc nothrow pure
    {
        return _openBlocks.length != 0
            && _openBlocks.items[$ - 1].instance == instance;
    }

    // Whether the rules read the block of `instance` now.
    package bool isOpen(in InstanceIndex instance) const
        @safe @nogc nothrow pure
    {
        return openIndex(instance) != _openBlocks.length;
    }

    // Whether the rules read the block of the instance of `scope_` now, and the
    // byte `position` is in the declaration that they came to, or after it.
    package bool isReached(in Scope scope_, in uint position) const
        @safe @nogc nothrow pure
    {
        const index = openIndex(scope_.instance);
        return index != _openBlocks.length
            && scope_.positionOf(_openBlocks.items[index].reached) <= position;
    }

    // Whether `node` uses the names visible in its declaration at its place in
    // the text. D keeps that resolution when it reads an attribute again.
    package bool readsAtDeclaration(in Scope scope_, in NodeIndex node) const
        @safe @nogc nothrow pure
    {
        if (node.isNone)
            return false;
        if (isInnermost(scope_.instance)
                && _openBlocks.length > _numBlocksOutside) {
            const reached = _openBlocks.items[$ - 1].reached;
            if (!reached.isNone && reached.value <= node.value
                    && node.value < scope_.after(reached).value)
                return true;
        }
        if (!isInAttribute)
            return false;
        const active = _openAttributes.items[$ - 1];
        const attribute = active.nodeIn(scope_.module_, scope_.instance);
        return !attribute.isNone && attribute.value < node.value
            && node.value < scope_.after(attribute).value
            && knownArguments(active) != Meaning.unset;
    }

    // Whether the rules read the block of the instance of `scope_` now, and the
    // block has a mixin, a `static if` or a `static foreach` after the
    // declaration that they came to.
    package bool hasLaterBlock(in Scope scope_) @safe @nogc nothrow pure {
        const index = openIndex(scope_.instance);
        if (index == _openBlocks.length)
            return false;
        // `auto`: it keeps the answer of the search.
        auto block = &_openBlocks.items[index];
        if (block.lastAdding.isNull)
            block.lastAdding = lastAdding(
                scope_,
                scope_.bodyOf(instance(scope_.instance).template_),
                block.reached,
            );
        const last = block.lastAdding.get;
        return !last.isNone && block.reached.value <= last.value;
    }

    // The place of the open block of `instance`, or the number of the open
    // blocks.
    private size_t openIndex(in InstanceIndex instance) const
        @safe @nogc nothrow pure
    {
        // The names of a module have another record.
        if (!instance.isNone)
            foreach_reverse (index, block; _openBlocks.items)
                if (block.instance == instance)
                    return index;
        return _openBlocks.length;
    }

    // The last node in the block `body_`, from `reached` on, that can declare
    // names when the rules come to it, or none.
    private static NodeIndex lastAdding(
        in Scope scope_,
        in NodeIndex body_,
        in NodeIndex reached,
    ) @safe @nogc nothrow pure {
        import std.algorithm.comparison: max;

        const end = body_.value + cast(uint) scope_.tree(body_).length;
        foreach_reverse (value; max(body_.value, reached.value) .. end)
            if (scope_.node(NodeIndex(value)).addsNames)
                return NodeIndex(value);
        return NodeIndex.init;
    }

    // A use of `identifier` that is not in order went out of the open block of
    // the instance of `scope_`, which has no such name yet.
    package void noteUse(in Scope scope_, in IdentifierNumber identifier)
        @safe nothrow pure
    {
        _notedUses.add(scope_.instance, identifier);
    }

    package bool hasNotedUses() const @safe @nogc nothrow pure {
        return !_notedUses.empty;
    }

    package bool isNoted(
        in InstanceIndex instance,
        in IdentifierNumber identifier,
    ) const @safe @nogc nothrow pure {
        return _notedUses.has(instance, identifier);
    }

    // The mixins of templates at the level of the module.
    package const(InstanceIndex)[] moduleMixins() const
        @safe @nogc nothrow pure
    {
        return _moduleMixins.items;
    }

    // The parts of a module that can declare names and that the rules did not
    // come to: see `Representation.startWaiting`.

    package void startWaiting(
        in ModuleIndex module_,
        in Representation.Waiting part,
    ) {
        _lookup.syntaxOf(module_).startWaiting(part);
    }

    package void endWaiting(
        in ModuleIndex module_,
        in Representation.Waiting part,
    ) {
        _lookup.syntaxOf(module_).endWaiting(part);
    }

    // What the first pass knows of one branch of a conditional declaration.
    package void setState(
        in ModuleIndex module_,
        in ConditionIndex condition,
        in Condition.State state,
    ) {
        _lookup.syntaxOf(module_).setState(condition, state);
    }

    // The first declaration of `name` that the module of `scope_` has, or none.
    package DeclarationIndex firstDeclaration(
        in Scope scope_,
        in NameIndex name,
    ) {
        return activeFrom(scope_, scope_.declarationOf(name));
    }

    // The first declaration that the module has of `index`, which can be none,
    // and the ones of the same name after it, or none.
    package DeclarationIndex activeFrom(
        in Scope scope_,
        DeclarationIndex index,
    ) {
        import snakebite.frontends.rules.names: isActive;

        while (!index.isNone && !isActive(
            this,
            scope_,
            scope_.declaration(index).condition,
        ))
            index = scope_.declaration(index).next;
        return index;
    }

    // Adds `index`, what a mixin of a template or a `static foreach` at the
    // level of its module made.
    package void addModuleMixin(in InstanceIndex index) {
        _moduleMixins.put(index);
    }

    // The name `identifier` in the module, which gets it when it is new.
    package NameIndex nameIn(
        in ModuleIndex module_,
        in IdentifierNumber identifier,
    ) {
        return _lookup.syntaxOf(module_).nameOf(identifier);
    }

    package bool isRequested(in Meaning symbol) @safe nothrow pure {
        return _instances.isRequested(symbol);
    }

    package void extend(in InstanceIndex index, in uint numSlots)
        @safe nothrow pure
    {
        _instances.extend(index, numSlots);
    }

    package void finish(in InstanceIndex index, in Meaning result)
        @safe @nogc nothrow pure
    {
        _instances.finish(index, result);
    }

    // The request for `symbol` with the arguments that are held from `first`
    // on, or none. `hash` is what `addRequest` needs.
    package RequestIndex findRequest(
        in Meaning symbol,
        in uint first,
        out uint hash,
    ) const @safe @nogc nothrow pure {
        const arguments = heldFrom(first);
        hash = Instances.hashOf(symbol, arguments);
        return _instances.find(hash, symbol, arguments);
    }

    package RequestIndex addRequest(
        in uint hash,
        in Meaning symbol,
        in uint first,
        in InstanceIndex instance = InstanceIndex.init,
    ) @safe nothrow pure {
        return _instances
            .addRequest(hash, symbol, heldFrom(first), instance);
    }

    // Two imports of one module give the same name to the template `symbol`.
    // For dmd the name is then a set of overloads, which has a size, and which
    // is not the same as the template.
    package void noteImportedTwice(in Meaning symbol) @safe nothrow pure {
        _importedTwice.put(symbol);
    }

    package bool isImportedTwice(in Meaning meaning) const
        @safe @nogc nothrow pure
    {
        import std.algorithm.searching: canFind;

        return _importedTwice.items.canFind(meaning);
    }

    // Something asks at `node` for a new instance or for the meaning of a
    // declaration, for which the rules can ask for one more. Stops when the
    // stack of the process has no room for that: dmd overflows its own one, but
    // at another depth.
    package void checkStack(in Scope scope_, in NodeIndex node) @safe {
        checkStackAt(scope_, scope_.positionOf(node));
    }

    // As `checkStack`, for a use at the byte `position` of the text.
    package void checkStackAt(in Scope scope_, in uint position) @safe {
        // The stack of a program has 8 MiB, and what comes between two calls
        // of this function needs less than the rest of it.
        enum size_t maxNumBytes = 6 * 1024 * 1024;

        if (_stackStart - stackAddress > maxNumBytes)
            scope_.notImplementedAt(
                position,
                "so many declarations that need each other",
            );
    }

    private static size_t stackAddress() @trusted @nogc nothrow pure {
        const byte local;
        return cast(size_t) &local;
    }

    package void answer(in RequestIndex index, in InstanceIndex instance)
        @safe @nogc nothrow pure
    {
        _instances.answer(index, instance);
    }

    package InstanceIndex instanceOf(in RequestIndex index) const
        @safe @nogc nothrow pure
    {
        return _instances.instanceOf(index);
    }

    package const(Meaning)[] argumentsOf(in RequestIndex index) const return
        @safe @nogc nothrow pure
    {
        return _instances.argumentsOf(index);
    }

    // The arguments in the source that made `instance`.
    package const(Meaning)[] givenTo(in InstanceIndex instance) const return
        @safe @nogc nothrow pure
    {
        return _instances.givenTo(instance);
    }

    // What the rules at work hold.

    package uint numHeld() const @safe @nogc nothrow pure {
        return _held.length;
    }

    package void hold(in Meaning meaning) @safe nothrow pure {
        _held.put(meaning);
    }

    // Makes `meaning` what is held at the place `index`.
    package void replaceHeld(in uint index, in Meaning meaning)
        @safe @nogc nothrow pure
    {
        _held[index] = meaning;
    }

    // Holds each meaning that `meaning` stands for: see `allExpanded`.
    package void holdEach(in Meaning meaning) @safe nothrow pure {
        allExpanded(meaning, (in Meaning item) {
            pragma(inline, true);
            hold(item);
            return true;
        });
    }

    // Whether `accepts` is true for each meaning that `meaning` stands for as
    // an argument: the items of a sequence, or only itself. The first one for
    // which it is false is the last one that it gets.
    pragma(inline, true)
    package bool allExpanded(Accepts)(
        in Meaning meaning,
        scope Accepts accepts,
    ) const {
        if (!meaning.isSequence)
            return accepts(meaning);
        foreach (item; itemsOf(meaning))
            if (!accepts(item))
                return false;
        return true;
    }

    // What a rule holds from now on belongs to the result.
    package Held!Lookup startHolding() return {
        return Held!Lookup(&this, _held.length);
    }

    private void releaseFrom(in uint first) @safe @nogc nothrow pure {
        _held.truncate(first);
    }

    // The number of a new search through the fields of structs.
    package uint newWalk() @safe @nogc nothrow pure {
        return ++_numWalks;
    }

    // They stay where they are only until a rule holds more.
    package const(Meaning)[] heldFrom(in uint first) const return
        @safe @nogc nothrow pure
    {
        return _held.items[first .. $];
    }

    // The functions that the rules are reading.

    // The locals from now on are there until the result goes.
    package Locals!Lookup startLocals() return {
        return Locals!Lookup(&this, locals.length);
    }

    // Most of the time there is no local to drop, so the test is in line and
    // needs no call.
    pragma(inline, true)
    private void dropLocals(in uint first) @safe @nogc nothrow pure {
        if (first != locals.length)
            endLocals(first);
    }

    private void endLocals(in uint first) @safe @nogc nothrow pure {
        foreach (ref local; locals.items[first .. $])
            _instances.bind(local._instance, local._slot, Meaning.ended);
        locals.truncate(first);
    }

    // The fields of the structs and the unions.

    package ref const(Field) field(in FieldIndex index) const return
        @safe @nogc nothrow pure
    {
        return _fields[index];
    }

    // A field can ask for another aggregate's fields while its type is read.
    // Reserve the indices of the enclosing aggregate before that can happen.
    package FieldIndex reserveFields(in uint numFields) @safe nothrow pure {
        const first = _fields.next;
        _fields.addUnset(numFields);
        return first;
    }

    package void setField(in FieldIndex index, in Field field)
        @safe @nogc nothrow pure
    {
        _fields[index] = field;
    }

    package void setFieldInitial(in FieldIndex index, in Meaning initial)
        @safe @nogc nothrow pure
    {
        _fields[index].initial = initial;
    }

    // A nested aggregate can already use the indices after this range.
    package void releaseUnusedFields(
        in FieldIndex first,
        in uint capacity,
        in uint numFields,
    ) @safe @nogc nothrow pure {
        if (first.value + capacity == _fields.length)
            _fields.truncate(first.value + numFields);
    }

    package void setFieldOffset(in FieldIndex index, in ulong offset)
        @safe @nogc nothrow pure
    {
        _fields[index].offset = offset;
    }

    // Adds `members`, a range, to the enum at `index`.
    package void addEnumMembers(Members)(
        in DeclaredIndex index,
        scope Members members,
    ) {
        _declaredTypes[index].firstEnumMember = _enumMembers.next;
        foreach (member; members)
            _enumMembers.put(member);
        _declaredTypes[index].endOfEnumMembers = _enumMembers.next;
        _hasOpaqueEnum |= _declaredTypes[index].firstEnumMember
            == _declaredTypes[index].endOfEnumMembers;
    }

    package bool hasOpaqueEnum() const @safe @nogc nothrow pure {
        return _hasOpaqueEnum;
    }

    package uint numEnumMembersOf(in Type enum_) const
        @safe @nogc nothrow pure
    {
        const declared = &declaredType(enum_);
        return declared.endOfEnumMembers - declared.firstEnumMember;
    }

    // An append can move them.
    package inout(EnumMember)[] enumMembersOf(in Type enum_) inout return
        @safe @nogc nothrow pure
    {
        const declared = &declaredType(enum_);
        return _enumMembers
            .items[declared.firstEnumMember .. declared.endOfEnumMembers];
    }

    // As `startLocals`, for the arguments of a call.
    package auto startCallArguments() return
        @safe @nogc nothrow pure
    {
        return callArguments.truncatedAtEnd;
    }

    // The slot `slot` of the instance `scope_` means `local` for as long as
    // the local is there.
    package void addLocal(in Scope scope_, in MemberSlot slot, Local local)
        @safe nothrow pure
    {
        local._instance = scope_.instance;
        local._slot = slot;
        bind(scope_, slot, Meaning(locals.put(local)));
    }

    package void addCallArgument(in CallArgument argument) @safe nothrow pure {
        callArguments.put(argument);
    }

    // The arguments of the innermost call, which has its own from `first` on.
    package inout(CallArgument)[] callArgumentsFrom(in uint first) inout return
        @safe @nogc nothrow pure
    {
        return callArguments.items[first .. $];
    }

    // The innermost call has none of its arguments from `first` on any more.
    package void dropCallArguments(in uint first) @safe @nogc nothrow pure {
        callArguments.truncate(first);
    }

    // The names of modules.

    private Names* namesOf(in ModuleIndex module_) @safe nothrow pure {
        while (_names.length <= module_.value)
            _names.put(new Names);
        return _names[module_];
    }

    // What `name` means at the level of the module, or `Meaning.unset` when
    // nothing asked yet.
    package Meaning meaningOfName(in ModuleIndex module_, in NameIndex name)
        const @safe @nogc nothrow pure
    {
        return _names.length <= module_.value
            ? Meaning.unset
            : _names[module_].meaningOf(name);
    }

    package void bindName(
        in ModuleIndex module_,
        in NameIndex name,
        in Meaning meaning,
    ) @safe nothrow pure {
        namesOf(module_).bind(name, meaning);
    }

    package ImportedModules* importedModulesOf(
        in ModuleIndex module_,
        in OnlyPublic onlyPublic,
    ) @safe nothrow pure {
        // `auto`: the caller changes it.
        auto names = namesOf(module_);
        return onlyPublic ? &names._publiclyImported : &names._imported;
    }

    // The module gets more imports, so the rules forget which modules the
    // lookups search.
    package void forgetImports() @safe @nogc nothrow pure {
        foreach (ref names; _names.items) {
            names._imported = ImportedModules.init;
            names._publiclyImported = ImportedModules.init;
        }
    }

    package auto modulesNaming(in IdentifierNumber identifier) {
        return _lookup.modulesNaming(identifier);
    }

    package bool canBeLoaded(in ModulePath path) {
        return _lookup.canBeLoaded(path);
    }

    package const(Representation)* syntaxOf(in ModuleIndex module_) const {
        return _lookup.syntaxOf(module_);
    }

    package AnalysisPlace analysisPlace() @safe @nogc nothrow pure {
        return _analysisPlace;
    }

    package void analysisPlace(AnalysisPlace place)
        @safe @nogc nothrow pure
    {
        _analysisPlace = place;
    }

    // An unresolved lookup ends the current read for the import. Its callers must
    // keep that result even if a rule returns no value.
    package Meaning selectionResult(in Meaning meaning)
        @safe @nogc nothrow pure
    {
        if (meaning == Meaning.pendingSelection
                && selectionRead == SelectionRead.looking)
            selectionRead = SelectionRead.pending;
        return selectionRead == SelectionRead.pending
            ? Meaning.pendingSelection
            : meaning;
    }

    // A declaration of a library is read on demand. Its lookup still takes
    // place when dmd analyses the declaration, possibly at an earlier use.
    package Restored!AnalysisPlace analyseAt(
        in Scope scope_,
        in uint position,
        in bool isAtDeclaration = true,
    ) return {
        import snakebite.frontends.rules.analysisorder:
            DeclarationPhase, declarationPhase;
        import snakebite.frontends.syntax.restored: setUntilEnd;
        import std.algorithm.comparison: min;

        if (!isAtDeclaration)
            return _analysisPlace.setUntilEnd(_analysisPlace);
        // `auto`: the progress of the first pass stays mutable.
        auto outer = _analysisPlace;
        const hasEarlierUse = !isRoot(scope_.module_) && !outer.module_.isNone
            && outer.module_ != scope_.module_
            && declarationPhase(this, scope_.module_, position)
                != DeclarationPhase.earlier;
        if (isRoot(scope_.module_) || hasEarlierUse)
            return _analysisPlace.setUntilEnd(_analysisPlace);
        const place = scope_.source.placeInFile(position);
        const start = outer.module_ == scope_.module_
            ? min(outer.position, place)
            : place;
        // `auto`: the next lookup can advance the same pass.
        auto progress = outer.module_ == scope_.module_ && start == outer.position
            ? outer.progress
            : null;
        return _analysisPlace.setUntilEnd(
            AnalysisPlace(scope_.module_, start, progress),
        );
    }

    // A module aggregate's members can be read before any later use of it.
    // An instance of a template is analysed when the instance is needed.
    package Restored!AnalysisPlace analyseAt(in Type type) return {
        import snakebite.frontends.syntax.restored: setUntilEnd;

        const declaration = declaredType(type);
        if (!declaration.instance.isNone)
            return _analysisPlace.setUntilEnd(_analysisPlace);
        const scope_ = scopeOfDeclared(type);
        return analyseAt(scope_, scope_.positionOf(declaration.node));
    }

    package Restored!AnalysisPlace analyseAt(in Nullable!Type aggregate) return {
        import snakebite.frontends.syntax.restored: setUntilEnd;

        return aggregate.isNull
            ? _analysisPlace.setUntilEnd(_analysisPlace)
            : analyseAt(aggregate.get);
    }

    // A use found a name whose meaning is not the same for each use of it: see
    // `checkIsReached`.
    package void noteOrderedUse() @safe @nogc nothrow pure {
        ++_numOrderedUses;
    }

    package uint numOrderedUses() const @safe @nogc nothrow pure {
        return _numOrderedUses;
    }

    // Records that the public imports of the module are being searched, or
    // that this is done. Returns what was recorded before.
    package bool setSearched(in ModuleIndex module_, in bool isSearched)
        @safe nothrow pure
    {
        // `auto`: it changes.
        auto names = namesOf(module_);
        const before = names._isSearched;
        names._isSearched = isSearched;
        return before;
    }

    // Types that a source declares.

    // Records that the node at `node` in `scope_` declares a type.
    package DeclaredIndex addDeclaredType(in Scope scope_, in NodeIndex node)
        @safe nothrow pure
    {
        return _declaredTypes
            .put(DeclaredType(scope_.module_, scope_.instance, node));
    }

    package ref const(DeclaredType) declaredType(in Type type) const return
        @safe @nogc nothrow pure
    {
        return _declaredTypes[meanings.declarationOf(type)];
    }

    // Where the names in the declaration of `type` mean what they mean.
    package Scope scopeOfDeclared(in Type type) {
        const declared = &declaredType(type);
        return Scope(
            _lookup.syntaxOf(declared.module_),
            declared.module_,
            declared.instance,
        );
    }

    // The scope of the members of the struct or the union `type`: the one that
    // the declaration is in when they have none of their own.
    package Scope scopeOfMembers(in Type type) {
        const members = aggregateOf(type).members;
        return members.isNone ? scopeOfDeclared(type) : scopeOf(members);
    }

    // What the rules know of the struct or the union `type`.
    package ref Aggregate aggregateOf(in Type type) return
        @safe @nogc nothrow pure
    {
        return _declaredTypes[meanings.declarationOf(type)].aggregate;
    }

    // What the rules know of the class or the interface `type` besides that.
    package(snakebite.frontends) ref ClassRecord classOf(in Type type) return
        @safe @nogc nothrow pure
    {
        return *_declaredTypes[meanings.declarationOf(type)].class_;
    }

    // Makes `type` a class or an interface, of which nothing is known.
    package void makeClass(in Type type) @safe nothrow pure {
        _declaredTypes[meanings.declarationOf(type)].class_ = new ClassRecord;
    }

    // Whether the rules are reading the fields of `aggregate`.
    package bool isBeingRead(in Type aggregate) const
        @safe @nogc nothrow pure
    {
        return declaredType(aggregate).aggregate.state
            == Aggregate.State.inProgress;
    }

    // What the rules ask for the source.

    package ModuleIndex importedModule(
        in ModuleIndex module_,
        in ImportIndex import_,
    ) {
        return _lookup.importedModule(module_, import_);
    }

    // The analysis of dmd prints the message of the `pragma(msg)` at `node`.
    package void noteMessage(in Scope scope_, in NodeIndex node) {
        // An error in an argument can be the answer of the test.
        if (numTests != 0)
            scope_.notImplemented(node, "`pragma(msg)` in a test");
        _lookup.onMessage;
    }

    package bool hasImported(in ModuleIndex module_, in ImportIndex import_) {
        return _lookup.hasImported(module_, import_);
    }

    package ModuleIndex objectModule() {
        return _lookup.objectModule;
    }

    package bool isInPackageOf(in ModuleIndex user, in ModuleIndex module_)
        const
    {
        return _lookup.isInPackageOf(user, module_);
    }

    package bool isInPackageOf(
        in ModuleIndex user,
        in ModuleIndex module_,
        in uint numNameParts,
    ) const {
        return _lookup.isInPackageOf(user, module_, numNameParts);
    }

    package bool isPackage(in ModuleIndex module_) const {
        return _lookup.isPackage(module_);
    }

    package const(char)[] spellingOf(in IdentifierNumber identifier) const {
        return _lookup.spellingOf(identifier);
    }

    package const(IdentifierNumber)[] nameOf(in ModuleIndex module_) const {
        return _lookup.nameOf(module_);
    }

    package bool isRoot(in ModuleIndex module_) const {
        return _lookup.isRoot(module_);
    }

    package auto roots() const {
        return _lookup.roots;
    }

    package IdentifierNumber numberOf(in char[] spelling) {
        return _lookup.numberOf(spelling);
    }

    package bool isReserved(in IdentifierNumber identifier) const {
        return _lookup.isReserved(identifier);
    }

    package ModulePath pathOf(in IdentifierNumber name) {
        return _lookup.pathOf(name);
    }

    package ModulePath pathIn(
        in ModulePath package_,
        in IdentifierNumber name,
    ) {
        return _lookup.pathIn(package_, name);
    }

    package ModulePath packageOf(in ModulePath path) const {
        return _lookup.packageOf(path);
    }

    package bool isIn(in ModulePath path, in ModulePath outer) const {
        return _lookup.isIn(path, outer);
    }

    package ModulePath pathOf(in ModuleIndex module_) const {
        return _lookup.pathOf(module_);
    }

    package ModulePath pathOf(in ModuleIndex module_, in ImportIndex import_) {
        return _lookup.pathOf(module_, import_);
    }

    package ModuleIndex loadedModule(in ModulePath path) const {
        return _lookup.loadedModule(path);
    }

    package bool canHaveModule(in ModulePath path) {
        return _lookup.canHaveModule(path);
    }

    package ModuleIndex moduleAt(in ModulePath path) {
        return _lookup.moduleAt(path);
    }

    package void addStart(
        in ModuleIndex module_,
        in imported!"snakebite.start.data".StartRole role,
        in FunctionIndex function_,
        in uint position,
        in bool isInStruct,
    ) {
        _lookup.addStart(
            module_,
            role,
            _functions[function_].code,
            position,
            isInStruct,
        );
    }

    package void demandDeclaration(
        in ModuleIndex module_,
        in DeclarationIndex declaration,
    ) {
        _lookup.demandDeclaration(module_, declaration);
    }

    package void demandCondition(
        in ModuleIndex module_,
        in ConditionIndex condition,
    ) {
        _lookup.demandCondition(module_, condition);
    }

    package void demandBody(
        in ModuleIndex module_,
        in TemplateIndex template_,
    ) {
        _lookup.demandBody(module_, template_);
    }

    package auto readBody(in ModuleIndex module_, in TemplateIndex template_) {
        return _lookup.readBody(module_, template_);
    }

    // What `text`, that of the mixin at `mixin_`, is. The mixin is in the
    // template `around`.
    package auto readMixed(
        in Scope scope_,
        in NodeIndex mixin_,
        in TemplateIndex around,
        in char[] text,
    ) {
        return _lookup.readMixed(scope_.module_, mixin_, around, text);
    }

    // Records that `next` is the overload after `template_`.
    package void chainOverload(
        in ModuleIndex module_,
        in TemplateIndex template_,
        in TemplateIndex next,
    ) {
        _lookup.chainOverload(module_, template_, next);
    }

    // Stops at the construct that the node `node` says this frontend does not
    // have.
    package noreturn stopAt(in Scope scope_, in NodeIndex node) {
        scope_.notImplemented(node, spellingOf(scope_.identifierAt(node)));
    }
}


// The templates of one name in one scope, as a range.
package struct Overloads {
    @safe @nogc nothrow pure:

    private Scope _scope;
    // None after the last one. Phobos uses it and the functions below.
    public TemplateIndex front;
    // Whether the range has only the first one.
    private bool _isAlone;

    public bool empty() const {
        return front.isNone;
    }

    public void popFront() {
        front = _isAlone
            ? TemplateIndex.init
            : _scope.template_(front).nextOverload;
    }

    public Overloads save() const {
        return this;
    }
}


// A block of declarations that the rules read.
private struct OpenBlock {
    // The module that has the text of the block.
    private ModuleIndex _module;
    // None for the declarations of the module.
    package InstanceIndex instance;
    // The declaration that the rules came to.
    package NodeIndex reached;
    // See `Elaboration.lastAdding`. Null until something asks.
    package Nullable!NodeIndex lastAdding;

    // Whether these are the declarations of `module_`.
    private bool isOf(in ModuleIndex module_) const @safe @nogc nothrow pure {
        return instance.isNone && _module == module_;
    }
}


// The declaration of an enum or of a type with members, or a function literal.
package struct DeclaredType {
    package ModuleIndex module_;
    // The instance that the declaration is in, or none.
    package InstanceIndex instance;
    package NodeIndex node;
    // Of a type that has members.
    package Aggregate aggregate;
    // Of a class or an interface, and null for another type.
    package ClassRecord* class_;
    // Of an enum.
    package uint firstEnumMember;
    package uint endOfEnumMembers;
}


// A parameter or a variable of a function that the rules read.
package struct Local {
    package Type type;
    // Where the frame of the function has it.
    package size_t place;
    package Reference reference;
    // Whether dmd takes it for a variable that it made: the variable of a
    // `foreach` over numbers, or a parameter of a sequence.
    package bool isTemporary;
    // The value of a variable that cannot change and that gets a constant. D
    // takes such a variable for the constant.
    package Nullable!ulong constant;
    // The expression that gives such a variable another value, or none, and
    // the instance that the expression is in.
    package NodeIndex initializer;
    package InstanceIndex instance;
    // The code that gives a variable its first value, or null for a parameter.
    package Nullable!(CodeWriter.Part) declaration;
    // What D knows of the value of a variable that cannot change: of an integer,
    // or of the length of a slice that gets a string.
    package Nullable!Range range;
    // The declaration of a variable, or none for a parameter or a variable that
    // can have no attribute.
    package NodeIndex node;
    // The slot that means it.
    private InstanceIndex _instance;
    private MemberSlot _slot;

    package InstanceIndex function_() const @safe @nogc nothrow pure {
        return _instance;
    }

    package MemberSlot slot() const @safe @nogc nothrow pure {
        return _slot;
    }

    // How a local refers to a variable or an object.
    package enum Reference : ubyte {
        none,
        // It is a `ref`: the frame has the address of the variable.
        ref_,
        // The frame has the address of a struct or union receiver.
        this_,
        // The frame has the object reference itself.
        classThis,
    }

    // Whether the frame has its address instead of the value.
    package bool isRef() const @safe @nogc nothrow pure {
        return reference == Reference.ref_ || reference == Reference.this_;
    }

    // Whether this local is the receiver of the function.
    package bool isThis() const @safe @nogc nothrow pure {
        return reference == Reference.this_
            || reference == Reference.classThis;
    }
}


// A `with` statement whose body the rules are reading, or the value of a member
// of an enum: a name in it can be one of a member too.
package struct With {
    // The function that has the statement, or the scope of the enum.
    package InstanceIndex instance;
    // The first slot that a declaration in the body can have.
    package MemberSlot firstSlot;
    package Type type;
    // The subject, or null when it is a type.
    package Nullable!Value value;
    // Where the value of the member of the enum is, or null for a statement.
    package Nullable!Text enumValue;

    package static struct Text {
        package ModuleIndex module_;
        package NodeIndex first;
        package NodeIndex end;
    }
}


// An argument of a call, before the choice of the function.
package struct CallArgument {
    package Value value;
    package NodeIndex node;
    // The value when D evaluated the argument, if an argument after it can
    // change `value` and the rules do not know yet which of the two the
    // function takes.
    package Nullable!Value kept;
    // Whether the code evaluates it before the other code of the call, because
    // an argument after it can throw: dmd gives such a value a variable, and
    // the function gets a copy of the bytes.
    package bool isInPrefix;
    // Whether the argument is a unique rvalue that implicitly converts to any
    // qualifier of its type by value (`NullExp` in `hasIdentityOpAssign`).
    package bool isUnique;
}


// The locals of what the rules are reading. At the end of this object they go,
// and no name means one of them any more.
private struct Locals(Lookup) {
    private Elaboration!Lookup* _elaboration;
    private uint _first;

    @disable this(this);

    package ~this() @safe @nogc nothrow pure {
        _elaboration.dropLocals(_first);
    }
}


// The meanings that a rule holds while it is at work. The end of this object
// releases them.
private struct Held(Lookup) {
    private Elaboration!Lookup* _elaboration;
    // The place of the first one: see `Elaboration.heldFrom`.
    package uint first;

    @disable this(this);

    package ~this() @safe @nogc nothrow pure {
        _elaboration.releaseFrom(first);
    }
}
