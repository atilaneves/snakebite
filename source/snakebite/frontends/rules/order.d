// D evaluates the operands of an operator and the arguments of a call from
// left to right. The rules write no code for an operand that is a variable:
// its value stays where it is, and an instruction reads it there later. Before
// the rules read what comes after such an operand, they ask this module to
// load what the code after it can change, or what it can keep from failing.
module snakebite.frontends.rules.order;


private:


import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.value: Access, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, DotParts, Node, Operator;
import std.typecons: nullable, Nullable;


// The operand `value`, whose value counts, for use after the code of the
// expression at `later` ran.
package Value heldBefore(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex later,
) {
    if (!value.isShared)
        return reading.settled(value);
    const canFail = value.access != Access.direct;
    const isLoaded = canAssign(reading, later)
        || (canFail && canStop(reading, later));
    return isLoaded ? reading.owned(value) : value;
}


// As above, for an argument. A division after it fails after the load of the
// argument.
package Value heldForCall(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex later,
) {
    const canFail = value.isShared && value.access != Access.direct;
    return canFail && canDivide(reading, later)
        ? reading.owned(value)
        : heldBefore(reading, value, later);
}


private bool canDivide(Reading)(ref Reading reading, in NodeIndex node) {
    const item = reading.node(node);
    const hasOperator =
        item.kind == Node.Kind.binary || item.kind == Node.Kind.assign;
    if (hasOperator && (item.operator == Operator.divide
            || item.operator == Operator.modulo))
        return true;
    return anyChild!canDivide(reading, node);
}


// The operand `value`, whose place counts and not what is there, for use after
// the code of the expression at `later` ran.
package Value placedBefore(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex later,
) {
    return value.access == Access.behindVariable && canAssign(reading, later)
        ? withOwnPlace(reading, value)
        : reading.settled(value);
}


// The operand `value`, whose place counts, for use after any other code.
package Value withOwnPlace(Reading)(ref Reading reading, in Value value) {
    return value.access == Access.behindVariable
        ? value.withFixedAddress(reading.withOwnAddress(value.place))
        : reading.settled(value);
}


// Whether the code of the expression at `node` can change a variable.
package bool canAssign(Reading)(ref Reading reading, in NodeIndex node) {
    const item = reading.node(node);
    // In a `with`, the name of a variable can mean a function too.
    if (!item.assigns && !reading.elaboration.isInWith)
        return false;
    if (isName(item.kind))
        return meansFunction(reading, node);
    final switch (item.kind) with (Node.Kind) {
        // An instance can be a call with no parentheses.
        case assign, prefixStep, postfixStep, call, instance, missing:
            return true;
        case dot:
            return partType(reading, node).isNull;
        // Nothing of these runs here.
        case basicType, qualified, pointer, functionType, parameterType,
                typeof_, vector, is_, traits, functionLiteral, obsoleteType,
                integer, boolean, null_, floating_, string_, dollar:
            return false;
        // The parts of another expression say it for the expression.
        case slot, name, moduleScope, binary, unary, conditional, cast_,
                andAnd, orOr, not, addressOf, dereference, index, slice, comma,
                arrayLiteral, namedArgument:
        // None of these is an expression.
        case parameter, absent, break_, continue_, variable, uninitialized,
                compound, if_, while_, do_, for_, with_, return_, plainName,
                typeKeyword, templateRecord, importedName, foreachForm,
                variableRecord, breakTo, continueTo, goto_, gotoDefault,
                switch_, finalSwitch, case_, caseRange, default_, gotoCase,
                label, foreach_, foreachReverse, staticVariable, alias_,
                enumConstant, enumType, enumMember, aggregate, field, template_,
                templateParameter, aliasAssign, staticIf, staticForeach,
                staticAssert, assert_:
        case Node.Kind.expression:
            return anyChild!canAssign(reading, node);
    }
}


private bool isName(in Node.Kind kind) @safe @nogc nothrow pure {
    return kind == Node.Kind.slot || kind == Node.Kind.name;
}


// Whether the name at `node` means a function, which the name alone calls.
private bool meansFunction(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    const meaning = meaningOf(*reading.elaboration, reading.source, node);
    return meaning.isFunction || meaning.isSymbol;
}


// Whether the code of the expression at `node` can end the program or the
// function in another way than a load from a null pointer does.
private bool canStop(Reading)(ref Reading reading, in NodeIndex node) {
    const kind = reading.node(node).kind;
    if (isName(kind))
        return meansFunction(reading, node);
    final switch (kind) with (Node.Kind) {
        // A division can fail, but dmd and ldc do not agree on the order of
        // that and of the load of the other operand.
        case integer, boolean, null_, floating_, string_, dollar,
                basicType:
            return false;
        case binary, unary, conditional, cast_, andAnd, orOr, not, assign,
                prefixStep, postfixStep, addressOf, dereference:
            return anyChild!canStop(reading, node);
        case dot:
            return partType(reading, node).isNull;
        // Loading an operand early is right also when nothing can fail.
        case slot, name, moduleScope, instance, index, slice, call, comma,
                functionLiteral, missing, arrayLiteral, is_, traits,
                obsoleteType, qualified, pointer, functionType, parameterType,
                typeof_, vector, namedArgument:
        // None of these is an expression.
        case parameter, absent, break_, continue_, variable, uninitialized,
                compound, if_, while_, do_, for_, with_, return_, plainName,
                typeKeyword, templateRecord, importedName, foreachForm,
                variableRecord, breakTo, continueTo, goto_, gotoDefault,
                switch_, finalSwitch, case_, caseRange, default_, gotoCase,
                label, foreach_, foreachReverse, staticVariable, alias_,
                enumConstant, enumType, enumMember, aggregate, field, template_,
                templateParameter, aliasAssign, staticIf, staticForeach,
                staticAssert, assert_:
        case Node.Kind.expression:
            return true;
    }
}


private bool anyChild(alias predicate, Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    foreach (child; reading.children(node))
        if (predicate(reading, child))
            return true;
    return false;
}


// Whether the expression at `node` has a `$` in it.
package bool hasDollar(Reading)(ref Reading reading, in NodeIndex node) {
    return reading.node(node).kind == Node.Kind.dollar
        || anyChild!hasDollar(reading, node);
}


// The type of the expression at `node` when it is a variable, or a field, the
// length or the pointer of one. Null for each other expression: an `a.b` can
// also be a call.
package Nullable!Type partType(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.aggregates: memberOf;
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.syntax.identifiers: Identifiers;

    alias WellKnown = Identifiers.WellKnown;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const kind = reading.node(node).kind;
    if (isName(kind)) {
        const meaning = meaningOf(*elaboration, reading.source, node);
        if (meaning.isField)
            return Nullable!Type(elaboration.field(meaning.field).type);
        if (meaning.isVariable)
            return Nullable!Type(
                elaboration.variableAt(meaning.variable).type,
            );
        return meaning.isLocal
            ? Nullable!Type(elaboration.locals[meaning.local].type)
            : Nullable!Type.init;
    }
    if (kind != Node.Kind.dot)
        return Nullable!Type.init;
    const parts = reading.parts!DotParts(node);
    const base = partType(reading, parts.base);
    if (base.isNull)
        return Nullable!Type.init;
    // `a.b` also goes through a pointer `a`.
    const holder = elaboration.kindOf(base.get) == TypeTable.Kind.pointer
        ? elaboration.nextOf(base.get)
        : base.get;
    const name = reading.source.identifierAt(parts.name);
    const holderKind = elaboration.kindOf(holder);
    if (holderKind.isAggregate) {
        const member =
            memberOf(*elaboration, holder, name, reading.source, node);
        return member.isField
            ? Nullable!Type(elaboration.field(member.field).type)
            : Nullable!Type.init;
    }
    const isArray = holderKind == TypeTable.Kind.dynamicArray
        || holderKind == TypeTable.Kind.staticArray;
    if (isArray && name == WellKnown.length_)
        return Type(BasicType.ulong_).nullable;
    return isArray && name == WellKnown.ptr_
        ? elaboration.pointerTo(elaboration.nextOf(holder)).nullable
        : Nullable!Type.init;
}
