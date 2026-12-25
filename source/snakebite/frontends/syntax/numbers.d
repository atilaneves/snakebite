module snakebite.frontends.syntax.numbers;


private:


// The number of one thing in a list of such things. `Of` names the things, so
// the compiler refuses the number of a name where the number of a node goes.
package(snakebite.frontends) struct Number(string Of) {
    private enum uint noValue = uint.max;

    // A number that nothing set is the number of no thing.
    package(snakebite.frontends) uint value = noValue;

    package(snakebite.frontends) bool isNone() const
        @safe @nogc nothrow pure
    {
        return value == noValue;
    }
}


// The place of a node in `Representation.nodes`.
package(snakebite.frontends) alias NodeIndex = Number!"node";
// The place of a name in `Representation.names`: the names of one module.
package(snakebite.frontends) alias NameIndex = Number!"name";
// The number of a spelling in `Identifiers`: the names of one compile.
package(snakebite.frontends) alias IdentifierNumber = Number!"identifier";
package(snakebite.frontends) alias BlockIndex = Number!"block";
package(snakebite.frontends) alias LiteralIndex = Number!"literal";
// The place of a parameter or a variable among those of its function, in the
// order of their declarations.
package(snakebite.frontends) alias LocalIndex = Number!"local";
