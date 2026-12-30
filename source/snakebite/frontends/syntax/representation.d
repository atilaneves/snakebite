module snakebite.frontends.syntax.representation;


// The representation: what the parser writes of the text of a module and what
// the rules read, so that no text is parsed two times. It has arrays of
// numbers and no pointer from one item to another.
private:


// A function here with `pragma(inline, true)` and no other reason is a short
// read: see `CONTEXT.md`.


import core.stdc.limits: CHAR_BIT;
import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbers:
    AttributeIndex, BlockIndex, ConditionIndex, DeclarationIndex, GroupIndex,
    IdentifierNumber, ImportIndex, LiteralIndex, MemberSlot, NameIndex,
    NodeIndex, Number, StorageBits, StringIndex, TemplateIndex,
    VariableRecordIndex;
import snakebite.frontends.syntax.numbertable: NumberTable;
import snakebite.frontends.syntax.reals: RealBits;
import snakebite.frontends.syntax.sortednames: NamesWith, SortedNames;
import snakebite.frontends.syntax.moduletext: ModuleText, TextPlace;
import snakebite.frontends.syntax.textliterals: StringLiteral;
import snakebite.frontends.syntax.token: Token;
import snakebite.frontends.syntax.versions: Versions;
import snakebite.ffi.argumentplan: Linkage;
import snakebite.start.data: StartRole;
import std.typecons: Nullable;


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
    ifloat_,
    idouble_,
    ireal_,
    cfloat_,
    cdouble_,
    creal_,
    null_,
    noreturn_,
}


// Whether the type is `void`, `bool`, an integer type or a character type.
package(snakebite.frontends) bool isIntegerOrVoid(in BasicType type)
    @safe @nogc nothrow pure
{
    return type <= BasicType.dchar_;
}


// Whether the type is `float`, `double` or `real`.
package(snakebite.frontends) bool isRealFloating(in BasicType type)
    @safe @nogc nothrow pure
{
    return type >= BasicType.float_ && type <= BasicType.real_;
}


// Whether the type is `ifloat`, `idouble` or `ireal`.
package(snakebite.frontends) bool isImaginary(in BasicType type)
    @safe @nogc nothrow pure
{
    return type >= BasicType.ifloat_ && type <= BasicType.ireal_;
}


// Whether the type is `cfloat`, `cdouble` or `creal`.
package(snakebite.frontends) bool isComplex(in BasicType type)
    @safe @nogc nothrow pure
{
    return type >= BasicType.cfloat_ && type <= BasicType.creal_;
}


// Whether the type is imaginary or complex.
package(snakebite.frontends) bool isNonRealFloating(in BasicType type)
    @safe @nogc nothrow pure
{
    return type.isImaginary || type.isComplex;
}


// Whether the type is any floating point type: real, imaginary or complex.
package(snakebite.frontends) bool isFloating(in BasicType type)
    @safe @nogc nothrow pure
{
    return type >= BasicType.float_ && type <= BasicType.creal_;
}


package(snakebite.frontends) bool isNumberOrVoid(in BasicType type)
    @safe @nogc nothrow pure
{
    return type.isIntegerOrVoid || type.isRealFloating;
}


// The qualifiers of a type. `immutable` is never with another one.
package(snakebite.frontends) enum Qualifiers : ubyte {
    none = 0,
    const_ = 1 << 0,
    shared_ = 1 << 1,
    inout_ = 1 << 2,
    immutable_ = 1 << 3,
}


// The member of the enum `To` for the keyword of a declaration of an aggregate
// that `from` is the member for. Each of these enums gives it the same name.
package(snakebite.frontends) To aggregateAs(To, From)(in From from)
    @safe @nogc nothrow pure
{
    import snakebite.failure.report: internalFailure;

    enum isOfAggregate(string name) = name == "struct_" || name == "union_"
        || name == "class_" || name == "interface_";

    final switch (from) {
        static foreach (name; __traits(allMembers, From)) {
            case __traits(getMember, From, name):
                static if (isOfAggregate!name)
                    return __traits(getMember, To, name);
                else
                    internalFailure(name ~ " declares no aggregate");
        }
    }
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
    // `is` and `!is`.
    identical,
    notIdentical,
    concatenate,
    // Of one operand.
    negate,
    plus,
    complement,
}


// The condition of a scope guard statement: how control leaves the scope when
// its statement runs.
package(snakebite.frontends) enum ScopeGuard : ubyte {
    exit,
    success,
    failure,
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
        integer,         // `type`, `literal`
        boolean,         // `truth`
        absent,          // a part that the source leaves out
        break_,
        continue_,
        breakTo,         // `name`: that of a label
        continueTo,      // as `breakTo`
        goto_,           // as `breakTo`
        gotoDefault,
        slot,            // `slotUse`, `name`: a name that a template declares
        plainName,       // `name`: no scope is searched for it, as after a
                         // `.` and in a declaration
        null_,
        floating_,    // a floating point literal
        string_,         // `string_`
        dollar,
        obsoleteType,    // `cent` or `ucent`: a keyword that names no type
        typeKeyword,     // `typeKeyword`
        templateRecord,  // `template_`
        importedName,    // `memberSlot`, `importedDeclaration`
        fullImport,      // `import_`: an import in a template or a function
                         // that binds no single names
        message,         // `pragma(msg, ...);` in a template or a function
        functionLiteral, // `template_`
        foreachForm,     // `foreachUse`
        variableRecord,  // `variableRecord`
        // `name`: a name that a mixin before it, or around it, can declare. The
        // rules look for it when they know what the mixin declares.
        lateName,
        missing,         // `name`: that of the construct that this frontend
                         // does not have

        // Parents. The comment gives the children, or the type below that
        // names them (`Representation.parts`).
        parameter,       // `ParameterParts`; `passedAs`, `memberSlot`
        variable,        // `VariableParts`; `memberSlot`
        uninitialized,   // `VariableParts`: a `= void` variable;
                         // `memberSlot`
        compound,        // statement...
        expression,      // expression
        if_,             // `IfParts`
        while_,          // `WhileParts`
        with_,           // `WithParts`; `memberSlot`: the first one that a
                         // declaration in the body can have
        scopeGuard,      // statement; `guard`
        tryFinally,      // `TryFinallyParts`
        do_,             // `DoParts`
        for_,            // `ForParts`
        switch_,         // `SwitchParts`
        finalSwitch,     // `SwitchParts`
        case_,           // expression..., compound
        caseRange,       // `CaseRangeParts`
        default_,        // compound
        gotoCase,        // expression or absent
        label,           // plainName, statement...
        foreach_,        // `ForeachParts`
        return_,         // expression or absent
        throw_,          // expression
        assert_,         // `AssertParts`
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
        // The callee is absent in `{ a, b }`, the value of a variable whose
        // type is a struct.
        call,            // callee, argument...
        addressOf,       // expression
        dereference,     // expression
        // A name with `.` before it, which is looked up in the module.
        moduleScope,     // plainName
        dot,             // `DotParts`
        instance,        // template, argument...
        index,           // `IndexParts`
        slice,           // `SliceParts`
        arrayLiteral,    // expression...
        namedArgument,   // plainName, expression
        qualified,       // type; `qualifiers`
        pointer,         // type
        functionType,    // type of the result, `parameterType`...;
                         // `functionTypeUse`, `isDelegate`
        parameterType,   // type; `passing`
        typeof_,         // expression
        vector,          // type
        is_,             // `IsParts`, templateParameter...; `operator`,
                         // `equal`, or `none` for an implicit conversion
        traits,          // plainName, argument...
        typeid_,         // type or expression
        new_,            // type, argument...
        fileName,        // `__FILE__`
        lineNumber,      // `__LINE__`
        // `mixin(argument...)` in the place of an expression or a type.
        mixedPart,       // expression...; `hasMixedType`
        super_,          // the `slot` of `this`

        // Declarations. In a template or a function, `memberSlot` is that of
        // the name.
        alias_,          // `AliasParts`
        enumConstant,    // `EnumConstantParts`
        enumType,        // `EnumTypeParts`, enumMember...
        enumMember,      // `EnumMemberParts`
        successor,       // `SuccessorParts`: the value of an enum member that
                         // the source gives none
        aggregate,       // `AggregateParts`
        bases,           // type...; `typeKeyword`
        field,           // `FieldParts`; `memberSlot`
        // A variable that is not in the frame of a function.
        staticVariable,  // `StaticVariableParts`; `memberSlot`
        template_,       // `TemplateParts`, and what `Template` says: a
                         // function is a template too
        templateParameter, // `TemplateParameterParts`; `parameterUse`
        aliasAssign,     // value; `memberSlot`
        staticIf,        // `StaticIfParts`
        // The slot is that of the element; the index, if there is one, has
        // the next slot.
        staticForeach,   // `StaticForeachParts`; `memberSlot`
        staticAssert,    // condition
        // `mixin(argument...);`: the statements or the declarations that the
        // text has. The slot is that of the instance with their names. For the
        // rules, a `static foreach` of the module is one too: its declarations
        // are in the module only after the rules read it. It has a
        // `templateRecord` and no expression.
        expansion,       // expression...; `memberSlot`
        // `mixin name!(argument...) name;`. The last child can be absent.
        templateMixin,   // instance or name, plainName; `memberSlot`
        // An attribute that a source declares itself, after the declaration
        // that has it or before the declarations that have it, or in the node
        // of a parameter or of a member of an enum.
        attribute,       // expression or type...; `attributeForm`
    }

    package(snakebite.frontends) Kind kind;
    // Whether the node or a descendant of it can assign to something. A name
    // can, but for one of a variable: it can mean a function, which the rules
    // find out. The parser knows this when it has read the node, so that a rule
    // reads a node again only when it can.
    package(snakebite.frontends) bool assigns() const
        @safe @nogc nothrow pure
    {
        return (_flags & Flag.assigns) != 0;
    }

    package void assigns(in bool value) @safe @nogc nothrow pure {
        setFlag(Flag.assigns, value);
    }

    // Whether parentheses are around a name, or around what is named through
    // another name: `(a)` or `(a.b)`. For D it can then be a value and not the
    // thing that has the name.
    package(snakebite.frontends) bool isInParentheses() const
        @safe @nogc nothrow pure
    {
        return (_flags & Flag.isInParentheses) != 0;
    }

    package void setInParentheses() @safe @nogc nothrow pure {
        setFlag(Flag.isInParentheses, true);
    }

    // Whether an `enumConstant` is a member of an enum with no name.
    package(snakebite.frontends) bool isMemberOfEnum() const
        @safe @nogc nothrow pure
    in (kind == Kind.enumConstant)
    {
        return (_flags & Flag.isMemberOfEnum) != 0;
    }

    package static Node ofMemberOfEnum() @safe @nogc nothrow pure {
        // `auto`: it gets the flag.
        auto node = Node.ofKind(Kind.enumConstant);
        node.setFlag(Flag.isMemberOfEnum, true);
        return node;
    }

    // Whether a `parameter` or an `enumMember` has an attribute of the source.
    package(snakebite.frontends) bool hasUserAttributes() const
        @safe @nogc nothrow pure
    in (kind == Kind.parameter || kind == Kind.enumMember)
    {
        return (_flags & Flag.hasUserAttributes) != 0;
    }

    package void setUserAttributes() @safe @nogc nothrow pure {
        setFlag(Flag.hasUserAttributes, true);
    }

    private void setFlag(in Flag flag, in bool value) @safe @nogc nothrow pure {
        _flags = cast(ubyte) (value ? _flags | flag : _flags & ~flag);
    }

    private enum Flag : ubyte {
        assigns = 1,
        isInParentheses = 2,
        isMemberOfEnum = 4,
        hasUserAttributes = 8,
    }

    private ubyte _flags;
    // The second value of a node that has two, or the one of a parent.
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
        // `auto`: it gets the flag.
        auto node = Node(Kind.name, /*small*/ 0, name.value);
        node.assigns = true;
        return node;
    }

    package static Node ofLateName(in NameIndex name)
        @safe @nogc nothrow pure
    {
        // `auto`: it gets the flag.
        auto node = Node(Kind.lateName, /*small*/ 0, name.value);
        node.assigns = true;
        return node;
    }

    // A `mixedPart` whose end is not known yet. Its text can be a type if
    // `canBeType` is true.
    package static Node ofMixin(in bool canBeType) @safe @nogc nothrow pure {
        return Node(Kind.mixedPart, canBeType, /*operand*/ 0);
    }

    // Whether the text of the mixin can be a type.
    package bool hasMixedType() const @safe @nogc nothrow pure
    in (kind == Kind.mixedPart)
    {
        return _small != 0;
    }

    package static Node ofInteger(in BasicType type, in LiteralIndex literal)
        @safe @nogc nothrow pure
    {
        return Node(Kind.integer, type, literal.value);
    }

    package static Node ofFloating(in BasicType type, in LiteralIndex literal)
        @safe @nogc nothrow pure
    {
        return Node(Kind.floating_, type, literal.value);
    }

    package static Node ofString(in StringIndex string_)
        @safe @nogc nothrow pure
    {
        return Node(Kind.string_, /*small*/ 0, string_.value);
    }

    package static Node ofBoolean(in bool truth) @safe @nogc nothrow pure {
        return Node(Kind.boolean, /*small*/ 0, truth);
    }

    package static Node ofSlot(in SlotUse use, in NameIndex name)
        @safe @nogc nothrow pure
    {
        // `auto`: it gets the flag.
        auto node = Node(Kind.slot, use.packed, name.value);
        node.assigns = true;
        return node;
    }

    package static Node ofPlainName(in NameIndex name)
        @safe @nogc nothrow pure
    {
        return Node(Kind.plainName, /*small*/ 0, name.value);
    }

    package static Node ofTypeKeyword(in TypeKeyword keyword)
        @safe @nogc nothrow pure
    {
        return Node(Kind.typeKeyword, keyword, /*operand*/ 0);
    }

    package static Node ofRecord(in TemplateIndex template_)
        @safe @nogc nothrow pure
    {
        return Node(Kind.templateRecord, /*small*/ 0, template_.value);
    }

    package static Node ofLiteral(in TemplateIndex template_)
        @safe @nogc nothrow pure
    {
        return Node(Kind.functionLiteral, /*small*/ 0, template_.value);
    }

    package static Node ofImportedName(
        in MemberSlot slot,
        in DeclarationIndex declaration,
    ) @safe @nogc nothrow pure {
        return Node(Kind.importedName, slot.value, declaration.value);
    }

    package static Node ofRecord(in VariableRecordIndex record)
        @safe @nogc nothrow pure
    {
        return Node(Kind.variableRecord, /*small*/ 0, record.value);
    }

    package static Node ofFullImport(in ImportIndex import_)
        @safe @nogc nothrow pure
    {
        return Node(Kind.fullImport, /*small*/ 0, import_.value);
    }

    package static Node ofMessage() @safe @nogc nothrow pure {
        return Node(Kind.message, /*small*/ 0, /*operand*/ 0);
    }

    package(snakebite.frontends) enum AttributeForm : ubyte {
        // The arguments of `@(...)`, or the one of `@a`.
        user,
        // As above, for a parameter, which is outside the function.
        ofParameter,
        // As above, for a member of an enum: dmd reads its arguments but does
        // not run them.
        ofEnumMember,
        // The text in `deprecated(...)`.
        message,
    }

    package static Node ofAttribute(in AttributeForm form)
        @safe @nogc nothrow pure
    {
        return Node(Kind.attribute, form, /*operand*/ 0);
    }

    package(snakebite.frontends) AttributeForm attributeForm() const
        @safe @nogc nothrow pure
    in (kind == Kind.attribute)
    {
        return cast(AttributeForm) _small;
    }

    // `slotsEnd` is the slot after the last one that the loop declares.
    package static Node ofForeach(in ForeachUse use, in uint slotsEnd)
        @safe @nogc nothrow pure
    {
        return Node(Kind.foreachForm, use.packed, slotsEnd);
    }

    // The slot after the last one that the loop declares.
    package(snakebite.frontends) uint slotsEnd() const
        @safe @nogc nothrow pure
    in (kind == Kind.foreachForm)
    {
        return _operand;
    }

    // A jump of `kind` to the label `name`.
    package static Node ofJump(in Kind kind, in NameIndex name)
        @safe @nogc nothrow pure
    {
        return Node(kind, /*small*/ 0, name.value);
    }

    package static Node ofMissing(
        in NameIndex construct,
        in IsSyntaxKnown isSyntaxKnown,
    ) @safe @nogc nothrow pure {
        return Node(Kind.missing, isSyntaxKnown, construct.value);
    }

    // Whether the parser read the text of a `missing` node: then the node
    // counts only when something demands it.
    package(snakebite.frontends) bool isSyntaxKnown() const
        @safe @nogc nothrow pure
    in (kind == Kind.missing)
    {
        return _small == IsSyntaxKnown.yes;
    }

    // A parent whose end is not known yet: the base class and the interfaces of
    // what `keyword` declares.
    package static Node ofBases(in TypeKeyword keyword)
        @safe @nogc nothrow pure
    {
        return Node(Kind.bases, keyword, /*operand*/ 0);
    }

    // A `scopeGuard` whose end is not known yet.
    package static Node ofGuard(in ScopeGuard guard) @safe @nogc nothrow pure {
        return Node(Kind.scopeGuard, guard, /*operand*/ 0);
    }

    // When the statement of the node runs.
    package(snakebite.frontends) ScopeGuard guard() const
        @safe @nogc nothrow pure
    in (kind == Kind.scopeGuard)
    {
        return cast(ScopeGuard) _small;
    }

    // A parent whose end is not known yet.
    package static Node ofQualified(in Qualifiers qualifiers)
        @safe @nogc nothrow pure
    {
        return Node(Kind.qualified, qualifiers, /*operand*/ 0);
    }

    // The bit of a `functionType` for a delegate, after those for its use.
    private enum delegateBit = 1 << FunctionTypeUse.numBits;
    static assert(delegateBit <= typeof(_small).max);

    package static Node ofFunctionType(
        in FunctionTypeUse use,
        in bool isDelegate,
    ) @safe @nogc nothrow pure {
        const bits = use.packed | (isDelegate ? delegateBit : 0);
        return Node(Kind.functionType, bits, /*operand*/ 0);
    }

    package(snakebite.frontends) FunctionTypeUse functionTypeUse() const
        @safe @nogc nothrow pure
    in (kind == Kind.functionType)
    {
        return FunctionTypeUse.unpacked(_small);
    }

    // The function type of a delegate or function pointer with a `ref` result.
    package Node withRefReturn() const @safe @nogc nothrow pure
    in (kind == Kind.functionType)
    {
        // Not `auto`, which keeps the `const` of this node.
        Node node = this;
        node._small |= FunctionTypeUse.refBit;
        return node;
    }

    // Whether the type is the one of a delegate and not of its function.
    package(snakebite.frontends) bool isDelegate() const
        @safe @nogc nothrow pure
    in (kind == Kind.functionType)
    {
        return (_small & delegateBit) != 0;
    }

    package static Node ofParameterType(in Passing passing)
        @safe @nogc nothrow pure
    {
        return Node(Kind.parameterType, passing.packed, /*operand*/ 0);
    }

    package(snakebite.frontends) Passing passing() const
        @safe @nogc nothrow pure
    in (kind == Kind.parameterType)
    {
        return Passing.unpacked(_small);
    }

    // An `index` or a `slice` whose end is not known yet. `isInExpression` says
    // whether D reads it as an expression and never as a type, and
    // `isValueAsked` whether D reads what is in the brackets so.
    package static Node ofBrackets(
        in Kind kind,
        in bool isInExpression,
        in bool isValueAsked,
    ) @safe @nogc nothrow pure
    in (kind == Kind.index || kind == Kind.slice)
    {
        const small = (isInExpression ? inExpressionBit : 0)
            | (isValueAsked ? valueAskedBit : 0);
        return Node(kind, small, /*operand*/ 0);
    }

    private enum inExpressionBit = 1;
    private enum valueAskedBit = 2;

    // A leaf that its kind says all of, or a parent whose end is not known yet
    // (`endAt`).
    package static Node ofKind(
        in Kind kind,
        in Operator operator = Operator.none,
    ) @safe @nogc nothrow pure {
        return Node(kind, operator, /*operand*/ 0);
    }

    // A compound whose first child is the precondition and whose second
    // child is the function body.
    package static Node ofBodyWithPreconditions() @safe @nogc nothrow pure {
        return Node(Kind.compound, preconditionsBit, /*operand*/ 0);
    }

    package(snakebite.frontends) bool hasPreconditions() const
        @safe @nogc nothrow pure
    {
        return kind == Kind.compound && (_small & preconditionsBit) != 0;
    }

    private enum preconditionsBit = 1;

    // Every walk over the nodes asks this for each node: see `answers`.
    pragma(inline, true)
    package(snakebite.frontends) bool isParent() const
        @safe @nogc nothrow pure
    {
        static immutable areParents = answers!isParentKind;
        return areParents[kind];
    }

    // What `question` says for each kind. The compiler makes such a table of a
    // question that the walks ask for each node: a `switch` cost 4% of the
    // instructions of a compile.
    private static bool[Kind.max + 1] answers(alias question)()
        @safe @nogc nothrow pure
    {
        import std.traits: EnumMembers;

        bool[Kind.max + 1] result;
        foreach (kind; EnumMembers!Kind)
            result[kind] = question(kind);
        return result;
    }

    private static bool isParentKind(in Kind kind) @safe @nogc nothrow pure {
        final switch (kind) with (Kind) {
            case basicType, name, integer, boolean, absent, break_, continue_,
                    breakTo, continueTo, goto_, gotoDefault, slot, plainName,
                    null_, floating_, string_, dollar, obsoleteType,
                    typeKeyword, templateRecord, importedName, functionLiteral,
                    foreachForm, variableRecord, missing, fullImport, message,
                    lateName, fileName, lineNumber:
                return false;
            case parameter, variable, uninitialized, compound, expression, if_,
                    while_, with_, do_, for_, switch_, finalSwitch, case_,
                    caseRange, default_, gotoCase, label, foreach_, return_,
                    throw_, assert_, comma, assign, conditional, andAnd, orOr,
                    binary,
                    unary, not, prefixStep, postfixStep, cast_, call, addressOf,
                    dereference, moduleScope, dot, instance, index, slice,
                    arrayLiteral, namedArgument, qualified, pointer,
                    functionType, parameterType, typeof_, vector, is_, traits,
                    alias_, enumConstant, enumType, enumMember, successor,
                    aggregate, attribute, bases, super_, new_, typeid_, field,
                    staticVariable, template_, templateParameter, aliasAssign,
                    staticIf, staticForeach, staticAssert, mixedPart, expansion,
                    templateMixin, scopeGuard, tryFinally:
                return true;
        }
    }

    // Whether the node is a `!`, `&&` or `||`.
    package(snakebite.frontends) bool isLogical() const
        @safe @nogc nothrow pure
    {
        return kind == Kind.not || kind == Kind.andAnd || kind == Kind.orOr;
    }

    // Whether the node itself assigns to its first child.
    package bool isAssignment() const @safe @nogc nothrow pure {
        return kind == Kind.assign || kind == Kind.prefixStep
            || kind == Kind.postfixStep;
    }

    package(snakebite.frontends) BasicType type() const
        @safe @nogc nothrow pure
    in (kind == Kind.basicType || kind == Kind.integer
        || kind == Kind.floating_)
    {
        return cast(BasicType) _small;
    }

    package(snakebite.frontends) Operator operator() const
        @safe @nogc nothrow pure
    in (isParent)
    {
        return cast(Operator) _small;
    }

    // See `ofBrackets`.
    package(snakebite.frontends) bool isInExpression() const
        @safe @nogc nothrow pure
    in (kind == Kind.index || kind == Kind.slice)
    {
        return (_small & inExpressionBit) != 0;
    }

    // See `ofBrackets`.
    package(snakebite.frontends) bool isValueAsked() const
        @safe @nogc nothrow pure
    in (kind == Kind.index || kind == Kind.slice)
    {
        return (_small & valueAskedBit) != 0;
    }

    // For a `typeof` with a name after it, where D reads both as a type.
    package void setInType() @safe @nogc nothrow pure
    in (kind == Kind.typeof_)
    {
        _small = inTypeBit;
    }

    private enum inTypeBit = 1;


    // See `setInType`.
    package(snakebite.frontends) bool isInType() const @safe @nogc nothrow pure
    in (kind == Kind.typeof_)
    {
        return _small == inTypeBit;
    }

    // The operator of an `is()` is after the type in the text.
    package void compareWith(in Operator operator) @safe @nogc nothrow pure
    in (kind == Kind.is_)
    {
        _small = operator;
    }

    pragma(inline, true)
    package(snakebite.frontends) NameIndex name() const @safe @nogc nothrow pure
    in (kind == Kind.name || kind == Kind.slot || kind == Kind.plainName
        || kind == Kind.lateName || kind == Kind.missing
        || kind == Kind.breakTo || kind == Kind.continueTo || kind == Kind.goto_)
    {
        return NameIndex(_operand);
    }

    pragma(inline, true)
    package(snakebite.frontends) SlotUse slotUse() const
        @safe @nogc nothrow pure
    in (kind == Kind.slot)
    {
        return SlotUse.unpacked(_small);
    }

    package(snakebite.frontends) TypeKeyword typeKeyword() const
        @safe @nogc nothrow pure
    in (kind == Kind.typeKeyword || kind == Kind.bases)
    {
        return cast(TypeKeyword) _small;
    }

    package(snakebite.frontends) Qualifiers qualifiers() const
        @safe @nogc nothrow pure
    in (kind == Kind.qualified)
    {
        return cast(Qualifiers) _small;
    }

    pragma(inline, true)
    package(snakebite.frontends) TemplateIndex template_() const
        @safe @nogc nothrow pure
    in (kind == Kind.templateRecord || kind == Kind.functionLiteral)
    {
        return TemplateIndex(_operand);
    }

    package(snakebite.frontends) VariableRecordIndex variableRecord() const
        @safe @nogc nothrow pure
    in (kind == Kind.variableRecord)
    {
        return VariableRecordIndex(_operand);
    }

    package(snakebite.frontends) DeclarationIndex importedDeclaration() const
        @safe @nogc nothrow pure
    in (kind == Kind.importedName)
    {
        return DeclarationIndex(_operand);
    }

    package(snakebite.frontends) ImportIndex import_() const
        @safe @nogc nothrow pure
    in (kind == Kind.fullImport)
    {
        return ImportIndex(_operand);
    }

    package(snakebite.frontends) ForeachUse foreachUse() const
        @safe @nogc nothrow pure
    in (kind == Kind.foreachForm)
    {
        return ForeachUse.unpacked(_small);
    }

    package(snakebite.frontends) ParameterUse parameterUse() const
        @safe @nogc nothrow pure
    in (kind == Kind.templateParameter)
    {
        return ParameterUse.unpacked(_small);
    }

    // The kind and the slot of a parameter are after its type in the text.
    package void parameterUse(in ParameterUse use) @safe @nogc nothrow pure
    in (kind == Kind.templateParameter)
    {
        _small = use.packed;
    }

    // Whether the node is an identifier that names something.
    package(snakebite.frontends) bool isIdentifier() const
        @safe @nogc nothrow pure
    {
        return kind == Kind.name || kind == Kind.slot || kind == Kind.lateName;
    }

    // Whether the node can add declarations to the scope that it is in when the
    // rules come to it.
    package(snakebite.frontends) bool addsNames() const
        @safe @nogc nothrow pure
    {
        return kind == Kind.staticIf || kind == Kind.staticForeach
            || kind == Kind.expansion || kind == Kind.templateMixin;
    }

    // Whether the node is an expression that an operator makes from others and
    // that assigns nothing.
    package(snakebite.frontends) bool isOperator() const
        @safe @nogc nothrow pure
    {
        static immutable areOperators = answers!isOperatorKind;
        return areOperators[kind];
    }

    private static bool isOperatorKind(in Kind kind)
        @safe @nogc nothrow pure
    {
        final switch (kind) with (Kind) {
            case binary, unary, conditional, cast_, andAnd, orOr, not:
                return true;
            case basicType, name, parameter, integer, boolean, absent, break_,
                    continue_, breakTo, continueTo, goto_, gotoDefault, slot,
                    plainName, null_, floating_, string_, dollar, obsoleteType,
                    typeKeyword, templateRecord, importedName, functionLiteral,
                    foreachForm, variableRecord, namedArgument, with_, missing,
                    variable, uninitialized, compound, expression, if_, while_,
                    do_, for_, switch_, finalSwitch, case_, caseRange, default_,
                    gotoCase, label, foreach_, return_, throw_, comma, assign,
                    prefixStep, postfixStep, call, addressOf, dereference,
                    moduleScope, dot, instance, index, slice, arrayLiteral,
                    qualified, pointer, functionType, parameterType, typeof_,
                    vector, is_, traits, alias_, enumConstant, enumType,
                    enumMember, successor, aggregate, bases, super_, new_,
                    typeid_, field, staticVariable, template_,
                    templateParameter, aliasAssign, staticIf, staticForeach,
                    staticAssert, assert_, attribute, fullImport, message,
                    lateName, mixedPart, expansion, templateMixin, fileName,
                    lineNumber, scopeGuard, tryFinally:
                return false;
        }
    }

    // Whether the text can name a type. It can also be a value.
    package(snakebite.frontends) bool canBeType() const
        @safe @nogc nothrow pure
    {
        static immutable canBeTypes = answers!canBeTypeKind;
        return canBeTypes[kind];
    }

    private static bool canBeTypeKind(in Kind kind) @safe @nogc nothrow pure {
        final switch (kind) with (Kind) {
            case name, slot, dot, moduleScope, instance, basicType,
                    obsoleteType, qualified, pointer, typeof_, slice, index,
                    vector, functionType, lateName, mixedPart:
                return true;
            case parameter, integer, boolean, absent, break_, continue_,
                    plainName, null_, floating_, string_, dollar, typeKeyword,
                    templateRecord, importedName, functionLiteral, attribute,
                    fullImport, message, foreachForm, missing, variable,
                    uninitialized, compound, expression, if_, while_, do_, for_,
                    return_, throw_, comma, assign, conditional, andAnd, orOr,
                    binary,
                    unary, not, prefixStep, postfixStep, cast_, call, addressOf,
                    dereference, arrayLiteral, is_, traits, alias_,
                    enumConstant, enumType, enumMember, aggregate, bases,
                    super_, new_, typeid_, field, template_, templateParameter,
                    aliasAssign, staticIf, staticForeach, staticAssert, assert_,
                    with_, namedArgument, breakTo, continueTo, goto_,
                    gotoDefault, variableRecord, switch_, finalSwitch, case_,
                    caseRange, default_, gotoCase, label, foreach_,
                    parameterType, successor, staticVariable, expansion,
                    templateMixin, fileName, lineNumber, scopeGuard, tryFinally:
                return false;
        }
    }

    // What a node is as a condition, or as a part of one.
    package(snakebite.frontends) enum ConditionForm {
        boolean,
        not,
        // `&&` or `||`.
        logical,
        conditional,
        is_,
        mixedPart,
        other,
    }

    pragma(inline, true)
    package(snakebite.frontends) ConditionForm conditionForm() const
        @safe @nogc nothrow pure
    {
        final switch (kind) with (Kind) {
            case boolean:
                return ConditionForm.boolean;
            case not:
                return ConditionForm.not;
            case andAnd, orOr:
                return ConditionForm.logical;
            case conditional:
                return ConditionForm.conditional;
            case is_:
                return ConditionForm.is_;
            case mixedPart:
                return ConditionForm.mixedPart;
            case basicType, name, parameter, integer, absent, break_, continue_,
                    breakTo, continueTo, goto_, gotoDefault, slot, plainName,
                    null_, floating_, string_, dollar, obsoleteType,
                    typeKeyword, templateRecord, importedName, functionLiteral,
                    foreachForm, variableRecord, namedArgument, with_, missing,
                    variable, uninitialized, compound, expression, if_, while_,
                    do_, for_, switch_, finalSwitch, case_, caseRange, default_,
                    gotoCase, label, foreach_, return_, throw_, comma, assign,
                    binary,
                    unary, prefixStep, postfixStep, cast_, call, addressOf,
                    dereference, moduleScope, dot, instance, index, slice,
                    arrayLiteral, qualified, pointer, functionType,
                    parameterType, typeof_, vector, traits, alias_,
                    enumConstant, enumType, enumMember, successor, aggregate,
                    bases, super_, new_, typeid_, field, staticVariable,
                    template_, templateParameter, aliasAssign, staticIf,
                    staticForeach, staticAssert, assert_, attribute, fullImport,
                    message, lateName, expansion, templateMixin, fileName,
                    lineNumber, scopeGuard, tryFinally:
                return ConditionForm.other;
        }
    }

    // How an argument gets to the parameter of a function.
    package(snakebite.frontends) PassedAs passedAs() const
        @safe @nogc nothrow pure
    in (kind == Kind.parameter)
    {
        return PassedAs.unpacked(_small);
    }

    // The slot of the parameter is that of its name.
    package void passedAs(in PassedAs passedAs, in MemberSlot slot)
        @safe @nogc nothrow pure
    in (kind == Kind.parameter)
    {
        _small = cast(ushort) (passedAs.packed | slot.value);
    }

    // The initializer of a variable is after its name in the text.
    package void becomeUninitialized() @safe @nogc nothrow pure
    in (kind == Kind.variable)
    {
        kind = Kind.uninitialized;
    }

    // Whether the node gives a meaning to a slot of the template that it is
    // in.
    package(snakebite.frontends) bool hasMemberSlot() const
        @safe @nogc nothrow pure
    {
        return declaresMember || kind == Kind.aliasAssign
            || kind == Kind.staticForeach || kind == Kind.parameter
            || kind == Kind.variable || kind == Kind.uninitialized
            || kind == Kind.with_ || kind == Kind.expansion
            || kind == Kind.templateMixin;
    }

    // Whether the node declares a name, if it has one, in the block that it is
    // in.
    package(snakebite.frontends) bool declaresName() const
        @safe @nogc nothrow pure
    {
        return declaresMember || kind == Kind.variable
            || kind == Kind.uninitialized || kind == Kind.templateMixin;
    }

    // Whether the node declares a name of the template that it is in. An
    // instance has the name one time.
    package(snakebite.frontends) bool declaresMember() const
        @safe @nogc nothrow pure
    {
        static immutable declareMembers = answers!declaresMemberKind;
        return declareMembers[kind];
    }

    private static bool declaresMemberKind(in Kind kind)
        @safe @nogc nothrow pure
    {
        final switch (kind) with (Kind) {
            case alias_, enumConstant, template_, importedName,
                    aggregate, field, staticVariable, enumType:
                return true;
            case basicType, name, parameter, integer, boolean, absent, break_,
                    continue_, breakTo, continueTo, goto_, gotoDefault, slot,
                    plainName, null_, floating_, string_, dollar, obsoleteType,
                    typeKeyword, templateRecord, functionLiteral, foreachForm,
                    variableRecord, missing, variable, uninitialized, compound,
                    expression, if_, while_, do_, for_, switch_, finalSwitch,
                    case_, caseRange, default_, gotoCase, label, foreach_,
                    return_, throw_, comma, assign, conditional, andAnd, orOr,
                    binary,
                    unary, not, prefixStep, postfixStep, cast_, call, addressOf,
                    dereference, moduleScope, dot, instance, index, slice,
                    arrayLiteral, qualified, pointer, functionType,
                    parameterType, typeof_, vector, is_, traits, enumMember,
                    successor, namedArgument, with_, templateParameter,
                    aliasAssign, staticIf, staticForeach, staticAssert, assert_,
                    attribute, fullImport, message, lateName, mixedPart,
                    expansion, templateMixin, super_, new_, typeid_, bases,
                    fileName, lineNumber, scopeGuard, tryFinally:
                return false;
        }
    }

    // Whether the text says of the member that the node declares that not each
    // module can use it.
    package(snakebite.frontends) bool isPrivate() const
        @safe @nogc nothrow pure
    in (declaresMember)
    {
        return (_small & privateBit) != 0;
    }

    package void becomePrivate() @safe @nogc nothrow pure
    in (declaresMember)
    {
        _small |= privateBit;
    }

    // It is above the bits of a slot.
    private enum ushort privateBit = SlotUse.numSlots;

    pragma(inline, true)
    package(snakebite.frontends) MemberSlot memberSlot() const
        @safe @nogc nothrow pure
    in (hasMemberSlot)
    {
        return MemberSlot(_small % SlotUse.numSlots);
    }

    // The slot of a name is known when the text of the declaration is read.
    package void memberSlot(in MemberSlot slot) @safe @nogc nothrow pure
    in (hasMemberSlot)
    {
        _small = cast(ushort) slot.value;
    }

    // Makes the declaration, which has parameters after its name, one of a
    // template.
    package void becomeTemplate() @safe @nogc nothrow pure
    in (kind == Kind.alias_ || kind == Kind.enumConstant
        || kind == Kind.template_ || kind == Kind.aggregate)
    {
        kind = Kind.template_;
    }

    private StringIndex string_() const @safe @nogc nothrow pure
    in (kind == Kind.string_)
    {
        return StringIndex(_operand);
    }

    private LiteralIndex literal() const @safe @nogc nothrow pure
    in (kind == Kind.integer || kind == Kind.floating_)
    {
        return LiteralIndex(_operand);
    }

    package(snakebite.frontends) bool truth() const @safe @nogc nothrow pure
    in (kind == Kind.boolean)
    {
        return _operand != 0;
    }

    pragma(inline, true)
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


// Whether a node of the kind `kind` can make a pointer or an array type.
package(snakebite.frontends) bool makesContainerType(in Node.Kind kind)
    @safe @nogc nothrow pure
{
    return kind == Node.Kind.pointer || kind == Node.Kind.slice
        || kind == Node.Kind.index;
}


// Each `Parts` structure below names the children of a parent that has a fixed
// number of them, in the order that the nodes have. A child that the source
// leaves out is a node of the kind `absent`.

package(snakebite.frontends) struct ParameterParts {
    package(snakebite.frontends) NodeIndex type;
    package(snakebite.frontends) NodeIndex default_; // can be absent
}


// The type is absent for `auto x = value;`. For `const x = value;` it is a
// `qualified` with an absent child.
package(snakebite.frontends) struct VariableParts {
    package(snakebite.frontends) NodeIndex type;
    package(snakebite.frontends) NodeIndex initializer; // can be absent
}


package(snakebite.frontends) struct IfParts {
    package(snakebite.frontends) NodeIndex condition;
    package(snakebite.frontends) NodeIndex body_;
    package(snakebite.frontends) NodeIndex else_; // can be absent
}


package(snakebite.frontends) struct WithParts {
    // The value or the type whose members the names in the body can be.
    package(snakebite.frontends) NodeIndex subject;
    package(snakebite.frontends) NodeIndex body_;
}


package(snakebite.frontends) struct TryFinallyParts {
    package(snakebite.frontends) NodeIndex body_;
    package(snakebite.frontends) NodeIndex finally_;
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


package(snakebite.frontends) struct SwitchParts {
    package(snakebite.frontends) NodeIndex condition;
    package(snakebite.frontends) NodeIndex body_;
}


package(snakebite.frontends) struct CaseRangeParts {
    package(snakebite.frontends) NodeIndex first;
    package(snakebite.frontends) NodeIndex last;
    package(snakebite.frontends) NodeIndex body_;
}


package(snakebite.frontends) struct ForeachParts {
    package(snakebite.frontends) NodeIndex form; // a `foreachForm`
    // It is a `parameter`, whose type can be absent as that of a variable.
    package(snakebite.frontends) NodeIndex variable;
    // As `variable`, or absent: then `variable` is before it in the text and
    // is the index.
    package(snakebite.frontends) NodeIndex second;
    // What the loop goes over, or the first value of `first .. end`.
    package(snakebite.frontends) NodeIndex subject;
    package(snakebite.frontends) NodeIndex end; // can be absent
    package(snakebite.frontends) NodeIndex body_;
}


package(snakebite.frontends) struct AssertParts {
    package(snakebite.frontends) NodeIndex condition;
    package(snakebite.frontends) NodeIndex message; // can be absent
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


package(snakebite.frontends) struct DotParts {
    package(snakebite.frontends) NodeIndex base;
    package(snakebite.frontends) NodeIndex name;
}


package(snakebite.frontends) struct IndexParts {
    package(snakebite.frontends) NodeIndex base;
    package(snakebite.frontends) NodeIndex index;
}


package(snakebite.frontends) struct SliceParts {
    package(snakebite.frontends) NodeIndex base;
    package(snakebite.frontends) NodeIndex first; // can be absent
    package(snakebite.frontends) NodeIndex end; // can be absent
}


// The pattern is a type, or a `typeKeyword`. The parameters follow it.
package(snakebite.frontends) struct IsParts {
    package(snakebite.frontends) NodeIndex type;
    package(snakebite.frontends) NodeIndex name; // can be absent
    package(snakebite.frontends) NodeIndex pattern; // can be absent
}


package(snakebite.frontends) struct AliasParts {
    package(snakebite.frontends) NodeIndex name;
    package(snakebite.frontends) NodeIndex value;
}


package(snakebite.frontends) struct EnumConstantParts {
    package(snakebite.frontends) NodeIndex type;  // can be absent
    package(snakebite.frontends) NodeIndex name;
    package(snakebite.frontends) NodeIndex value; // absent for the first member
                                                  // of an enum with a type
}


package(snakebite.frontends) struct SuccessorParts {
    package(snakebite.frontends) NodeIndex before; // the member before it
    package(snakebite.frontends) NodeIndex base;   // the type of the values of
                                                   // the enum; can be absent
}


// The members follow the type.
package(snakebite.frontends) struct EnumTypeParts {
    package(snakebite.frontends) NodeIndex name;
    package(snakebite.frontends) NodeIndex type; // can be absent
}


package(snakebite.frontends) struct EnumMemberParts {
    package(snakebite.frontends) NodeIndex name;
    package(snakebite.frontends) NodeIndex value; // can be absent
}


package(snakebite.frontends) struct NamedArgumentParts {
    package(snakebite.frontends) NodeIndex name;
    package(snakebite.frontends) NodeIndex value;
}


// The keyword is a `typeKeyword`, or `bases` for a class or an interface. The
// record is the one of the scope of the members, a `Template` of the form
// `members` or `classMembers`, whose body is `members`. It is absent when a
// struct has only fields and does not use their names.
package(snakebite.frontends) struct AggregateParts {
    package(snakebite.frontends) NodeIndex name;
    package(snakebite.frontends) NodeIndex keyword;
    package(snakebite.frontends) NodeIndex record;
    package(snakebite.frontends) NodeIndex members;
}


package(snakebite.frontends) struct FieldParts {
    package(snakebite.frontends) NodeIndex type;
    package(snakebite.frontends) NodeIndex name;
    package(snakebite.frontends) NodeIndex initializer; // can be absent
}


// The type is as that of `VariableParts`, and the record is a
// `variableRecord`.
package(snakebite.frontends) struct StaticVariableParts {
    package(snakebite.frontends) NodeIndex type;
    package(snakebite.frontends) NodeIndex name;
    package(snakebite.frontends) NodeIndex record;
    package(snakebite.frontends) NodeIndex initializer; // can be absent
}


package(snakebite.frontends) struct TemplateParts {
    package(snakebite.frontends) NodeIndex name;
    package(snakebite.frontends) NodeIndex record;
}


// Only a parameter for a value has a type.
package(snakebite.frontends) struct TemplateParameterParts {
    package(snakebite.frontends) NodeIndex type; // can be absent
    package(snakebite.frontends) NodeIndex specialisation; // can be absent
    package(snakebite.frontends) NodeIndex default_; // can be absent
}


package(snakebite.frontends) struct StaticIfParts {
    package(snakebite.frontends) NodeIndex condition;
    package(snakebite.frontends) NodeIndex body_;
    package(snakebite.frontends) NodeIndex else_; // can be absent
}


// The end is that of a range of numbers.
package(snakebite.frontends) struct StaticForeachParts {
    package(snakebite.frontends) NodeIndex form; // a `foreachForm`
    package(snakebite.frontends) NodeIndex sequence;
    package(snakebite.frontends) NodeIndex end; // can be absent
    package(snakebite.frontends) NodeIndex body_;
}


// The use of a slot of a template.
package(snakebite.frontends) struct SlotUse {
    private enum numSlotBits = 12;
    package enum numSlots = 1 << numSlotBits;
    private enum numDepthBits = CHAR_BIT * ushort.sizeof - numSlotBits;
    package enum maxDepth = (1 << numDepthBits) - 1;

    // How many templates are between the use and the one that has the slot.
    package(snakebite.frontends) uint depth;
    package(snakebite.frontends) MemberSlot slot;

    private static SlotUse unpacked(in ushort bits) @safe @nogc nothrow pure {
        return SlotUse(bits >> numSlotBits, MemberSlot(bits & (numSlots - 1)));
    }

    private uint packed() const @safe @nogc nothrow pure
    in (depth <= maxDepth && slot.value < numSlots)
    {
        return depth << numSlotBits | slot.value;
    }
}


// What a parameter of a template or of an `is()` takes, and the slot that gets
// it.
package(snakebite.frontends) struct ParameterUse {
    package(snakebite.frontends) enum Kind : ubyte {
        type,
        value,
        alias_,
        // `T...`: the rest of the arguments.
        sequence,
    }

    package(snakebite.frontends) Kind kind;
    package(snakebite.frontends) MemberSlot slot;

    private static ParameterUse unpacked(in ushort bits)
        @safe @nogc nothrow pure
    {
        return ParameterUse(
            cast(Kind) (bits / SlotUse.numSlots),
            MemberSlot(bits % SlotUse.numSlots),
        );
    }

    private ushort packed() const @safe @nogc nothrow pure {
        return cast(ushort) (kind * SlotUse.numSlots + slot.value);
    }
}


// How an argument gets to a parameter of a function.
package(snakebite.frontends) struct PassedAs {
    private enum refBit = SlotUse.numSlots;
    private enum autoBit = refBit << 1;
    private enum storageBit = autoBit << 1;

    // Whether the parameter is the argument itself and no copy of it.
    package(snakebite.frontends) bool isRef;
    // Whether it is so only for an argument that has an address: `auto ref`.
    package(snakebite.frontends) bool isAuto;
    // Whether the text says more: see `Representation.storageOf`.
    package(snakebite.frontends) bool hasStorage;

    // Whether the parameter is so for an argument, which has an address when
    // `hasAddress`.
    package(snakebite.frontends) bool isRefFor(in bool hasAddress) const
        @safe @nogc nothrow pure
    {
        return isRef && (!isAuto || hasAddress);
    }

    private static PassedAs unpacked(in ushort bits)
        @safe @nogc nothrow pure
    {
        return PassedAs(
            (bits & refBit) != 0,
            (bits & autoBit) != 0,
            (bits & storageBit) != 0,
        );
    }

    private uint packed() const @safe @nogc nothrow pure {
        return (isRef ? refBit : 0) | (isAuto ? autoBit : 0)
            | (hasStorage ? storageBit : 0);
    }
}


// What the text says of a parameter of a function that few parameters have. It
// is a part of the type of the function. The names are those of D.
package(snakebite.frontends) struct ParameterStorage {
    package(snakebite.frontends) bool isIn;
    // The parameter is the argument itself, as for `ref`, and the function
    // gives it a first value.
    package(snakebite.frontends) bool isOut;
    package(snakebite.frontends) bool isLazy;
    package(snakebite.frontends) bool isScope;
    package(snakebite.frontends) bool isReturn;
    // Whether the text has `return` and then `scope`: the `return` is then of
    // the value and not of the address of the argument.
    package(snakebite.frontends) bool isReturnScope;

    private enum numBits = typeof(this).tupleof.length;

    private static ParameterStorage unpacked(in StorageBits bits)
        @safe @nogc nothrow pure
    {
        ParameterStorage result;
        foreach (i, ref field; result.tupleof)
            field = (bits.value >> i & 1) != 0;
        return result;
    }

    private StorageBits packed() const @safe @nogc nothrow pure {
        uint bits;
        foreach (i, field; this.tupleof)
            bits |= uint(field) << i;
        return StorageBits(bits);
    }
}


// How a type of a function says that an argument is passed. Two types with
// other values here are not the same type.
package(snakebite.frontends) struct Passing {
    private enum refBit = 1 << ParameterStorage.numBits;

    // Whether the function gets the address of the argument.
    package(snakebite.frontends) bool isRef;
    package(snakebite.frontends) ParameterStorage storage;

    package(snakebite.frontends) static Passing of(
        in bool isRef,
        ParameterStorage storage,
    ) @safe @nogc nothrow pure {
        storage.isReturnScope =
            isRef && storage.isScope && storage.isReturnScope;
        return Passing(isRef, storage);
    }

    package(snakebite.frontends) static Passing unpacked(in uint bits)
        @safe @nogc nothrow pure
    {
        const storage = StorageBits(bits & (refBit - 1));
        return Passing(
            (bits & refBit) != 0,
            ParameterStorage.unpacked(storage),
        );
    }

    package(snakebite.frontends) uint packed() const
        @safe @nogc nothrow pure
    {
        return storage.packed.value | (isRef ? refBit : 0);
    }
}


// What a type of a function says besides the types in it. Two types of a
// function with other values here are not the same type.
package(snakebite.frontends) struct FunctionTypeUse {
    package(snakebite.frontends) Linkage linkage;
    // `inferred` also for `@system`: for a type they are the same.
    package(snakebite.frontends) Safety safety;
    package(snakebite.frontends) bool isPure;
    package(snakebite.frontends) bool isNothrow;
    package(snakebite.frontends) bool isNogc;
    // Whether a call gives the place of a value and no copy.
    package(snakebite.frontends) bool isRef;
    package(snakebite.frontends) Template.ExtraArguments extraArguments;
    // Those of the context, for the function of a delegate.
    package(snakebite.frontends) Qualifiers qualifiers;

    private enum pureBit = 1;
    private enum nothrowBit = 2;
    private enum nogcBit = 4;
    private enum refBit = 8;
    private enum safetyShift = 4;
    private enum safetyMask = 3;
    private enum extraShift = 6;
    private enum extraMask = 3;
    private enum linkageShift = 8;
    private enum linkageMask = 7;
    private enum qualifiersShift = 11;
    private enum qualifiersMask = 15;
    private enum numBits = 15;
    static assert(Safety.max <= safetyMask);
    static assert(Template.ExtraArguments.max <= extraMask);
    static assert(Linkage.max <= linkageMask);
    static assert(qualifiersMask << qualifiersShift < 1 << numBits);

    package(snakebite.frontends) static FunctionTypeUse unpacked(in uint bits)
        @safe @nogc nothrow pure
    {
        const FunctionTypeUse result = {
            linkage: cast(Linkage) (bits >> linkageShift & linkageMask),
            safety: cast(Safety) (bits >> safetyShift & safetyMask),
            isPure: (bits & pureBit) != 0,
            isNothrow: (bits & nothrowBit) != 0,
            isNogc: (bits & nogcBit) != 0,
            isRef: (bits & refBit) != 0,
            extraArguments: cast(Template.ExtraArguments)
                (bits >> extraShift & extraMask),
            qualifiers: cast(Qualifiers)
                (bits >> qualifiersShift & qualifiersMask),
        };
        return result;
    }

    package(snakebite.frontends) uint packed() const
        @safe @nogc nothrow pure
    {
        return qualifiers << qualifiersShift | linkage << linkageShift
            | extraArguments << extraShift | safety << safetyShift
            | (isPure ? pureBit : 0) | (isNothrow ? nothrowBit : 0)
            | (isNogc ? nogcBit : 0) | (isRef ? refBit : 0);
    }
}


// The one form of the linkage and safety that the type table stores.
package(snakebite.frontends) FunctionTypeUse normalised(FunctionTypeUse use)
    @safe @nogc nothrow pure
{
    if (use.linkage == Linkage.default_)
        use.linkage = Linkage.d;
    // `extern(System)` is `extern(C)` here.
    if (use.linkage == Linkage.system)
        use.linkage = Linkage.c;
    if (use.safety == Safety.system)
        use.safety = Safety.inferred;
    return use;
}


// What a `foreach` or a `static foreach` says besides its parts.
package(snakebite.frontends) struct ForeachUse {
    private enum indexBit = 1;
    private enum reverseBit = 2;

    // Whether it declares a name for the index of the element.
    package(snakebite.frontends) bool hasIndex;
    // Whether it goes from the last element to the first one.
    package(snakebite.frontends) bool isReverse;

    private static ForeachUse unpacked(in ushort bits)
        @safe @nogc nothrow pure
    {
        return ForeachUse((bits & indexBit) != 0, (bits & reverseBit) != 0);
    }

    private uint packed() const @safe @nogc nothrow pure {
        return (hasIndex ? indexBit : 0) | (isReverse ? reverseBit : 0);
    }
}


// What a function says of the safety of its memory.
package(snakebite.frontends) enum Safety : ubyte {
    // Nothing: D finds it out, or takes the function for a `@system` one.
    inferred,
    // A promise that D checks.
    safe,
    // A promise that D does not check.
    trusted,
    system,
}


// What a variable that is not in the frame of a function says of its storage.
package(snakebite.frontends) struct VariableRecord {
    // Whether all threads have one storage of it, although its type does not
    // say so.
    package(snakebite.frontends) bool isGshared;
    // Whether the source says `static`, there or around it.
    package(snakebite.frontends) bool isStatic;
    // Whether it has `extern` with no language: another object has it.
    package(snakebite.frontends) bool isExtern;
    // Whether it is in a template of a struct with no `static`: dmd first takes
    // it for a field.
    package(snakebite.frontends) bool isLikeField;
    // Whether its value is `void`.
    package(snakebite.frontends) bool isUninitialized;
    // As those of `FunctionAttributes`.
    package(snakebite.frontends) Linkage linkage = Linkage.default_;
    package(snakebite.frontends) NameIndex symbolName;
}


// What a function says of itself before or after its parameters. A variable has
// some of these too.
package(snakebite.frontends) struct FunctionAttributes {
    // Whether a call gives the place of a value and no copy.
    package(snakebite.frontends) bool isRef;
    // With `isRef`, a call gives a place only when the body does. Without it,
    // the function must have no type.
    package(snakebite.frontends) bool isAuto;
    package(snakebite.frontends) Safety safety;
    // Each of these is a promise that D checks.
    package(snakebite.frontends) bool isPure;
    package(snakebite.frontends) bool isNothrow;
    package(snakebite.frontends) bool isNogc;
    // Of a member of a type: the qualifiers of the value that it is called
    // on.
    package(snakebite.frontends) Qualifiers qualifiers;
    // Whether a member of a type is called on no value.
    package(snakebite.frontends) bool isStatic;
    // Of a member of a class, and `isFinal` and `isAbstract` also of a class.
    package(snakebite.frontends) bool isOverride;
    package(snakebite.frontends) bool isFinal;
    package(snakebite.frontends) bool isAbstract;
    // Of a member of a class. It decides also if a derived class can override
    // the member.
    package(snakebite.frontends) Visibility visibility;
    // Whether the type of the function is the one of its result: `@property`.
    package(snakebite.frontends) bool isProperty;
    // Whether the source declares the function only to refuse its use.
    package(snakebite.frontends) bool isDisabled;
    package(snakebite.frontends) bool isLive;
    // Whether an implicit override introduces its own virtual method.
    package(snakebite.frontends) bool isFuture;
    // Whether the text has `__gshared`, which has an effect on a variable
    // only: see `VariableRecord`.
    package(snakebite.frontends) bool isGshared;
    // Whether it has `extern` with no language: another object has the
    // function, whatever the text has as its body.
    package(snakebite.frontends) bool isExtern;
    // `scope` and `return`, as for a parameter: they are for `this`.
    package(snakebite.frontends) bool isScope;
    package(snakebite.frontends) bool isReturn;
    // Whether that is a `return scope`: the result can have the addresses in
    // the object, and not the one of the object.
    package(snakebite.frontends) bool isReturnScope;
    // Whether the C runtime calls the function: before druntime starts, or
    // after it ends. The text around a declaration does not give it these.
    package(snakebite.frontends) bool isCrtConstructor;
    package(snakebite.frontends) bool isCrtDestructor;
    // The calling convention, or `default_` when the text names none: it is
    // that of D then.
    package(snakebite.frontends) Linkage linkage = Linkage.default_;
    // The name that the text gives the symbol of the function, or none.
    package(snakebite.frontends) NameIndex symbolName;
    // The last one of those that the source declares itself, or none: see
    // `UserAttribute`.
    package(snakebite.frontends) AttributeIndex lastUserAttribute;

    // These without those that the source declares itself, which only
    // `__traits(getAttributes)` can see.
    package(snakebite.frontends) FunctionAttributes withoutUserAttributes() const
        @safe @nogc nothrow pure
    {
        // Not `auto`, which is `const` here: it loses them.
        FunctionAttributes result = this;
        result.lastUserAttribute = AttributeIndex.init;
        return result;
    }

    // Whether that name is the one of an operation of the compiler.
    package(snakebite.frontends) bool isIntrinsic;

    // Whether the result can have the address of the object.
    package(snakebite.frontends) bool givesObject() const
        @safe @nogc nothrow pure
    {
        return isReturn && !isReturnScope;
    }

    // Whether the body has to keep something.
    package(snakebite.frontends) bool hasPromise() const
        @safe @nogc nothrow pure
    {
        return safety == Safety.safe || isPure || isNothrow || isNogc;
    }

    // These attributes of a declaration with those that the text around it,
    // `outer`, gives it too. Its own ones count first.
    package FunctionAttributes within(in FunctionAttributes outer) const
        @safe @nogc nothrow pure
    {
        // Not `auto`, which is `const` here: it gets more.
        FunctionAttributes result = this;
        if (safety == Safety.inferred)
            result.safety = outer.safety;
        if (linkage == Linkage.default_)
            result.linkage = outer.linkage;
        result.isPure = isPure || outer.isPure;
        result.isNothrow = isNothrow || outer.isNothrow;
        result.isNogc = isNogc || outer.isNogc;
        result.isStatic = isStatic || outer.isStatic;
        result.isProperty = isProperty || outer.isProperty;
        result.isDisabled = isDisabled || outer.isDisabled;
        result.isLive = isLive || outer.isLive;
        result.isFuture = isFuture || outer.isFuture;
        result.isExtern = isExtern || outer.isExtern;
        result.isOverride = isOverride || outer.isOverride;
        result.isFinal = isFinal || outer.isFinal;
        result.isAbstract = isAbstract || outer.isAbstract;
        // `static` says that each thread has a variable of its own.
        const isOfThread = isStatic || (qualifiers & Qualifiers.shared_);
        result.isGshared = isGshared || (outer.isGshared && !isOfThread);
        result.qualifiers = qualifiersWithin(outer.qualifiers);
        // The first own one has the last outer one before it.
        if (lastUserAttribute.isNone)
            result.lastUserAttribute = outer.lastUserAttribute;
        return result;
    }

    // Whether one of them is for a class or for a member of one.
    package bool isOfClass() const @safe @nogc nothrow pure {
        return isOverride || isFinal || isAbstract;
    }

    private Qualifiers qualifiersWithin(in Qualifiers outer) const
        @safe @nogc nothrow pure
    {
        enum fixed = Qualifiers.const_ | Qualifiers.immutable_;

        // Its own one of `const` and `immutable` takes the place of the other.
        const kept = qualifiers & fixed ? outer & ~fixed : outer;
        const both = cast(Qualifiers) (qualifiers | kept);
        return both & Qualifiers.immutable_ ? Qualifiers.immutable_ : both;
    }

    // Those that the text around a type gives the members of it.
    package FunctionAttributes ofMembers() const @safe @nogc nothrow pure {
        const FunctionAttributes result = {
            safety: safety,
            linkage: linkage,
        };
        return result;
    }
}


// A template declaration, or a function. A function has a body with
// declarations in the same manner. One with no parameters of a template has
// one instance.
package(snakebite.frontends) struct Template {
    package(snakebite.frontends) enum Form : ubyte {
        // The body is a block of declarations.
        block,
        // A function that has parameters of a template.
        functionTemplate,
        function_,
        // A function that is an expression. The parser reads its parameters
        // and its body together.
        literal,
        // `enum x(T) = value;`
        constant,
        // `alias x(T) = value;`
        alias_,
        // `struct x(T) {}` and `union x(T) {}`: the body of the template has
        // the declaration of the type, and the block has the fields.
        struct_,
        union_,
        // The same for `class x(T) : Base {}` and `interface x(T) {}`. The
        // `type` of the template is a `bases` node.
        class_,
        interface_,
        // `mixin template x(T) {}`: each mixin of it is an instance, in the
        // scope where the mixin is.
        mixinTemplate,
        // The text of a `mixin(...);` in a function, or in a block of
        // declarations. It has no parameters, and each mixin of it is an
        // instance.
        mixedStatements,
        mixedDeclarations,
        // The scope of the members of a struct, a union or a class: the body
        // has their declarations. No name refers to it.
        members,
        // The same for a class or an interface. A name in it can be one of a
        // base class.
        classMembers,
    }

    // Whether a call can give a function more arguments than the parameters
    // that have a type and a name.
    package(snakebite.frontends) enum ExtraArguments : ubyte {
        none,
        // `...` alone: the function finds out what it gets.
        untyped,
        // `T[] a...`: the last parameter gets the rest of the arguments.
        typed,
    }

    package(snakebite.frontends) Form form;
    package(snakebite.frontends) bool isVariadic;
    // Of a function that the start of the program calls, or null.
    package(snakebite.frontends) Nullable!StartRole startRole;
    // None for a function literal and for the scope of members.
    package(snakebite.frontends) NameIndex name;
    // Of a function with a name: the node of the name.
    package(snakebite.frontends) NodeIndex nameNode;
    // How many templates it is in, and itself.
    package(snakebite.frontends) uint level;
    // The template around it, or none.
    package(snakebite.frontends) TemplateIndex outer;
    // The next template with the same name in the same scope, or none.
    package(snakebite.frontends) TemplateIndex nextOverload;
    // The node of the first parameter. The others follow it up to
    // `parametersEnd`, and then what is below.
    package(snakebite.frontends) NodeIndex parameters;
    package(snakebite.frontends) NodeIndex parametersEnd;
    package(snakebite.frontends) uint numParameters;
    package(snakebite.frontends) NodeIndex constraint; // can be absent
    // Of the form `constant`, or what a function returns. It can be absent. Of
    // a class, its `bases`.
    package(snakebite.frontends) NodeIndex type;
    // Of a function: the first parameter that a call gives an argument. The
    // others follow it up to `calledWithEnd`.
    package(snakebite.frontends) NodeIndex calledWith;
    package(snakebite.frontends) NodeIndex calledWithEnd;
    package(snakebite.frontends) uint numCalledWith;
    package(snakebite.frontends) ExtraArguments extraArguments;
    // Of a function. For another form, what the text around it gives the
    // functions in it.
    package(snakebite.frontends) FunctionAttributes attributes;
    // The slot of `this`, for a function that is called on a value, or none.
    package(snakebite.frontends) MemberSlot thisSlot;
    // Of the forms `constant` and `alias_`.
    package(snakebite.frontends) NodeIndex value;
    // Of the form `block`, of a struct, a union or a class, or the body of a
    // function. None for a function with no body.
    package(snakebite.frontends) BlockIndex block;
    package(snakebite.frontends) uint numSlots;
    // Whether the text of the block, which is none of a function, declares a
    // name two times. An instance can still be without one of them.
    package bool declaresTwice;
    // Whether the rules for the members of that block do not see each second
    // declaration: it has a variable or a mixin with a name, or it declares a
    // name first in a `static if` and then outside it.
    package bool canHideRepeat;

    // Whether the block can have a second declaration that the rules for the
    // members do not see.
    package(snakebite.frontends) bool hasHiddenRepeat() const
        @safe @nogc nothrow pure
    {
        return declaresTwice && canHideRepeat;
    }
    // The slot of the member that has the name of the template, or none.
    package(snakebite.frontends) MemberSlot eponymousSlot;
    // The value of the member that has the name of the template, when it is
    // only another name of the one parameter, as in
    // `template A(T) { alias A = T; }`, or none.
    package(snakebite.frontends) NodeIndex argumentAlias;
    // Its names in `Representation`.
    private uint _firstName;
    private uint _numNames;

    // Whether `slot`, one of a function, is the one of a parameter or of
    // `this`.
    package(snakebite.frontends) bool isBeforeBody(in MemberSlot slot) const
        @safe @nogc nothrow pure
    {
        const hasThis = !thisSlot.isNone;
        return slot.value < numParameters + hasThis + numCalledWith;
    }

    package(snakebite.frontends) bool isAggregate() const
        @safe @nogc nothrow pure
    {
        return form == Form.struct_ || form == Form.union_
            || isClassOrInterface;
    }

    // Whether its instances are classes or interfaces.
    package(snakebite.frontends) bool isClassOrInterface() const
        @safe @nogc nothrow pure
    {
        return form == Form.class_ || form == Form.interface_;
    }

    // Whether it is the scope of the members of a type.
    package(snakebite.frontends) bool hasMembers() const
        @safe @nogc nothrow pure
    {
        return form == Form.members || form == Form.classMembers;
    }

    // Whether it is the scope of the members of a class or an interface.
    package(snakebite.frontends) bool hasClassMembers() const
        @safe @nogc nothrow pure
    {
        return form == Form.classMembers;
    }

    package(snakebite.frontends) bool isFunction() const
        @safe @nogc nothrow pure
    {
        return form == Form.functionTemplate || form == Form.function_
            || form == Form.literal || form == Form.mixedStatements;
    }

    // Whether it is the text of a mixin.
    package(snakebite.frontends) bool isMixedText() const
        @safe @nogc nothrow pure
    {
        return form == Form.mixedStatements || form == Form.mixedDeclarations;
    }
}


// A name that a template declares, and the slot of it.
package(snakebite.frontends) struct TemplateName {
    package(snakebite.frontends) enum Kind : ubyte {
        // A parameter of the template.
        parameter,
        // An `is()` declares it: another one can declare it again.
        matched,
        // It is in a branch of a `static if`, so the other branch can declare
        // it too.
        conditional,
        // A variable or a parameter of the function, in each instance.
        variable,
        // A member of an enum with no name. In a block of a function, D lets it
        // hide a name of a block around it.
        enumMember,
        // DMD counts this declaration to give local symbols distinct names.
        numbered,
        // The sequence determines how many declarations DMD counts.
        loopVariable,
        other,
    }

    // None for a parameter with no name, and for a mixin with no name.
    package(snakebite.frontends) IdentifierNumber identifier;
    package(snakebite.frontends) MemberSlot slot;
    // The level of the template.
    package(snakebite.frontends) uint level;
    package(snakebite.frontends) Kind kind;
    // Whether the slot is that of a mixin, which can declare names.
    package(snakebite.frontends) bool isMixin;
    // The part of the text that can use the name: from the byte `start` up to
    // the byte `end`.
    package(snakebite.frontends) uint start;
    package(snakebite.frontends) uint end = noEnd;
    // The byte of the last declaration of the name in the text of the template,
    // or of the end of the `static foreach` that this is in: another element
    // of the loop can declare the name again.
    package(snakebite.frontends) uint last;
    // Whether another module cannot use it as a member of an instance.
    package(snakebite.frontends) bool isPrivate;
    // Whether D may not have the name yet when it reads the text that sees it,
    // and only the rules know: the text can be before the declaration in a
    // `static if`, or D can need the member of a struct that has the text
    // before it comes to the `static if`.
    package bool isAhead;

    // Whether the text at the byte `position` is after the declaration and can
    // use the name.
    package(snakebite.frontends) bool isVisibleAt(in uint position) const
        @safe @nogc nothrow pure
    {
        return start <= position && position < end;
    }

    // Whether this declaration follows `other` in the same block.
    package(snakebite.frontends) bool isLaterIn(in TemplateName other) const
        @safe @nogc nothrow pure
    {
        return start > other.start && end == other.end;
    }

    // Whether D can come to a declaration of the name after the text at the
    // byte `position`.
    package(snakebite.frontends) bool isDeclaredAfter(in uint position) const
        @safe @nogc nothrow pure
    {
        return last > position;
    }

    package(snakebite.frontends) bool isParameter() const
        @safe @nogc nothrow pure
    {
        return kind == Kind.parameter;
    }

    // Whether the text after the template's own text sees the name.
    package(snakebite.frontends) bool isVisibleAfter() const
        @safe @nogc nothrow pure
    {
        return end == noEnd;
    }

    // Whether a mixin of the template gives the name to the scope that it is
    // in.
    package(snakebite.frontends) bool isGivenByMixin() const
        @safe @nogc nothrow pure
    {
        return !identifier.isNone && !isParameter && isVisibleAfter;
    }

    // Whether the text after the template's own text sees the name, and it is
    // `identifier`.
    package(snakebite.frontends) bool isVisibleAs(
        in IdentifierNumber identifier,
    ) const @safe @nogc nothrow pure {
        return this.identifier == identifier && isVisibleAfter;
    }
}


// The end of the part of a text that can use a name when all of the text after
// the declaration can.
package(snakebite.frontends) enum uint noEnd = uint.max;


// Which modules see a declaration.
package(snakebite.frontends) struct Visibility {
    package(snakebite.frontends) enum Kind : ubyte {
        public_,
        package_,
        // `package(name)`.
        namedPackage,
        private_,
        // For a declaration of a module as `private_`. But a module that
        // imports the module also searches what the module imports with it.
        protected_,
    }

    package(snakebite.frontends) enum public_ = Visibility(Kind.public_);
    package(snakebite.frontends) enum package_ = Visibility(Kind.package_);
    package(snakebite.frontends) enum private_ = Visibility(Kind.private_);
    package(snakebite.frontends) enum protected_ = Visibility(Kind.protected_);

    package(snakebite.frontends) Kind kind;
    // Of `package(name)`. The package is one around the module, so the number
    // of the parts of its name says which one.
    package(snakebite.frontends) ubyte numNameParts;
}


// An attribute that a source declares itself, such as `@a` or `@(b, 2)`, or the
// message of a `deprecated`.
package(snakebite.frontends) struct UserAttribute {
    // An `attribute`.
    package(snakebite.frontends) NodeIndex node;
    // The one before it for the same declaration, which can be around the
    // declaration, or none.
    package(snakebite.frontends) AttributeIndex before;
    // The template that has the text of it, or none.
    package(snakebite.frontends) TemplateIndex template_;
    // The innermost condition of the module around it, or none.
    package(snakebite.frontends) ConditionIndex condition;
}


// A declaration with an attribute of the source.
private struct Attributed {
    private NodeIndex _node;
    private AttributeIndex _last;
}


// A declaration of a module that is found by its name.
package(snakebite.frontends) struct Declaration {
    package(snakebite.frontends) Visibility visibility;
    package(snakebite.frontends) NameIndex name;
    // Where the text of the declaration starts: after its attributes, but for
    // a function at the first one.
    package(snakebite.frontends) uint start;
    // The attributes with a `:` or with a `{}` that apply to it too, or none.
    package(snakebite.frontends) GroupIndex group;
    // None until something demands the declaration.
    package(snakebite.frontends) NodeIndex node;
    // The innermost condition around it, or none.
    package(snakebite.frontends) ConditionIndex condition;
    // The next declaration with the same name, or none.
    package(snakebite.frontends) DeclarationIndex next;
    // For a name that an import binds: the import, and the name in the
    // imported module, which is none for the `a` of `import a = b;`. None for
    // another declaration.
    package(snakebite.frontends) ImportIndex import_;
    package(snakebite.frontends) NameIndex importedName;
    // Whether the declaration is in a template or a function, not in the
    // module.
    package(snakebite.frontends) bool isLocal;
}


// Attributes that the text gives to more than one declaration of a module, with
// a `:` or with a `{}`.
package struct AttributeGroup {
    // Where the text of the first attribute starts.
    package uint start;
    // The one around it, or the one before it that applies too, or none.
    package GroupIndex outer;
    // The attributes with those of `outer`, or null until a use of a
    // declaration asks for them.
    package Nullable!FunctionAttributes attributes;
}


// The condition of a `static if` or a `version` of a module, for one of its
// branches.
package(snakebite.frontends) struct Condition {
    // Whether the module has the declarations in the branch.
    package(snakebite.frontends) enum State : ubyte {
        // The first use of one of them asks for the condition.
        unknown,
        // The rules did not come to the condition: the module does not have
        // them yet.
        waiting,
        // The rules read the condition now.
        inProgress,
        left,
        taken,
    }

    package(snakebite.frontends) uint start;
    package(snakebite.frontends) bool isElse;
    package(snakebite.frontends) State state;
    // The condition around it, or none.
    package(snakebite.frontends) ConditionIndex outer;
    // None until something demands the condition.
    package(snakebite.frontends) NodeIndex node;
    // The first declaration in the branch, and the one after the last one. Not
    // known for a module that was skimmed.
    private DeclarationIndex _firstDeclaration;
    private DeclarationIndex _declarationsEnd;
}


package(snakebite.frontends) struct Import {
    package(snakebite.frontends) uint start;
    package(snakebite.frontends) bool isPublic;
    // Whether each public name of the module is visible with no name of the
    // module before it.
    package(snakebite.frontends) bool isOpen;
    // Whether the source can use the module with its full name: neither
    // `import a = b;` nor `import a : b;`.
    package(snakebite.frontends) bool namesModule;
    // Whether the source gives the module another name: `import a = b;`.
    package bool isRenamed;
    // Whether the source names what it takes of the module: `import a : b;`.
    package(snakebite.frontends) bool isSelective;
    // Whether it is in a template. dmd looks for the module only when an
    // instance needs it.
    package(snakebite.frontends) bool isLocal;
    // The byte at the end of the block of a function that has it, or 0 when no
    // function has it: the text from the import up to there can use the public
    // names of the module.
    package uint blockEnd;
    // The innermost condition around it, or none.
    package(snakebite.frontends) ConditionIndex condition;
    // The parts of the name of the module, in `Representation`.
    package uint firstPart;
    package uint numParts;
    // The next import that names a module with the same first part, or none.
    package(snakebite.frontends) ImportIndex next;

    // Whether it is in a block of a function, and not in a part of the block
    // that an instance can be without.
    package(snakebite.frontends) bool isInFunction() const
        @safe @nogc nothrow pure
    {
        return blockEnd != 0;
    }

    package(snakebite.frontends) bool isVisibleAt(in uint position) const
        @safe @nogc nothrow pure
    {
        return position >= start && position < blockEnd;
    }
}


// The body of a function or the block of a template. The parser reads one when
// something demands it.
package(snakebite.frontends) struct Block {
    // The byte after its `{`, the first `in` of its preconditions, or the
    // first byte of a function literal.
    package(snakebite.frontends) uint textStart;
    // None until the block is parsed.
    package(snakebite.frontends) NodeIndex firstNode;
}


// A string literal of the source.
private struct String {
    // Where its text is in the texts of all of them.
    private uint start;
    private uint length;
    // The type of its characters when a letter after it names one, or `void`.
    private BasicType postfix;
}


package enum IsSyntaxKnown : ubyte {
    no,
    yes,
}


// A place between the parts of a representation. What two of them have between
// them is what a parse added.
package(snakebite.frontends) struct Extent {
    @safe @nogc nothrow pure:

    private TemplateIndex _template = TemplateIndex(0);
    private NodeIndex _node = NodeIndex(0);
    private DeclarationIndex _declaration = DeclarationIndex(0);
    private ImportIndex _import = ImportIndex(0);
    private AttributeIndex _attribute = AttributeIndex(0);
    private ConditionIndex _condition = ConditionIndex(0);

    // The first node after the place.
    package NodeIndex node() const {
        return _node;
    }

    package(snakebite.frontends) auto templatesTo(in Extent end) const {
        return indices(_template, end._template);
    }

    package(snakebite.frontends) auto nodesTo(in Extent end) const {
        return indices(_node, end._node);
    }

    package(snakebite.frontends) auto declarationsTo(in Extent end) const {
        return indices(_declaration, end._declaration);
    }

    package(snakebite.frontends) auto importsTo(in Extent end) const {
        return indices(_import, end._import);
    }

    package(snakebite.frontends) auto attributesTo(in Extent end) const {
        return indices(_attribute, end._attribute);
    }

    package(snakebite.frontends) auto conditionsTo(in Extent end) const {
        return indices(_condition, end._condition);
    }

    private static auto indices(Index)(in Index first, in Index end) {
        import std.algorithm.iteration: map;
        import std.range: iota;

        return iota(first.value, end.value).map!(value => Index(value));
    }
}


private alias IndexedIndex = Number!"indexed names";


// The names of a template that has many.
private struct IndexedNames {
    // The place of the first one: see `Template._firstName`.
    private uint _firstName = uint.max;
    private SortedNames _names;
}


package(snakebite.frontends) struct Representation {
    package(snakebite.frontends) ModuleText source;
    private Column!(Node, NodeIndex) _nodes;
    // The byte offset of the first token of each node. Only a message reads
    // it, so it is not in `Node`.
    private Column!(uint, NodeIndex) _positions;
    private Column!(IdentifierNumber, NameIndex) _names;
    private Column!(ulong, LiteralIndex) _literals;
    private Column!(String, StringIndex) _strings;
    // The texts of the string literals, one after the other.
    private Column!char _text;
    private Column!(Block, BlockIndex) _blocks;
    private Column!(Declaration, DeclarationIndex) _declarations;
    private Column!(UserAttribute, AttributeIndex) _userAttributes;
    // The declarations with such an attribute, but functions and templates, in
    // the order of the nodes.
    private Column!Attributed _attributed;
    // See `setMixedVisibility`. A module has few of them.
    private Visibility[NodeIndex] _mixedVisibilities;
    // The first declaration of the module with each name.
    private NumberTable!(NameIndex, DeclarationIndex) _members;
    private NumberTable!(IdentifierNumber, NameIndex) _nameOf;
    private Column!(Condition, ConditionIndex) _conditions;
    private Column!(AttributeGroup, GroupIndex) _groups;
    private NumberTable!(NodeIndex, StorageBits) _storages;
    private Column!(VariableRecord, VariableRecordIndex) _variables;
    private Column!(Import, ImportIndex) _imports;
    // The open imports in the blocks of functions.
    private Column!ImportIndex _functionImports;
    // An inner one is after each one around it.
    // For the first part of the name of a module, the last import in the text
    // that gives it to the module: see `Import.namesModule`.
    private NumberTable!(IdentifierNumber, ImportIndex) _lastImportOf;
    // The parts of the name of the module, and then of the names of the modules
    // that `_imports` has.
    private Column!IdentifierNumber _paths;
    private uint _numNameParts;
    private Column!(Template, TemplateIndex) _templates;
    // The names that the templates declare.
    private Column!TemplateName _templateNames;
    // Of the templates with many names, the ones in which something searched.
    private Column!(IndexedNames, IndexedIndex) _indexedNames;
    private NumberTable!(TemplateIndex, IndexedIndex) _indexedOf;
    private Versions _versions;
    // Where each line starts, or nothing before something asks for a place.
    private Column!uint _lineStarts;
    // Whether the module has a mixin, or a declaration that is repeated: it
    // can declare names that nothing here has.
    package(snakebite.frontends) bool hasHiddenNames;
    // How many parts of the module can declare names and still wait: the rules
    // did not come to them.
    private uint[Waiting.max + 1] _numWaiting;

    // The representation of `source`, with nothing read. `versions` are the
    // version identifiers of the compile.
    package(snakebite.frontends) this(ModuleText source, Versions versions)
        @safe @nogc nothrow pure
    {
        this.source = source;
        _versions = versions;
    }

    // A part of the module that can declare names.
    package(snakebite.frontends) enum Waiting : ubyte {
        mixin_,
        staticIf,
        staticForeach,
    }

    // A part of the module waits for the rules.
    package(snakebite.frontends) void startWaiting(in Waiting part)
        @safe @nogc nothrow pure
    {
        ++_numWaiting[part];
    }

    // The rules came to one.
    package(snakebite.frontends) void endWaiting(in Waiting part)
        @safe @nogc nothrow pure
    {
        --_numWaiting[part];
    }

    // Whether a part of the module that can declare names waits.
    package(snakebite.frontends) bool isWaiting() const
        @safe @nogc nothrow pure
    {
        return _numWaiting != _numWaiting.init;
    }

    package(snakebite.frontends) bool hasWaitingMixin() const
        @safe @nogc nothrow pure
    {
        return _numWaiting[Waiting.mixin_] != 0;
    }

    // Whether a part of the module that waits can give it names for other
    // modules that nothing here has.
    package(snakebite.frontends) bool canGetHiddenNames() const
        @safe @nogc nothrow pure
    {
        import std.algorithm.searching: any;

        return hasWaitingMixin || _numWaiting[Waiting.staticForeach] != 0
            || (_numWaiting[Waiting.staticIf] != 0 && _imports.items
                .any!(import_ => import_.isOpen && import_.isPublic
                    && !import_.isLocal && !import_.condition.isNone
                    && _conditions[import_.condition].state
                        == Condition.State.waiting));
    }

    // Adds the text of the mixin at the node `place`. Returns its first byte.
    package uint addMixedText(in char[] text, in NodeIndex place)
        @safe nothrow pure
    {
        return source.addMixed(text, positionOf(place));
    }

    package(snakebite.frontends) string text() const
        @safe @nogc nothrow pure
    {
        return source.text;
    }

    package(snakebite.frontends) string fileName() const
        @safe @nogc nothrow pure
    {
        return source.fileName;
    }

    // The place of the byte at `position` as dmd counts it. The first use finds
    // where each line starts.
    package(snakebite.frontends) TextPlace placeOf(in uint position)
        @safe nothrow pure
    {
        import std.range: assumeSorted;

        if (source.isMixed(position))
            return source.placeOf(position);
        if (_lineStarts.length == 0)
            readLines;
        const starts = _lineStarts.items;
        const line = starts.length
            - starts.assumeSorted.upperBound(position).length;
        return TextPlace(line, position - starts[line - 1] + 1);
    }

    private void readLines() @safe nothrow pure {
        import snakebite.frontends.syntax.lineends: eachLineStart;

        text.eachLineStart!(start => _lineStarts.put(cast(uint) start));
    }

    // The source has `version = identifier;` or `debug = identifier;`.
    package Versions.Definition defineVersion(
        in Versions.Kind kind,
        in IdentifierNumber identifier,
    ) @safe nothrow pure {
        return _versions.define(kind, identifier);
    }

    package bool hasVersion(
        in Versions.Kind kind,
        in IdentifierNumber identifier,
    ) const @safe @nogc nothrow pure {
        return _versions.has(kind, identifier);
    }

    // See `Versions.useAbsent`.
    package void useAbsentVersion(
        in Versions.Kind kind,
        in IdentifierNumber identifier,
        in bool isReadLater,
    ) @safe nothrow pure {
        _versions.useAbsent(kind, identifier, isReadLater);
    }

    // Whether the source of a `debug` with no identifier is in the program.
    package bool isDebug() const @safe @nogc nothrow pure {
        return _versions.isDebug;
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

    // The name `identifier` of the module, which gets it when it is new. The
    // number of no identifier, which the parser has after an error in the
    // source, gives the number of no name.
    package(snakebite.frontends) NameIndex nameOf(
        in IdentifierNumber identifier,
    ) @safe nothrow pure {
        if (identifier.isNone)
            return NameIndex.init;
        const known = _nameOf.find(identifier);
        if (!known.isNone)
            return known;
        const name = _names.put(identifier);
        _nameOf.add(identifier, name);
        return name;
    }

    pragma(inline, true)
    package(snakebite.frontends) IdentifierNumber identifierOf(
        in NameIndex name,
    ) const @safe @nogc nothrow pure {
        return _names[name];
    }

    // Adds a declaration that the module does not have by its name: a template
    // has it.
    package DeclarationIndex addDeclaration(in Declaration declaration)
        @safe nothrow pure
    {
        return _declarations.put(declaration);
    }

    // Adds a declaration of the module, after the ones with the same name.
    package void declare(in Declaration declaration) @safe nothrow pure {
        const index = addDeclaration(declaration);
        const first = _members.find(declaration.name);
        if (first.isNone)
            return _members.add(declaration.name, index);
        // Not `auto`, which is `const` here: it goes to the last one.
        DeclarationIndex last = first;
        while (!_declarations[last].next.isNone)
            last = _declarations[last].next;
        _declarations[last].next = index;
    }

    // The first declaration of `name` in the module, or none. The module does
    // not have each declaration that has a condition.
    package(snakebite.frontends) DeclarationIndex declarationOf(
        in NameIndex name,
    ) const @safe @nogc nothrow pure {
        return _members.find(name);
    }

    package(snakebite.frontends) DeclarationIndex declarationOf(
        in IdentifierNumber identifier,
    ) const @safe @nogc nothrow pure {
        const name = _nameOf.find(identifier);
        return name.isNone ? DeclarationIndex.init : declarationOf(name);
    }

    package(snakebite.frontends) Declaration declaration(
        in DeclarationIndex index,
    ) const @safe @nogc nothrow pure {
        return _declarations[index];
    }

    // The index that the next declaration gets.
    package DeclarationIndex nextDeclaration() const @safe @nogc nothrow pure {
        return _declarations.next;
    }

    // Records that the declaration `index` is parsed: its node is `node`.
    package void setNode(in DeclarationIndex index, in NodeIndex node)
        @safe @nogc nothrow pure
    {
        _declarations[index].node = node;
    }

    package GroupIndex addGroup(in AttributeGroup group) @safe nothrow pure {
        return _groups.put(group);
    }

    package AttributeGroup group(in GroupIndex index) const
        @safe @nogc nothrow pure
    {
        return _groups[index];
    }

    // Records the attributes of the group `index`.
    package void setAttributes(
        in GroupIndex index,
        in FunctionAttributes attributes,
    ) @safe @nogc nothrow pure {
        _groups[index].attributes = attributes;
    }

    // What the text says of the parameter at `node` besides `Node.passedAs`.
    pragma(inline, true)
    package(snakebite.frontends) ParameterStorage storageOf(
        in NodeIndex node,
    ) const @safe @nogc nothrow pure {
        return _nodes[node].passedAs.hasStorage
            ? ParameterStorage.unpacked(_storages.find(node))
            : ParameterStorage.init;
    }

    package void setStorage(in NodeIndex node, in ParameterStorage storage)
        @safe nothrow pure
    {
        _storages.add(node, storage.packed);
    }

    package ConditionIndex addCondition(in Condition condition)
        @safe nothrow pure
    {
        return _conditions.put(condition);
    }

    // The declarations of the module from now on are in the branch of the
    // condition `index`, up to `endBranch`.
    package void startBranch(in ConditionIndex index) @safe @nogc nothrow pure {
        _conditions[index]._firstDeclaration = nextDeclaration;
    }

    package void endBranch(in ConditionIndex index) @safe @nogc nothrow pure {
        _conditions[index]._declarationsEnd = nextDeclaration;
    }

    // The condition of the first branch of the `static if` at `staticIf`, one
    // of a module that was parsed. The one after it is that of the `else`.
    package(snakebite.frontends) ConditionIndex conditionAt(
        in NodeIndex staticIf,
    ) const @safe @nogc nothrow pure {
        import std.algorithm.iteration: map;
        import std.range: assumeSorted;

        // `auto`: such a range has no length when it is `const`.
        auto before = _conditions.items
            .map!(condition => condition.node.value)
            .assumeSorted
            .lowerBound(firstChild(staticIf).value);
        return ConditionIndex(cast(uint) before.length);
    }

    // The statement that contains this condition of a parsed module.
    package(snakebite.frontends) NodeIndex conditional(in ConditionIndex index) const
        @safe @nogc nothrow pure
    {
        const condition = _conditions[index].node;
        enum parentDistance = 1;
        return NodeIndex(condition.value - parentDistance);
    }

    // Records what the first pass knows of a branch.
    package(snakebite.frontends) void setState(
        in ConditionIndex index,
        in Condition.State state,
    ) @safe @nogc nothrow pure {
        _conditions[index].state = state;
    }

    // The declarations in the branch of `index`, but not the ones that have a
    // condition inside it.
    package(snakebite.frontends) OwnDeclarations ownDeclarations(
        in ConditionIndex index,
    ) const return @safe @nogc nothrow pure {
        const branch = _conditions[index];
        // `auto`: a range.
        auto result = OwnDeclarations(
            &this,
            index,
            branch._firstDeclaration,
            branch._declarationsEnd,
        );
        result.goToOwn;
        return result;
    }

    // Records that the condition `index` is parsed: its node is `node`.
    package void setNode(in ConditionIndex index, in NodeIndex node)
        @safe @nogc nothrow pure
    {
        _conditions[index].node = node;
    }

    package(snakebite.frontends) Condition condition(in ConditionIndex index)
        const @safe @nogc nothrow pure
    {
        return _conditions[index];
    }

    package VariableRecordIndex addVariable(in VariableRecord record)
        @safe nothrow pure
    {
        return _variables.put(record);
    }

    // The record of the variable whose `variableRecord` is at `node`.
    package(snakebite.frontends) VariableRecord variableAt(in NodeIndex node)
        const @safe @nogc nothrow pure
    {
        return _variables[_nodes[node].variableRecord];
    }

    // The value of the variable whose `variableRecord` is at `node` is `void`.
    package void setUninitialized(in NodeIndex node)
        @safe @nogc nothrow pure
    {
        _variables[_nodes[node].variableRecord].isUninitialized = true;
    }

    package ImportIndex addImport(Import import_) @safe nothrow pure {
        if (!import_.namesModule || import_.isLocal)
            return _imports.put(import_);
        const first = _paths[import_.firstPart];
        import_.next = _lastImportOf.find(first);
        const index = _imports.put(import_);
        _lastImportOf.set(first, index);
        return index;
    }

    // Notes that a block of a function has the open import at `index`.
    package void addToFunction(in ImportIndex index) @safe nothrow pure {
        _functionImports.put(index);
    }

    // The block of the last imports, of which `numBefore` are not in it, ends
    // at the byte `end`. Those of a block in it have their end.
    package void endBlockOfImports(in size_t numBefore, in uint end)
        @safe @nogc nothrow pure
    {
        foreach (index; _functionImports.items[numBefore .. $])
            if (_imports[index].blockEnd == 0)
                _imports[index].blockEnd = end;
    }

    // The open imports in the blocks of the functions of the module.
    pragma(inline, true)
    package(snakebite.frontends) const(ImportIndex)[] functionImports() const
        @safe @nogc nothrow pure
    {
        return _functionImports.items;
    }

    // An import that gives the module the name `identifier`, or none.
    // `Import.next` has the others.
    package(snakebite.frontends) ImportIndex importOf(
        in IdentifierNumber identifier,
    ) const @safe @nogc nothrow pure {
        return _lastImportOf.find(identifier);
    }

    // Whether the text of the module gives `identifier` a meaning at the level
    // of the module: a declaration has it, or an import.
    package(snakebite.frontends) bool names(in IdentifierNumber identifier)
        const @safe @nogc nothrow pure
    {
        return !declarationOf(identifier).isNone
            || !importOf(identifier).isNone;
    }

    // The index that the next import gets.
    package ImportIndex nextImport() const @safe @nogc nothrow pure {
        return _imports.next;
    }

    // Adds a part of the name of the module of the next import. Returns how
    // many parts were there before.
    package uint addPathPart(in IdentifierNumber part) @safe nothrow pure {
        const numBefore = _paths.length;
        _paths.put(part);
        return numBefore;
    }

    package(snakebite.frontends) Import import_(in ImportIndex index) const
        @safe @nogc nothrow pure
    {
        return _imports[index];
    }

    package(snakebite.frontends) auto importIndices() const @safe {
        return _imports.indices;
    }

    package(snakebite.frontends) auto declarationIndices() const @safe {
        return _declarations.indices;
    }

    package(snakebite.frontends) auto conditionIndices() const @safe {
        return _conditions.indices;
    }

    package(snakebite.frontends) auto nodeIndices() const @safe {
        return _nodes.indices;
    }

    // The parts of the name of the module that the import `index` names.
    package(snakebite.frontends) const(IdentifierNumber)[] pathOf(
        in ImportIndex index,
    ) const @safe @nogc nothrow pure {
        const item = _imports[index];
        return _paths.items[item.firstPart .. item.firstPart + item.numParts];
    }

    // By reference: most of its users read one field, and a record is large.
    // It is one read, so there is no call for it.
    pragma(inline, true)
    package(snakebite.frontends) ref const(Template) template_(
        in TemplateIndex index,
    ) const return @safe @nogc nothrow pure {
        return _templates[index];
    }

    package TemplateIndex addTemplate(in Template template_)
        @safe nothrow pure
    {
        return _templates.put(template_);
    }

    package void setTemplate(in TemplateIndex index, in Template template_)
        @safe @nogc nothrow pure
    {
        _templates[index] = template_;
    }

    package void setDeclaresTwice(in TemplateIndex index)
        @safe @nogc nothrow pure
    {
        _templates[index].declaresTwice = true;
    }

    package void setCanHideRepeat(in TemplateIndex index)
        @safe @nogc nothrow pure
    {
        _templates[index].canHideRepeat = true;
    }

    package void setArgumentAlias(in TemplateIndex index, in NodeIndex value)
        @safe @nogc nothrow pure
    {
        _templates[index].argumentAlias = value;
    }

    package(snakebite.frontends) uint numTemplates() const
        @safe @nogc nothrow pure
    {
        return _templates.length;
    }

    // Makes `next` the overload after `index`, a template with the same name.
    package(snakebite.frontends) void chainOverload(
        in TemplateIndex index,
        in TemplateIndex next,
    ) @safe @nogc nothrow pure {
        _templates[index].nextOverload = next;
    }

    // Makes `index` the overload after the last template before it that has its
    // name and is in the same template, if there is one.
    package void chainToLast(in TemplateIndex index)
        @safe @nogc nothrow pure
    {
        const added = _templates[index];
        // A template comes after the one that it is in.
        const start = added.outer.isNone ? 0 : added.outer.value;
        foreach_reverse (i; start .. index.value) {
            const before = TemplateIndex(i);
            const item = &_templates[before];
            if (item.outer == added.outer && item.name == added.name)
                return chainOverload(before, index);
        }
    }

    // The names that the template declares.
    package(snakebite.frontends) const(TemplateName)[] namesOf(
        in TemplateIndex index,
    ) const @safe @nogc nothrow pure {
        const item = _templates[index];
        return _templateNames
            .items[item._firstName .. item._firstName + item._numNames];
    }

    // The name by which a function sees the local function template `index`.
    package(snakebite.frontends) Nullable!TemplateName localFunctionTemplate(
        in TemplateIndex index,
    ) const @safe @nogc nothrow pure {
        const record = _templates[index];
        if (record.form != Template.Form.functionTemplate || record.outer.isNone
                || !_templates[record.outer].isFunction)
            return Nullable!TemplateName.init;
        const position = positionOf(record.nameNode);
        const identifier = identifierOf(record.name);
        foreach (name; namesOf(record.outer))
            if (name.identifier == identifier && name.start == position)
                return Nullable!TemplateName(name);
        return Nullable!TemplateName.init;
    }

    // Whether this identifier can gain a meaning in the declaration block
    // after it declares the local function template `index`.
    package(snakebite.frontends) bool hasLaterLocalName(
        in TemplateIndex index,
        in IdentifierNumber identifier,
    ) const @safe @nogc nothrow pure {
        import std.algorithm.searching: any;

        const declaration = localFunctionTemplate(index);
        return !declaration.isNull && namesOf(_templates[index].outer).any!(
            name => name.identifier == identifier
                && name.isLaterIn(declaration.get)
        );
    }

    // The name that has `slot` in the template.
    package(snakebite.frontends) TemplateName nameAt(
        in TemplateIndex index,
        in MemberSlot slot,
    ) const @safe @nogc nothrow pure {
        return namesOf(index)[slot.value];
    }

    // Records the names that the template declares, which have `numSlots`
    // slots.
    package void setNames(
        in TemplateIndex index,
        in TemplateName[] names,
        in uint numSlots,
    ) @safe nothrow pure {
        // `auto`: it gets what the names say.
        auto template_ = &_templates[index];
        template_._firstName = _templateNames.length;
        template_._numNames = cast(uint) names.length;
        template_.numSlots = numSlots;
        foreach (name; names)
            _templateNames.put(name);
        if (template_.name.isNone)
            return;
        const own = slotOf(index, identifierOf(template_.name));
        if (!own.isNone && own.value >= template_.numParameters)
            template_.eponymousSlot = own;
    }

    // The names of the template that are `identifier`, the last one first.
    package(snakebite.frontends) NamesWith namesWith(
        in TemplateIndex index,
        in IdentifierNumber identifier,
    ) return @safe nothrow pure {
        const names = namesOf(index);
        return hasManyNames(index)
            ? NamesWith(names, sortedNamesOf(index).all(identifier))
            : NamesWith(names, identifier);
    }

    // Whether to look at each name of the template takes longer than to find
    // one in `sortedNamesOf`.
    package bool hasManyNames(in TemplateIndex index) const
        @safe @nogc nothrow pure
    {
        enum maxFew = 8;

        return _templates[index]._numNames > maxFew;
    }

    package ref const(SortedNames) sortedNamesOf(in TemplateIndex index)
        return @safe nothrow pure
    {
        // A function gets more names when something reads its body.
        const first = _templates[index]._firstName;
        // Not `auto`, which is `const` here: the template can be new.
        IndexedIndex known = _indexedOf.find(index);
        if (known.isNone) {
            known = _indexedNames.next;
            _indexedNames.put(IndexedNames.init);
            _indexedOf.add(index, known);
        }
        // `auto`: it can get the names.
        auto indexed = &_indexedNames[known];
        if (indexed._firstName != first)
            *indexed = IndexedNames(first, SortedNames(namesOf(index)));
        return indexed._names;
    }

    // The slot that the template has for `identifier`, or none.
    package(snakebite.frontends) MemberSlot slotOf(
        in TemplateIndex index,
        in IdentifierNumber identifier,
    ) const @safe @nogc nothrow pure {
        foreach (name; namesOf(index))
            if (name.isVisibleAs(identifier))
                return name.slot;
        return MemberSlot.init;
    }

    // The node of the declarations in the block of the template, or none when
    // the template has no block, or when nothing demanded it.
    pragma(inline, true)
    package(snakebite.frontends) NodeIndex bodyOf(in TemplateIndex index) const
        @safe @nogc nothrow pure
    {
        const block = _templates[index].block;
        return block.isNone ? NodeIndex.init : _blocks[block].firstNode;
    }

    // The byte that a name of the template is seen from at the byte `position`:
    // the byte itself, or the place of the mixin whose text has it, when the
    // template is around that mixin.
    package(snakebite.frontends) uint placeIn(
        in TemplateIndex index,
        uint position,
    ) const
        @safe @nogc nothrow pure
    {
        if (!source.isMixed(position))
            return position;
        const template_ = _templates[index];
        const own = template_.block.isNone
            ? positionOf(template_.parameters)
            : bodyStart(index);
        while (!source.areInOneText(own, position))
            position = source.placeOfMixed(position);
        return position;
    }

    // The byte that the text of the block of the template starts at.
    package(snakebite.frontends) uint bodyStart(in TemplateIndex index) const
        @safe @nogc nothrow pure
    {
        return _blocks[_templates[index].block].textStart;
    }

    // The rules call this and the next functions with this pragma for each node
    // that they read: a call costs more than the work.
    pragma(inline, true)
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
        _positions.addUnset(numNodes);
        _nodes.addUnset(numNodes);
    }

    package void setNode(in NodeIndex index, in Node node)
        @safe @nogc nothrow pure
    {
        _nodes[index] = node;
    }

    // The node at `index` declares, or assigns to, `slot`.
    package void setMemberSlot(in NodeIndex index, in MemberSlot slot)
        @safe @nogc nothrow pure
    {
        _nodes[index].memberSlot = slot;
    }

    package void setParameterUse(in NodeIndex index, in ParameterUse use)
        @safe @nogc nothrow pure
    {
        _nodes[index].parameterUse = use;
    }

    // The `is()` at `index` compares with `operator`.
    package void setIsOperator(in NodeIndex index, in Operator operator)
        @safe @nogc nothrow pure
    {
        _nodes[index].compareWith(operator);
    }

    // Makes each node from `first` on that is a use of `identifier`, for which
    // `newUse` gives a node, that node.
    package void replaceUses(NewUse)(
        in NodeIndex first,
        in IdentifierNumber identifier,
        scope NewUse newUse,
    ) {
        foreach (ref node; _nodes.items[first.value .. $])
            if ((node.kind == Node.Kind.slot || node.kind == Node.Kind.name)
                    && identifierOf(node.name) == identifier)
                node = newUse(node);
    }

    // Takes back the templates from `start` on.
    package void takeBackTemplates(in Extent start)
        @safe @nogc nothrow pure
    {
        _templates.truncate(start._template.value);
    }

    // Takes back the nodes from `first` on.
    package void takeBackNodes(in NodeIndex first) @safe @nogc nothrow pure {
        _nodes.truncate(first.value);
        _positions.truncate(first.value);
        while (_attributed.length != 0
                && _attributed.items[$ - 1]._node.value >= first.value)
            _attributed.truncate(_attributed.length - 1);
    }

    // As `setNode` with no position, for a node whose text starts at the byte
    // `position`.
    package void setNode(in NodeIndex index, in Node node, in uint position)
        @safe @nogc nothrow pure
    {
        setNode(index, node);
        _positions[index] = position;
    }

    package const(char)[] textOf(in Token token) const return
        @safe @nogc nothrow pure
    {
        return source.text[token.start .. token.end];
    }

    // The byte that the text of the node at `index` starts at.
    pragma(inline, true)
    package(snakebite.frontends) uint positionOf(in NodeIndex index) const
        @safe @nogc nothrow pure
    {
        return _positions[index];
    }

    // Whether the text of the call at `index`, up to its arguments, is on one
    // line.
    package(snakebite.frontends) bool startsOnOneLine(in NodeIndex index) const
        @safe @nogc nothrow pure
    {
        import std.algorithm.searching: canFind, countUntil;
        import std.utf: byCodeUnit;

        const isCall = node(index).kind == Node.Kind.call;
        const end = isCall ? after(firstChild(index)) : after(index);
        const last = positionOf(NodeIndex(end.value - 1));
        const rest = isCall
            ? source.text[last .. $].byCodeUnit.countUntil('(')
            : 0;
        const text = source.text[positionOf(index) .. last + rest];
        return !text.byCodeUnit.canFind('\n');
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

    // As above, for a floating point literal, which has the place of two.
    package LiteralIndex addLiteral(in RealBits value) @safe nothrow pure {
        const index = _literals.put(value.fraction);
        _literals.put(value.signAndExponent);
        return index;
    }

    // The value of the floating point literal `node`.
    package(snakebite.frontends) RealBits realOf(in Node node) const
        @safe @nogc nothrow pure
    {
        const index = node.literal;
        const next = LiteralIndex(index.value + 1);
        return RealBits(
            _literals[index],
            cast(ushort) _literals[next],
        );
    }

    // Adds the string literal `literal`. The result says if it is one.
    package StringLiteral addString(
        in char[] literal,
        out StringIndex index,
    ) @safe pure {
        import snakebite.frontends.syntax.textliterals: readString;

        const start = _text.length;
        const read = readString(literal, _text);
        index = _strings.put(String(start, _text.length - start, read.postfix));
        return read;
    }

    // The text of the string literal `node`, in UTF-8.
    package(snakebite.frontends) const(char)[] stringOf(in Node node) const
        @safe @nogc nothrow pure
    {
        const string_ = _strings[node.string_];
        return _text.items[string_.start .. string_.start + string_.length];
    }

    // The type of the characters that a letter after the string literal `node`
    // names, or `void`.
    package(snakebite.frontends) BasicType postfixOf(in Node node) const
        @safe @nogc nothrow pure
    {
        return _strings[node.string_].postfix;
    }

    // The value of the integer literal `node`.
    package(snakebite.frontends) ulong valueOf(in Node node) const
        @safe @nogc nothrow pure
    {
        return _literals[node.literal];
    }

    // The first child of the node at `parent`, which has one.
    pragma(inline, true)
    package(snakebite.frontends) static NodeIndex firstChild(
        in NodeIndex parent,
    ) @safe @nogc nothrow pure {
        return NodeIndex(parent.value + 1);
    }

    // The index after the node at `index` and its descendants.
    // It is a few reads, so there is no call for it.
    pragma(inline, true)
    package(snakebite.frontends) NodeIndex after(in NodeIndex index) const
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

    // The parts of the name that the source declares for the module, or none
    // when it declares none.
    package(snakebite.frontends) const(IdentifierNumber)[] moduleName() const
        return @safe @nogc nothrow pure
    {
        return _paths.items[0 .. _numNameParts];
    }

    // Adds a part of the name of the module. The name comes before each import.
    package void addNamePart(in IdentifierNumber part) @safe nothrow pure
    in (_imports.length == 0)
    {
        _paths.put(part);
        ++_numNameParts;
    }

    // The children of the node at `parent`, in their order.
    pragma(inline, true)
    package(snakebite.frontends) Children children(in NodeIndex parent) const
        return @safe @nogc nothrow pure
    {
        return Children(&this, firstChild(parent), after(parent));
    }

    // The nodes from `first` on that are in no other node from there on.
    package Children nodesFrom(in NodeIndex first) const return
        @safe @nogc nothrow pure
    {
        return Children(&this, first, _nodes.next);
    }

    package AttributeIndex addAttribute(in UserAttribute attribute)
        @safe nothrow pure
    {
        return _userAttributes.put(attribute);
    }

    package void setAttribute(
        in AttributeIndex index,
        in UserAttribute attribute,
    ) @safe @nogc nothrow pure {
        _userAttributes[index] = attribute;
    }

    package(snakebite.frontends) UserAttribute attribute(
        in AttributeIndex index,
    ) const @safe @nogc nothrow pure {
        return _userAttributes[index];
    }

    package(snakebite.frontends) const(UserAttribute)[] userAttributes() const
        return @safe @nogc nothrow pure
    {
        return _userAttributes.items;
    }

    // The declaration at `node`, the last one that the parser came to, has the
    // attribute `last` and those before it, or none.
    package void setAttributes(in NodeIndex node, in AttributeIndex last)
        @safe nothrow pure
    in (_attributed.length == 0
        || _attributed.items[$ - 1]._node.value < node.value)
    {
        pragma(inline, true);

        if (!last.isNone)
            _attributed.put(Attributed(node, last));
    }

    // The last attribute of the declaration at `node`, or none. A function and
    // a template have it in `Template.attributes`.
    package(snakebite.frontends) AttributeIndex attributesOf(
        in NodeIndex node,
    ) const @safe @nogc nothrow pure {
        import std.algorithm.iteration: map;
        import std.range: assumeSorted;

        const numBefore = _attributed.items
            .map!(each => each._node.value)
            .assumeSorted
            .lowerBound(node.value)
            .length;
        const isThere = numBefore != _attributed.length
            && _attributed.items[numBefore]._node == node;
        return isThere
            ? _attributed.items[numBefore]._last
            : AttributeIndex.init;
    }

    // The text around the mixin at `mixin_`, which is not in a template, gives
    // the declarations of it `visibility`.
    package void setMixedVisibility(
        in NodeIndex mixin_,
        in Visibility visibility,
    ) @safe nothrow pure {
        _mixedVisibilities[mixin_] = visibility;
    }

    // The visibility that `setMixedVisibility` got, or null.
    package(snakebite.frontends) Nullable!Visibility mixedVisibilityOf(
        in NodeIndex mixin_,
    ) const @safe nothrow pure {
        const known = mixin_ in _mixedVisibilities;
        return known is null
            ? Nullable!Visibility.init
            : Nullable!Visibility(*known);
    }

    // The nodes that are in no other node.
    package(snakebite.frontends) Children topLevelNodes(
        in Extent start,
        in Extent end,
    ) const return @safe @nogc nothrow pure {
        return Children(&this, start._node, end._node);
    }

    // The end of what was read of the module.
    package(snakebite.frontends) Extent end() const
        @safe @nogc nothrow pure
    {
        return Extent(
            _templates.next,
            _nodes.next,
            _declarations.next,
            _imports.next,
            _userAttributes.next,
            _conditions.next,
        );
    }

    // Whether the source leaves out the part at `index`.
    pragma(inline, true)
    package(snakebite.frontends) bool isAbsent(in NodeIndex index) const
        @safe @nogc nothrow pure
    {
        return _nodes[index].kind == Node.Kind.absent;
    }

    // The children of the node at `parent` that come after its child `child`.
    // It is a few reads, so there is no call for it.
    pragma(inline, true)
    package(snakebite.frontends) Children childrenAfter(
        in NodeIndex parent,
        in NodeIndex child,
    ) const return @safe @nogc nothrow pure {
        return Children(&this, after(child), after(parent));
    }

    // The parameters of the template, which has the nodes of all of them.
    pragma(inline, true)
    package(snakebite.frontends) Children parametersOf(in TemplateIndex index)
        const return @safe @nogc nothrow pure
    {
        const item = _templates[index];
        return Children(&this, item.parameters, item.parametersEnd);
    }

    // The parameters of the function that a call gives an argument.
    pragma(inline, true)
    package(snakebite.frontends) Children calledWith(in TemplateIndex index)
        const return @safe @nogc nothrow pure
    {
        const item = _templates[index];
        return Children(&this, item.calledWith, item.calledWithEnd);
    }

    // The node at `index` and its descendants.
    package(snakebite.frontends) const(Node)[] tree(in NodeIndex index) const
        @safe @nogc nothrow pure
    {
        return _nodes.items[index.value .. after(index).value];
    }

    package(snakebite.frontends) noreturn notImplemented(
        in NodeIndex node,
        in char[] construct,
    ) const @safe {
        notImplementedAt(positionOf(node), construct);
    }

    // Stops the compile: this frontend does not have `construct`, which is at
    // the byte `position` of the text.
    package(snakebite.frontends) noreturn notImplementedAt(
        in uint position,
        in char[] construct,
    ) const @safe {
        source.notImplemented(position, construct);
    }

    // Stops the compile at the error `message` in the program at `node`.
    package(snakebite.frontends) noreturn refuse(
        in NodeIndex node,
        in char[] message,
    ) const @safe {
        source.refuse(positionOf(node), message);
    }
}


// A range of the children of a node. Phobos uses its functions, so they are
// `public`.
package(snakebite.frontends) struct Children {
    private const(Representation)* _syntax;
    private NodeIndex _child;
    private NodeIndex _end;

    // Of the functions here with this pragma: a call costs more than the work.
    pragma(inline, true)
    public bool empty() const scope @safe @nogc nothrow pure {
        return _child == _end;
    }

    // `public`: as `empty`.
    public Children save() const @safe @nogc nothrow pure {
        return Children(_syntax, _child, _end);
    }

    pragma(inline, true)
    public NodeIndex front() const scope
        @safe @nogc nothrow pure
    {
        return _child;
    }

    pragma(inline, true)
    public void popFront() scope @safe @nogc nothrow pure {
        _child = _syntax.after(_child);
    }
}


// The range of `Representation.ownDeclarations`. Phobos uses its functions, so
// they are `public`.
package(snakebite.frontends) struct OwnDeclarations {
    private const(Representation)* _syntax;
    private ConditionIndex _condition;
    private DeclarationIndex _next;
    private DeclarationIndex _end;

    public bool empty() const scope @safe @nogc nothrow pure {
        return _next == _end;
    }

    public DeclarationIndex front() const scope @safe @nogc nothrow pure {
        return _next;
    }

    public void popFront() scope @safe @nogc nothrow pure {
        ++_next.value;
        goToOwn;
    }

    // Goes over the branches inside the branch.
    private void goToOwn() scope @safe @nogc nothrow pure {
        while (!empty) {
            // Not `auto`, which is `const` here: it goes out to the outermost
            // one that is inside the branch.
            ConditionIndex inner = _syntax.declaration(_next).condition;
            if (inner == _condition)
                return;
            while (_syntax.condition(inner).outer != _condition)
                inner = _syntax.condition(inner).outer;
            _next = _syntax._conditions[inner]._declarationsEnd;
        }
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

    pragma(inline, true)
    public bool empty() const @safe @nogc nothrow pure {
        return operand.value - _numDone == _last.value;
    }

    pragma(inline, true)
    public NodeIndex front() const
        @safe @nogc nothrow pure
    {
        return NodeIndex(operand.value - _numDone - 1);
    }

    pragma(inline, true)
    public void popFront() @safe @nogc nothrow pure {
        ++_numDone;
    }
}
