module snakebite.frontends.rules.meanings;


private:


import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbertable: mixed;
import snakebite.frontends.syntax.representation: BasicType;


// What a name or an expression stands for at compile time: a type, a value, a
// symbol, or a sequence of them. Two meanings are the same if their numbers
// are equal.
package(snakebite.frontends) struct Meaning {
    package enum Kind : ubyte {
        // There is no meaning; the index says why.
        none,
        type,
        value,
        symbol,
        sequence,
    }

    private enum uint numIndexBits = 29;
    private uint _bits;

    private this(in Kind kind, in uint index) @safe @nogc nothrow pure {
        _bits = kind << numIndexBits | index;
    }

    // The declaration of the name was not read, or it is not in this
    // instance.
    package enum Meaning unset = Meaning(Kind.none, 0);
    // The source has an error.
    package(snakebite.frontends) enum Meaning invalid = Meaning(Kind.none, 1);
    // A parameter of a template that no argument is bound to yet.
    package enum Meaning open = Meaning(Kind.none, 2);
    // The meaning is not known before something that asks for it ends.
    package enum Meaning inProgress = Meaning(Kind.none, 3);

    package this(in Type type) @safe @nogc nothrow pure {
        this(Kind.type, type.number);
    }

    package Kind kind() const @safe @nogc nothrow pure {
        return cast(Kind) (_bits >> numIndexBits);
    }

    package uint index() const @safe @nogc nothrow pure {
        return _bits & ((1 << numIndexBits) - 1);
    }

    package uint number() const @safe @nogc nothrow pure {
        return _bits;
    }

    package bool isType() const @safe @nogc nothrow pure {
        return kind == Kind.type;
    }

    package bool isValue() const @safe @nogc nothrow pure {
        return kind == Kind.value;
    }

    package bool isSymbol() const @safe @nogc nothrow pure {
        return kind == Kind.symbol;
    }

    package bool isSequence() const @safe @nogc nothrow pure {
        return kind == Kind.sequence;
    }

    package bool isValid() const @safe @nogc nothrow pure {
        return kind != Kind.none;
    }

    package Type type() const @safe @nogc nothrow pure
    in (isType)
    {
        return Type.ofNumber(index);
    }

    package static Meaning ofBool(in bool value) @safe @nogc nothrow pure {
        // `Meanings` has these two values first.
        return Meaning(Kind.value, value);
    }
}


// A value that is known at compile time.
package struct TypedValue {
    package Type type;
    // The bits of an integer or a `bool`, as `normalised` gives them. For
    // another type it is 0 and the value is the initial one of the type.
    package ulong bits;
}


// Templates that one name declares in one scope.
package struct Symbol {
    // The number of the module.
    package uint module_;
    // The index in `Representation.templates` of the first one.
    package uint template_;
    // The instance that has the scope, or `Instances.none`.
    package uint instance;
    // Whether it stands for `template_` alone.
    package bool isAlone;
}


// The values, symbols and sequences of a compile, each of them one time, and
// the types.
package struct Meanings {
    @safe nothrow pure:

    package TypeTable types;
    private Table!TypedValue _values;
    private Table!Symbol _symbols;
    private Sequences _sequences;

    // Such an object would not have the two values of `bool`.
    @disable this();

    // `numExpected` is an estimate of the number of types.
    package this(in size_t numExpected) {
        types = TypeTable(numExpected);
        foreach (value; [false, true])
            ofValue(TypedValue(Type(BasicType.bool_), value));
    }

    package Meaning ofValue(in TypedValue value) {
        return Meaning(Meaning.Kind.value, _values.intern(value));
    }

    package TypedValue valueOf(in Meaning meaning) const @nogc
    in (meaning.isValue)
    {
        return _values.items[meaning.index];
    }

    package Meaning ofSymbol(in Symbol symbol) {
        return Meaning(Meaning.Kind.symbol, _symbols.intern(symbol));
    }

    package Symbol symbolOf(in Meaning meaning) const @nogc
    in (meaning.isSymbol)
    {
        return _symbols.items[meaning.index];
    }

    // The sequence of `items`, none of which is a sequence.
    package Meaning ofSequence(in Meaning[] items) {
        return Meaning(Meaning.Kind.sequence, _sequences.intern(items));
    }

    package const(Meaning)[] itemsOf(in Meaning meaning) const @nogc
    in (meaning.isSequence)
    {
        return _sequences.itemsOf(meaning.index);
    }
}


// Items of a plain type `T`, each of them one time.
private struct Table(T) {
    @safe nothrow pure:

    @disable this(this);

    package Column!T items;
    // The index in `items` plus one, or 0 for a free slot.
    private uint[] _slots;

    private uint intern(in T item) {
        if (2 * (items.length + 1) > _slots.length)
            grow;
        const slot = slotOf(item);
        if (_slots[slot] == 0)
            _slots[slot] = items.put(item) + 1;
        return _slots[slot] - 1;
    }

    private size_t slotOf(in T item) const @nogc {
        const mask = _slots.length - 1;
        size_t slot = hashOf(item) & mask;
        while (_slots[slot] != 0 && items[_slots[slot] - 1] != item)
            slot = (slot + 1) & mask;
        return slot;
    }

    private static uint hashOf(in T item) @nogc {
        uint hash;
        foreach (field; item.tupleof) {
            static if (is(typeof(field) : const Type))
                hash = mixed(hash, field.number);
            else {
                hash = mixed(hash, cast(uint) field);
                static if (field.sizeof > uint.sizeof)
                    hash = mixed(hash, cast(uint) (field >> 32));
            }
        }
        return hash;
    }

    private void grow() {
        enum firstCapacity = 64;

        _slots = new uint[
            _slots.length == 0 ? firstCapacity : 2 * _slots.length];
        foreach (index, item; items.items)
            _slots[slotOf(item)] = cast(uint) index + 1;
    }
}


private struct Sequences {
    @safe nothrow pure:

    @disable this(this);

    private static struct Entry {
        private uint start;
        private uint length;
        private uint hash;
    }

    private Column!Entry _entries;
    private Column!Meaning _items;
    // The index in `_entries` plus one, or 0 for a free slot.
    private uint[] _slots;

    private const(Meaning)[] itemsOf(in uint index) const @nogc {
        const entry = _entries[index];
        return _items.items[entry.start .. entry.start + entry.length];
    }

    private uint intern(in Meaning[] items) {
        if (2 * (_entries.length + 1) > _slots.length)
            grow;
        uint hash = cast(uint) items.length;
        foreach (item; items)
            hash = mixed(hash, item.number);

        const mask = _slots.length - 1;
        size_t slot = hash & mask;
        while (_slots[slot] != 0) {
            const index = _slots[slot] - 1;
            if (_entries[index].hash == hash && itemsOf(index) == items)
                return index;
            slot = (slot + 1) & mask;
        }
        const start = _items.length;
        foreach (item; items)
            _items.put(item);
        const index =
            _entries.put(Entry(start, cast(uint) items.length, hash));
        _slots[slot] = index + 1;
        return index;
    }

    private void grow() {
        enum firstCapacity = 64;

        _slots = new uint[
            _slots.length == 0 ? firstCapacity : 2 * _slots.length];
        const mask = _slots.length - 1;
        foreach (index, entry; _entries.items) {
            size_t slot = entry.hash & mask;
            while (_slots[slot] != 0)
                slot = (slot + 1) & mask;
            _slots[slot] = cast(uint) index + 1;
        }
    }
}
