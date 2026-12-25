module snakebite.frontends.syntax.templates;


private:


import snakebite.frontends.syntax.numbers:
    BlockIndex, IdentifierNumber, MemberSlot, NameIndex, NodeIndex,
    TemplateIndex;
import snakebite.frontends.syntax.parser: Parser, Validity;
import snakebite.frontends.syntax.representation:
    Node, ParameterUse, SlotUse, Template;
import snakebite.frontends.syntax.token: Keyword, Token;
import snakebite.frontends.syntax.types: aliased;


// Reads the block of `template_`.
package(snakebite.frontends) Validity parseTemplateBody(
    ref Parser parser,
    in TemplateIndex template_,
) @safe {
    import snakebite.frontends.syntax.argumentalias: argumentAliasOf;
    import snakebite.frontends.syntax.declarations: declarationsUntilClose;

    parser.moveIntoTemplate(template_);
    parser.moveTo(parser.bodyStart(template_));
    parser.startBlock(parser.template_(template_).block);
    const body_ = parser.open(Node.Kind.compound);
    declarationsUntilClose(parser);
    parser.close(body_);

    finish(parser, body_);
    if (!parser.isInvalid)
        parser.setArgumentAlias(
            template_,
            argumentAliasOf(parser.syntax, template_),
        );
    parser.moveIntoTemplate(TemplateIndex.init);
    return parser.validity;
}


// Ends the text of the template that the text is in. Its nodes from `first` on
// can use a name before its declaration.
private void finish(ref Parser parser, in NodeIndex first) @safe {
    import snakebite.frontends.syntax.aliasassignments: checkAliasAssignments;

    if (parser.isInvalid)
        return;
    bindLaterNames(parser, first, parser.nextNode, /*depth*/ 0);
    checkAliasAssignments(parser, first);
    parser.keepNames;
}


// Gives each name from `first` to `end` that the template declares its slot:
// the declaration comes after the use. `depth` templates are between the nodes
// and the template.
private void bindLaterNames(
    ref Parser parser,
    in NodeIndex first,
    in NodeIndex end,
    in uint depth,
) @safe {
    // Not `auto`, which is `const` here: it goes over the nodes.
    NodeIndex index = first;
    while (index != end) {
        const node = parser.node(index);
        if (node.kind == Node.Kind.template_) {
            bindLaterNames(
                parser,
                parser.firstChild(index),
                node.end,
                depth + 1,
            );
            index = node.end;
            continue;
        }
        if (node.kind == Node.Kind.name) {
            const identifier = parser.identifierOf(node.name);
            const slot = parser.ownSlotOf(identifier);
            if (!slot.isNone)
                parser.setNode(
                    index,
                    Node.ofSlot(SlotUse(depth, slot), node.name),
                );
        }
        index = NodeIndex(index.value + 1);
    }
}


// Adds the node of a use of `identifier` in a template.
package void addName(
    ref Parser parser,
    in IdentifierNumber identifier,
    in uint position,
) @safe {
    const nameIndex = parser.nameOf(identifier);
    const name = parser.templateNameOf(identifier);
    if (name.isNull) {
        parser.add(Node.ofName(nameIndex), position);
        return;
    }
    const depth = parser.templatePosition.level - name.get.level;
    const use = SlotUse(depth, name.get.slot);
    parser.add(Node.ofSlot(use, nameIndex), position);
}


// The slot of `identifier`, which the text declares at the position. Two
// declarations of one name are in two branches of a `static if`, so they can
// have one slot.
package MemberSlot declaredSlot(
    ref Parser parser,
    in IdentifierNumber identifier,
) @safe {
    const own = parser.ownSlotOf(identifier);
    if (!own.isNone) {
        // In the block it hides the parameter.
        if (isParameter(parser, own))
            parser.missing("a member with the name of a parameter");
        return own;
    }
    const around = parser.templateNameOf(identifier);
    const slot = newSlot(parser, identifier);
    if (!around.isNull)
        hideInBlock(parser, identifier, around.get.level, slot);
    return slot;
}


// Gives a new slot of the template that the text is in to `identifier`.
package MemberSlot newSlot(
    ref Parser parser,
    in IdentifierNumber identifier,
) @safe {
    import std.conv: text;

    if (parser.templatePosition.numSlots == SlotUse.numSlots)
        parser.missing(
            text("a template with more than ", SlotUse.numSlots, " names"),
        );
    return parser.addSlot(identifier);
}


// Gives a new slot to `identifier`, a parameter of the template that the text
// is in.
private MemberSlot parameterSlot(
    ref Parser parser,
    in IdentifierNumber identifier,
) @safe {
    if (!parser.ownSlotOf(identifier).isNone)
        parser.fail;
    return newSlot(parser, identifier);
}


// Whether `slot` is the one of a parameter of the template that the text is
// in.
private bool isParameter(ref Parser parser, in MemberSlot slot) @safe {
    return slot.value < parser.ownTemplate.numParameters;
}


// The slot of `identifier`, which an `is()` declares. Two `is()` of a template
// can declare one name, for example on both sides of `||`: the text after them
// uses the one that matched, so they have one slot.
package MemberSlot matchedSlot(
    ref Parser parser,
    in IdentifierNumber identifier,
) @safe {
    if (!parser.isInTemplate)
        parser.missing("an `is()` that declares a name outside a template");
    const own = parser.ownSlotOf(identifier);
    return own.isNone || isParameter(parser, own)
        ? newSlot(parser, identifier)
        : own;
}


// The block that the text is in declares `identifier` in `slot`. The uses of
// the name before that got the slot of a template around the block, with the
// level `outerLevel`. They get `slot`: when an instance does not have the
// declaration, the rules look for the name in the templates around it.
private void hideInBlock(
    ref Parser parser,
    in IdentifierNumber identifier,
    in uint outerLevel,
    in MemberSlot slot,
) @safe {
    const position = parser.templatePosition;
    const first = parser.bodyOf(position.template_);
    const numHidden = position.level - outerLevel;
    parser.replaceUses(first, identifier, (in Node node) {
        const isHidden = node.kind == Node.Kind.slot
            && node.slotUse.depth >= numHidden;
        if (!isHidden)
            return node;
        const depth = node.slotUse.depth - numHidden;
        return Node.ofSlot(SlotUse(depth, slot), node.name);
    });
}


// The nodes from `first` on that use `identifier` use `slot`: they are the
// parts of a list of parameters, or of an `is()`, that comes before the
// declaration of the name.
package void bindUses(
    ref Parser parser,
    in NodeIndex first,
    in IdentifierNumber identifier,
    in MemberSlot slot,
) @safe {
    parser.replaceUses(
        first,
        identifier,
        (in Node node) => Node.ofSlot(SlotUse(/*depth*/ 0, slot), node.name),
    );
}


// The rest of the declaration of the template `name`, from its parameters on.
// The node of the declaration is open. `typeStart` is the place of the type in
// the text, or null when there is none: the type of an `enum` is before its
// name. Returns the template.
package TemplateIndex templateDeclaration(
    ref Parser parser,
    in Template.Form form,
    in NameIndex name,
    in imported!"std.typecons".Nullable!uint typeStart,
) @safe {
    import snakebite.frontends.syntax.declarations: conditionInParentheses;

    // `auto`: it gets what the text says.
    auto record = newTemplate(parser, form, name);
    const template_ = parser.addTemplate(record);
    parser.add(Node.ofRecord(template_), parser.token.start);
    const outer = parser.enterTemplate(template_);

    record.parameters = parser.nextNode;
    parser.expect(Token.Kind.parenOpen);
    const list = parameters!parameterSlot(parser);
    parser.expect(Token.Kind.parenClose);
    record.numParameters = list._numParameters;
    record.isVariadic = list._isVariadic;

    record.constraint = parser.nextNode;
    // The short forms of `alias` and `enum` have no constraint.
    if (form == Template.Form.block && parser.accept(Keyword.if_)) {
        conditionInParentheses(parser);
        // The block does not see the names that the constraint declares.
        const numSlots = parser.templatePosition.numSlots;
        foreach (slot; list._numParameters .. numSlots)
            parser.hideSlot(MemberSlot(slot));
    } else
        parser.absent;

    record.type = parser.nextNode;
    if (typeStart.isNull)
        parser.absent;
    else {
        const position = parser.token.start;
        parser.moveTo(typeStart.get);
        parser.wholeType;
        parser.moveTo(position);
    }

    if (form == Template.Form.block)
        record.block = templateBlock(parser);
    else {
        parser.expect(Token.Kind.assign);
        record.value = parser.nextNode;
        if (form == Template.Form.alias_)
            parser.aliased;
        else
            parser.wholeAssignment;
        endOfDeclaration(parser);
    }

    parser.setTemplate(template_, record);
    // This gives the names to the record in the representation.
    finish(parser, record.parameters);
    parser.leaveTemplate(outer);
    return template_;
}


// The `;` after a value that a declaration gives a name to.
package void endOfDeclaration(ref Parser parser) @safe {
    if (parser.token == Token.Kind.comma)
        parser.missing("two names in one declaration");
    parser.expect(Token.Kind.semicolon);
}


// The start of the record of a template in the one that the text is in. `name`
// is none for a function literal.
private Template newTemplate(
    ref Parser parser,
    in Template.Form form,
    in NameIndex name,
) @safe {
    import std.conv: text;

    const outer = parser.templatePosition;
    // `auto`: the caller completes it.
    auto record = Template(
        form: form,
        name: name,
        level: outer.level + 1,
        outer: outer.template_,
    );
    if (record.level > SlotUse.maxDepth)
        parser.missing(
            text("a template in ", SlotUse.maxDepth, " other templates"),
        );
    return record;
}


private BlockIndex templateBlock(ref Parser parser) @safe {
    if (parser.token == Token.Kind.braceOpen)
        return parser.passTemplateBlock;
    parser.fail;
    return BlockIndex.init;
}


// What a list of parameters is besides its nodes.
private struct ParameterList {
    private uint _numParameters;
    // Whether the last one takes the rest of the arguments.
    private bool _isVariadic;
}


// The parameters of a template or of an `is()` up to the `)`. `slotOf` gives
// the slot of a parameter.
package ParameterList parameters(alias slotOf)(ref Parser parser) @safe {
    const first = parser.nextNode;
    ParameterList result;
    while (parser.token != Token.Kind.parenClose) {
        // Nothing can follow the parameter that takes the rest.
        if (result._isVariadic)
            parser.fail;
        if (parser.isInvalid)
            break;
        const use = parameter!slotOf(parser, first);
        ++result._numParameters;
        result._isVariadic = use.kind == ParameterUse.Kind.sequence;
        if (parser.token != Token.Kind.parenClose)
            parser.expect(Token.Kind.comma);
    }
    return result;
}


// One parameter of the list whose nodes start at `first`.
private ParameterUse parameter(alias slotOf)(
    ref Parser parser,
    in NodeIndex first,
) @safe {
    ParameterUse use;
    const parameter = parser.open(Node.Kind.templateParameter);
    if (parser.accept(Keyword.alias_))
        use.kind = ParameterUse.Kind.alias_;
    else if (parser.token == Keyword.this_)
        parser.missing("a `this` parameter of a template");
    if (parser.token.isName && endsName(parser.peek))
        parser.absent;
    else if (use.kind == ParameterUse.Kind.alias_)
        parser.missing("an `alias` parameter with a type");
    else {
        use.kind = ParameterUse.Kind.value;
        parser.wholeType;
    }

    const identifier = parser.identifier;
    use.slot = slotOf(parser, identifier);
    if (parser.accept(Token.Kind.ellipsis))
        use.kind = ParameterUse.Kind.sequence;
    if (use.kind != ParameterUse.Kind.sequence
            && parser.accept(Token.Kind.colon))
        specialisation(parser, use.kind);
    else
        parser.absent;
    if (use.kind != ParameterUse.Kind.sequence
            && parser.accept(Token.Kind.assign))
        defaultArgument(parser, use.kind);
    else
        parser.absent;
    parser.setParameterUse(parameter, use);
    parser.close(parameter);
    if (!parser.isInvalid)
        bindUses(parser, first, identifier, use.slot);
    return use;
}


private void specialisation(ref Parser parser, in ParameterUse.Kind kind)
    @safe
{
    import snakebite.failure.report: internalFailure;

    final switch (kind) with (ParameterUse.Kind) {
        case type: return parser.wholeType;
        case value: return parser.wholeConditional;
        case alias_: return parser.typeOrConditional;
        case sequence:
            internalFailure("a sequence parameter has no specialisation");
    }
}


private void defaultArgument(ref Parser parser, in ParameterUse.Kind kind)
    @safe
{
    if (kind == ParameterUse.Kind.value)
        parser.wholeAssignment;
    else
        specialisation(parser, kind);
}


// Whether a parameter whose name is before the token `next` has no type.
private bool endsName(in Token next) @safe @nogc nothrow pure {
    return next == Token.Kind.comma || next == Token.Kind.parenClose
        || next == Token.Kind.colon || next == Token.Kind.assign
        || next == Token.Kind.ellipsis;
}


// `{ ... }` as an expression: a function with no parameters.
package void functionLiteral(ref Parser parser) @safe {
    const position = parser.token.start;
    // `auto`: it gets the block.
    auto record =
        newTemplate(parser, Template.Form.block, /*name*/ NameIndex.init);
    record.block = templateBlock(parser);
    parser.add(Node.ofLiteral(parser.addTemplate(record)), position);
}
