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
package(snakebite.frontends) alias StringIndex = Number!"string";
// The place of the text of a string constant in the texts of one compile.
package(snakebite.frontends) alias TextIndex = Number!"text";
// The place of a name among those that a template declares. The parameters of
// the template are the first ones.
package(snakebite.frontends) alias MemberSlot = Number!"member";
package(snakebite.frontends) alias TemplateIndex = Number!"template";
package(snakebite.frontends) alias VariableRecordIndex =
    Number!"variable record";
package(snakebite.frontends) alias DeclarationIndex = Number!"declaration";
package(snakebite.frontends) alias ConditionIndex = Number!"condition";
package(snakebite.frontends) alias ImportIndex = Number!"import";
package(snakebite.frontends) alias ModuleIndex = Number!"module";
// The place of an attribute that a source declares itself.
package(snakebite.frontends) alias AttributeIndex = Number!"user attribute";
package(snakebite.frontends) alias GroupIndex = Number!"attribute group";
// The bits of a `ParameterStorage`.
package(snakebite.frontends) alias StorageBits = Number!"parameter storage";
