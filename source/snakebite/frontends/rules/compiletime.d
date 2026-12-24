module snakebite.frontends.rules.compiletime;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning, TypedValue;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.representation:
    BasicType, Node, Operator, Qualifiers, SlotUse;
import std.typecons: Nullable;


// Whether D reads both operands of `&&` and `||`. In a condition, such as the
// one of a `static if`, it does not read the right one when the left one
// decides.
package enum Reads : bool {
    whatDecides,
    all,
}


// What the type or the expression at `node` means at compile time.
package(snakebite.frontends) Meaning meaningOf(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
    in Reads reads = Reads.all,
) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.checking: checkedMeaning;
    import snakebite.frontends.rules.istests: isMeaning;
    import snakebite.frontends.rules.lookup: moduleMeaning, slotMeaning;
    import snakebite.frontends.rules.properties: memberMeaning;
    import snakebite.frontends.rules.requests: instanceMeaning;
    import snakebite.frontends.rules.traits: traitsMeaning;

    const item = scope_.node(node);
    final switch (item.kind) with (Node.Kind) {
        case slot:
            return slotMeaning(elaboration, scope_, node);
        case name:
            return moduleMeaning(elaboration, scope_, item.operand, node);
        case moduleScope:
            return moduleMeaning(elaboration, scope_,
                scope_.node(node + 1).operand, node);
        case instance:
            return instanceMeaning(elaboration, scope_, node);
        case is_:
            return isMeaning(elaboration, scope_, node);
        case traits:
            return traitsMeaning(elaboration, scope_, node);
        case dot:
            return memberMeaning(elaboration, scope_, node);

        case obsoleteType:
            return Meaning.invalid;
        case basicType:
            return Meaning(Type(item.type));
        case qualified: {
            const type = typeAt(elaboration, scope_, node + 1);
            return type.isNull ? Meaning.invalid
                : Meaning(elaboration.meanings.types.qualified(
                    type.get, cast(Qualifiers) item.small));
        }
        case pointer: {
            const next = typeAt(elaboration, scope_, node + 1);
            return next.isNull ? Meaning.invalid
                : Meaning(elaboration.meanings.types.pointerTo(next.get));
        }
        case typeof_:
            return typeOf(elaboration, scope_, node);
        case index:
            return indexed(elaboration, scope_, node);
        case slice:
            return sliced(elaboration, scope_, node);
        case dollar:
            return length(elaboration, scope_, node);
        case vector:
            return scope_.syntax.notImplemented(node, "a vector type");

        case boolean:
            return Meaning.ofBool(item.operand != 0);
        case integer:
            return elaboration.meanings.ofValue(TypedValue(
                Type(item.type), scope_.syntax.literals[item.operand]));
        case null_:
            return elaboration.meanings.ofValue(
                TypedValue(Type(BasicType.null_)));
        case text:
            return scope_.syntax.notImplemented(node,
                "a string, character or floating point value at compile time");
        case not: {
            const truth = truthOf(elaboration, scope_, node + 1, reads);
            return truth.isNull
                ? Meaning.invalid : Meaning.ofBool(!truth.get);
        }
        case andAnd, orOr:
            return logical(elaboration, scope_, node, reads);
        case binary, unary, conditional, cast_:
            return checkedMeaning(elaboration, scope_, node);
        case addressOf: {
            const operand = meaningOf(elaboration, scope_, node + 1);
            // A function has an address, but this frontend has no meaning
            // for a function. Nothing else that is known at compile time has
            // one.
            if (operand.isSequence)
                scope_.syntax.notImplemented(node, "`&` before a sequence");
            return Meaning.invalid;
        }
        case dereference:
            return dereferenced(elaboration, scope_, node);
        case functionLiteral:
            return literalMeaning(elaboration, scope_, node);
        case call: {
            // A callee that is not valid makes the call not valid.
            const callee = meaningOf(elaboration, scope_, node + 1);
            if (callee == Meaning.invalid)
                return callee;
            return scope_.syntax.notImplemented(node,
                "a call at compile time");
        }
        case arrayLiteral:
            return scope_.syntax.notImplemented(node,
                "an array literal at compile time");
        case local:
            return scope_.syntax.notImplemented(node,
                "a variable in a compile-time expression");
        case assign, prefixStep, postfixStep, comma:
            return scope_.syntax.notImplemented(node,
                "an assignment at compile time");
        case missing:
            return stopAt(elaboration, scope_, node);

        case parameter, block, absent, break_, continue_, typeKeyword,
            templateRecord, importedName, foreachForm, function_, variable,
            uninitialized, compound, expression, if_, while_, do_, for_,
            return_, alias_, enumConstant, enumType, enumMember, aggregate,
            field, template_, templateParameter, aliasAssign, staticIf,
            staticForeach, staticAssert:
            internalFailure("this node is not a type or an expression");
    }
}


// Stops at the construct that the node `node` says this frontend does not
// have.
package noreturn stopAt(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    scope_.syntax.notImplemented(
        node, elaboration.host.spellingOf(scope_.identifierAt(node)));
}


// The type at `node`, or null when it is not a valid type.
package Nullable!Type typeAt(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    const meaning = meaningOf(elaboration, scope_, node).ofOne(elaboration);
    return meaning.isType ? Nullable!Type(meaning.type) : Nullable!Type.init;
}


// A sequence of one item means that item where D needs one thing.
package Meaning ofOne(Host)(
    in Meaning meaning, ref Elaboration!Host elaboration,
) {
    if (!meaning.isSequence)
        return meaning;
    const items = elaboration.meanings.itemsOf(meaning);
    return items.length == 1 ? items[0] : Meaning.invalid;
}


// Whether the condition at `node` is true, or null when it is not valid.
package Nullable!bool truthOf(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
    in Reads reads = Reads.whatDecides,
) {
    return truthOf(
        elaboration, scope_, meaningOf(elaboration, scope_, node, reads),
        node);
}


private Nullable!bool truthOf(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in Meaning condition,
    in uint node,
) {
    const meaning = condition.ofOne(elaboration);
    if (!meaning.isValue)
        return Nullable!bool.init;
    const value = elaboration.meanings.valueOf(meaning);
    if (!value.type.isBasic || value.type.basic > BasicType.dchar_)
        scope_.syntax.notImplemented(
            node, "a condition that is not an integer");
    return Nullable!bool(value.bits != 0);
}


private Meaning logical(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
    in Reads reads,
) {
    const deciding = scope_.node(node).kind == Node.Kind.orOr;
    const right = scope_.after(node + 1);
    const leftTruth = truthOf(elaboration, scope_, node + 1, reads);
    if (leftTruth.isNull)
        return Meaning.invalid;
    if (leftTruth.get == deciding
            && (reads == Reads.whatDecides || cannotFail(scope_, right)))
        return Meaning.ofBool(deciding);
    const rightTruth = truthOf(elaboration, scope_, right, reads);
    if (rightTruth.isNull)
        return Meaning.invalid;
    return Meaning.ofBool(
        leftTruth.get == deciding ? deciding : rightTruth.get);
}


// Whether the expression at `node` is made only of parts that cannot have an
// error, because an error in them is an answer.
private bool cannotFail(in Scope scope_, in uint node)
    @safe @nogc nothrow pure
{
    switch (scope_.node(node).kind) with (Node.Kind) {
        case boolean:
            return true;
        case is_: {
            // An error in the type that the tested one is compared with is an
            // error of the program.
            const nameNode = scope_.after(node + 1);
            const wanted = nameNode + 1;
            return scope_.isAbsent(wanted)
                || scope_.node(wanted).kind == typeKeyword;
        }
        case not:
            return cannotFail(scope_, node + 1);
        case andAnd, orOr:
            return cannotFail(scope_, node + 1)
                && cannotFail(scope_, scope_.after(node + 1));
        default:
            return false;
    }
}


private Meaning typeOf(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    const meaning = meaningOf(elaboration, scope_, node + 1);
    final switch (meaning.kind) with (Meaning.Kind) {
        case none, type:
            return Meaning.invalid;
        case value:
            return Meaning(elaboration.meanings.valueOf(meaning).type);
        case symbol:
            // D gives a template the type `void`.
            return Meaning(Type(BasicType.void_));
        case sequence:
            return scope_.syntax.notImplemented(
                node, "the types of a sequence");
    }
}


// `a[b]`: an item of a sequence, or the type of an array.
private Meaning indexed(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    const indexNode = scope_.after(node + 1);
    const base = meaningOf(elaboration, scope_, node + 1);
    if (!base.isValid)
        return base;
    if (base.isSequence) {
        const index = indexIn(elaboration, scope_, indexNode, base);
        if (index.isNull)
            return Meaning.invalid;
        const items = elaboration.meanings.itemsOf(base);
        return index.get < items.length ? items[index.get] : Meaning.invalid;
    }
    if (base.isValue)
        scope_.syntax.notImplemented(node, "an index at compile time");
    if (!base.isType)
        return Meaning.invalid;
    const index =
        meaningOf(elaboration, scope_, indexNode).ofOne(elaboration);
    if (index.isType) {
        const void_ = Type(BasicType.void_);
        // Neither the keys nor the values of a table can be `void`.
        if (base.type.unqualified == void_ || index.type.unqualified == void_)
            return Meaning.invalid;
        return Meaning(elaboration.meanings.types.associativeArrayOf(
            base.type, index.type));
    }
    const length = sizeOf(elaboration, scope_, index, indexNode);
    return length.isNull ? Meaning.invalid
        : Meaning(elaboration.meanings.types.staticArrayOf(
            base.type, length.get));
}


// `a[]` or `a[b .. c]`: a part of a sequence, or the type of an array.
private Meaning sliced(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    const firstNode = scope_.after(node + 1);
    const base = meaningOf(elaboration, scope_, node + 1);
    if (!base.isValid)
        return base;
    if (base.isSequence) {
        if (scope_.isAbsent(firstNode))
            return base;
        const first = indexIn(elaboration, scope_, firstNode, base);
        const end = indexIn(
            elaboration, scope_, scope_.after(firstNode), base);
        if (first.isNull || end.isNull)
            return Meaning.invalid;
        const items = elaboration.meanings.itemsOf(base);
        return first.get <= end.get && end.get <= items.length
            ? elaboration.meanings.ofSequence(items[first.get .. end.get])
            : Meaning.invalid;
    }
    if (base.isValue)
        scope_.syntax.notImplemented(node, "a slice at compile time");
    if (!base.isType || !scope_.isAbsent(firstNode))
        return Meaning.invalid;
    return Meaning(elaboration.meanings.types.arrayOf(base.type));
}


// The number at `node`, where `$` is the length of `sequence`.
private Nullable!ulong indexIn(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
    in Meaning sequence,
) {
    const outer = elaboration.indexedSequence;
    elaboration.indexedSequence = sequence;
    scope(exit) elaboration.indexedSequence = outer;
    return sizeOf(elaboration, scope_,
        meaningOf(elaboration, scope_, node).ofOne(elaboration), node);
}


private Meaning length(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    if (!elaboration.indexedSequence.isSequence)
        scope_.syntax.notImplemented(
            node, "the length of something that is not a sequence");
    return ofSize(elaboration,
        elaboration.meanings.itemsOf(elaboration.indexedSequence).length);
}


// `size` as a value of the type of `.length` and `.sizeof`.
package Meaning ofSize(Host)(ref Elaboration!Host elaboration, in ulong size) {
    return elaboration.meanings.ofValue(
        TypedValue(Type(BasicType.ulong_), size));
}


// The value of `meaning`, which is what `node` means, as a size, or null when
// it is not one.
package Nullable!ulong sizeOf(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in Meaning meaning,
    in uint node,
) {
    import snakebite.frontends.rules.checking: convertedMeaning;

    if (!meaning.isValue)
        return Nullable!ulong.init;
    const size = convertedMeaning(
        elaboration, scope_, meaning, Type(BasicType.ulong_), node);
    return size.isValue
        ? Nullable!ulong(elaboration.meanings.valueOf(size).bits)
        : Nullable!ulong.init;
}


private Meaning dereferenced(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    const operand =
        meaningOf(elaboration, scope_, node + 1).ofOne(elaboration);
    if (!operand.isValue)
        return Meaning.invalid;
    const type = elaboration.meanings.valueOf(operand).type;
    // The value itself cannot be read at compile time: only its type is.
    if (type.unqualified == Type(BasicType.null_))
        return elaboration.meanings.ofValue(
            TypedValue(Type(BasicType.noreturn_)));
    if (elaboration.meanings.types.kindOf(type) == TypeTable.Kind.pointer)
        scope_.syntax.notImplemented(node, "`*` at compile time");
    return Meaning.invalid;
}


// The value of the function literal at `node`, whose body is checked.
private Meaning literalMeaning(Host)(
    ref Elaboration!Host elaboration, in Scope scope_, in uint node,
) {
    import snakebite.frontends.rules.requests: isValidLiteral;

    if (!isValidLiteral(elaboration, scope_, scope_.node(node).operand))
        return Meaning.invalid;
    const type = elaboration.meanings.types.declared(
        TypeTable.Kind.functionLiteral, scope_.node(node).operand);
    return elaboration.meanings.ofValue(TypedValue(type));
}
