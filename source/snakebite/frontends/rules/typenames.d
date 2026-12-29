module snakebite.frontends.rules.typenames;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: InstanceIndex;
import snakebite.frontends.rules.typetable: hasMembers, Type;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, MemberSlot, NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, Qualifiers, Template;
import std.typecons: Flag;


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
        case functionLiteral, function_, delegate_, parameter, placeholder:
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


// Whether the names of the types that are arguments of a template have the
// names of what is around those types.
package alias HasFullArguments = Flag!"HasFullArguments";


// Whether the name is written as a qualified template argument: dmd collapses
// eponymous template members there (`hdrgen.d`), while `toPrettyChars` keeps
// them.
private alias IsTemplateArgument = Flag!"IsTemplateArgument";


// The name of the enum or the type with members `type` in its type
// information: `toPrettyChars` in `dsymbol.d` of dmd.
package string prettyNameOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in HasFullArguments areFull,
) {
    return prettyNameOf(elaboration, type, areFull, IsTemplateArgument.no);
}


// As above.
private string prettyNameOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in HasFullArguments areFull,
    in IsTemplateArgument isArgument,
) {
    import std.conv: text;

    const around = elaboration.declaredType(type).instance;
    const scope_ = elaboration.scopeOfDeclared(type);
    const prefix =
        prettyAround(elaboration, scope_, around, areFull, isArgument);
    if (isArgument && !around.isNone && standsFor(elaboration, around, type)) {
        assert(prefix.length > 0 && prefix[$ - 1] == '.');
        return prefix[0 .. $ - 1];
    }
    const name = elaboration.spellingOf(nameOfDeclared(elaboration, type));
    return text(prefix, name);
}


// The names of `instance` and of what is around it, or of the module of
// `scope_` when it is none, with a dot after each.
private string prettyAround(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in InstanceIndex instance,
    in HasFullArguments areFull,
    in IsTemplateArgument isArgument,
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
        return prettyAround(elaboration, own, made.outer, areFull, isArgument);
    }
    const template_ = elaboration.templateOf(instance);
    const name = template_.name;
    final switch (template_.form) with (Template.Form) {
        case members, classMembers:
            return text(
                prettyNameOf(
                    elaboration,
                    made.result.type,
                    areFull,
                    isArgument,
                ),
                ".",
            );
        case function_: {
            if (isArgument && isEponymousFunction(elaboration, instance))
                return around;
            return text(
                around,
                prettyFunctionName(elaboration, own, template_),
                ".",
            );
        }
        case functionTemplate: {
            const spelling = prettyFunctionName(elaboration, own, template_);
            const arguments = prettyArguments(elaboration, own, areFull);
            return isArgument
                ? text(around, spelling, arguments, ".")
                : text(around, spelling, arguments, ".", spelling, ".");
        }
        case block, struct_, union_, class_, interface_:
            return text(
                around,
                elaboration.spellingOf(own.identifierOf(name)),
                prettyArguments(elaboration, own, areFull),
                ".",
            );
        case mixedDeclarations, mixedStatements:
            return around;
        case constant, alias_, literal, mixinTemplate:
            own.notImplementedAt(
                /*position*/ 0,
                "type information of a type in such a declaration",
            );
    }
}


// Whether `instance`, a function, is the eponymous member of an enclosing
// template block (`template f(T) { void f() {} }`).
private bool isEponymousFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    const outer = elaboration.instance(instance).outer;
    if (outer.isNone)
        return false;
    const outerTemplate = elaboration.templateOf(outer);
    if (outerTemplate.form != Template.Form.block)
        return false;
    const template_ = elaboration.templateOf(instance);
    return !outerTemplate.name.isNone && !template_.name.isNone
        && elaboration.scopeOf(outer).identifierOf(outerTemplate.name)
            == elaboration.scopeOf(instance).identifierOf(template_.name);
}


// The name of the function `template_` in `toPrettyChars`: dmd writes
// constructors, destructors, postblits, and thread-local module constructors
// and destructors in source spelling rather than their internal names.
private const(char)[] prettyFunctionName(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in Template template_,
) {
    import snakebite.frontends.syntax.identifiers: Identifiers;
    import snakebite.start.data: StartRole;

    if (!template_.startRole.isNull)
        final switch (template_.startRole.get) with (StartRole) {
            case threadConstructor:
                return "static this";
            case threadDestructor:
                return "static ~this";
            case unitTest, sharedConstructor, sharedDestructor,
                    independentConstructor, crtConstructor, crtDestructor:
                break;
        }
    const identifier = scope_.identifierOf(template_.name);
    if (!template_.thisSlot.isNone) {
        if (identifier == Identifiers.WellKnown.__ctor_)
            return "this";
        if (identifier == Identifiers.WellKnown.__dtor_)
            return "~this";
        if (identifier == Identifiers.WellKnown.__postblit_)
            return "this(this)";
    }
    return elaboration.spellingOf(identifier);
}


// The arguments of the template that `scope_` is an instance of.
private string prettyArguments(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in HasFullArguments areFull,
) {
    import std.algorithm.iteration: map;
    import std.array: join;
    import std.conv: text;

    const template_ = elaboration.instance(scope_.instance).template_;
    // `auto`: it gets each argument.
    auto names = new string[scope_.template_(template_).numParameters];
    // dmd puts one keyword after the `!` with no parentheses. `typeof(null)`
    // and `noreturn` are none for it.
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
                "type information of a type with this template argument",
            );
        isPlain = isPlain && meaning.type.isBasic
            && !meaning.type.isAny(BasicType.null_)
            && !meaning.type.isAny(BasicType.noreturn_);
        name = meaning.type.isBasic
            ? meaning.type.basic.nameOfBasic
            : nameOfArgument(elaboration, meaning.type, areFull);
    }
    return isPlain
        ? text("!", names[0])
        : text("!(", names.join(", "), ")");
}


// The name of the type `type` as an argument of a template: `toChars` of
// `TypeStruct` and `TypeClass` in dmd. A type that an instance stands for has
// the name of the instance. The arguments in that name are not full for dmd.
private string nameOfArgument(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in HasFullArguments isFull,
) {
    import std.conv: text;

    if (isFull)
        return prettyNameOf(
            elaboration,
            type,
            HasFullArguments.no,
            IsTemplateArgument.yes,
        );
    const last = elaboration.spellingOf(nameOfDeclared(elaboration, type));
    const instance = elaboration.declaredType(type).instance;
    const isInstance =
        !instance.isNone && standsFor(elaboration, instance, type);
    return isInstance
        ? text(
            last,
            prettyArguments(
                elaboration,
                elaboration.scopeOf(instance),
                HasFullArguments.no,
            ),
        )
        : last.idup;
}


// Whether dmd takes `instance` for its member `type`: they have one name.
private bool standsFor(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
    in Type type,
) {
    const template_ = elaboration.templateOf(instance);
    return !template_.name.isNone && !template_.hasMembers
        && !template_.isFunction
        && elaboration.scopeOf(instance).identifierOf(template_.name)
            == nameOfDeclared(elaboration, type);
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
