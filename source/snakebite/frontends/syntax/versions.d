module snakebite.frontends.syntax.versions;


private:


import snakebite.frontends.syntax.numbers: IdentifierNumber;
import snakebite.frontends.syntax.numbertable: NumberTable;


// The identifiers of the conditions `version(...)` and `debug(...)` that are
// true in a module: those of the compile, which all modules share, and those
// that the module defines.
package(snakebite.frontends) struct Versions {
    // What the compile defines.
    package(snakebite.frontends) static struct Common {
        package(snakebite.frontends) IdentifierSet versions;
        package(snakebite.frontends) IdentifierSet debugs;
        // Whether a `debug` with no identifier is true.
        package(snakebite.frontends) bool isDebug;
    }

    private const(Common)* _common;
    private IdentifierSet _ownVersions;
    private IdentifierSet _ownDebugs;

    package(snakebite.frontends) this(const(Common)* common)
        @safe @nogc nothrow pure
    {
        _common = common;
    }

    package bool isDebug() const @safe @nogc nothrow pure {
        return _common.isDebug;
    }

    package bool has(in IdentifierNumber identifier) const
        @safe @nogc nothrow pure
    {
        return _common.versions.has(identifier) || _ownVersions.has(identifier);
    }

    package bool hasDebug(in IdentifierNumber identifier) const
        @safe @nogc nothrow pure
    {
        return _common.debugs.has(identifier) || _ownDebugs.has(identifier);
    }

    package void define(in IdentifierNumber identifier) @safe nothrow pure {
        _ownVersions.add(identifier);
    }

    package void defineDebug(in IdentifierNumber identifier)
        @safe nothrow pure
    {
        _ownDebugs.add(identifier);
    }
}


package(snakebite.frontends) struct IdentifierSet {
    // The value of each key is the key.
    private NumberTable!(IdentifierNumber, IdentifierNumber) _items;

    package(snakebite.frontends) bool has(in IdentifierNumber identifier) const
        @safe @nogc nothrow pure
    {
        return !_items.find(identifier).isNone;
    }

    package(snakebite.frontends) void add(in IdentifierNumber identifier)
        @safe nothrow pure
    {
        if (!has(identifier))
            _items.add(identifier, identifier);
    }
}
