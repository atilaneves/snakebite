module snakebite.frontends.rules.typenames;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.rules.meanings: InstanceIndex;
import snakebite.frontends.rules.typetable: hasMembers;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, MemberSlot, NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, Qualifiers, Template;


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
        case enum_, struct_, union_, class_, interface_:
            if (elaboration.declaredType(type).instance.isNone)
                return elaboration
                    .spellingOf(nameOfDeclared(elaboration, type)).idup;
            scope_.notImplemented(node, "the name of a type of an instance");
        case functionLiteral, placeholder:
            scope_.notImplemented(node, nameOfOtherType);
    }
}


package enum nameOfOtherType = "the name of this type";


// The name in the declaration of the enum or the type with members `type`.
package IdentifierNumber nameOfDeclared(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.syntax.representation:
        AggregateParts, EnumTypeParts;

    const scope_ = elaboration.scopeOfDeclared(type);
    const declaration = elaboration.declaredType(type).node;
    const name = elaboration.kindOf(type).hasMembers
        ? scope_.parts!AggregateParts(declaration).name
        : scope_.parts!EnumTypeParts(declaration).name;
    return scope_.identifierAt(name);
}


// The name of the class `type` in its class information: `toPrettyChars` in
// `dsymbol.d` of dmd.
package string prettyNameOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import std.conv: text;

    const name = elaboration.spellingOf(nameOfDeclared(elaboration, type));
    const around = elaboration.declaredType(type).instance;
    const scope_ = elaboration.scopeOfDeclared(type);
    return text(prettyAround(elaboration, scope_, around), name);
}


// The names of `instance` and of what is around it, or of the module of
// `scope_` when it is none, with a dot after each.
private string prettyAround(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in InstanceIndex instance,
) {
    import std.algorithm.iteration: map;
    import std.array: join;
    import std.conv: text;

    if (instance.isNone)
        return elaboration.nameOf(scope_.module_)
            .map!(part => text(elaboration.spellingOf(part), "."))
            .join;
    const made = elaboration.instance(instance);
    const own = elaboration.scopeOf(instance);
    string around() {
        return prettyAround(elaboration, own, made.outer);
    }
    const name = elaboration.templateOf(instance).name;
    final switch (elaboration.templateOf(instance).form)
            with (Template.Form) {
        case members, classMembers:
            return text(prettyNameOf(elaboration, made.result.type), ".");
        case function_:
            return text(
                around,
                elaboration.spellingOf(own.identifierOf(name)),
                ".",
            );
        case block, struct_, union_, class_, interface_:
            return text(
                around,
                elaboration.spellingOf(own.identifierOf(name)),
                prettyArguments(elaboration, own),
                ".",
            );
        case mixedDeclarations, mixedStatements:
            return around;
        case functionTemplate, constant, alias_, literal, mixinTemplate:
            own.notImplementedAt(
                /*position*/ 0,
                "class information of a class in such a declaration",
            );
    }
}


// The arguments of the template that `scope_` is an instance of.
private string prettyArguments(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    import std.algorithm.iteration: map;
    import std.array: join;
    import std.conv: text;

    const template_ = elaboration.instance(scope_.instance).template_;
    // `auto`: it gets each argument.
    auto names = new string[scope_.template_(template_).numParameters];
    // `auto`: the arguments change it.
    auto isPlain = names.length == 1;
    foreach (i, ref name; names) {
        const meaning =
            elaboration.meaningIn(scope_, MemberSlot(cast(uint) i));
        const isNamed = meaning.isType
            && meaning.type.qualifiers == Qualifiers.none
            && (meaning.type.isBasic
                || elaboration.kindOf(meaning.type).hasMembers);
        if (!isNamed)
            scope_.notImplementedAt(
                /*position*/ 0,
                "class information of a class with this template argument",
            );
        isPlain = isPlain && meaning.type.isBasic;
        name = meaning.type.isBasic
            ? meaning.type.basic.nameOfBasic
            : prettyNameOf(elaboration, meaning.type);
    }
    return isPlain
        ? text("!", names[0])
        : text("!(", names.join(", "), ")");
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
