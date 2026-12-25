module snakebite.frontends.rules.reading;


private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.types: factsOf;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbers: NameIndex, NodeIndex, Slot;
import snakebite.frontends.syntax.representation:
    BasicType, Children, LeftChain, Node, Representation;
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
//   `functionOf(name, node)`: the `FunctionType` of the function that the free
//     name `name` at `node` refers to, or null when no declaration has it;
//   `valueAt(node)`: the value of the expression at `node`, which only its
//     meaning at compile time gives; it has no value when it is not valid;
//   `permitsNoValue`: whether an operator whose operands are known, but give no
//     value, as in `1 / 0`, is valid;
//   `constant(value, facts)`: the address of a constant;
//   `arguments(numArguments)`: storage for the arguments of a call.
package(snakebite.frontends) struct Reading(Lookup) {
    private Lookup* _lookup;
    private const(Representation)* _syntax;
    // The rules write code through the reading.
    package(snakebite.frontends) CodeWriter writer;
    alias writer this;

    package BasicType returnType;
    // The parameters and the variables of the function.
    package Column!(Local, Slot) locals;
    // The innermost loop, when the statement is in one.
    package Nullable!Loop loop;

    package(snakebite.frontends) this(
        Lookup* lookup,
        const(Representation)* syntax,
    ) {
        _lookup = lookup;
        _syntax = syntax;
    }

    // Prepares for the body of another function, whose code goes to `writer`.
    package void restart(CodeWriter writer, in BasicType returnType) {
        this.writer = writer;
        this.returnType = returnType;
        locals.truncate(0);
        loop.nullify;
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

    package auto functionOf(in NameIndex name, in NodeIndex node) {
        return _lookup.functionOf(name, node);
    }

    // The value at compile time of the expression at `node`. An expression
    // with none is an error.
    package Value valueAt(in NodeIndex node) {
        const value = _lookup.valueAt(node);
        return value.isConstant ? value : invalid;
    }

    // What an operator that gives a value of `type` gives for operands such as
    // those of `1 / 0`.
    package Value withoutValue(in BasicType type) {
        return _lookup.permitsNoValue
            ? Value.ofPlace(temporary(type), type)
            : invalid;
    }

    package auto arguments(in size_t numArguments) {
        return _lookup.arguments(numArguments);
    }

    // The address of the constant `value`.
    package auto constantOf(in Value value)
    in (value.isConstant)
    {
        return _lookup.constant(value.constant, value.type.factsOf);
    }

    // Reads a part that no path of the program reaches. D checks such a part;
    // its code is taken back.
    package void readUnreachable(Read)(scope Read read) {
        const mark = writer.mark;
        // `auto`: it goes back into the reading.
        auto outer = loop;
        read();
        writer.discardSince(mark);
        loop = outer;
    }

    // Storage for a value of `type` that only the code reads.
    package size_t temporary(in BasicType type) {
        return writer.reserveTemporary(type.factsOf);
    }

    // Writes `value` to `place`.
    package void store(in Value value, in size_t place) {
        const width = value.type.factsOf.size;
        final switch (value.kind) with (Value.Kind) {
            case none:
                break;
            case constant:
                writer.loadConstant(place, constantOf(value), width);
                break;
            case stored:
                writer.copyValue(place, value.place, width);
                break;
            case result:
                writer.placeResult(place);
                break;
        }
    }

    // Nothing uses `value`, which the last code gives.
    package void drop(in Value value) {
        if (value.kind == Value.Kind.result && !isInvalid)
            writer.dropResult(value.type.factsOf);
    }

    // `value` with a place that stays when more code is written, or a
    // constant.
    package Value settled(Value value) {
        return value.kind == Value.Kind.result ? owned(value) : value;
    }

    // `value` in a place that an instruction can change.
    package Value owned(Value value) {
        const isOwned =
            value.kind == Value.Kind.stored && value.variable.isNone;
        if (isOwned || !value.isUsable)
            return value;
        const place = temporary(value.type);
        store(value, place);
        value.kind = Value.Kind.stored;
        value.variable = Slot.init;
        value.place = place;
        return value;
    }

    // The place of `value`, also for a constant.
    package size_t placeOf(in Value value) {
        return value.kind == Value.Kind.stored
            ? value.place
            : owned(value).place;
    }
}
