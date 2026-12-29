module snakebite.frontends.rules.commontypes;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.typeconversions:
    castForm, CastForm, conversionOf, isArithmetic, Match;
import snakebite.frontends.rules.typetable:
    hasMembers, isAggregate, isArray, isClassOrInterface, Type, TypeTable;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: BasicType, Qualifiers;
import std.typecons: Nullable;


// One arm of a `?:`, as far as the common type depends on it. The type changes
// while the rules look for a common one.
package struct Arm {
    private Type _type;
    // Whether D sees the arm as `null`, of whatever type.
    private bool _isNull;
    private bool _isConstant;
    // Whether the arm is a string literal or a `new`.
    private bool _isLiteral;
}


// `value` as an arm.
package Arm armOf(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in Value value,
) {
    return Arm(
        value.type,
        isNull(elaboration, value),
        value.isConstant,
        value.isText || value.isNew,
    );
}


// The common type and the pointer joins that need no cast of the arms.
package struct CommonType {
    package enum PointerJoin {
        ordinary,
        qualifiers,
        voidReferent,
    }

    package Type type;
    package PointerJoin pointerJoin;

    // A pointer join can find a common type without casting either arm.
    package CastForm formOfArm(ref TypeTable types, in Type arm) const {
        return pointerJoin == PointerJoin.ordinary
            ? castForm(types, arm, type, /*isImplicit*/ true)
            : CastForm.unchanged;
    }
}


// The type that D gives the `?:` at `node` with the arms `first` and `second`,
// or null when it has none for them.
package Nullable!Type commonTypeOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Arm first,
    in Arm second,
) {
    const common = commonTypeWithArms(elaboration, scope_, node, first, second);
    return common.isNull ? Nullable!Type.init : common.get.type.found;
}


// The common type and whether the arms stay as they are in a pointer join.
package Nullable!CommonType commonTypeWithArms(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Arm first,
    in Arm second,
) {
    const left = first._type;
    const right = second._type;
    if (left == right)
        return left.found.withArms;
    const leftNeverReturns = left.isAny(BasicType.noreturn_);
    if (leftNeverReturns || right.isAny(BasicType.noreturn_)) {
        const other = leftNeverReturns ? right : left;
        // DMD needs an initial value of the other type for this conversion.
        return other.isAny(BasicType.void_)
            ? Nullable!CommonType.init
            : other.found.withArms;
    }
    if (left.isAny(BasicType.void_) || right.isAny(BasicType.void_))
        return Type(BasicType.void_).found.withArms;
    if (first._isLiteral || second._isLiteral)
        scope_.notImplemented(
            node,
            "a `?:` of a literal and a value of another type",
        );
    // The initial value of a static array is a literal too.
    const isStatic = elaboration.kindOf(left) == TypeTable.Kind.staticArray
        && elaboration.kindOf(right) == TypeTable.Kind.staticArray;
    if (isStatic && (first._isConstant || second._isConstant))
        scope_.notImplemented(
            node,
            "a `?:` of two static arrays with different types",
        );
    return merged(elaboration, scope_, node, first, second);
}


private Nullable!CommonType withArms(in Nullable!Type type)
    @safe @nogc nothrow pure
{
    return type.isNull
        ? Nullable!CommonType.init
        : Nullable!CommonType(CommonType(type.get));
}


// `type` as the answer of a search. `nullable` would keep the `const`.
private Nullable!Type found(in Type type) @safe @nogc nothrow pure {
    return Nullable!Type(type);
}


private bool isNull(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in Value value,
) {
    final switch (elaboration.kindOf(value.type)) with (TypeTable.Kind) {
        case pointer, delegate_, dynamicArray, associativeArray, class_,
                interface_:
            return value.isConstant;
        case basic:
            return value.type.isAny(BasicType.null_);
        case staticArray, enum_, struct_, union_, functionLiteral,
                function_, parameter, placeholder:
            return false;
    }
}


private Nullable!CommonType merged(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    Arm first,
    Arm second,
) {
    const isSameEnum = first._type.unqualified == second._type.unqualified
        && elaboration.kindOf(first._type) == TypeTable.Kind.enum_;
    if (isSameEnum)
        return withMerged(first._type, second._type).found.withArms;

    // The type of the first arm, when the two arms become the same in the
    // course of the search.
    // `auto`: a change of the arm changes it.
    auto own = elaboration.valuesOf(first._type);
    first._type = own;
    second._type = elaboration.valuesOf(second._type);
    // Each change gives both arms the same qualifiers, or ends the search.
    while (true) {
        const left = first._type;
        const right = second._type;
        if (left.isBasic && right.isBasic && left.basic.isArithmetic
                && right.basic.isArithmetic)
            return commonTypeOfNumbers(left, right).withArms;
        if (left == right)
            return own.found.withArms;

        const leftKind = elaboration.kindOf(left);
        const rightKind = elaboration.kindOf(right);
        if (leftKind == TypeTable.Kind.functionLiteral
                || rightKind == TypeTable.Kind.functionLiteral)
            scope_.notImplemented(node, "a `?:` with a function as an arm");
        if (leftKind.isClassOrInterface && rightKind.isClassOrInterface
                && left.unqualified != right.unqualified)
            scope_.notImplemented(node, "a `?:` of the objects of two classes");
        demandAliases(elaboration, left);
        demandAliases(elaboration, right);
        if (left.isAny(BasicType.null_) || right.isAny(BasicType.null_))
            return ofNull(elaboration, left, right).withArms;
        const arePointers = leftKind == TypeTable.Kind.pointer
            && rightKind == TypeTable.Kind.pointer;
        if (arePointers) {
            const common = ofPointers(elaboration, own, left, right);
            if (!common.isNull)
                return common;
            const isLast = elaboration.nextOf(left).qualifiers
                == elaboration.nextOf(right).qualifiers;
            if (isLast)
                return Nullable!CommonType.init;
        } else {
            const common = ofArrays(elaboration, first, second);
            if (!common.isNull)
                return common.withArms;
        }

        if (leftKind.hasMembers && left.unqualified == right.unqualified) {
            if (!canMerge(left, right))
                return Nullable!CommonType.init;
            return withMerged(left, right).found.withArms;
        }
        if (leftKind.isClassOrInterface || rightKind.isClassOrInterface) {
            const common = ofConversion(elaboration, left, right);
            if (common.isNull)
                scope_.notImplemented(node, "a `?:` with this class as an arm");
            return common.withArms;
        }
        const haveNext = leftKind.isReference && rightKind.isReference
            && elaboration.nextOf(left).qualifiers
                != elaboration.nextOf(right).qualifiers;
        if (!haveNext)
            return ofLast(elaboration, first, second).withArms;
        const qualifiers = sharedQualifiers(elaboration, first, second);
        if (qualifiers.isNull)
            return Nullable!CommonType.init;
        first._type = withNext(elaboration, left, qualifiers.get);
        second._type = withNext(elaboration, right, qualifiers.get);
        own = first._type;
        // DMD's pointer qualifier retry changes the types used in the
        // search. Equal types end the search without a cast of either arm.
        if (arePointers && own == second._type)
            return withoutPointerCasts(own, CommonType.PointerJoin.qualifiers);
    }
}


// The type of a `?:` with arms of these types, which are numbers, characters or
// `bool`s, or enums with such values. Null when D has none.
package Nullable!Type commonTypeOfNumbers(
    in Type left,
    in Type right,
) @safe @nogc nothrow pure {
    return left == right
        ? left.found
        : commonTypeOfTwoNumbers(left, right);
}


// As `commonTypeOfNumbers`, for two types that are not the same.
// It is seldom needed, so its code stays out of its caller.
pragma(inline, false)
private Nullable!Type commonTypeOfTwoNumbers(in Type left, in Type right)
    @safe @nogc nothrow pure
{
    import snakebite.frontends.rules.types:
        commonTypeOfArms, isCharacter, promoted;

    if (!left.isBasic && left.unqualified == right.unqualified)
        return withMerged(left, right).found;
    // The common type of an enum and another type is no enum.
    const first = left.plain;
    const second = right.plain;
    if (first.basic != second.basic)
        return Type(commonTypeOfArms(first.basic, second.basic)).found;
    if (first.basic.isCharacter)
        return canMerge(first, second)
            ? withMerged(first, second).found
            : Nullable!Type.init;
    // D promotes two small integers with different qualifiers.
    const isBool = first.basic == BasicType.bool_;
    return Type(isBool ? first.basic : first.basic.promoted).found;
}


// Stops when `type` is a struct that can have an `alias this`, through which D
// looks for a common type too.
private void demandAliases(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.aggregates: aliasThisField, demandFields;

    if (elaboration.kindOf(type).isAggregate)
        demandFields(elaboration, type);
    if (!aliasThisField(elaboration, type).isNone)
        elaboration.notImplementedAt(
            type, "a common type through `alias this`",
        );
}


// The common type when one of the types is the one of `null`.
private Nullable!Type ofNull(ref TypeTable types, in Type left, in Type right)
    @safe nothrow pure
{
    if (left.isAny(BasicType.null_) && right.isAny(BasicType.null_))
        return withMerged(left, right).found;
    const other = left.isAny(BasicType.null_) ? right : left;
    final switch (types.kindOf(other)) with (TypeTable.Kind) {
        case pointer, delegate_, dynamicArray, associativeArray, class_,
                interface_:
            return other.found;
        case basic, staticArray, enum_, struct_, union_, functionLiteral,
                function_, parameter, placeholder:
            return Nullable!Type.init;
    }
}


// The common type of two pointers. It is null when there is none, or when the
// rules for the qualifiers of what they point to can give one.
private Nullable!CommonType ofPointers(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type own,
    in Type left,
    in Type right,
) {
    const next = elaboration.nextOf(left);
    const other = elaboration.nextOf(right);
    if (next == other)
        return own.found.withArms;
    // DMD takes the type of the void pointer before it tries a conversion.
    if (next.isAny(BasicType.void_))
        return withoutPointerCasts(left, CommonType.PointerJoin.voidReferent);
    if (other.isAny(BasicType.void_))
        return withoutPointerCasts(right, CommonType.PointerJoin.voidReferent);
    const converted = ofConversion(elaboration, left, right);
    if (!converted.isNull || next.qualifiers != other.qualifiers)
        return converted.withArms;
    return ofConversion(
        elaboration,
        elaboration
            .pointerTo(elaboration.qualified(next, Qualifiers.const_)),
        elaboration
            .pointerTo(elaboration.qualified(other, Qualifiers.const_)),
    ).withArms;
}


private Nullable!CommonType withoutPointerCasts(
    in Type type,
    in CommonType.PointerJoin join,
) @safe @nogc nothrow pure {
    return Nullable!CommonType(CommonType(type, join));
}


// The one of the two types that D converts the other one to, or null.
private Nullable!Type ofConversion(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type left,
    in Type right,
) {
    if (conversionOf(elaboration, left, right) != Match.none)
        return right.found;
    return conversionOf(elaboration, right, left) != Match.none
        ? left.found
        : Nullable!Type.init;
}


// The common type when one of the arms is an array or a slice that converts to
// the type of the other one, or null.
private Nullable!Type ofArrays(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Arm first,
    in Arm second,
) {
    const isLeftArray = elaboration.kindOf(first._type).isArray;
    const isRightArray = elaboration.kindOf(second._type).isArray;
    if (isLeftArray && conversionOf(elaboration, first._type, second._type)
            != Match.none)
        return second._type.found;
    if (isRightArray && conversionOf(elaboration, second._type, first._type)
            != Match.none)
        return first._type.found;
    return Nullable!Type.init;
}


// The common type when no qualifier is between the two types.
private Nullable!Type ofLast(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Arm first,
    in Arm second,
) {
    // `null` converts to the same type with any qualifiers.
    const isAlike = elaboration.qualified(first._type, Qualifiers.immutable_)
        == elaboration.qualified(second._type, Qualifiers.immutable_);
    if (isAlike && first._isNull)
        return second._type.found;
    if (isAlike && second._isNull)
        return first._type.found;
    const areStatic =
        elaboration.kindOf(first._type) == TypeTable.Kind.staticArray
        && elaboration.kindOf(second._type) == TypeTable.Kind.staticArray;
    if (!areStatic)
        return Nullable!Type.init;
    const slice = elaboration.arrayOf(elaboration.nextOf(first._type));
    if (conversionOf(elaboration, second._type, slice) != Match.none)
        return slice.found;
    const other = elaboration.arrayOf(elaboration.nextOf(second._type));
    return conversionOf(elaboration, first._type, other) != Match.none
        ? other.found
        : Nullable!Type.init;
}


private bool isReference(in TypeTable.Kind kind) @safe @nogc nothrow pure {
    return kind == TypeTable.Kind.pointer || kind.isArray;
}


// The qualifiers that what both arms refer to gets, or null when D has none.
private Nullable!Qualifiers sharedQualifiers(
    ref TypeTable types,
    in Arm first,
    in Arm second,
) @safe nothrow pure {
    const left = types.nextOf(first._type);
    const right = types.nextOf(second._type);
    // Nothing is behind a `null`.
    if (first._isNull != second._isNull)
        return Nullable!Qualifiers(
            first._isNull ? right.qualifiers : left.qualifiers,
        );
    return canMerge(left, right)
        ? Nullable!Qualifiers(mergedQualifiers(left, right))
        : Nullable!Qualifiers.init;
}


// The pointer or the slice `type` when what it refers to has `qualifiers` and
// none of its own.
private Type withNext(
    ref TypeTable types,
    in Type type,
    in Qualifiers qualifiers,
) @safe nothrow pure {
    const next =
        types.qualified(types.nextOf(type).unqualified, qualifiers);
    return types.kindOf(type) == TypeTable.Kind.pointer
        ? types.pointerTo(next)
        : types.arrayOf(next);
}


// Whether D has a common type for two types that differ in their qualifiers:
// not when only one of them is `shared` and none is `immutable`.
private bool canMerge(in Type left, in Type right) @safe @nogc nothrow pure {
    const either = left.qualifiers | right.qualifiers;
    return (either & Qualifiers.immutable_) != 0
        || (left.qualifiers & Qualifiers.shared_)
            == (right.qualifiers & Qualifiers.shared_);
}


// The common type of two types that differ only in their qualifiers. What they
// are made of has the qualifiers already.
package Type withMerged(in Type left, in Type right)
    @safe @nogc nothrow pure
{
    return left.withQualifiers(mergedQualifiers(left, right));
}


// The qualifiers of the common type of two types that differ in no other
// thing.
private Qualifiers mergedQualifiers(in Type left, in Type right)
    @safe @nogc nothrow pure
{
    with (Qualifiers) {
        if (left.qualifiers == right.qualifiers)
            return left.qualifiers;
        const isShared = ((left.qualifiers | right.qualifiers) & shared_) != 0;
        static bool isPlain(in Qualifiers qualifiers) {
            const rest = qualifiers & ~shared_;
            return rest == none || rest == const_;
        }
        const areOther =
            !isPlain(left.qualifiers) && !isPlain(right.qualifiers);
        const result = areOther ? const_ | inout_ : const_;
        return cast(Qualifiers) (isShared ? result | shared_ : result);
    }
}
