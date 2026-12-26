module snakebite.language.operators.integral;


// How an operator on integers and a cast between integers run, decided from
// `TypeFacts` alone. It has no type of a frontend, so each frontend asks the
// same function.
private:


import snakebite.native.value: CastKind, TypeFacts;


// How a shift (`<<`, `>>`, `>>>` and the compound forms) runs. dmd gives the
// left operand the common type of both promoted operands, which can be wider
// than the target (`int <<= long`) or differ from it in signedness
// (`int >>= uint`), so the width, the count mask and the kind of right
// shift come from that operation type, not from the target's own.
package(snakebite) struct ShiftPlan {
    package(snakebite) enum Direction {
        left,
        rightArithmetic,
        rightLogical,
    }

    // The operator as the source spells it.
    package(snakebite) enum Operator {
        left,
        right,
        unsignedRight,
    }

    package(snakebite) Direction direction;
    // Bytes the shift runs at; the count is masked to `width * 8` bits as
    // the CPU does.
    package(snakebite) size_t width;
    // Whether the target widens to `width` by sign extension.
    package(snakebite) bool signExtend;

    // A plain shift. Its operands are already promoted, so the type of the
    // left one is the operation type.
    package(snakebite) static ShiftPlan plain(
        in Operator operator,
        in TypeFacts left,
    ) @safe @nogc nothrow pure {
        return ShiftPlan(
            directionOf(operator, left),
            left.size,
            !left.isUnsigned,
        );
    }

    // A compound shift of a target of `target` that runs at `width` bytes.
    // `shifted` is the type under the promotion cast: its signedness is how
    // dmd's code generator picks the instruction of `>>=`.
    package(snakebite) static ShiftPlan compound(
        in Operator operator,
        in TypeFacts target,
        in TypeFacts shifted,
        in size_t width,
    ) @safe @nogc nothrow pure {
        const direction = directionOf(operator, shifted);
        // On x86-64 a shift whose operation type is `int`-wide runs at the
        // width of a narrower target, so `>>>=` sees its unsigned bit pattern.
        // An operation type wider than `int` (`byte >>>= long`) sees the sign
        // extended target instead. ldc disagrees: it shifts the unsigned byte,
        // so `byte b = -100; b >>>= 8L` stores -1 in dmd and 0 in ldc.
        // snakebite follows dmd, the host compiler of `bin/ut`.
        const narrowLogical = direction == Direction.rightLogical
            && target.size < width && width == int.sizeof;
        return ShiftPlan(
            direction,
            width,
            !target.isUnsigned && !narrowLogical,
        );
    }

    private static Direction directionOf(
        in Operator operator,
        in TypeFacts shifted,
    ) @safe @nogc nothrow pure {
        final switch (operator) with (Operator) {
            case left:
                return Direction.left;
            case right:
                return shifted.isUnsigned
                    ? Direction.rightLogical
                    : Direction.rightArithmetic;
            case unsignedRight:
                return Direction.rightLogical;
        }
    }
}


// How a value of the integral type `source` becomes one of the integral type
// `destination`, which is not `bool`: a cast to `bool` is `CastKind.truth`
// for each source.
package(snakebite) CastKind integralCast(
    in TypeFacts source,
    in TypeFacts destination,
) @safe @nogc nothrow pure {
    if (destination.size == source.size)
        return CastKind.copy;
    if (destination.size < source.size)
        return CastKind.narrow;
    return source.isUnsigned
        ? CastKind.widenUnsigned
        : CastKind.widenSigned;
}


// Whether a compound assignment to an integer reads its target, and finds the
// place of it, before its right operand. `targetSize` and `operationSize` are
// the sizes of the type of the target and of the type that dmd promotes both
// operands to. dmd then makes `a = cast(T) (a op b)` of `a op= b`, with one
// evaluation of the place of `a`, and so it does for each promotion to eight
// bytes. For a promotion to four bytes it does so only for a division: no other
// operator needs the high bits of the target, and then dmd has no promotion
// (`fixconvop` in `cgelem.d`).
package(snakebite) bool readsPromotedIntegerFirst(
    in bool isDivision,
    in size_t targetSize,
    in size_t operationSize,
) @safe @nogc nothrow pure {
    return targetSize < operationSize
        && (isDivision || operationSize > int.sizeof);
}
