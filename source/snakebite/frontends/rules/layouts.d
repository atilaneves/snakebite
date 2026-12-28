module snakebite.frontends.rules.layouts;


private:


import snakebite.frontends.rules.aggregates:
    Aggregate, declares, demandFields, hasCopyOrMoveConstructor, hasFixedField,
    readFields;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.functions: DeclaredFunction;
import snakebite.frontends.rules.typetable:
    isAggregate, isClassOrInterface, Type, TypeTable;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: BasicType, Qualifiers;


// The size and the alignment of the values of a type, in bytes.
package(snakebite.frontends) struct Layout {
    package(snakebite.frontends) ulong size;
    package(snakebite.frontends) uint alignment;

    private static Layout of(T)() {
        return Layout(T.sizeof, T.alignof);
    }
}


// The layout of the values of `type`, which the code at `node` asks for.
package Layout layoutOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic:
            return ofBasic(type.basic);
        case pointer, class_, interface_:
            return Layout.of!(void*);
        case dynamicArray:
            return Layout.of!(void[]);
        case delegate_:
            return Layout.of!(void delegate());
        case associativeArray:
            return Layout.of!(int[int]);
        case enum_:
            return layoutOf(
                elaboration,
                scope_,
                node,
                elaboration.nextOf(type),
            );
        case staticArray: {
            const next = elaboration.nextOf(type);
            const element = layoutOf(elaboration, scope_, node, next);
            return Layout(
                element.size * elaboration.lengthOf(type),
                element.alignment,
            );
        }
        case struct_, union_:
            return ofAggregate(elaboration, scope_, node, type);
        case functionLiteral, function_, parameter, placeholder:
            scope_.notImplemented(node, "the layout of this type");
    }
}


// The number of bytes of a value of `type`, whose layout the rules know, also
// of a type that no function has values of, such as `void`.
package size_t sizeOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    // The layout is known, so nothing stops at this node.
    const scope_ = Scope.init;
    const layout = layoutOf(elaboration, scope_, NodeIndex.init, type);
    return cast(size_t) layout.size;
}


private Layout ofBasic(in BasicType type) @safe @nogc nothrow pure {
    import snakebite.frontends.rules.types: factsOf;

    final switch (type) with (BasicType) {
        case void_:
            return Layout.of!void;
        case null_:
            return Layout.of!(typeof(null));
        case noreturn_:
            return Layout.of!noreturn;
        case bool_, byte_, ubyte_, short_, ushort_, int_, uint_, long_,
                ulong_, char_, wchar_, dchar_, float_, double_, real_: {
            const facts = type.factsOf;
            return Layout(facts.size, facts.alignment);
        }
    }
}


private Layout ofAggregate(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    if (elaboration.isBeingRead(type))
        scope_.notImplemented(node, "a layout that depends on itself");
    demandFields(elaboration, type);
    if (measure(elaboration, type) != Aggregate.LayoutState.known)
        scope_.notImplemented(node, "the layout of a type that is in itself");
    return elaboration.aggregateOf(type).layout;
}


// Finds the layout of the aggregate `type`, whose fields are known, and what
// follows from it. The result is `known` or `endless`.
package Aggregate.LayoutState measure(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.completeness: demandDeclared;
    import snakebite.native.value: alignUp;
    import std.algorithm.comparison: max;

    const state = elaboration.aggregateOf(type).layoutState;
    if (state == Aggregate.LayoutState.inProgress)
        return Aggregate.LayoutState.endless;
    if (state != Aggregate.LayoutState.unread)
        return state;
    demandDeclared(
        elaboration,
        elaboration.scopeOfDeclared(type),
        elaboration.declaredType(type).node,
        type,
    );

    // The condition of a `static if` can say what the aggregate declares, and
    // it can need the layout itself.
    // `auto`: the fields change it.
    auto isOfFunctions = elaboration.kindOf(type).isClassOrInterface
        || !hasCopyOrMoveConstructor(elaboration, type);
    // `auto`: the fields change it.
    auto hasDestructor =
        declares(elaboration, type, Identifiers.WellKnown.__dtor_);
    // `auto`: the fields change it.
    auto hasPostblit =
        declares(elaboration, type, Identifiers.WellKnown.__postblit_);
    if (elaboration.aggregateOf(type).layoutState
            != Aggregate.LayoutState.unread)
        return elaboration.aggregateOf(type).layoutState;
    elaboration.aggregateOf(type).layoutState =
        Aggregate.LayoutState.inProgress;
    const isUnion = elaboration.kindOf(type) == TypeTable.Kind.union_;
    const node = elaboration.declaredType(type).node;
    const scope_ = elaboration.scopeOfDeclared(type);
    const isObject = elaboration.kindOf(type).isClassOrInterface;
    const start = isObject
        ? layoutOfBase(elaboration, type)
        : Layout(/*size*/ 0, /*alignment*/ 1);
    // Not `auto`, which is `const` here: the fields change both.
    uint alignment = start.alignment;
    // As above.
    ulong end = start.size;
    ulong offsetAfter(in ulong end, in uint alignment) {
        const offset = alignUp(end, alignment);
        // dmd counts the bytes in a `uint`.
        if (offset < end)
            scope_.notImplemented(node, "a layout with so many bytes");
        return offset;
    }
    const isNested = !elaboration.aggregateOf(type).contextFunction.isNone;
    // Not `auto`, which is `const` here: a field can change it.
    bool hasContext = isNested;
    // Not `auto`, as `hasContext`.
    bool canHoldAddress = isNested;
    bool hasFixedField;
    enum fixed = Qualifiers.const_ | Qualifiers.immutable_;
    // Whether a field before the present one is an array whose elements have a
    // destructor and a postblit.
    bool hasArrayToUndo;
    foreach (index; elaboration.aggregateOf(type).indices) {
        const field = elaboration.field(index).type;
        const inner = innermost(elaboration.types, field);
        if (elaboration.kindOf(inner).isAggregate) {
            demandFields(elaboration, inner);
            if (measure(elaboration, inner) != Aggregate.LayoutState.known)
                return elaboration.aggregateOf(type).layoutState =
                    Aggregate.LayoutState.endless;
            const own = &elaboration.aggregateOf(inner);
            // `buildPostBlit` in `clone.d` of dmd makes code that destroys the
            // elements when the copy of this field throws. It takes them as
            // values of the type of this field.
            if (hasArrayToUndo && own.hasPostblit)
                scope_.notImplemented(
                    elaboration.field(index).node,
                    "a field with a postblit after an array of such values",
                );
            hasArrayToUndo = hasArrayToUndo || (inner != field
                && own.hasPostblit && own.hasDestructor);
            hasDestructor = hasDestructor || own.hasDestructor;
            hasPostblit = hasPostblit || own.hasPostblit;
            hasContext = hasContext || own.hasContext;
        }
        const layout = layoutOf(elaboration, scope_, node, field);
        const offset = isUnion ? 0 : offsetAfter(end, layout.alignment);
        elaboration.setFieldOffset(index, offset);
        end = max(end, offset + layout.size);
        alignment = max(alignment, layout.alignment);
        isOfFunctions = isOfFunctions && .isOfFunctions(elaboration, field);
        hasFixedField = hasFixedField || (field.qualifiers & fixed)
            || .hasFixedField(elaboration, field);
        canHoldAddress = canHoldAddress || .canHoldAddress(elaboration, field);
    }
    // `auto`: it gets what was found.
    auto aggregate = &elaboration.aggregateOf(type);
    if (isNested) {
        enum uint contextAlignment = size_t.alignof;
        aggregate.contextOffset = offsetAfter(end, contextAlignment);
        end = aggregate.contextOffset + size_t.sizeof;
        alignment = max(alignment, contextAlignment);
    }
    aggregate.hasContext = hasContext;
    // A struct with no fields has one byte. The fields of a derived class come
    // directly after those of its base class.
    const size = isObject ? end : offsetAfter(max(end, 1), alignment);
    aggregate.layout = Layout(size, alignment);
    // Nothing says which field of a union to copy or to destroy.
    aggregate.isOfFunctions =
        isOfFunctions && !(isUnion && (hasDestructor || hasPostblit));
    aggregate.hasDestructor = hasDestructor;
    aggregate.hasPostblit = hasPostblit;
    aggregate.canHoldAddress = canHoldAddress;
    aggregate.hasFixedField = hasFixedField;
    return aggregate.layoutState = Aggregate.LayoutState.known;
}


// What an object of the class `type` has before the fields of `type` itself.
private Layout layoutOfBase(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.classes: baseOf;

    const base = baseOf(elaboration, type);
    if (!base.isNull)
        return layoutOfObject(elaboration, base.get);
    // The address of the virtual table, and the one of the monitor.
    enum numWords = 2;
    return Layout(numWords * size_t.sizeof, size_t.alignof);
}


// The layout of an object of the class `type`. That of a value of `type` is the
// one of a reference.
package(snakebite.frontends) Layout layoutOfObject(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    const declaration = elaboration.declaredType(type);
    const scope_ = elaboration.scopeOfDeclared(type);
    return ofAggregate(elaboration, scope_, declaration.node, type);
}


// Gives each known field of an object of the class `type` its place.
package void placeFields(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.aggregates: readFields;

    if (readFields(elaboration, type) == Aggregate.State.missing)
        measure(elaboration, type);
    else
        layoutOfObject(elaboration, type);
}


// What the rules know, with the layout, of the struct or the union `type`, or
// of the one that the elements of the static array `type` are. It is null for
// another type. The rules ask this for most values, and most have a basic type,
// so that case has no call.
pragma(inline, true)
package const(Aggregate)* aggregateIn(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    return type.isBasic ? null : aggregateOfElements(elaboration, type);
}


// As `aggregateIn`, for a type that is not basic.
private const(Aggregate)* aggregateOfElements(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    const inner = innermost(elaboration.types, type);
    if (!elaboration.kindOf(inner).isAggregate)
        return null;
    if (elaboration.aggregateOf(inner).layoutState
            != Aggregate.LayoutState.known) {
        demandFields(elaboration, inner);
        measure(elaboration, inner);
    }
    return &elaboration.aggregateOf(inner);
}


// Whether a function gets the address of a value of `type` and not the value.
// This is a struct that is no plain data (`isPOD` in `dsymbolsem.d` of dmd),
// but not an array of such structs.
package bool isPassedInMemory(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    if (type.isBasic || !elaboration.kindOf(type).isAggregate)
        return false;
    const aggregate = aggregateIn(elaboration, type);
    return aggregate.hasPostblit || aggregate.hasDestructor
        || aggregate.hasContext;
}


// `type`, or the type of the elements that are no arrays when it is a static
// array.
package Type innermost(ref TypeTable types, Type type) @safe nothrow pure {
    while (types.kindOf(type) == TypeTable.Kind.staticArray)
        type = types.nextOf(type);
    return type;
}


// Whether a value of `type` can refer to memory.
package(snakebite.frontends) bool canHoldAddress(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic:
            return type.basic == BasicType.null_;
        case enum_:
            return canHoldAddress(elaboration, elaboration.nextOf(type));
        case staticArray: {
            // An array of `void` can have data of each type.
            const next = elaboration.nextOf(type);
            return next.isAny(BasicType.void_)
                || canHoldAddress(elaboration, next);
        }
        case struct_, union_:
            return elaboration.aggregateOf(type).canHoldAddress;
        case pointer, delegate_, dynamicArray, associativeArray, class_,
                interface_, functionLiteral, function_, parameter, placeholder:
            return true;
    }
}


// As above, for each type: `hasPointers` of dmd.
package bool hasPointers(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    const inner = innermost(elaboration.types, type);
    if (elaboration.kindOf(inner).isAggregate) {
        demandFields(elaboration, inner);
        measure(elaboration, inner);
    }
    return canHoldAddress(elaboration, type);
}


// Whether the rules for functions have values of `type`.
package bool isOfFunctions(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.syntax.representation:
        isFloating, isIntegerOrVoid;

    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic:
            return type.basic.isFloating || (type.basic.isIntegerOrVoid
                && !type.isAny(BasicType.void_));
        case pointer, class_:
            return true;
        case dynamicArray: {
            const next = elaboration.nextOf(type);
            // A struct can have a slice of its own type: what else it has
            // decides.
            return next.isAny(BasicType.void_)
                || isBeingMeasured(elaboration, next)
                || isOfFunctions(elaboration, next);
        }
        case staticArray:
            return elaboration.lengthOf(type) != 0
                && isOfFunctions(elaboration, elaboration.nextOf(type));
        case struct_, union_:
            return readFields(elaboration, type) == Aggregate.State.known
                && measure(elaboration, type) == Aggregate.LayoutState.known
                && elaboration.aggregateOf(type).isOfFunctions;
        case enum_:
            return isOfFunctions(elaboration, elaboration.nextOf(type));
        case delegate_, associativeArray, interface_, functionLiteral,
                function_, parameter, placeholder:
            return false;
    }
}


// The construct for which the rules for functions have no values of `type`.
package string missingFor(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    const inner = innermost(elaboration.types, type);
    const kind = elaboration.kindOf(inner);
    if (kind == TypeTable.Kind.enum_)
        return "a value of an `enum` type in a function";
    if (kind == TypeTable.Kind.associativeArray)
        return "a value of an associative array in a function";
    if (kind == TypeTable.Kind.delegate_)
        return "a value of the type of a delegate";
    if (!kind.isAggregate || readFields(elaboration, inner)
            != Aggregate.State.known)
        return valueOfOtherType;
    if (hasCopyOrMoveConstructor(elaboration, inner))
        return "a struct with a copy or a move constructor";
    foreach (index; elaboration.aggregateOf(inner).indices) {
        const field = elaboration.field(index).type;
        if (!isOfFunctions(elaboration, field))
            return missingFor(elaboration, field);
    }
    return "a union of values with a destructor or a postblit";
}


private bool isBeingMeasured(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    return elaboration.kindOf(type).isAggregate
        && elaboration.aggregateOf(type).layoutState
            == Aggregate.LayoutState.inProgress;
}


// The layout of a value of `type` in the function of `scope_`. Most values are
// of a basic type.
pragma(inline, true)
package(snakebite.frontends)
imported!"snakebite.native.value".TypeFacts factsOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Type type,
) {
    import snakebite.frontends.rules.types: factsOf;

    return type.isBasic
        ? type.basic.factsOf
        : factsOfOther(elaboration, scope_, type);
}


private imported!"snakebite.native.value".TypeFacts factsOfOther(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Type type,
) {
    import snakebite.frontends.rules.types: factsOf;
    import snakebite.native.value: arrayValueSize, TypeFacts;

    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic:
            return type.basic.factsOf;
        case pointer, associativeArray, class_, interface_:
            return TypeFacts.pointer;
        case delegate_:
            return TypeFacts.delegateValue;
        case dynamicArray: {
            const element =
                .factsOf(elaboration, scope_, elaboration.nextOf(type));
            const TypeFacts facts = {
                size: arrayValueSize,
                alignment: size_t.alignof,
                isDynamicArray: true,
                elementSize: element.size,
            };
            return facts;
        }
        case staticArray: {
            const element =
                .factsOf(elaboration, scope_, elaboration.nextOf(type));
            const length = cast(size_t) elaboration.lengthOf(type);
            const TypeFacts facts = {
                size: element.size * length,
                alignment: element.alignment,
                canHoldAddress: element.canHoldAddress,
            };
            return facts;
        }
        case struct_, union_: {
            const aggregate = elaboration.aggregateOf(type);
            const TypeFacts facts = {
                size: cast(size_t) aggregate.layout.size,
                alignment: cast(uint) aggregate.layout.alignment,
                canHoldAddress: aggregate.canHoldAddress,
            };
            return facts;
        }
        case enum_:
            return .factsOf(elaboration, scope_, elaboration.nextOf(type));
        case functionLiteral, function_, parameter, placeholder:
            stopAtValue(elaboration, scope_);
    }
}


// Stops at the function of `scope_`, which has a value of a type that the code
// of the functions does not have yet.
package noreturn stopAtValue(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    scope_.notImplemented(
        elaboration.templateOf(scope_.instance).calledWith,
        valueOfOtherType,
    );
}


private enum valueOfOtherType = "a value of this type in a function";


// The layout of what a call gives the parameter of the function of `scope_`:
// the address of the argument for a `ref` one.
package(snakebite.frontends)
imported!"snakebite.native.value".TypeFacts factsOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in DeclaredFunction.Parameter parameter,
) {
    import snakebite.native.value: TypeFacts;

    return parameter.hasAddress
        ? TypeFacts.pointer
        : factsOf(elaboration, scope_, parameter.type);
}
