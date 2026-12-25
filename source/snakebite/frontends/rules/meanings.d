module snakebite.frontends.rules.meanings;


private:


import snakebite.frontends.rules.hashindex: HashIndex;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbers:
    ModuleIndex, Number, TemplateIndex;
import snakebite.frontends.syntax.representation: BasicType;


// The place of an instance in `Instances`.
package(snakebite.frontends) alias InstanceIndex = Number!"instance";


// What a name or an expression stands for at compile time: a type, a value, a
// symbol, or a sequence of them. Two meanings are the same if they are equal.
package(snakebite.frontends) struct Meaning {
    package enum Kind : ubyte {
        // There is no meaning: `Absence` says why.
        none,
        type,
        value,
        symbol,
        sequence,
    }

    private enum Absence : uint {
        unset,
        invalid,
        open,
        inProgress,
    }

    private enum uint numIndexBits = 29;
    // The kind, and then the `Absence`, the number of the type, or the place
    // of the item in `Meanings`.
    private uint _bits;

    private this(in Kind kind, in uint index) @safe @nogc nothrow pure
    in (index < 1 << numIndexBits)
    {
        _bits = kind << numIndexBits | index;
    }

    // The declaration of the name was not read, or it is not in this
    // instance.
    package enum Meaning unset = Meaning(Kind.none, Absence.unset);
    // The source has an error.
    package(snakebite.frontends) enum Meaning invalid =
        Meaning(Kind.none, Absence.invalid);
    // A parameter of a template that no argument is bound to yet.
    package enum Meaning open = Meaning(Kind.none, Absence.open);
    // The meaning is not known before something that asks for it ends.
    package enum Meaning inProgress =
        Meaning(Kind.none, Absence.inProgress);

    package this(in Type type) @safe @nogc nothrow pure {
        this(Kind.type, type.number);
    }

    package Kind kind() const @safe @nogc nothrow pure {
        return cast(Kind) (_bits >> numIndexBits);
    }

    private uint index() const @safe @nogc nothrow pure {
        return _bits & ((1 << numIndexBits) - 1);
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
    package ModuleIndex module_;
    // The first one: see `Template.nextOverload`.
    package TemplateIndex template_;
    // The instance that has the scope, or none for a module.
    package InstanceIndex instance;
    // Whether it stands for `template_` alone.
    package bool isAlone;
}


// The values, symbols and sequences of a compile, each of them one time, and
// the types.
package struct Meanings {
    @safe nothrow pure:

    package TypeTable types;
    alias types this;
    private Table!TypedValue _values;
    private Table!Symbol _symbols;
    private Sequences _sequences;

    // Such an object would not have the two values of `bool`.
    @disable this();

    // `numExpected` is an estimate of the number of types.
    package this(in size_t numExpected) {
        // A module of traits has few values, symbols and sequences.
        enum numExpectedOthers = 64;

        types = TypeTable(numExpected);
        _values = Table!TypedValue(numExpectedOthers);
        _symbols = Table!Symbol(numExpectedOthers);
        _sequences = Sequences(numExpectedOthers);
        foreach (value; [false, true])
            ofValue(TypedValue(Type(BasicType.bool_), value));
    }

    package Meaning ofValue(in TypedValue value) {
        return Meaning(Meaning.Kind.value, _values.intern(value));
    }

    package TypedValue valueOf(in Meaning meaning) const @nogc
    in (meaning.isValue)
    {
        return _values[meaning.index];
    }

    package Meaning ofSymbol(in Symbol symbol) {
        return Meaning(Meaning.Kind.symbol, _symbols.intern(symbol));
    }

    package Symbol symbolOf(in Meaning meaning) const @nogc
    in (meaning.isSymbol)
    {
        return _symbols[meaning.index];
    }

    // The sequence of `items`, none of which is a sequence.
    package Meaning ofSequence(in Meaning[] items) {
        return Meaning(Meaning.Kind.sequence, _sequences.intern(items));
    }

    // The items of the sequence `meaning`. They stay where they are only
    // until a new sequence is made.
    package const(Meaning)[] itemsOf(in Meaning meaning) const @nogc return
    in (meaning.isSequence)
    {
        return _sequences[meaning.index];
    }

    // A sequence of one item means that item where D needs one thing.
    package Meaning ofOne(in Meaning meaning) const @nogc {
        if (!meaning.isSequence)
            return meaning;
        const items = itemsOf(meaning);
        return items.length == 1 ? items[0] : Meaning.invalid;
    }
}


// Items of a plain type `T`, each of them one time.
private struct Table(T) {
    @safe nothrow pure:

    private alias Index = Number!"item";
    private Column!(T, Index) _items;
    private HashIndex!Index _index;

    @disable this(this);
    @disable this();

    private this(in size_t numExpected) {
        _items = typeof(_items)(numExpected);
        _index = HashIndex!Index(numExpected);
    }

    private T opIndex(in uint index) const @nogc {
        return _items[Index(index)];
    }

    private uint intern(in T item) {
        import snakebite.frontends.rules.hashindex: hashOf;

        const hash = hashOf(item);
        const known =
            _index.find(hash, (in Index index) => _items[index] == item);
        if (!known.isNone)
            return known.value;
        const index = _items.put(item);
        _index.add(hash, index);
        return index.value;
    }
}


// Sequences of meanings, each of them one time.
private struct Sequences {
    @safe nothrow pure:

    private static struct Extent {
        private uint start;
        private uint length;
    }

    private alias Index = Number!"sequence";
    private Column!(Extent, Index) _extents;
    private Column!Meaning _items;
    private HashIndex!Index _index;

    @disable this(this);
    @disable this();

    private this(in size_t numExpected) {
        _extents = typeof(_extents)(numExpected);
        _index = HashIndex!Index(numExpected);
    }

    private const(Meaning)[] opIndex(in uint index) const @nogc return {
        const extent = _extents[Index(index)];
        return _items.items[extent.start .. extent.start + extent.length];
    }

    private uint intern(in Meaning[] items) {
        import snakebite.frontends.rules.hashindex: hashOf;
        import snakebite.frontends.syntax.numbertable: mixed;

        uint hash;
        foreach (item; items)
            hash = mixed(hash, hashOf(item));
        const known =
            _index.find(hash, (in Index index) => this[index.value] == items);
        if (!known.isNone)
            return known.value;
        const start = _items.length;
        foreach (item; items)
            _items.put(item);
        const index =
            _extents.put(Extent(start, cast(uint) items.length));
        _index.add(hash, index);
        return index.value;
    }
}
