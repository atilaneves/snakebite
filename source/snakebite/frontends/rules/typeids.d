module snakebite.frontends.rules.typeids;


private:


import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: BasicType, Qualifiers;


// `typeid(a)` at `node`.
package Value typeidValue(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.layouts: layoutOf;
    import snakebite.frontends.rules.mangling: typeInfoSymbol;
    import snakebite.frontends.rules.names: objectMeaning;
    import snakebite.language.call.druntimehook: ObjectMember;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const operand = meaningOf(
        *elaboration,
        reading.source,
        reading.firstChild(node),
    );
    if (operand == typeof(operand).invalid)
        return reading.invalid;
    if (!operand.isType)
        reading.notImplemented(node, "the `typeid` of an expression");
    if (!isInDruntime(*elaboration, operand.type))
        reading.notImplemented(
            node,
            "the `typeid` of a type that druntime does not have",
        );
    const described = objectMeaning(*elaboration, ObjectMember.TypeInfo);
    const place = reading.temporary(described.type);
    static if (Reading.hasCode) {
        const symbol = typeInfoSymbol(*elaboration, operand.type);
        reading.loadFixedAddress(
            place,
            elaboration.addressOfSymbol(symbol, symbol),
        );
    }
    return Value.ofPlace(place, described.type);
}


// Whether druntime has the `TypeInfo` of `type`: see `builtinTypeInfo` of dmd.
private bool isInDruntime(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    if (type.qualifiers != Qualifiers.none)
        return false;
    if (type.isBasic)
        return true;
    if (elaboration.kindOf(type) != TypeTable.Kind.dynamicArray)
        return false;
    const element = elaboration.nextOf(type);
    const isText = element.unqualified == Type(BasicType.char_)
        && (element.qualifiers == Qualifiers.const_
            || element.qualifiers == Qualifiers.immutable_);
    return isText
        || (element.isBasic && element.qualifiers == Qualifiers.none);
}
