module snakebite.frontends.rules.properties;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings:
    InstanceIndex, Meaning, TypedValue;
import snakebite.frontends.rules.typetable:
    hasMembers, isAggregate, Type, TypeTable;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: IdentifierNumber, NodeIndex;
import snakebite.frontends.syntax.representation: BasicType;


private alias WellKnown = Identifiers.WellKnown;


// The member `name`, which the node `node` asks for, of `base`.
package Meaning memberNamed(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning base,
    in IdentifierNumber name,
) {
    import snakebite.frontends.rules.plainfunctions: isFunctionSymbol;
    import snakebite.frontends.rules.compiletime: ofSize;
    import snakebite.frontends.rules.names: memberOfModule;

    if (name == WellKnown.mangleof_ && isMangled(base))
        return mangledText(elaboration, scope_, node, base);
    final switch (base.kind) with (Meaning.Kind) {
        case none:
            return Meaning.invalid;
        case type:
            return ofType(elaboration, scope_, node, base.type, name);
        case sequence:
            if (name == WellKnown.length_)
                return ofSize(elaboration, elaboration.itemsOf(base).length);
            // D gives a sequence no size, also when it has one item.
            if (name == WellKnown.sizeof_ || name == WellKnown.alignof_)
                return Meaning.invalid;
            scope_.notImplemented(node, "this property of a sequence");
        case value: {
            if (!isOfType(name))
                scope_.notImplemented(
                    node,
                    "a member of a value at compile time",
                );
            const type = elaboration.valueOf(base).type;
            const isOfValue = name == WellKnown.length_
                && elaboration.kindOf(type) != TypeTable.Kind.staticArray;
            if (isOfValue)
                scope_.notImplemented(node, "a length at compile time");
            return ofType(elaboration, scope_, node, type, name);
        }
        case symbol:
            // D can call a function with no `()`, and gives each template a
            // name.
            const isHard = isTextOf(name)
                || isFunctionSymbol(elaboration, base)
                || elaboration.isImportedTwice(base);
            if (isHard)
                scope_.notImplemented(node, "a member of a template");
            return Meaning.invalid;
        case container:
            return memberOfInstance(
                elaboration,
                scope_,
                node,
                base.instance,
                name,
            );
        case field:
            return ofField(elaboration, scope_, node, base, name);
        case module_:
            return memberOfModule(elaboration, scope_, node, base, name);
        case function_, local, runtime, runtimeSlice, uniqueRuntime,
                runtimeOfEnum, variable:
            scope_.notImplemented(
                node,
                "a member of a value that only the program knows",
            );
    }
}


// Whether `.mangleof` of `base` is a text that this frontend has.
package bool isMangled(in Meaning base) @safe @nogc nothrow pure {
    return base.isSymbol || base.isFunction || base.isType;
}


// The value of `a.mangleof` at `node`, where `base` is what `a` means.
private Meaning mangledText(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning base,
) {
    import snakebite.frontends.rules.mangling: mangledMeaning;
    import snakebite.frontends.rules.strings: textMeaning;

    const text = mangledMeaning(elaboration, scope_, node, base);
    return text is null ? Meaning.invalid : textMeaning(elaboration, text);
}


// The `member` that the node `node` asks for, which is invalid when there is
// none.
private Meaning demanded(
    in Scope scope_,
    in NodeIndex node,
    in Meaning member,
) @safe {
    import snakebite.frontends.rules.elaboration: orderOfAnalysis;

    if (member == Meaning.inProgress)
        scope_.notImplemented(node, orderOfAnalysis);
    return member == Meaning.unset ? Meaning.invalid : member;
}


// The member `name`, which the node `node` asks for, of the field `field`.
private Meaning ofField(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning field,
    in IdentifierNumber name,
) {
    import snakebite.frontends.rules.aggregates: typeOfField;
    import snakebite.frontends.rules.compiletime: ofSize;
    import snakebite.frontends.rules.completeness: demandComplete;
    import snakebite.frontends.rules.layouts: layoutOf;
    import snakebite.frontends.rules.nesting: countSizesIn;

    if (name == WellKnown.offsetof_) {
        const owner = elaboration.field(field.field).owner;
        demandComplete(elaboration, scope_, node, owner);
        // The layout gives each field its offset.
        layoutOf(elaboration, scope_, node, owner);
        countSizesIn(elaboration, owner);
        return ofSize(elaboration, elaboration.field(field.field).offset);
    }
    // `S.a`, with no value that has the field: only its type counts.
    const type = typeOfField(elaboration, field);
    const member = ofType(elaboration, scope_, node, type, name);
    const isKnown = isOfType(name) || member.isField
        || (member.isValue && name == WellKnown.length_);
    if (!isKnown)
        scope_.notImplemented(node, "a member of a field with no `this`");
    return member;
}


// The member `name`, which the node `node` asks for, of the instance `index`.
private Meaning memberOfInstance(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in InstanceIndex index,
    in IdentifierNumber name,
) {
    import snakebite.frontends.rules.names: declaredIn;

    if (isOfType(name))
        return Meaning.invalid;
    if (isOfEachType(name))
        scope_.notImplemented(node, "this property of an instance");
    return demanded(
        scope_,
        node,
        declaredIn(elaboration, scope_, node, index, name),
    );
}


// Whether the property `name` of a value comes from the type of the value
// alone.
package bool isOfType(in IdentifierNumber name) @safe @nogc nothrow pure {
    return name == WellKnown.sizeof_ || name == WellKnown.alignof_
        || name == WellKnown.init_;
}


// As `isOfType`, for a value that is a number.
package bool isOfNumber(in IdentifierNumber name) @safe @nogc nothrow pure {
    // The names of the source are not a closed set.
    switch (name.value) with (WellKnown) {
        case min_.value, max_.value, min_normal_.value, nan_.value,
                infinity_.value, epsilon_.value, dig_.value, mant_dig_.value,
                max_10_exp_.value, max_exp_.value, min_10_exp_.value,
                min_exp_.value:
            return true;
        default:
            return false;
    }
}


package Meaning ofType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
    in IdentifierNumber name,
) {
    import snakebite.frontends.rules.aggregates:
        checkGenerated, checkInitial, fieldsOf, forwardedMemberOf, memberOf;
    import snakebite.frontends.rules.compiletime: ofSize;
    import snakebite.frontends.rules.completeness:
        demandComplete, demandDeclared;
    static import snakebite.frontends.rules.enums;
    import snakebite.frontends.rules.layouts: layoutOf;
    import snakebite.frontends.syntax.representation:
        isFloating, isRealFloating;
    import snakebite.frontends.rules.nesting: countSize;
    import snakebite.frontends.rules.strings: textMeaning;
    import snakebite.frontends.rules.typenames: nameOf;

    const kind = elaboration.kindOf(type);
    if (kind.hasMembers)
        demandDeclared(elaboration, scope_, node, type);
    if (kind == TypeTable.Kind.enum_) {
        const member = snakebite.frontends.rules.enums
            .memberOf(elaboration, type, name);
        if (member != Meaning.unset)
            return member;
        if (name == WellKnown.min_ || name == WellKnown.max_)
            return snakebite.frontends.rules.enums.limitOf(
                elaboration,
                type,
                /*isGreatest*/ name == WellKnown.max_,
            );
    }
    if (kind.hasMembers) {
        const member = memberOf(elaboration, type, name, scope_, node);
        if (kind.isAggregate)
            checkGenerated(
                elaboration,
                type,
                name,
                scope_,
                node,
                /*isDeclared*/ member != Meaning.unset,
            );
        if (member.isField)
            return Meaning(member.field, type.qualifiers);
        if (member != Meaning.unset)
            return member;
    }
    if (kind == TypeTable.Kind.pointer && !isOfEachType(name)) {
        const next = elaboration.nextOf(type);
        if (mayHaveMember(elaboration, scope_, node, next, name))
            scope_.notImplemented(node, "a member through a pointer");
        return Meaning.invalid;
    }

    // The names of the source are not a closed set.
    if (isOfType(name))
        countSize(elaboration, scope_, node, type);
    if (name == WellKnown.sizeof_ || name == WellKnown.alignof_)
        demandComplete(elaboration, scope_, node, type);
    switch (name.value) with (WellKnown) {
        case init_.value:
            // dmd refuses it for the name of some of the literals only.
            if (kind == TypeTable.Kind.functionLiteral)
                scope_.notImplemented(node, "`.init` of a function literal");
            checkInitial(elaboration, scope_, node, type);
            return initialValue(elaboration, type);
        case sizeof_.value: {
            const layout = layoutOf(elaboration, scope_, node, type);
            return ofSize(elaboration, layout.size);
        }
        case alignof_.value: {
            const layout = layoutOf(elaboration, scope_, node, type);
            return ofSize(elaboration, layout.alignment);
        }
        case length_.value:
            return kind == TypeTable.Kind.staticArray
                ? ofSize(elaboration, elaboration.lengthOf(type))
                : Meaning.invalid;
        case min_.value, max_.value: {
            if (type.isBasic && type.basic.isRealFloating)
                return floatingProperty(elaboration, type, name);
            if (type.isBasic && type.basic.isFloating) {
                // `min` is one of integers only.
                if (name == min_)
                    return Meaning.invalid;
                break;
            }
            const hasLimits = type.isBasic && type.basic >= BasicType.bool_
                && type.basic <= BasicType.dchar_;
            if (!hasLimits)
                break;
            const limits = limitsOf(type.basic);
            return elaboration.ofValue(
                TypedValue(type, name == max_ ? limits.greatest : limits.least),
            );
        }
        case min_normal_.value, nan_.value, infinity_.value, epsilon_.value,
                re_.value, im_.value:
            // An enum has the ones of the type of its values.
            if (kind == TypeTable.Kind.enum_)
                return ofType(
                    elaboration,
                    scope_,
                    node,
                    elaboration.nextOf(type),
                    name,
                );
            if (type.isBasic && !type.basic.isFloating)
                return Meaning.invalid;
            if (type.isBasic && type.basic.isRealFloating
                    && name != re_ && name != im_)
                return floatingProperty(elaboration, type, name);
            break;
        case dig_.value, mant_dig_.value, max_10_exp_.value, max_exp_.value,
                min_10_exp_.value, min_exp_.value:
            // An enum has the ones of the type of its values.
            if (kind == TypeTable.Kind.enum_)
                return ofType(
                    elaboration,
                    scope_,
                    node,
                    elaboration.nextOf(type),
                    name,
                );
            if (type.isBasic && !type.basic.isFloating)
                return Meaning.invalid;
            if (type.isBasic)
                return floatingIntegerProperty(elaboration, type.basic, name);
            break;
        case ptr_.value, dup_.value, idup_.value, keys_.value,
                values_.value:
            if (type.isBasic)
                return Meaning.invalid;
            break;
        case tupleof_.value:
            if (kind.hasMembers)
                return fieldsOf(elaboration, scope_, node, type);
            if (type.isBasic)
                return Meaning.invalid;
            break;
        case stringof_.value:
            return textMeaning(
                elaboration,
                nameOf(elaboration, scope_, node, type),
            );
        case mangleof_.value, offsetof_.value, classinfo_.value:
            break;
        default: {
            const forwarded = forwardedMemberOf(
                elaboration, type, name, scope_, node,
            );
            if (forwarded.meaning.isField)
                return Meaning(
                    forwarded.meaning.field, forwarded.receiverType.qualifiers,
                );
            return forwarded.meaning == Meaning.unset
                ? Meaning.invalid
                : forwarded.meaning;
        }
    }
    scope_.notImplemented(node, "this property of a type");
}


// The property `name` of the real floating point type `type`.
private Meaning floatingProperty(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in IdentifierNumber name,
) {
    import snakebite.frontends.rules.floating: withFloating;

    return withFloating!((zero) {
        import snakebite.frontends.rules.checking: ofValue;
        import snakebite.frontends.rules.floating: floatingConstant;

        alias T = typeof(zero);
        Meaning floating(in real value) {
            return ofValue(
                elaboration,
                floatingConstant(elaboration, value, type),
            );
        }
        switch (name.value) with (WellKnown) {
            case max_.value: return floating(T.max);
            case min_normal_.value: return floating(T.min_normal);
            case nan_.value: return floating(T.nan);
            case infinity_.value: return floating(T.infinity);
            case epsilon_.value: return floating(T.epsilon);
            // `min` is one of integers only.
            default: return Meaning.invalid;
        }
    })(type.basic);
}


// The integer property `name` of the floating point type `type`.
private Meaning floatingIntegerProperty(Lookup)(
    ref Elaboration!Lookup elaboration,
    in BasicType type,
    in IdentifierNumber name,
) {
    import snakebite.frontends.rules.floating: withFloating;
    import snakebite.frontends.rules.types: realPartOf;

    return withFloating!((zero) {
        alias T = typeof(zero);
        Meaning integer(in int value) {
            return elaboration
                .ofValue(TypedValue(Type(BasicType.int_), value));
        }
        switch (name.value) with (WellKnown) {
            case dig_.value: return integer(T.dig);
            case mant_dig_.value: return integer(T.mant_dig);
            case max_10_exp_.value: return integer(T.max_10_exp);
            case max_exp_.value: return integer(T.max_exp);
            case min_10_exp_.value: return integer(T.min_10_exp);
            case min_exp_.value: return integer(T.min_exp);
            default: return Meaning.invalid;
        }
    })(type.realPartOf);
}


// Whether a value of `type` may have a member with the name `name`. D looks
// for a member of a pointer in the value that it points to, but through one
// pointer only.
private bool mayHaveMember(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
    in IdentifierNumber name,
) {
    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case pointer:
            return false;
        case functionLiteral, function_, parameter, placeholder:
            return true;
        case enum_: {
            const values = elaboration.valuesOf(type);
            return ofType(elaboration, scope_, node, type, name).isValid
                || mayHaveMember(elaboration, scope_, node, values, name);
        }
        case basic, delegate_, struct_, union_, class_, interface_:
            return ofType(elaboration, scope_, node, type, name).isValid;
        case dynamicArray, staticArray, associativeArray:
            // The type can have no length, but its value has one.
            return name == WellKnown.length_
                || ofType(elaboration, scope_, node, type, name).isValid;
    }
}


// Whether each type has a property with the name `name`, or none has.
package bool isOfEachType(in IdentifierNumber name)
    @safe @nogc nothrow pure
{
    return name == WellKnown.init_ || name == WellKnown.sizeof_
        || name == WellKnown.alignof_ || name == WellKnown.offsetof_
        || name == WellKnown.mangleof_ || name == WellKnown.stringof_;
}


// The properties that no member of a struct, a union or an enum can have the
// name of.
package immutable IdentifierNumber[3] namesOfNoMember = [
    WellKnown.sizeof_,
    WellKnown.alignof_,
    WellKnown.mangleof_,
];


// Whether the property `name` is a text that D makes from its base, which it
// does not run or call.
package bool isTextOf(in IdentifierNumber name) @safe @nogc nothrow pure {
    return name == WellKnown.mangleof_ || name == WellKnown.stringof_;
}


// The value `type.init`.
package Meaning initialValue(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.enums: firstValueOf;

    // `void` has no values.
    if (type.isAny(BasicType.void_))
        return Meaning.invalid;
    if (elaboration.kindOf(type) != TypeTable.Kind.enum_)
        return elaboration.ofValue(TypedValue(type, initialBits(type)));
    const first = firstValueOf(elaboration, type);
    return first.isValue
        ? elaboration.ofValue(TypedValue(type, elaboration.valueOf(first).bits))
        : first;
}


// The bits of the initial value of `type`. Those of a type that is not an
// integer are never read.
package ulong initialBits(in Type type) @safe @nogc nothrow pure {
    if (type.isAny(BasicType.char_))
        return char.init;
    if (type.isAny(BasicType.wchar_))
        return wchar.init;
    return type.isAny(BasicType.dchar_) ? dchar.init : 0;
}


// The bits of the least and the greatest value of a type.
package struct Limits {
    package ulong least;
    package ulong greatest;
}


package Limits limitsOf(in BasicType type) @safe @nogc nothrow pure {
    import core.stdc.limits: CHAR_BIT;
    import snakebite.frontends.rules.types: factsOf;

    if (type == BasicType.bool_)
        return Limits(bool.min, bool.max);
    if (type == BasicType.dchar_)
        return Limits(dchar.min, dchar.max);
    const facts = type.factsOf;
    const numUnusedBits = CHAR_BIT * (ulong.sizeof - facts.size);
    if (facts.isUnsigned)
        return Limits(ulong.min, ulong.max >> numUnusedBits);
    return Limits(long.min >> numUnusedBits, long.max >> numUnusedBits);
}
