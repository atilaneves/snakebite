module snakebite.frontends.rules.typeconversions;


private:


import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.typetable: isClassOrInterface, Type, TypeTable;
import snakebite.frontends.syntax.representation:
    BasicType, isFloating, Passing, Qualifiers, Safety;


// How well a type or an argument goes where another one is asked for, from
// the worst to the best.
package enum Match : ubyte {
    none,
    // An implicit conversion or none: the value of the argument decides, and
    // not only its type.
    possible,
    // As `possible`, but the value can also match as `qualifies`: `null` can
    // become `immutable`.
    possiblyQualifies,
    // An implicit conversion.
    converts,
    // The same type but for its qualifiers.
    qualifies,
    exact,
}


// Whether `to` is the const form of the whole type `from`.
package bool isConstForm(ref TypeTable types, in Type from, in Type to)
    @safe nothrow pure
{
    // DMD can replace the outer immutable qualifier when it adds const.
    const source = from.qualifiers == Qualifiers.immutable_
        ? from.unqualified
        : from;
    return types.qualified(source, Qualifiers.const_) == to;
}


// What D sees at the top of the expression after a cast.
package enum CastForm {
    unchanged,
    generatedComma,
    removedWhenFolded,
    retained,
}


package imported!"snakebite.frontends.rules.typeconversions".CastForm castForm(
    ref imported!"snakebite.frontends.rules.typetable".TypeTable types,
    in imported!"snakebite.frontends.rules.typetable".Type from,
    in imported!"snakebite.frontends.rules.typetable".Type to,
    in bool isImplicit,
) {
    if (from == to)
        return CastForm.unchanged;
    // DMD appends the destination's initial value to a non-returning cast.
    if (from.isAny(BasicType.noreturn_))
        return CastForm.generatedComma;
    const fromValues = types.valuesOf(from);
    const toValues = types.valuesOf(to);
    const isObject = types.kindOf(from).isClassOrInterface;
    if (fromValues == toValues
            || ((isImplicit || !isObject) && isConstForm(types, from, to)))
        return CastForm.unchanged;
    if (fromValues.unqualified == toValues.unqualified
            || (isObject && types.kindOf(to).isClassOrInterface))
        return CastForm.removedWhenFolded;
    return CastForm.retained;
}


// How well D converts a value of the type `from` to `to` with no cast, when
// nothing is known of the value.
package Match conversionOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type from,
    in Type to,
) {
    import snakebite.frontends.rules.aggregates: AliasUse, eachAliasThisField;
    import snakebite.frontends.rules.meanings: FieldIndex;

    const ordinary = ordinaryConversionOf(elaboration, from, to);
    if (ordinary != Match.none)
        return ordinary;
    eachAliasThisField(
        elaboration,
        from,
        AliasUse.conversion,
        (in Type type, in FieldIndex[] fields) {
            if (ordinaryConversionOf(elaboration, type, to) != Match.none)
                elaboration.notImplementedAt(
                    from, "a conversion through `alias this`",
                );
            return true;
        },
    );
    return ordinary;
}


private Match ordinaryConversionOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type from,
    in Type to,
) {
    if (from == to)
        return Match.exact;
    final switch (elaboration.kindOf(from)) with (TypeTable.Kind) {
        case basic:
            return ofBasic(elaboration, from, to);
        case enum_: {
            if (from.unqualified == to.unqualified)
                return Match.qualifies;
            const base = elaboration.nextOf(from);
            return conversionOf(elaboration, base, to) == Match.none
                ? Match.none
                : Match.converts;
        }
        case pointer, dynamicArray:
            return ofSlice(elaboration, from, to);
        case delegate_:
            return ofDelegate(elaboration, from, to);
        case staticArray:
            return ofStaticArray(elaboration, from, to);
        case associativeArray:
            return ofAssociativeArray(elaboration, from, to);
        case struct_, union_:
            return ofAggregate(elaboration, from, to);
        case class_, interface_:
            return ofClass(elaboration, from, to);
        case functionLiteral, function_, parameter, placeholder:
            return from.unqualified == to.unqualified
                ? Match.qualifies
                : Match.none;
    }
}


private Match ofBasic(ref TypeTable types, in Type from, in Type to)
    @safe nothrow pure
{
    import snakebite.frontends.rules.types: factsOf;

    if (from.basic == BasicType.noreturn_)
        return to.isAny(BasicType.noreturn_) ? Match.qualifies : Match.converts;
    if (from.basic == BasicType.null_)
        return ofNull(types, to);
    if (from.unqualified == to.unqualified) {
        const isSharedChanged =
            (from.qualifiers ^ to.qualifiers) & Qualifiers.shared_;
        return isSharedChanged && !canQualify(from.qualifiers, to.qualifiers)
            ? Match.converts
            : Match.qualifies;
    }
    if (!to.isBasic || !from.basic.isArithmetic || !to.basic.isArithmetic
            || to.basic == BasicType.bool_)
        return Match.none;
    if (to.basic.isFloating)
        return Match.converts;
    if (from.basic.isFloating)
        return Match.none;
    const fits = from.basic.factsOf.size <= to.basic.factsOf.size;
    return fits ? Match.converts : Match.none;
}


private Match ofNull(ref TypeTable types, in Type to) @safe nothrow pure {
    final switch (types.kindOf(to)) with (TypeTable.Kind) {
        case pointer, delegate_, dynamicArray, associativeArray, class_,
                interface_:
            return Match.qualifies;
        case enum_:
            return ofNull(types, types.nextOf(to));
        case basic:
            return to.isAny(BasicType.null_) ? Match.qualifies : Match.none;
        case staticArray, struct_, union_, functionLiteral, function_,
                parameter, placeholder:
            return Match.none;
    }
}


// `type` with no qualifier in any part of it.
package Type withNoQualifiers(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    enum all = cast(Qualifiers) (Qualifiers.const_ | Qualifiers.immutable_
        | Qualifiers.shared_ | Qualifiers.inout_);
    return elaboration.without(type, all);
}


// Whether the type is `bool`, or the one of a character or a number.
package bool isArithmetic(in BasicType type) @safe @nogc nothrow pure {
    return type >= BasicType.bool_ && type <= BasicType.real_;
}


// The conversion of a pointer or of a slice.
private Match ofSlice(Lookup)(
    ref Elaboration!Lookup types,
    in Type from,
    in Type to,
) {
    import std.algorithm.comparison: min;

    if (types.kindOf(from) != types.kindOf(to))
        return Match.none;
    const next = types.nextOf(from);
    const target = types.nextOf(to);
    if (types.kindOf(next) == TypeTable.Kind.function_)
        return ofFunction(types, next, target);
    // dmd looks at the qualifiers behind a pointer only for `void*`: a pointer
    // to an associative array can lose them.
    const isCompared = target.isAny(BasicType.void_)
        || types.kindOf(from) == TypeTable.Kind.dynamicArray;
    if (isCompared && !canQualify(next.qualifiers, target.qualifiers))
        return Match.none;
    if (target.isAny(BasicType.void_))
        return next.isAny(BasicType.void_) ? Match.qualifies : Match.converts;
    const match = constantConversion(types, next, target);
    return min(match, Match.qualifies);
}


// The conversion of a pointer to a function of the type `from`:
// `implicitPointerConv` of dmd.
private Match ofFunction(Lookup)(
    ref Elaboration!Lookup types,
    in Type from,
    in Type to,
) {
    if (from == to)
        return Match.qualifies;
    if (to.isAny(BasicType.void_))
        return Match.converts;
    return types.kindOf(to) == TypeTable.Kind.function_
            && isCovariant(types, from, to)
        ? Match.converts
        : Match.none;
}


// The conversion of a delegate: `visitDelegate` in `dcast.d` of dmd. One that
// has only other qualifiers matches no better than another one.
private Match ofDelegate(Lookup)(
    ref Elaboration!Lookup types,
    in Type from,
    in Type to,
) {
    if (types.kindOf(to) != TypeTable.Kind.delegate_)
        return Match.none;
    const match = ofFunction(types, types.nextOf(from), types.nextOf(to));
    return match == Match.none ? Match.none : Match.converts;
}


// Whether a function of the type `from` can take the place of one of the type
// `to`: `covariant` of dmd.
private bool isCovariant(Lookup)(
    ref Elaboration!Lookup types,
    in Type from,
    in Type to,
) {
    const own = types.useOf(from);
    const wanted = types.useOf(to);
    const keepsPromises = own.isPure >= wanted.isPure
        && own.isNothrow >= wanted.isNothrow && own.isNogc >= wanted.isNogc
        && (own.safety != Safety.inferred || wanted.safety == Safety.inferred);
    const isAlike = own.linkage == wanted.linkage && own.isRef == wanted.isRef
        && own.extraArguments == wanted.extraArguments;
    // The function can promise more of the context than what is asked for.
    if (!isAlike || !keepsPromises
            || !canQualify(wanted.qualifiers, own.qualifiers))
        return false;
    // `auto`: each loses the parameters that are done.
    auto parameters = types.parameterTypes(from);
    auto others = types.parameterTypes(to);
    for (; !parameters.empty && !others.empty;
            parameters.popFront, others.popFront) {
        const one = parameters.front;
        const other = others.front;
        if (!isCovariantPart(types, other.type, one.type))
            return false;
        if (!isCovariantPassing(one.passing, other.passing, own.isRef)) {
            // One that dmd found a `scope` for is another one for dmd.
            if (other.passing.storage.isScope && !one.passing.storage.isScope)
                types.stopAtInferred(from);
            return false;
        }
    }
    return parameters.empty && others.empty
        && isCovariantResult(types, types.nextOf(from), types.nextOf(to));
}


// Whether a parameter that is passed as `own` can take the place of one that is
// passed as `wanted`: `isCovariant` of `Parameter` in dmd. `returnsRef` is for
// the function that has them.
private bool isCovariantPassing(
    in Passing own,
    in Passing wanted,
    in bool returnsRef,
) @safe @nogc nothrow pure {
    if (own.isRef != wanted.isRef || own.storage.isOut != wanted.storage.isOut
            || own.storage.isLazy != wanted.storage.isLazy)
        return false;
    static bool isScope(in Passing passing) {
        // A `return` of the value of a parameter is also a `scope`.
        return passing.storage.isScope
            || (passing.storage.isReturn && !passing.isRef);
    }

    const isReturn = own.storage.isReturn;
    const isReturnWanted = wanted.storage.isReturn;
    const isScopeWanted = isScope(wanted);
    if (isScope(own) == isScopeWanted && isReturn == isReturnWanted)
        return true;
    // The address goes nowhere.
    if (isScope(own) && !isReturn)
        return true;
    if (!own.isRef)
        return isReturn && !isScopeWanted;
    // Here the address of the argument can go out, or what is in it.
    if (!isScope(own))
        return !isReturn && isReturnWanted && !isScopeWanted;
    return !isScopeWanted && (isReturnWanted || !returnsRef);
}


private bool isCovariantResult(Lookup)(
    ref Elaboration!Lookup types,
    in Type from,
    in Type to,
) {
    if (from.isAny(BasicType.noreturn_))
        return true;
    if (from.isAny(BasicType.null_))
        return to.isAny(BasicType.null_)
            || types.kindOf(to) == TypeTable.Kind.pointer
            || types.kindOf(to).isClassOrInterface;
    if (types.kindOf(from).isClassOrInterface)
        return ofClass(types, from, to) != Match.none;
    // Of two basic types, only one that has other qualifiers converts.
    return isCovariantPart(types, from, to)
        || (types.kindOf(from) == types.kindOf(to)
            && from.unqualified == to.unqualified
            && canQualify(from.qualifiers, to.qualifiers));
}


private bool isCovariantPart(Lookup)(
    ref Elaboration!Lookup types,
    in Type from,
    in Type to,
) {
    if (from == to)
        return true;
    final switch (types.kindOf(from)) with (TypeTable.Kind) {
        case pointer, dynamicArray:
            return ofSlice(types, from, to) != Match.none;
        case delegate_:
            return ofDelegate(types, from, to) != Match.none;
        // For a class, the place of a reference: dmd compares only the class.
        case struct_, union_, class_, interface_:
            return from.unqualified == to.unqualified
                && canQualify(from.qualifiers, to.qualifiers);
        case basic, enum_, staticArray, associativeArray, functionLiteral,
                function_, parameter, placeholder:
            return false;
    }
}


private Match ofAssociativeArray(Lookup)(
    ref Elaboration!Lookup types,
    in Type from,
    in Type to,
) {
    if (types.kindOf(to) != TypeTable.Kind.associativeArray)
        return Match.none;
    const value = types.nextOf(from);
    const targetValue = types.nextOf(to);
    const key = types.keyOf(from);
    const targetKey = types.keyOf(to);
    const converts = canQualify(value.qualifiers, targetValue.qualifiers)
        && canQualify(key.qualifiers, targetKey.qualifiers)
        && constantConversion(types, value, targetValue) != Match.none
        && constantConversion(types, key, targetKey) != Match.none
        && canQualify(from.qualifiers, to.qualifiers);
    return converts ? Match.qualifies : Match.none;
}


private Match ofStaticArray(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type from,
    in Type to,
) {
    const next = elaboration.nextOf(from);
    const kind = elaboration.kindOf(to);
    if (kind == TypeTable.Kind.staticArray) {
        if (elaboration.lengthOf(from) != elaboration.lengthOf(to))
            return Match.none;
        const target = elaboration.nextOf(to);
        const match = conversionOf(elaboration, next, target);
        // The elements are copies, so objects can become ones of a base class.
        // dmd does not permit that for an interface.
        const isOfBase = match == Match.converts
            && elaboration.kindOf(next).isClassOrInterface
            && elaboration.kindOf(target) == TypeTable.Kind.class_;
        if (isOfBase)
            return match;
        return match >= Match.qualifies ? Match.qualifies : Match.none;
    }
    if (kind != TypeTable.Kind.dynamicArray)
        return Match.none;
    const target = elaboration.nextOf(to);
    if (!canQualify(next.qualifiers, target.qualifiers))
        return Match.none;
    const converts = target.isAny(BasicType.void_)
        || constantConversion(elaboration, next, target) != Match.none;
    return converts ? Match.converts : Match.none;
}


// A struct with other qualifiers is a copy, so each of its fields has to
// convert.
private Match ofAggregate(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type from,
    in Type to,
) {
    import snakebite.frontends.rules.aggregates: Aggregate, demandFields;
    import snakebite.frontends.rules.layouts: measure;
    import std.algorithm.comparison: min;

    if (from.unqualified != to.unqualified) {
        // An `alias this` can convert it.
        demandFields(elaboration, from);
        return Match.none;
    }
    if (canQualify(from.qualifiers, to.qualifiers))
        return Match.qualifies;
    const aggregate = demandFields(elaboration, from);
    if (measure(elaboration, from) == Aggregate.LayoutState.endless)
        return Match.none;
    // The context is a pointer to what is not `const`.
    if (!aggregate.contextFunction.isNone)
        return Match.none;
    const isUnion = elaboration.kindOf(from) == TypeTable.Kind.union_;
    // `auto`: each field can make it worse.
    auto result = Match.qualifies;
    foreach (index; aggregate.indices) {
        const field = elaboration.field(index).type;
        const source = elaboration.qualified(field, from.qualifiers);
        const target = elaboration.qualified(field, to.qualifiers);
        result = min(result, conversionOf(elaboration, source, target));
        // dmd does not look at a field with the offset of the one before it.
        if (isUnion || result == Match.none)
            break;
    }
    return result;
}


// The conversion of a reference to an object: to one of the same class, or of a
// base class.
private Match ofClass(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type from,
    in Type to,
) {
    import snakebite.frontends.rules.classes: isSameOrBase;

    if (!elaboration.kindOf(to).isClassOrInterface
            || !canQualify(from.qualifiers, to.qualifiers))
        return Match.none;
    if (from.unqualified == to.unqualified)
        return Match.qualifies;
    return isSameOrBase(elaboration, to, from) ? Match.converts : Match.none;
}


// The conversion of what is behind a pointer: only qualifiers can change, and
// they can change at one more level only when the level above is `const`. A
// reference to an object can also become one to a base class that nothing can
// change through it.
private Match constantConversion(Lookup)(
    ref Elaboration!Lookup types,
    in Type from,
    in Type to,
) {
    import snakebite.frontends.rules.classes: isSameOrBase;
    import std.algorithm.comparison: min;

    if (from == to)
        return Match.exact;
    // dmd converts it to each type here too.
    if (from.isAny(BasicType.noreturn_))
        return ofBasic(types, from, to);
    if (types.kindOf(from) != types.kindOf(to))
        return Match.none;
    // dmd compares only the values and the keys of an associative array.
    if (types.kindOf(from) != TypeTable.Kind.associativeArray
            && !canQualify(from.qualifiers, to.qualifiers))
        return Match.none;
    final switch (types.kindOf(from)) with (TypeTable.Kind) {
        case basic, enum_, struct_, union_, interface_, functionLiteral,
                function_, parameter, placeholder:
            return from.unqualified == to.unqualified
                ? Match.qualifies
                : Match.none;
        case delegate_: {
            const source = types.nextOf(from);
            const target = types.nextOf(to);
            if (source == target)
                return Match.qualifies;
            return to.qualifiers & Qualifiers.const_
                ? constantDelegateSignature(types, source, target)
                : Match.none;
        }
        case class_: {
            if (from.unqualified == to.unqualified)
                return Match.qualifies;
            enum fixed = Qualifiers.const_ | Qualifiers.immutable_;
            return (to.qualifiers & fixed) && isSameOrBase(types, to, from)
                ? Match.converts
                : Match.none;
        }
        case associativeArray: {
            const values = constantConversion(
                types,
                types.nextOf(from),
                types.nextOf(to),
            );
            const keys =
                constantConversion(types, types.keyOf(from), types.keyOf(to));
            return min(values, keys);
        }
        case staticArray:
            if (types.lengthOf(from) != types.lengthOf(to))
                return Match.none;
            goto case;
        case pointer, dynamicArray: {
            const next = types.nextOf(from);
            const target = types.nextOf(to);
            if (next == target)
                return Match.qualifies;
            const canConvert = (to.qualifiers & Qualifiers.const_)
                && next.isAny(BasicType.noreturn_)
                    == target.isAny(BasicType.noreturn_);
            return canConvert
                ? constantConversion(types, next, target)
                : Match.none;
        }
    }
}


// The constant conversion of the signature inside a delegate. D checks the
// function's attributes and return type here, as in constConv of TypeFunction.
private Match constantDelegateSignature(Lookup)(
    ref Elaboration!Lookup types,
    in Type from,
    in Type to,
) {
    const source = types.useOf(from);
    const target = types.useOf(to);
    if (!canQualify(from.qualifiers, to.qualifiers)
            || source.safety != target.safety || source.isPure != target.isPure
            || source.isNothrow != target.isNothrow
            || source.isNogc != target.isNogc)
        return Match.none;
    const result = types.nextOf(from);
    const wanted = types.nextOf(to);
    if (result == wanted)
        return Match.qualifies;
    return to.qualifiers & Qualifiers.const_
        ? constantConversion(types, result, wanted)
        : Match.none;
}


// Whether D converts a pointer to something with the qualifiers `from` to a
// pointer to something with `to`.
package bool canQualify(in Qualifiers from, in Qualifiers to)
    @safe @nogc nothrow pure
{
    with (Qualifiers) {
        if (from == to)
            return true;
        if (!(to & const_))
            return false;
        // What no code changes can be read as what other threads can change.
        if (from == immutable_)
            return true;
        const loses = from & inout_ ? false : (to & inout_) != 0;
        return (from & shared_) == (to & shared_) && !loses;
    }
}
