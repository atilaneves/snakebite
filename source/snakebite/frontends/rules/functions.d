module snakebite.frontends.rules.functions;


private:


import snakebite.frontends.rules.reading: Reading;
import snakebite.frontends.syntax.representation:
    BasicType, Node, Representation;


// What a call needs to know of a function: its declaration, and where its
// parameters are in its frame.
package(snakebite.frontends) struct FunctionType {
    package(snakebite.frontends) static struct Parameter {
        package(snakebite.frontends) BasicType type;
        package(snakebite.frontends) size_t offset;
    }

    package(snakebite.frontends) BasicType returnType;
    package(snakebite.frontends) Parameter[] parameters;
    // The part of the frame that holds the parameters.
    package(snakebite.frontends)
        imported!"snakebite.language.layout.slots".SlotLayout frame;
    // The compiled function. It is empty until its body is compiled.
    package(snakebite.frontends)
        imported!"snakebite.backends.bytecode.vm".Function* code;

    // The first byte after the last parameter.
    package(snakebite.frontends) size_t parametersEnd() const
        @safe @nogc nothrow pure
    {
        return frame.size;
    }
}


// What the rules say of the function declaration at `node`, whose code will
// be in `code`. The type of a parameter that is `void` makes it null.
package(snakebite.frontends) FunctionType* functionType(
    in Representation* syntax, in uint node,
    imported!"snakebite.backends.bytecode.vm".Function* code,
) @safe nothrow pure {
    import snakebite.frontends.rules.types: factsOf;

    const first = node + 3; // after its type and its name
    uint end = first;
    while (syntax.nodes[end].kind == Node.Kind.parameter)
        ++end;

    auto type = new FunctionType;
    type.returnType = syntax.nodes[node + 1].type;
    type.parameters = new FunctionType.Parameter[end - first];
    type.code = code;
    foreach (i, ref parameter; type.parameters) {
        parameter.type = syntax.nodes[first + i].type;
        if (parameter.type == BasicType.void_)
            return null;
        parameter.offset = type.frame.reserve(parameter.type.factsOf);
    }
    return type;
}


// Reads the body at `node` of a function of `type` and writes its code to
// `reading`. The result says whether the body is valid.
package(snakebite.frontends)
    imported!"snakebite.frontends.syntax.parser".Validity readBody(Host)(
    ref Reading!Host reading, in FunctionType* type, in uint node,
) {
    import snakebite.frontends.rules.statements: statement;
    import snakebite.frontends.rules.types: factsOf;
    import snakebite.frontends.syntax.parser: Validity;

    reading.returnType = type.returnType;
    reading.code.beginFrame(type.frame.size, type.frame.alignment);
    foreach (parameter; type.parameters) {
        reading.code.addDeclared(
            parameter.offset, parameter.type.factsOf.size);
        reading.locals.put(
            Reading!Host.Local(parameter.type, parameter.offset));
    }

    const flow = statement(reading, node);
    if (flow.falls) {
        if (type.returnType != BasicType.void_)
            reading.invalid;
        reading.code.returnVoid;
    }
    return reading.isInvalid ? Validity.invalid : Validity.valid;
}
