module snakebite.frontends.rules.reading;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.downcasts: Downcast;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.functions: DeclaredFunction, Finding, Findings;
import snakebite.frontends.rules.jumps: Goto, Label, Target, Visible;
import snakebite.frontends.rules.lifetimes: Arm, Live;
import snakebite.frontends.rules.lvalues: LastRead;
import snakebite.frontends.rules.meanings:
    FunctionIndex, LocalIndex, VariableIndex;
import snakebite.frontends.rules.ranges: Range;
import snakebite.frontends.rules.returns: Returns;
import snakebite.frontends.rules.switches: CaseJump, Switch;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.rules.unwinding: OpenGuard, Unwinding;
import snakebite.frontends.rules.value: Owner, Value;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, MemberSlot, NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, Children, FunctionAttributes, LeftChain, Node, Operator;
import snakebite.backends.bytecode.vm: AddressOf;
import snakebite.native.address: Address;
import snakebite.native.value: TypeFacts;
import std.typecons: Nullable;


// The expression at `node` names a slice that cannot change, and D can take its
// length for a constant.
package struct FixedSlice {
    package NodeIndex node;
    // Null for a variable of a function that is not `static`.
    package Nullable!VariableIndex variable;
    // The number of elements of such a variable of a function.
    package uint numElements;
    // Whether a cast gives its elements another type.
    package bool isCast;
    // Whether it is a `~` of strings that cannot change.
    package bool isJoined;

    // The expression at `to` has the slice of the one at `from` for its value.
    pragma(inline, true)
    package void follow(in NodeIndex from, in NodeIndex to)
        @safe @nogc nothrow pure
    {
        if (node == from)
            node = to;
    }

    package static FixedSlice ofJoined(in NodeIndex node)
        @safe @nogc nothrow pure
    {
        // `auto`: it gets what it is.
        auto result = FixedSlice(node);
        result.isJoined = true;
        return result;
    }
}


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


// The fields of `this` that a constructor gave a first value up to a place, as
// dmd finds them (`ctorflow.d`). It has a bit for each of the first fields.
package struct FieldsSet {
    package enum maxNumFields = 64;

    private ulong _fields;
    // The code before the place has a `return`.
    private bool _hasReturn;
    // The code before the place has an `assert` that always fails.
    private bool _hasHalt;
    // The code before the place has a label, a `case` or a `default`.
    private bool _hasLabel;
    // Whether each branch of the code before the place has such an `assert`. In
    // a loop or a `switch`, one that possibly never runs counts too. dmd has
    // this apart from the state of the fields (`callSuper` and `fieldinit`).
    private bool _isHalted;

    package bool has(in uint field) const @safe @nogc nothrow pure
    in (field < maxNumFields)
    {
        return (_fields >> field & 1) != 0;
    }

    package void add(in uint field) @safe @nogc nothrow pure
    in (field < maxNumFields)
    {
        _fields |= 1UL << field;
    }

    // Another constructor gave each field its value.
    package void addEach() @safe @nogc nothrow pure {
        _fields = ulong.max;
    }

    package void addReturn() @safe @nogc nothrow pure {
        _hasReturn = true;
    }

    package void addHalt() @safe @nogc nothrow pure {
        _hasHalt = true;
        _isHalted = true;
    }

    package bool isHalted() const @safe @nogc nothrow pure {
        return _isHalted;
    }

    package void addLabel() @safe @nogc nothrow pure {
        _hasLabel = true;
    }

    // Whether another path than the one that the text shows can come to the
    // place.
    package bool hasLabel() const @safe @nogc nothrow pure {
        return _hasLabel;
    }

    package bool isEmpty() const @safe @nogc nothrow pure {
        return _fields == 0;
    }

    // Whether one of the fields that `later` has and that this does not have is
    // in `other`.
    package bool sharesNewOf(in FieldsSet later, in FieldsSet other) const
        @safe @nogc nothrow pure
    {
        return (later._fields & ~_fields & other._fields) != 0;
    }

    // This with the fields of `other` too.
    package FieldsSet withFieldsOf(in FieldsSet other) const
        @safe @nogc nothrow pure
    {
        // Not `auto`, which is `const` here: it gets the fields.
        FieldsSet result = this;
        result._fields |= other._fields;
        return result;
    }

    // What the code after two paths, this one and `other`, has.
    package FieldsSet joined(in FieldsSet other) const
        @safe @nogc nothrow pure
    {
        // `auto`: it gets what `mergeCallSuper` of dmd gives.
        auto result = pathAfter(other);
        result._isHalted = _isHalted && other._isHalted;
        return result;
    }

    // dmd takes the path that gets to the code after both (`mergeFieldInit`).
    private FieldsSet pathAfter(in FieldsSet other) const
        @safe @nogc nothrow pure
    {
        if (this == other)
            return this;
        if (_hasHalt && other._hasHalt)
            return FieldsSet(/*_fields*/ 0, /*_hasReturn*/ false, _hasHalt);
        if (other.leaves)
            return !other._hasHalt || !_hasReturn ? this : other;
        if (leaves)
            return other;
        return FieldsSet(
            _fields | other._fields,
            /*_hasReturn*/ false,
            /*_hasHalt*/ false,
            _hasLabel || other._hasLabel,
        );
    }

    private bool leaves() const @safe @nogc nothrow pure {
        return _hasReturn || _hasHalt;
    }

    // Whether one of two paths, this one and `other`, leaves `field` with no
    // value while the other one gives it one.
    package bool isSkippedWith(in FieldsSet other, in uint field) const
        @safe @nogc nothrow pure
    {
        const isSame = _hasReturn == other._hasReturn
            && _hasHalt == other._hasHalt && _hasLabel == other._hasLabel
            && has(field) == other.has(field);
        if (isSame || (_hasHalt && other._hasHalt))
            return false;
        // The value counts only on a path that returns or that gets further.
        if (!other._hasHalt && other._hasReturn)
            return !other.has(field);
        if (!_hasHalt && _hasReturn)
            return !has(field);
        if (other._hasHalt)
            return !has(field);
        return _hasHalt
            ? !other.has(field)
            : has(field) != other.has(field);
    }
}


// The calls of some code that can throw.
private struct Throwing {
    private uint numCertain;
    // The number of those of functions that the rules read now, so nothing says
    // yet whether they can.
    private uint numUnknown;
    // The number after that of the last open call, or 0.
    private uint endOpen;
}


// A call of a function whose body says whether it can throw, and that nothing
// read before the call. Most functions with such a call never need the answer.
package struct OpenCall {
    private FunctionIndex _function;
    // The call before it in the same function, as `Throwing.endOpen`.
    private uint _endPrevious;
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
        // A field that gets its first value in a constructor: `Wanted.place`
        // has its place.
        field,
        // A variable that has no place yet.
        variable,
        // The variable that the function returns.
        returnedVariable,
        // The caller of the function.
        caller,
    }

    package Taker taker;
    package size_t place;

    // Whether a variable or a field gets the value where the code makes it.
    package bool isOfVariable() const @safe @nogc nothrow pure {
        return taker == Taker.field || taker == Taker.variable
            || taker == Taker.returnedVariable;
    }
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
    // Whether this reads the body of a function literal.
    package bool isInLiteral;
    // The body of that function once its preconditions are read, or none.
    package NodeIndex body_;
    // Whether this reads the body of a constructor.
    package bool isOfConstructor;
    // Whether the constructor has a call of another one: `this(a)` or
    // `super(a)`.
    package bool callsConstructor;
    // Whether the code before the position has a `return`, on any path.
    package bool hasReturn;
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
    // The first label that a `goto` at the position can have: D permits no jump
    // out of the statement of a guard that runs at each end of its scope.
    package uint firstLabelOfGuard;
    // The first `goto` that a label at the position can have: D permits no jump
    // into the statement of a guard.
    package uint firstGotoOfGuard;
    // The label of the statement that comes next, or none.
    package IdentifierNumber label;
    package Visible visible;
    // The slot of `OpenGuard.isThrown` for the labelled statement that comes,
    // or null when it is no `scope(success)`.
    package Nullable!size_t successFlag;
    // How many variables the function declared up to now.
    private uint _numVariables;
    // How many of `Elaboration.targets` are around the innermost part that no
    // path reaches. Null when the position is in no such part.
    private Nullable!uint _firstUnreached;
    // The value of `$`, or one with no use when the expression is in no index.
    package Value dollar;
    // The casts to a derived class that the code has.
    package Downcast[] downcasts;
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
    // How many variables `addDestroyedVariable` added.
    private uint _numDestroyedVariables;
    // What the rules read last, to tell which expressions are places for dmd.
    package LastRead lastRead;
    // The last field of a struct literal that the rules read.
    package FieldOfLiteral fieldOfLiteral;
    // The last name of a variable whose length D takes for a constant.
    package FixedSlice fixedSlice;
    // The last operand of `&`.
    package NodeIndex addressed;
    // The last `?:` whose constant arms lose something when code stores them.
    package NodeIndex roundedChoice;
    // The last operator or cast on floating point values, which can have a
    // value that native code does not round, or else the statement.
    package NodeIndex unrounded;
    // How many statements around the position have a part that the program can
    // skip.
    package uint numBranches;
    // Whether the function has a label, a `case` or a `default` up to now:
    // another path can come to each statement after it.
    package bool hasLabel;
    // Whether the position is in a loop, with the condition and the increment
    // of it, but not the condition of a `do`, or in the body of a `switch`.
    package bool isInLoop;
    // The fields that the constructor gave a value.
    package FieldsSet fieldsSet;
    // How many operations with a side effect the code has: an assignment or a
    // call. dmd drops some expressions that have none.
    private size_t _numEffects;
    // How many calls the code has that dmd can take for ones with no side
    // effect, and the last one.
    private size_t _numPureCalls;
    private NodeIndex _pureCall;
    // The calls that the code has and that dmd takes as able to throw. It takes
    // a call of a function in its own body as one that cannot.
    private Throwing _throwing;
    // Those before the full expression.
    private Throwing _throwingBefore;
    // Whether the copies of results can throw that the `return` statements up
    // to now make, and the last one of them. dmd makes them after it decided
    // whether the function can throw.
    private Finding _throwingOfCopies;
    private Finding _throwingOfLastCopy;
    // Null in a function that has nothing to do for an exception.
    private Unwinding* _unwinding;
    // How many operations the code has for which dmd makes a call or an
    // assignment that the source does not show.
    private size_t _numHidden;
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
        firstLabel = firstLabelOfGuard = elaboration.labels.length;
        firstGoto = firstGotoOfGuard = elaboration.gotos.length;
        firstSwitch = elaboration.switches.length;
    }

    @disable this(this);

    // Nothing ends the values of an expression that is only checked.
    ~this() {
        dropLives(firstLive);
    }

    // The program can skip a part of the expression that is read until the
    // result goes.
    package auto startConditional() @safe @nogc nothrow pure return {
        import snakebite.frontends.syntax.restored: setUntilEnd;

        return numConditional.setUntilEnd(numConditional + 1);
    }

    // Reads, with `read`, the right operand of a `&&` or a `||`: dmd ends what
    // it makes at its end, as for a whole expression.
    package void readRightOperand(Read)(scope Read read) {
        import snakebite.frontends.syntax.restored: setUntilEnd;

        const outerConditional = numConditional.setUntilEnd(0);
        const outerTemporary = firstTemporary.setUntilEnd(numLives);
        const outerBranches = numBranches.setUntilEnd(numBranches + 1);
        const throwingBefore = _throwingBefore;
        const throwingOfCopy = _throwingOfLastCopy;
        startThrowing;
        read();
        _throwingBefore = throwingBefore;
        _throwingOfLastCopy = throwingOfCopy;
    }

    // The program can skip a part of the statement that is read until the
    // result goes.
    package auto startBranches() @safe @nogc nothrow pure return {
        import snakebite.frontends.syntax.restored: setUntilEnd;

        return numBranches.setUntilEnd(numBranches + 1);
    }

    // The position is in a loop until the result goes.
    package auto startLoop() @safe @nogc nothrow pure return {
        import snakebite.frontends.syntax.restored: setUntilEnd;

        return isInLoop.setUntilEnd(true);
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

    package ref const(Live) live(in uint index) const return
        @safe @nogc nothrow pure
    {
        return _elaboration.lives[index];
    }

    package ref Target targetAt(in uint index) return @safe @nogc nothrow pure {
        return _elaboration.targets[index];
    }

    package ref const(Label) labelAt(in uint index) const return
        @safe @nogc nothrow pure
    {
        return _elaboration.labels[index];
    }

    package ref Goto forwardGoto(in uint index) return
        @safe @nogc nothrow pure
    {
        return _elaboration.gotos[index];
    }

    package ref Switch switchAt(in uint index) return @safe @nogc nothrow pure {
        return _elaboration.switches[index];
    }

    package ref CaseJump caseJump(in uint index) return
        @safe @nogc nothrow pure
    {
        return _elaboration.caseJumps[index];
    }

    package uint addCaseJump(in CaseJump jump) {
        return _elaboration.caseJumps.put(jump);
    }

    package void loadStaticAddress(in size_t place, in TypeFacts facts) {
        import snakebite.native.address: Target;

        const own = _elaboration.staticData(facts);
        const address = Address(Target.Kind.staticData, own.ptr, own.where);
        loadFixedAddress(place, address);
    }

    package void addLive(in Live live) {
        elaboration.lives.put(live);
    }

    // The code has to destroy only the first `numKept` values.
    package void dropLives(in uint numKept) {
        elaboration.lives.truncate(numKept);
    }

    // Whether the function has a value to destroy or a scope guard up to now.
    package bool hasUnwinding() const @safe @nogc nothrow pure {
        return _unwinding !is null;
    }

    // What the function does for an exception.
    package ref Unwinding unwinding() {
        if (_unwinding is null)
            _unwinding = elaboration.newUnwinding;
        return *_unwinding;
    }

    // The guard with the number `number` of the function.
    package ref OpenGuard guard(in uint number) {
        return unwinding.guard(number);
    }

    // The code is complete.
    package void endUnwinding() {
        if (hasUnwinding)
            elaboration.putBack(_unwinding);
        _unwinding = null;
    }

    // The new value `value` that the full expression has to destroy, or null
    // when it has no such value.
    private Live* newOne(in Value value) {
        foreach_reverse (i; firstTemporary .. numLives)
            if (live(i).isNewOne(value))
                return &elaboration.lives[i];
        return null;
    }

    // The code that makes the new value `value` of the full expression ends
    // here.
    package void startProtection(in Value value) {
        static if (hasCode)
            if (auto live = newOne(value))
                live.firstProtected = numInstructions;
    }

    // The code before a call is complete that gets `value`, a new value of the
    // full expression.
    package void passTo(in Value value) {
        const live = newOne(value);
        if (live !is null && !live.endProtected.isNull
                && !live.isPassed.isNull)
            loadFlag(live.isPassed.get, true);
    }

    // What takes the new value `value` of the full expression destroys it, but
    // an exception in the code up to here ends it. dmd gives it a variable that
    // starts after the values that its own code made.
    package void protectUntilHere(in Value value) {
        import std.algorithm.mutation: bringToFront;
        import std.algorithm.searching: countUntil;

        addDestroyedVariable;
        static if (hasCode) {
            // `auto`: it changes.
            auto live = newOne(value);
            if (live is null)
                return;
            live.endProtected = numInstructions;
            const completion = live.firstProtected.get;
            const number = live - elaboration.lives.items.ptr;
            // `auto`: the values change their places.
            auto lives = elaboration.lives.items[number .. $];
            const numLater = lives[1 .. $].countUntil!(later =>
                !later.firstProtected.isNull
                    && later.firstProtected.get >= completion
            );
            const numBefore = numLater == -1 ? lives.length - 1 : numLater;
            bringToFront(lives[0 .. 1], lives[1 .. 1 + numBefore]);
        }
    }

    // An exception from the instruction `position` on ends the value with the
    // number `number`.
    package void protectFrom(in uint number, in size_t position) {
        elaboration.lives[number].firstProtected = position;
    }

    // As `CodeWriter.exchange`. What the full expression has to destroy keeps
    // the code that an exception can come from.
    package CodeWriter.Position exchange(
        in CodeWriter.Position first,
        in CodeWriter.Position middle,
    ) {
        const boundary = writer.exchange(first, middle);
        static if (hasCode)
            if (numLives != firstTemporary || hasUnwinding)
                moveProtection(first, middle);
        return boundary;
    }

    private void moveProtection(
        in CodeWriter.Position first,
        in CodeWriter.Position middle,
    ) {
        static if (hasCode) {
            const start = first.numInstructions;
            const numEarly = middle.numInstructions - start;
            const numLate = numInstructions - middle.numInstructions;
            // Where the end of an instruction is after the exchange.
            size_t movedEnd(in size_t end) {
                if (end <= start || end > numInstructions)
                    return end;
                return end <= start + numEarly
                    ? end + numLate
                    : end - numEarly;
            }
            foreach (ref live; elaboration.lives.items[firstTemporary .. $])
                foreach (place; [&live.firstProtected, &live.endProtected])
                    if (!place.isNull)
                        *place = movedEnd(place.get);
            enum oneInstruction = 1;
            if (hasUnwinding)
                _unwinding.move(
                    start,
                    (in size_t instruction) =>
                        movedEnd(instruction + oneInstruction) - oneInstruction,
                );
        }
    }

    // The new value `value` of the full expression gets the state `state`.
    // False when the expression has no such value.
    package bool setState(in Value value, in Live.State state) {
        // `auto`: it gets the state.
        auto live = newOne(value);
        if (live is null)
            return false;
        live.state = state;
        return true;
    }

    // The number of values to destroy that the code had at `mark`.
    package uint numLivesAt(in Mark mark) const @safe @nogc nothrow pure {
        return mark._numLives;
    }

    // Writes `flag` to the byte of the frame at `place`.
    package void loadFlag(in size_t place, in bool flag) {
        store(Value.ofConstant(flag, BasicType.bool_), place);
    }

    // Writes, with `write`, code that only jumps get to. `isReached` says
    // whether control gets to the position: it then goes on after the code.
    package void writeAside(Write)(in bool isReached, scope Write write) {
        CodeWriter.PendingJumps over;
        if (isReached)
            writer.addPending(over, writer.jump);
        write();
        writer.resolveHere(over);
    }

    // The value to destroy with the number `number` is made in `arm`, which is
    // around the arms that it is in already.
    package void putInArm(in uint number, in Arm arm) {
        // `auto`: it gets the arm.
        auto live = &elaboration.lives[number];
        live.arms = arm ~ live.arms;
    }

    // Puts the `num` values to destroy from the one with the number `first` on
    // after the others. Returns the number that the first one has now.
    package uint exchangeLives(in uint first, in uint num) {
        import std.algorithm.mutation: bringToFront;

        // `auto`: the values change their places.
        auto lives = elaboration.lives.items[first .. $];
        bringToFront(lives[0 .. num], lives[num .. $]);
        return numLives - num;
    }

    // Whether the full expression up to now has values to destroy.
    package bool hasTemporaries() const @safe @nogc nothrow pure {
        // Most expressions have none.
        foreach (i; firstTemporary .. numLives)
            if (live(i).state != Live.State.moved)
                return true;
        return false;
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

    // dmd gives a value in an expression a variable in the scope of the
    // statement: D permits no `goto` that skips it, but it permits a case of a
    // `switch` after it.
    package void addTemporaryVariable() @safe @nogc nothrow pure {
        addVariable(/*canCaseSkip*/ true);
    }

    // As `addTemporaryVariable`, for a variable whose value the full expression
    // destroys. What takes a value, such as a function that gets it as an
    // argument, destroys the value itself.
    package void addDestroyedVariable() @safe @nogc nothrow pure {
        ++_numDestroyedVariables;
        addTemporaryVariable;
    }

    // How many of these variables the rules read, also in parts that dmd drops
    // later.
    package uint numDestroyedVariables() const @safe @nogc nothrow pure {
        return _numDestroyedVariables;
    }

    // The function gets a variable or a constant that is not in its frame.
    package void addOutsideVariable() @safe @nogc nothrow pure {
        visible.last = ++_numVariables;
        visible.isLastOutside = true;
    }

    // A body and its preconditions have separate loops and labels.
    package void endControlFlow() {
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

    // Whether this reads the body of a function or of a function literal, and
    // not an expression that the program needs to compile.
    package bool isOfBody() const @safe @nogc nothrow pure {
        return isInLiteral || !function_.isNone;
    }

    package bool isOfPrecondition() const @safe @nogc nothrow pure {
        return !function_.isNone && body_.isNone;
    }

    // Whether the source says that the function is `@safe`.
    package bool isWrittenSafe() const @safe @nogc nothrow pure {
        import snakebite.frontends.syntax.representation: Safety;

        return isOfBody && promises.safety == Safety.safe;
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
            import snakebite.frontends.rules.evaluation:
                stopNext, StoppedOperation;
            import snakebite.frontends.rules.layouts: stopAtValue;

            if (!value.isInteger && !elaboration.isOfFunctions(value.type))
                stopAtValue(*elaboration, source);
            bool isExact;
            const address = elaboration.constantOf(source, value, isExact);
            // While dmd compiles, it does not round the number.
            if (!isExact)
                stopNext(this, unrounded, StoppedOperation.floating);
            return address;
        } else
            return Address.init;
    }

    // The code up to now, to take back what comes after it.
    package static struct Mark {
        private CodeWriter.Mark _code;
        private size_t _numEffects;
        private size_t _numPureCalls;
        private Throwing _throwing;
        private Finding _throwingOfCopies;
        private uint _numLives;
        private size_t _numHidden;
        private size_t _numThreadAddresses;
        private size_t _numStackStores;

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
            _throwing,
            _throwingOfCopies,
            numLives,
            _numHidden,
            _numThreadAddresses,
            _numStackStores,
        );
    }

    // Takes back the code since `mark`. Nothing before the mark refers to it.
    package void discardSince(in Mark mark) {
        writer.discardSince(mark._code);
        _numEffects = mark._numEffects;
        _numPureCalls = mark._numPureCalls;
        _throwing = mark._throwing;
        _throwingOfCopies = mark._throwingOfCopies;
        dropLives(mark._numLives);
        _numHidden = mark._numHidden;
        if (hasUnwinding)
            _unwinding.discardSince(mark._code.position.numInstructions);
        _numThreadAddresses = mark._numThreadAddresses;
        _numStackStores = mark._numStackStores;
    }

    // Whether the code since `mark` has an operation of `addStackStore`.
    package bool hasStackStoreSince(in Mark mark) const
        @safe @nogc nothrow pure
    {
        return _numStackStores != mark._numStackStores;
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

    // Writes `code` again for the call that reports a bad index. dmd gives the
    // length to it as the same expression, also when that has an effect. While
    // the program compiles, no function gets it.
    package void repeatForReport(in CodeWriter.Part code) {
        writer.repeatWhenRun(code);
    }

    // Whether the code since `mark` is an expression that `el_same` of dmd
    // evaluates one time, before its first use: it has an assignment or a call,
    // also one that the source does not show (`addHidden`). dmd evaluates
    // another expression at each use. The address of a thread-local variable
    // counts as a call: it is one of `__tls_get_addr` in the position
    // independent code that dmd makes for a program. A `__gshared` variable
    // needs none.
    package bool runsOnceSince(in Mark mark) const @safe @nogc nothrow pure {
        return assignsOrCallsSince(mark)
            || _numThreadAddresses != mark._numThreadAddresses;
    }

    // Whether the code since `mark` has an assignment or a call, also one that
    // the source does not show. dmd writes no code for an unused expression
    // that has none.
    package bool assignsOrCallsSince(in Mark mark) const
        @safe @nogc nothrow pure
    {
        return _numEffects != mark._numEffects
            || _numPureCalls != mark._numPureCalls
            || _numHidden != mark._numHidden;
    }

    // As above, but false where dmd can know that the call has no effect or
    // where the call is the one of `__tls_get_addr`.
    package bool certainlyRunsOnceSince(in Mark mark) const
        @safe @nogc nothrow pure
    {
        return runsOnceSince(mark) && _numPureCalls == mark._numPureCalls
            && _numThreadAddresses == mark._numThreadAddresses;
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

    // Whether the code since `mark` has a call that can throw, or one of which
    // nothing says yet whether it can.
    package bool hasThrowSince(in Mark mark) const @safe @nogc nothrow pure {
        return _throwing != mark._throwing;
    }

    // Whether dmd says that the code since `mark` can throw. Unknown when only
    // functions decide it that the rules did not read to the end.
    package Finding throwingSince(in Mark mark) {
        return throwingAfter(mark._throwing);
    }

    private Finding throwingAfter(in Throwing before) {
        import snakebite.frontends.rules.functions: nothrowOf;
        import std.algorithm.comparison: max;

        if (_throwing.numCertain != before.numCertain)
            return Finding.broken;
        // `auto`: a call can make it unknown.
        auto result = _throwing.numUnknown == before.numUnknown
            ? Finding.kept
            : Finding.unknown;
        for (uint end = _throwing.endOpen; end != before.endOpen;) {
            const call = elaboration.openCalls[end - 1];
            const found = nothrowOf(*elaboration, call._function);
            if (found == Finding.broken)
                return found;
            result = max(result, found);
            end = call._endPrevious;
        }
        return result;
    }

    // Reads code that is taken back. Returns whether dmd says that it can
    // throw.
    package Finding throwingIn(Read)(scope Read read) {
        const before = _throwing;
        Finding result;
        readUnreachable({
            read();
            result = throwingAfter(before);
        });
        return result;
    }

    // Reads, with `read`, code that is taken back, but whose calls count as
    // ones that can throw.
    package void uncoded(Read)(scope Read read) {
        const throwing = throwingIn(read);
        if (throwing != Finding.kept)
            addThrow(throwing);
    }

    // Writes, with `write`, code whose calls dmd does not count here as ones
    // that can throw. Returns whether they can.
    package Finding uncounted(Write)(scope Write write) {
        const before = _throwing;
        write();
        const result = throwingAfter(before);
        _throwing = before;
        return result;
    }

    // Writes, with `write`, the copy of a result that a `return` makes: see
    // `_throwingOfCopies`.
    package void copyResult(Write)(scope Write write) {
        import std.algorithm.comparison: max;

        const before = _throwing;
        write();
        _throwingOfLastCopy = throwingAfter(before);
        _throwing = before;
        // The rules stop at one that is unknown, so that one is the stronger.
        _throwingOfCopies = max(_throwingOfCopies, _throwingOfLastCopy);
    }

    package Finding throwingOfCopies() const @safe @nogc nothrow pure {
        return _throwingOfCopies;
    }

    // A full expression starts.
    package void startThrowing() @safe @nogc nothrow pure {
        _throwingBefore = _throwing;
        _throwingOfLastCopy = Finding.kept;
    }

    // As `throwingSince`, for the full expression up to now.
    package Finding throwingOfExpression() {
        import std.algorithm.comparison: max;

        return _throwingOfLastCopy == Finding.broken
            ? Finding.broken
            : max(_throwingOfLastCopy, throwingAfter(_throwingBefore));
    }

    // As above, for all the code that is not taken back.
    package Finding throwing() {
        return throwingAfter(Throwing.init);
    }

    // As `hasThrowSince`, for all the code that is not taken back.
    package bool hasThrow() const @safe @nogc nothrow pure {
        return _throwing != Throwing.init;
    }

    // The code gets a call of a function that can throw, or of one that the
    // rules read now.
    package void addThrow(in Finding nothrow_)
        @safe @nogc nothrow pure
    in (nothrow_ != Finding.kept)
    {
        if (nothrow_ == Finding.unknown)
            ++_throwing.numUnknown;
        else
            ++_throwing.numCertain;
    }

    // The code gets a call of `function_`, whose body nothing read.
    package void addOpenCall(in FunctionIndex function_) {
        elaboration.openCalls.put(OpenCall(function_, _throwing.endOpen));
        _throwing.endOpen = elaboration.openCalls.length;
    }

    // The code gets an operation for which dmd makes a call or an assignment
    // that the source does not show: a check calls a hook when it fails, and a
    // comparison of memory calls `memcmp`.
    package void addHidden() @safe @nogc nothrow pure {
        ++_numHidden;
    }

    // The code of the expression at `node` can show how two addresses compare.
    // `isOfText` says whether the types permit that they are of texts.
    package void addComparison(in NodeIndex node, in bool isOfText) {
        static if (hasCode)
            elaboration.addComparison(source, node, isOfText);
    }

    // The code gets the address of a thread-local variable.
    package void addThreadAddress() @safe @nogc nothrow pure {
        ++_numThreadAddresses;
    }

    // Another path can come to the position.
    package void addLabel() @safe @nogc nothrow pure {
        hasLabel = true;
        fieldsSet.addLabel;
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
        // Not `auto`: most functions have none.
        OpenGuard[] guards;
        if (hasUnwinding)
            guards = _unwinding.savedGuards;
        read();
        discardSince(start);
        _firstUnreached = outer;
        if (hasUnwinding)
            _unwinding.restoreGuards(guards);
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

    // Writes the address of the variable or the other storage that has `value`
    // to `destination`, for a program that names it.
    package void storeAddress(in Value value, in size_t destination) {
        const isPlaced = !value.isConstant && !value.isResult;
        const stored = isPlaced ? value : owned(value);
        const kind = addressKindOf(stored);
        const width = kind == AddressOf.array
            ? factsOf(value.type).size
            : size_t.sizeof;
        writer.loadAddress(destination, stored.place, kind, width);
        if (Reading.hasCode && stored.isVariable)
            noteNamed(stored.place);
    }

    // The next instruction returns `value`, or its address, from a function
    // that returns `ref`.
    package void noteReturned(in Value value) {
        import snakebite.backends.bytecode.guarded: Guard;

        if (!Reading.hasCode)
            return;
        const kind = addressKindOf(value);
        const isObject = kind == AddressOf.object;
        if (isObject || kind == AddressOf.reference)
            writer.guardAddress(
                isObject ? Guard.Kind.object : Guard.Kind.reference,
                addressOf(value.place),
            );
    }

    // A function gets the address of the temporary that has `value`. The
    // program can come here again, and then an address of the last value has to
    // keep that one.
    package void guardTemporary(in Value value) {
        static if (hasCode)
            writer.guardTemporary(value.place, factsOf(value.type).size);
    }

    // The next instruction gives the struct `target` a new value.
    package void guardWhole(in Value target) {
        import snakebite.backends.bytecode.guarded: Guard;
        import snakebite.frontends.rules.lifetimes: hasLifetime;
        import snakebite.frontends.rules.typetable: isAggregate;

        // An assignment that has to destroy or to copy is a call of a function
        // of the struct.
        const canBeObject = Reading.hasCode && target.path.isPointee
            && !target.type.isBasic
            && elaboration.kindOf(target.type).isAggregate
            && !hasLifetime(this, target.type);
        if (!canBeObject)
            return;
        const slot = slotWithAddressOf(target.place);
        if (!slot.isNull)
            writer.guardAddress(Guard.Kind.whole, slot.get);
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
        if (value.path.isReceiver)
            return AddressOf.receiver;
        // Another value has an address of its own, or is a part.
        const part = value.path.isField
            ? AddressOf.field
            : value.path.isInStruct ? AddressOf.partOfStruct : AddressOf.place;
        if (slotWithAddressOf(value.place).isNull)
            return part;
        if (value.path.isVariable)
            return AddressOf.reference;
        if (value.path.isObject)
            return AddressOf.object;
        return value.path.isPointee ? AddressOf.pointee : part;
    }

    // The frame slot that holds the address of what is at `place`.
    package size_t addressOf(in size_t place) {
        const slot = slotWithAddressOf(place);
        if (!slot.isNull)
            return slot.get;
        const address = writer.reserveTemporary(TypeFacts.pointer);
        writer.loadAddress(address, place);
        return address;
    }

    // The frame slot that holds the address of `place` already, or null. The
    // address of the variables of a function around this one is not the one of
    // its first variable, when a closure has them.
    private auto slotWithAddressOf(in size_t place) {
        import snakebite.frontends.rules.closures: isOuterContext;

        // `auto`: it can lose the slot.
        auto slot = CodeWriter.slotWithAddressOf(place);
        if (!slot.isNull && isOuterContext(*elaboration, function_, slot.get))
            slot.nullify;
        return slot;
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

    // `value` as one of the type that the values of its enum have, or `value`
    // when it is not of an enum.
    package Value withoutEnum(in Value value) {
        const type = elaboration.valuesOf(value.type);
        return type == value.type ? value : value.reinterpreted(type);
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

        return elaboration.kindOf(elaboration.valuesOf(type))
            == TypeTable.Kind.dynamicArray;
    }

    // The number of characters of the string constant `value`.
    package size_t lengthOfText(in Value value) {
        import snakebite.frontends.rules.images: numElementsOf;

        const slice = elaboration.valuesOf(value.type);
        const element = elaboration.nextOf(slice);
        return numElementsOf(*elaboration, source, value.text, element);
    }

    private void storeText(in Value value, in size_t place) {
        import snakebite.frontends.rules.images: addressInData;
        import snakebite.frontends.rules.strings: isCharacter;
        import snakebite.native.value: arrayLengthOffset, arrayPointerOffset;

        static if (hasCode) {
            writer.loadWord(
                CodeWriter.placeAfter(place, arrayLengthOffset),
                lengthOfText(value),
            );
            const pointer = CodeWriter.placeAfter(place, arrayPointerOffset);
            const slice = elaboration.valuesOf(value.type);
            const element = elaboration.nextOf(slice);
            // The code of an expression at compile time runs one time, so such
            // an array can have its elements in one place.
            if (function_.isNone && !element.isCharacter)
                writer.loadWord(
                    pointer,
                    addressInData(*elaboration, source, value.text, element),
                );
            else
                writer.loadFixedAddress(
                    pointer,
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
    // constant. Most values are that already, so there is no call for them.
    pragma(inline, true)
    package Value settled()(auto ref in Value value) {
        return value.isResult ? owned(value) : value;
    }

    // Makes `value` what `settled` gives, with no copy of a value that is that
    // already.
    pragma(inline, true)
    package void settle(ref Value value) {
        if (value.isResult)
            value = owned(value);
    }

    // `value` in a place that an instruction can change.
    package Value owned()(auto ref in Value value) {
        const isElsewhere = value.isConstant || value.isResult
            || value.isShared;
        if (!isElsewhere)
            return value;
        const place = temporary(value.type);
        storeNew(value, place);
        return movedTo(value, place);
    }

    // `value`, whose bytes the code puts at `place`.
    package Value movedTo(in Value value, in size_t place) {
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


package enum callWithNoEffect =
    "a call that can have no side effect in this expression";
