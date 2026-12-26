module snakebite.ffi.abi;


private:


import snakebite.failure.report: internalFailure;
import snakebite.ffi.argumentplan: ArgumentPlan, Linkage, Register;

// This module classifies one value's System V AMD64 ABI shape - the
// `ArgumentPlan` and `Register` of `snakebite.ffi.argumentplan` - from facts
// about its type. Each frontend has types of its own, so each function here
// takes any `T` that answers these questions:
//
// - `ValueKind kind`: what the value is. An enum is what its base type is;
// - `size_t numBytes` and `size_t alignment`, in bytes;
// - `T element` and `size_t numElements`, of a static array;
// - `fields` of an aggregate: a range of items with `T type` and
//   `size_t offset`;
// - `bool isTriviallyCopyable` of an aggregate: whether it has no copy
//   constructor, postblit or destructor, and no field that has one.
//
// `snakebite.ffi.dmdtype` has the one of dmd. This module makes no call: the
// assembly stub in `snakebite.ffi.sysv` does, and `snakebite.ffi.plan` gives
// it the plan (ADR-0001, issue #334).

// The classes an eightbyte takes while `classify` walks a value.
private enum ValueClass {
    none,
    integer,
    sse,
    sseup,
    // The two eightbytes a scalar `real` (`long double`) always
    // spans together (`classify`'s own `extended` case) - never
    // produced alone, since `real`'s own 16-byte size and alignment
    // mean nothing smaller ever reaches an X87 classification.
    x87,
    x87up,
    memory,
}

// What a value is, as far as the ABI cares.
public enum ValueKind {
    void_,
    noreturn_,
    // Integers, characters and `bool`.
    signed,
    unsigned,
    // `float`, `double` and their imaginary forms.
    floating,
    // `real`: the 80-bit format of the x87.
    extended,
    complex,
    complexExtended,
    // One word: also a class, an associative array and `null`.
    pointer,
    functionPointer,
    // Two words, the function word second.
    delegate_,
    // Two words: a length and a pointer.
    slice,
    vector,
    staticArray,
    aggregate,
}


// The class of the registers that take an argument of the kind `kind`, as the
// layout of a frame records it.
public imported!"snakebite.native.signature".Shape.Class registerClassOf(
    in ValueKind kind,
) @safe @nogc nothrow pure {
    import snakebite.native.signature: Shape;

    final switch (kind) with (ValueKind) {
        case signed, unsigned, pointer, functionPointer:
            return Shape.Class.integer;
        case floating:
            return Shape.Class.sse;
        case void_, noreturn_, extended, complex, complexExtended, delegate_,
                slice, vector, staticArray, aggregate:
            return Shape.Class.other;
    }
}


// What the signature of a call says of one function. `T` has the facts of a
// type, as each function below asks for them.
public struct NativeCallee(T) {
    import snakebite.ffi.argumentplan: Linkage;

    public Linkage linkage;
    // Whether the first argument is `this` or the frame around the function.
    public bool hasContext;
    // Whether the function has a `...` with no type.
    public bool isVariadic;
    // Whether the call can give more arguments than the function declares.
    public bool isVariadicCall;
    public T result;
    // Whether the function gives the address of a value of `result`.
    public bool returnsAddress;
}


// One argument of a call, but for the context: see `parameterOf`.
public struct NativeArgument(T) {
    public T type;
    public bool isIndirect;
    public bool isLazy;
}


// The signature of a call of `callee` with `arguments`, a range of
// `NativeArgument!T`: the parameters of the function, and then what a variadic
// call gives it more.
public imported!"snakebite.ffi.callplan".NativeSignature
signatureOf(T, Arguments)(NativeCallee!T callee, Arguments arguments) {
    import snakebite.ffi.callplan: NativeSignature;
    import std.algorithm.iteration: map;
    import std.array: array;

    NativeSignature signature = {
        linkage: callee.linkage,
        hasContext: callee.hasContext,
        variadic: callee.isVariadic,
        variadicCall: callee.isVariadicCall,
    };
    setResult(signature, callee.result, callee.returnsAddress);
    signature.parameters = arguments.map!parameterOf.array;
    return signature;
}


// The parameter of a call that takes `argument`. A `ref` or an `out` one takes
// the address of the argument, and a `lazy` one takes a delegate that gives the
// value.
private imported!"snakebite.ffi.callplan".NativeSignature.Parameter
parameterOf(T)(NativeArgument!T argument) {
    import snakebite.ffi.callplan: NativeSignature;

    // `auto`: a question to a type can change what it is from.
    auto type = argument.type;
    const isDelegate = argument.isLazy || type.kind == ValueKind.delegate_;
    NativeSignature.Parameter result = {
        indirect: argument.isIndirect,
        isCallback: isDelegate || type.kind == ValueKind.functionPointer,
        isDelegate: isDelegate,
    };
    if (argument.isLazy)
        result.shape = lazyPlan;
    else if (!argument.isIndirect)
        result.shape = argumentPlanOf(type);
    return result;
}


// A delegate.
private ArgumentPlan lazyPlan() @safe @nogc nothrow pure {
    enum word = Register(Register.Kind.pointer, size_t.sizeof);
    enum numWords = 2;

    return ArgumentPlan([word, word], numWords, /*memory*/ false);
}


// Records in `signature` how a value of `type` comes back. A `ref` result is
// the address of the value: one pointer, which never needs the hidden pointer
// that a large value does.
private void setResult(T)(
    ref imported!"snakebite.ffi.callplan".NativeSignature signature,
    T type,
    in bool isRef,
) {
    signature.returnsRef = isRef;
    if (isRef)
        return;
    signature.hiddenReturnPointer = needsHiddenReturnPointer(type);
    if (!signature.hiddenReturnPointer)
        signature.result = returnPlanOf(type);
}


// The shape of one parameter. `aggregatePlan` itself already gives a
// non-trivially-copyable type (`isNonTriviallyCopyable`'s own doc) the
// indirect, one-pointer shape this used to build only for LDC: the same
// Itanium rule holds for any host compiler, since it is a fact about the
// calling convention, not about which compiler built the caller. A
// return's shape comes from `returnPlanOf`.
public ArgumentPlan argumentPlanOf(T)(T type) {
    return aggregatePlan(type);
}

public ArgumentPlan returnPlanOf(T)(T type) {
    // SysV returns `creal` in ST0 and ST1. Its argument form is
    // MEMORY-class, and an aggregate that contains it stays that way.
    if (type.kind == ValueKind.complexExtended)
        return ArgumentPlan(
            [Register(Register.Kind.x87, 16),
                Register(Register.Kind.x87, 16)],
            2,
            false,
        );

    // A bare `real` return and a struct (or union) return that,
    // once classified, is nothing but the two eightbytes a `real`
    // field spans - `isX87OnlyAggregate`'s own doc - crosses in
    // `%st0` instead of a general-purpose or SSE register: the one
    // case `aggregatePlan` cannot answer for itself, since a
    // *parameter* of that same shape has no `%st0` argument
    // register to travel in and has to fall back to
    // `argumentPlanOf`'s own MEMORY route below (verified against
    // gcc -O0: `struct { long double r; } make(void)` compiles to
    // `fld`/`fstp`/`fld`/`ret`, ending with the value already loaded
    // into `%st0`).
    if (isX87OnlyAggregate(type))
        return ArgumentPlan(
            [Register(
                Register.Kind.x87, cast(ubyte) type.numBytes),
                Register.init],
            1,
            false,
        );
    return argumentPlanOf(type);
}

// The SysV ABI classifies a MEMORY result as a hidden return pointer, and
// so does a non-trivially-copyable result (`isNonTriviallyCopyable`'s own
// doc) - the same NRVO a hidden-pointer return already gives any large
// aggregate, just triggered by non-POD-ness rather than size. This also
// catches an unaligned POD aggregate, which the ABI classifies as MEMORY
// even when its size is at most two eightbytes. Either path always takes
// this route, whatever its size or alignment - unlike a MEMORY-class
// explicit parameter, it never becomes an `ArgumentPlan` `buildMoves`
// places on the stack, so `argumentPlanOf`'s alignment limit does not
// apply to it.
public bool needsHiddenReturnPointer(T)(T type) {
    // The bare complex value returns in ST0/ST1; aggregate planning still
    // classifies a struct that contains it as MEMORY.
    if (type.kind == ValueKind.complexExtended)
        return false;

    // A clean X87 return (`isX87OnlyAggregate`'s own doc) crosses in
    // `%st0`, never through a hidden pointer.
    if (isX87OnlyAggregate(type))
        return false;
    const plan = aggregatePlan(type);
    return plan.memory || plan.indirect;
}

// Whether `type`, classified by `classify` below, is nothing but the
// X87/X87UP eightbyte pair a scalar `real` field spans on its own - a
// bare `real`, or a struct/union whose only field (or only overlapping
// fields, for a union) is one, however deeply nested - with no other
// field sharing either eightbyte to force a different class. `real`'s
// own 16-byte size and 16-byte alignment mean this is the *only* shape
// an aggregate up to two eightbytes can take without also containing a
// non-`real` field in the same eightbyte: field 0 at offset 0 always
// claims the entire first eightbyte pair, so a second field can only
// ever land in the same eightbytes through a union, not sequential
// struct layout.
//
// A *parameter* of this same shape still has no `%st0` argument
// register to travel in - only `returnPlanOf` asks this question, ahead of
// `aggregatePlan`'s own MEMORY route (verified against gcc -O0: `struct
// { long double r; } take(struct S s)` reads `s` directly off the
// stack, at `[rbp+0x10]`, never through a register).
private bool isX87OnlyAggregate(T)(T type) {
    if (type.kind == ValueKind.void_)
        return false;

    const bytes = type.numBytes;
    if (bytes == 0 || bytes > 16 || isDmdIntegerPairArray(type))
        return false;

    ValueClass[2] classes = [
        ValueClass.none, ValueClass.none,
    ];
    bool memory;
    classify(type, 0, classes, memory);
    return !memory && classes[0] == ValueClass.x87;
}

// Whether `type` is a non-trivially-copyable struct, possibly through a
// static array - one where `dmd.dsymbolsem.isPOD` answers `false` for the
// element type: a user-declared copy constructor, a destructor, or a
// postblit, on the type itself or on any field, recursively. The Itanium
// ABI (and dmd's own `target.isReturnOnStack`/`argtypes_sysv_x64.
// toArgTypes_sysv_x64`, which this mirrors) passes such a value by
// indirect (hidden) reference instead of classifying it by field layout
// at all, whatever its own size: one pointer-sized register or stack
// word, exactly the shape a `ref` parameter already has, carrying the
// address of a temporary the frontend's own semantic pass already builds
// - the same copy-constructor call it inserts for passing such a struct
// to *any* function, `extern(D)` included, which is why this is not
// gated to one host compiler the way a parameter-only wrapper used to
// gate it to LDC alone.
private bool isNonTriviallyCopyable(T)(T type) {
    with (ValueKind) {
        if (type.kind == staticArray)
            return isNonTriviallyCopyable(type.element);
        return type.kind == aggregate && !type.isTriviallyCopyable;
    }
}

// Whether `type` is a static array of one `real`, with no struct around
// it. dmd's own code generator passes and returns it in two INTEGER
// eightbytes, where its own `toArgTypes_sysv_x64` and ldc say X87 (verified
// by disassembling `extern(C) real[1] f(real[1] x)` built by dmd and by ldc2;
// a `struct { real[1] a; }` is X87 on both).
private bool isDmdIntegerPairArray(T)(T type) {
    version (DigitalMars) {
        return type.kind == ValueKind.staticArray && type.numBytes == 16
            && elementKind(type) == ValueKind.extended;
    } else
        return false;
}

private ValueKind elementKind(T)(T type) {
    return type.kind == ValueKind.staticArray
        ? elementKind(type.element)
        : type.kind;
}

private ArgumentPlan aggregatePlan(T)(T type) {
    import std.algorithm: min;

    ArgumentPlan plan;
    if (type.kind == ValueKind.void_)
        return plan;

    plan.stackAlignment = type.alignment;

    if (isDmdIntegerPairArray(type)) {
        plan.registers[0] = Register(Register.Kind.integer, 8);
        plan.registers[1] = Register(Register.Kind.integer, 8);
        plan.count = 2;
        return plan;
    }

    if (isNonTriviallyCopyable(type)) {
        plan.registers[0] = Register(Register.Kind.pointer, 8);
        plan.count = 1;
        plan.indirect = true;
        plan.stackAlignment = size_t.sizeof;
        return plan;
    }

    if (type.kind == ValueKind.vector) {
        if (type.numBytes <= 16) {
            plan.registers[0] = Register(
                Register.Kind.sse, cast(ubyte) type.numBytes);
            plan.count = 1;
        } else {
            plan.registers[0] = Register(Register.Kind.sse, 16);
            plan.registers[1] = Register(Register.Kind.sse, 16);
            plan.count = 2;
        }
        return plan;
    }

    if (type.kind == ValueKind.pointer
            || type.kind == ValueKind.functionPointer) {
        plan.registers[0] = Register(Register.Kind.pointer, 8);
        plan.count = 1;
        return plan;
    }

    if (type.kind == ValueKind.floating) {
        plan.registers[0] = Register(
            Register.Kind.sse,
            cast(ubyte) type.numBytes,
        );
        plan.count = 1;
        return plan;
    }

    if (type.kind == ValueKind.extended) {
        plan.memory = true;
        plan.memoryBytes = type.numBytes;
        plan.stackAlignment = type.alignment;
        return plan;
    }

    if (type.kind == ValueKind.signed || type.kind == ValueKind.unsigned) {
        import snakebite.native.value: isIntegralSize;

        const bytes = type.numBytes;
        if (bytes.isIntegralSize) {
            plan.registers[0] = Register(
                type.kind == ValueKind.unsigned
                    ? Register.Kind.unsigned
                    : Register.Kind.signed,
                cast(ubyte) bytes,
            );
            plan.count = 1;
            return plan;
        }
    }

    const bytes = type.numBytes;
    if (bytes == 0)
        return plan;
    const count = (bytes + 7) / 8;
    if (count > 2) {
        plan.memory = true;
        plan.memoryBytes = bytes;
        plan.stackAlignment = type.alignment;
        return plan;
    }

    ValueClass[2] classes = [
        ValueClass.none, ValueClass.none,
    ];
    bool memory;
    classify(type, 0, classes, memory);
    // The psABI post-merge cleanup turns an SSEUP into SSE when its
    // preceding eightbyte is not SSE or SSEUP. A union can leave that
    // shape after fields merge into different classes.
    if (!memory)
        foreach (i; 0 .. count)
            if (classes[i] == ValueClass.sseup
                    && (i == 0
                        || (classes[i - 1] != ValueClass.sse
                            && classes[i - 1]
                                != ValueClass.sseup)))
                classes[i] = ValueClass.sse;
    // No argument register exists for an X87/X87UP eightbyte - only a
    // *return* value can cross in `%st0` (`isX87OnlyAggregate`'s own
    // doc, checked by `returnPlanOf` before this function ever runs for a
    // clean real-only shape), so this function's own callers - every
    // parameter, and `returnPlanOf`'s own fallback for anything that is not
    // a clean X87 shape - always take the MEMORY route real native code
    // takes for such a value (verified against gcc -O0: `struct
    // { long double r; } take(struct S s)` reads `s` straight off the
    // stack, never a register; `union { long double r; short a; } u`
    // - X87UP without a preceding X87, once the union's `short` field
    // merges eightbyte 0 away from X87 - returns through a hidden
    // pointer the same as any other MEMORY-class return).
    if (!memory)
        foreach (class_; classes)
            if (class_ == ValueClass.x87
                    || class_ == ValueClass.x87up)
                memory = true;
    if (memory) {
        plan.memory = true;
        plan.memoryBytes = bytes;
        plan.stackAlignment = type.alignment;
        return plan;
    }

    foreach (i; 0 .. count) {
        final switch (classes[i]) with (ValueClass) {
            case none:
                break;
            case integer:
                plan.registers[i] = Register(
                    Register.Kind.integer,
                    cast(ubyte) min(8, bytes - i * 8),
                );
                ++plan.count;
                break;
            case sse:
                if (i + 1 < count
                        && classes[i + 1] == ValueClass.sseup) {
                    plan.registers[plan.count++] = Register(
                        Register.Kind.sse, cast(ubyte) bytes);
                    break;
                }
                plan.registers[i] = Register(
                    Register.Kind.sse,
                    cast(ubyte) min(8, bytes - i * 8),
                );
                ++plan.count;
                break;
            case sseup:
                break;
            case x87, x87up:
                // Ruled out above: every path here already forced
                // `memory` for either class.
                internalFailure();
            case memory:
                internalFailure();
        }
    }
    return plan;
}

private void classify(T)(
    T type,
    in size_t offset,
    ref ValueClass[2] classes,
    ref bool memory,
) {
    if (memory)
        return;

    const bytes = type.numBytes;
    if (offset + bytes > 16) {
        memory = true;
        return;
    }

    final switch (type.kind) with (ValueKind) {
    case floating:
        merge(classes, offset, bytes, ValueClass.sse, memory);
        return;
    // `real` (`long double`) always spans exactly two eightbytes on this
    // ABI - its own 16-byte size and 16-byte alignment (`isIntegralSize`
    // never matches it, so it never takes the `isIntegral` case below)
    // - X87 for the low eightbyte, X87UP for the high one. A `creal`
    // field never reaches this function at all: it is
    // always 32 bytes, so the `offset + bytes > 16` check above this
    // function's entry already forces MEMORY for it before any
    // type-specific case runs. A `creal` parameter and any aggregate
    // containing one take `aggregatePlan`'s own `count > 2` branch;
    // `returnPlanOf` handles bare `creal` before this route.
    case extended:
        merge(classes, offset, 8, ValueClass.x87, memory);
        merge(classes, offset + 8, 8, ValueClass.x87up,
            memory);
        return;
    case complex:
        foreach (i; 0 .. (bytes + 7) / 8)
            merge(classes, offset + i * 8, 8,
                ValueClass.sse, memory);
        return;
    case pointer, functionPointer, delegate_:
        foreach (i; 0 .. (bytes + 7) / 8)
            merge(classes, offset + i * 8, 8,
                ValueClass.integer, memory);
        return;
    case slice:
        merge(classes, offset, 8, ValueClass.integer, memory);
        merge(classes, offset + 8, 8,
            ValueClass.integer, memory);
        return;
    // `void` only occurs as the element of a `void[N]`, which both host
    // compilers classify as `ubyte[N]`.
    case void_, signed, unsigned:
        merge(classes, offset, bytes, ValueClass.integer,
            memory);
        return;
    case staticArray: {
        const count = type.numElements;
        // dmd's `toArgTypes_sysv_x64` and ldc both make an aggregate that
        // holds a zero-length array MEMORY: it is an aggregate with no
        // fields.
        if (count == 0) {
            memory = true;
            return;
        }
        foreach (i; 0 .. count)
            classify(
                type.element,
                offset + i * type.element.numBytes,
                classes,
                memory,
            );
        return;
    }
    case aggregate: {
        // dmd's own rule (`argtypes_sysv_x64.d`'s `toArgTypes_sysv_x64`:
        // "if (nfields == 0) return memory();"): a struct with no fields
        // classifies MEMORY, not `none` - an empty `fields` walk below
        // would otherwise leave every eightbyte class untouched instead
        // of reaching either outcome. Both host compilers still return
        // such a value through a hidden pointer, one byte written
        // through whatever the calling convention's hidden-pointer
        // register already held (verified with `objdump`: `struct E {}
        // E f() { return E(); }` compiles to `mov rax, rdi; mov byte
        // [rdi], 0; ret` on both dmd and ldc) - this is the same MEMORY
        // rule `aggregatePlan` already gives an oversized or unaligned
        // aggregate, just triggered by a field count of zero instead.
        if (type.fields.empty) {
            memory = true;
            return;
        }

        // A nested non-POD field already made the whole aggregate
        // non-POD - `dmd.dsymbolsem.isPOD` checks every field itself -
        // and `aggregatePlan` catches that case before it ever reaches
        // here (see its own doc). Every field classified here is
        // therefore already known POD, and classifies by layout as usual.
        foreach (field; type.fields) {
            const alignment = field.type.alignment;
            const fieldOffset = offset + field.offset;
            if (alignment != 0 && fieldOffset % alignment != 0) {
                memory = true;
                return;
            }
            classify(field.type, fieldOffset, classes, memory);
        }
        return;
    }
    // Vectors use the same two-SSE-register layout as their
    // element bytes on SysV AMD64.
    case vector:
        merge(classes, offset, 8, ValueClass.sse, memory);
        foreach (i; 1 .. (bytes + 7) / 8)
            merge(classes, offset + i * 8, 8,
                ValueClass.sseup, memory);
        return;
    case complexExtended:
        memory = true;
        return;
    // Like dmd, ignore a member that cannot hold a value.
    case noreturn_:
        return;
    }
}

// The SysV merge rule two different eightbyte classes go through when a
// union overlaps them at the same offset (`classify`'s own `aggregate`
// case walks every field, union or not, at its own declared offset, so
// two fields sharing an eightbyte only ever happens for a union),
// applied in the ABI's own priority order: equal classes need no rule;
// otherwise NONE always loses to whatever else is there (the "first
// field at this offset" case, handled by the caller directly above);
// INTEGER always wins next, since a plain 8-byte register copy is a
// valid, lossless way to carry any of these eightbytes' raw bytes; an
// X87 or X87UP eightbyte that cannot merge into INTEGER has no shared
// register class left to fall back to - unlike two different
// non-INTEGER, non-X87 classes, which SSE always can - so the whole
// argument becomes MEMORY instead (verified against gcc -O0: `union
// { long double r; short a; } take(union U u)` reads `u` straight off
// the stack, and `union U make(void)` returns through a hidden pointer,
// not `%st0` - `a`'s own INTEGER class merges X87 away from eightbyte 0,
// leaving eightbyte 1's X87UP without the eightbyte 0 X87 the post-merge
// check right after this function's own caller requires).
private void merge(
    ref ValueClass[2] classes,
    in size_t offset,
    in size_t bytes,
    in ValueClass incoming,
    ref bool memory,
) {
    const first = offset / 8;
    const last = (offset + bytes - 1) / 8;
    if (last >= 2) {
        memory = true;
        return;
    }

    foreach (i; first .. last + 1) {
        const existing = classes[i];
        if (existing == ValueClass.none) {
            classes[i] = incoming;
        } else if (existing == incoming) {
            // Nothing to merge - both fields already agree.
        } else if (existing == ValueClass.integer
                || incoming == ValueClass.integer) {
            classes[i] = ValueClass.integer;
        } else if (existing == ValueClass.x87
                || existing == ValueClass.x87up
                || incoming == ValueClass.x87
                || incoming == ValueClass.x87up) {
            memory = true;
        } else {
            classes[i] = ValueClass.sse;
        }
    }
}
