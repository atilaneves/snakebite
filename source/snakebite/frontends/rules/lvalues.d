module snakebite.frontends.rules.lvalues;


// Which expressions dmd takes as places: it reads the result of a full
// expression after the destructors when the result is one.
private:


import snakebite.frontends.rules.mixins: unmixed;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: Node;
import snakebite.language.traversal.expressionend: FullExpressionEnd;


// What the value of an expression does not say: the last expressions of some
// kinds that the rules read. Each arm of a `?:` changes them.
package struct LastRead {
    // The last `?:` whose arms are both places.
    package NodeIndex choiceOfPlaces;
    // The last name of a thread-local variable.
    package NodeIndex threadVariable;
}


// Whether dmd takes the value of the expression at `node` as a place.
package bool isLvalue(Reading)(
    ref Reading reading,
    in ref Value value,
    in NodeIndex node,
) {
    const own = unmixed(reading, node);
    if (reading.node(own).kind == Node.Kind.conditional)
        return reading.lastRead.choiceOfPlaces == own;
    return FullExpressionEnd.isLvalue(FullExpressionEnd.Operand(
        isStorage: value.isShared,
        isOfCall: value.isOfCall,
        isThreadLocal: reading.lastRead.threadVariable == own,
    ));
}
