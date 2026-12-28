module snakebite.native.signature;


private:

import snakebite.native.value: TypeFacts;
import snakebite.host.sharedtable: SharedTable;


// The part of one argument that decides which register the System V x86-64
// convention puts it in: how wide it is and which kind of register takes it.
// Anything that is not a scalar or a pointer is `other`: the flow below does
// not know how many registers it takes.
package(snakebite) struct Shape {
    package(snakebite) enum Class : ubyte { integer, sse, other }

    package(snakebite) size_t size;
    package(snakebite) uint alignment;
    package(snakebite) Class class_;

    package(snakebite) static Shape of(in TypeFacts facts, in Class class_)
        @safe @nogc nothrow pure
    {
        return Shape(facts.size, facts.alignment, class_);
    }

    package(snakebite) TypeFacts facts() const {
        return TypeFacts(size, alignment, false, false);
    }
}


// The parameters of a function type as the frame layout and the convention
// see them, without the context of a delegate. Two functions with equal
// signatures have equal frame offsets for each parameter.
// `SignatureTable.intern` returns one object for equal signatures, so a call
// compares pointers.
package(snakebite) struct Signature {
    package(snakebite) enum Variadic : ubyte { none, c, d }

    package(snakebite) const(Shape)[] parameters;
    package(snakebite) Variadic variadic;
}

// The signatures of one backend instance. A `Signature*` from one table
// should not meet one from another table. If it does, the pointers differ
// for equal signatures, and the call takes the slow redirect path, which
// still binds each argument to the right parameter. It is not a fault.
public struct SignatureTable {
    private SharedTable!(Signature, Signature) _signatures;

    package(snakebite) const(Signature)* intern(
        in Shape[] parameters, in Signature.Variadic variadic,
    ) {
        // Most functions have the signature of an earlier one, so only a new
        // signature gets a copy of the parameters.
        if (const found = Signature(parameters, variadic) in _signatures)
            return found;
        // `auto`: the table keeps it.
        auto signature = Signature(parameters.dup, variadic);
        return _signatures.insert(signature, signature);
    }
}


// Where a call from the type of a value to a function that the value holds
// puts each argument, and where the function reads each parameter from. The
// two types can differ, because a cast changes the type of the value and not
// the function. The caller puts argument N in the next register of its class
// (or on the stack when the registers are used), and the callee reads its
// parameter M from the register of that class with the same number, so a
// parameter reads the argument that has the same register, and not the
// argument that has the same position.
//
// The callee gets the low bytes of the argument. A parameter with no argument
// in its register is not defined on native code. A C-variadic callee reads
// the arguments that no named parameter reads as its variadic arguments.
//
// A parameter that is not a scalar or a pointer takes no register in this
// model. Such a parameter is matched by position and class only, so the
// arguments after it can be wrong when the types classify it differently.
package(snakebite) struct ArgumentFlow {
    private enum integerRegisters = 6;
    private enum floatingRegisters = 8;

    // The parameters of the type of the value, and the arguments that follow
    // them (the variadic arguments of the call).
    package(snakebite) const(Shape)[] declared;
    package(snakebite) const(Shape)[] surplus;
    // The named parameters of the callee.
    package(snakebite) const(Shape)[] callee;
    // Whether the caller passes a context first, in an integer register.
    // When only the callee has a context, the context reads the argument in
    // that register.
    package(snakebite) bool declaredContext;
    // Whether the callee reads a context first, from an integer register.
    // When only the caller has a context, the parameter in that register
    // reads it.
    package(snakebite) bool calleeContext;

    // What `sourceOf` and `contextSource` give for the context of the
    // caller, which is not one of the arguments.
    package(snakebite) enum size_t contextArgument = size_t.max - 1;

    package(snakebite) size_t argumentCount() const {
        return declared.length + surplus.length;
    }

    package(snakebite) Shape argumentAt(in size_t index) const {
        return index < declared.length
            ? declared[index] : surplus[index - declared.length];
    }

    // The argument that the callee parameter `parameter` reads, or
    // `size_t.max` when no argument is in its register.
    package(snakebite) size_t sourceOf(in size_t parameter) const {
        return sourceAt(locate(callee, null, parameter, calleeContext));
    }

    // The argument that the context of the callee reads, or `size_t.max`
    // when no argument is in its register.
    package(snakebite) size_t contextSource() const {
        return sourceAt(Location(Location.Kind.integer, 0));
    }

    // The arguments that no named parameter and no context reads, in order.
    package(snakebite) size_t[] unread() const {
        auto result = new size_t[](argumentCount);
        size_t count;
        foreach (index; 0 .. argumentCount) {
            bool isRead = calleeContext && contextSource == index;
            foreach (parameter; 0 .. callee.length)
                isRead = isRead || sourceOf(parameter) == index;
            if (!isRead)
                result[count++] = index;
        }
        return result[0 .. count];
    }

    private struct Location {
        enum Kind : ubyte { integer, floating, stack, other }

        Kind kind;
        size_t index;
    }

    private size_t sourceAt(in Location wanted) const {
        if (declaredContext && wanted == Location(Location.Kind.integer, 0))
            return contextArgument;
        foreach (index; 0 .. argumentCount)
            if (locate(declared, surplus, index, declaredContext) == wanted)
                return index;
        return size_t.max;
    }

    // Where the shape at `position` of `first ~ second` goes, after a
    // context when `hasContext`.
    private Location locate(
        in Shape[] first,
        in Shape[] second,
        in size_t position,
        in bool hasContext,
    ) const {
        size_t integers = hasContext ? 1 : 0;
        size_t floats;
        size_t stack;
        const shapeAt = (in size_t index) =>
            index < first.length ? first[index] : second[index - first.length];

        foreach (index; 0 .. position)
            final switch (shapeAt(index).class_) with (Shape.Class) {
            case integer:
                if (integers < integerRegisters)
                    ++integers;
                else
                    ++stack;
                break;
            case sse:
                if (floats < floatingRegisters)
                    ++floats;
                else
                    ++stack;
                break;
            case other:
                break;
            }

        final switch (shapeAt(position).class_) with (Shape.Class) {
        case integer:
            return integers < integerRegisters
                ? Location(Location.Kind.integer, integers)
                : Location(Location.Kind.stack, stack);
        case sse:
            return floats < floatingRegisters
                ? Location(Location.Kind.floating, floats)
                : Location(Location.Kind.stack, stack);
        case other:
            return Location(Location.Kind.other, position);
        }
    }
}
