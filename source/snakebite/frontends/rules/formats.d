module snakebite.frontends.rules.formats;


private:


import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: BasicType, Qualifiers;


// Checks the arguments of the call at `node` of a function such as `printf`
// against the format. `firstChecked` is the place in
// `Elaboration.callArguments` of the first argument after the format. dmd
// prints a message when they do not match, and accepts the program.
package void checkFormat(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in uint firstChecked,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const arguments = elaboration.callArguments.items;
    if (firstChecked == 0 || firstChecked > arguments.length)
        return;
    const format = arguments[firstChecked - 1].value;
    if (!format.isText)
        return;
    if (!matches(
        *elaboration,
        elaboration.textAt(format.text),
        firstChecked,
    ))
        reading.notImplemented(
            node,
            "the message for a format that does not match the arguments",
        );
}


// Whether dmd certainly prints no message for the format.
private bool matches(Lookup)(
    ref Elaboration!Lookup elaboration,
    in char[] format,
    in uint firstChecked,
) {
    import std.string: representation;

    // Not `auto`, which is `const` here: it goes to the next argument.
    uint number = firstChecked;
    // `auto`: it loses what was read.
    auto rest = Specifiers(format.representation);
    while (rest.findNext) {
        const specifier = rest.take;
        if (specifier.kind == Specifier.Kind.unknown)
            return false;
        if (specifier.kind == Specifier.Kind.percent)
            continue;
        foreach (_; 0 .. specifier.numStars)
            if (number == elaboration.callArguments.length
                    || !isIntegerOf(typeAt(elaboration, number++), int.sizeof))
                return false;
        if (number == elaboration.callArguments.length)
            return false;
        const type = typeAt(elaboration, number++);
        final switch (specifier.kind) with (Specifier.Kind) {
            case integer:
                if (!isIntegerOf(type, specifier.size))
                    return false;
                break;
            case text:
                if (!isText(elaboration, type))
                    return false;
                break;
            case pointer:
                if (elaboration.kindOf(type) != TypeTable.Kind.pointer)
                    return false;
                break;
            case percent, unknown:
                break;
        }
    }
    return true;
}


private Type typeAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in uint number,
) {
    return elaboration.callArguments[number].value.type;
}


private bool isIntegerOf(in Type type, in size_t size)
    @safe @nogc nothrow pure
{
    with (BasicType)
        return size == int.sizeof
            ? type.isAny(int_) || type.isAny(uint_)
            : type.isAny(long_) || type.isAny(ulong_);
}


private bool isText(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    if (elaboration.kindOf(type) != TypeTable.Kind.pointer)
        return false;
    const next = elaboration.nextOf(type);
    with (BasicType)
        return next.isAny(char_) || next.isAny(byte_) || next.isAny(ubyte_);
}


// One specifier of a format, for example `%5d`.
private struct Specifier {
    private enum Kind {
        // `%%`, which takes no argument.
        percent,
        integer,
        text,
        pointer,
        // One that this frontend does not know, or that dmd refuses.
        unknown,
    }

    private Kind kind;
    // Of an integer, in bytes.
    private size_t size;
    // How many `*` it has: each takes an argument.
    private uint numStars;
}


// The specifiers of a format.
private struct Specifiers {
    @safe @nogc nothrow pure:

    private const(ubyte)[] _rest;

    // Goes to the next `%`. Returns whether there is one.
    private bool findNext() {
        while (_rest.length != 0 && _rest[0] != '%')
            _rest = _rest[1 .. $];
        return _rest.length != 0;
    }

    // Reads the specifier at the position.
    private Specifier take() {
        _rest = _rest[1 .. $];
        if (accept('%'))
            return Specifier(Specifier.Kind.percent);
        Specifier result;
        // They do not go with each letter.
        bool hasHash;
        bool hasZero;
        while (true) {
            if (accept('#'))
                hasHash = true;
            else if (accept('0'))
                hasZero = true;
            else if (!accept('-') && !accept('+') && !accept(' '))
                break;
        }
        result.numStars += takeNumber;
        if (accept('.'))
            result.numStars += takeNumber;
        // `auto`: a letter makes it another one.
        auto size = int.sizeof;
        bool hasLength = true;
        if (accept('l')) {
            accept('l');
            size = long.sizeof;
        } else if (accept('z') || accept('t') || accept('j'))
            size = size_t.sizeof;
        else if (accept('h'))
            accept('h');
        else
            hasLength = false;
        result.kind = kindOf(hasHash, hasZero, hasLength);
        result.size = size;
        return result;
    }

    // Goes past digits, or a `*`. Returns how many `*` there were.
    private uint takeNumber() {
        import std.ascii: isDigit;

        if (accept('*'))
            return 1;
        while (_rest.length != 0 && _rest[0].isDigit)
            _rest = _rest[1 .. $];
        return 0;
    }

    private Specifier.Kind kindOf(
        in bool hasHash,
        in bool hasZero,
        in bool hasLength,
    ) {
        if (_rest.length == 0)
            return Specifier.Kind.unknown;
        const isPlain = !hasHash && !hasZero && !hasLength;
        const letter = _rest[0];
        _rest = _rest[1 .. $];
        switch (letter) with (Specifier.Kind) {
            case 'd', 'i':
                return hasHash ? unknown : integer;
            case 'u', 'x', 'X', 'o':
                return integer;
            case 'c':
                return isPlain ? integer : unknown;
            case 's':
                return isPlain ? text : unknown;
            case 'p':
                return isPlain ? pointer : unknown;
            default:
                return unknown;
        }
    }

    private bool accept(in char c) {
        if (_rest.length == 0 || _rest[0] != c)
            return false;
        _rest = _rest[1 .. $];
        return true;
    }
}
