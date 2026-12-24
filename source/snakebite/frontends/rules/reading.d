module snakebite.frontends.rules.reading;


private:


import snakebite.frontends.rules.types: factsOf;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.representation:
    BasicType, Node, Representation;


// The rules of D read the body of one function and write its code at once.
// This is the state of one such reading. `Host` is the compile that asks: it
// answers what the body cannot say, such as what a free name is.
// The host has:
//   `Code`: the type that takes the instructions, with the functions of
//     `CodeWriter`; it can do nothing with them;
//   `functionOf(name, position)`: the `FunctionType` of the function that a
//     free name refers to, or null when no declaration has the name;
//   `valueAt(node)`: the value of an expression that is known at compile
//     time, such as a name of a constant;
//   `constant(value, facts)`: the address of a constant.
package(snakebite.frontends) struct Reading(Host) {
    package Host* host;
    package const(Representation)* syntax;
    package(snakebite.frontends) Host.Code code;
    package BasicType returnType;

    // A parameter or a variable of the function, at the index that its slot
    // gives.
    package static struct Local {
        package BasicType type;
        package size_t offset;
    }
    package Column!Local locals;

    // The jumps that leave the innermost loop or go to its next iteration, or
    // null outside a loop.
    package static struct Loop {
        package Host.Code.PendingJumps breaks;
        package Host.Code.PendingJumps continues;
    }
    package Loop* loop;

    // Whether the rules found an error. No code that they write after it is
    // used, and each rule returns when a part of it is invalid.
    private bool _isInvalid;

    package bool isInvalid() const @safe @nogc nothrow pure {
        return _isInvalid;
    }

    package Value invalid() @safe @nogc nothrow pure {
        _isInvalid = true;
        return Value.init;
    }

    package Node node(in uint index) const @safe @nogc nothrow pure {
        return syntax.nodes[index];
    }

    // Reads a part that no path of the program reaches. D checks such a part;
    // its code is taken back.
    package void readUnreachable(Read)(scope Read read) {
        const mark = code.mark;
        const outer = loop is null ? Loop.init : *loop;
        read();
        code.discardSince(mark);
        if (loop !is null)
            *loop = outer;
    }

    // Storage for a value of `type` that only the code reads.
    package size_t temporary(in BasicType type) {
        return code.reserveTemporary(type.factsOf);
    }

    // Writes `value` to `place`.
    package void store(in Value value, in size_t place) {
        const facts = value.type.factsOf;
        final switch (value.kind) with (Value.Kind) {
            case invalid, none:
                break;
            case constant:
                code.loadConstant(
                    place, host.constant(value.constant, facts), facts.size);
                break;
            case stored:
                code.copyValue(place, value.place, facts.size);
                break;
            case result:
                code.placeResult(place);
                break;
        }
    }

    // `value` with a place that stays when more code is written, or a
    // constant.
    package Value settled(Value value) {
        if (value.kind != Value.Kind.result)
            return value;
        return owned(value);
    }

    // `value` in a place that an instruction can change.
    package Value owned(Value value) {
        if (value.kind == Value.Kind.stored
                && value.variable == Value.noVariable)
            return value;
        const place = temporary(value.type);
        store(value, place);
        auto result = Value.ofPlace(place, value.type);
        result.range = value.range;
        result.convertsTo = value.convertsTo;
        return result;
    }

    // The place of `value`, also for a constant.
    package size_t placeOf(in Value value) {
        return value.kind == Value.Kind.stored
            ? value.place : owned(value).place;
    }
}
