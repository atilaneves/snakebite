module snakebite.frontends.rules.compiletime;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Reads, Scope;
import snakebite.frontends.rules.enums: successorAt;
import snakebite.frontends.rules.functiontypes: functionTypeAt;
import snakebite.frontends.rules.meanings: isZeroOfBits, Meaning, TypedValue;
import snakebite.frontends.rules.mergedtypes: checkTables;
import snakebite.frontends.rules.typetable:
    combined, isDeclaredByName, Type, TypeTable;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, ConditionalParts, IndexParts, isFloating, isIntegerOrVoid,
    IsParts, makesContainerType, Node, OperandParts, Qualifiers, SliceParts,
    Template;
import snakebite.frontends.syntax.types: functionTypeMessage;
import std.typecons: nullable, Nullable;


// What the type or the expression at `node` means at compile time. Most nodes
// that the rules ask about are a basic type or a name of the function or the
// template that they are in, so these cases have no call.
pragma(inline, true)
package(snakebite.frontends) Meaning meaningOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    imported!"snakebite.frontends.rules.analysisorder".DeclarationSite* target = null,
    in bool isSelection = false,
) {
    const kind = scope_.node(node).kind;
    if (kind == Node.Kind.basicType)
        return Meaning(Type(scope_.node(node).type));
    const isOwnSlot = kind == Node.Kind.slot && !elaboration.isInWith
        && scope_.node(node).slotUse.depth == 0;
    if (isOwnSlot) {
        const slot = scope_.node(node).slotUse.slot;
        const known = elaboration.meaningIn(scope_, slot);
        if (known.isValid)
            return known;
    }
    return anyMeaningOf(elaboration, scope_, node, target, isSelection);
}


// As `meaningOf`, for each expression.
private Meaning anyMeaningOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    imported!"snakebite.frontends.rules.analysisorder".DeclarationSite* target,
    in bool isSelection,
) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.analysisorder: checkDelegateOrder;
    import snakebite.frontends.rules.checking: checkedMeaning, readMeaning;
    import snakebite.frontends.rules.istests: isMeaning;
    import snakebite.frontends.rules.modulenames: propertyOfModule;
    import snakebite.frontends.rules.names:
        globalMeaning, lateMeaning, memberOfModule, moduleMeaningAt, NameRead,
        outerMeaning, QualifiedRead, slotMeaning;
    import snakebite.frontends.rules.requests: instanceMeaning;
    import snakebite.frontends.rules.arrayconstants: arrayMeaning;
    import snakebite.frontends.rules.mixins: ofPart;
    import snakebite.frontends.rules.traits: traitsMeaning;
    import snakebite.frontends.rules.withs: memberOfWith;
    import snakebite.frontends.syntax.representation: DotParts;
    import std.conv: text;

    const item = scope_.node(node);
    const member = memberOfWith(elaboration, scope_, node);
    if (member != Meaning.unset)
        return member;
    final switch (item.kind) with (Node.Kind) {
        case mixedPart:
            return ofPart!meaningOf(
                elaboration,
                scope_,
                node,
                Meaning.invalid,
            );
        case slot:
            return slotMeaning(elaboration, scope_, node);
        case lateName:
            return lateMeaning(elaboration, scope_, node);
        case name:
            if (isSelection)
                return moduleMeaningAt(
                    elaboration,
                    scope_,
                    item.name,
                    scope_.positionOf(node),
                    NameRead.selection,
                    target,
                );
            return outerMeaning(elaboration, scope_, item.name, node, target);
        case moduleScope: {
            const property = propertyOfModule(elaboration, scope_, node);
            return property == Meaning.unset
                ? globalMeaning(elaboration, scope_, scope_.firstChild(node), target)
                : property;
        }
        case instance:
            return instanceMeaning(elaboration, scope_, node);
        case is_:
            return isMeaning(elaboration, scope_, node, isSelection);
        case traits:
            return traitsMeaning(elaboration, scope_, node);
        case dot:
            if (isSelection) {
                const start = scope_.firstChild(node);
                const base =
                    meaningOf(elaboration, scope_, start, null, isSelection);
                if (base == Meaning.pendingSelection)
                    return base;
                if (base.isModule) {
                    const part = scope_.parts!DotParts(node);
                    const identifier = scope_.identifierAt(part.name);
                    return memberOfModule(
                        elaboration, scope_, node, base, identifier, target,
                        QualifiedRead.selection,
                    );
                }
            }
            goto case index;
        case index, slice, call, assign, prefixStep, postfixStep,
                addressOf, dereference, super_, new_, typeid_:
            return readMeaning(elaboration, scope_, node);
        case fileName, lineNumber:
            return placeMeaning(elaboration, scope_, item.kind, node);

        case obsoleteType:
            return Meaning.invalid;
        case basicType:
            return Meaning(Type(item.type));
        case qualified: {
            // D applies adjacent qualifiers together before it merges the
            // type. A named alias already has a type that D merged.
            // `auto`: the loop combines the qualifiers.
            auto qualifiers = item.qualifiers;
            // `auto`: the loop moves it past the qualifiers.
            auto child = scope_.firstChild(node);
            while (scope_.node(child).kind == Node.Kind.qualified) {
                qualifiers = combined(qualifiers, scope_.node(child).qualifiers);
                child = scope_.firstChild(child);
            }
            // It is read one time: each level of a type that is read two times
            // makes the time for the inner one twice as long.
            const written =
                meaningOf(elaboration, scope_, child, null, isSelection);
            if (written == Meaning.pendingSelection)
                return written;
            // dmd drops the qualifier of a name that is no type.
            const isNamed = isName(scope_.node(child).kind)
                && written.isValid && !written.isType && !written.isSequence;
            if (isNamed)
                return written;
            const inner = asOneMeaning(elaboration, scope_, written, child);
            checkTables(scope_, node);
            if (inner.isType) {
                const type = elaboration.qualified(inner.type, qualifiers);
                checkDelegateOrder(elaboration, scope_, node, type);
                return Meaning(type);
            }
            // dmd accepts some of these, such as `const(void[int]*)`, although
            // it refuses `void[int]*`.
            if (scope_.node(child).kind.makesContainerType)
                scope_.notImplemented(
                    node,
                    "a qualifier on a type that is not valid",
                );
            // dmd reads a name in the parentheses as a value in some places.
            if (inner.isValid)
                scope_.notImplemented(node, "a qualifier on a value");
            return Meaning.invalid;
        }
        case pointer: {
            const child = scope_.firstChild(node);
            const inner =
                meaningOf(elaboration, scope_, child, null, isSelection);
            if (inner == Meaning.pendingSelection)
                return inner;
            // D has no pointer to a sequence, also not to one type in it.
            if (inner.isSequence)
                return Meaning.invalid;
            const next = asOneMeaning(elaboration, scope_, inner, child);
            return next.isType
                ? Meaning(elaboration.pointerTo(next.type))
                : Meaning.invalid;
        }
        case functionType:
            return functionTypeAt(elaboration, scope_, node);
        case typeof_: {
            const meaning = typeOf(elaboration, scope_, node, isSelection);
            // dmd looks for the name after such a `typeof` in the declaration
            // of the type, which has no qualifier (`visitTypeof` in
            // `typesem.d`).
            const isUnqualified = item.isInType && meaning.isType
                && elaboration.kindOf(meaning.type).isDeclaredByName;
            return isUnqualified ? Meaning(meaning.type.unqualified) : meaning;
        }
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
        case floating_:
            return elaboration.ofValue(TypedValue(
                Type(item.type),
                elaboration.bitsOf(scope_.realOf(item)),
            ));
        case string_:
            return stringMeaning(elaboration, scope_, item);
        case successor:
            return successorAt(elaboration, scope_, node);
        case not: {
            const operand = scope_.firstChild(node);
            const truth = truthOf(elaboration, scope_, operand);
            return truth.isNull ? Meaning.invalid : Meaning.ofBool(!truth.get);
        }
        case andAnd, orOr: {
            const truth = logicalTruth!truthOf(elaboration, scope_, node);
            return truth.isNull ? Meaning.invalid : Meaning.ofBool(truth.get);
        }
        case binary, unary, conditional, cast_:
            return checkedMeaning(elaboration, scope_, node);
        case functionLiteral:
            return literalMeaning(elaboration, scope_, node);
        case namedArgument:
            scope_.notImplemented(node, "a named argument");
        case arrayLiteral:
            // Only the type counts there, and an element can be a variable.
            if (elaboration.isInTypeof)
                return readMeaning(elaboration, scope_, node);
            return arrayMeaning(elaboration, scope_, node);
        case comma:
            scope_.notImplemented(node, "a `,` at compile time");
        case missing:
            elaboration.stopAt(scope_, node);

        case parameter, parameterType, plainName, absent, break_, continue_,
                breakTo, continueTo, goto_, gotoDefault, typeKeyword,
                templateRecord, importedName, foreachForm, variableRecord,
                variable, uninitialized, compound, expression, if_, while_, do_,
                for_, switch_, finalSwitch, case_, caseRange, default_,
                gotoCase, label, foreach_, with_, return_, throw_, alias_,
                enumConstant,
                enumType, enumMember, aggregate, bases, field, template_,
                templateParameter, aliasAssign, staticVariable, staticIf,
                staticForeach, staticAssert, assert_, attribute, fullImport,
                message, expansion, templateMixin, scopeGuard, tryFinally:
            internalFailure("this node is not a type or an expression");
    }
}


// Whether a node of the kind `kind` names something. It can have a qualifier
// before it, as in `const shared a`.
package bool isName(in Node.Kind kind) @safe @nogc nothrow pure {
    with (Node.Kind)
        return kind == name || kind == slot || kind == lateName
            || kind == moduleScope || kind == dot || kind == instance
            || kind == qualified;
}


// What `__FILE__` or `__LINE__`, which `kind` is the node of, means in the
// place of the node at `node`.
package Meaning placeMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Node.Kind kind,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.meanings: bitsOf;
    import snakebite.frontends.rules.strings: stringTypeOf;

    if (kind == Node.Kind.lineNumber) {
        const line = elaboration.lineOf(scope_, node);
        return elaboration.ofValue(TypedValue(Type(BasicType.int_), line));
    }
    const type = stringTypeOf(elaboration, BasicType.char_);
    const text = elaboration.ofText(elaboration.fileNameOf(scope_, node));
    return elaboration.ofValue(TypedValue(type, bitsOf(text)));
}


// The value of the string literal `item`.
private Meaning stringMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Node item,
) {
    import snakebite.frontends.rules.meanings: bitsOf, keptTypeBit;
    import snakebite.frontends.rules.strings: stringTypeOf, transcoded;

    const postfix = scope_.postfixOf(item);
    const element = postfix == BasicType.void_ ? BasicType.char_ : postfix;
    const text = transcoded(elaboration, scope_.stringOf(item), element);
    if (text.isNone)
        return Meaning.invalid;
    const hasSuffix = postfix != BasicType.void_;
    const bits = hasSuffix ? bitsOf(text) | keptTypeBit : bitsOf(text);
    const type = stringTypeOf(elaboration, element);
    return elaboration.ofValue(TypedValue(type, bits));
}


// What the node at `node` means where D needs one thing. A sequence of one
// item is not that item: D permits it in some of these places only. `wanted` is
// as for `evaluated`.
package Meaning oneMeaningOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Nullable!Type wanted = Nullable!Type.init,
    imported!"snakebite.frontends.rules.evaluation".PreparedEvaluation* prepared = null,
) {
    import snakebite.frontends.rules.arrayconstants: arrayMeaning;
    import snakebite.frontends.rules.evaluation: evaluated;
    import snakebite.frontends.rules.mixins: unmixed;

    const part = unmixed(elaboration, scope_, node);
    if (part.isNone)
        return Meaning.invalid;
    const item = scope_.node(part);
    // For a later run, emit the operator and its operands in one read.
    if (item.kind == Node.Kind.call || (prepared !is null && item.isOperator))
        return evaluated(elaboration, scope_, part, wanted, prepared);
    if (item.kind == Node.Kind.arrayLiteral && prepared !is null)
        return arrayMeaning(elaboration, scope_, part, prepared);
    const meaning = meaningOf(elaboration, scope_, part);
    return asOneMeaning(elaboration, scope_, meaning, part, wanted, prepared);
}


// As `oneMeaningOf`, where `meaning` is what the node at `node`, which is no
// call, means.
private Meaning asOneMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Meaning meaning,
    in NodeIndex node,
    in Nullable!Type wanted = Nullable!Type.init,
    imported!"snakebite.frontends.rules.evaluation".PreparedEvaluation* prepared = null,
) {
    // Most are one of these.
    if (meaning.isType || meaning.isValue)
        return meaning;
    return otherMeaningOf(elaboration, scope_, meaning, node, wanted, prepared);
}


// As above, for the expression at `node` that means `meaning`, which is no type
// and no value.
pragma(inline, false)
private Meaning otherMeaningOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Meaning meaning,
    in NodeIndex node,
    in Nullable!Type wanted,
    imported!"snakebite.frontends.rules.evaluation".PreparedEvaluation* prepared = null,
) {
    import snakebite.frontends.rules.checking: ofLocal;
    import snakebite.frontends.rules.evaluation: withValue;
    import snakebite.frontends.rules.variables: ofVariable;

    if (meaning.isSequence)
        scope_.notImplemented(node, "a sequence in the place of one thing");
    if (meaning.isField)
        scope_.notImplemented(node, fieldAlone);
    if (meaning.isVariable)
        return ofVariable(elaboration, scope_, meaning.variable, node);
    return meaning.isLocal
        ? ofLocal(elaboration, scope_, meaning, node)
        : withValue(elaboration, scope_, meaning, node, wanted, prepared);
}


// As `oneMeaningOf`, where D needs a value: one of `wanted`, if that is not
// null. A function that needs no argument gives one.
package Meaning valueMeaningOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Nullable!Type wanted = Nullable!Type.init,
    imported!"snakebite.frontends.rules.evaluation".PreparedEvaluation* prepared = null,
) {
    const meaning = oneMeaningOf(elaboration, scope_, node, wanted, prepared);
    return meaning.isValue
        ? meaning
        : calledMeaning(elaboration, scope_, meaning, node, wanted, prepared);
}


// What the function that the expression at `node` means, `meaning`, gives, or
// `meaning` if it is none.
pragma(inline, false)
private Meaning calledMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Meaning meaning,
    in NodeIndex node,
    in Nullable!Type wanted,
    imported!"snakebite.frontends.rules.evaluation".PreparedEvaluation* prepared,
) {
    import snakebite.frontends.rules.evaluation: evaluated;
    import snakebite.frontends.rules.plainfunctions: isFunctionSymbol;

    const isFunction =
        meaning.isFunction || isFunctionSymbol(elaboration, meaning);
    return isFunction
        ? evaluated(elaboration, scope_, node, wanted, prepared)
        : meaning;
}


package enum valueOfFunction = "a value at compile time that a function gives";


package enum fieldAlone = "a field with no value that has it";


// The type at `node`, or null when it is not a valid type.
package Nullable!Type typeAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const meaning = meaningOf(elaboration, scope_, node);
    return typeOfMeaning(elaboration, scope_, meaning, node);
}


// As above, where `meaning` is what the source at `node` means.
pragma(inline, true)
package Nullable!Type typeOfMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Meaning meaning,
    in NodeIndex node,
) {
    if (meaning.isType) {
        if (elaboration.hasOpaqueEnum)
            checkValues(elaboration, scope_, node, meaning.type);
        return meaning.type.nullable;
    }
    if (!meaning.isValue)
        otherMeaningOf(
            elaboration,
            scope_,
            meaning,
            node,
            Nullable!Type.init,
        );
    return Nullable!Type.init;
}


// Stops when `type`, which the source at `node` uses for values, is an enum with
// no members or refers to one. dmd refuses only some of these values.
private void checkValues(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    Type type,
) {
    import snakebite.frontends.rules.enums: isOpaque;

    // `typeAt` stays small without its code.
    pragma(inline, false);

    // `auto`: the loop goes to the innermost type.
    auto kind = elaboration.kindOf(type);
    while (kind == TypeTable.Kind.pointer
            || kind == TypeTable.Kind.dynamicArray
            || kind == TypeTable.Kind.staticArray) {
        type = elaboration.nextOf(type);
        kind = elaboration.kindOf(type);
    }
    if (kind == TypeTable.Kind.enum_ && isOpaque(elaboration, type))
        scope_.notImplemented(node, "a value of an enum with no members");
}


// Whether the operand of a condition at `node` is true, or null when it is not
// valid.
package Nullable!bool truthOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const meaning = valueMeaningOf(elaboration, scope_, node);
    return truthOfValue(elaboration, scope_, node, meaning);
}


private Nullable!bool truthOfValue(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning meaning,
) {
    checkOperand(scope_, meaning, node);
    if (!meaning.isValue)
        return Nullable!bool.init;
    const value = elaboration.valueOf(meaning);
    if (value.type.basicOfValues.isFloating)
        return nullable(!isZeroOfBits(value.bits));
    if (value.type.basicOfValues > BasicType.dchar_)
        scope_.notImplemented(node, conditionOfOther);
    return nullable(value.bits != 0);
}


private enum conditionOfOther = "a condition that is not an integer";


// Stops when `operand`, which is what the operand at `node` means, is a type.
// dmd takes a type as a value of that type for some operators and some types,
// and this frontend does not know for which. It is a short read, see
// `CONTEXT.md`.
pragma(inline, true)
package void checkOperand(
    in Scope scope_,
    in Meaning operand,
    in NodeIndex node,
) @safe {
    if (operand.isType)
        scope_.notImplemented(node, "a type as an operand");
}


// Stops when dmd can refuse `type`, which the `[]` or `[a]` at `node` makes,
// because it reads the text as an expression: it then looks for an operator of
// the type with members in it.
private void checkBrackets(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Type type,
    in NodeIndex node,
) {
    if (scope_.node(node).isInExpression && isOfMembers(elaboration, type))
        scope_.notImplemented(node, "an array type in an expression");
    // D has no array of functions, but it has one of pointers to them.
    if (elaboration.kindOf(type) == TypeTable.Kind.functionLiteral)
        scope_.notImplemented(node, "an array of functions");
}


// Whether `type` has members, or is made of a type that has them without a
// pointer.
private bool isOfMembers(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case struct_, union_, class_, interface_:
            return true;
        case dynamicArray, staticArray, associativeArray, enum_:
            return isOfMembers(elaboration, elaboration.nextOf(type));
        case basic, pointer, functionLiteral, function_, delegate_, parameter,
                placeholder:
            return false;
    }
}


// Whether the condition at `node` of a declaration such as a `static if` is
// true, or null when it is not valid. D reads only what decides it, also in a
// `?:`.
package Nullable!bool staticCondition(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    bool* pendingSelection = null,
) {
    import snakebite.frontends.rules.mixins: ofPart;

    Nullable!bool readOperand(
        ref Elaboration!Lookup elaboration,
        in Scope scope_,
        in NodeIndex node,
    ) {
        return staticCondition(elaboration, scope_, node, pendingSelection);
    }
    const inside = scope_.reading(Reads.whatDecides);
    final switch (scope_.node(node).conditionForm) with (Node.ConditionForm) {
        case not: {
            const operand = scope_.firstChild(node);
            const truth = readOperand(elaboration, inside, operand);
            return truth.isNull ? truth : nullable(!truth.get);
        }
        case logical:
            return logicalTruth!readOperand(elaboration, inside, node);
        case conditional: {
            const parts = scope_.parts!ConditionalParts(node);
            const truth = readOperand(elaboration, inside, parts.condition);
            if (truth.isNull)
                return truth;
            const chosen = truth.get ? parts.first : parts.second;
            return readOperand(elaboration, inside, chosen);
        }
        case mixedPart:
            return ofPart!readOperand(
                elaboration,
                scope_,
                node,
                Nullable!bool.init,
            );
        case is_:
            if (pendingSelection !is null) {
                const result = meaningOf(
                    elaboration, inside, node, null, /*isSelection*/ true,
                );
                if (result == Meaning.pendingSelection) {
                    *pendingSelection = true;
                    return Nullable!bool.init;
                }
                return truthOfValue(elaboration, inside, node, result);
            }
            goto case boolean;
        case boolean, other:
            return truthOf(elaboration, inside, node);
    }
}


// The truth of the `&&` or `||` at `node`, or null when it is not valid.
// `operandTruth` gives the one of an operand. The operands of a chain, as in
// `a && b && c`, are read in a loop, as `branchOnLeft` does.
pragma(inline, true)
private Nullable!bool logicalTruth(alias operandTruth, Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.conditions: decidingValueOf;

    const deciding = decidingValueOf(scope_.node(node).kind);
    // `auto`: a loop goes over it.
    auto chain = scope_.leftChain(node);
    // Not `auto`, which is `const` here: each operand can change it.
    Nullable!bool truth = operandTruth(elaboration, scope_, chain.operand);
    foreach (each; chain) {
        if (truth.isNull)
            return truth;
        const right = scope_.parts!OperandParts(each).right;
        if (truth.get != deciding)
            truth = operandTruth(elaboration, scope_, right);
        else if (!isValidDropped(elaboration, scope_, right))
            return Nullable!bool.init;
    }
    return truth;
}


// Whether D accepts the operand at `node`, which it does not evaluate because
// the one before it decides. The operand can have an operation with no value,
// such as `1 / 0`.
private bool isValidDropped(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.checking: checkedType;

    if (scope_.reads == Reads.whatDecides || cannotFail(scope_, node))
        return true;
    if (!scope_.node(node).isOperator)
        return !truthOf(elaboration, scope_, node).isNull;
    const type = checkedType(elaboration, scope_, node);
    if (type.isNull)
        return false;
    const basic = type.get.basicOfValues;
    if (!basic.isIntegerOrVoid || basic == BasicType.void_)
        scope_.notImplemented(node, conditionOfOther);
    return true;
}


// Whether the expression at `node` is made only of parts that cannot have an
// error, because an error in them is an answer.
private bool cannotFail(in Scope scope_, in NodeIndex node)
    @safe @nogc nothrow pure
{
    final switch (scope_.node(node).conditionForm) with (Node.ConditionForm) {
        case boolean:
            return true;
        case not:
            return cannotFail(scope_, scope_.firstChild(node));
        case is_: {
            // An error in the type that the tested one is compared with is an
            // error of the program.
            const pattern = scope_.parts!IsParts(node).pattern;
            return scope_.isAbsent(pattern)
                || scope_.node(pattern).kind == Node.Kind.typeKeyword;
        }
        case logical: {
            // `auto`: a loop goes over it.
            auto chain = scope_.leftChain(node);
            if (!cannotFail(scope_, chain.operand))
                return false;
            foreach (each; chain)
                if (!cannotFail(scope_, scope_.parts!OperandParts(each).right))
                    return false;
            return true;
        }
        case conditional, mixedPart, other:
            return false;
    }
}


private Meaning typeOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in bool isSelection,
) {
    import snakebite.frontends.rules.aggregates: typeOfField;
    import snakebite.frontends.rules.checking: checkedType, uncalledMeaning;
    import snakebite.frontends.rules.mixins: unmixed;
    import snakebite.frontends.syntax.restored: setUntilEnd;

    // D does not check the attributes of what a `typeof` calls.
    const outer = elaboration.isInTypeof.setUntilEnd(true);
    const outerIsInOperand = elaboration.isInOperand.setUntilEnd(true);
    const inside = scope_.reading(Reads.all).inTypeof;
    const child = unmixed(elaboration, inside, scope_.firstChild(node));
    if (child.isNone)
        return Meaning.invalid;
    // The type of an expression such as `1 / 0` needs no value of it.
    if (scope_.node(child).isOperator) {
        const type = checkedType(elaboration, inside, child);
        return type.isNull ? Meaning.invalid : Meaning(type.get);
    }
    if (scope_.node(child).kind == Node.Kind.dereference) {
        const operand = meaningOf(
            elaboration, inside, scope_.firstChild(child), null, isSelection,
        );
        if (operand == Meaning.pendingSelection)
            return operand;
        // dmd takes the type of a pointer as a pointer here.
        const isPointer = operand.isType
            && elaboration.kindOf(operand.type) == TypeTable.Kind.pointer;
        if (isPointer) {
            const next = elaboration.nextOf(operand.type);
            return next.isAny(BasicType.void_)
                ? Meaning.invalid
                : Meaning(next);
        }
    }
    // A probe for an uncalled member can reach the module of that member.
    const selected = isSelection
        ? meaningOf(elaboration, inside, child, null, isSelection)
        : Meaning.unset;
    if (selected == Meaning.pendingSelection)
        return selected;
    if (uncalledMeaning(elaboration, inside, child) != Meaning.unset)
        scope_.notImplemented(node, "the type of a function");
    const meaning = isSelection
        ? selected
        : meaningOf(elaboration, inside, child);
    final switch (meaning.kind) with (Meaning.Kind) {
        case none, type, module_:
            return Meaning.invalid;
        case value:
            return Meaning(elaboration.valueOf(meaning).type);
        case symbol:
            if (isPlainFunction(elaboration, meaning))
                scope_.notImplemented(node, functionTypeMessage);
            // D gives a template the type `void`.
            return Meaning(Type(BasicType.void_));
        case container:
            return Meaning(Type(BasicType.void_));
        case sequence:
            return typesOf(elaboration, scope_, node, meaning);
        case function_:
            return isProperty(elaboration, meaning)
                ? Meaning(elaboration.functionAt(meaning.function_).returnType)
                : Meaning(functionType(elaboration, scope_, node));
        case local:
            return Meaning(elaboration.locals[meaning.local].type);
        case variable:
            return Meaning(elaboration.variableAt(meaning.variable).type);
        case runtime, runtimeSlice, runtimeOfEnum:
            return Meaning(elaboration.runtimeTypeOf(meaning));
        case field: {
            // In a member, a name alone is the field of `this`.
            if (!scope_.node(child).isIdentifier)
                return Meaning(typeOfField(elaboration, meaning));
            const type = checkedType(elaboration, scope_, child);
            return type.isNull ? Meaning.invalid : Meaning(type.get);
        }
    }
}


// The types of the items of `sequence`, which `node` asks for.
private Meaning typesOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning sequence,
) {
    import snakebite.frontends.rules.aggregates: typeOfField;

    scope held = elaboration.startHolding;
    foreach (i; 0 .. elaboration.itemsOf(sequence).length) {
        const item = elaboration.itemsOf(sequence)[i];
        if (item.isLocal)
            elaboration.hold(Meaning(elaboration.locals[item.local].type));
        else if (item.isValue)
            elaboration.hold(Meaning(elaboration.valueOf(item).type));
        else if (item.isField)
            elaboration.hold(Meaning(typeOfField(elaboration, item)));
        else
            scope_.notImplemented(node, "the types of a sequence");
    }
    return elaboration.ofSequence(elaboration.heldFrom(held.first));
}


// Whether `meaning` is a function that is no template.
package bool isPlainFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    if (!meaning.isSymbol)
        return false;
    const symbol = elaboration.symbolOf(meaning);
    return elaboration
        .scopeOf(symbol.module_)
        .template_(symbol.template_)
        .form == Template.Form.function_;
}


// Whether `function_` has the attribute `@property`.
private bool isProperty(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning function_,
) {
    const instance = elaboration.functionAt(function_.function_).instance;
    return elaboration.templateOf(instance).attributes.isProperty;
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
    import snakebite.frontends.rules.evaluation: withValue;
    import snakebite.frontends.rules.checking: stopAtFunction;
    import std.range.primitives: empty;

    const parts = scope_.parts!IndexParts(node);
    if (!base.isValid)
        return base;
    if (base.isSequence) {
        const place = indexIn(elaboration, scope_, parts.index, base);
        if (place.isNull)
            return Meaning.invalid;
        const items = elaboration.itemsOf(base);
        if (place.get < items.length)
            return scope_.node(node).isInExpression
                ? itemInExpression(elaboration, base, place.get)
                : items[place.get];
        // dmd accepts it, as long as nothing uses it.
        const isAfterType = place.get == items.length
            && (items.empty || items[$ - 1].isType)
            && scope_.node(parts.index).kind == Node.Kind.dollar;
        if (isAfterType)
            scope_.notImplemented(node, "`[$]` of a sequence");
        return Meaning.invalid;
    }
    if (base.isValue)
        scope_.notImplemented(node, "an index at compile time");
    stopAtFunction(elaboration, scope_, base, parts.base);
    if (!base.isType)
        return Meaning.invalid;
    checkBrackets(elaboration, scope_, base.type, node);

    const meaning = meaningOf(elaboration, scope_, parts.index);
    const index = withValue(elaboration, scope_, meaning, parts.index);
    // D has no table whose keys are a sequence.
    if (index.isSequence)
        return Meaning.invalid;
    if (index.isType) {
        if (scope_.node(node).isValueAsked)
            return Meaning.invalid;
        checkBrackets(elaboration, scope_, index.type, node);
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


// The item `index` of `sequence` where D reads the sequence as an expression.
// An item that is a type becomes an expression too when another item is no
// type. dmd then takes a declared type by its declaration, which has no
// qualifiers.
package Meaning itemInExpression(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning sequence,
    in size_t index,
) {
    import std.algorithm.searching: all;

    const item = elaboration.itemsOf(sequence)[index];
    if (!item.isType || item.type.qualifiers == Qualifiers.none
            || !elaboration.kindOf(item.type).isDeclaredByName)
        return item;
    return elaboration.itemsOf(sequence).all!(each => each.isType)
        ? item
        : Meaning(item.type.unqualified);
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
        case pointer, delegate_, dynamicArray, staticArray, associativeArray,
                class_, interface_:
            return true;
        case functionLiteral, function_, parameter, placeholder:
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
    if (!base.isType || !isWhole)
        return Meaning.invalid;
    checkBrackets(elaboration, scope_, base.type, node);
    return Meaning(elaboration.arrayOf(base.type));
}


// The number at `node`, where `$` is the length of `sequence`.
private Nullable!ulong indexIn(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning sequence,
) {
    import snakebite.frontends.syntax.restored: setUntilEnd;

    const outer = elaboration.indexedSequence.setUntilEnd(sequence);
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
    import snakebite.frontends.rules.checking: stopAtFunction;

    if (operand.isSequence)
        scope_.notImplemented(node, "`*` before a sequence");
    if (operand.isType && canBeDereferenced(elaboration, operand.type))
        checkOperand(scope_, operand, node);
    stopAtFunction(elaboration, scope_, operand, node);
    if (!operand.isValue)
        return Meaning.invalid;
    const type = elaboration.valuesOf(elaboration.valueOf(operand).type);
    // The value itself cannot be read at compile time: only its type is.
    if (type.isAny(BasicType.null_))
        return elaboration.ofValue(TypedValue(Type(BasicType.noreturn_)));
    const kind = elaboration.kindOf(type);
    if (kind == TypeTable.Kind.pointer || kind == TypeTable.Kind.functionLiteral)
        scope_.notImplemented(node, "`*` at compile time");
    return Meaning.invalid;
}


// Whether dmd can accept a `*` before a type that has `type` as its value.
private bool canBeDereferenced(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.aggregates: demandFields;

    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic:
            return type.basic == BasicType.null_;
        case delegate_, dynamicArray, staticArray, associativeArray:
            return false;
        case enum_:
            return canBeDereferenced(elaboration, elaboration.nextOf(type));
        case struct_, union_:
            // A field is no operator.
            demandFields(elaboration, type);
            return false;
        case pointer, class_, interface_, functionLiteral, function_, parameter,
                placeholder:
            return true;
    }
}


// The value of the function literal at `node`, whose body is checked.
private Meaning literalMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.functions: checkedLiteral;

    if (checkedLiteral(elaboration, scope_, node).isNull)
        return Meaning.invalid;
    return elaboration.ofValue(
        TypedValue(functionType(elaboration, scope_, node)),
    );
}
