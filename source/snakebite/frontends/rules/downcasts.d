module snakebite.frontends.rules.downcasts;


// The conversion of what a cast to a derived class gives. dmd takes such a cast
// away when a conversion to a base class comes next: with `B b`, the value of
// `A a = cast(C) b` is `b` itself, also when the object is not a `C`
// (`visitCast` of `optimize.d`). The default frontend has that in the tree that
// dmd gives it.
private:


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
}


// The object `value`, the one of the expression at `node`, as one of the class
// `type`, which is its class or a base class of it.
package Value asObjectOf(Reading)(
    ref Reading reading,
    in Value value,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.classes: isSameOrBase;

    final switch (value.isDowncast) with (IsDowncast) {
        case no, removed:
            return value.reinterpreted(type);
        case inArm:
            if (value.type.unqualified != type.unqualified)
                reading.notImplemented(
                    node,
                    "a conversion of a `?:` with a cast to a derived class",
                );
            return value.reinterpreted(type);
        case yes: {
            const operand = operandOf(reading, value);
            const isOfBase = operand.type.unqualified != type.unqualified
                && isSameOrBase(*reading.elaboration, type, operand.type);
            if (!isOfBase)
                return value.reinterpreted(type);
            // `auto`: it gets what the rules know of it.
            auto result = asObjectOf(reading, operand, type, node);
            result.isDowncast = IsDowncast.removed;
            return result;
        }
    }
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
