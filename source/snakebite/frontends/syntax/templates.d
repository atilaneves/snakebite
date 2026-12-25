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
    import snakebite.frontends.syntax.declarations: declarationsUntilClose;

    // `auto`: it gets the first node of the block.
    auto syntax = parser.syntax;
    parser.templates.moveInto(syntax, template_);
    const block = syntax.template_(template_).block;
    parser.moveTo(syntax.blocks[block].textStart);
    const body_ = parser.open(Node.Kind.compound);
    syntax.blocks[block].firstNode = body_;
    declarationsUntilClose(parser);
    parser.close(body_);

    finish(parser, body_);
    parser.templates.moveInto(syntax, TemplateIndex.init);
    return parser.validity;
}


// Ends the text of the template that the text is in. Its nodes from `first` on
// can use a name before its declaration.
private void finish(ref Parser parser, in NodeIndex first) @safe {
    // `auto`: it gets the slots and the names of the template.
    auto syntax = parser.syntax;
    if (parser.isInvalid)
        return;
    bindLaterNames(parser, first, parser.nextNode, /*depth*/ 0);

    const position = parser.templates.position;
    // `auto`: it gets what the text says.
    auto record = &syntax.templates[position.template_];
    record.numSlots = position.numSlots;
    if (!record.name.isNone) {
        const own =
            parser.templates.ownSlotOf(syntax.identifierOf(record.name));
        if (!own.isNone && own.value >= record.numParameters)
            record.eponymousSlot = own;
    }
    syntax.setNames(position.template_, parser.templates.ownNames);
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
    // `auto`: the nodes change.
    auto syntax = parser.syntax;
    // Not `auto`, which is `const` here: it goes over the nodes.
    NodeIndex index = first;
    while (index != end) {
        const node = syntax.node(index);
        if (node.kind == Node.Kind.template_) {
            bindLaterNames(
                parser,
                syntax.firstChild(index),
                node.end,
                depth + 1,
            );
            index = node.end;
            continue;
        }
        if (node.kind == Node.Kind.name) {
            const identifier = syntax.identifierOf(node.name);
            const slot = parser.templates.ownSlotOf(identifier);
            if (!slot.isNone)
                syntax.nodes[index] =
                    Node.ofSlot(SlotUse(depth, slot), node.name);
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
    const nameIndex = parser.syntax.nameOf(identifier);
    const name = parser.templates.find(identifier);
    if (name.isNull) {
        parser.add(Node.ofName(nameIndex), position);
        return;
    }
    const depth = parser.templates.position.level - name.get.level;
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
    const own = parser.templates.ownSlotOf(identifier);
    if (!own.isNone) {
        // In the block it hides the parameter.
        if (isParameter(parser, own))
            parser.missing("a member with the name of a parameter");
        return own;
    }
    const around = parser.templates.find(identifier);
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
    if (parser.templates.isFull)
        parser.missing("a template with more than 4096 names");
    return parser.templates.add(identifier);
}


// Gives a new slot to `identifier`, a parameter of the template that the text is
// in.
private MemberSlot parameterSlot(
    ref Parser parser,
    in IdentifierNumber identifier,
) @safe {
    if (!parser.templates.ownSlotOf(identifier).isNone)
        parser.fail;
    return newSlot(parser, identifier);
}


// Whether `slot` is the one of a parameter of the template that the text is
// in.
private bool isParameter(ref Parser parser, in MemberSlot slot) @safe {
    const template_ = parser.templates.position.template_;
    return slot.value < parser.syntax.template_(template_).numParameters;
}


// The slot of `identifier`, which an `is()` declares. Two `is()` of a template
// can declare one name, for example on both sides of `||`: the text after them
// uses the one that matched, so they have one slot.
package MemberSlot matchedSlot(
    ref Parser parser,
    in IdentifierNumber identifier,
) @safe {
    if (!parser.templates.isInTemplate)
        parser.missing("an `is()` that declares a name outside a template");
    const own = parser.templates.ownSlotOf(identifier);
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
    const position = parser.templates.position;
    const first = parser.syntax.bodyOf(position.template_);
    const numHidden = position.level - outerLevel;
    foreach (ref node; nodesFrom(parser, first)) {
        if (!isUseOf(parser, node, identifier)
                || node.kind != Node.Kind.slot)
            continue;
        const depth = node.slotUse.depth;
        if (depth >= numHidden)
            node = Node.ofSlot(SlotUse(depth - numHidden, slot), node.name);
    }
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
    foreach (ref node; nodesFrom(parser, first))
        if (isUseOf(parser, node, identifier))
            node = Node.ofSlot(SlotUse(/*depth*/ 0, slot), node.name);
}


private Node[] nodesFrom(ref Parser parser, in NodeIndex first) @safe {
    return parser.syntax.nodes.items[first.value .. $];
}


private bool isUseOf(
    ref Parser parser,
    in Node node,
    in IdentifierNumber identifier,
) @safe {
    return (node.kind == Node.Kind.slot || node.kind == Node.Kind.name)
        && parser.syntax.identifierOf(node.name) == identifier;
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
    const template_ = addTemplate(parser, form, name);
    parser.add(Node.ofRecord(template_), parser.token.start);
    const outer = parser.templates.start(template_);
    // `auto`: it gets what the text says. The names of the template go into
    // it at the end.
    Template record = parser.syntax.template_(template_);

    record.parameters = parser.nextNode;
    parser.expect(Token.Kind.parenOpen);
    const list = parameters!parameterSlot(parser);
    parser.expect(Token.Kind.parenClose);
    record.numParameters = list.numParameters;
    record.isVariadic = list.isVariadic;

    record.constraint = parser.nextNode;
    // The short forms of `alias` and `enum` have no constraint.
    if (form == Template.Form.block && parser.accept(Keyword.if_)) {
        parser.expect(Token.Kind.parenOpen);
        parser.wholeExpression;
        parser.expect(Token.Kind.parenClose);
        // The block does not see the names that the constraint declares.
        const numSlots = parser.templates.position.numSlots;
        foreach (slot; list.numParameters .. numSlots)
            parser.templates.hide(MemberSlot(slot));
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
            parser.typeOrAssignment;
        endOfDeclaration(parser);
    }

    parser.syntax.templates[template_] = record;
    finish(parser, record.parameters);
    parser.templates.leave(outer);
    return template_;
}


// The `;` after a value that a declaration gives a name to.
package void endOfDeclaration(ref Parser parser) @safe {
    if (parser.token == Token.Kind.comma)
        parser.missing("two names in one declaration");
    parser.expect(Token.Kind.semicolon);
}


// Adds a template in the one that the text is in. `name` is none for a
// function literal.
private TemplateIndex addTemplate(
    ref Parser parser,
    in Template.Form form,
    in NameIndex name,
) @safe {
    const outer = parser.templates.position;
    const Template record = {
        form: form,
        name: name,
        level: outer.level + 1,
        outer: outer.template_,
    };
    if (record.level > SlotUse.maxDepth)
        parser.missing("a template in 15 other templates");
    return parser.syntax.templates.put(record);
}


private BlockIndex templateBlock(ref Parser parser) @safe {
    if (parser.token == Token.Kind.braceOpen)
        return parser.passTemplateBlock;
    parser.fail;
    return BlockIndex.init;
}


// What a list of parameters is besides its nodes.
private struct ParameterList {
    private uint numParameters;
    // Whether the last one takes the rest of the arguments.
    private bool isVariadic;
}


// The parameters of a template or of an `is()` up to the `)`. `slotOf` gives
// the slot of a parameter.
package ParameterList parameters(alias slotOf)(ref Parser parser) @safe {
    const first = parser.nextNode;
    ParameterList result;
    while (parser.token != Token.Kind.parenClose) {
        // Nothing can follow the parameter that takes the rest.
        if (result.isVariadic)
            parser.fail;
        if (parser.isInvalid)
            break;
        const use = parameter!slotOf(parser, first);
        ++result.numParameters;
        result.isVariadic = use.kind == ParameterUse.Kind.sequence;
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
    parser.syntax.nodes[parameter].parameterUse = use;
    parser.close(parameter);
    if (!parser.isInvalid)
        bindUses(parser, first, identifier, use.slot);
    return use;
}


private void specialisation(ref Parser parser, in ParameterUse.Kind kind)
    @safe
{
    if (kind == ParameterUse.Kind.type)
        parser.wholeType;
    else
        parser.typeOrConditional;
}


private void defaultArgument(ref Parser parser, in ParameterUse.Kind kind)
    @safe
{
    if (kind == ParameterUse.Kind.value)
        parser.typeOrAssignment;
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
    const template_ =
        addTemplate(parser, Template.Form.block, /*name*/ NameIndex.init);
    parser.syntax.templates[template_].block = templateBlock(parser);
    parser.add(Node.ofLiteral(template_), position);
}
