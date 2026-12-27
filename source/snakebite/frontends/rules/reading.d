module snakebite.frontends.rules.reading;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.functions: DeclaredFunction, Findings;
import snakebite.frontends.rules.meanings: FunctionIndex, LocalIndex;
import snakebite.frontends.rules.ranges: Range;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, Children, FunctionAttributes, LeftChain, Node, Operator;
import snakebite.backends.bytecode.vm: AddressOf;
import snakebite.native.address: Address;
import snakebite.native.value: TypeFacts;
import std.typecons: Nullable;


// The jumps that leave a loop, or go to its next iteration.
package struct Loop {
    package CodeWriter.PendingJumps breaks;
    package CodeWriter.PendingJumps continues;
}


// The code of one part of an expression.
package struct Code {
    package CodeWriter.Part place;
    alias place this;
    // Whether it has an effect: see `Reading.runsOnceSince`.
    package bool runsOnce;
}


// The turn of a part of an expression: where its code starts, and what the code
// before it does.
package struct CodeTurn {
    package CodeWriter.Position place;
    // The number of effects and calls.
    private size_t _numChanges;
}


// What the rules give an instruction for the place of a result that
// `Reading.store` places later.
package enum unplaced = CodeWriter.Destination.init;


package CodeWriter.Destination placeAt(in size_t offset)
    @safe @nogc nothrow pure
{
    return CodeWriter.Destination(offset);
}


// The rules of D read the body of one function, or one expression, and write
// the code at once. This is the state of that work.
//
// `Lookup` is the one of the elaboration. `Writer` is a `CodeWriter`, or
// `NoCode` for a part of the program that nothing runs.
package struct Reading(Lookup, Writer) {
    // Whether something can run the code.
    package enum bool hasCode = is(Writer == CodeWriter);

    private Elaboration!Lookup* _elaboration;
    // Where the names of the source have their meaning.
    package Scope source;
    // The rules write code through the reading.
    package Writer writer;
    alias writer this;

    package Findings findings;
    // Whether the first `return` gave the function its type.
    package bool infersType;
    // What the function says of itself, and what its body has to keep.
    package FunctionAttributes promises;
    // Whether the attributes of the functions that the body calls count.
    package bool needsAttributes;
    // The function whose body this reads, or none for an expression or a
    // function literal.
    package FunctionIndex function_;
    // The first of the locals that belong to the function or to the function
    // literal. Those before it belong to the functions around it.
    package LocalIndex firstOwn;
    // Whether the function returns the place of a value.
    package bool returnsPlace;
    // The expression that an assignment changes, or none. When it is a call
    // with no parentheses, D first looks for a function that takes the value.
    package NodeIndex target;
    // The value that `target` gets, or none for an operator that changes it.
    package NodeIndex assigned;
    // Where the value of the next expression goes, or null: a literal is made
    // there.
    package CodeWriter.Destination wanted;
    // The innermost loop, when the statement is in one.
    package Nullable!Loop loop;
    // The value of `$`, or one with no use when the expression is in no index.
    package Value dollar;
    // How many operations with a side effect the code has: an assignment or a
    // call. dmd drops some expressions that have none.
    private size_t _numEffects;
    // How many calls the code has that dmd can take for ones with no side
    // effect, and the last one.
    private size_t _numPureCalls;
    private NodeIndex _pureCall;
    // How many calls the code has that dmd takes as able to throw. It takes a
    // call of a function in its own body as one that cannot.
    private size_t _numThrowing;
    // How many operations the code has for which dmd makes a call or an
    // assignment that the source does not show.
    private size_t _numHidden;
    // Whether the expression is a part that dmd does not fold the constants
    // of, such as the arm of `true ? a : b` that is not chosen.
    private bool _isUnfolded;
    // How many operations such parts have that dmd refuses when it folds them.
    private size_t _numUnfoldable;

    package this(
        Elaboration!Lookup* elaboration,
        in Scope source,
        Writer writer,
    ) {
        _elaboration = elaboration;
        this.source = source;
        this.writer = writer;
    }

    package Elaboration!Lookup* elaboration() {
        return _elaboration;
    }

    package bool isOwn(in LocalIndex local) const @safe @nogc nothrow pure {
        return local.value >= firstOwn.value;
    }

    // Whether the source says that the function is `@safe`.
    package bool isWrittenSafe() {
        import snakebite.frontends.syntax.representation: Safety;

        if (function_.isNone)
            return false;
        const instance = elaboration.functionAt(function_).instance;
        return elaboration.templateOf(instance).attributes.safety
            == Safety.safe;
    }

    // Whether the rules found an error. Nothing uses the code that they wrote,
    // and they read no more of the body.
    package bool isInvalid() const @safe @nogc nothrow pure {
        return writer.isAbandoned;
    }

    // The rules found an error, in an expression when the result is used.
    package Value invalid() @safe @nogc nothrow pure {
        writer.abandon;
        return Value.init;
    }

    package Node node(in NodeIndex index) const @safe @nogc nothrow pure {
        return source.node(index);
    }

    package Parts parts(Parts)(in NodeIndex parent) const
        @safe @nogc nothrow pure
    {
        return source.parts!Parts(parent);
    }

    package NodeIndex firstChild(in NodeIndex parent) const
        @safe @nogc nothrow pure
    {
        return source.firstChild(parent);
    }

    package Children children(in NodeIndex parent) const
        @safe @nogc nothrow pure
    {
        return source.children(parent);
    }

    package LeftChain leftChain(in NodeIndex last) const
        @safe @nogc nothrow pure
    {
        return source.leftChain(last);
    }

    package bool isAbsent(in NodeIndex index) const
        @safe @nogc nothrow pure
    {
        return source.isAbsent(index);
    }

    // The value of the integer literal `node`.
    package ulong literalOf(in Node node) const @safe @nogc nothrow pure {
        return source.valueOf(node);
    }

    package noreturn notImplemented(
        in NodeIndex node,
        in char[] construct,
    ) const @safe {
        source.notImplemented(node, construct);
    }

    // The layout of a value of `type`, which a function can have.
    package TypeFacts factsOf(in Type type) {
        import snakebite.frontends.rules.layouts: factsOf;

        // An expression that nothing runs can have a value of any type.
        if (!hasCode && !type.isBasic && !elaboration.isOfFunctions(type))
            return TypeFacts.init;
        return factsOf(*elaboration, source, type);
    }

    // The layout of what a call gives `parameter`.
    package TypeFacts factsOf(in DeclaredFunction.Parameter parameter) {
        import snakebite.frontends.rules.layouts: factsOf;

        return factsOf(*elaboration, source, parameter);
    }

    // The address of the constant `value`.
    package Address constantOf(in Value value)
    in (value.isConstant)
    {
        static if (hasCode) {
            import snakebite.frontends.rules.layouts: stopAtValue;

            if (!value.isInteger && !elaboration.isOfFunctions(value.type))
                stopAtValue(*elaboration, source);
            return elaboration.constantOf(source, value);
        }
        else
            return Address.init;
    }

    // The code up to now, to take back what comes after it.
    package static struct Mark {
        private CodeWriter.Mark _code;
        private size_t _numEffects;
        private size_t _numPureCalls;
        private size_t _numThrowing;
        private size_t _numHidden;

        // The turn of the part that starts here.
        package CodeTurn turn() const @safe @nogc nothrow pure {
            return CodeTurn(_code.position, _numEffects + _numPureCalls);
        }
    }

    package Mark mark() {
        return Mark(
            writer.mark,
            _numEffects,
            _numPureCalls,
            _numThrowing,
            _numHidden,
        );
    }

    // Takes back the code since `mark`. Nothing before the mark refers to it.
    package void discardSince(in Mark mark) {
        writer.discardSince(mark._code);
        _numEffects = mark._numEffects;
        _numPureCalls = mark._numPureCalls;
        _numThrowing = mark._numThrowing;
        _numHidden = mark._numHidden;
    }

    package CodeTurn turn() const @safe @nogc nothrow pure {
        return CodeTurn(writer.position, _numEffects + _numPureCalls);
    }

    // Whether the code since `turn` can change a variable.
    package bool canChangeSince(in CodeTurn turn) const
        @safe @nogc nothrow pure
    {
        return _numEffects + _numPureCalls != turn._numChanges;
    }

    // The code since `mark`.
    package Code codeSince(in Mark mark) const @safe @nogc nothrow pure {
        const place = CodeWriter.Part(mark._code.position, writer.position);
        return Code(place, runsOnceSince(mark));
    }

    // Writes `code` again, for a second evaluation of its expression.
    package void repeat(in Code code) {
        checkRepeated(code);
        writer.repeat(code.place);
    }

    // As above, but not while the program compiles.
    package void repeatWhenRun(in Code code) {
        checkRepeated(code);
        writer.repeatWhenRun(code.place);
    }

    private static void checkRepeated(in Code code) {
        import snakebite.failure.report: internalFailure;

        if (code.runsOnce)
            internalFailure("an expression with an effect runs again");
    }

    // Whether the code since `mark` is an expression that `el_same` of dmd
    // evaluates one time, before its first use: it has an assignment or a call,
    // also one that the source does not show (`addHidden`). dmd evaluates
    // another expression at each use.
    package bool runsOnceSince(in Mark mark) const @safe @nogc nothrow pure {
        return _numEffects != mark._numEffects
            || _numPureCalls != mark._numPureCalls
            || _numHidden != mark._numHidden;
    }

    package bool hasEffectSince(in Mark mark) const @safe {
        if (_numEffects != mark._numEffects)
            return true;
        if (_numPureCalls != mark._numPureCalls)
            notImplemented(_pureCall, callWithNoEffect);
        return false;
    }

    // Whether the last call that `addPureCall` got is the expression at
    // `node`.
    package bool isPureCall(in NodeIndex node) const @safe @nogc nothrow pure {
        return _numPureCalls != 0 && _pureCall == node;
    }

    // The code gets a call, at `node`, of a function that can be `pure` and
    // `nothrow`.
    package void addPureCall(in NodeIndex node) @safe @nogc nothrow pure {
        ++_numPureCalls;
        _pureCall = node;
    }

    // Whether dmd says that the code since `mark` can throw.
    package bool canThrowSince(in Mark mark) const @safe @nogc nothrow pure {
        return _numThrowing != mark._numThrowing;
    }

    // The code gets a call of a function that can throw.
    package void addThrow() @safe @nogc nothrow pure {
        ++_numThrowing;
    }

    // The code gets an operation for which dmd makes a call or an assignment
    // that the source does not show: a check calls a hook when it fails, and a
    // comparison of memory calls `memcmp`.
    package void addHidden() @safe @nogc nothrow pure {
        ++_numHidden;
    }

    // The code gets an operation with a side effect.
    package void addEffect() @safe @nogc nothrow pure {
        ++_numEffects;
    }

    // What the code does until the result goes does not count for the question
    // whether the function can be `@safe`: an address that the rules take, and
    // that does not leave the expression.
    package auto keepSafety() @safe @nogc nothrow pure return {
        import snakebite.frontends.syntax.restored: setUntilEnd;

        return findings.isSafe.setUntilEnd(findings.isSafe);
    }

    // Reads a part that no path of the program reaches. D checks such a part;
    // its code is taken back.
    package void readUnreachable(Read)(scope Read read) {
        const start = mark;
        // `auto`: it goes back into the reading.
        auto outer = loop;
        read();
        discardSince(start);
        loop = outer;
    }

    // Reads a part of an expression that dmd drops when it folds the
    // constants, before it folds the part. Returns whether dmd would refuse
    // the part if it folded it.
    package bool readDropped(Read)(scope Read read) {
        const isOuterUnfolded = _isUnfolded;
        const numOuter = _numUnfoldable;
        _isUnfolded = true;
        readUnreachable(read);
        const isRefused = _numUnfoldable != numOuter;
        _isUnfolded = isOuterUnfolded;
        _numUnfoldable = numOuter;
        return isRefused;
    }

    // Whether the rules read such a part.
    package bool isDropped() const @safe @nogc nothrow pure {
        return _isUnfolded;
    }

    // Reads, with `read`, a value that D converts to another type or gives to
    // a function. dmd folds the constants of such a value at once, also in a
    // part that it drops later. `node` is of the value.
    package Value readFolded(Read)(in NodeIndex node, scope Read read) {
        const numOuter = _numUnfoldable;
        const value = read();
        if (_numUnfoldable == numOuter)
            return value;
        // dmd does not fold a cast to the type that it wants. The operand of a
        // unary `+` takes its place, so it can be such a cast too.
        const item = this.node(node);
        const isPlus = item.kind == Node.Kind.unary
            && item.operator == Operator.plus;
        if (item.kind == Node.Kind.cast_ || isPlus
                || item.kind == Node.Kind.conditional)
            notImplemented(
                node,
                "an operation that has no value, in a part with no effect",
            );
        return invalid;
    }

    // The value of an operation on constants that dmd refuses when it folds
    // it, such as a division by zero. `type` is the type of the operation.
    package Value unfoldable(in BasicType type) @safe @nogc nothrow pure {
        if (!_isUnfolded)
            return invalid;
        ++_numUnfoldable;
        return Value.ofConstant(/*constant*/ 0, type);
    }

    // Takes what `wanted` says, which is for one expression only.
    package CodeWriter.Destination takeWanted() @safe @nogc nothrow pure {
        const place = wanted;
        wanted = unplaced;
        return place;
    }

    // The value `value` as one that can go into a window that opens now.
    package Value settledForWindow(in Value value) {
        return value.isResult && !writer.canPlaceInWindow(value.instruction)
            ? owned(value)
            : value;
    }

    // Writes the address of the variable or the other storage that has `value`
    // to `destination`, for a program that names it.
    package void storeAddress(in Value value, in size_t destination) {
        const kind = addressKindOf(value);
        const width = kind == AddressOf.array
            ? factsOf(value.type).size
            : size_t.sizeof;
        writer.loadAddress(destination, value.place, kind, width);
        if (Reading.hasCode && value.isVariable)
            noteNamed(value.place);
    }

    // The next instruction returns `value`, or its address, from a function
    // that returns `ref`.
    package void noteReturned(in Value value) {
        import snakebite.backends.bytecode.guarded: Guard;

        if (Reading.hasCode && addressKindOf(value) == AddressOf.reference)
            writer.guardReference(addressOf(value.place));
    }

    // Notes that the program takes the variable at `place` by its name.
    private void noteNamed(in size_t place) {
        import snakebite.frontends.rules.meanings: LocalIndex;

        foreach_reverse (i; firstOwn.value .. elaboration.locals.next.value) {
            const local = elaboration.locals[LocalIndex(i)];
            if (local.isRef || local.place != place)
                continue;
            // The call gives a parameter its value.
            if (!local.declaration.isNull)
                writer.noteNamed(place, local.declaration.get);
            return;
        }
    }

    private AddressOf addressKindOf(in Value value) {
        import snakebite.frontends.rules.typetable: isAggregate, TypeTable;

        if (value.isVariable) {
            const kind = elaboration.kindOf(value.type);
            if (kind == TypeTable.Kind.staticArray)
                return AddressOf.array;
            return kind.isAggregate ? AddressOf.aggregate : AddressOf.variable;
        }
        // Another value has an address of its own, or is a part.
        const part = value.path.isField
            ? AddressOf.field
            : value.path.isInStruct ? AddressOf.partOfStruct : AddressOf.place;
        if (CodeWriter.slotWithAddressOf(value.place).isNull)
            return part;
        if (value.path.isVariable)
            return AddressOf.reference;
        return value.path.isPointee ? AddressOf.pointee : part;
    }

    // The frame slot that holds the address of what is at `place`.
    package size_t addressOf(in size_t place) {
        const slot = CodeWriter.slotWithAddressOf(place);
        if (!slot.isNull)
            return slot.get;
        const address = writer.reserveTemporary(TypeFacts.pointer);
        writer.loadAddress(address, place);
        return address;
    }

    // The value that the last instruction makes, which has no destination yet.
    package Value lastResult(in Type type) const {
        return Value.ofResult(type, writer.lastInstruction);
    }

    // As above, when D knows the range of the value.
    package Value lastResult(in BasicType type, in Range range) const {
        // `auto`: it gets the range.
        auto value = lastResult(Type(type));
        value.range = range;
        return value;
    }

    // Storage for a value of `type` that only the code reads.
    package size_t temporary(in Type type) {
        static if (hasCode)
            return writer.reserveTemporary(factsOf(type));
        else
            return 0;
    }

    // As above.
    package size_t temporary(in BasicType type) {
        return temporary(Type(type));
    }

    // Writes `value` to `place`.
    package void store(in Value value, in size_t place) {
        static if (hasCode) {
            import snakebite.frontends.rules.images: storeTexts;

            const facts = factsOf(value.type);
            if (value.isText && isSlice(value.type))
                storeText(value, place);
            else if (value.isConstant) {
                const constant = constantOf(value);
                writer.loadConstant(place, constant, facts.size);
                const canHaveText = !value.type.isBasic
                    && (facts.isDynamicArray || facts.canHoldAddress);
                if (canHaveText)
                    storeTexts(
                        this,
                        value.type,
                        bytesAt(constant.word, facts.size),
                        place,
                    );
            }
            else if (value.isResult)
                writer.placeResult(value.instruction, place, facts);
            else if (value.isUsable)
                writer.copyValue(place, value.place, facts.size);
        }
    }

    // Writes `value` to `place`, which is of a new variable or a temporary.
    pragma(inline, false)
    package void storeNew(in Value value, in size_t place) {
        static if (hasCode)
            if (value.isResult && !value.type.isBasic)
                guardResult(value, place);
        store(value, place);
    }

    // If `value`, which a call gives, is a static array: the variable or the
    // temporary at `place` gets the array that the function returns.
    private void guardResult(in Value value, in size_t place) {
        import snakebite.backends.bytecode.guarded: Guard;
        import snakebite.frontends.rules.arrays: hasStructs;
        import snakebite.frontends.rules.typetable: TypeTable;

        const isArray =
            elaboration.kindOf(value.type) == TypeTable.Kind.staticArray;
        if (!isArray)
            return;
        const array = Guard.Array(
            Guard.Source.call,
            hasStructs(*elaboration, value.type),
            /*isVariable*/ true,
            /*isTargetVariable*/ true,
        );
        writer.guardResult(
            value.instruction,
            array,
            place,
            factsOf(value.type).size,
        );
    }

    // The bytes of a constant of the program, which never moves.
    private static const(ubyte)[] bytesAt(in size_t address, in size_t width)
        @trusted @nogc nothrow pure
    {
        return (cast(const(ubyte)*) address)[0 .. width];
    }

    private bool isSlice(in Type type) {
        import snakebite.frontends.rules.typetable: TypeTable;

        return elaboration.kindOf(type) == TypeTable.Kind.dynamicArray;
    }

    // The number of characters of the string constant `value`.
    package size_t lengthOfText(in Value value) {
        import snakebite.frontends.rules.images: numElementsOf;

        const element = elaboration.nextOf(value.type);
        return numElementsOf(*elaboration, source, value.text, element);
    }

    private void storeText(in Value value, in size_t place) {
        import snakebite.native.value: arrayLengthOffset, arrayPointerOffset;

        static if (hasCode) {
            writer.loadWord(
                CodeWriter.placeAfter(place, arrayLengthOffset),
                lengthOfText(value),
            );
            writer.loadFixedAddress(
                CodeWriter.placeAfter(place, arrayPointerOffset),
                elaboration.addressOfText(value),
            );
        }
    }

    // Returns `value` from the function.
    package void returnValue(in Value value) {
        static if (hasCode) {
            const facts = factsOf(value.type);
            if (value.isResult)
                writer.returnResult(value.instruction, facts);
            else
                writer.returnLast(placeOf(value), facts.size);
        }
    }

    // Nothing uses `value`.
    package void drop(in Value value) {
        static if (hasCode)
            if (value.isResult && !isInvalid)
                writer.dropResult(value.instruction, factsOf(value.type));
    }

    // `value` with a place that stays when more code is written, or a
    // constant.
    package Value settled(in Value value) {
        return value.isResult ? owned(value) : value;
    }

    // `value` in a place that an instruction can change.
    package Value owned(in Value value) {
        const isElsewhere = value.isConstant || value.isResult
            || value.isShared;
        if (!isElsewhere)
            return value;
        const place = temporary(value.type);
        storeNew(value, place);
        return value.movedTo(place);
    }

    // The place of `value`, also for a constant.
    package size_t placeOf(in Value value) {
        return value.isConstant || value.isResult
            ? owned(value).place
            : value.place;
    }
}


package enum callWithNoEffect =
    "a call that can have no side effect in this expression";
