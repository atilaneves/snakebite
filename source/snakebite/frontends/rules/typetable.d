module snakebite.frontends.rules.typetable;


private:


// A function here with `pragma(inline, true)` and no other reason is a short
// read: see `CONTEXT.md`.


import snakebite.frontends.syntax.numbers: Number;
import snakebite.frontends.syntax.representation:
    BasicType, FunctionTypeUse, Passing, Qualifiers;


// The place of a type, without its qualifiers, in the `TypeTable`. The basic
// types are the first ones, in the order of `BasicType`.
private alias TypeIndex = Number!"type";

// The declaration of a type in `Elaboration`.
package alias DeclaredIndex = Number!"declared type";


// A type. Two types are the same type if they are equal.
package(snakebite.frontends) struct Type {
    private enum uint numQualifierBits = 4;
    private enum uint qualifierMask = (1 << numQualifierBits) - 1;

    // `Meaning` has room for a type of so many bits only.
    private enum uint numIndexBits = 18;
    private enum uint indexMask = (1 << numIndexBits) - 1;
    private enum uint basicShift = numQualifierBits + numIndexBits;
    static assert(BasicType.max <= uint.max >> basicShift);

    // From the last bits on: the qualifiers, the `TypeIndex`, and the basic
    // type of the values, which the rules for integers read with no table.
    private uint _bits;

    package this(in BasicType basic, in Qualifiers qualifiers = Qualifiers.none)
        @safe @nogc nothrow pure
    {
        this(TypeIndex(basic), basic, qualifiers);
    }

    // `basicOfValues` is as the function of that name.
    private this(
        in TypeIndex index,
        in BasicType basicOfValues,
        in Qualifiers qualifiers,
    ) @safe @nogc nothrow pure
    {
        _bits = basicOfValues << basicShift
            | index.value << numQualifierBits | qualifiers;
    }

    // The type as a number, which `ofNumber` makes a type again.
    package uint number() const @safe @nogc nothrow pure {
        return _bits;
    }

    pragma(inline, true)
    package static Type ofNumber(in uint number) @safe @nogc nothrow pure {
        Type type;
        type._bits = number;
        return type;
    }

    pragma(inline, true)
    private TypeIndex index() const @safe @nogc nothrow pure {
        return TypeIndex(_bits >> numQualifierBits & indexMask);
    }

    package Qualifiers qualifiers() const @safe @nogc nothrow pure {
        return cast(Qualifiers) (_bits & qualifierMask);
    }

    // The type without its own qualifiers. What it is made of keeps those
    // that it has.
    pragma(inline, true)
    package Type unqualified() const @safe @nogc nothrow pure {
        return withQualifiers(Qualifiers.none);
    }

    // The type with `qualifiers` in the place of its own. What it is made of
    // keeps those that it has.
    package Type withQualifiers(in Qualifiers qualifiers) const
        @safe @nogc nothrow pure
    {
        return ofNumber(_bits & ~qualifierMask | qualifiers);
    }

    // Whether this is `type` with any qualifiers.
    package(snakebite.frontends) bool isAny(in BasicType type) const
        @safe @nogc nothrow pure
    {
        return index.value == type;
    }

    // Whether the type is a basic one, with any qualifiers.
    package bool isBasic() const @safe @nogc nothrow pure {
        return index.value <= BasicType.max;
    }

    // Whether it is an integer type, a character type or `bool`.
    package bool isInteger() const @safe @nogc nothrow pure {
        import snakebite.frontends.syntax.representation: isIntegerOrVoid;

        return isBasic && basic.isIntegerOrVoid && basic != BasicType.void_;
    }

    // Whether D lets nothing change a value of the type.
    package bool isFixed() const @safe @nogc nothrow pure {
        return (qualifiers & (Qualifiers.const_ | Qualifiers.immutable_)) != 0;
    }

    package BasicType basic() const @safe @nogc nothrow pure
    in (isBasic)
    {
        return basicOfValues;
    }

    // Whether the values are integer, character, `bool` or real floating point
    // numbers. `void`, imaginary and complex types are excluded.
    package bool isNumber() const @safe @nogc nothrow pure {
        import snakebite.frontends.syntax.representation:
            isIntegerOrVoid, isRealFloating;

        const values = basicOfValues;
        return values.isRealFloating
            || (values.isIntegerOrVoid && values != BasicType.void_);
    }

    // The basic type of the values, also of those of an enum, or `null_` for a
    // type that has none.
    package BasicType basicOfValues() const @safe @nogc nothrow pure {
        return cast(BasicType) (_bits >> basicShift);
    }

    // As `basicOfValues`, as a type with the same qualifiers.
    package Type plain() const @safe @nogc nothrow pure {
        return Type(basicOfValues, qualifiers);
    }
}


// The qualifiers of a type with `outer` that is put in one with `inner`.
package Qualifiers combined(in Qualifiers outer, in Qualifiers inner)
    @safe @nogc nothrow pure
{
    const all = cast(Qualifiers) (outer | inner);
    return all & Qualifiers.immutable_ ? Qualifiers.immutable_ : all;
}


// Whether a value of a type of `kind` has fields in it.
package bool isAggregate(in TypeTable.Kind kind) @safe @nogc nothrow pure {
    return kind == TypeTable.Kind.struct_ || kind == TypeTable.Kind.union_;
}


// Whether a type of `kind` is a slice or a static array.
package bool isArray(in TypeTable.Kind kind) @safe @nogc nothrow pure {
    return kind == TypeTable.Kind.dynamicArray
        || kind == TypeTable.Kind.staticArray;
}


// Whether a type of `kind` is a class or an interface.
package bool isClassOrInterface(in TypeTable.Kind kind)
    @safe @nogc nothrow pure
{
    return kind == TypeTable.Kind.class_ || kind == TypeTable.Kind.interface_;
}


// Whether a type of `kind` has members that its declaration gives it.
package bool hasMembers(in TypeTable.Kind kind) @safe @nogc nothrow pure {
    return kind.isAggregate || kind.isClassOrInterface;
}


// Whether a type of `kind` is one that a declaration gives a name to.
package bool isDeclaredByName(in TypeTable.Kind kind)
    @safe @nogc nothrow pure
{
    return kind == TypeTable.Kind.enum_ || kind.hasMembers;
}


// Each type of a compile, one time.
package(snakebite.frontends) struct TypeTable {
    @safe nothrow pure:

    import snakebite.frontends.rules.hashindex: HashIndex;
    import snakebite.frontends.syntax.column: Column;

    package(snakebite.frontends) enum Kind : ubyte {
        basic,
        pointer,
        dynamicArray,
        staticArray,
        associativeArray,

        // A source declares each of these.
        enum_,
        struct_,
        union_,
        // A value of each of these two is a reference to an object.
        class_,
        interface_,
        // The type of a function literal. Nothing is known of it but that it
        // is a type.
        functionLiteral,

        function_,
        // A context and a function that gets it: the next type is the one of
        // the function, which says what the qualifiers of the context are.
        delegate_,
        // A parameter of a function type. The type of a function has the first
        // one, and each one has the next one.
        parameter,

        // It stands for the types that a parameter of a template can be.
        placeholder,
    }

    private static struct Entry {
        private Kind _kind;
        // The type of the elements, of what a pointer points to, of the values
        // of an enum, of what a function returns, or of a parameter.
        private Type _next;
        // Of an associative array. For a function it is the first parameter,
        // and for a parameter the next one, or `void`.
        private Type _key;
        // Of a type that a source declares.
        private DeclaredIndex _declaration;
        // Of a static array. For a placeholder it is the number of it, for a
        // function a `FunctionTypeUse`, and for a parameter a `Passing`.
        // For a delegate it is the qualifier that can hide the qualifier of
        // its function in the mangling, or zero.
        private ulong _length;
    }

    // One parameter of a function type.
    package static struct ParameterType {
        package Type type;
        package Passing passing;
    }

    @disable this(this);

    // Those that `noteTwice` got. There is almost never one.
    private Type[] _notedTwice;
    private Column!(Entry, TypeIndex) _entries;
    // It does not have the basic types.
    private HashIndex!TypeIndex _index;

    // A table made with no argument would have no basic types.
    @disable this();

    // `numExpected` is an estimate of the number of types.
    package this(in size_t numExpected) {
        import std.traits: EnumMembers;

        _entries = typeof(_entries)(numExpected);
        _index = HashIndex!TypeIndex(numExpected);
        foreach (_; EnumMembers!BasicType)
            _entries.put(Entry(Kind.basic));
    }

    // Keeps that dmd can have more than one type that is `type`.
    package void noteTwice(in Type type) {
        if (!isNotedTwice(type))
            _notedTwice ~= type;
    }

    package bool isNotedTwice(in Type type) const @nogc {
        foreach (each; _notedTwice)
            if (each == type)
                return true;
        return false;
    }

    // The rules ask it more than any other thing, so there is no call for it.
    pragma(inline, true)
    package(snakebite.frontends) Kind kindOf(in Type type) const @nogc {
        return type.isBasic ? Kind.basic : _entries[type.index]._kind;
    }

    // The type inside `type`. A qualifier of a container also qualifies
    // its elements. A qualifier of a delegate or its context does not change
    // the function signature or its return type.
    pragma(inline, true)
    package Type nextOf(in Type type) {
        const entry = _entries[type.index];
        const keepsQualifiers = entry._kind == Kind.enum_
            || entry._kind == Kind.delegate_ || entry._kind == Kind.function_;
        return keepsQualifiers
            ? entry._next
            : qualified(entry._next, type.qualifiers);
    }

    // `type`, or the type of its values when it is an enum. The values of an
    // enum can be of another enum, and this goes on to a type that is none.
    pragma(inline, true)
    package Type valuesOf(in Type type) {
        return kindOf(type) == Kind.enum_ ? valuesOfEnum(type) : type;
    }

    private Type valuesOfEnum(in Type type) {
        // `auto`: the loop changes it.
        auto values = nextOf(type);
        while (kindOf(values) == Kind.enum_)
            values = nextOf(values);
        return qualified(values, type.qualifiers);
    }

    pragma(inline, true)
    package ulong lengthOf(in Type type) const @nogc
    in (kindOf(type) == Kind.staticArray)
    {
        return _entries[type.index]._length;
    }

    package Type keyOf(in Type type) const @nogc
    in (kindOf(type) == Kind.associativeArray)
    {
        return _entries[type.index]._key;
    }

    pragma(inline, true)
    package DeclaredIndex declarationOf(in Type type) const @nogc
    in (isDeclared(kindOf(type)))
    {
        return _entries[type.index]._declaration;
    }

    // `type` with `qualifiers` and those that it has. Most types have them
    // already, so there is no call for that.
    pragma(inline, true)
    package Type qualified(in Type type, in Qualifiers qualifiers) {
        const all = combined(qualifiers, type.qualifiers);
        return all == type.qualifiers ? type : requalified(type, all);
    }

    // `type` with the qualifiers `all`, which are not those that it has.
    private Type requalified(in Type type, in Qualifiers all) {
        // `auto`: what is in it gets the qualifiers.
        auto entry = _entries[type.index];
        final switch (entry._kind) with (Kind) {
            case basic, enum_, struct_, union_, class_, interface_,
                    functionLiteral, placeholder:
                return type.withQualifiers(all);
            // A pointer to a function or a delegate can be `const`, and its
            // function not.
            case function_, parameter:
                return type;
            case delegate_:
                return qualifiedDelegate(entry._next, all);
            case pointer, dynamicArray, associativeArray:
                entry._next = qualified(entry._next, all);
                return typeOf(entry, all);
            case staticArray:
                return staticArrayOf(
                    qualified(nextOf(type), all),
                    entry._length,
                );
        }
    }

    package Type pointerTo(in Type next) {
        const entry = Entry(_kind: Kind.pointer, _next: next);
        return typeOf(entry, Qualifiers.none);
    }

    // The qualifiers of the delegate and of its function can have one
    // mangling, with the function's qualifiers absent. D keeps the first
    // signature with that mangling.
    private Type qualifiedDelegate(in Type function_, in Qualifiers outer) {
        const context = function_.qualifiers;
        const sharesMangle = outer != Qualifiers.none
            && (context == Qualifiers.none || context == outer);
        if (!sharesMangle)
            return typeOf(Entry(_kind: Kind.delegate_, _next: function_), outer);
        const entry = Entry(
            _kind: Kind.delegate_,
            _next: function_,
            _length: outer,
        );
        return Type(intern!delegateKey(entry), BasicType.null_, outer);
    }

    // Whether this type includes a delegate whose signature D takes from the
    // first type with the same mangling.
    package bool dependsOnDelegateOrder(in Type type) {
        final switch (kindOf(type)) with (Kind) {
            case delegate_:
                return _entries[type.index]._length != 0;
            case pointer, dynamicArray, staticArray, associativeArray:
                return dependsOnDelegateOrder(nextOf(type));
            case basic, enum_, struct_, union_, class_, interface_,
                    functionLiteral, function_, parameter, placeholder:
                return false;
        }
    }

    private static Entry delegateKey(Entry entry) @safe @nogc nothrow pure {
        if (entry._kind == Kind.delegate_ && entry._length != 0)
            entry._next = entry._next.unqualified;
        return entry;
    }

    package Type delegateOf(in Type function_)
    in (kindOf(function_) == Kind.function_)
    {
        return qualifiedDelegate(function_, Qualifiers.none);
    }

    package Type arrayOf(in Type next) {
        const entry = Entry(_kind: Kind.dynamicArray, _next: next);
        return typeOf(entry, Qualifiers.none);
    }

    // The qualifiers of the elements are those of the array.
    package Type staticArrayOf(in Type next, in ulong length) {
        const entry = Entry(
            _kind: Kind.staticArray,
            _next: next.unqualified,
            _length: length,
        );
        return typeOf(entry, next.qualifiers);
    }

    package Type associativeArrayOf(in Type value, in Type key) {
        const entry = Entry(
            _kind: Kind.associativeArray,
            _next: value,
            _key: storedKeyOf(key),
        );
        return typeOf(entry, Qualifiers.none);
    }

    // The type of the keys that an associative array has when the source says
    // `key`: what is in a key does not change.
    private Type storedKeyOf(in Type key) {
        final switch (kindOf(key)) with (Kind) {
            case basic, struct_, union_, class_, interface_, functionLiteral,
                    function_, parameter, placeholder:
                return key;
            case enum_: {
                // dmd looks through the enum for elements that can change.
                // The enum itself only loses its qualifiers.
                const base = valuesOf(key.unqualified);
                return hasMutableNext(base) ? key.unqualified : key;
            }
            case delegate_: {
                if (!hasMutableNext(key))
                    return key;
                // D applies constOf before mutableOf, so an existing shared
                // or immutable qualifier of the wrapper does not stay.
                const constant = qualifiedDelegate(nextOf(key), Qualifiers.const_);
                return delegateOf(nextOf(constant));
            }
            case pointer, dynamicArray, staticArray, associativeArray: {
                if (!hasMutableNext(key))
                    return key;
                const constant = qualified(key, Qualifiers.const_);
                // The qualifiers of a static array are those of its elements,
                // and dmd takes away the `const` only.
                const kept = kindOf(key) == staticArray
                    ? constant.qualifiers & Qualifiers.shared_
                    : Qualifiers.none;
                return constant.withQualifiers(cast(Qualifiers) kept);
            }
        }
    }

    // Whether `type`, which is no enum, has elements, or points to something,
    // that is not `immutable`.
    private bool hasMutableNext(in Type type) {
        final switch (kindOf(type)) with (Kind) {
            case basic, enum_, struct_, union_, class_, interface_,
                    functionLiteral, function_, parameter, placeholder:
                return false;
            case delegate_:
                return !(nextOf(type).qualifiers & Qualifiers.immutable_);
            case pointer, dynamicArray, staticArray, associativeArray:
                return !(nextOf(type).qualifiers & Qualifiers.immutable_);
        }
    }

    // The type that `declaration` declares. `base` is the type of the values
    // of an enum.
    package Type declared(
        in Kind kind,
        in DeclaredIndex declaration,
        in Type base = Type.init,
    )
    in (isDeclared(kind))
    {
        const entry = Entry(
            _kind: kind,
            _next: base,
            _declaration: declaration,
        );
        // `base` says nothing of a type that is no enum.
        const basic = kind == Kind.enum_ ? base.basicOfValues : BasicType.null_;
        return Type(intern(entry), basic, Qualifiers.none);
    }

    private static bool isDeclared(in Kind kind) @nogc {
        return kind >= Kind.enum_ && kind <= Kind.functionLiteral;
    }

    package Type functionOf(
        in Type result,
        in ParameterType[] parameters,
        FunctionTypeUse use,
    ) {
        const qualifiers = use.qualifiers;
        use.qualifiers = Qualifiers.none;
        // `auto`: it gets the parameters, the last one first.
        auto first = Type.init;
        foreach_reverse (ref parameter; parameters) {
            const entry = Entry(
                _kind: Kind.parameter,
                _next: parameter.type,
                _key: first,
                _length: parameter.passing.packed,
            );
            first = typeOf(entry, Qualifiers.none);
        }
        const entry = Entry(
            _kind: Kind.function_,
            _next: result,
            _key: first,
            _length: use.packed,
        );
        return typeOf(entry, qualifiers);
    }

    package FunctionTypeUse useOf(in Type function_) const @nogc
    in (kindOf(function_) == Kind.function_)
    {
        // `auto`: it also gets the qualifiers of the context.
        auto use = FunctionTypeUse
            .unpacked(cast(uint) _entries[function_.index]._length);
        use.qualifiers = function_.qualifiers;
        return use;
    }

    // The parameters of a function type, as a range.
    package auto parameterTypes(in Type function_) const return @nogc
    in (kindOf(function_) == Kind.function_)
    {
        static struct Parameters {
            private const(TypeTable)* _types;
            private Type _parameter;

            public bool empty() const @safe @nogc nothrow pure {
                return _parameter == Type.init;
            }

            public ParameterType front() const @safe @nogc nothrow pure {
                const entry = _types._entries[_parameter.index];
                return ParameterType(
                    entry._next,
                    Passing.unpacked(cast(uint) entry._length),
                );
            }

            public void popFront() @safe @nogc nothrow pure {
                _parameter = _types._entries[_parameter.index]._key;
            }
        }

        return Parameters(&this, _entries[function_.index]._key);
    }

    // Whether `type` is a pointer to a function.
    package bool isFunctionPointer(in Type type) {
        return kindOf(type) == Kind.pointer
            && kindOf(nextOf(type)) == Kind.function_;
    }

    // Two placeholders are the same type when their numbers are equal.
    package Type placeholder(in uint number) {
        const entry = Entry(_kind: Kind.placeholder, _length: number);
        return typeOf(entry, Qualifiers.none);
    }

    // Whether `inout` is in the type, or in what it is made of with `[]` or
    // `*`.
    pragma(inline, true)
    package bool hasInout(in Type type) {
        return (type.qualifiers & Qualifiers.inout_) != 0
            || hasInnerInout(type);
    }

    // Whether `inout` is in what `type` is made of with `[]` or `*`.
    private bool hasInnerInout(in Type type) {
        final switch (kindOf(type)) with (Kind) {
            case basic, enum_, struct_, union_, class_, interface_,
                    functionLiteral, function_, delegate_, parameter,
                    placeholder:
                return false;
            case pointer, dynamicArray, staticArray, associativeArray:
                return hasInout(nextOf(type));
        }
    }

    // `type` with `actual` in the place of each `inout` in it.
    pragma(inline, true)
    package Type withoutInout(in Type type, in Qualifiers actual) {
        return hasInout(type) ? withReplacedInout(type, actual) : type;
    }

    // As above, for a type that has an `inout`.
    private Type withReplacedInout(in Type type, in Qualifiers actual) {
        const own = type.qualifiers & Qualifiers.inout_
            ? combined(
                cast(Qualifiers) (type.qualifiers & ~Qualifiers.inout_),
                actual,
            )
            : type.qualifiers;
        final switch (kindOf(type)) with (Kind) {
            case basic, enum_, struct_, union_, class_, interface_,
                    functionLiteral, function_, parameter, placeholder:
                return type.withQualifiers(own);
            case delegate_:
                return qualifiedDelegate(nextOf(type), own);
            case pointer:
                return qualified(
                    pointerTo(withoutInout(nextOf(type), actual)),
                    own,
                );
            case dynamicArray:
                return qualified(
                    arrayOf(withoutInout(nextOf(type), actual)),
                    own,
                );
            case staticArray:
                return staticArrayOf(
                    withoutInout(nextOf(type), actual),
                    lengthOf(type),
                );
            case associativeArray:
                return qualified(
                    associativeArrayOf(
                        withoutInout(nextOf(type), actual),
                        withoutInout(keyOf(type), actual),
                    ),
                    own,
                );
        }
    }

    // `type` without the qualifiers `removed`, also in what it is made of with
    // `[]` or `*`.
    package Type without(in Type type, in Qualifiers removed) {
        if (removed == Qualifiers.none)
            return type;
        const own = cast(Qualifiers) (type.qualifiers & ~removed);
        final switch (kindOf(type)) with (Kind) {
            case basic, enum_, struct_, union_, class_, interface_,
                    functionLiteral, function_, parameter, placeholder:
                return type.withQualifiers(own);
            case delegate_:
                return qualifiedDelegate(nextOf(type), own);
            case pointer:
                const next = without(nextOf(type), removed);
                return qualified(pointerTo(next), own);
            case dynamicArray:
                return qualified(arrayOf(without(nextOf(type), removed)), own);
            case staticArray:
                const next = without(nextOf(type), removed);
                return staticArrayOf(next, lengthOf(type));
            case associativeArray:
                const value = without(nextOf(type), removed);
                return qualified(associativeArrayOf(value, keyOf(type)), own);
        }
    }

    // The type that is `entry`, which is no enum.
    private Type typeOf(in Entry entry, in Qualifiers qualifiers) {
        return Type(intern(entry), BasicType.null_, qualifiers);
    }

    // The place of `entry`, which the table gets when it is new.
    private TypeIndex intern(alias keyOf = sameEntry)(in Entry entry) {
        import snakebite.failure.report: internalFailure;
        import snakebite.frontends.rules.hashindex: hashOf;

        const key = keyOf(entry);
        const hash = hashOf(key);
        const known = _index.find(
            hash,
            (in TypeIndex index) => keyOf(_entries[index]) == key,
        );
        if (!known.isNone)
            return known;
        const index = _entries.put(entry);
        if (index.value > Type.indexMask)
            internalFailure("the program has too many types");
        _index.add(hash, index);
        return index;
    }

    private static Entry sameEntry(in Entry entry) @safe @nogc nothrow pure {
        return entry;
    }
}
