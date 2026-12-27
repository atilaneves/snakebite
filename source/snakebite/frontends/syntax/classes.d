module snakebite.frontends.syntax.classes;


// The expression that only a program with classes has: `super`.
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
