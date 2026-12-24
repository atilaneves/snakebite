module snakebite.frontends.syntax.versions;


private:


import snakebite.frontends.syntax.numbertable: NumberTable;


// The version identifiers that a module sees: those of the compile, which all
// modules share, and those that the module defines.
package(snakebite.frontends) struct Versions {
    private const(NumberTable)* _common;
    private NumberTable _own;

    package(snakebite.frontends) this(const(NumberTable)* common)
        @safe @nogc nothrow pure
    {
        _common = common;
    }

    // `identifier` is a number of `Identifiers`.
    package bool has(in uint identifier) const @safe @nogc nothrow pure {
        return _common.find(identifier) != NumberTable.none
            || _own.find(identifier) != NumberTable.none;
    }

    package void define(in uint identifier) @safe nothrow pure {
        if (!has(identifier))
            _own.add(identifier, identifier);
    }
}
