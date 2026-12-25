module snakebite.frontends.rules.compiletime;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning, TypedValue;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, IndexParts, IsParts, Node, OperandParts, SliceParts,
    Template;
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
    import snakebite.frontends.rules.checking: checkedMeaning, readMeaning;
    import snakebite.frontends.rules.istests: isMeaning;
    import snakebite.frontends.rules.names: moduleMeaning, slotMeaning;
    import snakebite.frontends.rules.requests: instanceMeaning;
    import snakebite.frontends.rules.traits: traitsMeaning;
    import snakebite.frontends.rules.withs: memberOfWith;

    const item = scope_.node(node);
    const canBeOfWith = elaboration.withs.length != 0
        && (item.kind == Node.Kind.slot || item.kind == Node.Kind.name);
    if (canBeOfWith) {
        const member = memberOfWith(elaboration, scope_, node);
        if (member != Meaning.unset)
            return member;
    }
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
        case dot, index, slice, call, assign, prefixStep, postfixStep,
                addressOf, dereference:
            return readMeaning(elaboration, scope_, node);

        case obsoleteType:
            return Meaning.invalid;
        case basicType:
            return Meaning(Type(item.type));
        case qualified: {
            const child = scope_.firstChild(node);
            const type = typeAt(elaboration, scope_, child);
            if (!type.isNull)
                return Meaning(
                    elaboration.qualified(type.get, item.qualifiers),
                );
            // dmd accepts some of these, such as `const(void[int]*)`, although
            // it refuses `void[int]*`.
            if (hasNext(scope_.node(child).kind))
                scope_.notImplemented(
                    node,
                    "a qualifier on a type that is not valid",
                );
            return Meaning.invalid;
        }
        case pointer: {
            const child = scope_.firstChild(node);
            // D has no pointer to a sequence, also not to one type in it.
            if (meaningOf(elaboration, scope_, child).isSequence)
                return Meaning.invalid;
            const next = typeAt(elaboration, scope_, child);
            return next.isNull
                ? Meaning.invalid
                : Meaning(elaboration.pointerTo(next.get));
        }
        case typeof_:
            return typeOf(elaboration, scope_, node);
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
        case otherLiteral:
            scope_.notImplemented(
                node,
                "a floating point value at compile time",
            );
        case string_:
            return stringMeaning(elaboration, scope_, item);
        case not: {
            const operand = scope_.firstChild(node);
            const truth = truthOf(elaboration, scope_, operand, reads);
            return truth.isNull ? Meaning.invalid : Meaning.ofBool(!truth.get);
        }
        case andAnd, orOr:
            return logical(elaboration, scope_, node, reads);
        case binary, unary, conditional, cast_:
            return checkedMeaning(elaboration, scope_, node);
        case functionLiteral:
            return literalMeaning(elaboration, scope_, node);
        case namedArgument:
            scope_.notImplemented(node, "a named argument");
        case arrayLiteral:
            scope_.notImplemented(node, "an array literal at compile time");
        case comma:
            scope_.notImplemented(node, "a `,` at compile time");
        case missing:
            elaboration.stopAt(scope_, node);

        case parameter, plainName, absent, break_, continue_, typeKeyword,
                templateRecord, importedName, foreachForm, variable,
                uninitialized, compound, expression, if_, while_, do_, for_,
                with_,
                return_, alias_, enumConstant, enumType, enumMember,
                aggregate, field, template_, templateParameter, aliasAssign,
                staticIf, staticForeach, staticAssert, assert_:
            internalFailure("this node is not a type or an expression");
    }
}


// The value of the string literal `item`.
private Meaning stringMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Node item,
) {
    import snakebite.frontends.rules.strings: stringTypeOf, transcoded;

    const postfix = scope_.postfixOf(item);
    const element = postfix == BasicType.void_ ? BasicType.char_ : postfix;
    const bits = transcoded(elaboration, scope_.stringOf(item), element);
    return bits.isNull
        ? Meaning.invalid
        : elaboration.ofValue(
            TypedValue(stringTypeOf(elaboration, element), bits.get),
        );
}


// Whether a node of the kind `kind` can make a type from another type.
private bool hasNext(in Node.Kind kind) @safe @nogc nothrow pure {
    return kind == Node.Kind.pointer || kind == Node.Kind.slice
        || kind == Node.Kind.index;
}


// What the node at `node` means where D needs one thing. A sequence of one
// item is not that item: D permits it in some of these places only.
package Meaning oneMeaningOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Reads reads = Reads.all,
) {
    const meaning = meaningOf(elaboration, scope_, node, reads);
    if (meaning.isSequence)
        scope_.notImplemented(node, "a sequence in the place of one thing");
    if (meaning.isLocal || meaning.isRuntime || meaning.isField)
        scope_.notImplemented(
            node,
            "a value at compile time that a function gives",
        );
    return meaning;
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


// Whether the condition at `node` is true, or null when it is not valid.
package Nullable!bool truthOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Reads reads = Reads.whatDecides,
) {
    const meaning = oneMeaningOf(elaboration, scope_, node, reads);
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
    // Not `auto`, which is `const` here: each operand can change it.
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
    import snakebite.frontends.rules.checking: checkedType;

    const child = scope_.firstChild(node);
    // The type of an expression such as `1 / 0` needs no value of it.
    if (scope_.node(child).isOperator) {
        const type = checkedType(elaboration, scope_, child);
        return type.isNull ? Meaning.invalid : Meaning(type.get);
    }
    const meaning = meaningOf(elaboration, scope_, child);
    final switch (meaning.kind) with (Meaning.Kind) {
        case none, type:
            return Meaning.invalid;
        case value:
            return Meaning(elaboration.valueOf(meaning).type);
        case symbol:
            if (isFunction(elaboration, meaning))
                scope_.notImplemented(node, "the type of a function");
            // D gives a template the type `void`.
            return Meaning(Type(BasicType.void_));
        case sequence:
            return typesOf(elaboration, scope_, node, meaning);
        case function_:
            return Meaning(functionType(elaboration, scope_, node));
        case local:
            return Meaning(elaboration.locals[meaning.local].type);
        case runtime:
            return Meaning(meaning.runtimeType);
        case field: {
            const type = checkedType(elaboration, scope_, child);
            return type.isNull ? Meaning.invalid : Meaning(type.get);
        }
    }
}


// The types of the items of the sequence `items`, which the expression at
// `node` has.
private Meaning typesOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning items,
) {
    const numItems = elaboration.itemsOf(items).length;
    const first = elaboration.numHeld;
    scope(exit) elaboration.releaseFrom(first);
    foreach (i; 0 .. numItems) {
        const item = elaboration.itemsOf(items)[i];
        if (!item.isField && !item.isValue)
            scope_.notImplemented(node, "the types of a sequence");
        const type = item.isField
            ? elaboration.fields[item.field].type
            : elaboration.valueOf(item).type;
        elaboration.hold(Meaning(type));
    }
    return elaboration
        .ofSequence(elaboration.heldFrom(first)[0 .. numItems]);
}


private bool isFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    const symbol = elaboration.symbolOf(meaning);
    return elaboration
        .scopeOf(symbol.module_)
        .template_(symbol.template_)
        .form == Template.Form.function_;
}


// The type of a function that the expression at `node` is. The rules know
// nothing of it but that it is a type.
private Type functionType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    return elaboration.declared(
        TypeTable.Kind.functionLiteral,
        elaboration.addDeclaredType(scope_, node),
    );
}


// `a[b]`, where `base` is what `a` means: an item of a sequence, or the type of
// an array.
package Meaning indexed(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning base,
) {
    const parts = scope_.parts!IndexParts(node);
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

    const index = meaningOf(elaboration, scope_, parts.index);
    // D has no table whose keys are a sequence.
    if (index.isSequence)
        return Meaning.invalid;
    if (index.isType) {
        // Neither the keys nor the values of a table can be `void`.
        const isTable = !base.type.isAny(BasicType.void_)
            && !index.type.isAny(BasicType.void_);
        return isTable
            ? Meaning(elaboration.associativeArrayOf(base.type, index.type))
            : Meaning.invalid;
    }
    const length = sizeOf(elaboration, scope_, index, parts.index);
    if (length.isNull)
        return Meaning.invalid;
    if (isTooLarge(elaboration, scope_, node, base.type, length.get))
        return Meaning.invalid;
    return Meaning(elaboration.staticArrayOf(base.type, length.get));
}


// Whether `length` elements of the type `element` are more than D permits for
// a static array.
private bool isTooLarge(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type element,
    in ulong length,
) {
    import core.checkedint: mulu;
    import snakebite.frontends.rules.layouts: layoutOf;

    if (!isMeasured(elaboration, element))
        return false;
    enum greatestSize = ulong(int.max);
    const layout = layoutOf(elaboration, scope_, node, element);
    bool isOverflow;
    const size = mulu(layout.size, length, isOverflow);
    return isOverflow || size > greatestSize;
}


// Whether D looks at the size of the type `element` when it makes an array of
// it.
private bool isMeasured(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type element,
) {
    final switch (elaboration.kindOf(element)) with (TypeTable.Kind) {
        case basic:
            return element.basic != BasicType.null_;
        case struct_, union_:
            // An aggregate has no size yet where one of its fields is read.
            return !elaboration.isBeingRead(element);
        case enum_:
            return isMeasured(elaboration, elaboration.nextOf(element));
        case pointer, dynamicArray, staticArray, associativeArray:
            return true;
        case functionLiteral, placeholder:
            return false;
    }
}


// `a[]` or `a[b .. c]`, where `base` is what `a` means: a part of a sequence,
// or the type of an array.
package Meaning sliced(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning base,
) {
    const parts = scope_.parts!SliceParts(node);
    const isWhole = scope_.isAbsent(parts.first);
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


// The meaning of `*a` at `node`, where `operand` is what `a` means.
package Meaning dereferenced(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning operand,
) {
    if (operand.isSequence)
        scope_.notImplemented(node, "`*` before a sequence");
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
    import snakebite.frontends.rules.functions: checkedLiteral;

    if (!checkedLiteral(elaboration, scope_, node).isValid)
        return Meaning.invalid;
    return elaboration.ofValue(
        TypedValue(functionType(elaboration, scope_, node)),
    );
}
