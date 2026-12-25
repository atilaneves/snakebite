module snakebite.language.operators.compound;

private:

import snakebite.frontend.typefacts: baseType;

import snakebite.language.operators.arithmetic: ArithmeticPlan;
import snakebite.language.operators.casts: CastPlan;
import snakebite.frontend.typefacts: typeFacts;

// DMD represents the target of a compound assignment at its promoted
// operation type. The original target type remains on the assignment node;
// use that pair to remove only this frontend-generated lvalue promotion.
public imported!"snakebite.frontend.ast".Expression compoundTarget(
    imported!"snakebite.frontend.ast".BinAssignExp expression,
) {
    const type = expression.type.baseType;
    if (sameScalar(expression.e1.type.baseType, type))
        return expression.e1;

    // A shift by a wider count promotes the target twice, e.g.
    // `cast(long)cast(int)b` for a `byte`.
    for (auto promotion = expression.e1.isCastExp; promotion !is null;
            promotion = promotion.e1.isCastExp)
        if (sameScalar(promotion.e1.type.baseType, type))
            return promotion.e1;
    return expression.e1;
}

// The assignment's own type is `const` when it initialises a `const`
// variable, while the target it promotes is not. The ordinary case is the
// first comparison alone.
private bool sameScalar(
    imported!"snakebite.frontend.ast".Type a, in imported!"snakebite.frontend.ast".Type b,
) {
    return a.equals(b) || (a.ty == b.ty && a.isTypeBasic !is null);
}

// How a compound assignment `target op= step` moves its target in and out
// of the operation. dmd types the operation in the common type of both
// operands (`int += double` runs as a `double` operation), reads the target
// converted to that type and converts the result back to the target's own
// type. `step` has already been converted to the operation type by dmd.
package(snakebite) struct CompoundConversion {
    // The target and the operation differ in kind, not only in width: an
    // integral target under a floating operation. A same-kind width change
    // stays with the width-only handling each target kind already has.
    bool crossesKind;
    // The target is read before the right operand.
    bool readsTargetFirst;
    // `crossesKind` only. From the target's type to the type the operation
    // runs in.
    CastPlan load;
    // From the operation's own type to the type the operation runs in. The
    // step widens exactly; `copy` when the two are the same type.
    CastPlan step;
    // From the type the operation runs in back to the target's type.
    CastPlan store;
}

package(snakebite) CompoundConversion compoundConversion(
    imported!"snakebite.frontend.ast".BinAssignExp expression,
) {
    import snakebite.language.operators.arithmetic: arithmeticKind;
    import snakebite.language.operators.casts: classify;
    import snakebite.native.value: TypeFacts;

    auto targetType = compoundTarget(expression).type;
    auto operationType = expression.e1.type;
    const crossesKind =
        arithmeticKind(targetType) != arithmeticKind(operationType);
    const readsFirst = readsTargetFirst(
        arithmeticKind(operationType), crossesKind,
        typeFacts(targetType).size, typeFacts(operationType).size);
    if (!crossesKind)
        return CompoundConversion(false, readsFirst);

    auto precisionType = operationPrecision(targetType, operationType);
    return CompoundConversion(
        true,
        readsFirst,
        classify(targetType, precisionType),
        classify(operationType, precisionType),
        classify(precisionType, targetType),
    );
}

// Whether the target is read before the right operand. An integral target of an
// integral operation keeps the ordinary right-operand-first order.
package(snakebite) bool readsTargetFirst(
    in ArithmeticPlan.Kind operationKind, in bool crossesKind,
    in size_t targetSize, in size_t operationSize,
) {
    import snakebite.language.operators.floating: readsPromotedFirst;

    with (ArithmeticPlan.Kind) final switch (operationKind) {
        case floating, complex:
            return readsPromotedFirst(crossesKind, targetSize, operationSize);
        case integral, pointerOffset, pointerDifference, vector:
            return false;
    }
}

// The type native code runs an integral target's floating operation in: see
// `operationSizeFor`.
private imported!"snakebite.frontend.ast".Type operationPrecision(
    imported!"snakebite.frontend.ast".Type targetType,
    imported!"snakebite.frontend.ast".Type operationType,
) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontend.ast: TY, Type;
    import snakebite.frontend.typefacts: baseType;
    import snakebite.language.operators.floating: operationSizeFor;

    const isUlong = targetType.baseType.ty == TY.Tuns64;
    switch (operationSizeFor(isUlong, typeFacts(operationType).size)) {
        case real.sizeof: return Type.tfloat80;
        case double.sizeof: return Type.tfloat64;
        default: internalFailure("an integer target has no such operation");
    }
}
