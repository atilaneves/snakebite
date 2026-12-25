module snakebite.frontends.rules.layouts;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.functions: DeclaredFunction;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: BasicType;


// The size and the alignment of the values of a type, in bytes.
package struct Layout {
    package ulong size;
    package uint alignment;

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
        case pointer:
            return Layout.of!(void*);
        case dynamicArray:
            return Layout.of!(void[]);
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
        case functionLiteral, placeholder:
            scope_.notImplemented(node, "the layout of this type");
    }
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
    in Type aggregate,
) {
    import snakebite.frontends.rules.aggregates: fieldTypes, isInItself;
    import snakebite.native.value: alignUp;
    import std.algorithm.comparison: max;

    if (elaboration.isBeingRead(aggregate))
        scope_.notImplemented(node, "a layout that depends on itself");
    elaboration.setBeingRead(aggregate, /*isBeingRead*/ true);
    scope(exit) elaboration.setBeingRead(aggregate, /*isBeingRead*/ false);
    if (isInItself(elaboration, aggregate))
        scope_.notImplemented(node, "the layout of a type that is in itself");

    ulong offsetAfter(in ulong end, in uint alignment) {
        const offset = alignUp(end, alignment);
        // dmd counts the bytes in a `uint`.
        if (offset < end)
            scope_.notImplemented(node, "a layout with so many bytes");
        return offset;
    }

    const isUnion = elaboration.kindOf(aggregate) == TypeTable.Kind.union_;
    // An aggregate with no fields has one byte. `auto`: the fields change it.
    auto alignment = 1U;
    ulong end;
    foreach (type; fieldTypes(elaboration, aggregate)) {
        const field = layoutOf(elaboration, scope_, node, type);
        const offset = isUnion ? 0 : offsetAfter(end, field.alignment);
        end = max(end, offset + field.size);
        alignment = max(alignment, field.alignment);
    }
    return Layout(offsetAfter(max(end, 1), alignment), alignment);
}


// The layout of a value of `type` in the function of `scope_`.
package(snakebite.frontends)
imported!"snakebite.native.value".TypeFacts factsOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Type type,
) {
    import snakebite.frontends.rules.types: factsOf;
    import snakebite.native.value: arrayValueSize, TypeFacts;

    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic:
            return type.basic.factsOf;
        case pointer:
            return TypeFacts.pointer;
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
            const TypeFacts facts = {
                size: element.size * cast(size_t) elaboration.lengthOf(type),
                alignment: element.alignment,
                canHoldAddress: element.canHoldAddress,
            };
            return facts;
        }
        case associativeArray, enum_, struct_, union_, functionLiteral,
                placeholder:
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
        "a value of this type in a function",
    );
}


// The layout of what a call gives the parameter of the function of `scope_`:
// the address of the argument for a `ref` one.
package(snakebite.frontends)
imported!"snakebite.native.value".TypeFacts factsOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in DeclaredFunction.Parameter parameter,
) {
    import snakebite.native.value: TypeFacts;

    return parameter.isRef
        ? TypeFacts.pointer
        : factsOf(elaboration, scope_, parameter.type);
}
