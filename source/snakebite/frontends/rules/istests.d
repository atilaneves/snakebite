module snakebite.frontends.rules.istests;


private:


import snakebite.frontends.rules.deduction: deduced, Parameters;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.functiontypes: hasFunction;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.rules.mixins: secondDeclaration;
import snakebite.frontends.rules.typeconversions: conversionOf, Match;
import snakebite.frontends.rules.typetable: isClassOrInterface, Type, TypeTable;
import snakebite.frontends.syntax.numbers: MemberSlot, NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, IsParts, Node, Operator, ParameterUse, Qualifiers,
    TypeKeyword;
import std.typecons: nullable, Nullable;


// The answer of the `is()` at `node`. The names that it declares get their
// meaning when the answer is yes.
package Meaning isMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in bool isSelection = false,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    const parts = scope_.parts!IsParts(node);
    const meaning = testedMeaning(elaboration, scope_, parts.type, isSelection);
    if (meaning == Meaning.pendingSelection)
        return meaning;
    if (meaning.isSequence)
        return ofSequence(elaboration, scope_, node, meaning);
    if (meaning.isModule)
        return isMeaningOfModule(elaboration, scope_, node, meaning);
    if (!meaning.isType)
        return Meaning.ofBool(false);
    const type = meaning.type;
    // Then the test only asks if there is a type.
    if (scope_.isAbsent(parts.pattern)) {
        if (!scope_.isAbsent(parts.name))
            declareName(elaboration, scope_, parts.name, meaning);
        return Meaning.ofBool(true);
    }

    const isEqual = scope_.node(node).operator == Operator.equal;
    const pattern = scope_.node(parts.pattern);
    const isOfKeyword = pattern.kind == Node.Kind.typeKeyword;
    const isWithNames = !isOfKeyword && hasNames(scope_, node, parts);
    const isOfPart = isOfKeyword
        ? pattern.typeKeyword.isPartOfFunction
        : isWithNames;
    const isUnknown =
        elaboration.kindOf(type) == TypeTable.Kind.functionLiteral;
    if (isUnknown || (isOfPart && hasFunction(elaboration, type)))
        scope_.notImplemented(node, "a test of the type of a function");
    if (isOfKeyword) {
        const keyword = pattern.typeKeyword;
        if (!scope_.childrenAfter(node, parts.pattern).empty)
            scope_.notImplemented(node, "an `is()` with a keyword and a name");
        if (keyword == TypeKeyword.super_
                && elaboration.kindOf(type) == TypeTable.Kind.class_)
            scope_.notImplemented(node, "a test of the base of a class");
        const isYes = isOfKind(elaboration, type, keyword);
        if (isYes && !scope_.isAbsent(parts.name)) {
            const named = namedMeaning(elaboration, type, keyword);
            declareName(elaboration, scope_, parts.name, named);
        }
        return Meaning.ofBool(isYes);
    }
    if (isWithNames)
        return matches(elaboration, scope_, node, parts, isEqual, type);

    const target =
        meaningOf(elaboration, scope_, parts.pattern, null, isSelection);
    if (target == Meaning.pendingSelection)
        return target;
    if (target.isSequence && isOfTypes(elaboration, target))
        // Only a type with no values converts to a sequence of types.
        return Meaning.ofBool(!isEqual && type.isAny(BasicType.noreturn_));
    if (!target.isType)
        // Unlike an error in the tested type, this one is an error of the
        // program.
        return Meaning.invalid;
    return Meaning.ofBool(
        isEqual
            ? type == target.type
            : conversionOf(elaboration, type, target.type) != Match.none,
    );
}


// What the name in an `is()` means when `type` is of the kind that `keyword`
// says.
private Meaning namedMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in TypeKeyword keyword,
) {
    import snakebite.frontends.rules.classes: baseOf;

    if (keyword == TypeKeyword.enum_ || keyword == TypeKeyword.delegate_)
        return Meaning(elaboration.nextOf(type));
    if (keyword != TypeKeyword.super_)
        return Meaning(type);
    const base = baseOf(elaboration, type);
    return base.isNull
        ? elaboration.ofSequence(/*items*/ null)
        : elaboration.ofSequence([Meaning(base.get)]);
}


// As `isMeaning`, where the tested name means the module or the package
// `tested`, which has no type.
private Meaning isMeaningOfModule(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning tested,
) {
    const parts = scope_.parts!IsParts(node);
    const pattern = scope_.node(parts.pattern);
    const isForModules = pattern.kind == Node.Kind.typeKeyword
        && (pattern.typeKeyword == TypeKeyword.module_
            || pattern.typeKeyword == TypeKeyword.package_);
    if (!isForModules)
        return Meaning.ofBool(false);
    const path = tested.modulePath;
    // dmd knows the `package.d` of a package also when only another module
    // imports it.
    if (!tested.isImported && elaboration.canHaveModule(path))
        scope_.notImplemented(node, "a test of a package with a `package.d`");
    const isPackage = !tested.isImported
        || elaboration.isPackage(elaboration.moduleAt(path));
    const isYes = pattern.typeKeyword == TypeKeyword.package_
        ? isPackage
        : tested.isImported;
    if (isYes && !scope_.isAbsent(parts.name))
        scope_.notImplemented(node, "a name for a module in an `is()`");
    return Meaning.ofBool(isYes);
}


package enum testOfFunctionType = "a test of the type of a function";


// What the type at `node` that an `is()` tests means. An error in it is an
// answer.
private Meaning testedMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in bool isSelection,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.syntax.restored: setUntilEnd;

    const outer = elaboration.numTests.setUntilEnd(elaboration.numTests + 1);
    return meaningOf(elaboration, scope_.inTest, node, null, isSelection);
}


// Gives the name at `node`, which an `is()` declares, its meaning.
private void declareName(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning meaning,
) {
    const slot = scope_.node(node).slotUse.slot;
    const before = elaboration.meaningIn(scope_, slot);
    checkIsNew(elaboration, scope_, node, slot, before);
    checkReadAgain(elaboration, scope_, node, meaning);
    elaboration.bind(scope_, slot, meaning);
}


// Stops at the name at `node`, which an `is()` declares for `meaning`, when it
// can get another type than the one that `is()` found. dmd reads the type of an
// array again for the name, and the keys in the elements lose a `shared` then.
private void checkReadAgain(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning meaning,
) {
    if (!meaning.isType)
        return;
    // `auto`: the loop goes to the inner types.
    auto part = meaning.type;
    const outer = elaboration.kindOf(part);
    if (outer != TypeTable.Kind.staticArray
            && outer != TypeTable.Kind.dynamicArray)
        return;
    while (true) {
        final switch (elaboration.kindOf(part)) with (TypeTable.Kind) {
            case associativeArray: {
                const key = elaboration.keyOf(part);
                if (elaboration.kindOf(key) == staticArray
                        && key.qualifiers & Qualifiers.shared_)
                    scope_.notImplemented(
                        node,
                        "a name for an array with such keys in it",
                    );
                goto case;
            }
            case pointer, dynamicArray, staticArray:
                part = elaboration.nextOf(part);
                break;
            case basic, enum_, struct_, union_, class_, interface_,
                    functionLiteral, function_, delegate_, parameter, placeholder:
                return;
        }
    }
}


// Stops when the instance has another declaration of the name at `node`, which
// an `is()` declares in `slot`. `before` is what the slot meant before the
// `is()`. D refuses the program or the expression then.
private void checkIsNew(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in MemberSlot slot,
    in Meaning before,
) {
    import snakebite.frontends.rules.declarations: hasMember;

    if (before != Meaning.unset || hasMember(elaboration, scope_, slot))
        scope_.notImplemented(node, secondDeclaration);
}


// Whether the `is()` at `node` declares a name.
private bool hasNames(in Scope scope_, in NodeIndex node, in IsParts parts)
    @safe @nogc nothrow pure
{
    return !scope_.isAbsent(parts.name)
        || !scope_.childrenAfter(node, parts.pattern).empty;
}


private bool isOfTypes(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in Meaning sequence,
) {
    import std.algorithm.searching: all;

    return elaboration.itemsOf(sequence).all!(item => item.isType);
}


// As `isMeaning`, when the tested type is `sequence`. D reads a sequence of
// types as one type, which is not the type of its only item.
private Meaning ofSequence(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning sequence,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    if (!isOfTypes(elaboration, sequence))
        return Meaning.ofBool(false);
    const parts = scope_.parts!IsParts(node);
    if (scope_.isAbsent(parts.pattern)) {
        if (!scope_.isAbsent(parts.name))
            declareName(elaboration, scope_, parts.name, sequence);
        return Meaning.ofBool(true);
    }
    if (scope_.node(parts.pattern).kind == Node.Kind.typeKeyword
            || hasNames(scope_, node, parts))
        scope_.notImplemented(node, "this `is()` of a sequence");
    const target = meaningOf(elaboration, scope_, parts.pattern);
    if (target.isType)
        return Meaning.ofBool(false);
    if (!target.isSequence || !isOfTypes(elaboration, target))
        return Meaning.invalid;
    return Meaning.ofBool(
        scope_.node(node).operator == Operator.equal
            ? sequence == target
            : converts(elaboration, sequence, target),
    );
}


// Whether each type of the sequence `from` converts to the one of `to` in the
// same place.
private bool converts(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning from,
    in Meaning to,
) {
    const length = elaboration.itemsOf(from).length;
    if (elaboration.itemsOf(to).length != length)
        return false;
    foreach (i; 0 .. length) {
        const source = elaboration.itemsOf(from)[i].type;
        const target = elaboration.itemsOf(to)[i].type;
        if (conversionOf(elaboration, source, target) == Match.none)
            return false;
    }
    return true;
}


// Whether `type` matches the pattern of the `is()` at `node`, which has the
// parts `parts`. The name and the parameters get their meaning only when it
// does.
private Meaning matches(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in IsParts parts,
    in bool isEqual,
    in Type type,
) {
    const nameSlot = scope_.isAbsent(parts.name)
        ? MemberSlot.init
        : scope_.node(parts.name).slotUse.slot;
    const parameters = Parameters(
        scope_,
        scope_.childrenAfter(node, parts.pattern),
        nameSlot,
        /*areOfTest*/ true,
    );

    // The slots keep what they mean now for the answer no: another `is()` can
    // have the same names.
    scope held = elaboration.startHolding;
    const outer = held.first;
    if (!nameSlot.isNone)
        open(elaboration, scope_, nameSlot);
    foreach (parameter; parameters.nodes.save)
        open(elaboration, scope_, slotAt(scope_, parameter));

    const isMatch = areMatched(elaboration, parameters, parts, isEqual, type);
    if (isMatch.isNull)
        return Meaning.invalid;
    if (isMatch.get) {
        if (!nameSlot.isNone
                && elaboration.meaningIn(scope_, nameSlot) == Meaning.open)
            elaboration.bind(scope_, nameSlot, Meaning(type));
        checkNames(elaboration, parameters, parts, outer);
        return Meaning.ofBool(true);
    }

    const saved = elaboration.heldFrom(outer);
    size_t numDone;
    if (!nameSlot.isNone)
        elaboration.bind(scope_, nameSlot, saved[numDone++]);
    foreach (parameter; parameters.nodes.save)
        elaboration.bind(scope_, slotAt(scope_, parameter), saved[numDone++]);
    return Meaning.ofBool(false);
}


// Checks each name that the `is()` with the parts `parts` declares. What their
// slots meant before it is held from `first` on.
private void checkNames(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in IsParts parts,
    in uint first,
) {
    const scope_ = parameters.scope_;
    const saved = elaboration.heldFrom(first);
    size_t numDone;
    void check(in NodeIndex node, in MemberSlot slot) {
        checkIsNew(elaboration, scope_, node, slot, saved[numDone++]);
        const meaning = elaboration.meaningIn(scope_, slot);
        checkReadAgain(elaboration, scope_, node, meaning);
    }

    if (!parameters.name.isNone)
        check(parts.name, parameters.name);
    foreach (parameter; parameters.nodes.save)
        check(parameter, slotAt(scope_, parameter));
}


// Whether `type` matches the pattern and then each of `parameters` has a
// meaning that matches it. The result is null when the program is not valid.
private Nullable!bool areMatched(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Parameters parameters,
    in IsParts parts,
    in bool isEqual,
    in Type type,
) {
    import snakebite.frontends.rules.arguments: defaultMatch;

    const match = deduced(elaboration, parameters, parts.pattern, type);
    if (match == Match.none || (isEqual && match != Match.exact))
        return false.nullable;
    const scope_ = parameters.scope_;
    foreach (parameter; parameters.nodes.save) {
        const use = scope_.node(parameter).parameterUse;
        if (use.kind == ParameterUse.Kind.sequence) {
            const known = elaboration.meaningIn(scope_, use.slot);
            if (known != Meaning.open)
                continue;
            const empty = elaboration.ofSequence(/*items*/ null);
            elaboration.bind(scope_, use.slot, empty);
            continue;
        }
        const own = defaultMatch(elaboration, parameters, parameter);
        if (own.isNull)
            return Nullable!bool.init;
        if (own.get == Match.none)
            return false.nullable;
    }
    return true.nullable;
}


private MemberSlot slotAt(in Scope scope_, in NodeIndex parameter)
    @safe @nogc nothrow pure
{
    return scope_.node(parameter).parameterUse.slot;
}


// Makes `slot` open, and holds what it meant.
private void open(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in MemberSlot slot,
) {
    elaboration.hold(elaboration.meaningIn(scope_, slot));
    elaboration.bind(scope_, slot, Meaning.open);
}


// Whether `type` is of the kind that `keyword` says.
private bool isOfKind(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in Type type,
    in TypeKeyword keyword,
) {
    const kind = elaboration.kindOf(type);
    final switch (keyword) with (TypeKeyword) {
        case struct_:
            return kind == TypeTable.Kind.struct_;
        case union_:
            return kind == TypeTable.Kind.union_;
        case class_:
            return kind == TypeTable.Kind.class_;
        // The name in the test gets the types that such a type derives from.
        case super_:
            return kind.isClassOrInterface;
        case interface_:
            return kind == TypeTable.Kind.interface_;
        case enum_:
            return kind == TypeTable.Kind.enum_;
        case const_:
            return (type.qualifiers & Qualifiers.const_) != 0;
        case immutable_:
            return (type.qualifiers & Qualifiers.immutable_) != 0;
        case shared_:
            return (type.qualifiers & Qualifiers.shared_) != 0;
        case inout_:
            return (type.qualifiers & Qualifiers.inout_) != 0;
        case function_:
            return kind == TypeTable.Kind.function_;
        case delegate_:
            return kind == TypeTable.Kind.delegate_;
        // The frontend stops at a vector. A type is no module or package.
        case return_, parameters, module_, package_, vector:
            return false;
    }
}


// Whether the test for `keyword` is one for a part of the type of a function.
private bool isPartOfFunction(in TypeKeyword keyword)
    @safe @nogc nothrow pure
{
    return keyword == TypeKeyword.return_ || keyword == TypeKeyword.parameters;
}
