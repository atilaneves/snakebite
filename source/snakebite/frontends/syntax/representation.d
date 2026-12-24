module snakebite.frontends.syntax.representation;


// The representation: what the parser writes of the text of a module and what
// the rules read, so that no text is parsed two times. It has arrays of
// numbers and no pointer from one item to another.
private:


import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbertable: NumberTable;
import snakebite.frontends.syntax.source: Source;
import snakebite.frontends.syntax.versions: Versions;


// The types that a keyword names and that this frontend has, `typeof(null)`
// and the type of an expression that does not return.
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
    char_,
    wchar_,
    dchar_,
    float_,
    double_,
    real_,
    null_,
    noreturn_,
}


// The qualifiers of a type. `immutable` is never with another one.
package(snakebite.frontends) enum Qualifiers : ubyte {
    none = 0,
    const_ = 1 << 0,
    shared_ = 1 << 1,
    inout_ = 1 << 2,
    immutable_ = 1 << 3,
}


// What `is()` can ask of a type besides a comparison with another type.
package(snakebite.frontends) enum TypeKeyword : ubyte {
    struct_,
    union_,
    class_,
    interface_,
    enum_,
    function_,
    delegate_,
    return_,
    super_,
    module_,
    package_,
    const_,
    immutable_,
    shared_,
    inout_,
    parameters,
    vector,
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
    concatenate,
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
                         // a part of the name of the module. `small` is 1
                         // for a name that is looked up in what is before it
        parameter,       // the `BasicType`, the index in `names` or `noName`
        block,           // the index in `blocks`
        integer,         // the `BasicType`, the index in `literals`
        boolean,         // 0 or 1
        local,           // the slot of a parameter or a variable
        absent,          // a part that the source leaves out
        break_,
        continue_,
        slot,            // a `SlotUse`, the index in `names`
        null_,
        text,            // a string, character or floating point literal
        dollar,
        obsoleteType,    // `cent` or `ucent`: a keyword that names no type
        typeKeyword,     // the `TypeKeyword`
        templateRecord,  // the index in `templates`
        importedName,    // the slot, the index in `declarations`
        functionLiteral, // the index in `templates`
        foreachForm,     // a `ForeachUse`
        missing,         // the index in `names` of the construct that this
                         // frontend does not have

        // Parents: `operand` is the index after the last descendant. The
        // comment gives the children, and `small`.
        function_,       // basicType, name, parameter..., block
        variable,        // basicType, initializer or absent; the slot
        uninitialized,   // basicType; the slot of a `= void` variable
        compound,        // statement... or declaration...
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
        addressOf,       // expression
        dereference,     // expression
        // A name with `.` before it, which is looked up in the module.
        moduleScope,     // name
        dot,             // type or expression, name
        instance,        // template, argument...
        index,           // type or expression, type or expression
        slice,           // type or expression, first or absent, end or absent
        arrayLiteral,    // expression...
        qualified,       // type; the `Qualifiers`
        pointer,         // type
        typeof_,         // expression
        vector,          // type
        is_,             // type, slot or absent, type or typeKeyword or
                         // absent, templateParameter...; the `Operator`,
                         // `equal` or `none` for an implicit conversion
        traits,          // name, argument...

        // Declarations. In a template, `small` is the slot of the name.
        alias_,          // name, value
        enumConstant,    // type or absent, name, value
        enumType,        // name, type or absent, enumMember...
        enumMember,      // name, value or absent
        aggregate,       // name, typeKeyword, field or missing...
        field,           // type, name
        template_,       // name, templateRecord, templateParameter...,
                         // constraint or absent, type or absent, then the
                         // value or nothing
        templateParameter, // the type of the value or absent, specialisation
                         // or absent, default or absent; a `ParameterUse`
        aliasAssign,     // value; the slot
        staticIf,        // condition, compound, compound or absent
        // The slot is that of the element; the index, if there is one, has
        // the next slot.
        staticForeach,   // foreachForm, sequence, the end of a range or
                         // absent, compound; the slot
        staticAssert,    // condition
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


// The use of a slot of a template: how many templates are between the use and
// the one that has the slot, and the number of the slot.
package(snakebite.frontends) struct SlotUse {
    private enum numSlotBits = 12;
    package(snakebite.frontends) enum maxSlots = 1 << numSlotBits;
    package(snakebite.frontends) enum maxDepth =
        1 << (8 * ushort.sizeof - numSlotBits);

    package(snakebite.frontends) uint depth;
    package(snakebite.frontends) uint slot;

    package(snakebite.frontends) this(in uint depth, in uint slot)
        @safe @nogc nothrow pure
    {
        this.depth = depth;
        this.slot = slot;
    }

    package(snakebite.frontends) this(in Node node) @safe @nogc nothrow pure
    in (node.kind == Node.Kind.slot)
    {
        this(node.small >> numSlotBits, node.small & (maxSlots - 1));
    }

    package(snakebite.frontends) uint packed() const @safe @nogc nothrow pure {
        return depth << numSlotBits | slot;
    }
}


// A parameter of a template or of an `is()`.
package(snakebite.frontends) struct ParameterUse {
    package(snakebite.frontends) enum Kind : ubyte {
        type,
        value,
        alias_,
        sequence,
    }

    package(snakebite.frontends) Kind kind;
    package(snakebite.frontends) uint slot;

    package(snakebite.frontends) this(in Kind kind, in uint slot)
        @safe @nogc nothrow pure
    {
        this.kind = kind;
        this.slot = slot;
    }

    package(snakebite.frontends) this(in Node node) @safe @nogc nothrow pure
    in (node.kind == Node.Kind.templateParameter)
    {
        const use = node.small;
        this(cast(Kind) (use / SlotUse.maxSlots), use % SlotUse.maxSlots);
    }

    package(snakebite.frontends) uint packed() const @safe @nogc nothrow pure {
        return kind * SlotUse.maxSlots + slot;
    }
}


// What a `static foreach` says besides its parts.
package(snakebite.frontends) struct ForeachUse {
    private enum indexBit = 1;
    private enum reverseBit = 2;

    // Whether it declares a name for the index of the element.
    package(snakebite.frontends) bool hasIndex;
    // Whether it goes from the last element to the first one.
    package(snakebite.frontends) bool isReverse;

    package(snakebite.frontends) this(in bool hasIndex, in bool isReverse)
        @safe @nogc nothrow pure
    {
        this.hasIndex = hasIndex;
        this.isReverse = isReverse;
    }

    package(snakebite.frontends) this(in Node node) @safe @nogc nothrow pure
    in (node.kind == Node.Kind.foreachForm)
    {
        this((node.small & indexBit) != 0, (node.small & reverseBit) != 0);
    }

    package(snakebite.frontends) uint packed() const @safe @nogc nothrow pure {
        return (hasIndex ? indexBit : 0) | (isReverse ? reverseBit : 0);
    }
}


// A template declaration, or a function literal, which has a body with
// declarations in the same manner and no parameters. Each name that it
// declares has a slot; the first slots are those of the parameters.
package(snakebite.frontends) struct Template {
    package(snakebite.frontends) enum uint none = uint.max;

    package(snakebite.frontends) enum Form : ubyte {
        // The body is a block.
        block,
        // `enum x(T) = value;`
        constant,
        // `alias x(T) = value;`
        alias_,
    }

    package(snakebite.frontends) Form form;
    package(snakebite.frontends) bool isVariadic;
    // The index in `names`, or `none` for a function literal.
    package uint name;
    // How many templates it is in, and itself.
    package(snakebite.frontends) uint level;
    // The template around it, or `none`.
    package(snakebite.frontends) uint outer = none;
    // The next template with the same name in the same scope, or `none`.
    package(snakebite.frontends) uint nextOverload = none;
    // The first node of the parameters, each of which follows the one before
    // it, and of what follows them.
    package(snakebite.frontends) uint parameters;
    package(snakebite.frontends) uint numParameters;
    package(snakebite.frontends) uint constraint;
    package(snakebite.frontends) uint type;
    package(snakebite.frontends) uint value;
    // The body, of the form `block`.
    package(snakebite.frontends) uint block;
    package(snakebite.frontends) uint numSlots;
    // The slot of the member that has the name of the template, or `none`.
    package(snakebite.frontends) uint eponymousSlot = none;
    // Its names in `templateNames`.
    package uint firstName;
    package uint numNames;
}


// A name that a template declares, and the slot of it.
package struct TemplateName {
    package uint identifier;
    package uint slot;
    package uint level;
}


package(snakebite.frontends) enum Visibility : ubyte {
    public_,
    package_,
    // `package(name)`.
    namedPackage,
    private_,
}


// A declaration of a module that is found by its name.
package(snakebite.frontends) struct Declaration {
    package(snakebite.frontends) enum uint none = uint.max;

    package(snakebite.frontends) Visibility visibility;
    // The index in `names`.
    package(snakebite.frontends) uint name;
    // Where the text of the declaration starts, after its attributes.
    package(snakebite.frontends) uint start;
    // The node, or `none` until something demands the declaration.
    package(snakebite.frontends) uint node = none;
    // The index in `conditions` of the innermost condition, or `none`.
    package(snakebite.frontends) uint condition = none;
    // The next declaration with the same name, or `none`.
    package(snakebite.frontends) uint next = none;
    // For a name that a selective import binds: the index in `imports`, and
    // the index in `names` of the name in the imported module.
    package(snakebite.frontends) uint import_ = none;
    package(snakebite.frontends) uint importedName;
}


// The condition of a `static if` of a module, for one of its branches.
package(snakebite.frontends) struct Condition {
    package(snakebite.frontends) uint start;
    package(snakebite.frontends) bool isElse;
    // The condition around it, or `Declaration.none`.
    package(snakebite.frontends) uint outer = Declaration.none;
    package(snakebite.frontends) uint node = Declaration.none;
}


package(snakebite.frontends) struct Import {
    package(snakebite.frontends) uint start;
    // The parts of the name of the module, in `paths`.
    package(snakebite.frontends) uint firstPart;
    package(snakebite.frontends) uint numParts;
    package(snakebite.frontends) bool isPublic;
    // Whether each public name of the module is visible with no name of the
    // module before it.
    package(snakebite.frontends) bool isOpen;
    package(snakebite.frontends) uint condition = Declaration.none;
}


// A block: the text between a `{` and its `}` at the level of declarations,
// or a full module. The parser reads one when something demands it.
package(snakebite.frontends) struct Block {
    package(snakebite.frontends) enum Kind : ubyte {
        module_,
        functionBody,
        template_,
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
    // The node of the function, or the index in `templates` of the template,
    // that has the block as its body, or `noNode`.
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
    package(snakebite.frontends) Column!Declaration declarations;
    // From the index of a name to its first declaration in the module.
    package(snakebite.frontends) NumberTable members;
    package(snakebite.frontends) Column!Condition conditions;
    package(snakebite.frontends) Column!Import imports;
    // The numbers in `Identifiers` of the parts of the names of the modules
    // that `imports` has.
    package(snakebite.frontends) Column!uint paths;
    package(snakebite.frontends) Column!Template templates;
    package Column!TemplateName templateNames;
    package(snakebite.frontends) Versions versions;
    // Whether the module has a mixin, or a declaration that is repeated: it
    // can declare names that are not in `members`.
    package(snakebite.frontends) bool hasHiddenNames;
    // From the number of an identifier to its index in `names`.
    private NumberTable _nameOf;

    // The representation of `source`, with nothing read. `versions` are the
    // version identifiers of the compile.
    package(snakebite.frontends) this(Source source, Versions versions)
        @safe @nogc nothrow pure
    {
        this.source = source;
        this.versions = versions;
    }

    // Takes the storage for a parse of the full module.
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

    // Adds a declaration of the module, after the ones with the same name.
    package uint declare(Declaration declaration) @safe nothrow pure {
        const index = declarations.put(declaration);
        const first = members.find(declaration.name);
        if (first == NumberTable.none) {
            members.add(declaration.name, index);
            return index;
        }
        uint last = first;
        while (declarations[last].next != Declaration.none)
            last = declarations[last].next;
        declarations[last].next = index;
        return index;
    }

    // The first declaration of the module with the name whose number is
    // `identifier`, or `Declaration.none`.
    package(snakebite.frontends) uint declarationOf(in uint identifier) const
        @safe @nogc nothrow pure
    {
        const name = _nameOf.find(identifier);
        return name == NumberTable.none ? Declaration.none : members.find(name);
    }

    // The numbers of the parts of the name in the import with the index
    // `import_`.
    package(snakebite.frontends) const(uint)[] pathOf(in uint import_) const
        @safe @nogc nothrow pure
    {
        const item = imports[import_];
        return paths.items[item.firstPart .. item.firstPart + item.numParts];
    }

    // The slot that `template_` has for the name whose number is
    // `identifier`, or `Template.none`.
    package(snakebite.frontends) uint slotOf(
        in uint template_, in uint identifier,
    ) const @safe @nogc nothrow pure {
        const record = templates[template_];
        foreach (index; record.firstName .. record.firstName + record.numNames)
            if (templateNames[index].identifier == identifier)
                return templateNames[index].slot;
        return Template.none;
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
