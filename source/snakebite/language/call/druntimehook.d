module snakebite.language.call.druntimehook;


private:


import object: TypeInfo_Class;
import snakebite.ffi.argumentplan: Register;
import snakebite.native.value: arrayPointerOffset;


// A druntime hook either backend calls directly by linker symbol, with
// no `FuncDeclaration` of its own for `snakebite.ffi.plan`'s
// `signatureOf` to walk: druntime builds the ABI shape into the symbol
// itself, so a backend states it once, the same way a real build's own
// glue layer (`e2ir.d`) hardcodes it. `PlanCache.rawPlanOf` still
// resolves and plans the call, exactly as it does for a guest
// `FuncDeclaration`; only the name and register shape come from this
// table instead of from `signatureOf`. Both backends ask for a hook by
// enum member, through `planOf`, rather than writing out its symbol and
// register list again at every call site.
public enum DruntimeHook {
    indexBounds,
    sliceBounds,
    rangeError,
    nullPointer,
    classInvariant,
    gcMalloc,
    callFinalizer,
    callInterfaceFinalizer,
    arrayAppendChar,
    arrayAppendWchar,
    assertMessage,
    cAssertFail,
    isBaseOf,
    newArrayUninitialized,
    newArrayZeroed,
    newArrayInitialized,
    switchError,
}


// What the compiler takes from the module `object` with no name of it in the
// source: the templates that an expression with an array or a `new` calls, and
// the classes that describe a type. A member is spelled as in druntime. The
// default frontend has these calls in the `lowering` of the expression.
public enum ObjectMember {
    _d_arrayappendT,
    _d_arrayappendcTX,
    _d_arraycatnTX,
    _d_arrayliteralTX,
    _d_arraysetlengthT,
    _d_newarrayT,
    _d_newarrayU,
    _d_newarraymTX,
    _d_newitemT,
    TypeInfo,
    TypeInfo_Class,
    Object,
}


// The hook that makes a new array, whose elements start with zero bytes only
// when `isZero`.
public DruntimeHook newArrayHook(in bool isZero) @safe @nogc nothrow pure {
    return isZero
        ? DruntimeHook.newArrayZeroed
        : DruntimeHook.newArrayInitialized;
}


// The hook that appends a `dchar` to an array of `char` or of `wchar`, whose
// elements have `elementSize` bytes.
public DruntimeHook dcharAppendHook(in size_t elementSize)
    @safe @nogc nothrow pure
in (elementSize == char.sizeof || elementSize == wchar.sizeof)
{
    return elementSize == char.sizeof
        ? DruntimeHook.arrayAppendChar
        : DruntimeHook.arrayAppendWchar;
}


// The symbol that druntime calls for the D `main` of a program. The mangler of
// dmd gives it for the default frontend.
public enum mainSymbol = "_Dmain";


// The names that druntime gives the types of string literals. The compiler
// writes them in the name of a type that has one of these in it.
public enum stringName = "string";
public enum wstringName = "wstring";
public enum dstringName = "dstring";


// `_d_arraybounds_indexp(const(char)* file, uint line, size_t index,
// size_t length)` - one call site whether the array is dynamic or
// static, since the hook itself only ever runs on the failure path.
private immutable Register[4] _indexBoundsRegisters = [
    Register(Register.Kind.pointer, 8),
    Register(Register.Kind.unsigned, 4),
    Register(Register.Kind.unsigned, 8),
    Register(Register.Kind.unsigned, 8),
];

// `_d_arraybounds_slicep(const(char)* file, uint line, size_t lower,
// size_t upper, size_t length)`.
private immutable Register[5] _sliceBoundsRegisters = [
    Register(Register.Kind.pointer, 8),
    Register(Register.Kind.unsigned, 4),
    Register(Register.Kind.unsigned, 8),
    Register(Register.Kind.unsigned, 8),
    Register(Register.Kind.unsigned, 8),
];

// `_d_arrayboundsp(immutable(char*) file, uint line)`: the `RangeError` of
// a check that has no index or bounds to report, such as a slice copy.
// `_d_nullpointerp(immutable(char*) file, uint line)` takes the same two.
private immutable Register[2] _fileLineRegisters = [
    Register(Register.Kind.pointer, 8),
    Register(Register.Kind.unsigned, 4),
];

// `_d_invariant(Object)`, `_d_callfinalizer(void*)` and
// `_d_callinterfacefinalizer(void*)` all take one pointer-sized argument and
// return nothing.
private immutable Register[1] _pointerOnlyRegisters = [
    Register(Register.Kind.pointer, size_t.sizeof),
];

// `gc_malloc(size_t size, uint bits, TypeInfo ti)`, returning the
// allocated block.
private immutable Register[3] _gcMallocRegisters = [
    Register(Register.Kind.unsigned, 8),
    Register(Register.Kind.unsigned, 4),
    Register(Register.Kind.pointer, 8),
];
private immutable Register _gcMallocReturnRegister =
    Register(Register.Kind.pointer, 8);

// `_d_arrayappendcd(ref char[] x, dchar c)`/`_d_arrayappendwd(ref
// wchar[] x, dchar c)` both take the array by `ref` (one pointer-sized
// slot) and the `dchar` to append (4 bytes) - see
// `visitUnloweredCatDcharAssign` (interpreter and bytecode compiler)
// for why there is no `CallExp` either backend could otherwise walk for
// this call.
private immutable Register[2] _arrayAppendRegisters = [
    Register(Register.Kind.pointer, 8),
    Register(Register.Kind.unsigned, 4),
];

// The message of an `assert` that has none and that fails. The hook of druntime
// for one directly in a `unittest` block has its own.
public string defaultAssertMessage(in bool isInUnittest)
    @safe @nogc nothrow pure
{
    return isInUnittest ? "unittest failure" : "Assertion failure";
}

// `_d_assert_msg(string msg, string file, uint line)`: a D string is two
// registers, length first.
private immutable Register[5] _assertMessageRegisters = [
    Register(Register.Kind.unsigned, 8),
    Register(Register.Kind.pointer, 8),
    Register(Register.Kind.unsigned, 8),
    Register(Register.Kind.pointer, 8),
    Register(Register.Kind.unsigned, 4),
];

// `core.exception.__switch_errorT(string file, size_t line)`: the `SwitchError`
// of a `final switch` with no case for its value.
private immutable Register[3] _switchErrorRegisters = [
    Register(Register.Kind.unsigned, 8),
    Register(Register.Kind.pointer, 8),
    Register(Register.Kind.unsigned, 8),
];

// druntime always has this instance of the template.
private immutable string _switchErrorSymbol =
    imported!"core.exception".__switch_errorT!().mangleof;

// The C runtime's `__assert_fail(const char* assertion, const char* file,
// uint line, const char* function)` that `-checkaction=C` calls. It is not
// druntime's, but a backend reaches it the same way: by linker symbol.
private immutable Register[4] _cAssertFailRegisters = [
    Register(Register.Kind.pointer, 8),
    Register(Register.Kind.pointer, 8),
    Register(Register.Kind.unsigned, 4),
    Register(Register.Kind.pointer, 8),
];

// `_d_isbaseof(scope ClassInfo oc, scope const ClassInfo c)`, an
// `extern(C)` function of `object.d` returning an `int`: whether `c` is
// `oc` or one of its bases.
private immutable Register[2] _isBaseOfRegisters = [
    Register(Register.Kind.pointer, 8),
    Register(Register.Kind.pointer, 8),
];
private immutable Register _isBaseOfReturnRegister =
    Register(Register.Kind.signed, 4);

// `void[] _d_newarrayU/_d_newarrayT/_d_newarrayiT(const TypeInfo ti,
// size_t length)`: `ti` is the array type's `TypeInfo`.
private immutable Register[2] _newArrayRegisters = [
    Register(Register.Kind.pointer, 8),
    Register(Register.Kind.unsigned, 8),
];

// The `void[]` that those functions return comes back in two registers,
// length first.
private DruntimeHookSpec newArraySpec(string symbol)
    @safe @nogc nothrow pure
{
    return DruntimeHookSpec(symbol, _newArrayRegisters,
        Register(Register.Kind.unsigned, 8),
        Register(Register.Kind.pointer, 8));
}

// druntime's `_d_invariant` (`rt.invariant_`) has plain `extern(D)`
// linkage, so its linker symbol is its mangled name, not the bare
// identifier - the same mangled string dmd's own backend hardcodes for
// `RTLSYM.DINVARIANT` (`dmd.backend.drtlsym`), since D name mangling is
// part of the language ABI, not something either compiler is free to
// invent independently.
private immutable string _classInvariantSymbol =
    "_D2rt10invariant_12_d_invariantFC6ObjectZv";


// One hook's own linker symbol name and the ABI shape `PlanCache.
// rawPlanOf` (`snakebite.ffi.plan`) needs to resolve and plan a call to
// it. `name` alone also doubles as the symbol a "not in this process"
// failure message names, since a hook is looked up by that same string.
public struct DruntimeHookSpec {
    public string name;
    public const(Register)[] parameterRegisters;
    public Register returnRegister = Register(Register.Kind.none, 0);
    public Register secondReturnRegister = Register(Register.Kind.none, 0);
}


// `hook`'s own name and register shape, the same ones `planOf` passes
// to `rawPlanOf`. Exposed on its own so a call site can still name the
// hook in a failure message without resolving it a second time.
public DruntimeHookSpec specOf(in DruntimeHook hook) @safe @nogc nothrow pure {
    final switch (hook) with (DruntimeHook) {
        case indexBounds:
            return DruntimeHookSpec(
                "_d_arraybounds_indexp", _indexBoundsRegisters);
        case sliceBounds:
            return DruntimeHookSpec(
                "_d_arraybounds_slicep", _sliceBoundsRegisters);
        case rangeError:
            return DruntimeHookSpec(
                "_d_arrayboundsp", _fileLineRegisters);
        case nullPointer:
            return DruntimeHookSpec(
                "_d_nullpointerp", _fileLineRegisters);
        case classInvariant:
            return DruntimeHookSpec(
                _classInvariantSymbol, _pointerOnlyRegisters);
        case gcMalloc:
            return DruntimeHookSpec(
                "gc_malloc", _gcMallocRegisters, _gcMallocReturnRegister);
        case callFinalizer:
            return DruntimeHookSpec("_d_callfinalizer", _pointerOnlyRegisters);
        case callInterfaceFinalizer:
            return DruntimeHookSpec(
                "_d_callinterfacefinalizer", _pointerOnlyRegisters);
        case arrayAppendChar:
            return DruntimeHookSpec(
                "_d_arrayappendcd", _arrayAppendRegisters);
        case arrayAppendWchar:
            return DruntimeHookSpec(
                "_d_arrayappendwd", _arrayAppendRegisters);
        case assertMessage:
            return DruntimeHookSpec(
                "_d_assert_msg", _assertMessageRegisters);
        case cAssertFail:
            return DruntimeHookSpec("__assert_fail", _cAssertFailRegisters);
        case isBaseOf:
            return DruntimeHookSpec(
                "_d_isbaseof", _isBaseOfRegisters, _isBaseOfReturnRegister);
        case newArrayUninitialized:
            return newArraySpec("_d_newarrayU");
        case newArrayZeroed:
            return newArraySpec("_d_newarrayT");
        case newArrayInitialized:
            return newArraySpec("_d_newarrayiT");
        case switchError:
            return DruntimeHookSpec(_switchErrorSymbol, _switchErrorRegisters);
    }
}


// The resolved `CallPlan` for `hook`. A missing required druntime symbol
// is reported through the FFI resolver as a host/link failure. Every
// backend reaches a druntime hook through this, instead of hand-writing
// the hook's own register shape at the call site.
public const(imported!"snakebite.ffi.callplan".CallPlan)* planOf(
    ref imported!"snakebite.ffi.plan".PlanCache plans,
    in DruntimeHook hook,
) {
    const spec = specOf(hook);
    return plans.requiredRawPlanOf(
        spec.name, spec.parameterRegisters, spec.returnRegister,
        spec.secondReturnRegister);
}


// What the flags of the class information of a class or an interface say of it,
// as the frontend that compiles it knows it.
public struct ClassFacts {
    public bool isInterface;
    public bool isCom;
    public bool isCpp;
    // Whether it has a constructor, its own or one that D makes.
    public bool hasConstructor;
    public bool isAbstract;
    // Whether the end of an object runs a function, of the class or of a base.
    public bool hasDestructor;
    // Whether an object has a field that can refer to memory.
    public bool hasPointers;
}


// The flags of such class information, as `glue/toobj.d` of dmd gives them: the
// ones of a class and of an interface differ.
public TypeInfo_Class.ClassFlags flagsOf(in ClassFacts facts)
    @safe @nogc nothrow pure
{
    alias Flags = TypeInfo_Class.ClassFlags;

    with (Flags) {
        // Not `auto`: a sum of flags is no member of the enum.
        uint flags = hasOffTi | hasTypeInfo | hasNameSig;
        if (facts.isCom)
            flags |= isCOMclass;
        if (facts.hasDestructor)
            flags |= hasDtor;
        if (facts.isInterface)
            return cast(Flags) flags;
        flags |= hasGetMembers;
        if (facts.isCpp)
            flags |= isCPPclass;
        if (facts.hasConstructor)
            flags |= hasCtor;
        if (facts.isAbstract)
            flags |= isAbstract;
        if (!facts.hasPointers)
            flags |= noPointers;
        return cast(Flags) flags;
    }
}


// What a class of the program says in its class information.
public struct ClassContent {
    public ClassFacts facts;
    public string name;
    // How many classes there are from `Object` to it.
    public size_t depth;
    // See `collectorDataOf`.
    public const(void)* collectorData;
    // The class information of the base class.
    public const(void)* base;
    public ubyte[] initialImage;
    public void*[] virtualTable;
    public const(void)* defaultConstructor;
    public const(void)* destructor;
}


// The class information of a new class before it has its content, and the
// symbol of the virtual table that its first word refers to. The layout here
// and below is the one of the druntime in this process: the functions that
// read the information, such as the ones that cast or destroy an object, are
// the compiled ones of that druntime.
public const(ubyte)[] emptyClassInfo() @trusted @nogc nothrow pure {
    return cast(const(ubyte)[]) TypeInfo_Class.classinfo.m_init;
}


public enum classInfoTableSymbol =
    "_D" ~ TypeInfo_Class.mangleof[1 .. $] ~ "6__vtblZ";


// Where class information has the address of the initial image of an object.
public enum size_t initialImageOffset =
    TypeInfo_Class.m_init.offsetof + arrayPointerOffset;


// Gives the class information at `place`, which was a copy of
// `emptyClassInfo`, its content: `ClassInfoToDt` in `glue/toobj.d` of dmd.
public void writeClassInfo(void* place, ClassContent content) nothrow pure {
    import snakebite.language.statics.namesignature: signatureOfName;

    // `auto`: it gets its fields.
    auto info = cast(TypeInfo_Class) place;
    info.m_flags = flagsOf(content.facts);
    info.name = content.name;
    info.nameSig = signatureOfName(content.name);
    info.depth = cast(ushort) content.depth;
    info.m_RTInfo = cast(immutable(void)*) content.collectorData;
    info.base = cast(TypeInfo_Class) content.base;
    info.m_init = cast(byte[]) content.initialImage;
    info.vtbl = content.virtualTable;
    info.defaultConstructor =
        cast(typeof(info.defaultConstructor)) content.defaultConstructor;
    info.destructor = cast(void*) content.destructor;
}


// What a precise garbage collector gets for a type (`RTInfo` in `object`),
// from the value of `__traits(getPointerBitmap)` for the type: the size of a
// value, and a bit for each word that can refer to memory. Null when no word
// can.
public const(size_t)[] collectorDataOf(
    return scope const(size_t)[] pointerBitmap,
) @safe @nogc nothrow pure {
    import std.algorithm.searching: any;

    return pointerBitmap[1 .. $].any ? pointerBitmap : null;
}


// The attributes of the memory of an object of a class, for `gcMalloc`. These
// are the ones of `_d_newclassT` in `core.lifetime`, which `new` is a call of
// for dmd. That template has one compiled function for each class, and what it
// does depends only on the class: it takes the memory and copies the initial
// image to it. So a frontend that knows the class can write these two steps,
// which gives the same object with no template instance for each class. The
// template has a third result for a COM class and another one for an
// `extern(C++)` class. It never says that the memory has no pointers: the
// type of a reference to an object has one.
public uint memoryAttributesOf(in bool hasDestructor)
    @safe @nogc nothrow pure
{
    import core.memory: GC;

    return hasDestructor ? GC.BlkAttr.FINALIZE : GC.BlkAttr.NONE;
}


// The declarations of the module `object` that a compiler asks for by name.
// The classes besides `ObjectMember.Object` whose linker symbols have no name
// of a module in them: dmd keeps these names for itself. The first one starts
// a name in each module, and the other one is in the module `object`.
public enum typeInfoName = "TypeInfo";
public enum exceptionName = "Exception";
