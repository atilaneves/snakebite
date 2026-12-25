module snakebite.frontends.rules.manglednames;


private:


import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbers: IdentifierNumber;


// The text of one linker symbol while the rules write it. The storage goes to
// the next one.
package struct MangledName {
    @safe nothrow pure:

    // Where the text has a type or an identifier for the first time.
    private static struct First(Key) {
        private Key _key;
        private uint _place;
    }

    private Column!char _text;
    private Column!(First!Type) _types;
    private Column!(First!IdentifierNumber) _identifiers;

    package void clear() @nogc {
        _text.truncate(0);
        _types.truncate(0);
        _identifiers.truncate(0);
    }

    // It is there only until the next change.
    package const(char)[] text() const @nogc return {
        return _text.items;
    }

    package void put(scope const char[] text) {
        const start = _text.length;
        _text.extend(text.length);
        _text.items[start .. $] = text;
    }

    package void put(in char c) {
        _text.put(c);
    }

    package void putNumber(ulong number) {
        enum base = 10;
        // The greatest number has this many digits.
        enum maxNumDigits = 20;

        char[maxNumDigits] digits = void;
        // `auto`: the loop changes it.
        auto start = maxNumDigits;
        do {
            digits[--start] = cast(char) ('0' + number % base);
            number /= base;
        } while (number != 0);
        put(digits[start .. $]);
    }

    // `text` with its length before it.
    package void putCounted(scope const char[] text) {
        putNumber(text.length);
        put(text);
    }

    // Writes a reference to `type` when the text has it already, and says so.
    // The caller writes the type when it does not.
    package bool refersBackTo(in Type type) {
        return refersBack(_types, type);
    }

    // As above.
    package bool refersBackTo(in IdentifierNumber identifier) {
        return refersBack(_identifiers, identifier);
    }

    private bool refersBack(Key)(ref Column!(First!Key) known, in Key key) {
        // A symbol has few of them.
        foreach (first; known.items)
            if (first._key == key) {
                putDistance(_text.length - first._place);
                return true;
            }
        known.put(First!Key(key, _text.length));
        return false;
    }

    // A letter is a digit, and the last one is lower case.
    private void putDistance(in uint distance) {
        enum base = 26;

        put('Q');
        // `auto`: the loop changes it.
        auto weight = 1U;
        while (distance / weight >= base)
            weight *= base;
        for (; weight != 1; weight /= base)
            put(cast(char) ('A' + distance / weight % base));
        put(cast(char) ('a' + distance % base));
    }
}
