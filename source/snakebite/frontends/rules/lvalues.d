module snakebite.frontends.rules.lvalues;


// Which expressions dmd takes as places: it reads the result of a full
// expression after the destructors when the result is one.
private:


import snakebite.frontends.rules.mixins: unmixed;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: Node;
import snakebite.language.traversal.expressionend: FullExpressionEnd;
import std.typecons: nullable, Nullable;


// What the value of an expression does not say: the last expressions of some
// kinds that the rules read. Each arm of a `?:` changes them.
package struct LastRead {
    // The last `?:` whose arms are both places.
    package NodeIndex choiceOfPlaces;
    // The last `?:` whose arms can both be places, and that made nothing to
    // destroy up to its end. Nothing looked for its answer then, because most
    // expressions never need it.
    package NodeIndex unknownChoice;
    // The last name of a thread-local variable.
    package NodeIndex threadVariable;
}


// The place of `value`, the one of the expression at `node`, or null when dmd
// takes it as no place. The value has no use when dmd can take it as a place
// that the rules do not know. `last` has what the rules read last when they had
// read the expression.
package Nullable!Value lvalueOf(Reading)(
    ref Reading reading,
    in ref Value value,
    in NodeIndex node,
    in LastRead last,
) {
    const own = unmixed(reading, node);
    if (reading.node(own).kind == Node.Kind.conditional) {
        if (last.choiceOfPlaces == own)
            // A later `?:` can have taken the place of the value.
            return reading.lastRead.choiceOfPlaces == own
                ? reading.placeOfChoice.nullable
                : Value.init.nullable;
        return last.unknownChoice == own
            ? Value.init.nullable
            : Nullable!Value.init;
    }
    const isLvalue = FullExpressionEnd.isLvalue(FullExpressionEnd.Operand(
        isStorage: value.isShared,
        isOfCall: value.isOfCall,
        isThreadLocal: last.threadVariable == own,
    ));
    return isLvalue ? Nullable!Value(value) : Nullable!Value.init;
}


// Whether `value`, the one of an arm of a `?:` at `node`, can be a place. The
// rules read it last.
package bool canBeLvalue(Reading)(
    ref Reading reading,
    in ref Value value,
    in NodeIndex node,
) {
    if (value.isShared)
        return true;
    const unknown = reading.lastRead.unknownChoice;
    return !unknown.isNone && unmixed(reading, node) == unknown;
}
