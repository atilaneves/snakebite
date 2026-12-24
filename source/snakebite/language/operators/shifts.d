module snakebite.language.operators.shifts;

private:

import snakebite.frontend.typefacts: typeFacts;


// The plan of a shift, decided in the module that has no type of dmd.
package(snakebite) alias ShiftPlan =
    imported!"snakebite.language.operators.integral".ShiftPlan;

package(snakebite) ShiftPlan shiftPlan(imported!"snakebite.frontend.ast".BinExp expression) {
    const operator = expression.isShlExp
        ? ShiftPlan.Operator.left
        : expression.isUshrExp
            ? ShiftPlan.Operator.unsignedRight
            : ShiftPlan.Operator.right;

    return ShiftPlan.plain(operator, typeFacts(expression.e1.type));
}

package(snakebite) ShiftPlan shiftPlan(
    imported!"snakebite.frontend.ast".BinAssignExp expression,
) {
    import snakebite.language.operators.compound: compoundTarget;

    const operator = expression.isShlAssignExp
        ? ShiftPlan.Operator.left
        : expression.isUshrAssignExp
            ? ShiftPlan.Operator.unsignedRight
            : ShiftPlan.Operator.right;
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
