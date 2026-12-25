// D evaluates the operands of an operator and the arguments of a call from
// left to right. The rules write no code for an operand that is a variable:
// its value stays where it is, and an instruction reads it there later. Before
// the rules read what comes after such an operand, they ask this module to
// load what the code after it can change.
module snakebite.frontends.rules.order;


private:


import snakebite.frontends.rules.typetable: TypeTable;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: Node;


// The operand `value`, whose value counts, for use after the code of the
// expression at `later` ran.
package Value heldBefore(Reading)(
    ref Reading reading,
    in Value value,
    in NodeIndex later,
) {
    return value.isShared && canAssign(reading, later)
        ? reading.owned(value)
        : reading.settled(value);
}


// Whether the code of the expression at `node` can change a variable.
package bool canAssign(Reading)(ref Reading reading, in NodeIndex node) {
    const item = reading.node(node);
    if (!item.assigns)
        return false;
    if (item.kind == Node.Kind.dot)
        return !isPartOfArray(reading, node);
    // The parts of an operator say it for the operator.
    return !item.isOperator || anyChild!canAssign(reading, node);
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


// Whether `a.b` at `node` is the length or the pointer of an array that is a
// variable. Another `a.b` can be a call.
private bool isPartOfArray(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.syntax.identifiers: Identifiers;
    import snakebite.frontends.syntax.representation: DotParts;

    alias WellKnown = Identifiers.WellKnown;

    const parts = reading.parts!DotParts(node);
    const name = reading.source.identifierAt(parts.name);
    if (name != WellKnown.length_ && name != WellKnown.ptr_)
        return false;
    if (reading.node(parts.base).kind != Node.Kind.slot)
        return false;
    const base =
        meaningOf(*reading.elaboration, reading.source, parts.base);
    if (!base.isLocal)
        return false;
    const kind = reading.elaboration
        .kindOf(reading.elaboration.locals[base.local].type);
    return kind == TypeTable.Kind.dynamicArray
        || kind == TypeTable.Kind.staticArray;
}
