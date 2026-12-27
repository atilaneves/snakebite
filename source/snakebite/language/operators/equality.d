module snakebite.language.operators.equality;


private:


// How a program finds out if two values that it has in memory are equal. A
// frontend gives the facts of its types, so this module has no type of one.
//
// Which values D compares like this, and which it compares field by field or
// with a function of druntime, is not a part of the plan: it is a rule of the
// language, which dmd applies in its semantic pass.
package(snakebite) struct EqualityPlan {
    @safe @nogc nothrow pure:

    package(snakebite) enum Kind {
        // The values are equal, and nothing looks at them.
        equal,
        // The values are not equal, and nothing looks at them.
        different,
        // They are equal when their bytes are.
        bytes,
        // They are slices, and equal when their lengths and the bytes of their
        // elements are.
        elements,
    }

    package(snakebite) Kind kind;
    // Of one value for `bytes`, and of one element for `elements`.
    package(snakebite) size_t size;

    // Two values of one type with `size` bytes. A struct with no fields has a
    // byte with no meaning, and compiled code reads it only when an operand
    // has an effect: `isTrivial` says that neither has one.
    package(snakebite) static EqualityPlan ofValues(
        in size_t size,
        in bool isEmptyStruct,
        in bool isTrivial,
    ) {
        return isEmptyStruct && isTrivial
            ? EqualityPlan(Kind.equal)
            : EqualityPlan(Kind.bytes, size);
    }

    // Two values of a floating point type of `size` bytes, for `is`. A `real`
    // has bytes with no meaning at its end.
    package(snakebite) static EqualityPlan ofFloating(in size_t size) {
        import core.stdc.limits: CHAR_BIT;

        enum numExponentBits = 16;
        enum realSize = (real.mant_dig + numExponentBits) / CHAR_BIT;

        return EqualityPlan(
            Kind.bytes,
            size == real.sizeof ? realSize : size,
        );
    }

    // Two static arrays, or two other values that can have different sizes.
    package(snakebite) static EqualityPlan ofArrays(
        in size_t leftSize,
        in size_t rightSize,
    ) {
        return leftSize == rightSize
            ? EqualityPlan(Kind.bytes, leftSize)
            : EqualityPlan(Kind.different);
    }

    package(snakebite) static EqualityPlan ofSlices(in size_t elementSize) {
        return EqualityPlan(Kind.elements, elementSize);
    }
}
