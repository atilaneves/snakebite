module snakebite.frontends.rules.functions;


private:


import snakebite.frontends.rules.reading: Reading;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: BasicType;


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


// What the rules say of the function declaration at `node`, whose code will be
// in `code`. `parameters` is the storage for the parameters. Null when a
// parameter has the type `void`.
package(snakebite.frontends)
    imported!"std.typecons".Nullable!FunctionType functionType(
    in imported!"snakebite.frontends.syntax.representation".Representation*
        syntax,
    in NodeIndex node,
    imported!"snakebite.backends.bytecode.vm".Function* code,
    ref imported!"snakebite.frontends.syntax.column".Arrays!(
        FunctionType.Parameter) parameters,
) @safe nothrow pure {
    import snakebite.frontends.rules.types: factsOf;
    import std.algorithm.searching: count;
    import std.typecons: nullable, Nullable;

    FunctionType type;
    type.returnType = syntax.node(syntax.firstChild(node)).type;
    type.parameters = parameters.take(syntax.parameters(node).count);
    type.code = code;
    size_t numDone;
    foreach (declared; syntax.parameters(node)) {
        // `auto`: it gets its type and its place.
        auto parameter = &type.parameters[numDone++];
        parameter.type = declared.type;
        if (parameter.type == BasicType.void_)
            return Nullable!FunctionType.init;
        parameter.offset = type.frame.reserve(parameter.type.factsOf);
    }
    return type.nullable;
}


// Reads the body at `node` of a function of `type` with `reading`, and writes
// its code to `writer`. The result says whether the body is valid.
package(snakebite.frontends)
    imported!"snakebite.frontends.syntax.parser".Validity readBody(Lookup)(
    ref Reading!Lookup reading,
    imported!"snakebite.backends.bytecode.writer".CodeWriter writer,
    in FunctionType* type,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.reading: Local;
    import snakebite.frontends.rules.statements: statement;
    import snakebite.frontends.rules.types: factsOf;
    import snakebite.frontends.syntax.parser: Validity;

    reading.restart(writer, type.returnType);
    reading.beginFrame(type.frame.size, type.frame.alignment);
    foreach (parameter; type.parameters) {
        reading.addDeclared(parameter.offset, parameter.type.factsOf.size);
        reading.locals.put(Local(parameter.type, parameter.offset));
    }

    const flow = statement(reading, node);
    if (flow.falls) {
        if (type.returnType != BasicType.void_)
            reading.invalid;
        reading.returnVoid;
    }
    return reading.isInvalid ? Validity.invalid : Validity.valid;
}
