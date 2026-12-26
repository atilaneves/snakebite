module snakebite.frontends.syntax.versions;


private:


import snakebite.frontends.syntax.numbers: IdentifierNumber;
import snakebite.frontends.syntax.numbertable: NumberTable;


// The version identifiers that a module sees: those of the compile, which all
// modules share, and those that the module defines.
package(snakebite.frontends) struct Versions {
    // A set: the value of each key is the key.
    package(snakebite.frontends) alias Set =
        NumberTable!(IdentifierNumber, IdentifierNumber);

    private const(Set)* _common;
    private Set _own;

    package(snakebite.frontends) this(const(Set)* common)
        @safe @nogc nothrow pure
    {
        _common = common;
    }

    package bool has(in IdentifierNumber identifier) const
        @safe @nogc nothrow pure
    {
        return !_common.find(identifier).isNone
            || !_own.find(identifier).isNone;
    }

    package void define(in IdentifierNumber identifier) @safe nothrow pure {
        if (!has(identifier))
            _own.add(identifier, identifier);
    }
}
