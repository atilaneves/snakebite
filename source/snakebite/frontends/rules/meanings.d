module snakebite.frontends.rules.meanings;


private:


import snakebite.frontends.rules.hashindex: HashIndex;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbers:
    ImportIndex, ModuleIndex, Number, TemplateIndex, TextIndex;
import snakebite.frontends.syntax.representation: BasicType, Qualifiers;


// The place of an instance in `Instances`.
package(snakebite.frontends) alias InstanceIndex = Number!"instance";


// The place of a function in `Elaboration`.
package(snakebite.frontends) alias FunctionIndex = Number!"function";


// The place of a field in `Elaboration.fields`. The fields of an aggregate
// follow each other there.
package alias FieldIndex = Number!"field";


// The place in `Elaboration` of a parameter or a variable of a function.
package alias LocalIndex = Number!"local";


// The place in `Elaboration` of the value of a default argument.
package alias DefaultIndex = Number!"default";


// What a name or an expression stands for: see `Kind`. Two meanings are the
// same if they are equal.
package(snakebite.frontends) struct Meaning {
    package enum Kind : ubyte {
        // There is no meaning: `Absence` says why.
        none,
        type,
        value,
        // Templates and functions that one name declares.
        symbol,
        sequence,
        // One function, with its arguments for the template that it is.
        function_,
        // A parameter or a variable of a function that is being read.
        local,
        // An expression whose value is known only when the program runs. All
        // that is known of it is its type and whether it has an address.
        runtime,
        // Something that only has members with names: an instance of a
        // template that has no member with its own name.
        container,
        // A field of a struct or of a union, with no value that has it.
        field,
        module_,
        // The start of the names of modules, such as `std`.
        package_,
    }

    private enum Absence : uint {
        unset,
        invalid,
        open,
        inProgress,
        ended,
    }

    private enum uint numIndexBits = 28;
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
    package enum Meaning inProgress = Meaning(Kind.none, Absence.inProgress);
    // A parameter or a variable of a function that the rules read before.
    package enum Meaning ended = Meaning(Kind.none, Absence.ended);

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

    package this(in FunctionIndex function_) @safe @nogc nothrow pure {
        this(Kind.function_, function_.value);
    }

    package this(in LocalIndex local) @safe @nogc nothrow pure {
        this(Kind.local, local.value);
    }

    package static Meaning ofRuntime(in Type type, in bool hasAddress)
        @safe @nogc nothrow pure
    {
        return Meaning(Kind.runtime, type.number << 1 | hasAddress);
    }

    package bool isFunction() const @safe @nogc nothrow pure {
        return kind == Kind.function_;
    }

    package bool isLocal() const @safe @nogc nothrow pure {
        return kind == Kind.local;
    }

    package bool isRuntime() const @safe @nogc nothrow pure {
        return kind == Kind.runtime;
    }

    package this(in InstanceIndex instance) @safe @nogc nothrow pure {
        this(Kind.container, instance.value);
    }

    package bool isContainer() const @safe @nogc nothrow pure {
        return kind == Kind.container;
    }

    package this(
        in FieldIndex field,
        in Qualifiers qualifiers = Qualifiers.none,
    ) @safe @nogc nothrow pure {
        this(Kind.field, field.value << numQualifierBits | qualifiers);
    }

    private enum numQualifierBits = 4;
    static assert(Qualifiers.max < 1 << numQualifierBits);

    package static Meaning ofModule(in ModuleIndex module_)
        @safe @nogc nothrow pure
    {
        return Meaning(Kind.module_, module_.value);
    }

    package ModuleIndex module_() const @safe @nogc nothrow pure
    in (kind == Kind.module_)
    {
        return ModuleIndex(index);
    }

    package bool isPackage() const @safe @nogc nothrow pure {
        return kind == Kind.package_;
    }

    package bool isField() const @safe @nogc nothrow pure {
        return kind == Kind.field;
    }

    package FieldIndex field() const @safe @nogc nothrow pure
    in (isField)
    {
        return FieldIndex(index >> numQualifierBits);
    }

    // The qualifiers of the struct or the union that the source names the
    // field with.
    package Qualifiers fieldQualifiers() const @safe @nogc nothrow pure
    in (isField)
    {
        return cast(Qualifiers) (index & ((1 << numQualifierBits) - 1));
    }

    // The instance that the container is.
    package InstanceIndex instance() const @safe @nogc nothrow pure
    in (isContainer)
    {
        return InstanceIndex(index);
    }

    package FunctionIndex function_() const @safe @nogc nothrow pure
    in (isFunction)
    {
        return FunctionIndex(index);
    }

    package LocalIndex local() const @safe @nogc nothrow pure
    in (isLocal)
    {
        return LocalIndex(index);
    }

    package Type runtimeType() const @safe @nogc nothrow pure
    in (isRuntime)
    {
        return Type.ofNumber(index >> 1);
    }

    package bool hasAddress() const @safe @nogc nothrow pure
    in (isRuntime)
    {
        return (index & 1) != 0;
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


// The bits of a constant of a type that is not an integer: the text of a string
// constant, or 0 when it has no text and is the initial value of its type.
package ulong bitsOf(in TextIndex text) @safe @nogc nothrow pure {
    return text.isNone ? 0 : ulong(text.value) + 1;
}


// The text whose bits `bitsOf` gives, or none.
package TextIndex textOfBits(in ulong bits) @safe @nogc nothrow pure {
    return bits == 0 ? TextIndex.init : TextIndex(cast(uint) (bits - 1));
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


// The first parts of the name of a module that a module imports.
package struct PackageName {
    // The module with the import.
    package ModuleIndex module_;
    package ImportIndex import_;
    package uint numParts;
}


// The values, symbols and sequences of a compile, each of them one time, and
// the types.
package struct Meanings {
    @safe nothrow pure:

    package(snakebite.frontends) TypeTable types;
    alias types this;
    private Table!TypedValue _values;
    private Table!Symbol _symbols;
    private Table!PackageName _packages;
    private Sequences!Meaning _sequences;
    // The texts of string values.
    private Sequences!char _texts;

    // Such an object would not have the two values of `bool`.
    @disable this();

    // `numExpected` is an estimate of the number of types.
    package this(in size_t numExpected) {
        // A module of traits has few values, symbols and sequences.
        enum numExpectedOthers = 64;

        types = TypeTable(numExpected);
        _values = Table!TypedValue(numExpectedOthers);
        _symbols = Table!Symbol(numExpectedOthers);
        // Few programs use such a name.
        _packages = Table!PackageName(/*numExpected*/ 1);
        _sequences = Sequences!Meaning(numExpectedOthers);
        _texts = Sequences!char(numExpectedOthers);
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

    package Meaning ofPackage(in PackageName name) {
        return Meaning(Meaning.Kind.package_, _packages.intern(name));
    }

    package PackageName packageOf(in Meaning meaning) const @nogc
    in (meaning.isPackage)
    {
        return _packages[meaning.index];
    }

    // The place of the text of a string constant whose characters have the
    // bytes of `text`.
    package TextIndex ofText(in char[] text) {
        return TextIndex(_texts.intern(text));
    }

    // The text at `index`. It stays where it is only until a new text is made.
    package const(char)[] textAt(in TextIndex index) const @nogc return
    in (!index.isNone)
    {
        return _texts[index.value];
    }

    // The place of the text at `left` with the one at `right` after it.
    package TextIndex joined(in TextIndex left, in TextIndex right) {
        return ofText(textAt(left) ~ textAt(right));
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


// Sequences of `T`, each of them one time.
private struct Sequences(T) {
    @safe nothrow pure:

    private static struct Extent {
        private uint _start;
        private uint _length;
    }

    private alias Index = Number!"sequence";
    private Column!(Extent, Index) _extents;
    private Column!T _items;
    private HashIndex!Index _index;

    @disable this(this);
    @disable this();

    private this(in size_t numExpected) {
        _extents = typeof(_extents)(numExpected);
        _index = HashIndex!Index(numExpected);
    }

    private const(T)[] opIndex(in uint index) const @nogc return {
        const extent = _extents[Index(index)];
        return _items.items[extent._start .. extent._start + extent._length];
    }

    private uint intern(in T[] items) {
        import snakebite.frontends.rules.hashindex: hashOf;
        import snakebite.frontends.syntax.numbertable: mixed;

        uint hash;
        foreach (item; items)
            static if (is(T == struct))
                hash = mixed(hash, hashOf(item));
            else
                hash = mixed(hash, item);
        const known =
            _index.find(hash, (in Index index) => this[index.value] == items);
        if (!known.isNone)
            return known.value;
        const start = _items.length;
        foreach (item; items)
            _items.put(item);
        const index = _extents.put(Extent(start, cast(uint) items.length));
        _index.add(hash, index);
        return index.value;
    }
}
