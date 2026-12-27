module snakebite.frontends.syntax.classes;


// The expressions that only a program with classes has: `super` and `typeid`.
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


// The `typeid` at the position.
package void typeidExpression(ref Parser parser) @safe {
    const typeid_ = parser.open(Node.Kind.typeid_);
    parser.advance;
    parser.expect(Token.Kind.parenOpen);
    parser.typeOrAssignment;
    parser.expect(Token.Kind.parenClose);
    parser.close(typeid_);
}
