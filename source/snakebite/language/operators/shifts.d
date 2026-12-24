module snakebite.language.operators.shifts;

private:

import snakebite.frontend.typefacts: typeFacts;


// The plan of a shift, decided in the module that has no type of dmd.
package(snakebite) alias ShiftPlan =
    imported!"snakebite.language.operators.integral".ShiftPlan;

package(snakebite) ShiftPlan shiftPlan(imported!"snakebite.frontend.ast".BinExp expression) {
    const operator = operatorOf(
        expression.isShlExp !is null, expression.isUshrExp !is null);
    return ShiftPlan.plain(operator, typeFacts(expression.e1.type));
}

package(snakebite) ShiftPlan shiftPlan(
    imported!"snakebite.frontend.ast".BinAssignExp expression,
) {
    import snakebite.language.operators.compound: compoundTarget;

    const operator = operatorOf(
        expression.isShlAssignExp !is null,
        expression.isUshrAssignExp !is null,
    );
    auto shifted = expression.e1;
    if (auto promotion = shifted.isCastExp)
        shifted = promotion.e1;

    return ShiftPlan.compound(
        operator,
        typeFacts(compoundTarget(expression).type),
        typeFacts(shifted.type),
        typeFacts(expression.e1.type).size,
    );
}


// The operator of a shift that is `<<`, `>>>` or, when it is none of them,
// `>>`.
private ShiftPlan.Operator operatorOf(in bool isLeft, in bool isUnsignedRight)
    @safe @nogc nothrow pure
{
    if (isLeft)
        return ShiftPlan.Operator.left;
    return isUnsignedRight
        ? ShiftPlan.Operator.unsignedRight
        : ShiftPlan.Operator.right;
}
