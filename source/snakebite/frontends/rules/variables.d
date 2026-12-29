module snakebite.frontends.rules.variables;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.functions: Finding;
import snakebite.frontends.rules.meanings:
    InstanceIndex, Meaning, TypedValue, VariableIndex;
import snakebite.frontends.rules.reading: FixedSlice;
import snakebite.frontends.rules.typeconversions: conversionOf, Match;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.rules.value: Addressable, Value;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, ModuleIndex, NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, isNumberOrVoid, Node, Qualifiers, StaticVariableParts,
    VariableRecord;
import snakebite.native.address: Address;
import std.typecons: Nullable;


// A variable that is not in the frame of a function: one of a module, or a
// `static` one of a struct or a function.
package(snakebite.frontends) struct DeclaredVariable {
    // What the rules know of the value that it gets.
    package enum State {
        unread,
        inProgress,
        valid,
        invalid,
    }

    package(snakebite.frontends) Type type;
    package ModuleIndex module_;
    // The instance that it is in, or none.
    package InstanceIndex instance;
    package NodeIndex node;
    package(snakebite.frontends) IdentifierNumber name;
    package VariableRecord record;
    // Whether the program uses the storage of a symbol, which another object
    // can have.
    package(snakebite.frontends) bool hasSymbol;
    package State state;
    // The value that it gets, or `Meaning.unset` when it is one that the rules
    // have no meaning for, such as an array.
    package Meaning initial;
    // What an instruction finds its storage with, when one needed it.
    private Address _address;

    // Whether each thread has storage of its own for it.
    package(snakebite.frontends) bool isThreadLocal() const
        @safe @nogc nothrow pure
    {
        enum common = Qualifiers.const_ | Qualifiers.immutable_
            | Qualifiers.shared_;
        return !record.isGshared && !(type.qualifiers & common);
    }

    // Whether nothing can change it. D takes such a variable for its value.
    package bool isFixed() const @safe @nogc nothrow pure {
        enum fixed = Qualifiers.const_ | Qualifiers.immutable_;
        return (type.qualifiers & fixed) != 0;
    }
}


// The variable that the node at `node` declares.
package Meaning declaredVariable(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.definitions: whereDefined;
    import snakebite.language.definition: storageFor;

    const parts = scope_.parts!StaticVariableParts(node);
    // Not `auto`, which is `const` here: `typeOf` can set it.
    Meaning initial = Meaning.unset;
    const type = typeOf(elaboration, scope_, parts, initial);
    if (type.isNull)
        return Meaning.invalid;
    const record = scope_.variableAt(parts.record);
    // dmd: "cannot use template to add field to aggregate".
    if (record.isLikeField && type.get.qualifiers != Qualifiers.none)
        return Meaning.invalid;
    if (elaboration.hasInout(type.get))
        scope_.notImplemented(node, "an `inout` variable of a module");
    // `auto`: it gets what follows from the declaration.
    auto variable = DeclaredVariable(
        type: type.get,
        module_: scope_.module_,
        instance: scope_.instance,
        node: node,
        name: scope_.identifierAt(parts.name),
        record: record,
        state: initial == Meaning.unset
            ? DeclaredVariable.State.unread
            : DeclaredVariable.State.valid,
        initial: initial,
    );
    variable.hasSymbol =
        storageFor(whereDefined(elaboration, variable)).isOfSymbol;
    return Meaning(elaboration.addVariable(variable));
}


// The type of the variable with the parts `parts`, or null when it is not
// valid. D takes the type of the value when the text has no type, and `initial`
// is then that value if it is a constant: nothing reads it one more time.
private imported!"std.typecons".Nullable!Type typeOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in StaticVariableParts parts,
    ref Meaning initial,
) {
    import snakebite.frontends.rules.compiletime: typeAt;
    import snakebite.frontends.rules.elaboration: Reads;
    import snakebite.frontends.rules.checking: ofValue;
    import snakebite.frontends.rules.expressions:
        anyOperand, implicitlyConverted;
    import snakebite.frontends.rules.statements: qualifiersOfInferred;
    import std.typecons: nullable, Nullable;

    const qualifiers = qualifiersOfInferred(scope_, parts.type);
    if (qualifiers.isNull) {
        const type = typeAt(elaboration, scope_, parts.type);
        const isType = !type.isNull && !type.get.isAny(BasicType.void_);
        return isType ? type : Nullable!Type.init;
    }
    // `auto`: the rules change it.
    auto outside = Outside!Lookup(elaboration);
    // DMD reads an inferred static initializer in a condition scope.
    const inside = scope_.reading(Reads.whatDecides);
    // `auto`: as `outside`.
    auto reading = outside.reading(inside);
    const value = anyOperand(reading, parts.initializer);
    if (reading.isInvalid || value.type.isAny(BasicType.void_))
        return Nullable!Type.init;
    if (value.type.isFixed)
        checkNamedIsTyped(elaboration, scope_, parts.initializer);
    // Not `auto`, which is `const` here: `nullable` keeps a qualifier.
    Type type = elaboration.qualified(value.type, qualifiers.get);
    if (value.isConstant && (value.isNumber || value.isText)) {
        const node = parts.initializer;
        initial = ofValue(
            elaboration,
            implicitlyConverted(reading, value, type, node),
        );
    }
    return type.nullable;
}


// The state of the rules while they read a value that is not a part of what
// asks for it: the function that uses a variable does not run its value. The
// end of this object gives the rules their state back.
private struct Outside(Lookup) {
    import snakebite.frontends.syntax.representation: FunctionAttributes;

    private Elaboration!Lookup* _elaboration;
    private FunctionAttributes _promises;
    private bool _isInTypeof;

    @disable this(this);

    private this(return ref Elaboration!Lookup elaboration) {
        _elaboration = &elaboration;
        _promises = elaboration.promises;
        _isInTypeof = elaboration.isInTypeof;
        elaboration.promises = FunctionAttributes.init;
        elaboration.isInTypeof = false;
    }

    private ~this() {
        _elaboration.promises = _promises;
        _elaboration.isInTypeof = _isInTypeof;
    }

    private auto reading(in Scope scope_) {
        import snakebite.frontends.rules.checking: checkingOf;

        return checkingOf(*_elaboration, scope_);
    }
}


// Whether the declaration of the variable at `index` is valid.
package bool isValidVariable(Lookup)(
    ref Elaboration!Lookup elaboration,
    in VariableIndex index,
) {
    if (!demandInitial(elaboration, index))
        return false;
    const variable = elaboration.variableAt(index);
    // Only the bytes show that each part is valid.
    const isRead = variable.initial.isValue
        || !hasInitializer(elaboration, variable)
        || !elaboration.isRoot(variable.module_);
    return isRead || demandAddress(elaboration, index);
}


// Finds the value that the variable at `index` gets. The result says whether
// it is valid.
private bool demandInitial(Lookup)(
    ref Elaboration!Lookup elaboration,
    in VariableIndex index,
) {
    import snakebite.frontends.rules.elaboration: orderOfAnalysis;

    alias State = DeclaredVariable.State;

    const variable = elaboration.variableAt(index);
    if (variable.state == State.inProgress)
        elaboration.scopeOf(variable)
            .notImplemented(variable.node, orderOfAnalysis);
    if (variable.state != State.unread)
        return variable.state == State.valid;
    const own = elaboration.scopeOf(variable);
    const isLater = isInitialReadLater(elaboration, variable);
    const atDeclaration = elaboration.analyseAt(
        own,
        own.positionOf(variable.node),
        /*isAtDeclaration*/ variable.instance.isNone && !isLater,
    );
    elaboration.variableAt(index).state = State.inProgress;
    // `auto`: the rules change it.
    auto outside = Outside!Lookup(elaboration);
    const isValid = readInitial(elaboration, index, isLater);
    // dmd reads the value of a variable that is not fixed after all the
    // declarations.
    if (!isValid && !variable.isFixed && variable.instance.isNone
            && own.isWaiting)
        own.notImplemented(
            variable.node,
            "a variable whose value can use a later mixin or `static if`",
        );
    elaboration.variableAt(index).state = isValid ? State.valid : State.invalid;
    return isValid;
}


private bool readInitial(Lookup)(
    ref Elaboration!Lookup elaboration,
    in VariableIndex index,
    in bool isLater,
) {
    import snakebite.frontends.rules.aggregates: hasDefault;

    const variable = elaboration.variableAt(index);
    const scope_ = elaboration.scopeOf(variable);
    const parts = scope_.parts!StaticVariableParts(variable.node);
    if (scope_.isAbsent(parts.initializer))
        return variable.record.isExtern || variable.record.isUninitialized
            || hasDefault(elaboration, variable.type);
    if (!elaboration.isOfFunctions(variable.type))
        scope_.notImplemented(variable.node, "a variable of this type");
    if (isInParts(elaboration, scope_, parts.initializer, variable.type))
        return true;
    const later = elaboration.readLater(isLater);
    const meaning =
        valueAt(elaboration, scope_, parts.initializer, variable.type);
    elaboration.variableAt(index).initial = meaning;
    return meaning.isValid;
}


// Whether dmd reads the value of `variable` after the declarations around the
// variable, or when something asks for it. It reads the value of a constant of
// a module, and one that gives the variable its type, at the declaration.
package bool isInitialReadLater(Lookup)(
    ref Elaboration!Lookup elaboration,
    in DeclaredVariable variable,
) {
    enum fixed = Qualifiers.const_ | Qualifiers.immutable_;

    const scope_ = elaboration.scopeOf(variable);
    const parts = scope_.parts!StaticVariableParts(variable.node);
    if (scope_.isAbsent(parts.type))
        return false;
    if (scope_.instance.isNone)
        return !(variable.type.qualifiers & fixed);
    const around = &elaboration.templateOf(scope_.instance);
    // The text of a function has no later names.
    return around.hasMembers
        || (!around.isFunction && !(variable.type.qualifiers & fixed));
}


// Whether the value at `node` for a variable of `type` has no meaning of its
// own: only `writeValue` reads it then, and reads its parts one by one.
private bool isInParts(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    const kind = scope_.node(node).kind;
    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case staticArray, struct_, union_:
            return true;
        case dynamicArray:
            return kind == Node.Kind.arrayLiteral;
        case pointer:
            return kind == Node.Kind.string_ || kind == Node.Kind.addressOf;
        case basic, enum_, associativeArray, class_, interface_,
                functionLiteral, function_, delegate_, parameter, placeholder:
            return false;
    }
}


// The value at `node`, which D knows at compile time, as the value that a
// variable of `type` gets.
private Meaning valueAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.arrays: IsInitial, valueFor;
    import snakebite.frontends.rules.checking:
        checkingOf, convertedMeaning, ofValue;

    // dmd permits it only for a value at compile time.
    if (scope_.node(node).kind == Node.Kind.arrayLiteral
            && elaboration.kindOf(type) == TypeTable.Kind.pointer)
        scope_.notImplemented(node, "an array literal as a pointer");
    // `auto`: the rules change it.
    auto reading = checkingOf(elaboration, scope_);
    const value = valueFor(reading, node, type, IsInitial.yes);
    if (!reading.isInvalid && value.isConstant)
        return ofValue(elaboration, value);
    // dmd runs the expression before it converts the value, so the type of the
    // expression does not say what is valid.
    if (reading.isInvalid && !needsRun(elaboration, scope_, node))
        return Meaning.invalid;
    const result = valueOfRun(elaboration, scope_, node, type);
    return result.isValid
        ? convertedMeaning(elaboration, scope_, result, type, node)
        : Meaning.invalid;
}


// Whether the expression at `node` is valid and no constant.
private bool needsRun(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.checking: checkingOf;
    import snakebite.frontends.rules.expressions: anyOperand;

    // `auto`: the rules change it.
    auto reading = checkingOf(elaboration, scope_);
    const value = anyOperand(reading, node);
    return !reading.isInvalid && value.isUsable && !value.isConstant;
}


// The value of the expression at `node`, which is valid and no constant, for a
// variable of `type`.
private Meaning valueOfRun(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.compiletime: oneMeaningOf;
    import snakebite.frontends.rules.evaluation: evaluated;
    import std.typecons: Nullable;

    const isName = scope_.node(node).isIdentifier;
    // Another variable, which can change, has no value now.
    if (isName && !oneMeaningOf(elaboration, scope_, node).isValid)
        return Meaning.invalid;
    return evaluated(elaboration, scope_, node, Nullable!Type(type));
}


// The value at compile time of the variable at `index`, which `node` names. D
// has one for a variable that cannot change.
package Meaning ofVariable(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in VariableIndex index,
    in NodeIndex node,
) {
    const variable = elaboration.variableAt(index);
    if (!variable.isFixed || variable.record.isExtern)
        return Meaning.invalid;
    if (elaboration.isInAttribute)
        checkIsTyped(elaboration, variable, scope_, node);
    if (!demandInitial(elaboration, index))
        return Meaning.invalid;
    const initial = elaboration.variableAt(index).initial;
    if (initial == Meaning.unset)
        scope_.notImplemented(node, "the value of this variable");
    return initial;
}


// Stops when dmd can read the type of `variable` at `node` before it gives the
// variable the qualifiers that are before the type: `im` is an `int` in
// `enum a = im; immutable int im = 1;`. After that it is an `immutable(int)`,
// and an earlier use can ask for the variable first.
package void checkIsTyped(Lookup)(
    ref Elaboration!Lookup elaboration,
    in DeclaredVariable variable,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.statements: qualifiersOfInferred;

    const place = elaboration.analysisPlace;
    if (place.module_ != variable.module_ || !variable.instance.isNone)
        return;
    const own = elaboration.scopeOf(variable);
    const type = own.parts!StaticVariableParts(variable.node).type;
    if (own.node(type).kind != Node.Kind.qualified
            || !qualifiersOfInferred(own, type).isNull)
        return;
    const position = own.source.placeInFile(own.positionOf(variable.node));
    if (position >= place.position)
        scope_.notImplemented(
            node,
            "the type of a variable with a qualifier before its declaration",
        );
}


// As above, for the variable that the expression at `node`, whose type a
// declaration takes, names. Another expression needs no check.
package void checkNamedIsTyped(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: isName, meaningOf;
    import snakebite.frontends.rules.mixins: unmixed;

    const part = unmixed(elaboration, scope_, node);
    if (part.isNone || !isName(scope_.node(part).kind))
        return;
    const named = meaningOf(elaboration, scope_, part);
    if (named.isVariable)
        checkIsTyped(
            elaboration,
            elaboration.variableAt(named.variable),
            scope_,
            part,
        );
}


// The value of the variable at `index`, which the expression at `node` names.
package Value variableValue(Reading)(
    ref Reading reading,
    in VariableIndex index,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.checking: valueOfTyped;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const variable = elaboration.variableAt(index);
    const basic = variable.type.basicOfValues;
    // D reads a string for its text only where it needs a constant.
    const isText = !Reading.hasCode && !reading.isOfBody
        && isOfCharacters(elaboration.types, variable.type);
    const isKnown = variable.isFixed && (basic.isNumberOrVoid || isText)
        && !variable.record.isExtern && hasInitializer(*elaboration, variable);
    if (!isKnown)
        return storedVariable(reading, index, node);
    if (elaboration.isInAttribute)
        checkIsTyped(*elaboration, variable, reading.source, node);
    if (!demandInitial(*elaboration, index))
        return reading.invalid;
    const initial = elaboration.variableAt(index).initial;
    if (!initial.isValue)
        return storedVariable(reading, index, node);
    // `auto`: it is the value of a variable.
    auto value = valueOfTyped(elaboration.valueOf(initial));
    if (isText) {
        // D does not know the elements of an array literal in a variable.
        if (value.isText && elaboration.canBeLiteral(value.text))
            return storedVariable(reading, index, node);
        reading.fixedSlice = FixedSlice(node, Nullable!VariableIndex(index));
    }
    value.addressable = Addressable.yes;
    return value;
}


// Whether `type` is a slice of characters.
private bool isOfCharacters(ref TypeTable types, in Type type)
    @safe nothrow pure
{
    import snakebite.frontends.rules.strings: isCharacter;

    if (types.kindOf(type) != TypeTable.Kind.dynamicArray)
        return false;
    return types.nextOf(type).isCharacter;
}


private bool hasInitializer(Lookup)(
    ref Elaboration!Lookup elaboration,
    in DeclaredVariable variable,
) {
    const scope_ = elaboration.scopeOf(variable);
    const parts = scope_.parts!StaticVariableParts(variable.node);
    return !scope_.isAbsent(parts.initializer);
}


// The storage of the variable at `index`, which the expression at `node` names.
package Value storedVariable(Reading)(
    ref Reading reading,
    in VariableIndex index,
    in NodeIndex node,
) {
    import snakebite.backends.bytecode.writer: CodeWriter;
    import snakebite.frontends.rules.evaluation: stopNext, StoppedOperation;
    import snakebite.frontends.rules.expressions: checkRunnable;
    import snakebite.frontends.rules.value: Access;
    import snakebite.native.value: TypeFacts;

    const variable = reading.elaboration.variableAt(index);
    noteUse(reading, variable);
    if (variable.type.isFixed)
        reading.fixedSlice = FixedSlice(node, Nullable!VariableIndex(index));
    const place = reading.reserveTemporary(TypeFacts.pointer);
    // `auto`: it gets the access.
    auto value =
        Value.ofStorage(CodeWriter.placeBehind(place), variable.type);
    value.access = Access.behindPointer;
    checkRunnable(reading, value, node);
    stopNext(reading, node, StoppedOperation.moduleVariable);
    static if (Reading.hasCode) {
        if (!demandAddress(*reading.elaboration, index))
            return reading.invalid;
        const address = reading.elaboration.variableAt(index)._address;
        if (variable.isThreadLocal) {
            reading.loadThreadAddress(place, address);
            reading.addThreadAddress;
        } else
            reading.loadFixedAddress(place, address);
    }
    return value;
}


// The number of elements of `slice`, which the expression at `node` is, or null
// when D does not take it for a constant. D does so for a string, and for the
// array literal or the `null` of a `static immutable` variable
// (`visitArrayLength` in `optimize.d` of dmd).
package Nullable!size_t numElementsOf(Reading)(
    ref Reading reading,
    in FixedSlice slice,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.checking: valueOfTyped;
    import std.range: walkLength;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (slice.isJoined)
        reading.notImplemented(node, "the length of a `~` of such strings");
    if (slice.variable.isNull)
        return Nullable!size_t(slice.numElements);
    const index = slice.variable.get;
    const variable = elaboration.variableAt(index);
    if (variable.record.isExtern || !hasInitializer(*elaboration, variable))
        return Nullable!size_t.init;
    const scope_ = elaboration.scopeOf(variable);
    const initializer =
        scope_.parts!StaticVariableParts(variable.node).initializer;
    const takesLiteral = !slice.isCast && variable.record.isStatic
        && (variable.type.qualifiers & Qualifiers.immutable_);
    const isLiteral = scope_.node(initializer).kind == Node.Kind.arrayLiteral;
    if (isLiteral && !takesLiteral)
        return Nullable!size_t.init;
    if (!demandInitial(*elaboration, index)) {
        reading.invalid;
        return Nullable!size_t.init;
    }
    const initial = elaboration.variableAt(index).initial;
    if (initial == Meaning.unset)
        return takesLiteral
            ? Nullable!size_t(scope_.children(initializer).walkLength)
            : Nullable!size_t.init;
    const value = valueOfTyped(elaboration.valueOf(initial));
    if (slice.isCast && value.isConstant && !value.isText)
        reading.notImplemented(node, "the length of a cast of `null`");
    if (!takesLiteral && !isString(*elaboration, value))
        return Nullable!size_t.init;
    if (value.isText)
        return Nullable!size_t(reading.lengthOfText(value));
    if (!value.isConstant)
        reading.notImplemented(node, "the length of this variable");
    // The one constant that is a slice and no string is `null`.
    return Nullable!size_t(0);
}


// Whether `value` is a constant string.
private bool isString(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Value value,
) {
    import snakebite.frontends.rules.strings: isCharacter;

    return value.isText && elaboration.nextOf(value.type).isCharacter;
}


// The length, when D takes it for a constant, of a variable of a function that
// is not `static`, that cannot change, and that gets `value`.
package Nullable!(imported!"snakebite.frontends.rules.ranges".Range) lengthOfLocal(Reading)(
    ref Reading reading,
    in Value value,
) {
    import snakebite.frontends.rules.ranges: Range;
    import std.typecons: nullable;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const isSlice =
        elaboration.kindOf(value.type) == TypeTable.Kind.dynamicArray;
    return isSlice && isString(*elaboration, value)
        ? Range.ofConstant(reading.lengthOfText(value), BasicType.ulong_)
            .nullable
        : Nullable!Range.init;
}


// Records what the use of `variable` says of the function: see `checkPurity`
// of dmd.
private void noteUse(Reading)(
    ref Reading reading,
    in DeclaredVariable variable,
) {
    import snakebite.frontends.rules.aggregates: demandFields;
    import snakebite.frontends.rules.typetable: isAggregate;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const type = variable.type;
    if (type.qualifiers & Qualifiers.immutable_)
        return;
    if (variable.isFixed) {
        const fixed = elaboration.qualified(type, Qualifiers.immutable_);
        if (conversionOf(*elaboration, type, fixed) != Match.none)
            return;
    }
    if (variable.record.isGshared)
        reading.findings.safe = Finding.broken;
    const isEmpty = elaboration.kindOf(type).isAggregate
        && demandFields(*elaboration, type).isEmpty;
    if (!isEmpty)
        reading.findings.pure_ = Finding.broken;
}


// Gives the variable at `index` its storage when nothing did before. The result
// says whether its declaration is valid.
private bool demandAddress(Lookup)(
    ref Elaboration!Lookup elaboration,
    in VariableIndex index,
) {
    import snakebite.frontends.rules.definitions: whereDefined;
    import snakebite.frontends.rules.layouts: factsOf;
    import snakebite.frontends.rules.mangling: symbolOf;
    import snakebite.language.definition: storageFor;
    import snakebite.native.staticstore: Placed;

    const variable = elaboration.variableAt(index);
    if (!variable._address.isNull)
        return true;
    checkSymbol(elaboration, index);
    Placed own;
    if (storageFor(whereDefined(elaboration, variable)).isOwn) {
        if (!demandInitial(elaboration, index))
            return false;
        own = elaboration.staticData(factsOf(
            elaboration,
            elaboration.scopeOf(variable),
            variable.type,
        ));
    }
    // The value can point to a function that uses the variable.
    elaboration.variableAt(index)._address =
        elaboration.addressOfStorage(index, own);
    if (own.ptr is null && variable.hasSymbol)
        elaboration.noteOutside(
            symbolOf(elaboration, variable),
            variable.module_,
            variable.node,
        );
    if (own.ptr is null
            || writeInitialOf(elaboration, index, cast(ubyte[]) own.bytes))
        return true;
    elaboration.variableAt(index)._address = Address.init;
    return false;
}


// Stops when the variable at `index` needs a symbol that is not its name alone:
// dmd gives a number to the second one with a name in one function.
private void checkSymbol(Lookup)(
    ref Elaboration!Lookup elaboration,
    in VariableIndex index,
) {
    const variable = elaboration.variableAt(index);
    if (!variable.hasSymbol || variable.instance.isNone
            || !elaboration.templateOf(variable.instance).isFunction)
        return;
    foreach (other; elaboration.variableIndices) {
        const each = elaboration.variableAt(other);
        if (other != index && each.instance == variable.instance
                && each.name == variable.name)
            elaboration.scopeOf(variable).notImplemented(
                variable.node,
                "two variables with one name in a function",
            );
    }
}


// Writes the value that the variable at `index` gets to `bytes`, which are
// zero. The result says whether it is valid.
private bool writeInitialOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in VariableIndex index,
    scope ubyte[] bytes,
) {
    import snakebite.frontends.rules.images: placeInData, writeToData;
    import snakebite.frontends.rules.initials: writeInitial;

    const variable = elaboration.variableAt(index);
    // Native code has zeros for `= void`.
    if (variable.record.isUninitialized)
        return true;
    const scope_ = elaboration.scopeOf(variable);
    if (variable.initial.isValue) {
        const value = elaboration.valueOf(variable.initial);
        writeToData(elaboration, scope_, value, bytes);
        return true;
    }
    if (!hasInitializer(elaboration, variable)) {
        writeInitial(elaboration, scope_, variable.type, bytes);
        placeInData(elaboration, scope_, variable.type, bytes);
        return true;
    }
    // `auto`: the rules change it.
    auto outside = Outside!Lookup(elaboration);
    const node = scope_.parts!StaticVariableParts(variable.node).initializer;
    const later =
        elaboration.readLater(isInitialReadLater(elaboration, variable));
    return writeValue(
        elaboration,
        scope_,
        node,
        variable.type,
        IsPart.no,
        bytes,
    );
}


// Whether a value is a part of a literal of a struct. An array literal gives
// each element of such an array a value; that of a variable can give fewer.
private enum IsPart : bool {
    no,
    yes,
}


// Writes the value at `node`, which a variable or a part of one with the type
// `type` gets, to `bytes`. They are zero. The result says whether it is valid.
private bool writeValue(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
    in IsPart isPart,
    scope ubyte[] bytes,
) {
    import snakebite.frontends.rules.images: writeToData;

    const isArrayLiteral =
        scope_.node(node).kind == Node.Kind.arrayLiteral;
    final switch (elaboration.kindOf(type)) with (TypeTable.Kind) {
        case staticArray:
            return isArrayLiteral
                ? writeArray(elaboration, scope_, node, type, isPart, bytes)
                : fillArray(elaboration, scope_, node, type, isPart, bytes);
        case dynamicArray:
            if (isArrayLiteral)
                return writeSlice(
                    elaboration,
                    scope_,
                    node,
                    type,
                    isPart,
                    bytes,
                );
            break;
        case struct_, union_:
            if (isStructLiteral(elaboration, scope_, node, type))
                return writeStruct(elaboration, scope_, node, type, bytes);
            break;
        case pointer:
            if (scope_.node(node).kind == Node.Kind.string_)
                return writePointer(elaboration, scope_, node, type, bytes);
            if (scope_.node(node).kind == Node.Kind.addressOf)
                return writeAddress(elaboration, scope_, node, type, bytes);
            break;
        case basic, enum_, associativeArray, class_, interface_,
                functionLiteral, function_, delegate_, parameter, placeholder:
            break;
    }
    const meaning = valueAt(elaboration, scope_, node, type);
    if (meaning.isValue)
        writeToData(elaboration, scope_, elaboration.valueOf(meaning), bytes);
    return meaning.isValid;
}


// As `writeValue`, for the array literal at `node` and the static array `type`.
private bool writeArray(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
    in IsPart isPart,
    scope ubyte[] bytes,
) {
    import snakebite.frontends.rules.aggregates: hasDefault;
    import snakebite.frontends.rules.images: placeInData;
    import snakebite.frontends.rules.initials: writeInitial;
    import snakebite.frontends.rules.layouts: factsOf;
    import std.range: walkLength;

    const element = elaboration.nextOf(type);
    const numElements = scope_.children(node).walkLength;
    const length = elaboration.lengthOf(type);
    if (numElements > length || (isPart && numElements != length))
        return false;
    if (numElements < length && !hasDefault(elaboration, element))
        return false;
    const size = factsOf(elaboration, scope_, element).size;
    const end = numElements * size;
    if (!writeElements(
            elaboration,
            scope_,
            node,
            element,
            isPart,
            bytes[0 .. end],
        ))
        return false;
    foreach (i; numElements .. length) {
        // `auto`: it gets the value.
        auto own = bytes[i * size .. (i + 1) * size];
        writeInitial(elaboration, scope_, element, own);
        placeInData(elaboration, scope_, element, own);
    }
    return true;
}


// As `writeArray`, for the slice `type`. The elements get storage of their own.
private bool writeSlice(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
    in IsPart isPart,
    scope ubyte[] bytes,
) {
    import snakebite.frontends.rules.images: wordAt;
    import snakebite.frontends.rules.initials: writeWord;
    import snakebite.frontends.rules.layouts: factsOf;
    import snakebite.native.value:
        arrayLengthOffset, arrayPointerOffset, TypeFacts;
    import std.range: walkLength;

    const numElements = scope_.children(node).walkLength;
    if (numElements == 0)
        return true;
    const element = elaboration.nextOf(type);
    const facts = factsOf(elaboration, scope_, element);
    const TypeFacts storageFacts = {
        size: facts.size * numElements,
        alignment: facts.alignment,
        canHoldAddress: facts.canHoldAddress,
    };
    // `auto`: it gets the elements.
    auto elements = elaboration.staticData(storageFacts);
    writeWord(numElements, wordAt(bytes, arrayLengthOffset));
    writeWord(
        cast(size_t) elements.ptr,
        wordAt(bytes, arrayPointerOffset),
    );
    return writeElements(
        elaboration,
        scope_,
        node,
        element,
        isPart,
        cast(ubyte[]) elements.bytes,
    );
}


// Writes the values in the array literal at `node`, whose elements have the
// type `element`, to `bytes`.
private bool writeElements(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type element,
    in IsPart isPart,
    scope ubyte[] bytes,
) {
    import snakebite.frontends.rules.layouts: factsOf;

    const size = factsOf(elaboration, scope_, element).size;
    size_t start;
    foreach (child; scope_.children(node)) {
        const end = start + size;
        const isValid = writeValue(
            elaboration,
            scope_,
            child,
            element,
            isPart,
            bytes[start .. end],
        );
        if (!isValid)
            return false;
        start = end;
    }
    return true;
}


// As `writeValue`, for a value at `node` that is no array literal and the
// static array `type`: each element can get the value.
private bool fillArray(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
    in IsPart isPart,
    scope ubyte[] bytes,
) {
    import snakebite.frontends.rules.arrays: filledElement, IsInitial;
    import snakebite.frontends.rules.checking:
        checkingOf, stopAtRuntime, valueOfTyped;
    import snakebite.frontends.rules.expressions:
        anyOperand, implicitlyConverted;
    import snakebite.frontends.rules.images: writeToData;
    import snakebite.frontends.rules.layouts: factsOf;
    import snakebite.frontends.rules.meanings: TypedValue;

    // `auto`: the rules change it.
    auto reading = checkingOf(elaboration, scope_);
    // `auto`: a run can give it.
    auto value = reading.readFolded(node, () => anyOperand(reading, node));
    if (reading.isInvalid)
        return false;
    if (!value.isConstant) {
        const result = valueOfRun(elaboration, scope_, node, type);
        if (!result.isValid)
            return false;
        value = valueOfTyped(elaboration.valueOf(result));
    }
    const element = filledElement(reading, value, type, IsInitial.yes, node);
    if (isPart && !element.isNull)
        scope_.notImplemented(
            node,
            "one value for an array in the literal of a struct",
        );
    const target = element.get(type);
    const converted = implicitlyConverted(reading, value, target, node);
    if (reading.isInvalid)
        return false;
    if (!converted.isConstant)
        stopAtRuntime(scope_, node);
    const constant = TypedValue(converted.type, converted.constant);
    const size = factsOf(elaboration, scope_, target).size;
    // `auto`: the loop makes it shorter.
    for (auto rest = bytes; rest.length != 0; rest = rest[size .. $])
        writeToData(elaboration, scope_, constant, rest[0 .. size]);
    return true;
}


// Whether the expression at `node` is `S(a, b)`, where `S` is the struct or the
// union `type` and has no constructor.
private bool isStructLiteral(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    import snakebite.frontends.rules.aggregates: declares;
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.syntax.identifiers: Identifiers;

    if (scope_.node(node).kind != Node.Kind.call)
        return false;
    const callee = scope_.firstChild(node);
    const item = scope_.node(callee);
    if (item.kind == Node.Kind.absent)
        scope_.notImplemented(node, "`{ a, b }` for a variable of a module");
    const isName =
        item.isIdentifier || item.kind == Node.Kind.moduleScope;
    if (!isName)
        return false;
    const meaning = meaningOf(elaboration, scope_, callee);
    return meaning.isType && meaning.type.unqualified == type.unqualified
        && !declares(elaboration, type, Identifiers.WellKnown.__ctor_);
}


// As `writeValue`, for `S(a, b)` at `node`: see `structLiteral`.
private bool writeStruct(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
    scope ubyte[] bytes,
) {
    import snakebite.frontends.rules.aggregates:
        canBeAbsent, demandFields, hasDefault;
    import snakebite.frontends.rules.images: placeInData;
    import snakebite.frontends.rules.initials: bytesOfField, writeField;
    import std.range: walkLength;

    const aggregate = demandFields(elaboration, type);
    if (!aggregate.contextFunction.isNone)
        scope_.notImplemented(
            node,
            "a variable of a struct that uses the variables of a function",
        );
    // `auto`: a loop goes over it.
    auto arguments = scope_.childrenAfter(node, scope_.firstChild(node));
    const numArguments = arguments.save.walkLength;
    if (numArguments > aggregate.numFields
            || (numArguments == 0 && !hasDefault(elaboration, type)))
        return false;
    const isUnion = elaboration.kindOf(type) == TypeTable.Kind.union_;
    if (isUnion && numArguments > 1)
        scope_.notImplemented(node, "a union with a value for two fields");
    // `auto`: the arguments take the first ones.
    auto fields = aggregate.declared;
    foreach (argument; arguments) {
        if (scope_.node(argument).kind == Node.Kind.namedArgument)
            scope_.notImplemented(argument, "a named value of a variable");
        const index = fields.front;
        fields.popFront;
        const field = elaboration
            .qualified(elaboration.field(index).type, type.qualifiers);
        const isValid = writeValue(
            elaboration,
            scope_,
            argument,
            field,
            IsPart.yes,
            bytesOfField(elaboration, scope_, index, bytes),
        );
        if (!isValid)
            return false;
    }
    // The first field gives a union its value.
    if (isUnion && numArguments != 0)
        return true;
    foreach (index; fields) {
        if (!canBeAbsent(elaboration, type, index))
            return false;
        writeField(elaboration, scope_, type, index, bytes);
        placeInData(
            elaboration,
            scope_,
            elaboration.field(index).type,
            bytesOfField(elaboration, scope_, index, bytes),
        );
        if (isUnion)
            break;
    }
    return true;
}


// As `writeValue`, for the string literal at `node` and the pointer `type`.
private bool writePointer(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
    scope ubyte[] bytes,
) {
    import snakebite.frontends.rules.checking: checkingOf;
    import snakebite.frontends.rules.expressions:
        anyOperand, implicitlyConverted;
    import snakebite.frontends.rules.images: addressInData;
    import snakebite.frontends.rules.initials: writeWord;

    // `auto`: the rules change it.
    auto reading = checkingOf(elaboration, scope_);
    const value = anyOperand(reading, node);
    implicitlyConverted(reading, value, type, node);
    if (reading.isInvalid)
        return false;
    const character = elaboration.nextOf(type);
    const isSameCharacter = elaboration.nextOf(value.type).unqualified
        == character.unqualified;
    if (!isSameCharacter)
        scope_.notImplemented(node, "a string with other characters");
    writeWord(
        addressInData(elaboration, scope_, value.text, character),
        bytes,
    );
    return true;
}


// As `writeValue`, for the `&a` at `node` and the pointer `type`.
private bool writeAddress(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
    scope ubyte[] bytes,
) {
    import snakebite.frontends.rules.checking: checkingOf, stopAtRuntime;
    import snakebite.frontends.rules.compiletime: meaningOf;
    import snakebite.frontends.rules.entities: pointedFunction;
    import snakebite.frontends.rules.expressions: implicitlyConverted;
    import snakebite.frontends.rules.initials: writeWord;
    import snakebite.frontends.rules.nativecalls: addressOf;
    import snakebite.frontends.rules.plainfunctions: areFunctions;

    const operand = scope_.firstChild(node);
    const item = scope_.node(operand);
    const isName =
        item.isIdentifier || item.kind == Node.Kind.moduleScope;
    if (!isName)
        stopAtRuntime(scope_, node);
    const meaning = meaningOf(elaboration, scope_, operand);
    if (!meaning.isValid)
        return false;
    const isFunction = meaning.isFunction
        || (meaning.isSymbol && areFunctions(elaboration, meaning));
    if (!isFunction)
        stopAtRuntime(scope_, node);
    // `auto`: the rules change it.
    auto reading = checkingOf(elaboration, scope_);
    const pointed = pointedFunction(reading, node, meaning);
    if (reading.isInvalid)
        return false;
    const place = reading.temporary(pointed.type);
    const pointer = Value.ofPlace(place, pointed.type);
    implicitlyConverted(reading, pointer, type, node);
    if (reading.isInvalid)
        return false;
    // The word of a compiled function is known only after the linker.
    if (elaboration.functionAt(pointed.function_).isCompiled)
        scope_.notImplemented(node, "the address of a compiled function");
    writeWord(addressOf(elaboration, pointed.function_).word, bytes);
    return true;
}
