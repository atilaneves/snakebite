module snakebite.frontends.syntax.representation;


// The representation: what the parser writes of the text of a module and what
// the rules read, so that no text is parsed two times. It has arrays of
// numbers and no pointer from one item to another.
private:


import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbertable: NumberTable;
import snakebite.frontends.syntax.source: Source;


// The types that a keyword names and that this frontend has.
package(snakebite.frontends) enum BasicType : ubyte {
    void_,
    bool_,
    byte_,
    ubyte_,
    short_,
    ushort_,
    int_,
    uint_,
    long_,
    ulong_,
}


package(snakebite.frontends) enum Operator : ubyte {
    // The operator of an assignment that only assigns.
    none,
    add,
    subtract,
    multiply,
    divide,
    modulo,
    bitAnd,
    bitOr,
    bitXor,
    shiftLeft,
    shiftRight,
    unsignedShiftRight,
    lessThan,
    lessOrEqual,
    greaterThan,
    greaterOrEqual,
    equal,
    notEqual,
    // Of one operand.
    negate,
    plus,
    complement,
}


// One item of the syntax. The nodes of a module are in prefix order: a parent
// comes before its children, so a reader sees what it is in before it reads
// it, and can go to the end of a parent in one step.
package(snakebite.frontends) struct Node {
    package(snakebite.frontends) enum Kind : ubyte {
        // Leaves. The comment gives `small` and `operand`.
        basicType,       // the `BasicType`
        name,            // the index in `names`; at the level of the module,
                         // a part of the name of the module
        parameter,       // the `BasicType`, the index in `names` or `noName`
        block,           // the index in `blocks`
        integer,         // the `BasicType`, the index in `literals`
        boolean,         // 0 or 1
        local,           // the slot of a parameter or a variable
        absent,          // a part that the source leaves out
        break_,
        continue_,

        // Parents: `operand` is the index after the last descendant. The
        // comment gives the children, and `small`.
        function_,       // basicType, name, parameter..., block
        variable,        // basicType, initializer or absent; the slot
        uninitialized,   // basicType; the slot of a `= void` variable
        compound,        // statement...
        expression,      // expression
        if_,             // condition, statement, statement or absent
        while_,          // condition, statement
        do_,             // statement, condition
        for_,            // statement or absent, condition or absent,
                         // expression or absent, statement
        return_,         // expression or absent
        comma,           // expression, expression
        assign,          // target, value; the `Operator`
        conditional,     // condition, expression, expression
        andAnd,          // expression, expression
        orOr,            // expression, expression
        binary,          // expression, expression; the `Operator`
        unary,           // expression; the `Operator`
        not,             // expression
        prefixStep,      // target; the `Operator`, `add` or `subtract`
        postfixStep,     // target; the `Operator`, `add` or `subtract`
        cast_,           // basicType, expression
        call,            // callee, argument...
    }

    package(snakebite.frontends) enum uint noName = uint.max;

    package(snakebite.frontends) Kind kind;
    private ubyte _flags;
    package(snakebite.frontends) ushort small;
    package(snakebite.frontends) uint operand;

    package(snakebite.frontends) this(
        in Kind kind, in uint small, in uint operand,
    ) @safe @nogc nothrow pure {
        this.kind = kind;
        this.small = cast(ushort) small;
        this.operand = operand;
    }

    package(snakebite.frontends) bool isParent() const
        @safe @nogc nothrow pure
    {
        return kind >= Kind.function_;
    }

    package(snakebite.frontends) BasicType type() const
        @safe @nogc nothrow pure
    {
        return cast(BasicType) small;
    }

    package(snakebite.frontends) Operator operator() const
        @safe @nogc nothrow pure
    {
        return cast(Operator) small;
    }
}

static assert(Node.sizeof == 8);


// A block: the text between a `{` and its `}` at the level of declarations,
// or a full module. The parser reads one when something demands it.
package(snakebite.frontends) struct Block {
    package(snakebite.frontends) enum Kind : ubyte {
        module_,
        functionBody,
        // A block that nothing demanded: only its ends are known.
        unread,
    }

    package(snakebite.frontends) enum uint noNode = uint.max;

    package(snakebite.frontends) Kind kind;
    // The index of the block around it; a module is its own parent.
    package(snakebite.frontends) uint parent;
    // The text, without the braces.
    package(snakebite.frontends) uint textStart;
    package(snakebite.frontends) uint textEnd;
    // The node of the function that has the block as its body, or `noNode`.
    package(snakebite.frontends) uint declaration = noNode;
    // `noNode` until the block is parsed.
    package(snakebite.frontends) uint firstNode = noNode;
}


package(snakebite.frontends) struct Representation {
    package(snakebite.frontends) Source source;
    package(snakebite.frontends) Column!Node nodes;
    // The byte offset of the first token of each node. Only a message reads
    // it, so it is not in `Node`.
    package(snakebite.frontends) Column!uint positions;
    // The number in `Identifiers` of each name of the module.
    package(snakebite.frontends) Column!uint names;
    package(snakebite.frontends) Column!ulong literals;
    package(snakebite.frontends) Column!Block blocks;
    // From the index of a name to the node of its declaration in the module.
    package(snakebite.frontends) NumberTable members;
    // From the number of an identifier to its index in `names`.
    private NumberTable _nameOf;

    // The representation of `source`, with nothing read.
    package(snakebite.frontends) this(Source source)
        @safe @nogc nothrow pure
    {
        this.source = source;
    }

    // Takes the storage for a parse of the module.
    package void reserve() @safe nothrow pure {
        // D code has more than this number of bytes for each node and for
        // each name, so the columns do not grow in the usual case.
        enum bytesPerNode = 4;
        enum bytesPerName = 32;

        const numBytes = source.text.length;
        nodes = Column!Node(numBytes / bytesPerNode);
        positions = Column!uint(numBytes / bytesPerNode);
        names = Column!uint(numBytes / bytesPerName);
        literals = Column!ulong(numBytes / bytesPerName);
    }

    // The index of the name whose number is `identifier`.
    package(snakebite.frontends) uint nameOf(in uint identifier)
        @safe nothrow pure
    {
        const known = _nameOf.find(identifier);
        if (known != NumberTable.none)
            return known;
        const name = names.put(identifier);
        _nameOf.add(identifier, name);
        return name;
    }

    // Whether something gave the module the name whose number is `identifier`.
    package(snakebite.frontends) bool hasName(in uint identifier) const
        @safe @nogc nothrow pure
    {
        return _nameOf.find(identifier) != NumberTable.none;
    }

    // The index after the node at `index` and its descendants.
    package(snakebite.frontends) uint after(in uint index) const
        @safe @nogc nothrow pure
    {
        const node = nodes[index];
        return node.isParent ? node.operand : index + 1;
    }

    package(snakebite.frontends) noreturn notImplemented(
        in uint nodeIndex, in char[] construct,
    ) const @safe {
        source.notImplemented(positions[nodeIndex], construct);
    }
}
