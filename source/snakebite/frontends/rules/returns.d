module snakebite.frontends.rules.returns;


// What a function returns, and where it makes that value. The caller gives
// storage for a value that does not go into registers, and D makes some values
// there: the variable that each `return` returns (`checkNRVO` in `funcsem.d` of
// dmd), and the value of some expressions (`visitReturn` in `s2ir.d`).
private:


import snakebite.frontends.rules.arrays: noteReturnedArray;
import snakebite.frontends.rules.evaluation: stopNext, StoppedOperation;
import snakebite.frontends.rules.expressions: IsReturned;
import snakebite.frontends.rules.functions: Finding;
import snakebite.frontends.rules.lifetimes:
    construct, endExpression, isCopied, isDestroyed, resultAtEnd;
import snakebite.frontends.rules.mixins: unmixed;
import snakebite.frontends.rules.reading: Wanted;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.unwinding:
    endExit, Exit, leave, placeOfResult, returnsThroughGuard;
import snakebite.frontends.rules.value: Owner, Value;
import snakebite.frontends.syntax.numbers: MemberSlot, NodeIndex;
import snakebite.frontends.syntax.representation: BasicType, Node, SlotUse;
import snakebite.language.traversal.expressionend: FullExpressionEnd;
import std.typecons: Flag;


// Whether a constructor makes a value.
package alias IsConstructed = Flag!"IsConstructed";


// Whether a function returns a value of `type` in storage that the caller gives
// it, and not in registers. This is `isReturnOnStack` in `target.d` of dmd, for
// the types that the rules for functions have.
package bool isReturnedInMemory(Reading)(ref Reading reading, in Type type) {
    import snakebite.frontends.rules.contexts: hasContext;
    import snakebite.frontends.rules.layouts: isOfFunctions;
    import snakebite.frontends.rules.lifetimes: hasLifetime;

    // The System V ABI has two registers for a result.
    enum maxSizeInRegisters = 2 * size_t.sizeof;

    if (type.isBasic)
        return false;
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const kind = elaboration.kindOf(type);
    if (!kind.isAggregate && kind != TypeTable.Kind.staticArray)
        return false;
    return isOfFunctions(*elaboration, type)
        && (reading.factsOf(type).size > maxSizeInRegisters
            || hasLifetime(reading, type) || hasContext(reading, type));
}


// The place of a new value of `type` that goes where `wanted` says. dmd gives
// the value of a constructor a temporary when it becomes a part of another one,
// or when the function returns it and it has a destructor.
package size_t placeForNew(Reading)(
    ref Reading reading,
    in Wanted wanted,
    in Type type,
    in IsConstructed isConstructed,
) {
    final switch (wanted.taker) with (Wanted.Taker) {
        case unknown, variable:
            break;
        case field:
            return wanted.place;
        case part:
            if (!isConstructed)
                return wanted.place;
            break;
        case allocated:
            return wanted.place;
        case returnedVariable:
            if (isReturnedInMemory(reading, type))
                return reading.returnPlace;
            break;
        case caller: {
            const hasTemporary = isConstructed && isDestroyed(reading, type);
            if (!hasTemporary && isReturnedInMemory(reading, type))
                return reading.returnPlace;
            break;
        }
    }
    return reading.reserveVariable(reading.factsOf(type));
}


// `value` after a function that returns it in memory made it at `place`, the
// place of a variable or of a field of `this`. The caller stores each other
// value.
package Value builtAt(Reading)(
    ref Reading reading,
    in Value value,
    in size_t place,
) {
    static if (Reading.hasCode)
        if (value.isResult && isReturnedInMemory(reading, value.type)) {
            // Nothing calls a constructor with a `this` that is null.
            reading.placeResultThere(value.instruction, place);
            return reading.movedTo(value, place);
        }
    return value;
}


// What the `return` statements of a function return.
package struct Returns {
    // The variable that the first one returns, or none.
    private MemberSlot _slot;
    private bool _hasReturn;
    private bool _hasOther;
    // Whether a `static if` can drop one of them.
    private bool _isInStaticIf;
    // Whether a mixin can have a `return`, or the name that one returns.
    private bool _canHaveMixin;

    private void add(in MemberSlot slot, in bool canBeDropped)
        @safe @nogc nothrow pure
    {
        if (!_hasReturn)
            _slot = slot;
        _hasOther = _hasOther || slot.isNone || slot != _slot;
        _hasReturn = true;
        _isInStaticIf = _isInStaticIf || canBeDropped;
    }

    private bool isOnly(in MemberSlot slot) const @safe @nogc nothrow pure {
        return _hasReturn && !_hasOther && slot == _slot;
    }
}


// Whether each `return` of the function returns the variable of the slot
// `slot`, and the caller can give the storage for it. D then makes the variable
// there: nothing copies it, and the function does not destroy it. `node` is of
// the variable.
package bool isReturnedVariable(Reading)(
    ref Reading reading,
    in MemberSlot slot,
    in NodeIndex node,
) {
    const returned = reading.findings.returnType;
    if (reading.body_.isNone || reading.returnsPlace || (!returned.isNull
            && !isReturnedInMemory(reading, returned.get)))
        return false;
    if (reading.returns.isNull) {
        Returns found;
        readReturns(reading, reading.body_, /*canBeDropped*/ false, found);
        reading.returns = found;
    }
    const returns = reading.returns.get;
    if (returns._isInStaticIf && returns._hasOther)
        reading.notImplemented(
            node,
            "a struct in a function with a `return` in a `static if`",
        );
    const isDecided = returns._hasReturn && !returns.isOnly(slot);
    if (returns._canHaveMixin && !isDecided)
        reading.notImplemented(
            node,
            "a struct in a function with a mixin that can return it",
        );
    return returns.isOnly(slot);
}


// Adds the `return` statements in the statement at `node` to `returns`. A
// `static if` can drop some of them: `canBeDropped`.
private void readReturns(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in bool canBeDropped,
    ref Returns returns,
) {
    import snakebite.failure.report: internalFailure;
    import std.conv: text;

    const kind = reading.node(node).kind;
    final switch (kind) with (Node.Kind) {
        case return_: {
            const operand = reading.node(reading.firstChild(node));
            if (operand.kind == lateName || operand.kind == mixedPart) {
                returns._canHaveMixin = true;
                break;
            }
            const isOwn = operand.kind == slot && operand.slotUse.depth == 0;
            returns.add(
                isOwn ? operand.slotUse.slot : MemberSlot.init,
                canBeDropped,
            );
            break;
        }
        case compound, if_, while_, do_, for_, foreach_, with_, switch_,
                finalSwitch, case_, caseRange, default_, label, staticIf,
                staticForeach, scopeGuard, tryFinally:
            foreach (child; reading.children(node))
                readReturns(
                    reading,
                    child,
                    canBeDropped || kind == staticIf || kind == staticForeach,
                    returns,
                );
            break;
        case expansion:
            returns._canHaveMixin = true;
            break;
        // Nothing of these is a statement with another one in it.
        case missing, absent, throw_, break_, continue_, variable, uninitialized,
                assert_, alias_, enumConstant, enumType, importedName,
                template_, aggregate, staticAssert, foreachForm, variableRecord,
                breakTo, continueTo, goto_, gotoDefault, gotoCase,
                staticVariable, attribute, fullImport, message, templateMixin:
        case Node.Kind.expression:
        // A part of a statement, such as its condition or its name.
        case integer, boolean, name, slot, comma, assign, conditional, andAnd,
                orOr, binary, unary, not, prefixStep, postfixStep, cast_, call,
                null_, floating_, string_, dollar, functionLiteral, addressOf,
                dereference, moduleScope, dot, instance, index, slice,
                arrayLiteral, is_, traits, basicType, obsoleteType, qualified,
                pointer, functionType, parameterType, typeof_, vector, super_,
                new_, typeid_, lateName, mixedPart, fileName, lineNumber,
                parameter, plainName:
            break;
        case typeKeyword, templateRecord, enumMember, bases, successor, field,
                templateParameter, aliasAssign, namedArgument:
            internalFailure(text(kind, " is not in a statement"));
    }
}


// Returns whether control can return from the function at this statement.
package bool returnStatement(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.discards: discarded;
    import snakebite.frontends.rules.expressions:
        AllowsNoreturn, anyOperand, converted, expression;
    import snakebite.frontends.rules.functions: checkType;
    import snakebite.frontends.rules.lifetimes: beginExpression;

    beginExpression(reading);
    const operand = reading.firstChild(node);
    const returned = reading.findings.returnType;
    const isInferred = returned.isNull || reading.infersType;
    const infersAnother = isInferred &&
        (returned.isNull || returned.get.isAny(BasicType.noreturn_));
    const isVoid = !returned.isNull && returned.get.isAny(BasicType.void_);
    if (reading.isAbsent(operand)) {
        if (!infersAnother && !isVoid)
            reading.invalid;
        reading.findings.returnType = Type(BasicType.void_);
        returnNothing(reading, node);
        return true;
    }
    if (isVoid) {
        // D permits a void or noreturn expression, with no comma expression.
        const isComma = reading.node(unmixed(reading, operand)).kind
            == Node.Kind.comma;
        const type = discarded(reading, operand).value.type;
        if (type.isAny(BasicType.noreturn_)) {
            endExpression(reading, reading.firstTemporary, node);
            return false;
        }
        if (isComma || !type.isAny(BasicType.void_))
            reading.invalid;
        returnNothing(reading, node);
        return true;
    }
    if (!reading.returnsPlace)
        reading.wanted = Wanted(Wanted.Taker.caller);
    // `auto`: it can get a conversion when D infers the result type.
    auto value = Value.init;
    if (isInferred)
        value = expression(reading, operand);
    else if (reading.returnsPlace)
        value = anyOperand(reading, operand, AllowsNoreturn.yes);
    else
        value = converted(reading, operand, returned.get, IsReturned.yes);
    if (reading.isInvalid)
        return false;
    if (infersAnother) {
        reading.infersType = true;
        reading.findings.returnType = value.type;
    }
    if (value.type.isAny(BasicType.noreturn_)) {
        endExpression(reading, reading.firstTemporary, node);
        return false;
    }
    if (isInferred && !infersAnother && value.type != returned.get)
        value = asReturned(reading, node, value, returned.get);
    const type = value.type;
    if (!value.isUnreachable && type.isAny(BasicType.void_)) {
        returnNothing(reading, node);
        return true;
    }
    static if (Reading.hasCode)
        if (isInferred)
            checkType(*reading.elaboration, reading.source, node, type);
    if (reading.returnsPlace)
        returnPlace(reading, node, value);
    else
        returnValue(reading, node, value);
    return true;
}


private void returnNothing(Reading)(ref Reading reading, in NodeIndex node) {
    endExpression(reading, reading.firstTemporary, node);
    if (!leave(reading, reading.firstLive, Exit.return_))
        return;
    reading.returnVoid;
    endExit(reading);
}


// Returns `value`, which the `return` at `node` has.
private void returnValue(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Value value,
) {
    import snakebite.frontends.rules.layouts: hasPointers;

    if (reading.isInvalid)
        return;
    // A type with no pointer cannot hold an address.
    const points = value.points != Owner.other
        && hasPointers(*reading.elaboration, value.type)
        ? value.points
        : Owner.other;
    final switch (points) with (Owner) {
        case other:
            break;
        case unknown:
            reading.notImplemented(
                node,
                "a result with the address of a parameter or a variable",
            );
        case caller:
            reading.findings.givesAddress = true;
            if (!givesEachPlace(reading))
                reading.findings.safe = Finding.unknown;
            break;
        case function_:
            reading.invalid;
            return;
    }
    if (value.isUnreachable)
        return endExpression(reading, reading.firstTemporary, node);
    if (isReturnedInMemory(reading, value.type))
        return returnInMemory(reading, node, value);
    const result = resultAtEnd(
        reading,
        value,
        FullExpressionEnd.Position.returnOperand,
        reading.firstChild(node),
    );
    const isArray = isStaticArray(reading, result.type);
    if (returnsThroughGuard(reading)) {
        const facts = reading.factsOf(result.type);
        reading.store(result, placeOfResult(reading, facts));
        // The return after the statements of the guards does not know what the
        // value came from, and a run asks for that.
        if (isArray)
            stopNext(reading, node, StoppedOperation.guardedResult);
        leave(reading, reading.firstLive, Exit.return_);
        return;
    }
    // The destructor of a variable can change what the value is a part of.
    const canChange = reading.numLives != reading.firstLive;
    const returned = canChange ? reading.owned(result) : result;
    if (!leave(reading, reading.firstLive, Exit.return_))
        return;
    if (isArray)
        noteReturnedArray(reading, returned, reading.firstChild(node));
    reading.returnValue(returned);
    endExit(reading);
}


private bool isStaticArray(Reading)(ref Reading reading, in Type type) {
    return !type.isBasic
        && reading.elaboration.kindOf(type) == TypeTable.Kind.staticArray;
}


// `value`, which the `return` at `node` has, as one of `returned`: the type
// that the `return` statements before it gave the function.
private Value asReturned(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Value value,
    in Type returned,
) {
    import snakebite.frontends.rules.expressions: implicitlyConverted;
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;

    const isKept = value.type.isInteger && returned.isInteger
        && conversionOf(*reading.elaboration, value.type, returned)
            != Match.none;
    // D can give the function the type of the later value: the code before this
    // has the first type.
    if (!isKept)
        reading.notImplemented(node, "results with different types");
    return implicitlyConverted(reading, value, returned, node);
}


// As `returnValue`, for a value that the caller gives storage for.
private void returnInMemory(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Value value,
) {
    const operandNode = reading.firstChild(node);
    const operand = reading.node(operandNode);
    const isThere = operand.kind == Node.Kind.slot
        && !reading.returnedSlot.isNone
        && operand.slotUse == SlotUse(/*depth*/ 0, reading.returnedSlot);
    // A copy with a postblit is a new value, which D makes before the end of
    // the expression.
    const isRead = value.isShared && !isCopied(reading, value.type);
    const position = FullExpressionEnd.Position.returnOperand;
    const result = !isThere && isRead
        ? resultAtEnd(reading, value, position, operandNode)
        : value;
    if (!isThere)
        reading.copyResult({
            construct(reading, result, reading.returnPlace, node);
        });
    endExpression(reading, reading.firstTemporary, node);
    const isArray = isStaticArray(reading, value.type);
    if (isArray && returnsThroughGuard(reading))
        stopNext(reading, node, StoppedOperation.guardedResult);
    if (!leave(reading, reading.firstLive, Exit.return_))
        return;
    if (isArray)
        noteReturnedArray(reading, value, operandNode);
    reading.returnVoid;
    endExit(reading);
}


// Whether a `@safe` function can return the address of each of its `ref`
// parameters and of `this`: it has `return`, or D infers that.
private bool givesEachPlace(Reading)(ref Reading reading) {
    import snakebite.frontends.rules.functions: isInferred;
    import std.algorithm.searching: all;

    // A function literal.
    if (reading.function_.isNone)
        return false;
    // `auto`: a question to it can change it.
    auto elaboration = reading.elaboration;
    const function_ = elaboration.functionAt(reading.function_);
    const canInfer = isInferred(*elaboration, reading.function_);
    bool canGive(in bool isReturn, in bool isReturnScope) {
        return isReturn ? !isReturnScope : canInfer;
    }
    // A mixin around the statement can be in another module.
    const scope_ = elaboration.scopeOf(function_.instance);
    const template_ = elaboration.instance(function_.instance).template_;
    const attributes = &scope_.template_(template_).attributes;
    if (function_.hasThis
            && !canGive(attributes.isReturn, attributes.isReturnScope))
        return false;
    return scope_.calledWith(template_).all!((node) {
        const storage = scope_.storageOf(node);
        const passedAs = scope_.node(node).passedAs;
        return (!passedAs.isRef && !passedAs.isAuto)
            || canGive(storage.isReturn, storage.isReturnScope);
    });
}


// Returns the address of `value` from a function that returns `ref`.
private void returnPlace(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Value value,
) {
    import snakebite.native.value: TypeFacts;

    if (reading.isInvalid)
        return;
    if (value.losesPlaceWhenFolded) {
        reading.invalid;
        return;
    }
    if (value.isAddressUnknown)
        reading.notImplemented(node, "a `ref` to this expression");
    // dmd converts the value first, and the result can have another address.
    if (value.type != reading.findings.returnType.get)
        reading.notImplemented(node, "a `ref` to a value of another type");
    if (!value.hasAddress || value.owner == Owner.function_) {
        reading.invalid;
        return;
    }
    if (value.owner == Owner.unknown)
        reading.notImplemented(
            node,
            "a `ref` to what a call of another function returns",
        );
    if (value.owner == Owner.caller && !givesEachPlace(reading))
        reading.findings.safe = Finding.unknown;
    if (value.isUnreachable) {
        endExpression(reading, reading.firstTemporary, node);
        return;
    }
    const address = reading.addressOf(value.place);
    endExpression(reading, reading.firstTemporary, node);
    if (returnsThroughGuard(reading)) {
        const place = placeOfResult(reading, TypeFacts.pointer);
        reading.copyValue(place, address, TypeFacts.pointer.size);
        stopNext(reading, node, StoppedOperation.guardedResult);
        leave(reading, reading.firstLive, Exit.return_);
        return;
    }
    if (!leave(reading, reading.firstLive, Exit.return_))
        return;
    reading.noteReturned(value);
    reading.returnLast(address, TypeFacts.pointer.size);
    endExit(reading);
}
