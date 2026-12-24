module snakebite.frontends.syntax.templates;


private:


import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.parser: Parser, Validity;
import snakebite.frontends.syntax.representation:
    Block, Node, ParameterUse, Representation, SlotUse, Template;
import snakebite.frontends.syntax.templatescope: TemplateScope;
import snakebite.frontends.syntax.token: Keyword, Token;


// Reads the body of the template whose index is `template_`.
package(snakebite.frontends) Validity parseTemplateBody(
    Representation* syntax, Identifiers* identifiers, in uint template_,
) @safe {
    import snakebite.frontends.syntax.declarations: declarationsUntilClose;

    auto parser = Parser(syntax, identifiers);
    enterOuter(parser, syntax.templates[template_].outer);
    const mark = parser.templates.mark;
    parser.templates.enter(syntax, template_);

    const block = syntax.templates[template_].block;
    parser.moveTo(syntax.blocks[block].textStart);
    syntax.blocks[block].firstNode = parser.nextNode;
    const body_ = parser.open(Node.Kind.compound);
    declarationsUntilClose(parser);
    parser.close(body_);

    finish(parser, mark, template_);
    return parser.validity;
}


private void enterOuter(ref Parser parser, in uint template_) @safe {
    if (template_ == Template.none)
        return;
    enterOuter(parser, parser.syntax.templates[template_].outer);
    parser.templates.enter(parser.syntax, template_);
}


// Ends the text of `template_`, whose names and uses start at `mark`. A use
// before the declaration of its name gets the slot of the name.
private void finish(
    ref Parser parser, in TemplateScope.Mark mark, in uint template_,
) @safe {
    auto syntax = parser.syntax;
    const level = parser.templates.level;
    parser.templates.filterUses(mark, (in TemplateScope.Use use) {
        const node = syntax.nodes[use.node];
        const name = parser.templates.find(syntax.names[node.operand]);
        if (name.isNull || name.get.level != level)
            return true;
        syntax.nodes[use.node] = Node(Node.Kind.slot,
            SlotUse(use.level - level, name.get.slot).packed, node.operand);
        return false;
    });

    auto record = &syntax.templates[template_];
    if (record.name != Template.none) {
        const own = parser.templates.find(syntax.names[record.name]);
        if (!own.isNull && own.get.level == level
                && own.get.slot >= record.numParameters)
            record.eponymousSlot = own.get.slot;
    }
    parser.templates.leave(mark, syntax, template_);
}


// Adds the node of a use of the name `identifier` in a template.
package void addName(
    ref Parser parser, in uint identifier, in uint position,
) @safe {
    const nameIndex = parser.syntax.nameOf(identifier);
    const name = parser.templates.find(identifier);
    if (name.isNull) {
        parser.templates.addUse(parser.nextNode);
        parser.add(Node.Kind.name, 0, nameIndex, position);
        return;
    }
    const use = SlotUse(parser.templates.level - name.get.level, name.get.slot);
    parser.add(Node.Kind.slot, use.packed, nameIndex, position);
}


// The slot of the name `identifier`, which the text declares at the position.
// Two declarations of one name are in two branches of a `static if`, so they
// can have one slot.
package uint declaredSlot(ref Parser parser, in uint identifier) @safe {
    const known = parser.templates.find(identifier);
    if (!known.isNull && known.get.level == parser.templates.level) {
        if (isParameter(parser, known.get.slot))
            parser.fail;
        return known.get.slot;
    }
    if (parser.templates.numSlots == SlotUse.maxSlots)
        parser.missing("a template with more than 4096 names");
    const slot = parser.templates.add(identifier);
    if (!known.isNull)
        hideInBlock(parser, identifier, known.get.level, slot);
    return slot;
}


// Whether `slot` is the one of a parameter of the template that the text is
// in.
private bool isParameter(ref Parser parser, in uint slot) @safe {
    return slot
        < parser.syntax.templates[parser.templates.current].numParameters;
}


// The slot of the name `identifier`, which an `is()` declares. Two `is()` of
// a template can declare one name, for example on both sides of `||`: the text
// after them uses the one that matched, so they have one slot.
package uint matchedSlot(ref Parser parser, in uint identifier) @safe {
    if (parser.templates.level == 0)
        parser.missing("an `is()` that declares a name outside a template");
    const known = parser.templates.find(identifier);
    return !known.isNull && known.get.level == parser.templates.level
            && !isParameter(parser, known.get.slot)
        ? known.get.slot : parser.templates.add(identifier);
}


// The block that the text is in declares `identifier` in `slot`. The uses of
// the name before that got the slot of a template around the block, with the
// level `outerLevel`. They get `slot`: when an instance does not have the
// declaration, the rules look for the name in the templates around it.
private void hideInBlock(
    ref Parser parser, in uint identifier, in uint outerLevel, in uint slot,
) @safe {
    auto syntax = parser.syntax;
    const block = syntax.templates[parser.templates.current].block;
    const numHidden = parser.templates.level - outerLevel;
    foreach (index; syntax.blocks[block].firstNode .. syntax.nodes.length) {
        const node = syntax.nodes[index];
        if (node.kind != Node.Kind.slot
                || syntax.names[node.operand] != identifier)
            continue;
        const use = SlotUse(node);
        if (use.depth >= numHidden)
            syntax.nodes[index] = Node(Node.Kind.slot,
                SlotUse(use.depth - numHidden, slot).packed, node.operand);
    }
}


// The nodes from `first` on that use the name `identifier` use `slot`: they
// are the parts of a list of parameters, or of an `is()`, that comes before
// the declaration of the name.
package void bindUses(
    ref Parser parser, in uint first, in uint identifier, in uint slot,
) @safe {
    auto syntax = parser.syntax;
    foreach (index; first .. syntax.nodes.length) {
        const node = syntax.nodes[index];
        const isUse = node.kind == Node.Kind.slot
            || (node.kind == Node.Kind.name && node.small == 0);
        if (isUse
                && syntax.names[node.operand] == identifier)
            syntax.nodes[index] = Node(Node.Kind.slot,
                SlotUse(/*depth*/ 0, slot).packed, node.operand);
    }
}


// The rest of a template declaration, from its parameters on. `name` is the
// index of its name. The node of the declaration is open.
package void templateDeclaration(
    ref Parser parser, in Template.Form form, in uint name,
    in uint typeStart = 0,
) @safe {
    import snakebite.frontends.syntax.types: type;

    auto syntax = parser.syntax;
    Template record = {
        form: form,
        name: name,
        level: parser.templates.level + 1,
        outer: parser.templates.current,
        block: Template.none,
    };
    if (record.level == SlotUse.maxDepth)
        parser.missing("a template in 15 other templates");
    const template_ = syntax.templates.put(record);
    parser.add(
        Node.Kind.templateRecord, 0, template_, parser.token.start);

    const mark = parser.templates.mark;
    const outer = Around(parser);
    parser.templates.current = template_;
    parser.templates.level = record.level;
    parser.templates.numSlots = 0;

    syntax.templates[template_].parameters = parser.nextNode;
    parser.expect(Token.Kind.parenOpen);
    const numParameters = parameters!addSlot(parser);
    parser.expect(Token.Kind.parenClose);
    syntax.templates[template_].numParameters = numParameters;
    syntax.templates[template_].isVariadic = lastIsSequence(parser);

    const constraint = parser.nextNode;
    // The short forms of `alias` and `enum` have no constraint.
    if (form == Template.Form.block && parser.accept(Keyword.if_)) {
        parser.expect(Token.Kind.parenOpen);
        parser.expression;
        parser.expect(Token.Kind.parenClose);
    } else
        parser.absent;

    // The type of an `enum` is before its name in the text.
    const typeNode = parser.nextNode;
    if (typeStart == 0)
        parser.absent;
    else {
        const position = parser.token.start;
        parser.moveTo(typeStart);
        type(parser);
        parser.moveTo(position);
    }

    const value = parser.nextNode;
    if (form == Template.Form.block)
        body_(parser, template_);
    else {
        parser.expect(Token.Kind.assign);
        parser.assignmentOrType;
        parser.expect(Token.Kind.semicolon);
    }

    auto made = &syntax.templates[template_];
    made.constraint = constraint;
    made.type = typeNode;
    made.value = value;
    finish(parser, mark, template_);
    outer.restore(parser);
}


// Whether the last parameter of the template at the position takes the rest
// of the arguments.
private bool lastIsSequence(ref const Parser parser) @safe {
    const syntax = parser.syntax;
    const record = syntax.templates[parser.templates.current];
    uint node = record.parameters;
    bool result;
    foreach (_; 0 .. record.numParameters) {
        if (parser.validity == Validity.invalid)
            return false;
        result = ParameterUse(syntax.nodes[node]).kind
            == ParameterUse.Kind.sequence;
        node = syntax.after(node);
    }
    return result;
}


// The state of `TemplateScope` around a template in the text.
private struct Around {
    private uint _current, _level, _numSlots;

    private this(ref const Parser parser) @safe @nogc nothrow pure {
        _current = parser.templates.current;
        _level = parser.templates.level;
        _numSlots = parser.templates.numSlots;
    }

    private void restore(ref Parser parser) const @safe @nogc nothrow pure {
        parser.templates.current = _current;
        parser.templates.level = _level;
        parser.templates.numSlots = _numSlots;
    }
}


private void body_(ref Parser parser, in uint template_) @safe {
    if (parser.token != Token.Kind.braceOpen)
        return parser.fail;
    const block = parser.passBlock(Block.Kind.template_, template_);
    if (parser.validity == Validity.valid)
        parser.syntax.templates[template_].block =
            parser.syntax.blocks.put(block);
}


private uint addSlot(ref Parser parser, in uint identifier) @safe {
    return parser.templates.add(identifier);
}


// The parameters of a template or of an `is()` up to the `)`. `slotOf` gives
// the slot of a parameter. Returns the number of parameters.
package uint parameters(alias slotOf)(ref Parser parser) @safe {
    import snakebite.frontends.syntax.types: type;

    enum end = Token.Kind.parenClose;

    const first = parser.nextNode;
    uint result;
    while (parser.token != end) {
        ++result;
        const parameter = parser.open(Node.Kind.templateParameter);
        auto kind = ParameterUse.Kind.type;
        if (parser.token == Keyword.alias_) {
            kind = ParameterUse.Kind.alias_;
            parser.advance;
        } else if (parser.token == Keyword.this_)
            parser.missing("a `this` parameter of a template");
        const next = parser.peek;
        const isName = parser.token.isName
            && (next == Token.Kind.comma || next == end
                || next == Token.Kind.colon || next == Token.Kind.assign
                || next == Token.Kind.ellipsis);
        if (isName)
            parser.absent;
        else if (kind == ParameterUse.Kind.alias_)
            parser.missing("an `alias` parameter with a type");
        else {
            kind = ParameterUse.Kind.value;
            type(parser);
        }

        const identifier = parser.syntax.names[parser.syntax.nameOf(
            parser.name)];
        const slot = slotOf(parser, identifier);
        if (parser.accept(Token.Kind.ellipsis))
            kind = ParameterUse.Kind.sequence;
        foreach (separator; [Token.Kind.colon, Token.Kind.assign])
            if (parser.accept(separator))
                parser.assignmentOrType;
            else
                parser.absent;
        // Nothing can follow the parameter that takes the rest.
        if (kind == ParameterUse.Kind.sequence && parser.token != end)
            parser.fail;
        parser.syntax.nodes[parameter].small =
            cast(ushort) ParameterUse(kind, slot).packed;
        parser.close(parameter);
        bindUses(parser, first, identifier, slot);
        if (parser.token != end)
            parser.expect(Token.Kind.comma);
        if (parser.validity == Validity.invalid)
            break;
    }
    return result;
}


// `{ ... }` as an expression: a function with no parameters.
package void functionLiteral(ref Parser parser) @safe {
    auto syntax = parser.syntax;
    const position = parser.token.start;
    Template record = {
        form: Template.Form.block,
        name: Template.none,
        level: parser.templates.level + 1,
        outer: parser.templates.current,
        block: Template.none,
    };
    if (record.level == SlotUse.maxDepth)
        parser.missing("a function literal in 15 templates");
    const template_ = syntax.templates.put(record);
    body_(parser, template_);
    parser.add(Node.Kind.functionLiteral, 0, template_, position);
}
