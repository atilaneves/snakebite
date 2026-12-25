module snakebite.frontends.rules.compiletime;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning, TypedValue;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, IndexParts, IsParts, Node, OperandParts, SliceParts;
import std.typecons: nullable, Nullable;


// Whether D reads both operands of `&&` and `||`. In a condition, such as the
// one of a `static if`, it does not read the right one when the left one
// decides.
package enum Reads : bool {
    whatDecides,
    all,
}


// What the type or the expression at `node` means at compile time.
package(snakebite.frontends) Meaning meaningOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Reads reads = Reads.all,
) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.checking: checkedMeaning;
    import snakebite.frontends.rules.istests: isMeaning;
    import snakebite.frontends.rules.names: moduleMeaning, slotMeaning;
    import snakebite.frontends.rules.properties: memberMeaning;
    import snakebite.frontends.rules.requests: instanceMeaning;
    import snakebite.frontends.rules.traits: traitsMeaning;

    const item = scope_.node(node);
    final switch (item.kind) with (Node.Kind) {
        case slot:
            return slotMeaning(elaboration, scope_, node);
        case name:
            return moduleMeaning(elaboration, scope_, item.name, node);
        case moduleScope: {
            const nameNode = scope_.firstChild(node);
            const name = scope_.node(nameNode).name;
            return moduleMeaning(elaboration, scope_, name, nameNode);
        }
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
            const type = childType(elaboration, scope_, node);
            return type.isNull
                ? Meaning.invalid
                : Meaning(elaboration.qualified(type.get, item.qualifiers));
        }
        case pointer: {
            const next = childType(elaboration, scope_, node);
            return next.isNull
                ? Meaning.invalid
                : Meaning(elaboration.pointerTo(next.get));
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
            scope_.notImplemented(node, "a vector type");

        case boolean:
            return Meaning.ofBool(item.truth);
        case integer:
            return elaboration.ofValue(
                TypedValue(Type(item.type), scope_.valueOf(item)),
            );
        case null_:
            return elaboration.ofValue(TypedValue(Type(BasicType.null_)));
        case text:
            scope_.notImplemented(
                node,
                "a string, character or floating point value at compile time",
            );
        case not: {
            const operand = scope_.firstChild(node);
            const truth = truthOf(elaboration, scope_, operand, reads);
            return truth.isNull
                ? Meaning.invalid
                : Meaning.ofBool(!truth.get);
        }
        case andAnd, orOr:
            return logical(elaboration, scope_, node, reads);
        case binary, unary, conditional, cast_:
            return checkedMeaning(elaboration, scope_, node);
        case addressOf:
            return addressMeaning(elaboration, scope_, node);
        case dereference:
            return dereferenced(elaboration, scope_, node);
        case functionLiteral:
            return literalMeaning(elaboration, scope_, node);
        case call: {
            // A callee that is not valid makes the call not valid.
            const callee =
                meaningOf(elaboration, scope_, scope_.firstChild(node));
            if (callee == Meaning.invalid)
                return callee;
            scope_.notImplemented(node, "a call at compile time");
        }
        case arrayLiteral:
            scope_.notImplemented(node, "an array literal at compile time");
        case local:
            scope_.notImplemented(
                node,
                "a variable in a compile-time expression",
            );
        case assign, prefixStep, postfixStep, comma:
            scope_.notImplemented(node, "an assignment at compile time");
        case missing:
            elaboration.stopAt(scope_, node);

        case parameter, plainName, block, absent, break_, continue_,
                typeKeyword, templateRecord, importedName, foreachForm,
                function_, variable, uninitialized, compound, expression,
                if_, while_, do_, for_, return_, alias_, enumConstant,
                enumType, enumMember, aggregate, field, template_,
                templateParameter, aliasAssign, staticIf, staticForeach,
                staticAssert:
            internalFailure("this node is not a type or an expression");
    }
}


// What the node at `node` means where D needs one thing: see `ofOne`.
package Meaning oneMeaningOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    return elaboration.ofOne(meaningOf(elaboration, scope_, node));
}


// The type at `node`, or null when it is not a valid type.
package Nullable!Type typeAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const meaning = oneMeaningOf(elaboration, scope_, node);
    return meaning.isType ? meaning.type.nullable : Nullable!Type.init;
}


// The type that the first child of the node at `parent` is.
private Nullable!Type childType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex parent,
) {
    return typeAt(elaboration, scope_, scope_.firstChild(parent));
}


// Whether the condition at `node` is true, or null when it is not valid.
package Nullable!bool truthOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Reads reads = Reads.whatDecides,
) {
    const meaning =
        elaboration.ofOne(meaningOf(elaboration, scope_, node, reads));
    if (!meaning.isValue)
        return Nullable!bool.init;
    const value = elaboration.valueOf(meaning);
    if (!value.type.isBasic || value.type.basic > BasicType.dchar_)
        scope_.notImplemented(node, "a condition that is not an integer");
    return nullable(value.bits != 0);
}


// The value of `&&` or `||`. The operands of a chain, as in `a && b && c`, are
// read in a loop, as `branchOnLeft` does.
private Meaning logical(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Reads reads,
) {
    import snakebite.frontends.rules.conditions: decidingValueOf;

    const deciding = decidingValueOf(scope_.node(node).kind);
    // `auto`: a loop goes over it.
    auto chain = scope_.leftChain(node);
    const first = truthOf(elaboration, scope_, chain.operand, reads);
    if (first.isNull)
        return Meaning.invalid;
    bool truth = first.get;
    foreach (each; chain) {
        const right = scope_.parts!OperandParts(each).right;
        if (truth == deciding
                && (reads == Reads.whatDecides || cannotFail(scope_, right)))
            continue;
        const rightTruth = truthOf(elaboration, scope_, right, reads);
        if (rightTruth.isNull)
            return Meaning.invalid;
        if (truth != deciding)
            truth = rightTruth.get;
    }
    return Meaning.ofBool(truth);
}


// Whether the expression at `node` is made only of parts that cannot have an
// error, because an error in them is an answer.
private bool cannotFail(in Scope scope_, in NodeIndex node)
    @safe @nogc nothrow pure
{
    const kind = scope_.node(node).kind;
    if (kind == Node.Kind.boolean)
        return true;
    if (kind == Node.Kind.not)
        return cannotFail(scope_, scope_.firstChild(node));
    if (kind == Node.Kind.is_) {
        // An error in the type that the tested one is compared with is an
        // error of the program.
        const pattern = scope_.parts!IsParts(node).pattern;
        return scope_.isAbsent(pattern)
            || scope_.node(pattern).kind == Node.Kind.typeKeyword;
    }
    if (kind != Node.Kind.andAnd && kind != Node.Kind.orOr)
        return false;
    // `auto`: a loop goes over it.
    auto chain = scope_.leftChain(node);
    if (!cannotFail(scope_, chain.operand))
        return false;
    foreach (each; chain)
        if (!cannotFail(scope_, scope_.parts!OperandParts(each).right))
            return false;
    return true;
}


private Meaning typeOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const meaning = meaningOf(elaboration, scope_, scope_.firstChild(node));
    final switch (meaning.kind) with (Meaning.Kind) {
        case none, type:
            return Meaning.invalid;
        case value:
            return Meaning(elaboration.valueOf(meaning).type);
        case symbol:
            // D gives a template the type `void`.
            return Meaning(Type(BasicType.void_));
        case sequence:
            scope_.notImplemented(node, "the types of a sequence");
    }
}


// `a[b]`: an item of a sequence, or the type of an array.
private Meaning indexed(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const parts = scope_.parts!IndexParts(node);
    const base = meaningOf(elaboration, scope_, parts.base);
    if (!base.isValid)
        return base;
    if (base.isSequence) {
        const place = indexIn(elaboration, scope_, parts.index, base);
        if (place.isNull)
            return Meaning.invalid;
        const items = elaboration.itemsOf(base);
        return place.get < items.length ? items[place.get] : Meaning.invalid;
    }
    if (base.isValue)
        scope_.notImplemented(node, "an index at compile time");
    if (!base.isType)
        return Meaning.invalid;

    const index = oneMeaningOf(elaboration, scope_, parts.index);
    if (index.isType) {
        // Neither the keys nor the values of a table can be `void`.
        const isTable = !base.type.isAny(BasicType.void_)
            && !index.type.isAny(BasicType.void_);
        return isTable
            ? Meaning(elaboration.associativeArrayOf(base.type, index.type))
            : Meaning.invalid;
    }
    const length = sizeOf(elaboration, scope_, index, parts.index);
    return length.isNull
        ? Meaning.invalid
        : Meaning(elaboration.staticArrayOf(base.type, length.get));
}


// `a[]` or `a[b .. c]`: a part of a sequence, or the type of an array.
private Meaning sliced(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const parts = scope_.parts!SliceParts(node);
    const isWhole = scope_.isAbsent(parts.first);
    const base = meaningOf(elaboration, scope_, parts.base);
    if (!base.isValid || (base.isSequence && isWhole))
        return base;
    if (base.isSequence) {
        const first = indexIn(elaboration, scope_, parts.first, base);
        const end = indexIn(elaboration, scope_, parts.end, base);
        if (first.isNull || end.isNull)
            return Meaning.invalid;
        const items = elaboration.itemsOf(base);
        return first.get <= end.get && end.get <= items.length
            ? elaboration.ofSequence(items[first.get .. end.get])
            : Meaning.invalid;
    }
    if (base.isValue)
        scope_.notImplemented(node, "a slice at compile time");
    return base.isType && isWhole
        ? Meaning(elaboration.arrayOf(base.type))
        : Meaning.invalid;
}


// The number at `node`, where `$` is the length of `sequence`.
private Nullable!ulong indexIn(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning sequence,
) {
    const outer = elaboration.indexedSequence;
    elaboration.indexedSequence = sequence;
    scope(exit) elaboration.indexedSequence = outer;
    const index = oneMeaningOf(elaboration, scope_, node);
    return sizeOf(elaboration, scope_, index, node);
}


private Meaning length(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const sequence = elaboration.indexedSequence;
    if (!sequence.isSequence)
        scope_.notImplemented(
            node,
            "the length of something that is not a sequence",
        );
    return ofSize(elaboration, elaboration.itemsOf(sequence).length);
}


// `size` as a value of the type of `.length` and `.sizeof`.
package Meaning ofSize(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ulong size,
) {
    return elaboration.ofValue(TypedValue(Type(BasicType.ulong_), size));
}


// The value of `meaning`, which is what `node` means, as a size, or null when
// it is not one.
package Nullable!ulong sizeOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Meaning meaning,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.checking: convertedMeaning;

    const type = Type(BasicType.ulong_);
    const size = convertedMeaning(elaboration, scope_, meaning, type, node);
    return size.isValue
        ? elaboration.valueOf(size).bits.nullable
        : Nullable!ulong.init;
}


private Meaning addressMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const operand = meaningOf(elaboration, scope_, scope_.firstChild(node));
    // A function has an address, but this frontend has no meaning for a
    // function. Nothing else that is known at compile time has one.
    if (operand.isSequence)
        scope_.notImplemented(node, "`&` before a sequence");
    return Meaning.invalid;
}


private Meaning dereferenced(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const operand =
        oneMeaningOf(elaboration, scope_, scope_.firstChild(node));
    if (!operand.isValue)
        return Meaning.invalid;
    const type = elaboration.valueOf(operand).type;
    // The value itself cannot be read at compile time: only its type is.
    if (type.isAny(BasicType.null_))
        return elaboration.ofValue(TypedValue(Type(BasicType.noreturn_)));
    if (elaboration.kindOf(type) == TypeTable.Kind.pointer)
        scope_.notImplemented(node, "`*` at compile time");
    return Meaning.invalid;
}


// The value of the function literal at `node`, whose body is checked.
private Meaning literalMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.requests: isValidLiteral;

    if (!isValidLiteral(elaboration, scope_, scope_.node(node).template_))
        return Meaning.invalid;
    const type = elaboration.declared(
        TypeTable.Kind.functionLiteral,
        elaboration.addDeclaredType(scope_, node),
    );
    return elaboration.ofValue(TypedValue(type));
}
