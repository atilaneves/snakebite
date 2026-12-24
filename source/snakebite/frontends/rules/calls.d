module snakebite.frontends.rules.calls;


private:


import snakebite.frontends.rules.expressions: converted;
import snakebite.frontends.rules.ranges: Range;
import snakebite.frontends.rules.reading: Reading;
import snakebite.frontends.rules.types: factsOf;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.representation: BasicType, Node;


package Value callValue(Host)(ref Reading!Host reading, in uint node) {
    import snakebite.backends.bytecode.vm: Arg, CallSite, discardResult;
    import snakebite.backends.bytecode.writer: inWindow;

    const callee = node + 1;
    if (reading.node(callee).kind != Node.Kind.name)
        reading.syntax.notImplemented(
            node, "a call of something that is not a name");
    const type = reading.host.functionOf(reading.node(callee).operand, callee);
    if (type is null) {
        // A name with a value is not one of a function.
        reading.host.valueAt(callee);
        return reading.invalid;
    }

    const returnFacts = type.returnType.factsOf;
    const window = reading.code.windowOf(
        type.frame.alignment,
        type.parametersEnd,
        returnFacts.size,
        returnFacts.alignment,
    );
    const outer = reading.code.openWindow(window);
    auto args = new Arg[type.parameters.length];
    size_t numArguments;
    const end = reading.syntax.after(node);
    for (uint argument = reading.syntax.after(callee); argument != end;
            argument = reading.syntax.after(argument)) {
        if (numArguments == args.length)
            return reading.invalid;
        const parameter = type.parameters[numArguments];
        const value = converted(reading, argument, parameter.type);
        if (reading.isInvalid)
            return Value.init;
        const place = inWindow(window, parameter.offset);
        reading.store(value, place);
        args[numArguments++] =
            Arg(place, parameter.offset, parameter.type.factsOf.size);
    }
    reading.code.closeWindow(outer);
    if (numArguments != args.length)
        return reading.invalid;

    reading.code.callInWindow(
        CallSite.guest(type.code, args, returnFacts.size),
        window,
        discardResult,
    );
    return type.returnType == BasicType.void_
        ? Value.none
        : Value.ofResult(type.returnType, Range.of(type.returnType));
}
