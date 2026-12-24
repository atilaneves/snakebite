module snakebite.frontends.rules.typetable;


private:


import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.representation: BasicType, Qualifiers;


// A type. Two types are the same type if their numbers are equal: the number
// is the index of the type without its qualifiers in the `TypeTable`, and
// then the qualifiers.
package struct Type {
    private enum uint numQualifierBits = 4;
    private enum uint qualifierMask = (1 << numQualifierBits) - 1;

    package uint number;

    package this(in BasicType basic, in Qualifiers qualifiers = Qualifiers.none)
        @safe @nogc nothrow pure
    {
        this(cast(uint) basic, qualifiers);
    }

    private this(in uint index, in Qualifiers qualifiers)
        @safe @nogc nothrow pure
    {
        number = index << numQualifierBits | qualifiers;
    }

    package static Type ofNumber(in uint number) @safe @nogc nothrow pure {
        Type type;
        type.number = number;
        return type;
    }

    private uint index() const @safe @nogc nothrow pure {
        return number >> numQualifierBits;
    }

    package Qualifiers qualifiers() const @safe @nogc nothrow pure {
        return cast(Qualifiers) (number & qualifierMask);
    }

    // The type without its own qualifiers. What it is made of keeps those
    // that it has.
    package Type unqualified() const @safe @nogc nothrow pure {
        return Type(index, Qualifiers.none);
    }

    // Whether the type is a basic one, with any qualifiers.
    package bool isBasic() const @safe @nogc nothrow pure {
        return index <= BasicType.max;
    }

    package BasicType basic() const @safe @nogc nothrow pure
    in (isBasic)
    {
        return cast(BasicType) index;
    }
}


// The qualifiers of a type with `outer` that is put in one with `inner`.
package Qualifiers combined(in Qualifiers outer, in Qualifiers inner)
    @safe @nogc nothrow pure
{
    const all = outer | inner;
    return cast(Qualifiers) (all & Qualifiers.immutable_
        ? Qualifiers.immutable_ : all);
}


// Each type of a compile, one time.
package struct TypeTable {
    @safe nothrow pure:

    package enum Kind : ubyte {
        basic,
        pointer,
        dynamicArray,
        staticArray,
        associativeArray,
        enum_,
        struct_,
        union_,
        // The type of a function literal. Nothing is known of it but that it
        // is a type.
        functionLiteral,
    }

    private static struct Entry {
        private Kind kind;
        // The type of the elements, of what a pointer points to, or of the
        // values of an enum.
        private Type next;
        // The length of a static array, the number of the type of the keys,
        // or the number of the symbol that declares the type.
        private ulong detail;
        private uint hash;
    }

    @disable this(this);

    private Column!Entry _entries;
    // The index in `_entries` plus one, or 0 for a free slot. The basic types
    // are in none.
    private uint[] _slots;

    // A table made with no argument would have no basic types.
    @disable this();

    // `numExpected` is an estimate of the number of types.
    package this(in size_t numExpected) {
        import std.math.algebraic: nextPow2;

        _entries = Column!Entry(numExpected);
        _slots = new uint[nextPow2(2 * numExpected)];
        foreach (_; 0 .. BasicType.max + 1)
            _entries.put(Entry(Kind.basic));
    }

    package Kind kindOf(in Type type) const @nogc {
        return type.isBasic ? Kind.basic : _entries[type.index].kind;
    }

    // The type of the elements, or of what a pointer points to: a qualifier
    // of a type is one of each type in it.
    package Type nextOf(in Type type) {
        const entry = _entries[type.index];
        return entry.kind == Kind.enum_
            ? entry.next : qualified(entry.next, type.qualifiers);
    }

    package ulong lengthOf(in Type type) const @nogc
    in (kindOf(type) == Kind.staticArray)
    {
        return _entries[type.index].detail;
    }

    package Type keyOf(in Type type) const @nogc
    in (kindOf(type) == Kind.associativeArray)
    {
        return Type.ofNumber(cast(uint) _entries[type.index].detail);
    }

    // The number of the symbol that declares the type.
    package uint symbolOf(in Type type) const @nogc
    in (kindOf(type) >= Kind.enum_)
    {
        return cast(uint) _entries[type.index].detail;
    }

    package Type qualified(in Type type, in Qualifiers qualifiers) {
        const all = combined(qualifiers, type.qualifiers);
        if (all == type.qualifiers)
            return type;
        const entry = _entries[type.index];
        final switch (entry.kind) with (Kind) {
            case basic, enum_, struct_, union_, functionLiteral:
                return Type(type.index, all);
            case pointer, dynamicArray, associativeArray: {
                const next = qualified(entry.next, all);
                return Type(
                    intern(entry.kind, next, entry.detail), all);
            }
            case staticArray:
                return staticArrayOf(
                    qualified(nextOf(type), all), entry.detail);
        }
    }

    package Type pointerTo(in Type next) {
        return Type(intern(Kind.pointer, next, 0), Qualifiers.none);
    }

    package Type arrayOf(in Type next) {
        return Type(intern(Kind.dynamicArray, next, 0), Qualifiers.none);
    }

    // The qualifiers of the elements are those of the array.
    package Type staticArrayOf(in Type next, in ulong length) {
        return Type(
            intern(Kind.staticArray, next.unqualified, length),
            next.qualifiers,
        );
    }

    package Type associativeArrayOf(in Type value, in Type key) {
        return Type(intern(Kind.associativeArray, value, key.number),
            Qualifiers.none);
    }

    // The type that the symbol with the number `symbol` declares. `base` is
    // the type of the values of an enum.
    package Type declared(
        in Kind kind, in uint symbol, in Type base = Type.init,
    )
    in (kind >= Kind.enum_)
    {
        return Type(intern(kind, base, symbol), Qualifiers.none);
    }

    private uint intern(in Kind kind, in Type next, in ulong detail) {
        const hash = hashOf(kind, next, detail);
        const mask = _slots.length - 1;
        size_t slot = hash & mask;
        while (_slots[slot] != 0) {
            const index = _slots[slot] - 1;
            const entry = _entries[index];
            if (entry.hash == hash && entry.kind == kind && entry.next == next
                    && entry.detail == detail)
                return index;
            slot = (slot + 1) & mask;
        }
        const index = _entries.put(Entry(kind, next, detail, hash));
        _slots[slot] = index + 1;
        if (2 * _entries.length > _slots.length)
            grow;
        return index;
    }

    private static uint hashOf(in Kind kind, in Type next, in ulong detail)
        @nogc
    {
        import snakebite.frontends.syntax.numbertable: mixed;

        return mixed(mixed(mixed(kind, next.number), cast(uint) detail),
            cast(uint) (detail >> 32));
    }

    private void grow() {
        _slots = new uint[2 * _slots.length];
        const mask = _slots.length - 1;
        foreach (index, entry; _entries.items) {
            if (entry.kind == Kind.basic)
                continue;
            size_t slot = entry.hash & mask;
            while (_slots[slot] != 0)
                slot = (slot + 1) & mask;
            _slots[slot] = cast(uint) index + 1;
        }
    }
}
