module snakebite.frontends.rules.typenames;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: BasicType, Qualifiers;


// The text of `T.stringof` at `node`, where `T` is `type`.
package string nameOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    import std.conv: text;

    const own = type.qualifiers;
    if (own == Qualifiers.none)
        return unqualifiedName(elaboration, scope_, node, type);
    // `auto`: each qualifier goes around it.
    auto result = unqualifiedName(elaboration, scope_, node, type.unqualified);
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


private string unqualifiedName(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.typetable: TypeTable;
    import std.conv: text;

    string ofNext() {
        return nameOf(elaboration, scope_, node, elaboration.nextOf(type));
    }

    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic:
            return type.basic.nameOfBasic;
        case pointer:
            return text(ofNext, "*");
        case dynamicArray:
            return text(ofNext, "[]");
        case staticArray:
            return text(ofNext, "[", elaboration.lengthOf(type), "]");
        case associativeArray, enum_, struct_, union_, class_, functionLiteral,
                function_, parameter, placeholder:
            scope_.notImplemented(node, "the name of this type");
    }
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
