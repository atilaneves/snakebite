module snakebite.frontends.rules.functions;


private:


import snakebite.backends.bytecode.vm: Function;
import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.reading: Reading;
import snakebite.frontends.syntax.numbers: DeclarationIndex, NodeIndex;
import snakebite.frontends.syntax.representation: BasicType, Representation;
import snakebite.language.layout.slots: SlotLayout;


// What a call needs to know of a function: its declaration, and where its
// parameters are in its frame.
package(snakebite.frontends) struct FunctionType {
    package(snakebite.frontends) static struct Parameter {
        package(snakebite.frontends) BasicType type;
        package(snakebite.frontends) size_t offset;
    }

    // The node of the declaration.
    package(snakebite.frontends) NodeIndex declaration;
    package(snakebite.frontends) BasicType returnType;
    package(snakebite.frontends) Parameter[] parameters;
    // The part of the frame that holds the parameters, with the alignment of
    // the frame.
    package(snakebite.frontends) SlotLayout frame;
    // The compiled function. It is empty until its body is compiled.
    package(snakebite.frontends) Function* code;
}


// What the rules say of the function declaration at `node`, whose code will be
// in `code`. `parameters` is the storage for the parameters. Null when a
// parameter has the type `void`.
package(snakebite.frontends)
    imported!"std.typecons".Nullable!FunctionType functionType(
    in Representation* syntax,
    in NodeIndex node,
    Function* code,
    ref imported!"snakebite.frontends.syntax.column".Arrays!(
        FunctionType.Parameter) parameters,
) @safe nothrow pure {
    import snakebite.frontends.rules.types: factsOf;
    import std.algorithm.searching: count;
    import std.typecons: nullable, Nullable;

    FunctionType type;
    type.declaration = node;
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


// The node of the function that the declaration `index` of the module declares,
// or none when there is no such function.
package(snakebite.frontends) NodeIndex functionNode(
    in Representation* syntax,
    in DeclarationIndex index,
) @safe {
    import snakebite.frontends.syntax.representation: Node;

    if (index.isNone)
        return NodeIndex.init;
    const declaration = syntax.declaration(index);
    if (declaration.node.isNone
            || syntax.node(declaration.node).kind != Node.Kind.function_)
        return NodeIndex.init;
    if (!declaration.next.isNone)
        syntax.notImplementedAt(
            syntax.declaration(declaration.next).start,
            "two functions with one name",
        );
    return declaration.node;
}


// Whether `type` is one that D permits for `main`. A parameter of `main` has a
// type that this frontend does not have, so a function with one is not valid.
package(snakebite.frontends) bool canBeMain(in FunctionType type)
    @safe @nogc nothrow pure
{
    const returnsStatus = type.returnType == BasicType.int_
        || type.returnType == BasicType.void_;
    return type.parameters.length == 0 && returnsStatus;
}


// Reads the body at `node` of a function of `type` with `reading`, and writes
// its code to `writer`. `fileName` is the name of the source file as the program
// sees it. The result says whether the body is valid.
package(snakebite.frontends)
    imported!"snakebite.frontends.syntax.parser".Validity readBody(Lookup)(
    ref Reading!(Lookup, CodeWriter) reading,
    CodeWriter writer,
    in FunctionType* type,
    in NodeIndex node,
    in string fileName,
) {
    import snakebite.frontends.rules.reading: Local;
    import snakebite.frontends.rules.statements: statement;
    import snakebite.frontends.rules.types: factsOf;
    import snakebite.frontends.syntax.parser: Validity;

    reading.restart(writer, type);
    reading.beginFrame(type.frame);
    foreach (parameter; type.parameters) {
        reading.addDeclared(parameter.offset, parameter.type.factsOf.size);
        reading.addLocal(Local(parameter.type, parameter.offset));
    }

    const flow = statement(reading, node);
    const returnsValue = type.returnType != BasicType.void_;
    if (returnsValue && flow.assumed.falls)
        reading.invalid;
    else if (returnsValue && flow.possible.falls)
        // A path ends that does not return the value that it must return.
        reading.trapAtEnd(fileName, reading.lineOfFunction);
    else if (flow.possible.falls)
        reading.returnVoid;
    return reading.isInvalid ? Validity.invalid : Validity.valid;
}
