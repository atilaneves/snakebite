module snakebite.frontends.rules.reading;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.functions: DeclaredFunction, Findings;
import snakebite.frontends.rules.jumps: Visible;
import snakebite.frontends.rules.lifetimes: Live;
import snakebite.frontends.rules.meanings: FunctionIndex, LocalIndex;
import snakebite.frontends.rules.ranges: Range;
import snakebite.frontends.rules.returns: Returns;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.rules.value: Owner, Value;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, MemberSlot, NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, Children, FunctionAttributes, LeftChain, Node, Operator;
import snakebite.native.value: TypeFacts;
import std.typecons: Nullable;


// A use `S(a, b).f` of a field of a literal. dmd takes the field for its value
// in the text when that is a constant.
package struct FieldOfLiteral {
    // The literal.
    package NodeIndex literal;
    package IdentifierNumber name;
    // Whether the rules have read the literal, and `value` is known.
    package bool isRead;
    // The value of the field in the text, or null when the text has none or the
    // value is no constant.
    package Nullable!Value value;
}


// The fields of `this` that a constructor gave a first value up to a place. It
// has a bit for each of the first fields.
package struct FieldsSet {
    package enum maxNumFields = 64;

    // On a path to the place.
    private ulong _some;
    // On each path to it.
    private ulong _all;

    package bool hasSome(in uint field) const @safe @nogc nothrow pure
    in (field < maxNumFields)
    {
        return (_some >> field & 1) != 0;
    }

    package bool hasAll(in uint field) const @safe @nogc nothrow pure
    in (field < maxNumFields)
    {
        return (_all >> field & 1) != 0;
    }

    package void add(in uint field, in bool isCertain)
        @safe @nogc nothrow pure
    in (field < maxNumFields)
    {
        _some |= 1UL << field;
        if (isCertain)
            _all |= 1UL << field;
    }

    // Another constructor gave each field its value.
    package void addEach() @safe @nogc nothrow pure {
        _some = _all = ulong.max;
    }

    package bool isEmpty() const @safe @nogc nothrow pure {
        return _some == 0;
    }
}


// What the rules give an instruction for the place of a result that
// `Reading.store` places later.
package enum unplaced = CodeWriter.Destination.init;


package CodeWriter.Destination placeAt(in size_t offset)
    @safe @nogc nothrow pure
{
    return CodeWriter.Destination(offset);
}


// How many effects the code up to a place has.
package struct Effects {
    private size_t _numEffects;
    private size_t _numPureCalls;
    private size_t _numThrowing;

    package bool canThrowMoreThan(in Effects before) const
        @safe @nogc nothrow pure
    {
        return _numThrowing != before._numThrowing;
    }

    // Whether there is an operation with an effect, or a call that can be
    // one, that `before` does not have.
    package bool hasMoreThan(in Effects before) const
        @safe @nogc nothrow pure
    {
        return _numEffects != before._numEffects
            || _numPureCalls != before._numPureCalls;
    }
}


// Where the value of an expression goes.
package struct Wanted {
    // What takes the value.
    package enum Taker : ubyte {
        // Something that has no place for it yet.
        unknown,
        // A field or an element of a new value: `Wanted.place` has its place.
        part,
        // New memory of the garbage collector, at `Wanted.place`.
        allocated,
        // The variable that the function returns.
        returnedVariable,
        // The caller of the function.
        caller,
    }

    package Taker taker;
    package size_t place;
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
    // The body of that function, or none.
    package NodeIndex body_;
    // Whether this reads the body of a constructor.
    package bool isOfConstructor;
    // The first of the locals that belong to the function or to the function
    // literal. Those before it belong to the functions around it.
    package LocalIndex firstOwn;
    // Whether the function returns the place of a value.
    package bool returnsPlace;
    // The expression that an assignment changes, or none. When it is a call
    // with no parentheses, D first looks for a function that takes the value.
    package NodeIndex target;
    // Where the value of the next expression goes. See `placeForNew`.
    package Wanted wanted;
    // The call that is a whole statement, if any. The rules know only there
    // that nothing comes after a call that does not return.
    package NodeIndex leavingCall;
    // Whether nothing refers to the elements of the next array literal after
    // the expression that has it.
    package bool isLiteralOnStack;
    // The first loop or `switch` of the function in `Elaboration.targets`, and
    // as this for the labels, for the `goto`s and for the `switch` statements.
    package uint firstTarget;
    package uint firstLabel;
    package uint firstGoto;
    package uint firstSwitch;
    // The label of the statement that comes next, or none.
    package IdentifierNumber label;
    package Visible visible;
    // How many variables the function declared up to now.
    private uint _numVariables;
    // How many of `Elaboration.targets` are around the innermost part that no
    // path reaches. Null when the position is in no such part.
    private Nullable!uint _firstUnreached;
    // The value of `$`, or one with no use when the expression is in no index.
    package Value dollar;
    // The first parameter or variable of the function in `Elaboration.lives`.
    package uint firstLive;
    // The first one there that ends with the full expression.
    package uint firstTemporary;
    // The variable that has the place of the result of the function, or none.
    package MemberSlot returnedSlot;
    // What the `return` statements of the function return, after something
    // asked for it.
    package Nullable!Returns returns;
    // How many expressions around the position have a part that the program
    // can skip.
    package uint numConditional;
    // The last such use.
    package FieldOfLiteral fieldOfLiteral;
    // The last `a.b` that is the operand of `&`.
    package NodeIndex addressedMember;
    // The last assignment whose value nothing uses.
    package NodeIndex unusedAssignment;
    // The last `?:` whose constant arms lose something when code stores them.
    package NodeIndex roundedChoice;
    // The last operator or cast on floating point values, which can have a
    // value that native code does not round, or else the statement.
    package NodeIndex unrounded;
    // How many statements around the position have a part that the program can
    // skip.
    package uint numBranches;
    // Whether the function has a label up to now: another path can come to each
    // statement after it.
    package bool hasLabel;
    // The fields that the constructor gave a value.
    package FieldsSet fieldsSet;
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
    // How many checks the code has that call a hook when they fail.
    private size_t _numChecks;
    // How many addresses of thread-local variables the code takes.
    private size_t _numThreadAddresses;
    // How many assignments the code got, and how many before the statement that
    // is being read.
    private size_t _numAssignments;
    private size_t _numAssignmentsBefore;
    // How many operations the code has that take each number from the x87 stack
    // in native code: see `addStackStore`.
    private size_t _numStackStores;
    // Whether the expression is a part that dmd does not fold the constants
    // of, such as the arm of `true ? a : b` that is not chosen.
    private bool _isUnfolded;
    // How many operations such parts have that dmd refuses when it folds them.
    private size_t _numUnfoldable;
    // Whether the statement is in one that a constant condition skips.
    private bool _isInSkipped;

    package this(
        Elaboration!Lookup* elaboration,
        in Scope source,
        Writer writer,
    ) {
        _elaboration = elaboration;
        this.source = source;
        this.writer = writer;
        firstLive = firstTemporary = numLives;
        firstTarget = elaboration.targets.length;
        firstLabel = elaboration.labels.length;
        firstGoto = elaboration.gotos.length;
        firstSwitch = elaboration.switches.length;
    }

    // The program can skip a part of the expression that is read until the
    // result goes.
    package auto startConditional() @safe @nogc nothrow pure return {
        import snakebite.frontends.syntax.restored: setUntilEnd;

        return numConditional.setUntilEnd(numConditional + 1);
    }

    // The program can skip a part of the statement that is read until the
    // result goes.
    package auto startBranches() @safe @nogc nothrow pure return {
        import snakebite.frontends.syntax.restored: setUntilEnd;

        return numBranches.setUntilEnd(numBranches + 1);
    }

    // Whether the program can skip the expression at the position when it runs
    // the one around it.
    package bool isConditional() const @safe @nogc nothrow pure {
        return numConditional != 0;
    }

    // How many values the code up to now has to destroy, with those of the
    // functions that are being read around this one.
    package uint numLives() const @safe @nogc nothrow pure {
        return _elaboration.lives.length;
    }

    package Live live(in uint index) const @safe @nogc nothrow pure {
        return _elaboration.lives[index];
    }

    package void addLive(in Live live) {
        elaboration.lives.put(live);
    }

    // The code has to destroy only the first `numKept` values.
    package void dropLives(in uint numKept) {
        elaboration.lives.truncate(numKept);
    }

    // The new value `value` of the full expression gets the state `state`.
    // False when the expression has no such value.
    package bool setState(in Value value, in Live.State state) {
        foreach_reverse (i; firstTemporary .. numLives)
            if (live(i).isNewOne(value)) {
                elaboration.lives[i].state = state;
                return true;
            }
        return false;
    }

    // Whether the full expression up to now has values to destroy.
    package bool hasTemporaries() const @safe @nogc nothrow pure {
        // Most expressions have none.
        foreach (i; firstTemporary .. numLives)
            if (live(i).state != Live.State.moved)
                return true;
        return false;
    }

    // Whether the position is in a loop or in a `switch`.
    package bool isInTarget() const @safe @nogc nothrow pure {
        return _elaboration.targets.length != firstTarget;
    }

    // Whether the code at the position stays: `readUnreachable` takes back the
    // other one.
    package bool isWritten() const @safe @nogc nothrow pure {
        return _firstUnreached.isNull;
    }

    // Whether a jump at the position to the end of the loop or the `switch`
    // `target` stays.
    package bool isReached(in uint target) const @safe @nogc nothrow pure {
        return isWritten || target >= _firstUnreached.get;
    }

    // Takes the label, which is for one statement only.
    package IdentifierNumber takeLabel() @safe @nogc nothrow pure {
        const own = label;
        label = IdentifierNumber.init;
        return own;
    }

    // The function gets a variable in its frame. `canCaseSkip` says whether D
    // permits a case of a `switch` after it.
    package void addVariable(in bool canCaseSkip) @safe @nogc nothrow pure {
        visible.last = ++_numVariables;
        visible.isLastOutside = false;
        if (!canCaseSkip)
            visible.lastForCase = _numVariables;
    }

    // The function gets a variable or a constant that is not in its frame.
    package void addOutsideVariable() @safe @nogc nothrow pure {
        visible.last = ++_numVariables;
        visible.isLastOutside = true;
    }

    // Takes back what the function has of loops and labels.
    package void endFunction() {
        _elaboration.targets.truncate(firstTarget);
        _elaboration.labels.truncate(firstLabel);
        _elaboration.gotos.truncate(firstGoto);
        _elaboration.switches.truncate(firstSwitch);
    }

    package Elaboration!Lookup* elaboration() {
        return _elaboration;
    }

    package bool isOwn(in LocalIndex local) const @safe @nogc nothrow pure {
        return local.value >= firstOwn.value;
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

        return factsOf(*elaboration, source, type);
    }

    // The layout of what a call gives `parameter`.
    package TypeFacts factsOf(in DeclaredFunction.Parameter parameter) {
        import snakebite.frontends.rules.layouts: factsOf;

        return factsOf(*elaboration, source, parameter);
    }

    // The address of the constant `value`.
    package auto constantOf(in Value value)
    in (value.isConstant)
    {
        static if (hasCode) {
            import snakebite.frontends.rules.layouts: stopAtValue;

            if (!value.isInteger && !elaboration.isOfFunctions(value.type))
                stopAtValue(*elaboration, source);
            return elaboration.constantOf(source, value);
        } else {
            import snakebite.native.address: Address;

            return Address.init;
        }
    }

    // The code up to now, to take back what comes after it.
    package static struct Mark {
        private CodeWriter.Mark _code;
        private size_t _numEffects;
        private size_t _numPureCalls;
        private size_t _numThrowing;
        private uint _numLives;
        private size_t _numChecks;
        private size_t _numThreadAddresses;
        private size_t _numStackStores;
    }

    package Mark mark() {
        return Mark(
            writer.mark,
            _numEffects,
            _numPureCalls,
            _numThrowing,
            numLives,
            _numChecks,
            _numThreadAddresses,
            _numStackStores,
        );
    }

    // Whether nothing uses the value of the assignment at `node`.
    package bool isUnused(in NodeIndex node) const @safe @nogc nothrow pure {
        return unusedAssignment == node;
    }

    // Takes back the code since `mark`. Nothing before the mark refers to it.
    package void discardSince(in Mark mark) {
        writer.discardSince(mark._code);
        _numEffects = mark._numEffects;
        _numPureCalls = mark._numPureCalls;
        _numThrowing = mark._numThrowing;
        dropLives(mark._numLives);
        _numChecks = mark._numChecks;
        _numThreadAddresses = mark._numThreadAddresses;
        _numStackStores = mark._numStackStores;
    }

    // Whether the code since `mark` has an operation of `addStackStore`.
    package bool hasStackStoreSince(in Mark mark) const
        @safe @nogc nothrow pure
    {
        return _numStackStores != mark._numStackStores;
    }

    // The code since `mark`.
    package CodeWriter.Part codeSince(in Mark mark) const
        @safe @nogc nothrow pure
    {
        return CodeWriter.Part(mark._code.position, writer.position);
    }

    // Whether the code since `mark` is an expression that `el_same` of dmd
    // evaluates one time, before its first use: it has an assignment, a call or
    // a check of a range. dmd evaluates another expression at each use. The
    // address of a thread-local variable counts as a call: it is one of
    // `__tls_get_addr` in the position independent code that dmd makes for a
    // program. A `__gshared` variable needs none.
    package bool runsOnceSince(in Mark mark) const @safe @nogc nothrow pure {
        return _numEffects != mark._numEffects
            || _numPureCalls != mark._numPureCalls
            || _numChecks != mark._numChecks
            || _numThreadAddresses != mark._numThreadAddresses;
    }

    package bool hasEffectSince(in Mark mark) const @safe {
        if (_numEffects != mark._numEffects)
            return true;
        if (_numPureCalls != mark._numPureCalls)
            notImplemented(
                _pureCall,
                "a call that can have no side effect in this expression",
            );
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

    // How many effects the code has now, to compare with later.
    package Effects effects() const @safe @nogc nothrow pure {
        return Effects(_numEffects, _numPureCalls, _numThrowing);
    }

    // Whether dmd says that the code since `mark` can throw.
    package bool canThrowSince(in Mark mark) const @safe @nogc nothrow pure {
        return _numThrowing != mark._numThrowing;
    }

    // As above, for all the code that is not taken back.
    package bool canThrow() const @safe @nogc nothrow pure {
        return _numThrowing != 0;
    }

    // The code gets a call of a function that can throw.
    package void addThrow() @safe @nogc nothrow pure {
        ++_numThrowing;
    }

    // The code gets a check that calls a hook when it fails.
    package void addCheck() @safe @nogc nothrow pure {
        ++_numChecks;
    }

    // The code gets the address of a thread-local variable.
    package void addThreadAddress() @safe @nogc nothrow pure {
        ++_numThreadAddresses;
    }

    // The code gets a call or a branch in an expression. dmd stores what is on
    // the x87 stack before it, with the size of the type.
    package void addStackStore() @safe @nogc nothrow pure {
        ++_numStackStores;
    }

    // The code gets an assignment.
    package void addAssignment() @safe @nogc nothrow pure {
        addEffect;
        ++_numAssignments;
    }

    // The statement at `node` starts.
    package void startStatement(in NodeIndex node) @safe @nogc nothrow pure {
        _numAssignmentsBefore = _numAssignments;
        unrounded = node;
    }

    // Whether the statement has an assignment up to now.
    package bool hasAssignment() const @safe @nogc nothrow pure {
        return _numAssignments != _numAssignmentsBefore;
    }

    // The code gets an operation with a side effect.
    package void addEffect() @safe @nogc nothrow pure {
        ++_numEffects;
    }

    // The code makes a reference to storage of `owner`. With
    // `-preview=dip1000`, only rules for such references that this frontend
    // does not have can tell whether the body stays `@safe`.
    package void refersTo(in Owner owner) @safe @nogc nothrow pure {
        if (_elaboration.hasDip1000 && owner != Owner.other)
            findings.loseCertainSafety;
    }

    // Reads a part that no path of the program reaches. D checks such a part;
    // its code is taken back.
    package void readUnreachable(Read)(scope Read read) {
        const start = mark;
        const outer = _firstUnreached;
        // The jumps to a part that is around this one go away with the code.
        _firstUnreached = _elaboration.targets.length;
        read();
        discardSince(start);
        _firstUnreached = outer;
    }

    // As `readUnreachable`, for statements that a constant condition skips. dmd
    // does not ask where control goes in them.
    package void readSkipped(Read)(scope Read read) {
        const isOuterInSkipped = _isInSkipped;
        _isInSkipped = true;
        readUnreachable(read);
        _isInSkipped = isOuterInSkipped;
    }

    package bool isInSkipped() const @safe @nogc nothrow pure {
        return _isInSkipped;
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
    package Wanted takeWanted() @safe @nogc nothrow pure {
        const taken = wanted;
        wanted = Wanted.init;
        return taken;
    }

    // The value `value` as one that can go into a window that opens now.
    package Value settledForWindow(in Value value) {
        return value.isResult && !writer.canPlaceInWindow(value.instruction)
            ? owned(value)
            : value;
    }

    // Writes the address of what is at `place` to `destination`.
    package void storeAddress(in size_t place, in size_t destination) {
        // An instruction that adds to an address needs it in the frame.
        const isWhole = CodeWriter.isAddressInOneStep(place);
        const address =
            isWhole ? destination : writer.reserveTemporary(TypeFacts.pointer);
        writer.loadAddress(address, place);
        writer.copyValue(destination, address, TypeFacts.pointer.size);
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

    // How many bytes are from one element of the type `element` of a slice to
    // the next one. The elements of a `void[]` are bytes.
    package size_t strideOf(in Type element) {
        return element.isAny(BasicType.void_) ? 1 : factsOf(element).size;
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
            const facts = factsOf(value.type);
            if (value.isText && isSlice(value.type))
                storeText(value, place);
            else if (value.isConstant)
                writer.loadConstant(place, constantOf(value), facts.size);
            else if (value.isResult)
                writer.placeResult(value.instruction, place, facts);
            else if (value.isUsable)
                writer.copyValue(place, value.place, facts.size);
        }
    }

    // `value` as one of the type that the values of its enum have, or `value`
    // when it is not of an enum.
    package Value withoutEnum(in Value value) {
        const type = elaboration.valuesOf(value.type);
        return type == value.type ? value : value.reinterpreted(type);
    }

    private bool isSlice(in Type type) {
        import snakebite.frontends.rules.typetable: TypeTable;

        return elaboration.kindOf(elaboration.valuesOf(type))
            == TypeTable.Kind.dynamicArray;
    }

    // The number of characters of the string constant `value`.
    package size_t lengthOfText(in Value value) {
        const slice = elaboration.valuesOf(value.type);
        const size = factsOf(elaboration.nextOf(slice)).size;
        return elaboration.textAt(value.text).length / size;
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
                elaboration.addressOfText(value.text),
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
        store(value, place);
        if (value.isResult)
            foreach (i; firstTemporary .. numLives)
                if (live(i).isNewOne(value))
                    elaboration.lives[i].moveTo(place);
        return value.movedTo(place);
    }

    // The place of `value`, also for a constant.
    package size_t placeOf(in Value value) {
        return value.isConstant || value.isResult
            ? owned(value).place
            : value.place;
    }
}


// Whether D converts `value`, of the expression at `node`, to `type` with no
// cast.
package bool canConvert(Reading)(
    ref Reading reading,
    in Value value,
    in Type type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.checking: checkingOf;
    import snakebite.frontends.rules.expressions: implicitlyConverted;

    // `auto`: the rules change it.
    auto trial = checkingOf(*reading.elaboration, reading.source);
    implicitlyConverted(trial, value, type, node);
    return !trial.isInvalid;
}
