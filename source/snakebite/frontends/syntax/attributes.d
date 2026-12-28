module snakebite.frontends.syntax.attributes;


// The attributes that a source declares itself, such as `@a`, `@b!int(1)` and
// `@(c, 2)`, and the message of a `deprecated`.
//
// Such an attribute is before the declaration or after the parameters of a
// function, and its nodes cannot be in the middle of those of the declaration.
// So the parser goes past the text of it, and reads that when it has the
// declaration.
private:


import snakebite.frontends.syntax.numbers: AttributeIndex, NodeIndex;
import snakebite.frontends.syntax.parser: Parser;
import snakebite.frontends.syntax.representation:
    FunctionAttributes, Node, UserAttribute;
import snakebite.frontends.syntax.token: Token;


// The text of an attribute that the parser went past and did not read yet.
package struct PendingAttribute {
    // The byte after its `@`, or after the `(` of a `deprecated(...)`.
    private uint _start;
    // The byte after its text.
    private uint _end;
    // The attribute that gets the node, or none: a parameter and a member of
    // an enum have the node in their own one, and the module does not have
    // what is in a branch of a `version` that is not taken.
    private AttributeIndex _attribute;
    private Node.AttributeForm _form;
}


// Goes past the attribute whose `@` is before the token, and adds it to
// `attributes`, the ones of one declaration.
package void passUserAttribute(
    ref Parser parser,
    ref FunctionAttributes attributes,
    in Node.AttributeForm form = Node.AttributeForm.user,
) @safe {
    const start = parser.token.start;
    const before = attributes.lastUserAttribute.isNone
        ? parser.outerAttributes.lastUserAttribute
        : attributes.lastUserAttribute;
    parser.skipAttribute;
    if (parser.isInvalid)
        return;
    attributes.lastUserAttribute =
        parser.addAttribute(UserAttribute(before: before));
    addPending(
        parser,
        start,
        parser.token.start,
        attributes.lastUserAttribute,
        form,
    );
}


private void addPending(
    ref Parser parser,
    in uint start,
    in uint end,
    in AttributeIndex attribute,
    in Node.AttributeForm form,
) @safe {
    const counted = parser.isDiscarded ? AttributeIndex.init : attribute;
    parser.addPassed(PendingAttribute(start, end, counted, form));
}


// Goes past the attributes at the position of a parameter or of a member of an
// enum, whose node gets them. Returns whether there is one.
package bool passOwnAttributes(
    ref Parser parser,
    in Node.AttributeForm form,
) @safe {
    import snakebite.frontends.syntax.functions: isKnownAttribute;

    if (parser.token != Token.Kind.at_)
        return false;
    while (parser.accept(Token.Kind.at_)) {
        // dmd: "attribute for function parameter is not supported".
        if (isKnownAttribute(parser.token)) {
            parser.fail;
            return false;
        }
        const start = parser.token.start;
        parser.skipAttribute;
        if (parser.isInvalid)
            return false;
        addPending(
            parser,
            start,
            parser.token.start,
            AttributeIndex.init,
            form,
        );
    }
    // dmd: "variadic parameter cannot have user-defined attributes".
    if (parser.token == Token.Kind.ellipsis)
        parser.fail;
    return true;
}


// Goes past the message of a `deprecated`, whose `(` is at the position.
package void passMessage(ref Parser parser) @safe {
    const start = parser.token.end;
    parser.skipGroup;
    addPending(
        parser,
        start,
        parser.token.start,
        parser.addAttribute(UserAttribute.init),
        Node.AttributeForm.message,
    );
}


// Whether an attribute that the parser went past since there were `numBefore`
// of them has a name for which `isSearched` is true.
package bool hasPassedName(alias isSearched)(
    ref Parser parser,
    in uint numBefore,
) {
    foreach (i; numBefore .. parser.numPassedAttributes) {
        const pending = parser.passedAttribute(i);
        // `auto`: it goes over the text.
        auto lexer = parser.lexerAfterToken;
        lexer.moveTo(pending._start);
        // `auto`: it goes to the end of the attribute.
        auto token = lexer.next;
        while (token.start < pending._end) {
            if (token.isName && isSearched(token.identifier))
                return true;
            token = lexer.next;
        }
    }
    return false;
}


// Whether an attribute that the parser went past since there were `numBefore`
// of them is a literal, as `@8`.
package bool hasPassedLiteral(ref Parser parser, in uint numBefore) @safe {
    foreach (i; numBefore .. parser.numPassedAttributes) {
        // `auto`: `next` moves it.
        auto lexer = parser.lexerAfterToken;
        lexer.moveTo(parser.passedAttribute(i)._start);
        const token = lexer.next;
        if (!token.isName && token != Token.Kind.parenOpen)
            return true;
    }
    return false;
}


// Reads the attributes that the parser went past since there were `numBefore`
// of them, as nodes at the end, and goes back to the position.
package void readPassedAttributes(ref Parser parser, in uint numBefore) @safe {
    pragma(inline, true);

    if (parser.numPassedAttributes != numBefore)
        readEachPassed(parser, numBefore);
}


private void readEachPassed(ref Parser parser, in uint numBefore) @safe {
    const next = parser.token.start;
    foreach (i; numBefore .. parser.numPassedAttributes) {
        if (parser.isInvalid)
            break;
        const pending = parser.passedAttribute(i);
        parser.moveTo(pending._start);
        const node = parser.nextNode;
        readAttribute(parser, pending._form);
        if (canBreakPromise(parser, node, pending._form))
            parser.missing(
                "a function literal in the attribute of a declaration that can "
                    ~ "have `@safe`, `pure`, `nothrow` or `@nogc` around it",
            );
        if (!pending._attribute.isNone)
            parser.placeAttribute(pending._attribute, node);
    }
    parser.dropPassedAttributes(numBefore);
    if (!parser.isInvalid)
        parser.moveTo(next);
}


// Whether the attribute of the source whose nodes start at `first` has a
// function literal that gets a promise, such as `@safe`, from the text around
// the declaration. For a parameter that is also one of its function, whose text
// can be after the parameter.
private bool canBreakPromise(
    ref Parser parser,
    in NodeIndex first,
    in Node.AttributeForm form,
) @safe {
    import std.algorithm.iteration: map;
    import std.algorithm.searching: any;
    import std.range: iota;

    const canHavePromise = form == Node.AttributeForm.ofParameter
        || parser.outerAttributes.hasPromise;
    return canHavePromise && iota(first.value, parser.nextNode.value)
        .map!(value => parser.node(NodeIndex(value)).kind)
        .any!(kind => kind == Node.Kind.functionLiteral);
}


private void readAttribute(ref Parser parser, in Node.AttributeForm form)
    @safe
{
    const attribute = parser.open(Node.ofAttribute(form));
    const isMessage = form == Node.AttributeForm.message;
    if (isMessage) {
        parser.wholeAssignment;
        parser.expect(Token.Kind.parenClose);
    } else if (parser.accept(Token.Kind.parenOpen)) {
        // dmd: "empty attribute list is not allowed".
        if (parser.token == Token.Kind.parenClose)
            return parser.fail;
        while (!parser.isInvalid && parser.token != Token.Kind.parenClose) {
            parser.typeOrAssignment;
            if (parser.token != Token.Kind.parenClose)
                parser.expect(Token.Kind.comma);
        }
    } else
        parser.wholeAttribute;
    if (!parser.isInvalid)
        parser.close(attribute);
}
