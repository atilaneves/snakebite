module snakebite.frontends.rules.meanings;


private:


// A function here with `pragma(inline, true)` and no other reason is a short
// read: see `CONTEXT.md`.


import snakebite.frontends.rules.hashindex: HashIndex;
import snakebite.frontends.rules.modulepaths: ModulePath;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.rules.value: Addressable, EnumTarget, hasKnownAddress;
import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbers:
    ModuleIndex, Number, TemplateIndex, TextIndex;
import snakebite.frontends.syntax.reals: RealBits;
import snakebite.frontends.syntax.representation: BasicType, Qualifiers;


// The place of an instance in `Instances`.
package(snakebite.frontends) alias InstanceIndex = Number!"instance";


// The place of a function in `Elaboration`.
package(snakebite.frontends) alias FunctionIndex = Number!"function";


// The place in `Elaboration` of a variable that is not in the frame of a
// function.
package(snakebite.frontends) alias VariableIndex = Number!"variable";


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
        // A known argument whose source place can still guide deduction.
        constantWithFoldablePlace,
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
        // A runtime choice whose place can be lost when it is folded.
        runtimeWithFoldablePlace,
        // A runtime slice whose conversion uses its type, as for a variable.
        runtimeSlice,
        // Something that only has members with names: an instance of a
        // template that has no member with its own name.
        container,
        // A field of a struct or of a union, with no value that has it.
        field,
        // A variable that is not in the frame of a function.
        variable,
        // A module or a package: see `ofModule`.
        module_,
        // As `runtime`, for an expression that D converts to an enum although
        // it has another type: see `EnumTarget`. It has no address.
        runtimeOfEnum,
    }

    private enum Absence : uint {
        unset,
        invalid,
        open,
        inProgress,
        ended,
        pendingSelection,
    }

    private enum uint numIndexBits = 28;
    static assert(Kind.max <= uint.max >> numIndexBits);
    // The kind, and then the `Absence`, the number of the type, or the place
    // of the item in `Meanings`.
    private uint _bits;

    pragma(inline, true)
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
    // An eager selective import cannot prove which declaration an alias uses.
    package enum Meaning pendingSelection =
        Meaning(Kind.none, Absence.pendingSelection);

    pragma(inline, true)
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
        return kind == Kind.value || kind == Kind.constantWithFoldablePlace;
    }

    package bool isSymbol() const @safe @nogc nothrow pure {
        return kind == Kind.symbol;
    }

    package bool isSequence() const @safe @nogc nothrow pure {
        return kind == Kind.sequence;
    }

    pragma(inline, true)
    package this(in FunctionIndex function_) @safe @nogc nothrow pure {
        this(Kind.function_, function_.value);
    }

    pragma(inline, true)
    package this(in LocalIndex local) @safe @nogc nothrow pure {
        this(Kind.local, local.value);
    }

    package this(in VariableIndex variable) @safe @nogc nothrow pure {
        this(Kind.variable, variable.value);
    }

    package bool isVariable() const @safe @nogc nothrow pure {
        return kind == Kind.variable;
    }

    package VariableIndex variable() const @safe @nogc nothrow pure
    in (isVariable)
    {
        return VariableIndex(index);
    }

    // Some kinds have a flag in the lowest bit of `index`.
    private enum numFlagBits = 1;
    private enum uint flagBit = 1;

    private static uint withFlag(in uint number, in bool flag)
        @safe @nogc nothrow pure
    {
        return number << numFlagBits | flag;
    }

    // The module or the package with the name `path`. `isImported` says whether
    // an import of it is visible, and not only one of something in it.
    package static Meaning ofModule(in ModulePath path, in bool isImported)
        @safe @nogc nothrow pure
    {
        return Meaning(Kind.module_, withFlag(path.value, isImported));
    }

    package bool isModule() const @safe @nogc nothrow pure {
        return kind == Kind.module_;
    }

    package ModulePath modulePath() const @safe @nogc nothrow pure
    in (isModule)
    {
        return ModulePath(index >> numFlagBits);
    }

    package bool isImported() const @safe @nogc nothrow pure
    in (isModule)
    {
        return (index & flagBit) != 0;
    }

    pragma(inline, true)
    package static Meaning ofRuntime(in Type type, in bool hasAddress)
        @safe @nogc nothrow pure
    {
        return Meaning(Kind.runtime, withFlag(type.number, hasAddress));
    }

    package static Meaning ofRuntime(in Type type, in Addressable addressable)
        @safe @nogc nothrow pure
    {
        if (addressable == Addressable.untilFolded) {
            const number = withFlag(type.number, /*hasAddress*/ false);
            return Meaning(Kind.runtimeWithFoldablePlace, number);
        }
        return ofRuntime(type, addressable.hasKnownAddress);
    }

    package static Meaning ofRuntimeSlice(in Type type, in bool hasAddress)
        @safe @nogc nothrow pure
    {
        return Meaning(Kind.runtimeSlice, withFlag(type.number, hasAddress));
    }

    package bool isFunction() const @safe @nogc nothrow pure {
        return kind == Kind.function_;
    }

    package bool isLocal() const @safe @nogc nothrow pure {
        return kind == Kind.local;
    }

    package bool isRuntime() const @safe @nogc nothrow pure {
        return kind == Kind.runtime || kind == Kind.runtimeSlice
            || kind == Kind.runtimeWithFoldablePlace;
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

    pragma(inline, true)
    package FunctionIndex function_() const @safe @nogc nothrow pure
    in (isFunction)
    {
        return FunctionIndex(index);
    }

    pragma(inline, true)
    package LocalIndex local() const @safe @nogc nothrow pure
    in (isLocal)
    {
        return LocalIndex(index);
    }

    pragma(inline, true)
    package Type runtimeType() const @safe @nogc nothrow pure
    in (isRuntime)
    {
        return Type.ofNumber(index >> numFlagBits);
    }

    package bool hasAddress() const @safe @nogc nothrow pure
    in (isRuntime)
    {
        return addressable.hasKnownAddress;
    }

    package Addressable addressable() const @safe @nogc nothrow pure
    in (isRuntime)
    {
        if (kind == Kind.runtimeWithFoldablePlace)
            return Addressable.untilFolded;
        return (index & flagBit) != 0 ? Addressable.yes : Addressable.no;
    }

    package bool isValid() const @safe @nogc nothrow pure {
        return kind != Kind.none;
    }

    pragma(inline, true)
    package Type type() const @safe @nogc nothrow pure
    in (isType)
    {
        return Type.ofNumber(index);
    }

    pragma(inline, true)
    package static Meaning ofBool(in bool value) @safe @nogc nothrow pure {
        // `Meanings` has these two values first.
        return Meaning(Kind.value, value);
    }
}


// A value that is known at compile time.
package struct TypedValue {
    package Type type;
    // The bits of an integer or a `bool`, as `normalised` gives them. For
    // another type they are what `bitsOf` gives, or 0 for the initial value of
    // the type.
    package ulong bits;
}


// Whether the constant of a floating point type with the bits `bits` is zero.
// The last bit says it, and the other ones say which value it is, or that it is
// the initial one, a NaN.
package bool isZeroOfBits(in ulong bits) @safe @nogc nothrow pure {
    return (bits & 1) != 0;
}


// The bits of a constant of a type that is not a number: the text of a string
// constant, or 0 when it has no text and is the initial value of its type.
package ulong bitsOf(in TextIndex text) @safe @nogc nothrow pure {
    return text.isNone ? 0 : ulong(text.value) + 1;
}


// This bit is set beside those of `bitsOf` for a string constant that keeps its
// type, as one with a suffix or after a slice or a cast (`committed` of dmd): D
// converts it as any other array, and not to a pointer or to other characters
// as it does a literal.
package enum ulong keptTypeBit = 1UL << 63;


// The text whose bits `bitsOf` gives, also with `keptTypeBit`, or none.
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


// The values, symbols and sequences of a compile, each of them one time, and
// the types.
package struct Meanings {
    @safe nothrow pure:

    package(snakebite.frontends) TypeTable types;
    alias types this;
    private Table!TypedValue _values;
    private Table!Symbol _symbols;
    private Sequences!Meaning _sequences;
    // The texts of string values.
    private Sequences!char _texts;
    // For the place of each text, up to the last one with `true`: see
    // `canKeepType`.
    private bool[] _isKept;
    // Whether a constant with the text at an index can be an array literal of
    // characters: see `canBeLiteral`.
    private bool[] _isLiteral;
    private Table!RealBits _reals;

    // Such an object would not have the two values of `bool`.
    @disable this();

    // `numExpected` is an estimate of the number of types.
    package this(in size_t numExpected) {
        // A module of traits has few values, symbols and sequences.
        enum numExpectedOthers = 64;

        types = TypeTable(numExpected);
        _values = Table!TypedValue(numExpectedOthers);
        _symbols = Table!Symbol(numExpectedOthers);
        _sequences = Sequences!Meaning(numExpectedOthers);
        _texts = Sequences!char(numExpectedOthers);
        _reals = Table!RealBits(numExpectedOthers);
        foreach (value; [false, true])
            ofValue(TypedValue(Type(BasicType.bool_), value));
    }

    package Meaning ofValue(in TypedValue value) {
        return Meaning(Meaning.Kind.value, _values.intern(value));
    }

    package Meaning ofConstantWithFoldablePlace(in TypedValue value) {
        return Meaning(
            Meaning.Kind.constantWithFoldablePlace, _values.intern(value),
        );
    }

    pragma(inline, true)
    package TypedValue valueOf(in Meaning meaning) const @nogc
    in (meaning.isValue)
    {
        return _values[meaning.index];
    }

    // An expression of `type` that D converts to `target`.
    package Meaning ofRuntime(in Type type, in EnumTarget target) {
        const both = TypedValue(type, target.number);
        return Meaning(Meaning.Kind.runtimeOfEnum, _values.intern(both));
    }

    // The enum of an expression whose meaning is `meaning`, or none.
    pragma(inline, true)
    package EnumTarget enumTargetOf(in Meaning meaning) const @nogc {
        return meaning.kind == Meaning.Kind.runtimeOfEnum
            ? EnumTarget.ofNumber(cast(uint) _values[meaning.index].bits)
            : EnumTarget.init;
    }

    // The type of an expression whose value is known only when the program
    // runs.
    pragma(inline, true)
    package Type runtimeTypeOf(in Meaning meaning) const @nogc {
        return meaning.isRuntime
            ? meaning.runtimeType
            : _values[meaning.index].type;
    }

    package Meaning ofSymbol(in Symbol symbol) {
        return Meaning(Meaning.Kind.symbol, _symbols.intern(symbol));
    }

    pragma(inline, true)
    package Symbol symbolOf(in Meaning meaning) const @nogc
    in (meaning.isSymbol)
    {
        return _symbols[meaning.index];
    }

    // The bits of a constant of a floating point type with the value `value`:
    // see `isZeroOfBits`.
    package ulong bitsOf(in RealBits value) {
        // It is the initial value.
        if (value == RealBits.of(real.nan))
            return 0;
        const index = ulong(_reals.intern(value));
        const isZero = value.value == 0;
        return (index + 1) << 1 | isZero;
    }

    // The value of a constant of a floating point type with the bits `bits`.
    package real realOf(in ulong bits) const @nogc {
        return bits == 0
            ? real.nan
            : _reals[cast(uint) ((bits >> 1) - 1)].value;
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
        const both = ofText(textAt(left) ~ textAt(right));
        if (canKeepType(left) || canKeepType(right))
            addKept(both);
        if (canBeLiteral(left) || canBeLiteral(right))
            addLiteral(both);
        return both;
    }

    // A constant that keeps its type (`keptTypeBit`) and has the text at
    // `index` is the argument of a template, or it is a `~` that D folds only
    // after a conversion of it, or a run while the program compiles gave it.
    package void addKept(in TextIndex index) {
        if (_isKept.length <= index.value)
            _isKept.length = index.value + 1;
        _isKept[index.value] = true;
    }

    // Whether a constant with the text at `index` can be one for `addKept`.
    // Equal texts have one index, so it can also be another.
    package bool canKeepType(in TextIndex index) const @nogc {
        return index.value < _isKept.length && _isKept[index.value];
    }

    // An array literal has the characters of the text at `index`.
    package void addLiteral(in TextIndex index) {
        if (_isLiteral.length <= index.value)
            _isLiteral.length = index.value + 1;
        _isLiteral[index.value] = true;
    }

    // Whether a constant with the text at `index` can be an array literal of
    // characters, which is no string for dmd. Equal texts have one index, so
    // the constant can also be a string.
    package bool canBeLiteral(in TextIndex index) const @nogc {
        return index.value < _isLiteral.length && _isLiteral[index.value];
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
                hash = hashOf(item, hash);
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
