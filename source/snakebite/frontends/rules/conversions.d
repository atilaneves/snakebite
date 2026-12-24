module snakebite.frontends.rules.conversions;


private:


import snakebite.frontends.rules.value: TypeSet, Value;
import snakebite.frontends.syntax.representation: BasicType;


package enum Conversion {
    refused,
    permitted,
    // The bounds that this frontend has for the value are wider than those of
    // dmd, and only the ones of dmd give the answer.
    undecided,
}


// Whether D converts `value` to `type` with no cast. `type` is not `void`.
package Conversion implicitConversion(in Value value, in BasicType type)
    @safe @nogc nothrow pure
{
    import snakebite.frontends.rules.types: factsOf;

    if (!value.isUsable)
        return Conversion.refused;
    if (value.type == type || value.convertsTo.has(type))
        return Conversion.permitted;
    // Two integer types of one size convert to each other, and a type
    // converts to each wider one. `bool` is narrower than each other type.
    if (type != BasicType.bool_ && (value.type == BasicType.bool_
            || type.factsOf.size >= value.type.factsOf.size))
        return Conversion.permitted;
    if (value.range.fits(type))
        return Conversion.permitted;
    return value.range.isExact ? Conversion.refused : Conversion.undecided;
}


// The types that D converts `value` to with no cast.
package TypeSet conversionsOf(in Value value) @safe @nogc nothrow pure {
    TypeSet result;
    // The integer types follow each other.
    foreach (type; BasicType.bool_ .. cast(BasicType) (BasicType.ulong_ + 1))
        if (implicitConversion(value, type) == Conversion.permitted)
            result.add(type);
    return result;
}
