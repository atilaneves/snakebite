module snakebite.language.operators.shifts;

private:

import snakebite.frontend.typefacts: typeFacts;


// The plan of a shift, decided in the module that has no type of dmd.
package(snakebite) alias ShiftPlan =
    imported!"snakebite.language.operators.integral".ShiftPlan;

package(snakebite) ShiftPlan shiftPlan(
    imported!"snakebite.frontend.ast".BinExp expression,
) {
    const operator = operatorOf(expression);
    return ShiftPlan.plain(operator, typeFacts(expression.e1.type));
}

package(snakebite) ShiftPlan shiftPlan(
    imported!"snakebite.frontend.ast".BinAssignExp expression,
) {
    import snakebite.language.operators.compound: compoundTarget;

    const operator = operatorOf(expression);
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


// The operator of the shift `expression`, plain or compound.
private ShiftPlan.Operator operatorOf(
    imported!"snakebite.frontend.ast".BinExp expression,
) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontend.ast: EXP;

    switch (expression.op) with (EXP) {
        case leftShift, leftShiftAssign:
            return ShiftPlan.Operator.left;
        case rightShift, rightShiftAssign:
            return ShiftPlan.Operator.right;
        case unsignedRightShift, unsignedRightShiftAssign:
            return ShiftPlan.Operator.unsignedRight;
        default:
            internalFailure("this expression is not a shift");
    }
}
