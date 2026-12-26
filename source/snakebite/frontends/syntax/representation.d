module snakebite.frontends.syntax.representation;


// The representation: what the parser writes of the text of a module and what
// the rules read, so that no text is parsed two times. It has arrays of
// numbers and no pointer from one item to another.
private:


import core.stdc.limits: CHAR_BIT;
import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbers:
    BlockIndex, ConditionIndex, DeclarationIndex, GroupIndex,
    IdentifierNumber, ImportIndex, LiteralIndex, MemberSlot, NameIndex,
    NodeIndex, StorageBits, StringIndex, TemplateIndex, VariableRecordIndex,
    LocalImportIndex;
import snakebite.frontends.syntax.numbertable: NumberTable;
import snakebite.frontends.syntax.reals: RealBits;
import snakebite.frontends.syntax.source: Source;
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
    null_,
    noreturn_,
}


// Whether the type is `void`, `bool`, an integer type or a character type.
package(snakebite.frontends) bool isIntegerOrVoid(in BasicType type)
    @safe @nogc nothrow pure
{
    return type <= BasicType.dchar_;
}


package(snakebite.frontends) bool isFloating(in BasicType type)
    @safe @nogc nothrow pure
{
    return type >= BasicType.float_ && type <= BasicType.real_;
}


package(snakebite.frontends) bool isNumberOrVoid(in BasicType type)
    @safe @nogc nothrow pure
{
    return type.isIntegerOrVoid || type.isFloating;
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
    // `is` and `!is`.
    identical,
    notIdentical,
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
        // `import a.b;` in a function.
        localImport,     // `localImport`
        functionLiteral, // `template_`
        foreachForm,     // `foreachUse`
        variableRecord,  // `variableRecord`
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
        foreachReverse,  // `ForeachParts`
        return_,         // expression or absent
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
                         // `functionTypeUse`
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

        // Declarations. In a template or a function, `memberSlot` is that of
        // the name.
        alias_,          // `AliasParts`
        enumConstant,    // `EnumConstantParts`
        enumType,        // `EnumTypeParts`, enumMember...
        enumMember,      // `EnumMemberParts`
        successor,       // `SuccessorParts`: the value of an enum member that
                         // the source gives none
        aggregate,       // `AggregateParts`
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
    }

    package(snakebite.frontends) Kind kind;
    // Whether the node or a descendant of it can assign to something. A name
    // can, but for one of a variable: it can mean a function, which the rules
    // find out. The parser knows this when it has read the node, so that a rule
    // reads a node again only when it can.
    package(snakebite.frontends) bool assigns;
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

    package static Node ofLocalImport(in LocalImportIndex index)
        @safe @nogc nothrow pure
    {
        return Node(Kind.localImport, /*small*/ 0, index.value);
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

    package static Node ofForeach(in ForeachUse use) @safe @nogc nothrow pure {
        return Node(Kind.foreachForm, use.packed, /*operand*/ 0);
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

    // A parent whose end is not known yet.
    package static Node ofQualified(in Qualifiers qualifiers)
        @safe @nogc nothrow pure
    {
        return Node(Kind.qualified, qualifiers, /*operand*/ 0);
    }

    package static Node ofFunctionType(in FunctionTypeUse use)
        @safe @nogc nothrow pure
    {
        return Node(Kind.functionType, use.packed, /*operand*/ 0);
    }

    package(snakebite.frontends) FunctionTypeUse functionTypeUse() const
        @safe @nogc nothrow pure
    in (kind == Kind.functionType)
    {
        return FunctionTypeUse.unpacked(_small);
    }

    package static Node ofParameterType(in Passing passing)
        @safe @nogc nothrow pure
    {
        return Node(Kind.parameterType, passing, /*operand*/ 0);
    }

    package(snakebite.frontends) Passing passing() const
        @safe @nogc nothrow pure
    in (kind == Kind.parameterType)
    {
        return cast(Passing) _small;
    }

    // An `index` or a `slice` whose end is not known yet. `isInExpression` says
    // whether D reads it as an expression and never as a type.
    package static Node ofBrackets(in Kind kind, in bool isInExpression)
        @safe @nogc nothrow pure
    in (kind == Kind.index || kind == Kind.slice)
    {
        return Node(kind, isInExpression, /*operand*/ 0);
    }

    // A leaf that its kind says all of, or a parent whose end is not known yet
    // (`endAt`).
    package static Node ofKind(
        in Kind kind,
        in Operator operator = Operator.none,
    ) @safe @nogc nothrow pure {
        return Node(kind, operator, /*operand*/ 0);
    }

    // Every walk over the nodes asks this for each node: see `answers`.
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
                    typeKeyword, templateRecord, importedName, localImport,
                    functionLiteral, foreachForm, variableRecord, missing,
                    fileName, lineNumber:
                return false;
            case parameter, variable, uninitialized, compound, expression, if_,
                    while_, with_, do_, for_, switch_, finalSwitch, case_,
                    caseRange, default_, gotoCase, label, foreach_,
                    foreachReverse, return_, assert_, comma, assign,
                    conditional, andAnd, orOr, binary, unary, not, prefixStep,
                    postfixStep, cast_, call, addressOf, dereference,
                    moduleScope, dot, instance, index, slice, arrayLiteral,
                    namedArgument, qualified, pointer, functionType,
                    parameterType, typeof_, vector, is_, traits, typeid_, new_,
                    alias_, enumConstant, enumType, enumMember, successor,
                    aggregate, field, staticVariable, template_,
                    templateParameter, aliasAssign, staticIf, staticForeach,
                    staticAssert:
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
        return _small != 0;
    }

    // The operator of an `is()` is after the type in the text.
    package void compareWith(in Operator operator) @safe @nogc nothrow pure
    in (kind == Kind.is_)
    {
        _small = operator;
    }

    package(snakebite.frontends) NameIndex name() const @safe @nogc nothrow pure
    in (kind == Kind.name || kind == Kind.slot || kind == Kind.plainName
        || kind == Kind.missing || kind == Kind.breakTo
        || kind == Kind.continueTo || kind == Kind.goto_)
    {
        return NameIndex(_operand);
    }

    package(snakebite.frontends) SlotUse slotUse() const
        @safe @nogc nothrow pure
    in (kind == Kind.slot)
    {
        return SlotUse.unpacked(_small);
    }

    package(snakebite.frontends) TypeKeyword typeKeyword() const
        @safe @nogc nothrow pure
    in (kind == Kind.typeKeyword)
    {
        return cast(TypeKeyword) _small;
    }

    package(snakebite.frontends) Qualifiers qualifiers() const
        @safe @nogc nothrow pure
    in (kind == Kind.qualified)
    {
        return cast(Qualifiers) _small;
    }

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

    package(snakebite.frontends) LocalImportIndex localImport() const
        @safe @nogc nothrow pure
    in (kind == Kind.localImport)
    {
        return LocalImportIndex(_operand);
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
                    typeKeyword, templateRecord, importedName, localImport,
                    functionLiteral, foreachForm, variableRecord, namedArgument,
                    with_, missing, variable, uninitialized, compound,
                    expression, if_, while_, do_, for_, switch_, finalSwitch,
                    case_, caseRange, default_, gotoCase, label, foreach_,
                    foreachReverse, return_, comma, assign, prefixStep,
                    postfixStep, call, addressOf, dereference, moduleScope, dot,
                    instance, index, slice, arrayLiteral, qualified, pointer,
                    functionType, parameterType, typeof_, vector, is_, traits,
                    typeid_, fileName, lineNumber, new_, alias_, enumConstant,
                    enumType, enumMember, successor, aggregate, field,
                    staticVariable, template_, templateParameter, aliasAssign,
                    staticIf, staticForeach, staticAssert, assert_:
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
        other,
    }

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
            case basicType, name, parameter, integer, absent, break_, continue_,
                    breakTo, continueTo, goto_, gotoDefault, slot, plainName,
                    null_, floating_, string_, dollar, obsoleteType,
                    typeKeyword, templateRecord, importedName, localImport,
                    functionLiteral, foreachForm, variableRecord, namedArgument,
                    with_, missing, variable, uninitialized, compound,
                    expression, if_, while_, do_, for_, switch_, finalSwitch,
                    case_, caseRange, default_, gotoCase, label, foreach_,
                    foreachReverse, return_, comma, assign, binary, unary,
                    prefixStep, postfixStep, cast_, call, addressOf,
                    dereference, moduleScope, dot, instance, index, slice,
                    arrayLiteral, qualified, pointer, functionType,
                    parameterType, typeof_, vector, traits, typeid_, fileName,
                    lineNumber, new_, alias_, enumConstant, enumType,
                    enumMember, successor, aggregate, field, staticVariable,
                    template_, templateParameter, aliasAssign, staticIf,
                    staticForeach, staticAssert, assert_:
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
            || kind == Kind.with_;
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
            case alias_, enumConstant, template_, importedName, localImport,
                    aggregate, field, staticVariable, enumType:
                return true;
            case basicType, name, parameter, integer, boolean, absent, break_,
                    continue_, breakTo, continueTo, goto_, gotoDefault, slot,
                    plainName, null_, floating_, string_, dollar, obsoleteType,
                    typeKeyword, templateRecord, functionLiteral, foreachForm,
                    variableRecord, missing, variable, uninitialized, compound,
                    expression, if_, while_, do_, for_, switch_, finalSwitch,
                    case_, caseRange, default_, gotoCase, label, foreach_,
                    foreachReverse, return_, comma, assign, conditional, andAnd,
                    orOr, binary, unary, not, prefixStep, postfixStep, cast_,
                    call, addressOf, dereference, moduleScope, dot, instance,
                    index, slice, arrayLiteral, qualified, pointer,
                    functionType, parameterType, typeof_, vector, is_, traits,
                    typeid_, fileName, lineNumber, new_, enumMember, successor,
                    namedArgument, with_, templateParameter, aliasAssign,
                    staticIf, staticForeach, staticAssert, assert_:
                return false;
        }
    }

    // Whether the text says `private` of the member of a struct that the node
    // declares.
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


// The keyword is a `typeKeyword`. The record is the one of the scope of the
// members, a `Template` of the form `members`, whose body is `members`. It is
// absent when the struct has only fields and does not use their names. A class
// has no record, and its members are its bases.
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
    package(snakebite.frontends) NodeIndex form;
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


// How a type of a function says that an argument is passed.
package(snakebite.frontends) enum Passing : ubyte {
    byValue,
    byRef,
    byOut,
    // As `byValue`, for D another type.
    byIn,
}


// Whether the function gets the address of the argument.
package(snakebite.frontends) bool isRef(in Passing passing)
    @safe @nogc nothrow pure
{
    return passing == Passing.byRef || passing == Passing.byOut;
}


package(snakebite.frontends) Passing passingOf(
    in PassedAs passedAs,
    in ParameterStorage storage,
) @safe @nogc nothrow pure {
    if (storage.isOut)
        return Passing.byOut;
    if (passedAs.isRef)
        return Passing.byRef;
    return storage.isIn ? Passing.byIn : Passing.byValue;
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

    private enum pureBit = 1;
    private enum nothrowBit = 2;
    private enum nogcBit = 4;
    private enum safetyShift = 3;
    private enum safetyMask = 3;
    private enum linkageShift = 5;
    static assert(Safety.max <= safetyMask);

    package(snakebite.frontends) static FunctionTypeUse of(
        in Linkage linkage,
        in Safety safety,
        in bool isPure,
        in bool isNothrow,
        in bool isNogc,
    ) @safe @nogc nothrow pure {
        const own = linkage == Linkage.default_ ? Linkage.d : linkage;
        return FunctionTypeUse(
            // `extern(System)` is `extern(C)` here.
            own == Linkage.system ? Linkage.c : own,
            safety == Safety.system ? Safety.inferred : safety,
            isPure,
            isNothrow,
            isNogc,
        );
    }

    package(snakebite.frontends) static FunctionTypeUse unpacked(in uint bits)
        @safe @nogc nothrow pure
    {
        return FunctionTypeUse(
            cast(Linkage) (bits >> linkageShift),
            cast(Safety) (bits >> safetyShift & safetyMask),
            (bits & pureBit) != 0,
            (bits & nothrowBit) != 0,
            (bits & nogcBit) != 0,
        );
    }

    package(snakebite.frontends) uint packed() const
        @safe @nogc nothrow pure
    {
        return linkage << linkageShift | safety << safetyShift
            | (isPure ? pureBit : 0) | (isNothrow ? nothrowBit : 0)
            | (isNogc ? nogcBit : 0);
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
    // Whether it has `extern` with no language: another object has it.
    package(snakebite.frontends) bool isExtern;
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
    // Of a member of a struct: the qualifiers of the value that it is called
    // on.
    package(snakebite.frontends) Qualifiers qualifiers;
    // Whether a member of a struct is called on no value.
    package(snakebite.frontends) bool isStatic;
    package(snakebite.frontends) bool isProperty;
    // Whether the source declares the function only to refuse its use.
    package(snakebite.frontends) bool isDisabled;
    package(snakebite.frontends) bool isLive;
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
        result.isExtern = isExtern || outer.isExtern;
        // `static` says that each thread has a variable of its own.
        const isOfThread = isStatic || (qualifiers & Qualifiers.shared_);
        result.isGshared = isGshared || (outer.isGshared && !isOfThread);
        result.qualifiers = qualifiersWithin(outer.qualifiers);
        return result;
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

    // Those that the text around a struct gives the members of it.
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
        // The scope of the members of a struct or a union: the body has their
        // declarations. No name refers to it.
        members,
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
    // Whether the text is in a branch of a `version` or a `debug` that the
    // module does not have: only its syntax counts.
    package(snakebite.frontends) bool isDiscarded;
    // The innermost `static if` of the module around it, or none.
    package(snakebite.frontends) ConditionIndex condition;
    // None for a function literal and for the scope of members.
    package(snakebite.frontends) NameIndex name;
    // Of a function with a name: the node of the name.
    package(snakebite.frontends) NodeIndex nameNode;
    // How many templates it is in, and itself.
    package uint level;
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
    // Of the form `constant`, or what a function returns. It can be absent.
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
    // Of the form `block`, of a struct or a union, or the body of a function.
    // None for a function with
    // no body.
    package(snakebite.frontends) BlockIndex block;
    package(snakebite.frontends) uint numSlots;
    // The slot of the member that has the name of the template, or none.
    package(snakebite.frontends) MemberSlot eponymousSlot;
    // The value of the member that has the name of the template, when it is
    // only another name of the one parameter, as in
    // `template A(T) { alias A = T; }`, or none.
    package(snakebite.frontends) NodeIndex argumentAlias;
    // Its names in `Representation`.
    private uint _firstName;
    private uint _numNames;

    package(snakebite.frontends) bool isAggregate() const
        @safe @nogc nothrow pure
    {
        return form == Form.struct_ || form == Form.union_;
    }

    // Whether it is the scope of the members of a struct or a union.
    package(snakebite.frontends) bool hasMembers() const
        @safe @nogc nothrow pure
    {
        return form == Form.members;
    }

    package(snakebite.frontends) bool isFunction() const
        @safe @nogc nothrow pure
    {
        return form == Form.functionTemplate || form == Form.function_
            || form == Form.literal;
    }
}


// A name that a template declares, and the slot of it.
package(snakebite.frontends) struct TemplateName {
    package enum Kind : ubyte {
        // A parameter of the template.
        parameter,
        // An `is()` declares it: another one can declare it again.
        matched,
        // It is in a branch of a `static if`, so the other branch can declare
        // it too.
        conditional,
        // A variable or a parameter of the function, in each instance.
        variable,
        other,
    }

    // None for a parameter with no name.
    package IdentifierNumber identifier;
    package(snakebite.frontends) MemberSlot slot;
    // The level of the template.
    package uint level;
    package Kind kind;
    // The part of the text that can use the name: from the byte `start` up to
    // the byte `end`.
    package uint start;
    package uint end = uint.max;

    // Whether the text after the template's own text sees the name, and it is
    // `identifier`.
    package(snakebite.frontends) bool isVisibleAs(
        in IdentifierNumber identifier,
    ) const @safe @nogc nothrow pure {
        return this.identifier == identifier && end == uint.max;
    }
}


package(snakebite.frontends) enum Visibility : ubyte {
    public_,
    package_,
    // `package(name)`.
    namedPackage,
    private_,
    // For a declaration of a module as `private_`. But a module that imports
    // the module also searches what the module imports with it.
    protected_,
}


// A node of a module that can be in a `static if`.
package(snakebite.frontends) struct ConditionalNode {
    package(snakebite.frontends) NodeIndex node;
    // The innermost condition around it, or none.
    package(snakebite.frontends) ConditionIndex condition;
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


// The condition of a `static if` of a module, for one of its branches.
package(snakebite.frontends) struct Condition {
    package(snakebite.frontends) uint start;
    package(snakebite.frontends) bool isElse;
    // The condition around it, or none.
    package(snakebite.frontends) ConditionIndex outer;
    // None until something demands the condition.
    package(snakebite.frontends) NodeIndex node;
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
    // The innermost condition around it, or none.
    package(snakebite.frontends) ConditionIndex condition;
    // The parts of the name of the module, in `Representation`.
    package uint firstPart;
    package uint numParts;
    // The next import that names a module with the same first part, or none.
    package(snakebite.frontends) ImportIndex next;
}


// An import in a function whose module gives its public names to the text after
// it, up to the end of the block.
package(snakebite.frontends) struct LocalImport {
    package(snakebite.frontends) ImportIndex import_;
    // The bytes from the import to the end of the block. The end is 0 until the
    // parser is there.
    private uint _start;
    private uint _end;

    package(snakebite.frontends) bool isVisibleAt(in uint position) const
        @safe @nogc nothrow pure
    {
        return position >= _start && position < _end;
    }
}


// The body of a function or the block of a template. The parser reads one when
// something demands it.
package(snakebite.frontends) struct Block {
    // The byte after its `{`, or the first byte of a function literal.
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


// The line and the column of a byte of a source file, from 1 on.
package(snakebite.frontends) struct TextPlace {
    package(snakebite.frontends) size_t line;
    package(snakebite.frontends) size_t column;
}


package(snakebite.frontends) struct Representation {
    package(snakebite.frontends) Source source;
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
    private Column!ConditionalNode _staticAsserts;
    // The attributes that the source gives the `unittest` blocks.
    private Column!ConditionalNode _sourceAttributes;
    // The first declaration of the module with each name.
    private NumberTable!(NameIndex, DeclarationIndex) _members;
    private NumberTable!(IdentifierNumber, NameIndex) _nameOf;
    private Column!(Condition, ConditionIndex) _conditions;
    private Column!(AttributeGroup, GroupIndex) _groups;
    private NumberTable!(NodeIndex, StorageBits) _storages;
    private Column!(VariableRecord, VariableRecordIndex) _variables;
    private Column!(Import, ImportIndex) _imports;
    // An inner one is after each one around it.
    private Column!(LocalImport, LocalImportIndex) _localImports;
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
    private Versions _versions;
    // Where each line starts, or nothing before something asks for a place.
    private Column!uint _lineStarts;
    // Whether the module has a mixin, or a declaration that is repeated: it
    // can declare names that nothing here has.
    package(snakebite.frontends) bool hasHiddenNames;

    // The representation of `source`, with nothing read. `versions` are the
    // version identifiers of the compile.
    package(snakebite.frontends) this(Source source, Versions versions)
        @safe @nogc nothrow pure
    {
        this.source = source;
        _versions = versions;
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
        in bool isInStaticIf,
    ) @safe nothrow pure {
        _versions.useAbsent(kind, identifier, isInStaticIf);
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

    // The first declaration of `name` in the module, or none.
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

    // Adds an import of a function, whose text starts at the byte `start`.
    package LocalImportIndex addLocalImport(
        in ImportIndex import_,
        in uint start,
    ) @safe nothrow pure {
        return _localImports.put(LocalImport(import_, start));
    }

    package(snakebite.frontends) LocalImport localImport(
        in LocalImportIndex index,
    ) const @safe @nogc nothrow pure {
        return _localImports[index];
    }

    // The index that the next import of a function gets.
    package LocalImportIndex nextLocalImport() const
        @safe @nogc nothrow pure
    {
        return _localImports.next;
    }

    // The block of the imports from `first` on ends at the byte `end`. Those of
    // a block in it have their end.
    package void endLocalImports(in LocalImportIndex first, in uint end)
        @safe @nogc nothrow pure
    {
        foreach (i; first.value .. _localImports.next.value) {
            // `auto`: it gets its end.
            auto item = &_localImports[LocalImportIndex(i)];
            if (item._end == 0)
                item._end = end;
        }
    }

    package(snakebite.frontends) bool hasLocalImports() const
        @safe @nogc nothrow pure
    {
        return _localImports.length != 0;
    }

    package(snakebite.frontends) const(LocalImport)[] localImports() const
        @safe @nogc nothrow pure
    {
        return _localImports.items;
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
        foreach_reverse (ref before; _templates.items[start .. index.value])
            if (before.outer == added.outer && before.name == added.name) {
                before.nextOverload = index;
                return;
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
    package(snakebite.frontends) NodeIndex bodyOf(in TemplateIndex index) const
        @safe @nogc nothrow pure
    {
        const block = _templates[index].block;
        return block.isNone ? NodeIndex.init : _blocks[block].firstNode;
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
        _positions.extend(numNodes);
        _nodes.extend(numNodes);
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

    // Takes back the nodes from `first` on.
    package void takeBackNodes(in NodeIndex first) @safe @nogc nothrow pure {
        _nodes.truncate(first.value);
        _positions.truncate(first.value);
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

    package void addStaticAssert(in ConditionalNode assert_) @safe nothrow pure {
        _staticAsserts.put(assert_);
    }

    package void addSourceAttribute(in ConditionalNode attribute)
        @safe nothrow pure
    {
        _sourceAttributes.put(attribute);
    }

    package(snakebite.frontends) const(ConditionalNode)[] sourceAttributes()
        const return @safe @nogc nothrow pure
    {
        return _sourceAttributes.items;
    }

    package(snakebite.frontends) const(ConditionalNode)[] staticAsserts() const
        return @safe @nogc nothrow pure
    {
        return _staticAsserts.items;
    }

    // Whether the source leaves out the part at `index`.
    pragma(inline, true)
    package(snakebite.frontends) bool isAbsent(in NodeIndex index) const
        @safe @nogc nothrow pure
    {
        return _nodes[index].kind == Node.Kind.absent;
    }

    // The children of the node at `parent` that come after its child `child`.
    package(snakebite.frontends) Children childrenAfter(
        in NodeIndex parent,
        in NodeIndex child,
    ) const return @safe @nogc nothrow pure {
        return Children(&this, after(child), after(parent));
    }

    // The parameters of the template, which has the nodes of all of them.
    package(snakebite.frontends) Children parametersOf(in TemplateIndex index)
        const return @safe @nogc nothrow pure
    {
        const item = _templates[index];
        return Children(&this, item.parameters, item.parametersEnd);
    }

    // The parameters of the function that a call gives an argument.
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
