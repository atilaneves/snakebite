// The order in which the parts of an expression run. It is the one of the code
// that dmd makes, from its glue layer (`e2ir.d`) and its backend:
//
// - An operator and a call run their operands from left to right (`optelem` of
//   `cgelem.d`, `visitCall`). An operand counts as it is when its turn comes.
//   So does the base of an index of a pointer (`visitIndex`).
// - The place that an assignment changes, the base of a slice and the left one
//   of two arrays under `==` run first only when they have an effect: `el_same`
//   of `elem.d` makes a temporary for such an expression. Another expression
//   is read where the code uses it, which is after the other part (`cdeq`,
//   `visitSlice`, `visitEqual`).
// - An assignment `a op= b` whose target dmd promotes finds the place of `a`,
//   reads its value and then runs `b`: see `readsTargetFirst`. The value of the
//   assignment itself is the one at the place that `a` has after it, unless
//   the place has an effect.
// - The base of an index that has a check runs after the index, because the
//   check comes first and has the length on its right (`visitIndex`).
// - The right one of two structs that `memcmp` compares runs first
//   (`visitIdentity`: the arguments of that call run from the last one on).
// - The value of an assignment is read from the place that it changed. The code
//   finds the place again after the store when that has no effect
//   (`visitAssign`, `toElemBinAssign`).
//
// An effect is a call, an assignment or a read of a `shared` variable
// (`el_sideeffect` of `elem.d`), also in the code that dmd adds: the check of
// an index and the comparison of memory are calls.
//
// While dmd compiles, it runs the parts in the order of the source, one time
// each (`interpretAssignCommon`, `resolveIndexing` and `interpretCommon` of
// `dinterpret.d`). It takes an operand at its turn: a number as it is, and an
// array or a place as where it is. The code has the order above. Where a part
// has an effect, the writer notes what a run has to do first
// (`CodeWriter.runFirst`) and what it does not do again
// (`CodeWriter.repeatWhenRun`).
//
// The rules write no code for an operand that is a variable: its value stays
// where it is, and an instruction reads it there later. The rules read each
// part of an expression one time, in the order of the source. When a part has
// to run after one that follows it, the writer exchanges the code of the two
// (`CodeWriter.exchange`). A part that runs two times gets a copy of its code
// (`CodeWriter.repeat`).
module snakebite.frontends.rules.order;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.mixins: readPart, unmixed;
import snakebite.frontends.rules.reading: CodeTurn;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.value: Access, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, DotParts, isFloating, Node, OperandParts, Operator;
import std.typecons: Flag, nullable, Nullable;


// Whether dmd can run an operand that has no effect and can fail, a division,
// before the operand on its left.
package enum Division {
    inOrder,
    // `optelem` changes the sides of an operator that permits it, so that the
    // operand with the longer code runs first.
    first,
}


// The operand `value`, whose value counts, for use after the code of the
// expression at `later` ran.
package Value heldBefore(Reading)(
    ref Reading reading,
    auto ref in Value value,
    in NodeIndex later,
    in Division division = Division.inOrder,
) {
    // Not `auto`, which is `const` here: it can get another place.
    Value held = value;
    hold(reading, held, later, division);
    return held;
}


// Makes `value` what `heldBefore` gives, with no copy of a value that is that
// already.
package void hold(Reading)(
    ref Reading reading,
    ref Value value,
    in NodeIndex later,
    in Division division,
) {
    if (!value.isShared)
        return reading.settle(value);
    const canFail = value.access != Access.direct;
    const isLoaded = canAssign(reading, later)
        || (canFail && canStop(reading, later, division));
    if (isLoaded)
        value = reading.owned(value);
}


// Whether the program can show which of the expressions at `first` and `later`
// runs first. The code uses a variable and a number where they are, but the
// name of a variable can mean a function in a `with`.
package bool isOrderSeen(Reading)(
    ref Reading reading,
    in NodeIndex first,
    in NodeIndex later,
) {
    const kind = reading.node(unmixed(reading, first)).kind;
    const isCode = kind != Node.Kind.integer
        && (!kind.isOwnName || meansFunction(reading, first));
    return isCode && canBeSeen(reading, later);
}


// Whether the program can show that the code of the expression at `node` runs.
package bool canBeSeen(Reading)(ref Reading reading, in NodeIndex node) {
    return Reading.hasCode
        && (canAssign(reading, node)
            || canStop(reading, node, Division.inOrder));
}


// Whether a node of the kind `kind` is a name that can be a variable of the
// function.
private bool isOwnName(in Node.Kind kind) @safe @nogc nothrow pure {
    return kind == Node.Kind.slot || kind == Node.Kind.lateName;
}


// What dmd takes of a part of an expression when its turn comes, while it
// compiles.
package enum Taken {
    // The value. For a slice, that is where its elements are.
    value,
    // Where the storage is.
    place,
}


// The part `value` for use after the code since `later`, that of the parts that
// follow it in the source. A run while the program compiles gets it as it was
// when its turn came; native code reads it now.
package Value takenInTurn(Taken taken, Reading)(
    ref Reading reading,
    in Value value,
    in CodeTurn later,
) {
    return takenInTurn!taken(reading, value, later, reading.position);
}


// As above, when the code of the value itself is after that of the later parts
// too. It starts at `start`.
package Value takenInTurn(Taken taken, Reading)(
    ref Reading reading,
    in Value value,
    in CodeTurn later,
    in CodeWriter.Position start,
) {
    if (!Reading.hasCode || !reading.canChangeSince(later))
        return value;
    const result = taken == Taken.place
        ? withOwnAddress(reading, value)
        : value.isShared ? reading.owned(value) : value;
    reading.runFirst(later.place, start);
    return result;
}


// `value` with an address that the program cannot change.
package Value withOwnAddress(Reading)(ref Reading reading, in Value value) {
    return value.access == Access.behindVariable
        ? value.withFixedAddress(reading.withOwnAddress(value.place))
        : value;
}


// The variable of a function that the expression at `node` is, or null.
package Nullable!(imported!"snakebite.frontends.rules.meanings".LocalIndex)
    variableAt(Reading)(ref Reading reading, in NodeIndex written)
{
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.meanings: LocalIndex;

    const node = unmixed(reading, written);
    if (!reading.node(node).kind.isOwnName)
        return Nullable!LocalIndex.init;
    const meaning = meaningOf(*reading.elaboration, reading.source, node);
    return meaning.isLocal
        ? Nullable!LocalIndex(meaning.local)
        : Nullable!LocalIndex.init;
}


// Whether the expression at `node` is the storage of a variable, of a part of
// one, or of what an address refers to, and this frontend can say so. Its value
// has an address.
package bool isStorage(Reading)(ref Reading reading, in NodeIndex written) {
    const node = unmixed(reading, written);
    switch (reading.node(node).kind) with (Node.Kind) {
        case slot, lateName:
            return !meansFunction(reading, node);
        case dereference:
            return true;
        case index:
            return isStorage(reading, reading.firstChild(node));
        case dot: {
            if (!partType(reading, node).isNull)
                return true;
            // `a.b` can also be a call when `a` is another `.`.
            const base = unmixed(reading, reading.firstChild(node));
            const kind = reading.node(base).kind;
            return (kind == index || kind == dereference)
                && isStorage(reading, base);
        }
        // Each other expression has a value of its own, or stops the run.
        default:
            return false;
    }
}


// The variable of the function that has the storage at `node` (`isStorage`) in
// it, or null when the storage is behind an address.
package Nullable!(imported!"snakebite.frontends.rules.meanings".LocalIndex)
    holderOf(Reading)(ref Reading reading, in NodeIndex written)
{
    const node = unmixed(reading, written);
    const kind = reading.node(node).kind;
    return kind == Node.Kind.index || kind == Node.Kind.dot
        ? holderOf(reading, reading.firstChild(node))
        : variableAt(reading, node);
}


// The operand `value`, whose place counts and not what is there, for use after
// the code of the expression at `later` ran.
package Value placedBefore(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex later,
) {
    return value.access == Access.behindVariable && canAssign(reading, later)
        ? withOwnAddress(reading, value)
        : reading.settled(value);
}


// The operand `value`, whose place counts, for use after any other code.
package Value withOwnPlace(Reading)(ref Reading reading, in Value value) {
    return value.access == Access.behindVariable
        ? withOwnAddress(reading, value)
        : reading.settled(value);
}


// Whether `a op= b`, for the number `a` of the type `target` and a number of the
// type `step`, reads `a` before `b` runs.
package bool readsTargetFirst(
    in Operator operator,
    in BasicType target,
    in BasicType step,
) @safe @nogc nothrow pure {
    import snakebite.frontends.rules.types: commonType, factsOf;
    import snakebite.language.operators.floating: readsPromotedFirst;
    import snakebite.language.operators.integral: readsPromotedIntegerFirst;

    // dmd converts `b` to `bool` then.
    if (target == BasicType.bool_)
        return false;
    const operation = commonType(target, step);
    const targetSize = target.factsOf.size;
    const operationSize = operation.factsOf.size;
    return operation.isFloating
        ? readsPromotedFirst(
            /*crossesKind*/ !target.isFloating,
            targetSize,
            operationSize,
        )
        : readsPromotedIntegerFirst(
            operator == Operator.divide || operator == Operator.modulo,
            targetSize,
            operationSize,
        );
}


// Whether the code of the expression at `node` can change a variable.
package bool canAssign(Reading)(ref Reading reading, in NodeIndex written) {
    const node = unmixed(reading, written);
    if (reading.isInvalid)
        return false;
    const item = reading.node(node);
    // In a `with`, the name of a variable can mean a function too.
    if (!item.assigns && !reading.elaboration.isInWith)
        return false;
    if (isName(item.kind))
        return meansFunction(reading, node);
    final switch (item.kind) with (Node.Kind) {
        // An instance can be a call with no parentheses.
        case assign, prefixStep, postfixStep, call, instance, new_, missing:
            return true;
        case dot:
            return partType(reading, node).isNull;
        // Nothing of these runs here.
        case basicType, qualified, pointer, functionType, parameterType,
                typeof_, vector, is_, traits, typeid_, fileName, lineNumber,
                functionLiteral, obsoleteType, integer, boolean, null_,
                floating_, string_, dollar:
            return false;
        // The parts of another expression say it for the expression.
        case slot, name, moduleScope, binary, unary, conditional, cast_,
                andAnd, orOr, not, addressOf, dereference, index, slice, comma,
                arrayLiteral, namedArgument, lateName, mixedPart:
        // None of these is an expression.
        case parameter, absent, break_, continue_, variable, uninitialized,
                compound, if_, while_, do_, for_, with_, return_, plainName,
                typeKeyword, templateRecord, importedName, foreachForm,
                variableRecord, breakTo, continueTo, goto_, gotoDefault,
                switch_, finalSwitch, case_, caseRange, default_, gotoCase,
                label, foreach_, staticVariable, alias_, enumConstant, enumType,
                enumMember, successor, aggregate, field, template_,
                templateParameter, aliasAssign, staticIf, staticForeach,
                staticAssert, assert_, fullImport, message, expansion,
                templateMixin, scopeGuard, tryFinally:
        case Node.Kind.expression:
            return anyChild!canAssign(reading, node);
    }
}


private bool isName(in Node.Kind kind) @safe @nogc nothrow pure {
    return kind.isOwnName || kind == Node.Kind.name;
}


// Whether the name at `node` means a function, which the name alone calls.
private bool meansFunction(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    const meaning = meaningOf(*reading.elaboration, reading.source, node);
    return meaning.isFunction || meaning.isSymbol;
}


// Whether the code of the expression at `node` can end the program or the
// function in another way than a load from a null pointer does. `division` says
// if a division counts.
private bool canStop(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Division division,
) {
    bool anyPart() {
        foreach (child; reading.children(node))
            if (canStop(reading, child, division))
                return true;
        return false;
    }

    const kind = reading.node(node).kind;
    if (isName(kind))
        return meansFunction(reading, node);
    final switch (kind) with (Node.Kind) {
        case mixedPart:
            return readPart!canStop(
                reading,
                node,
                /*invalid*/ false,
                division,
            );
        case integer, boolean, null_, floating_, string_, dollar,
                basicType:
            return false;
        case binary, assign:
            return (division == Division.inOrder && canDivide(reading, node))
                || anyPart;
        case unary, conditional, cast_, andAnd, orOr, not, prefixStep,
                postfixStep, addressOf, dereference:
            return anyPart;
        case dot:
            return partType(reading, node).isNull;
        // Loading an operand early is right also when nothing can fail.
        case slot, name, moduleScope, instance, index, slice, call, comma,
                functionLiteral, missing, arrayLiteral, is_, traits,
                obsoleteType, qualified, pointer, functionType, parameterType,
                typeof_, vector, namedArgument, lateName, typeid_, fileName,
                lineNumber, new_:
        // None of these is an expression.
        case parameter, absent, break_, continue_, variable, uninitialized,
                compound, if_, while_, do_, for_, with_, return_, plainName,
                typeKeyword, templateRecord, importedName, foreachForm,
                variableRecord, breakTo, continueTo, goto_, gotoDefault,
                switch_, finalSwitch, case_, caseRange, default_, gotoCase,
                label, foreach_, staticVariable, alias_, enumConstant, enumType,
                enumMember, successor, aggregate, field, template_,
                templateParameter, aliasAssign, staticIf, staticForeach,
                staticAssert, assert_, fullImport, message, expansion,
                templateMixin, scopeGuard, tryFinally:
        case Node.Kind.expression:
            return true;
    }
}


// Whether the operator at `node` is a division that can fail. One by a number
// in the source cannot.
private bool canDivide(Reading)(ref Reading reading, in NodeIndex node) {
    const operator = reading.node(node).operator;
    return (operator == Operator.divide || operator == Operator.modulo)
        && reading.node(unmixed(
            reading,
            reading.parts!OperandParts(node).right,
        )).kind != Node.Kind.integer;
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


// Whether the expression at `node` has a `$` of the array that it is an index
// or a bound of. One in an inner index is of the inner array.
package bool hasDollar(Reading)(ref Reading reading, in NodeIndex written) {
    const node = unmixed(reading, written);
    const kind = reading.node(node).kind;
    if (kind == Node.Kind.index || kind == Node.Kind.slice)
        return hasDollar(reading, reading.firstChild(node));
    return kind == Node.Kind.dollar || anyChild!hasDollar(reading, node);
}


// Whether the expression at `node` is a dynamic array that is a variable, or a
// field, an element or the target of a pointer in one.
package bool isStoredArray(Reading)(ref Reading reading, in NodeIndex node) {
    const type = partType(reading, node, IsAlsoInMemory.yes);
    return !type.isNull && reading.elaboration.kindOf(type.get)
        == TypeTable.Kind.dynamicArray;
}


// Whether a part of a variable can also be an element of an array, or what a
// pointer points to. The code for the place of such a part can have effects.
private alias IsAlsoInMemory = Flag!"IsAlsoInMemory";


// The type of the expression at `node` when it is a variable, or a field, the
// length or the pointer of one. Null for each other expression: an `a.b` can
// also be a call.
private Nullable!Type partType(Reading)(
    ref Reading reading,
    in NodeIndex written,
    in IsAlsoInMemory isAlsoInMemory = IsAlsoInMemory.no,
) {
    import snakebite.frontends.rules.aggregates: memberOf;
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.syntax.identifiers: Identifiers;

    alias WellKnown = Identifiers.WellKnown;

    const node = unmixed(reading, written);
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
    if (isAlsoInMemory
            && (kind == Node.Kind.index || kind == Node.Kind.dereference)) {
        const child = reading.firstChild(node);
        const container = partType(reading, child, isAlsoInMemory);
        if (container.isNull)
            return container;
        final switch (elaboration.kindOf(container.get))
                with (TypeTable.Kind) {
            case pointer, dynamicArray, staticArray:
                return elaboration.nextOf(container.get).nullable;
            case basic, functionLiteral, function_, parameter, placeholder,
                    associativeArray, enum_, struct_, union_, class_:
                return Nullable!Type.init;
        }
    }
    if (kind != Node.Kind.dot)
        return Nullable!Type.init;
    const parts = reading.parts!DotParts(node);
    const base = partType(reading, parts.base, isAlsoInMemory);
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
