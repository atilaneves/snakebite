module snakebite.frontends.rules.typenames;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.syntax.numbers: IdentifierNumber, NodeIndex;
import snakebite.frontends.syntax.representation: BasicType, Qualifiers;


// The text of `T.stringof` at `node`, where `T` is `type`.
package string nameOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    return nameInside(elaboration, scope_, node, Qualifiers.none, type);
}


// As `nameOf`, for a part of a type whose qualifiers are `outer`. D does not
// write those again.
private string nameInside(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Qualifiers outer,
    in Type type,
) {
    import std.conv: text;

    const own = cast(Qualifiers) (type.qualifiers & ~outer);
    if (own == Qualifiers.none)
        return unqualifiedName(elaboration, scope_, node, type);
    // `auto`: each qualifier goes around it.
    auto result = unqualifiedName(elaboration, scope_, node, type);
    // D writes them in this order, the last one innermost.
    if (own & Qualifiers.const_)
        result = text("const(", result, ")");
    if (own & Qualifiers.inout_)
        result = text("inout(", result, ")");
    if (own & Qualifiers.shared_)
        result = text("shared(", result, ")");
    if (own & Qualifiers.immutable_)
        result = text("immutable(", result, ")");
    return result;
}


// The name of `type` without its qualifiers.
private string unqualifiedName(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.types: isCharacter;
    import snakebite.frontends.rules.typetable: TypeTable;
    import std.conv: text;

    string ofNext() {
        return nameInside(
            elaboration,
            scope_,
            node,
            type.qualifiers,
            elaboration.nextOf(type),
        );
    }

    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic:
            return type.basic.nameOfBasic;
        case pointer:
            return text(ofNext, "*");
        case dynamicArray: {
            const plain = elaboration.nextOf(type.unqualified);
            const isString = plain.isBasic && plain.basic.isCharacter
                && plain.qualifiers == Qualifiers.immutable_;
            return isString
                ? plain.basic.nameOfString
                : text(ofNext, "[]");
        }
        case staticArray:
            return text(ofNext, "[", elaboration.lengthOf(type), "]");
        case associativeArray:
            return text(
                ofNext,
                "[",
                nameOf(elaboration, scope_, node, elaboration.keyOf(type)),
                "]",
            );
        case enum_, struct_, union_:
            if (elaboration.declaredType(type).instance.isNone)
                return elaboration
                    .spellingOf(nameOfDeclared(elaboration, type)).idup;
            scope_.notImplemented(node, "the name of a type of an instance");
        case class_, functionLiteral, function_, parameter, placeholder:
            scope_.notImplemented(node, nameOfOtherType);
    }
}


package enum nameOfOtherType = "the name of this type";


// The name in the declaration of the enum, the struct or the union `type`.
package IdentifierNumber nameOfDeclared(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.typetable: isAggregate;
    import snakebite.frontends.syntax.representation:
        AggregateParts, EnumTypeParts;

    const scope_ = elaboration.scopeOfDeclared(type);
    const declaration = elaboration.declaredType(type).node;
    const name = elaboration.kindOf(type).isAggregate
        ? scope_.parts!AggregateParts(declaration).name
        : scope_.parts!EnumTypeParts(declaration).name;
    return scope_.identifierAt(name);
}


private string nameOfString(in BasicType character) @safe pure {
    import snakebite.language.call.druntimehook:
        dstringName, stringName, wstringName;

    if (character == BasicType.char_)
        return stringName;
    return character == BasicType.wchar_ ? wstringName : dstringName;
}


// The keyword of the type: its member of the enum has a `_` after it.
private string nameOfBasic(in BasicType type) @safe pure {
    import std.algorithm.searching: endsWith;
    import std.conv: text;

    if (type == BasicType.null_)
        return "typeof(null)";
    const name = text(type);
    return name.endsWith("_") ? name[0 .. $ - 1] : name;
}
