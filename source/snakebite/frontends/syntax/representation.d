module snakebite.frontends.syntax.representation;


// The representation: what the parser writes of the text of a module and what
// the rules read, so that no text is parsed two times. It has arrays of
// numbers and no pointer from one item to another.
private:


import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbers:
    BlockIndex, IdentifierNumber, LiteralIndex, LocalIndex, NameIndex,
    NodeIndex;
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
        // Leaves. The comment names the functions of `Node` that say more.
        basicType,       // `type`
        name,            // `name`; at the level of the module, a part of the
                         // name of the module
        parameter,       // `type`, and `name` or none
        block,           // `block`
        integer,         // `type`, `literal`
        boolean,         // `truth`
        local,           // `local`: a parameter or a variable
        absent,          // a part that the source leaves out
        break_,
        continue_,

        // Parents. The comment gives the children, or the type below that
        // names them (`Representation.parts`).
        function_,       // basicType, name, parameter..., block
        variable,        // `VariableParts`
        uninitialized,   // basicType: a `= void` variable
        compound,        // statement...
        expression,      // expression
        if_,             // `IfParts`
        while_,          // `WhileParts`
        do_,             // `DoParts`
        for_,            // `ForParts`
        return_,         // expression or absent
        comma,           // `OperandParts`
        assign,          // `AssignParts`; `operator`
        conditional,     // `ConditionalParts`
        andAnd,          // `OperandParts`
        orOr,            // `OperandParts`
        binary,          // `OperandParts`; `operator`
        unary,           // expression; `operator`
        not,             // expression
        prefixStep,      // target; `operator`, `add` or `subtract`
        postfixStep,     // target; `operator`, `add` or `subtract`
        cast_,           // `CastParts`
        call,            // callee, argument...
    }

    package(snakebite.frontends) Kind kind;
    // Whether the node or a descendant of it assigns to something. The parser
    // knows this when it has read the node, so that no rule reads a node
    // again to find it.
    package(snakebite.frontends) bool assigns;
    // The `BasicType` or the `Operator`.
    private ushort _small;
    // The number that a leaf has. A parent has the index after its last
    // descendant.
    private uint _operand;

    private this(in Kind kind, in uint small, in uint operand)
        @safe @nogc nothrow pure
    {
        this.kind = kind;
        _small = cast(ushort) small;
        _operand = operand;
    }

    package static Node ofType(in BasicType type) @safe @nogc nothrow pure {
        return Node(Kind.basicType, type, /*operand*/ 0);
    }

    package static Node ofName(in NameIndex name) @safe @nogc nothrow pure {
        return Node(Kind.name, /*small*/ 0, name.value);
    }

    // `name` is none for a parameter with no name.
    package static Node ofParameter(in BasicType type, in NameIndex name)
        @safe @nogc nothrow pure
    {
        return Node(Kind.parameter, type, name.value);
    }

    package static Node ofBlock(in BlockIndex block) @safe @nogc nothrow pure {
        return Node(Kind.block, /*small*/ 0, block.value);
    }

    package static Node ofInteger(in BasicType type, in LiteralIndex literal)
        @safe @nogc nothrow pure
    {
        return Node(Kind.integer, type, literal.value);
    }

    package static Node ofBoolean(in bool truth) @safe @nogc nothrow pure {
        return Node(Kind.boolean, /*small*/ 0, truth);
    }

    package static Node ofLocal(in LocalIndex local) @safe @nogc nothrow pure {
        return Node(Kind.local, /*small*/ 0, local.value);
    }

    // A leaf that its kind says all of, or a parent whose end is not known yet
    // (`endAt`).
    package static Node ofKind(
        in Kind kind,
        in Operator operator = Operator.none,
    ) @safe @nogc nothrow pure {
        return Node(kind, operator, /*operand*/ 0);
    }

    package(snakebite.frontends) bool isParent() const
        @safe @nogc nothrow pure
    {
        final switch (kind) with (Kind) {
            case basicType, name, parameter, block, integer, boolean, local,
                    absent, break_, continue_:
                return false;
            case function_, variable, uninitialized, compound, expression,
                    if_, while_, do_, for_, return_, comma, assign,
                    conditional, andAnd, orOr, binary, unary, not, prefixStep,
                    postfixStep, cast_, call:
                return true;
        }
    }

    // Whether the node itself assigns to its first child.
    package bool isAssignment() const @safe @nogc nothrow pure {
        return kind == Kind.assign || kind == Kind.prefixStep
            || kind == Kind.postfixStep;
    }

    package(snakebite.frontends) BasicType type() const
        @safe @nogc nothrow pure
    in (kind == Kind.basicType || kind == Kind.parameter
        || kind == Kind.integer)
    {
        return cast(BasicType) _small;
    }

    package(snakebite.frontends) Operator operator() const
        @safe @nogc nothrow pure
    in (isParent)
    {
        return cast(Operator) _small;
    }

    package(snakebite.frontends) NameIndex name() const @safe @nogc nothrow pure
    in (kind == Kind.name || kind == Kind.parameter)
    {
        return NameIndex(_operand);
    }

    package(snakebite.frontends) LocalIndex local() const
        @safe @nogc nothrow pure
    in (kind == Kind.local)
    {
        return LocalIndex(_operand);
    }

    private LiteralIndex literal() const @safe @nogc nothrow pure
    in (kind == Kind.integer)
    {
        return LiteralIndex(_operand);
    }

    package(snakebite.frontends) bool truth() const @safe @nogc nothrow pure
    in (kind == Kind.boolean)
    {
        return _operand != 0;
    }

    package NodeIndex end() const @safe @nogc nothrow pure
    in (isParent)
    {
        return NodeIndex(_operand);
    }

    package void endAt(in NodeIndex end) @safe @nogc nothrow pure
    in (isParent)
    {
        _operand = end.value;
    }
}

static assert(Node.sizeof == 8);


// The children of the parents that have a fixed number of them, in the order
// of the nodes. A child that the source can leave out is then `absent`.

package(snakebite.frontends) struct VariableParts {
    package(snakebite.frontends) NodeIndex type;
    package(snakebite.frontends) NodeIndex initializer; // can be absent
}


package(snakebite.frontends) struct IfParts {
    package(snakebite.frontends) NodeIndex condition;
    package(snakebite.frontends) NodeIndex body_;
    package(snakebite.frontends) NodeIndex else_; // can be absent
}


package(snakebite.frontends) struct WhileParts {
    package(snakebite.frontends) NodeIndex condition;
    package(snakebite.frontends) NodeIndex body_;
}


package(snakebite.frontends) struct DoParts {
    package(snakebite.frontends) NodeIndex body_;
    package(snakebite.frontends) NodeIndex condition;
}


package(snakebite.frontends) struct ForParts {
    package(snakebite.frontends) NodeIndex initializer; // can be absent
    package(snakebite.frontends) NodeIndex condition; // can be absent
    package(snakebite.frontends) NodeIndex increment; // can be absent
    package(snakebite.frontends) NodeIndex body_;
}


package(snakebite.frontends) struct OperandParts {
    package(snakebite.frontends) NodeIndex left;
    package(snakebite.frontends) NodeIndex right;
}


package(snakebite.frontends) struct AssignParts {
    package(snakebite.frontends) NodeIndex target;
    package(snakebite.frontends) NodeIndex value;
}


package(snakebite.frontends) struct ConditionalParts {
    package(snakebite.frontends) NodeIndex condition;
    package(snakebite.frontends) NodeIndex first;
    package(snakebite.frontends) NodeIndex second;
}


package(snakebite.frontends) struct CastParts {
    package(snakebite.frontends) NodeIndex type;
    package(snakebite.frontends) NodeIndex operand;
}


// The body of a function. The parser reads one when something demands it.
package(snakebite.frontends) struct Block {
    // The byte after its `{`.
    package(snakebite.frontends) uint textStart;
    // The node of the function that has it.
    package(snakebite.frontends) NodeIndex declaration;
    // None until the block is parsed.
    package(snakebite.frontends) NodeIndex firstNode;
}


package(snakebite.frontends) struct Representation {
    package(snakebite.frontends) Source source;
    private Column!(Node, NodeIndex) _nodes;
    // The byte offset of the first token of each node. Only a message reads
    // it, so it is not in `Node`.
    private Column!(uint, NodeIndex) _positions;
    private Column!(IdentifierNumber, NameIndex) _names;
    private Column!(ulong, LiteralIndex) _literals;
    private Column!(Block, BlockIndex) _blocks;
    // The declarations of the module.
    private NumberTable!(NameIndex, NodeIndex) _members;
    private NumberTable!(IdentifierNumber, NameIndex) _nameOf;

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
        _nodes = typeof(_nodes)(numBytes / bytesPerNode);
        _positions = typeof(_positions)(numBytes / bytesPerNode);
        _names = typeof(_names)(numBytes / bytesPerName);
        _literals = typeof(_literals)(numBytes / bytesPerName);
    }

    // The name `identifier` of the module, which gets it when it is new.
    package(snakebite.frontends) NameIndex nameOf(
        in IdentifierNumber identifier,
    ) @safe nothrow pure {
        const known = _nameOf.find(identifier);
        if (!known.isNone)
            return known;
        const name = _names.put(identifier);
        _nameOf.add(identifier, name);
        return name;
    }

    // Whether something gave the module the name `identifier`.
    package(snakebite.frontends) bool hasName(in IdentifierNumber identifier)
        const @safe @nogc nothrow pure
    {
        return !_nameOf.find(identifier).isNone;
    }

    package(snakebite.frontends) IdentifierNumber identifierOf(
        in NameIndex name,
    ) const @safe @nogc nothrow pure {
        return _names[name];
    }

    // Records the declaration of `name` at `node`. The module has no other
    // one of that name.
    package void declare(in NameIndex name, in NodeIndex node)
        @safe nothrow pure
    {
        _members.add(name, node);
    }

    // The declaration of `name` in the module, or none.
    package(snakebite.frontends) NodeIndex declarationOf(in NameIndex name)
        const @safe @nogc nothrow pure
    {
        return _members.find(name);
    }

    package(snakebite.frontends) Node node(in NodeIndex index) const
        @safe @nogc nothrow pure
    {
        return _nodes[index];
    }

    // The index that the next node gets.
    package NodeIndex nextNode() const @safe @nogc nothrow pure {
        return _nodes.next;
    }

    // Adds `node`, whose text starts at the byte `position`.
    package NodeIndex addNode(in Node node, in uint position)
        @safe nothrow pure
    {
        _positions.put(position);
        return _nodes.put(node);
    }

    // Adds `numNodes` nodes, which `setNode` then sets.
    package void addNodes(in size_t numNodes) @safe nothrow pure {
        _positions.extend(numNodes);
        _nodes.extend(numNodes);
    }

    package void setNode(in NodeIndex index, in Node node)
        @safe @nogc nothrow pure
    {
        _nodes[index] = node;
    }

    // As above, for a node whose text starts at the byte `position`.
    package void setNode(in NodeIndex index, in Node node, in uint position)
        @safe @nogc nothrow pure
    {
        setNode(index, node);
        _positions[index] = position;
    }

    // The byte that the text of the node at `index` starts at.
    package uint positionOf(in NodeIndex index) const
        @safe @nogc nothrow pure
    {
        return _positions[index];
    }

    // The line of the text of the node at `index`.
    package(snakebite.frontends) size_t lineOf(in NodeIndex index) const
        @safe @nogc nothrow pure
    {
        return source.lineOf(positionOf(index));
    }

    package(snakebite.frontends) uint numBlocks() const
        @safe @nogc nothrow pure
    {
        return _blocks.length;
    }

    package BlockIndex addBlock(in Block block) @safe nothrow pure {
        return _blocks.put(block);
    }

    package(snakebite.frontends) Block block(in BlockIndex index) const
        @safe @nogc nothrow pure
    {
        return _blocks[index];
    }

    // Records that the nodes of the block at `index` start at the next one.
    package void startBlock(in BlockIndex index) @safe @nogc nothrow pure {
        _blocks[index].firstNode = nextNode;
    }

    package LiteralIndex addLiteral(in ulong value) @safe nothrow pure {
        return _literals.put(value);
    }

    // The value of the integer literal `node`.
    package(snakebite.frontends) ulong valueOf(in Node node) const
        @safe @nogc nothrow pure
    {
        return _literals[node.literal];
    }

    // The first child of the node at `parent`, which has one.
    package(snakebite.frontends) static NodeIndex firstChild(
        in NodeIndex parent,
    ) @safe @nogc nothrow pure {
        return NodeIndex(parent.value + 1);
    }

    // The index after the node at `index` and its descendants.
    private NodeIndex after(in NodeIndex index) const
        @safe @nogc nothrow pure
    {
        const node = _nodes[index];
        return node.isParent ? node.end : NodeIndex(index.value + 1);
    }

    // The children of the node at `parent`, by name. `Parts` is the type for
    // the kind of the node: its fields are the children in their order.
    package(snakebite.frontends) Parts parts(Parts)(in NodeIndex parent) const
        @safe @nogc nothrow pure
    {
        Parts result;
        // `auto`: it goes from one child to the next.
        auto child = firstChild(parent);
        foreach (i, ref part; result.tupleof) {
            part = child;
            // The end of the last child is of no use.
            static if (i + 1 < result.tupleof.length)
                child = after(child);
        }
        return result;
    }

    // The node at `last` and each first child of it that has the same kind, as
    // the text `a + b + c` gives: a rule goes over them with no call of
    // itself, so a long text does not use up the stack.
    package(snakebite.frontends) LeftChain leftChain(in NodeIndex last) const
        @safe @nogc nothrow pure
    {
        const kind = _nodes[last].kind;
        // Not `auto`, which is `const` here: it goes from each node to its
        // first child.
        NodeIndex child = last;
        while (_nodes[child].kind == kind)
            child = firstChild(child);
        return LeftChain(child, last);
    }

    // The nodes of the parts of the name that the module declares: the first
    // nodes that are names.
    package(snakebite.frontends) auto moduleName() const
        return @safe nothrow pure
    {
        import std.algorithm.iteration: map;
        import std.algorithm.searching: until;
        import std.range: iota;

        return iota(0U, _nodes.length)
            .map!(index => NodeIndex(index))
            .until!(index => _nodes[index].kind != Node.Kind.name);
    }

    // The children of the node at `parent`, in their order.
    package(snakebite.frontends) Children children(in NodeIndex parent) const
        return @safe @nogc nothrow pure
    {
        return Children(&this, firstChild(parent), after(parent));
    }

    // The node of the name of the function that is declared at `declaration`.
    package(snakebite.frontends) NodeIndex nameNodeOf(
        in NodeIndex declaration,
    ) const @safe @nogc nothrow pure {
        const returnType = firstChild(declaration);
        return after(returnType);
    }

    // The parameters of the function that is declared at `declaration`.
    package(snakebite.frontends) auto parameters(in NodeIndex declaration)
        const return @safe nothrow pure
    {
        import std.algorithm.iteration: filter, map;

        return children(declaration)
            .map!(child => _nodes[child])
            .filter!(child => child.kind == Node.Kind.parameter);
    }

    package(snakebite.frontends) noreturn notImplemented(
        in NodeIndex node,
        in char[] construct,
    ) const @safe {
        notImplementedAt(positionOf(node), construct);
    }

    // As above, for the construct at the byte `position` of the text.
    package(snakebite.frontends) noreturn notImplementedAt(
        in uint position,
        in char[] construct,
    ) const @safe {
        source.notImplemented(position, construct);
    }
}


// A range of the children of a node. Phobos uses its functions, so they are
// `public`.
package(snakebite.frontends) struct Children {
    private const(Representation)* _syntax;
    private NodeIndex _child;
    private NodeIndex _end;

    public bool empty() const @safe @nogc nothrow pure {
        return _child == _end;
    }

    public NodeIndex front() const
        @safe @nogc nothrow pure
    {
        return _child;
    }

    public void popFront() @safe @nogc nothrow pure {
        _child = _syntax.after(_child);
    }
}


// The nodes of `Representation.leftChain`, as a range that starts at the
// innermost one. The text has them in this order.
package(snakebite.frontends) struct LeftChain {
    // The first child of the innermost node.
    package(snakebite.frontends) NodeIndex operand;
    private NodeIndex _last;
    // How many nodes the range has left out at its front.
    private uint _numDone;

    public bool empty() const @safe @nogc nothrow pure {
        return operand.value - _numDone == _last.value;
    }

    public NodeIndex front() const
        @safe @nogc nothrow pure
    {
        return NodeIndex(operand.value - _numDone - 1);
    }

    public void popFront() @safe @nogc nothrow pure {
        ++_numDone;
    }
}
