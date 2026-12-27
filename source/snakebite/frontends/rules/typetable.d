module snakebite.frontends.rules.typetable;


private:


import snakebite.frontends.syntax.numbers: Number;
import snakebite.frontends.syntax.representation: BasicType, Qualifiers;


// The place of a type, without its qualifiers, in the `TypeTable`. The basic
// types are the first ones, in the order of `BasicType`.
private alias TypeIndex = Number!"type";

// The declaration of a type in `Elaboration`.
package alias DeclaredIndex = Number!"declared type";


// A type. Two types are the same type if they are equal.
package(snakebite.frontends) struct Type {
    private enum uint numQualifierBits = 4;
    private enum uint qualifierMask = (1 << numQualifierBits) - 1;

    // The `TypeIndex`, and then the qualifiers.
    private uint _bits;

    package this(in BasicType basic, in Qualifiers qualifiers = Qualifiers.none)
        @safe @nogc nothrow pure
    {
        this(TypeIndex(basic), qualifiers);
    }

    private this(in TypeIndex index, in Qualifiers qualifiers)
        @safe @nogc nothrow pure
    {
        _bits = index.value << numQualifierBits | qualifiers;
    }

    // The type as a number, which `ofNumber` makes a type again.
    package uint number() const @safe @nogc nothrow pure {
        return _bits;
    }

    package static Type ofNumber(in uint number) @safe @nogc nothrow pure {
        Type type;
        type._bits = number;
        return type;
    }

    pragma(inline, true)
    private TypeIndex index() const @safe @nogc nothrow pure {
        return TypeIndex(_bits >> numQualifierBits);
    }

    package Qualifiers qualifiers() const @safe @nogc nothrow pure {
        return cast(Qualifiers) (_bits & qualifierMask);
    }

    // The type without its own qualifiers. What it is made of keeps those
    // that it has.
    package Type unqualified() const @safe @nogc nothrow pure {
        return Type(index, Qualifiers.none);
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
    package bool isNumber() const @safe @nogc nothrow pure {
        import snakebite.frontends.syntax.representation: isOfFunctions;

        return isBasic && basic.isOfFunctions && basic != BasicType.void_;
    }

    // Whether D lets nothing change a value of the type.
    package bool isFixed() const @safe @nogc nothrow pure {
        return (qualifiers & (Qualifiers.const_ | Qualifiers.immutable_)) != 0;
    }

    package BasicType basic() const @safe @nogc nothrow pure
    in (isBasic)
    {
        return cast(BasicType) index.value;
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

        // It stands for the types that a parameter of a template can be.
        placeholder,
    }

    private static struct Entry {
        private Kind _kind;
        // The type of the elements, of what a pointer points to, or of the
        // values of an enum.
        private Type _next;
        // Of an associative array.
        private Type _key;
        // Of a type that a source declares.
        private DeclaredIndex _declaration;
        // Of a static array. For a placeholder it is the number of it.
        private ulong _length;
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

    // The type of the elements, or of what a pointer points to: a qualifier
    // of a type is one of each type in it. For an enum, the type of its
    // values.
    package Type nextOf(in Type type) {
        const entry = _entries[type.index];
        return entry._kind == Kind.enum_
            ? entry._next
            : qualified(entry._next, type.qualifiers);
    }

    // `type`, or the type of its values when it is an enum. The values of an
    // enum can be of another enum, and this goes on to a type that is none.
    package Type valuesOf(in Type type) {
        // Not `auto`, which is `const` here: the loop changes it.
        Type values = type;
        while (kindOf(values) == Kind.enum_)
            values = nextOf(values);
        return qualified(values, type.qualifiers);
    }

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

    package DeclaredIndex declarationOf(in Type type) const @nogc
    in (isDeclared(kindOf(type)))
    {
        return _entries[type.index]._declaration;
    }

    // `type` with `qualifiers` and those that it has.
    package Type qualified(in Type type, in Qualifiers qualifiers) {
        const all = combined(qualifiers, type.qualifiers);
        if (all == type.qualifiers)
            return type;
        // `auto`: what is in it gets the qualifiers.
        auto entry = _entries[type.index];
        final switch (entry._kind) with (Kind) {
            case basic, enum_, struct_, union_, class_, interface_,
                    functionLiteral, placeholder:
                return Type(type.index, all);
            case pointer, dynamicArray, associativeArray:
                entry._next = qualified(entry._next, all);
                return Type(intern(entry), all);
            case staticArray:
                return staticArrayOf(
                    qualified(nextOf(type), all),
                    entry._length,
                );
        }
    }

    package Type pointerTo(in Type next) {
        const entry = Entry(_kind: Kind.pointer, _next: next);
        return Type(intern(entry), Qualifiers.none);
    }

    package Type arrayOf(in Type next) {
        const entry = Entry(_kind: Kind.dynamicArray, _next: next);
        return Type(intern(entry), Qualifiers.none);
    }

    // The qualifiers of the elements are those of the array.
    package Type staticArrayOf(in Type next, in ulong length) {
        const entry = Entry(
            _kind: Kind.staticArray,
            _next: next.unqualified,
            _length: length,
        );
        return Type(intern(entry), next.qualifiers);
    }

    package Type associativeArrayOf(in Type value, in Type key) {
        const entry = Entry(
            _kind: Kind.associativeArray,
            _next: value,
            _key: storedKeyOf(key),
        );
        return Type(intern(entry), Qualifiers.none);
    }

    // The type of the keys that an associative array has when the source says
    // `key`: what is in a key does not change.
    private Type storedKeyOf(in Type key) {
        final switch (kindOf(key)) with (Kind) {
            case basic, struct_, union_, class_, interface_, functionLiteral,
                    placeholder:
                return key;
            case enum_: {
                // dmd looks through the enum for elements that can change.
                // The enum itself only loses its qualifiers.
                const base = valuesOf(key.unqualified);
                return hasMutableNext(base) ? key.unqualified : key;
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
                return Type(constant.index, cast(Qualifiers) kept);
            }
        }
    }

    // Whether `type`, which is no enum, has elements, or points to something,
    // that is not `immutable`.
    private bool hasMutableNext(in Type type) {
        final switch (kindOf(type)) with (Kind) {
            case basic, enum_, struct_, union_, class_, interface_,
                    functionLiteral, placeholder:
                return false;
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
        return Type(intern(entry), Qualifiers.none);
    }

    private static bool isDeclared(in Kind kind) @nogc {
        return kind >= Kind.enum_ && kind <= Kind.functionLiteral;
    }

    // Two placeholders are the same type when their numbers are equal.
    package Type placeholder(in uint number) {
        const entry = Entry(_kind: Kind.placeholder, _length: number);
        return Type(intern(entry), Qualifiers.none);
    }

    // Whether `inout` is in the type, or in what it is made of with `[]` or
    // `*`.
    package bool hasInout(in Type type) {
        if (type.qualifiers & Qualifiers.inout_)
            return true;
        final switch (kindOf(type)) with (Kind) {
            case basic, enum_, struct_, union_, class_, interface_,
                    functionLiteral, placeholder:
                return false;
            case pointer, dynamicArray, staticArray, associativeArray:
                return hasInout(nextOf(type));
        }
    }

    // `type` with `actual` in the place of each `inout` in it.
    package Type withoutInout(in Type type, in Qualifiers actual) {
        if (!hasInout(type))
            return type;
        const own = type.qualifiers & Qualifiers.inout_
            ? combined(
                cast(Qualifiers) (type.qualifiers & ~Qualifiers.inout_),
                actual,
            )
            : type.qualifiers;
        final switch (kindOf(type)) with (Kind) {
            case basic, enum_, struct_, union_, class_, interface_,
                    functionLiteral, placeholder:
                return Type(type.index, own);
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
                    functionLiteral, placeholder:
                return Type(type.index, own);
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

    // The place of `entry`, which the table gets when it is new.
    private TypeIndex intern(in Entry entry) {
        import snakebite.frontends.rules.hashindex: hashOf;

        const hash = hashOf(entry);
        const known = _index.find(
            hash,
            (in TypeIndex index) => _entries[index] == entry,
        );
        if (!known.isNone)
            return known;
        const index = _entries.put(entry);
        _index.add(hash, index);
        return index;
    }
}
