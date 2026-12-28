module snakebite.language.call.druntimehook;


private:


import snakebite.ffi.argumentplan: Register;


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
    criticalEnter,
    criticalExit,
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
// `_d_callinterfacefinalizer(void*)` all take one
// pointer-sized argument and return nothing. So do the hooks of a critical
// section.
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

// The message that druntime gets for an `assert` that has none and that fails:
// only the hook for one directly in a `unittest` block has a text. Null is no
// message.
public string defaultAssertMessage(in bool isInUnittest)
    @safe @nogc nothrow pure
{
    return isInUnittest ? "unittest failure" : null;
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
        // `_d_criticalenter2(D_CRITICAL_SECTION**)` makes the section of a
        // `synchronized` with no object when there is none yet, and
        // `_d_criticalexit(D_CRITICAL_SECTION*)` takes the section.
        case criticalEnter:
            return DruntimeHookSpec("_d_criticalenter2", _pointerOnlyRegisters);
        case criticalExit:
            return DruntimeHookSpec("_d_criticalexit", _pointerOnlyRegisters);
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
