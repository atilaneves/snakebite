module snakebite.frontends.syntax.identifiers;


private:


import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbers: IdentifierNumber;
import snakebite.frontends.syntax.token: keywords;
import snakebite.memory.arrays: initialItems;


private alias ObjectMember =
    imported!"snakebite.language.call.druntimehook".ObjectMember;


// The identifiers of one compile. Each spelling has one number, so code after
// the lexer compares numbers and no text. The keywords have the first ones.
package(snakebite) struct Identifiers {
    // Spellings that the rules of D name and that are not keywords: the entry
    // point, the properties of each type, the traits, the attributes, the
    // module that each module imports, and what the compiler takes from it.
    private enum string[] wellKnown = [
        "main",
        "alignof", "classinfo", "dig", "dup", "epsilon", "idup", "infinity",
        "init", "keys", "length", "mangleof", "mant_dig", "max",
        "max_10_exp", "max_exp", "min", "min_10_exp", "min_exp",
        "im", "min_normal", "nan", "offsetof", "ptr", "re", "sizeof",
        "stringof", "tupleof", "values",
        "allMembers", "classInstanceSize", "compiles", "derivedMembers",
        "getAliasThis",
        "getAttributes", "getLinkage", "getMember", "hasCopyConstructor",
        "hasMember",
        "hasPostblit", "identifier", "initSymbol", "isAbstractClass",
        "isAbstractFunction", "isArithmetic", "isAssociativeArray",
        "isCOMClass", "isCopyable", "isDisabled", "isFinalClass",
        "isFinalFunction",
        "isFloating", "isFuture", "isIntegral", "isLazy", "isNested", "isOut",
        "isOverrideFunction", "isPOD", "isRef", "isSame", "isScalar",
        "isStaticArray", "isStaticFunction", "isTemplate", "isUnsigned",
        "isVirtualFunction", "isVirtualMethod", "isZeroInit",
        "needsDestruction", "parent",
        "nogc", "property", "safe", "system", "trusted",
        "object", "Throwable", "Error",
        "__ctfe",
        "disable", "live", "__future",
        // The languages that a function can have, and what a `pragma` says of
        // one.
        "C", "D", "System", "Windows", "Objective",
        "mangle", "inline", "printf", "scanf", "crt_constructor",
        "crt_destructor", "LDC_intrinsic",
        // The names that dmd gives to `this(...)`, `~this()` and `this(this)`.
        "__ctor", "__dtor", "__postblit",
        // Other members that dmd gives an object.
        "__vptr", "__monitor", "__xdtor",
        // The functions of a struct that an operator calls.
        "opApply", "opApplyReverse", "opAssign", "opBinary", "opBinaryRight",
        "opCall", "opCast", "opCmp", "opDispatch", "opDollar", "opEquals",
        "opIndex", "opIndexAssign", "opIndexOpAssign", "opIndexUnary",
        "opOpAssign", "opSlice", "opSliceAssign", "opSliceOpAssign",
        "opSliceUnary", "opUnary", "opUnaryRight",
        // The functions of a struct that its type information has.
        "toHash", "toString",
    ] ~ [__traits(allMembers, ObjectMember)];
    // The number of each, after the keywords, with a `_` after its spelling:
    // `sizeof` and others cannot be the name of a member.
    package(snakebite.frontends) mixin(() {
        import std.conv: text;

        // `auto`: each spelling adds to it.
        auto code = "enum WellKnown : IdentifierNumber { ";
        foreach (i, spelling; wellKnown)
            code ~= text(
                spelling,
                "_ = IdentifierNumber(",
                keywords.length + i,
                "), ",
            );
        return code ~ "}";
    }());

    // The identifier that `member` is.
    package(snakebite.frontends) static IdentifierNumber identifierOf(
        in ObjectMember member,
    ) @safe @nogc nothrow pure {
        enum first = wellKnown.length - (ObjectMember.max + 1);
        return IdentifierNumber(cast(uint) (keywords.length + first + member));
    }

    // Whether the rules treat this name in another way than other names.
    package(snakebite.frontends) static bool isWellKnown(
        in IdentifierNumber identifier,
    ) @safe @nogc nothrow pure {
        return identifier.value < keywords.length + wellKnown.length;
    }

    // Whether an operator calls the member of a struct with this name.
    package(snakebite.frontends) static bool isOperator(
        in IdentifierNumber identifier,
    ) @safe @nogc nothrow pure {
        return identifier.value >= WellKnown.opApply_.value
            && identifier.value <= WellKnown.opUnaryRight_.value;
    }

    // Whether dmd gives this name to a function that makes or ends a value.
    package(snakebite.frontends) static bool isOfLifetime(
        in IdentifierNumber identifier,
    ) @safe @nogc nothrow pure {
        return identifier == WellKnown.__ctor_
            || identifier == WellKnown.__dtor_;
    }

    // Whether dmd gives this name to a member that each object of a class has.
    package(snakebite.frontends) static bool isMadeInObject(
        in IdentifierNumber identifier,
    ) @safe @nogc nothrow pure {
        return identifier == WellKnown.__vptr_
            || identifier == WellKnown.__monitor_
            || identifier == WellKnown.__xdtor_;
    }

    @disable this(this);

    private struct Entry {
        private uint _start;
        private uint _length;
        private uint _hash;
    }

    private Column!(Entry, IdentifierNumber) _entries;
    private Column!char _spellings;
    // A free slot has the number of no identifier.
    private IdentifierNumber[] _slots;

    // At most half of the slots are in use, so that a search is short.
    private enum minSlotsPerEntry = 2;

    // A table made with no argument would have no keywords.
    @disable this();

    // `numExpected` is an estimate of the number of identifiers.
    package(snakebite) this(in size_t numExpected) @safe nothrow pure {
        import std.math.algebraic: nextPow2;

        // An estimate of the length of a name.
        enum meanLength = 8;

        const expected = keywords.length + numExpected;
        _entries = Column!(Entry, IdentifierNumber)(expected);
        _spellings = Column!char(meanLength * expected);
        const numSlots = nextPow2(minSlotsPerEntry * expected);
        _slots = initialItems!IdentifierNumber(numSlots);
        foreach (keyword; keywords)
            numberOf(keyword);
        foreach (name; wellKnown)
            numberOf(name);
    }

    // How many identifiers the table has room for.
    package(snakebite.frontends) size_t capacity() const
        @safe @nogc nothrow pure
    {
        return _slots.length / minSlotsPerEntry;
    }

    // The hash that `numberOf` takes, one character at a time.
    package(snakebite.frontends) struct Hash {
        // The start and the multiplier of the 32-bit FNV-1a hash.
        private uint _value = 0x811C_9DC5;
        private enum uint multiplier = 0x0100_0193;

        package(snakebite.frontends) void put(in char c)
            @safe @nogc nothrow pure
        {
            _value = (_value ^ c) * multiplier;
        }
    }

    private static Hash hashOf(in char[] spelling) @safe @nogc nothrow pure {
        import std.utf: byCodeUnit;

        Hash hash;
        foreach (c; spelling.byCodeUnit)
            hash.put(c);
        return hash;
    }

    package(snakebite.frontends) IdentifierNumber numberOf(
        in char[] spelling,
    ) @safe nothrow pure {
        return numberOf(spelling, hashOf(spelling));
    }

    // The number of `spelling`, whose hash is `hash`.
    package(snakebite.frontends) IdentifierNumber numberOf(
        in char[] spelling,
        in Hash hash,
    ) @safe nothrow pure {
        const mask = _slots.length - 1;
        // `auto`: it goes from slot to slot.
        auto index = hash._value & mask;
        while (!_slots[index].isNone) {
            const number = _slots[index];
            if (_entries[number]._hash == hash._value
                    && spellingOf(number) == spelling)
                return number;
            index = (index + 1) & mask;
        }

        const start = _spellings.length;
        foreach (i; 0 .. spelling.length)
            _spellings.put(spelling[i]);
        const number = _entries.put(
            Entry(start, cast(uint) spelling.length, hash._value),
        );
        _slots[index] = number;
        if (minSlotsPerEntry * _entries.length > _slots.length)
            grow;
        return number;
    }

    package(snakebite.frontends) const(char)[] spellingOf(
        in IdentifierNumber number,
    ) const @safe @nogc nothrow pure {
        const entry = _entries[number];
        return _spellings.items[entry._start .. entry._start + entry._length];
    }

    // Whether D keeps the identifier for the compiler: it can declare such a
    // name with no declaration in the source, such as `__ctfe`.
    package(snakebite.frontends) bool isReserved(
        in IdentifierNumber number,
    ) const @safe @nogc nothrow pure {
        import std.algorithm.searching: startsWith;
        import std.utf: byCodeUnit;

        return spellingOf(number).byCodeUnit.startsWith("__".byCodeUnit);
    }

    private void grow() @safe nothrow pure {
        enum growthFactor = 2;

        _slots = initialItems!IdentifierNumber(growthFactor * _slots.length);
        const mask = _slots.length - 1;
        foreach (number, entry; _entries.items) {
            // `auto`: it goes from slot to slot.
            auto index = entry._hash & mask;
            while (!_slots[index].isNone)
                index = (index + 1) & mask;
            _slots[index] = IdentifierNumber(cast(uint) number);
        }
    }
}
