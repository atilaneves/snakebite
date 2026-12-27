module snakebite.frontends.rules.typeids;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: BasicType, Qualifiers;


// `typeid(a)` at `node`.
package Value typeidValue(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.entities: entityOf, valueOf;
    import snakebite.frontends.rules.evaluation: stopNext, StoppedOperation;
    import snakebite.frontends.rules.names: objectMeaning;
    import snakebite.frontends.rules.objects: classOfObject, infoOfClass;
    import snakebite.language.call.druntimehook: ObjectMember;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const operand = reading.firstChild(node);
    const entity = entityOf(reading, operand);
    if (reading.isInvalid)
        return Value.init;
    if (entity.isValue || !entity.meaning.isType) {
        const value = valueOf(reading, entity, operand);
        if (reading.isInvalid)
            return Value.init;
        if (elaboration.kindOf(value.type) != TypeTable.Kind.class_)
            reading.notImplemented(node, "the `typeid` of an expression");
        return classOfObject(reading, value, node);
    }
    const type = entity.meaning.type;
    if (isPlainClass(*elaboration, type))
        return infoOfClass(reading, type, node);
    const described = objectMeaning(*elaboration, ObjectMember.TypeInfo);
    const place = reading.temporary(described.type);
    stopNext(reading, node, StoppedOperation.typeInformation);
    static if (Reading.hasCode)
        reading.loadFixedAddress(
            place,
            typeInfoOf(*elaboration, reading.source, node, type),
        );
    return Value.ofPlace(place, described.type);
}


// Whether `type` is a class, whose type information is its class information.
// A class with a qualifier has type information of its own.
private bool isPlainClass(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in Type type,
) {
    return type.qualifiers == Qualifiers.none
        && elaboration.kindOf(type) == TypeTable.Kind.class_;
}


// The address of the type information of `type`, for the code at `node`.
package imported!"snakebite.native.address".Address typeInfoOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.mangling: typeInfoSymbol;

    if (isPlainClass(elaboration, type))
        return elaboration.classInfoOf(type);
    if (const known = type in elaboration.typeInfos)
        return *known;
    const isKnown = isInDruntime(elaboration, type);
    if (!isKnown)
        checkCanBuild(elaboration, scope_, node, type);
    // The symbol is in storage that the types inside `type` also use.
    const symbol = typeInfoSymbol(elaboration, type).idup;
    const address = isKnown
        ? elaboration.addressOfSymbol(symbol, symbol)
        : builtInfo(elaboration, scope_, node, type, symbol);
    elaboration.typeInfos[type] = address;
    return address;
}


// Stops at a type whose type information these rules do not make.
private void checkCanBuild(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    void stop(in string construct) {
        scope_.notImplemented(node, construct);
    }

    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case basic, pointer, dynamicArray, staticArray, enum_, struct_, union_,
                class_:
            return;
        case function_:
            return stop("the `typeid` of a function type");
        case interface_:
            return stop("the `typeid` of an interface");
        case associativeArray:
            return stop("the `typeid` of an associative array");
        case functionLiteral, parameter, placeholder:
            return stop("the `typeid` of this type");
    }
}


// As `typeInfoOf`, for a type that `checkCanBuild` lets pass and whose type
// information has the name `symbol`.
private imported!"snakebite.native.address".Address builtInfo(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
    in char[] symbol,
) {
    import snakebite.failure.report: internalFailure;
    import snakebite.frontends.rules.structinfos: structInfo;
    import snakebite.language.statics.typedata: arrayInfo, namedQualifier,
        pointerInfo, qualifiedInfo, staticArrayInfo;

    // `auto`: a type table has no copy, and each use of it changes nothing.
    auto infoOf(in Type inner) {
        return typeInfoOf(elaboration, scope_, node, inner);
    }

    // `auto`: it writes the data of the program.
    auto data = elaboration.typeData;

    auto made(in TypeInfo info) {
        return elaboration.addressOfTypeInfo(symbol, cast(const(void)*) info);
    }

    if (type.qualifiers != Qualifiers.none) {
        const own = type.qualifiers;
        const isShared = (own & Qualifiers.shared_) != 0;
        const others = cast(Qualifiers) (own & ~Qualifiers.shared_);
        const base = isShared
            ? elaboration.qualified(type.unqualified, others)
            : type.unqualified;
        const qualifier = namedQualifier(
            isShared,
            (own & Qualifiers.immutable_) != 0,
            (own & Qualifiers.inout_) != 0,
        );
        const info = infoOf(base);
        return made(qualifiedInfo(data, qualifier, info));
    }
    const kind = elaboration.kindOf(type);
    if (kind == TypeTable.Kind.basic)
        return made(data.newObject!TypeInfo);
    if (kind == TypeTable.Kind.enum_)
        return enumInfo(elaboration, scope_, node, type, symbol);
    if (kind.isAggregate)
        return structInfo(elaboration, scope_, node, type, symbol);
    const next = infoOf(elaboration.nextOf(type));
    if (kind == TypeTable.Kind.pointer)
        return made(pointerInfo(data, next));
    if (kind == TypeTable.Kind.dynamicArray)
        return made(arrayInfo(data, next));
    if (kind == TypeTable.Kind.staticArray) {
        const length = cast(size_t) elaboration.lengthOf(type);
        return made(staticArrayInfo(data, next, length));
    }
    internalFailure("a type has type information that no rule makes");
}


// As `builtInfo`, for an enum.
private imported!"snakebite.native.address".Address enumInfo(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
    in char[] symbol,
) {
    import snakebite.frontends.rules.initials: writeInitial;
    import snakebite.frontends.rules.layouts: factsOf;
    import std.conv: text;

    const declared = elaboration.declaredType(type);
    if (!declared.instance.isNone)
        scope_.notImplemented(node, "the `typeid` of an enum in a declaration");
    const own = elaboration.scopeOfDeclared(type);
    // It is the first child of the declaration.
    const nameNode = own.firstChild(declared.node);
    const base = typeInfoOf(
        elaboration,
        scope_,
        node,
        elaboration.nextOf(type),
    );
    const facts = factsOf(elaboration, scope_, type);
    const name = text(
        elaboration.moduleNameOf(declared.module_),
        ".",
        elaboration.spellingOf(own.identifierAt(nameNode)),
    );
    // Only the object of its module has the type information of an enum of the
    // program.
    const shared_ = elaboration.isRoot(declared.module_) ? null : symbol;
    // `auto`: it writes the data of the program.
    auto data = elaboration.typeData;
    // `auto`: it gets its fields.
    auto info = data.newObject!TypeInfo_Enum;
    data.storeReference(&info.base, base);
    data.storeString(&info.name, name);
    data.storeInitial(info.m_init, facts, (scope ubyte[] bytes) {
        writeInitial(elaboration, scope_, type, bytes);
    });
    return elaboration.addressOfTypeInfo(shared_, cast(const(void)*) info);
}


// Whether druntime has the `TypeInfo` of `type`: see `builtinTypeInfo` of dmd.
private bool isInDruntime(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    if (type.qualifiers != Qualifiers.none)
        return false;
    if (type.isBasic)
        return !isLeavingType(type);
    if (elaboration.kindOf(type) != TypeTable.Kind.dynamicArray)
        return false;
    const element = elaboration.nextOf(type);
    const isText = element.unqualified == Type(BasicType.char_)
        && (element.qualifiers == Qualifiers.const_
            || element.qualifiers == Qualifiers.immutable_);
    return isText
        || (element.isBasic && element.qualifiers == Qualifiers.none
            && !isLeavingType(element));
}


// Whether `type` is `noreturn`, which is no basic type for dmd.
private bool isLeavingType(in Type type) @safe @nogc nothrow pure {
    return type.unqualified == Type(BasicType.noreturn_);
}
