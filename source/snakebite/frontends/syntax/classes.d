module snakebite.frontends.syntax.classes;


// The expressions that make an object of a class or that ask for its class.
private:


import snakebite.frontends.syntax.parser: Parser;
import snakebite.frontends.syntax.representation: Node;
import snakebite.frontends.syntax.token: Keyword, Token;


// The `super` at the position, which is `this` as a value of the base class.
package void superExpression(ref Parser parser) @safe {
    import snakebite.frontends.syntax.templates: addThis;

    const super_ = parser.open(Node.Kind.super_);
    addThis(parser);
    parser.close(super_);
}


// The `new` at the position.
package void newExpression(ref Parser parser) @safe {
    const new_ = parser.open(Node.Kind.new_);
    parser.advance;
    if (parser.token == Token.Kind.parenOpen)
        parser.missing("a `new` with a place");
    if (parser.token == Keyword.class_)
        parser.missing("a class with no name");
    parser.wholeType;
    if (parser.isInvalid)
        return;
    if (parser.token == Token.Kind.parenOpen)
        parser.arguments;
    if (!parser.isInvalid)
        parser.close(new_);
}


// The `typeid` at the position.
package void typeidExpression(ref Parser parser) @safe {
    const typeid_ = parser.open(Node.Kind.typeid_);
    parser.advance;
    parser.expect(Token.Kind.parenOpen);
    parser.typeOrAssignment;
    parser.expect(Token.Kind.parenClose);
    parser.close(typeid_);
}
