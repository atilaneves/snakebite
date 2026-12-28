module snakebite.frontends.rules.downcasts;


// The conversion of what a cast to a derived class gives. dmd takes such a cast
// away when a conversion to a base class comes next: with `B b`, the value of
// `A a = cast(C) b` is `b` itself, also when the object is not a `C`
// (`visitCast` of `optimize.d`). The default frontend has that in the tree that
// dmd gives it.
private:


import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex;


// What a cast to a derived class was made of.
package struct Downcast {
    // Where the result of the cast is.
    package size_t place;
    // The operand, whose storage nothing changes.
    package Value operand;
}


// Whether a value of a class is what a cast to a derived class gives.
package enum IsDowncast : ubyte {
    no,
    // `Reading.downcasts` has the operand.
    yes,
    // It is an arm of a `?:` with such a value: dmd converts each arm alone.
    inArm,
    // It is the operand of such a cast, which a conversion took away. dmd
    // does that only where it optimises the expression.
    removed,
    // As above, and the operand is itself what such a cast gives.
    removedFromYes,
}


package bool isOfRemoved(in IsDowncast isDowncast) @safe @nogc nothrow pure {
    return isDowncast == IsDowncast.removed
        || isDowncast == IsDowncast.removedFromYes;
}


// The object `value`, the one of the expression at `node`, as one of the class
// `type`, which is its class or a base class of it.
//
// dmd optimises a conversion until nothing changes: it takes the conversion
// away, which gives the cast below it the new type, and then it takes that cast
// away too when its operand converts to the new type, and so on.
package Value asObjectOf(Reading)(
    ref Reading reading,
    in Value value,
    in Type type,
    in NodeIndex node,
) {
    // `auto`: it gets what the rules know of it.
    auto same = value.reinterpreted(type);
    same.isDowncast = value.isDowncast;
    final switch (value.isDowncast) with (IsDowncast) {
        case no, removed:
            return same;
        case inArm:
            if (value.type.unqualified != type.unqualified)
                reading.notImplemented(
                    node,
                    "a conversion of a `?:` with a cast to a derived class",
                );
            return same;
        case yes, removedFromYes: {
            const operand = operandOf(reading, value);
            if (!isTakenAway(*reading.elaboration, operand.type, type))
                return same;
            // `auto`: it gets what the rules know of it.
            auto result = asObjectOf(reading, operand, type, node);
            if (result.isDowncast == no)
                result.isDowncast = removed;
            else if (result.isDowncast == yes)
                result.isDowncast = removedFromYes;
            return result;
        }
    }
}


// What the rules know of a value with `isDowncast` after a cast to a pointer.
// dmd does not take a cast away that is below one.
package IsDowncast asPointer(in IsDowncast isDowncast)
    @safe @nogc nothrow pure
{
    return isDowncast.isOfRemoved ? IsDowncast.removed : IsDowncast.no;
}


// Whether dmd takes a cast away that has an operand of the class `operand` and
// that a conversion gave the type `type`.
private bool isTakenAway(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type operand,
    in Type type,
) {
    import snakebite.frontends.rules.classes: baseOf, isSameOrBase;

    // `Object`, the class with no base class, takes each object, also one that
    // has that type.
    return baseOf(elaboration, type).isNull
        || (operand.unqualified != type.unqualified
            && isSameOrBase(elaboration, type, operand));
}


private Value operandOf(Reading)(ref Reading reading, in Value value) {
    import snakebite.failure.report: internalFailure;

    // The last cast with this place is the one that wrote it.
    foreach_reverse (each; reading.downcasts)
        if (each.place == value.place)
            return each.operand;
    internalFailure("a cast to a derived class has no operand");
}


// Whether dmd converts each arm of a `?:` alone for the expression at `node`,
// which is a cast of an object. The casts of the arms do not get a call of
// druntime, so they do not test the object (`visitCond` of `dcast.d` and
// `lowerCastExp` of `expressionsem.d`).
package bool isCastOfArms(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.mixins: unmixed;
    import snakebite.frontends.syntax.representation: CastParts, Node;

    // `auto`: it goes to the operand of each cast.
    auto kind = reading.node(node).kind;
    // Not `auto`, which is `const` here.
    NodeIndex each = node;
    while (kind == Node.Kind.cast_) {
        each = unmixed(reading, reading.parts!CastParts(each).operand);
        kind = reading.node(each).kind;
    }
    return each != node && kind == Node.Kind.conditional;
}
