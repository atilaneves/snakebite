module snakebite.frontends.rules.calls;


private:


import snakebite.frontends.rules.reading: Reading;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.numbers: NodeIndex;


package Value callValue(Lookup)(ref Reading!Lookup reading, in NodeIndex node) {
    import snakebite.backends.bytecode.vm: Arg, CallSite, discardResult;
    import snakebite.backends.bytecode.writer: inWindow;
    import snakebite.frontends.rules.expressions: converted;
    import snakebite.frontends.rules.ranges: Range;
    import snakebite.frontends.rules.types: factsOf;
    import snakebite.frontends.syntax.representation: BasicType, Node;

    // `auto`: it goes over the callee and then over the arguments.
    auto children = reading.children(node);
    const calleeNode = children.front;
    children.popFront;
    const callee = reading.node(calleeNode);
    if (callee.kind != Node.Kind.name)
        reading.notImplemented(node, "a call of something that is not a name");
    const type = reading.functionOf(callee.name, calleeNode);
    if (type is null) {
        // It stops at a name whose meaning this frontend does not have. No
        // other name is one of a function.
        reading.valueAt(calleeNode);
        return reading.invalid;
    }

    const returnFacts = type.returnType.factsOf;
    const window = reading.windowOf(
        type.frame.alignment,
        type.parametersEnd,
        returnFacts.size,
        returnFacts.alignment,
    );
    // `auto`: the loop sets them.
    auto arguments = reading.arguments(type.parameters.length);
    {
        const open = reading.openWindow(window);
        foreach (i, parameter; type.parameters) {
            if (children.empty)
                return reading.invalid;
            const value = converted(reading, children.front, parameter.type);
            children.popFront;
            const place = inWindow(window, parameter.offset);
            reading.store(value, place);
            arguments[i] =
                Arg(place, parameter.offset, parameter.type.factsOf.size);
        }
    }
    if (!children.empty)
        return reading.invalid;

    // `auto`: the code that is written keeps it.
    auto site = CallSite.guest(type.code, arguments, returnFacts.size);
    if (type.returnType == BasicType.void_) {
        reading.callInWindow(site, window, discardResult);
        return Value.init;
    }
    reading.callInWindow(site, window);
    return Value.ofResult(type.returnType, Range.of(type.returnType));
}
