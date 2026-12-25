module snakebite.frontends.rules.reading;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.elaboration: Reads;
import snakebite.frontends.rules.functions: FunctionType;
import snakebite.frontends.rules.types: factsOf;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbers: LocalIndex, NameIndex, NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, Children, LeftChain, Node, Operator, Representation;
import std.typecons: Nullable;


// A parameter or a variable of the function.
package struct Local {
    package BasicType type;
    package size_t offset;
}


// The jumps that leave a loop, or go to its next iteration.
package struct Loop {
    package CodeWriter.PendingJumps breaks;
    package CodeWriter.PendingJumps continues;
}


// What the rules give an instruction for the place of a result that
// `Reading.store` places later.
package enum unplaced = CodeWriter.Destination.init;


package CodeWriter.Destination placeAt(in size_t offset)
    @safe @nogc nothrow pure
{
    return CodeWriter.Destination(offset);
}


// The rules of D read the body of one function after the other and write the
// code at once. This is the state of that work.
//
// `Lookup` is the type of what the rules ask when the body cannot give the
// answer: what a free name (a name that is not a variable of the function)
// refers to, and where a constant is. It has:
//   `functionAt(declaration)`: the `FunctionType` of the function that the
//     module declares at `declaration`, or null when it is not valid;
//   `constant(value, facts)`: the address of a constant;
//   `arguments(numArguments)`: storage for the arguments of a call;
//   `valueAt(node)`: the value of the expression at `node`, which only its
//     meaning at compile time gives; it has no value when it is not valid.
//
// `Writer` is a `CodeWriter`, or `NoCode` for an expression that nothing runs.
// Such an expression needs only `valueAt`.
package(snakebite.frontends) struct Reading(Lookup, Writer) {
    // Whether something can run the code.
    package enum bool hasCode = is(Writer == CodeWriter);

    private Lookup* _lookup;
    private const(Representation)* _syntax;
    // The rules write code through the reading.
    package(snakebite.frontends) Writer writer;
    alias writer this;

    // The function whose body this reads.
    package const(FunctionType)* function_;
    // The parameters and the variables of the function.
    package Column!(Local, LocalIndex) locals;
    // The innermost loop, when the statement is in one.
    package Nullable!Loop loop;
    // How many operations with a side effect the code has: an assignment or a
    // call. dmd drops some expressions that have none.
    private size_t _numEffects;
    // How many calls the code has that dmd takes as able to throw. It takes a
    // call of a function in its own body as one that cannot.
    private size_t _numThrowing;
    // Whether the expression is a part that dmd does not fold the constants
    // of, such as the arm of `true ? a : b` that is not chosen.
    private bool _isUnfolded;
    // How many operations such parts have that dmd refuses when it folds them.
    private size_t _numUnfoldable;
    package Reads reads;

    package(snakebite.frontends) this(
        Lookup* lookup,
        const(Representation)* syntax,
    ) {
        _lookup = lookup;
        _syntax = syntax;
    }

    // Prepares for the body of another function, whose code goes to `writer`.
    package void restart(Writer writer, in FunctionType* function_) {
        this.writer = writer;
        this.function_ = function_;
        locals.truncate(0);
        loop.nullify;
        _numEffects = 0;
        _numThrowing = 0;
        _isUnfolded = false;
        _numUnfoldable = 0;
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
        return _syntax.node(index);
    }

    package Parts parts(Parts)(in NodeIndex parent) const
        @safe @nogc nothrow pure
    {
        return _syntax.parts!Parts(parent);
    }

    package NodeIndex firstChild(in NodeIndex parent) const
        @safe @nogc nothrow pure
    {
        return _syntax.firstChild(parent);
    }

    package Children children(in NodeIndex parent) const
        @safe @nogc nothrow pure
    {
        return _syntax.children(parent);
    }

    package LeftChain leftChain(in NodeIndex last) const
        @safe @nogc nothrow pure
    {
        return _syntax.leftChain(last);
    }

    package bool isAbsent(in NodeIndex index) const
        @safe @nogc nothrow pure
    {
        return _syntax.isAbsent(index);
    }

    // The value of the integer literal `node`.
    package ulong literalOf(in Node node) const @safe @nogc nothrow pure {
        return _syntax.valueOf(node);
    }

    package noreturn notImplemented(
        in NodeIndex node,
        in char[] construct,
    ) const @safe {
        _syntax.notImplemented(node, construct);
    }

    // The function of the module that the free name `name` refers to, or null
    // when the module declares no such function.
    package const(FunctionType)* functionOf(in NameIndex name) {
        import snakebite.frontends.rules.functions: functionNode;

        static if (hasCode) {
            const node = functionNode(_syntax, _syntax.declarationOf(name));
            return node.isNone ? null : _lookup.functionAt(node);
        } else
            // `valueAt` stops at such a name.
            return null;
    }

    static if (hasCode)
        // Storage for the arguments of a call.
        package auto arguments(in size_t numArguments) {
            return _lookup.arguments(numArguments);
        }

    // The line of the name of the function.
    package auto lineOfFunction() const @safe {
        return _syntax.lineOf(_syntax.nameNodeOf(function_.declaration));
    }

    // Adds `local` as the next variable of the function.
    package void addLocal(in Local local) @safe nothrow pure {
        locals.put(local);
    }

    // The value at compile time of the expression at `node`. An expression
    // with none is an error.
    package Value valueAt(in NodeIndex node) {
        const value = _lookup.valueAt(node);
        return value.isConstant ? value : invalid;
    }

    // The address of the constant `value`.
    package auto constantOf(in Value value)
    in (value.isConstant)
    {
        import snakebite.native.address: Address;

        static if (hasCode)
            return _lookup.constant(value.constant, value.type.factsOf);
        else
            return Address.init;
    }

    // The code up to now, to take back what comes after it.
    package static struct Mark {
        private CodeWriter.Mark _code;
        private size_t _numEffects;
        private size_t _numThrowing;
    }

    package Mark mark() const @safe @nogc nothrow pure {
        return Mark(writer.mark, _numEffects, _numThrowing);
    }

    // Takes back the code since `mark`. Nothing before the mark refers to it.
    package void discardSince(in Mark mark) @safe @nogc nothrow pure {
        writer.discardSince(mark._code);
        _numEffects = mark._numEffects;
        _numThrowing = mark._numThrowing;
    }

    package bool hasEffectSince(in Mark mark) const
        @safe @nogc nothrow pure
    {
        return _numEffects != mark._numEffects;
    }

    // Whether dmd says that the code since `mark` can throw.
    package bool canThrowSince(in Mark mark) const
        @safe @nogc nothrow pure
    {
        return _numThrowing != mark._numThrowing;
    }

    // The code gets a call of `callee`.
    package void addCall(in FunctionType* callee) @safe @nogc nothrow pure {
        addEffect;
        if (callee !is function_)
            ++_numThrowing;
    }

    // The code gets an operation with a side effect.
    package void addEffect() @safe @nogc nothrow pure {
        ++_numEffects;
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

    // Storage for a value of `type` that only the code reads.
    package size_t temporary(in BasicType type) {
        return writer.reserveTemporary(type.factsOf);
    }

    // Writes `value` to `place`.
    package void store(in Value value, in size_t place) {
        const width = value.type.factsOf.size;
        if (value.isConstant)
            writer.loadConstant(place, constantOf(value), width);
        else if (value.isResult)
            writer.placeResult(place);
        else if (value.isUsable)
            writer.copyValue(place, value.place, width);
    }

    // Nothing uses `value`, which the last code gives.
    package void drop(in Value value) {
        if (value.isResult && !isInvalid)
            writer.dropResult(value.type.factsOf);
    }

    // `value` with a place that stays when more code is written, or a
    // constant.
    package Value settled(in Value value) {
        return value.isResult ? owned(value) : value;
    }

    // `value` in a place that an instruction can change.
    package Value owned(in Value value) {
        const isElsewhere = value.isConstant || value.isResult
            || !value.variable.isNone;
        if (!isElsewhere)
            return value;
        const place = temporary(value.type);
        store(value, place);
        return value.movedTo(place);
    }

    // The place of `value`, also for a constant.
    package size_t placeOf(in Value value) {
        return value.isConstant || value.isResult
            ? owned(value).place
            : value.place;
    }
}
