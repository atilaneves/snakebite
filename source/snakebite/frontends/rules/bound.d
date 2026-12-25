module snakebite.frontends.rules.bound;


// The numbers that the bounds of a range are. Each operation gives the same
// answer as the one of dmd, also where that is not the one of mathematics:
// the bounds decide which programs are valid. An operation whose result has
// too many bits gives the least or the greatest number (it saturates).
private:


// An integer of 65 bits: the values of `long` and of `ulong` with their sign.
package struct Bound {
    @safe @nogc nothrow pure:

    // The number is this one, less 2^64 when it is negative.
    package ulong low;
    package bool isNegative;

    package enum Bound least = Bound(0, true);
    package enum Bound greatest = Bound(ulong.max, false);
    package enum Bound zero = Bound(0, false);
    package enum Bound minusOne = Bound(ulong.max, true);

    // `public`: `min` and `max` of Phobos call it.
    public int opCmp(in Bound other) const {
        if (isNegative != other.isNegative)
            return isNegative ? -1 : 1;
        return low < other.low ? -1 : low > other.low;
    }

    // The absolute value, which `least` does not have.
    private ulong magnitude() const {
        return isNegative ? -low : low;
    }

    // The number with this magnitude, or zero.
    private static Bound ofMagnitude(in ulong magnitude, in bool isNegative) {
        return isNegative && magnitude != 0
            ? Bound(-magnitude, true)
            : Bound(magnitude, false);
    }

    private static Bound extreme(in bool isNegative) {
        return isNegative ? least : greatest;
    }

    // For the greatest number, dmd gives zero and not the least number.
    package Bound opUnary(string op : "~")() const {
        return this == greatest ? zero : Bound(~low, !isNegative);
    }

    package Bound opUnary(string op : "-")() const {
        if (this == least)
            return greatest;
        return low == 0 ? zero : Bound(-low, !isNegative);
    }

    package Bound opBinary(string op : "+")(in Bound other) const {
        const sum = low + other.low;
        const hasCarry = sum < low;
        if (isNegative != other.isNegative)
            return Bound(sum, !hasCarry);
        // Two numbers with one sign: the sum has that sign too.
        if (isNegative)
            return hasCarry ? Bound(sum, true) : least;
        return hasCarry ? greatest : Bound(sum, false);
    }

    package Bound opBinary(string op : "-")(in Bound other) const {
        if (other == least)
            return isNegative ? Bound(low, false) : greatest;
        return this + -other;
    }

    package Bound opBinary(string op : "*")(in Bound other) const {
        import core.checkedint: mulu;

        if (this == zero || other == zero)
            return zero;
        const isProductNegative = isNegative != other.isNegative;
        if (this == least || other == least)
            return extreme(isProductNegative);
        bool overflows;
        const product = mulu(magnitude, other.magnitude, overflows);
        return overflows
            ? extreme(isProductNegative)
            : ofMagnitude(product, isProductNegative);
    }

    package Bound opBinary(string op : "/")(in Bound divisor) const {
        if (divisor == least)
            return this == least ? Bound(1, false) : zero;
        if (divisor == zero)
            return extreme(isNegative);
        const isQuotientNegative = isNegative != divisor.isNegative;
        const magnitude = divisor.magnitude;
        if (this != least)
            return ofMagnitude(this.magnitude / magnitude, isQuotientNegative);
        // 2^64 divided by the magnitude.
        if (magnitude == 1)
            return extreme(isQuotientNegative);
        const isPowerOf2 = (magnitude & (magnitude - 1)) == 0;
        const quotient = ulong.max / magnitude + isPowerOf2;
        return ofMagnitude(quotient, isQuotientNegative);
    }

    // `count` is not negative for a shift that a program can do.
    package Bound opBinary(string op : "<<")(in Bound count) const {
        import core.bitop: bsr;

        if (low == 0)
            return this;
        if (count.isNegative || count.low > maxShift - bsr(magnitude))
            return extreme(isNegative);
        return Bound(low << count.low, isNegative);
    }

    package Bound opBinary(string op : ">>")(in Bound count) const {
        if (count.isNegative || count.low > maxShift)
            return isNegative ? minusOne : zero;
        if (this == least)
            return count.low == 0
                ? least
                : Bound(ulong.max << (maxShift + 1 - count.low), true);
        const signBits = isNegative ? ulong.max : 0;
        return Bound((low ^ signBits) >> count.low ^ signBits, isNegative);
    }
}


// The greatest count of a shift of 64 bits.
private enum maxShift = 63;
