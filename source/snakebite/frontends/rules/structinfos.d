module snakebite.frontends.rules.structinfos;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: FieldIndex, Meaning;
import snakebite.frontends.rules.typetable: isAggregate, Type, TypeTable;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: IdentifierNumber, NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, isFloating, Qualifiers;


// Makes the type information of the struct or the union `type`, which has the
// name `symbol`, for the code at `node`.
package imported!"snakebite.native.address".Address structInfo(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
    in char[] symbol,
) {
    import snakebite.frontends.rules.layouts: factsOf, hasPointers;
    import snakebite.frontends.rules.mangling: mangledType;
    import snakebite.frontends.rules.typeids: typeInfoOf;
    import snakebite.language.statics.typedata: describeStruct;

    checkStruct(elaboration, scope_, node, type);
    const declared = elaboration.declaredType(type);
    // Only the object of its module has the type information of a struct of the
    // program that is in no template.
    const isOwn = elaboration.isRoot(declared.module_)
        && declared.instance.isNone;
    // `auto`: it writes the data of the program.
    auto data = elaboration.typeData;
    // `auto`: it gets its fields.
    auto info = data.newObject!TypeInfo_Struct;
    const facts = factsOf(elaboration, scope_, type);
    describeStruct(
        data,
        info,
        mangledType(elaboration, type),
        facts.alignment,
        hasPointers(elaboration, type),
    );
    info.m_init =
        initialBytes(elaboration, scope_, node, type)[0 .. facts.size];
    const Type[2] parts = argumentTypes(elaboration, type, facts.size);
    static if (is(typeof(info.m_arg1))) {
        if (!parts[0].isAny(BasicType.void_))
            data.storeReference(
                &info.m_arg1,
                typeInfoOf(elaboration, scope_, node, parts[0]),
            );
        if (!parts[1].isAny(BasicType.void_))
            data.storeReference(
                &info.m_arg2,
                typeInfoOf(elaboration, scope_, node, parts[1]),
            );
    }
    return elaboration.addressOfTypeInfo(
        isOwn ? null : symbol,
        cast(const(void)*) info,
    );
}


// The initial value of the struct or the union `type`, or null when all its
// bytes are zero, as in the data that dmd writes.
package void* initialBytes(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.images: placeInData;
    import snakebite.frontends.rules.initials: writeInitial;
    import snakebite.frontends.rules.layouts: factsOf;
    import snakebite.frontends.rules.traits: startsAsZero;

    if (startsAsZero(elaboration, scope_, node, type))
        return null;
    const facts = factsOf(elaboration, scope_, type);
    // `auto`: it writes the data of the program.
    auto data = elaboration.typeData;
    void[] bytes;
    data.storeInitial(bytes, facts, (scope ubyte[] place) {
        writeInitial(elaboration, scope_, type, place);
        placeInData(elaboration, scope_, type, place);
    });
    return bytes.ptr;
}


// Whether the expression at `node`, which is a trait, is
// `__traits(initSymbol, a)`.
package bool isInitialSymbol(Reading)(ref Reading reading, in NodeIndex node) {
    const name = reading.source.identifierAt(reading.firstChild(node));
    return name == Identifiers.WellKnown.initSymbol_;
}


// The value of `__traits(initSymbol, a)` at `node`: the bytes of the initial
// value of `a`.
package Value initialSymbol(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.compiletime: typeAt;
    import std.range: walkLength;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    // `auto`: `front` is not for a constant range.
    auto arguments =
        reading.source.childrenAfter(node, reading.firstChild(node));
    if (arguments.save.walkLength != 1)
        return reading.invalid;
    const type = typeAt(*elaboration, reading.source, arguments.front);
    if (type.isNull)
        return reading.invalid;
    const kind = elaboration.kindOf(type.get);
    if (!kind.isAggregate && kind != TypeTable.Kind.class_)
        return reading.invalid;
    const bytesType = elaboration.qualified(
        elaboration.arrayOf(Type(BasicType.void_)),
        Qualifiers.const_,
    );
    const place = reading.temporary(bytesType);
    if (kind == TypeTable.Kind.class_) {
        writeImageOfObject(reading, type.get, place);
        return Value.ofPlace(place, bytesType);
    }
    static if (Reading.hasCode) {
        import snakebite.backends.bytecode.writer: CodeWriter;
        import snakebite.native.address: Address, Target;
        import snakebite.native.value: arrayLengthOffset, arrayPointerOffset;

        const bytes =
            initialBytes(*elaboration, reading.source, node, type.get);
        reading.loadWord(
            CodeWriter.placeAfter(place, arrayLengthOffset),
            reading.factsOf(type.get).size,
        );
        reading.loadFixedAddress(
            CodeWriter.placeAfter(place, arrayPointerOffset),
            Address(Target.Kind.staticData, bytes),
        );
    }
    return Value.ofPlace(place, bytesType);
}


// The frame gets the slice of the initial image of an object of the class
// `type` at `place`. The class information has it.
private void writeImageOfObject(Reading)(
    ref Reading reading,
    in Type type,
    in size_t place,
) {
    static if (Reading.hasCode) {
        import snakebite.backends.bytecode.writer: CodeWriter;
        import snakebite.language.call.druntimehook: initialImageOffset;
        import snakebite.native.value: TypeFacts;

        const info = reading.reserveTemporary(TypeFacts.pointer);
        reading.loadFixedAddress(info, reading.elaboration.classInfoOf(type));
        reading.copyValue(
            place,
            CodeWriter
                .placeAfter(CodeWriter.placeBehind(info), initialImageOffset),
            (void[]).sizeof,
        );
    }
}


// Stops at a struct whose type information has something that these rules do
// not make.
private void checkStruct(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.layouts: aggregateIn, hasPointers;

    void stop(in string construct) {
        scope_.notImplemented(node, construct);
    }

    const aggregate = aggregateIn(elaboration, type);
    if (!aggregate.isOfFunctions || aggregate.hasContext)
        stop("the `typeid` of such a struct");
    if (aggregate.hasDestructor || aggregate.hasPostblit)
        stop("the `typeid` of a struct with a destructor or a postblit");
    static immutable IdentifierNumber[] describing = [
        Identifiers.WellKnown.opCmp_,
        Identifiers.WellKnown.toString_,
    ];
    if (hasAnyMember(elaboration, scope_, node, type, describing)
            || needsComparison(elaboration, scope_, node, type))
        stop("the `typeid` of a struct with functions for it");
    // The garbage collector gets the places of the pointers.
    if (hasPointers(elaboration, type))
        stop("the `typeid` of a struct with a pointer");
}


// Whether the type information of the struct or the union `type` has a function
// that compares or hashes values: one of the struct, or one that dmd makes
// because equal values can have different bytes. As `needOpEquals` and
// `needToHash` of dmd, but the fields of each union count here.
private bool needsComparison(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.aggregates: demandFields;

    static immutable IdentifierNumber[] comparing = [
        Identifiers.WellKnown.opEquals_,
        Identifiers.WellKnown.toHash_,
    ];
    if (hasAnyMember(elaboration, scope_, node, type, comparing))
        return true;
    foreach (index; demandFields(elaboration, type).indices) {
        const inner = innermostValues(elaboration, index);
        final switch (elaboration.kindOf(inner)) with (TypeTable.Kind) {
            case basic:
                if (inner.basic.isFloating)
                    return true;
                break;
            case dynamicArray, associativeArray, class_, interface_:
                return true;
            case struct_, union_:
                if (needsComparison(elaboration, scope_, node, inner))
                    return true;
                break;
            case pointer, delegate_, function_, functionLiteral, parameter,
                    placeholder, staticArray, enum_:
                break;
        }
    }
    return false;
}


private bool hasAnyMember(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
    in IdentifierNumber[] names,
) {
    import snakebite.frontends.rules.aggregates: memberOf;

    foreach (name; names)
        if (memberOf(elaboration, type, name, scope_, node) != Meaning.unset)
            return true;
    return false;
}


// The type of the field `index`, or of the elements when it is a static array,
// with no enum.
private Type innermostValues(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FieldIndex index,
) {
    import snakebite.frontends.rules.layouts: innermost;

    // Not `auto`, which is `const` here: the loop goes to the innermost
    // values.
    Type inner = elaboration.field(index).type;
    while (true) {
        const next = innermost(elaboration.types, elaboration.valuesOf(inner));
        if (next == inner)
            return inner;
        inner = next;
    }
}


// The types that a C function has for the two registers with an argument of the
// struct `type`, of `size` bytes: `toArgTypes_sysv_x64` of dmd for the structs
// that `checkStruct` lets pass, which have only integers. `void` means none.
private Type[2] argumentTypes(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in size_t size,
) {
    enum registerSize = size_t.sizeof;
    Type[2] types = Type(BasicType.void_);
    if (size > types.length * registerSize || hasEmptyPart(elaboration, type))
        return types;
    foreach (i, ref each; types) {
        const start = i * registerSize;
        if (start < size)
            each = integerFor(size - start);
    }
    return types;
}


private Type integerFor(in size_t size) @safe @nogc nothrow pure {
    if (size > int.sizeof)
        return Type(BasicType.long_);
    if (size > short.sizeof)
        return Type(BasicType.int_);
    return Type(size > byte.sizeof ? BasicType.short_ : BasicType.byte_);
}


// Whether the struct `type`, or a struct in it, has no field.
private bool hasEmptyPart(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.aggregates: demandFields;

    const aggregate = demandFields(elaboration, type);
    if (aggregate.isEmpty)
        return true;
    foreach (index; aggregate.indices) {
        const inner = innermostValues(elaboration, index);
        if (elaboration.kindOf(inner).isAggregate
                && hasEmptyPart(elaboration, inner))
            return true;
    }
    return false;
}
