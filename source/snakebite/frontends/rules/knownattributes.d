module snakebite.frontends.rules.knownattributes;


private:


import snakebite.frontends.rules.hashindex: HashIndex;
import snakebite.frontends.rules.meanings: InstanceIndex, Meaning;
import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbers: ModuleIndex, NodeIndex, Number;


// What the arguments of attributes of the source mean. D runs such an argument
// one time, and each `__traits(getAttributes)` of the declaration gets the same
// answer.
package struct KnownAttributes {
    @safe nothrow pure:

    package static struct Key {
        private ModuleIndex _module;
        // None for an attribute that is in no template.
        private InstanceIndex _instance;
        private NodeIndex _node;
    }

    private static struct Attribute {
        private Key _key;
        // A sequence.
        private Meaning _arguments;
    }

    private alias AttributeIndex = Number!"known attribute";

    private Column!(Attribute, AttributeIndex) _attributes;
    private HashIndex!AttributeIndex _index;

    @disable this(this);
    // Such an object would have no table.
    @disable this();

    // `numExpected` is an estimate of the number of the attributes.
    package this(in size_t numExpected) {
        _index = HashIndex!AttributeIndex(numExpected);
    }

    // The sequence of the arguments, or no meaning when nothing asked for them.
    package Meaning find(in Key key) const @nogc {
        import snakebite.frontends.rules.hashindex: hashOf;

        const index = _index.find(
            hashOf(key),
            (in AttributeIndex index) => _attributes[index]._key == key,
        );
        return index.isNone ? Meaning.unset : _attributes[index]._arguments;
    }

    // Adds the arguments of `key`, for which `find` finds nothing.
    package void add(in Key key, in Meaning arguments) {
        import snakebite.frontends.rules.hashindex: hashOf;

        _index.add(hashOf(key), _attributes.put(Attribute(key, arguments)));
    }
}
