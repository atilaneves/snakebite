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
// each. The code has the order above, so a run stops where the program can see
// the difference (`stopIfSeen`).
//
// The rules write no code for an operand that is a variable: its value stays
// where it is, and an instruction reads it there later. The rules read each
// part of an expression one time, in the order of the source. When a part has
// to run after one that follows it, the writer exchanges the code of the two
// (`CodeWriter.exchange`). A part that runs two times gets a copy of its code
// (`CodeWriter.repeat`).
module snakebite.frontends.rules.order;


private:


import snakebite.frontends.rules.mixins: unmixed;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.value: Access, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, DotParts, Node, OperandParts, Operator;
import std.typecons: nullable, Nullable;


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
    in Value value,
    in NodeIndex later,
    in Division division = Division.inOrder,
) {
    if (!value.isShared)
        return reading.settled(value);
    const canFail = value.access != Access.direct;
    const isLoaded = canAssign(reading, later)
        || (canFail && canStop(reading, later, division));
    return isLoaded ? reading.owned(value) : value;
}


// Whether the program can show which of the expressions at `first` and `later`
// runs first. The code uses a variable and a number where they are.
package bool isOrderSeen(Reading)(
    ref Reading reading,
    in NodeIndex first,
    in NodeIndex later,
) {
    const kind = reading.node(unmixed(reading, first)).kind;
    return Reading.hasCode
        && !kind.isOwnName && kind != Node.Kind.integer
        && (canAssign(reading, later)
            || canStop(reading, later, Division.inOrder));
}


// Whether a node of the kind `kind` is a name that can be a variable of the
// function.
private bool isOwnName(in Node.Kind kind) @safe @nogc nothrow pure {
    return kind == Node.Kind.slot || kind == Node.Kind.lateName;
}


// What the code after an expression needs of it.
package enum ReadPart {
    // The address of the variable or the element that it is.
    place,
    // The address of the elements of the array that it is.
    elements,
    value,
}


// Stops a run while the program compiles that comes to the code that follows,
// if the code of the expression at `changing` can change what that of the one
// at `read` reads to find `part` of it. Native code can run the two in another
// order than the source has.
package void stopIfSeen(Reading)(
    ref Reading reading,
    in NodeIndex read,
    in ReadPart part,
    in NodeIndex changing,
) {
    import snakebite.frontends.rules.evaluation: stopNext, StoppedOperation;
    import snakebite.frontends.rules.meanings: Meaning;

    static if (Reading.hasCode) {
        // Nothing changes where a variable is.
        const isFixed = part == ReadPart.place
            && reading.node(unmixed(reading, read)).kind.isOwnName;
        if (isFixed || !canAssign(reading, changing))
            return;
        // Only the address of a variable lets the other expression change it
        // in a different way than by its name.
        void stopIfAddressed(in Meaning variable) {
            .stopIfAddressed(
                reading,
                variable,
                read,
                StoppedOperation.seenOrder,
            );
        }
        bool isSeen;
        void compare(in Meaning changed) {
            void find(in Meaning variable) {
                isSeen = isSeen || variable == changed;
            }
            if (eachRead(reading, read, part, &find))
                stopIfAddressed(changed);
        }
        const changesOther = eachChanged(reading, changing, &compare);
        if (changesOther) {
            const readsOther = eachRead(reading, read, part, &stopIfAddressed);
            isSeen = isSeen || readsOther;
        }
        if (isSeen)
            stopNext(reading, read, StoppedOperation.seenOrder);
    }
}


// As above, for the store in the place that the expression at `target` is.
// Native code finds the place again after it.
package void stopIfStoreSeen(Reading)(
    ref Reading reading,
    in NodeIndex target,
) {
    import snakebite.frontends.rules.evaluation: StoppedOperation;
    import snakebite.frontends.rules.meanings: Meaning;

    static if (Reading.hasCode) {
        void stopIfAddressed(in Meaning variable) {
            .stopIfAddressed(
                reading,
                variable,
                target,
                StoppedOperation.seenOrder,
            );
        }
        eachRead(reading, target, ReadPart.place, &stopIfAddressed);
    }
}


// Stops a run that comes to the code that follows, an assignment to the full
// static array that the expression at `target` is, if something can have an
// address in the array. dmd gives the variable new elements while it compiles,
// and an address stays in the old ones.
package void stopIfReplaced(Reading)(
    ref Reading reading,
    in NodeIndex target,
) {
    import snakebite.frontends.rules.evaluation: stopNext, StoppedOperation;

    static if (Reading.hasCode) {
        const variable = rootOf(reading, target);
        if (variable.isNull)
            stopNext(reading, target, StoppedOperation.replacedArray);
        else
            stopIfAddressed(
                reading,
                variable.get,
                target,
                StoppedOperation.replacedArray,
            );
    }
}


// Stops a run that comes to the code that follows, with `operation` at `node`,
// if the function takes the address of `variable`.
private void stopIfAddressed(Reading, Variable)(
    ref Reading reading,
    in Variable variable,
    in NodeIndex node,
    in imported!"snakebite.frontends.rules.evaluation".StoppedOperation
        operation,
) {
    const local = reading.elaboration.locals[variable.local];
    reading.guardAddresses(
        local.place,
        reading.factsOf(local.type).size,
        node.value,
        operation,
    );
}


// Calls `visit` with each variable that the expression at `node` assigns to by
// its name, and returns whether it can change anything else.
private bool eachChanged(Reading, Visitor)(
    ref Reading reading,
    in NodeIndex written,
    scope Visitor visit,
) {
    const node = unmixed(reading, written);
    const item = reading.node(node);
    if (!item.assigns)
        return false;
    bool changesOther;
    if (item.kind == Node.Kind.assign || item.kind == Node.Kind.prefixStep
            || item.kind == Node.Kind.postfixStep) {
        const target = rootOf(reading, reading.firstChild(node));
        if (target.isNull)
            changesOther = true;
        else
            visit(target.get);
    } else if (!item.isOperator)
        changesOther = true;
    foreach (child; reading.children(node))
        if (eachChanged(reading, child, visit))
            changesOther = true;
    return changesOther;
}


// Calls `visit` with each variable that the code of the expression at `node`
// reads by its name to find `part` of it, and returns whether it reads anything
// else that can change.
private bool eachRead(Reading, Visitor)(
    ref Reading reading,
    in NodeIndex written,
    in ReadPart part,
    scope Visitor visit,
) {
    const node = unmixed(reading, written);
    if (part == ReadPart.elements) {
        const type = partType(reading, node);
        const isPlace = !type.isNull && reading.elaboration.kindOf(type.get)
            == TypeTable.Kind.staticArray;
        const partOfArray = isPlace ? ReadPart.place : ReadPart.value;
        return eachRead(reading, node, partOfArray, visit);
    }

    const isValue = part == ReadPart.value;
    switch (reading.node(node).kind) with (Node.Kind) {
        case integer, boolean, null_, string_, otherLiteral, dollar, absent,
                basicType:
            return false;
        case slot, lateName, dot: {
            if (isValue) {
                const root = rootOf(reading, node);
                if (!root.isNull) {
                    visit(root.get);
                    return false;
                }
            }
            if (reading.node(node).kind != dot)
                return isValue;
            const base = reading.firstChild(node);
            const type = partType(reading, base);
            const isPointer = !type.isNull
                && reading.elaboration.kindOf(type.get)
                    == TypeTable.Kind.pointer;
            const partOfBase = isPointer ? ReadPart.value : ReadPart.place;
            return eachRead(reading, base, partOfBase, visit) || isValue;
        }
        case dereference: {
            const pointer = reading.firstChild(node);
            return eachRead(reading, pointer, ReadPart.value, visit) || isValue;
        }
        case index, slice: {
            // `auto`: only the first one is the array.
            auto partOfChild = ReadPart.elements;
            // The value of a slice is where its elements are.
            bool readsOther =
                isValue && reading.node(node).kind == Node.Kind.index;
            foreach (child; reading.children(node)) {
                if (eachRead(reading, child, partOfChild, visit))
                    readsOther = true;
                partOfChild = ReadPart.value;
            }
            return readsOther;
        }
        default: {
            // Each expression that is not an operator can read any memory.
            bool readsOther = !reading.node(node).isOperator;
            foreach (child; reading.children(node))
                if (eachRead(reading, child, ReadPart.value, visit))
                    readsOther = true;
            return readsOther;
        }
    }
}


// The variable that the expression at `node` is, or that it is a field of. Null
// for each other expression, also for what is behind an address.
private Nullable!(imported!"snakebite.frontends.rules.meanings".Meaning)
    rootOf(Reading)(ref Reading reading, in NodeIndex written)
{
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.meanings: Meaning;

    const node = unmixed(reading, written);
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const type = partType(reading, node);
    if (type.isNull)
        return Nullable!Meaning.init;
    if (reading.node(node).kind == Node.Kind.dot) {
        const base = reading.firstChild(node);
        const isBehind = elaboration.kindOf(partType(reading, base).get)
            == TypeTable.Kind.pointer;
        return isBehind ? Nullable!Meaning.init : rootOf(reading, base);
    }
    const meaning = meaningOf(*elaboration, reading.source, node);
    return elaboration.locals[meaning.local].isRef
        ? Nullable!Meaning.init
        : Nullable!Meaning(meaning);
}


// The operand `value`, whose place counts and not what is there, for use after
// the code of the expression at `later` ran.
package Value placedBefore(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex later,
) {
    return value.access == Access.behindVariable && canAssign(reading, later)
        ? value.withFixedAddress(reading.withOwnAddress(value.place))
        : reading.settled(value);
}


// Whether the code of the expression at `node` can change a variable.
package bool canAssign(Reading)(ref Reading reading, in NodeIndex written) {
    const node = unmixed(reading, written);
    if (reading.isInvalid)
        return false;
    const item = reading.node(node);
    if (!item.assigns)
        return false;
    if (item.kind == Node.Kind.dot)
        return partType(reading, node).isNull;
    // The parts of an operator say it for the operator.
    return !item.isOperator || anyChild!canAssign(reading, node);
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

    final switch (reading.node(node).kind) with (Node.Kind) {
        case mixin_: {
            const part = unmixed(reading, node);
            return reading.isInvalid
                ? false
                : canStop(reading, part, division);
        }
        case integer, boolean, null_, otherLiteral, string_, slot, dollar,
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
        case name, lateName, moduleScope, instance, index, slice, call, comma,
                functionLiteral, missing, arrayLiteral, is_, traits,
                obsoleteType, qualified, pointer, typeof_, vector:
        // None of these is an expression.
        case parameter, absent, break_, continue_, variable, uninitialized,
                compound, if_, while_, do_, for_, return_, plainName,
                typeKeyword, templateRecord, importedName, foreachForm,
                alias_, enumConstant, enumType, enumMember, aggregate, field,
                template_, templateParameter, aliasAssign, staticIf,
                staticForeach, staticAssert, assert_, mixinDeclaration,
                templateMixin:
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


// The type of the expression at `node` when it is a variable, or a field, the
// length or the pointer of one. Null for each other expression: an `a.b` can
// also be a call.
private Nullable!Type partType(Reading)(
    ref Reading reading,
    in NodeIndex written,
) {
    import snakebite.frontends.rules.aggregates: fieldNamed;
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.syntax.identifiers: Identifiers;

    alias WellKnown = Identifiers.WellKnown;

    const node = unmixed(reading, written);
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const kind = reading.node(node).kind;
    if (kind.isOwnName) {
        const meaning = meaningOf(*elaboration, reading.source, node);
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
        const field = fieldNamed(*elaboration, holder, name);
        return field.isNone
            ? Nullable!Type.init
            : Nullable!Type(elaboration.field(field).type);
    }
    const isArray = holderKind == TypeTable.Kind.dynamicArray
        || holderKind == TypeTable.Kind.staticArray;
    if (isArray && name == WellKnown.length_)
        return Type(BasicType.ulong_).nullable;
    return isArray && name == WellKnown.ptr_
        ? elaboration.pointerTo(elaboration.nextOf(holder)).nullable
        : Nullable!Type.init;
}
