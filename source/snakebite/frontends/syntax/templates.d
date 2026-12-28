module snakebite.frontends.syntax.templates;


private:


import snakebite.frontends.syntax.numbers:
    BlockIndex, IdentifierNumber, MemberSlot, NameIndex, NodeIndex,
    TemplateIndex;
import snakebite.frontends.syntax.parser: Parser, Validity;
import snakebite.frontends.syntax.representation:
    AggregateParts, FunctionAttributes, Node, ParameterUse, Qualifiers, SlotUse,
    Template, aggregateAs, TemplateName, TypeKeyword;
import snakebite.frontends.syntax.token: Keyword, Token;
import snakebite.frontends.syntax.types: aliased, checkQualifiers;


// Reads the block of `template_`, or the body of the function that it is.
package(snakebite.frontends) Validity parseTemplateBody(
    ref Parser parser,
    in TemplateIndex template_,
) @safe {
    import snakebite.frontends.syntax.argumentalias: argumentAliasOf;
    import snakebite.frontends.syntax.declarations:
        aggregateOfTemplate, declarationsUntilClose;
    import snakebite.frontends.syntax.functions: literalBody;

    const record = parser.template_(template_);
    const start = parser.bodyStart(template_);
    parser.moveIntoTemplate(template_, start);
    parser.outerAttributes = record.isFunction
        ? FunctionAttributes.init
        : record.attributes;
    parser.moveTo(start);
    if (record.form == Template.Form.literal)
        literalBody(parser);
    else {
        parser.startBlock(record.block);
        const hasPreconditions =
            record.isFunction && parser.token == Keyword.in_;
        const node = hasPreconditions
            ? Node.ofBodyWithPreconditions
            : Node.ofKind(Node.Kind.compound);
        const body_ = parser.open(node);
        if (hasPreconditions)
            parser.readFunctionWithPreconditions;
        else if (record.isFunction)
            parser.statementsUntilClose;
        else if (record.isAggregate)
            aggregateOfTemplate(parser, record);
        else
            declarationsUntilClose(parser);
        parser.close(body_);
        if (!record.isFunction)
            bindInBlock(parser, body_);
        else if (record.form == Template.Form.functionTemplate)
            delayLocalNames(parser, template_, body_);
    }

    finish(parser);
    if (record.form == Template.Form.block && !parser.isInvalid)
        parser.setArgumentAlias(
            template_,
            argumentAliasOf(parser.syntax, template_),
        );
    parser.moveIntoTemplate(TemplateIndex.init, /*start*/ 0);
    return parser.validity;
}


// A local template can see names that its declaration block gains before
// instantiation. Keep these uses open until the rules have the instance.
private void delayLocalNames(
    ref Parser parser,
    in TemplateIndex index,
    in NodeIndex body_,
) @safe {
    if (parser.isInvalid)
        return;
    if (parser.syntax.localFunctionTemplate(index).isNull)
        return;
    bool hasLaterName(ref Parser parser, in Node node) @safe {
        return parser.syntax.hasLaterLocalName(
            index,
            parser.identifierOf(node.name),
        );
    }

    delayNames!hasLaterName(parser, body_, parser.nextNode, /*depth*/ 0);
}


// Gives the names of the template that the text is in their meaning, for the
// nodes from `first` on: they can use a name before its declaration.
package void bindInBlock(ref Parser parser, in NodeIndex first) @safe {
    import snakebite.frontends.syntax.aliasassignments: checkAliasAssignments;

    if (parser.isInvalid)
        return;
    bindLaterNames(parser, first, parser.nextNode, /*depth*/ 0);
    if (parser.hasOwnMixin)
        delayNames(parser, first, parser.nextNode, /*depth*/ 0);
    checkAliasAssignments(parser, first);
}


// Ends the text of the template that the text is in.
package void finish(ref Parser parser) @safe {
    if (!parser.isInvalid)
        parser.keepNames;
}


// Gives each name from `index` to `end` that the template declares its slot:
// the declaration comes after the use. `depth` templates are between the nodes
// and the template.
package void bindLaterNames(
    ref Parser parser,
    in NodeIndex index,
    in NodeIndex end,
    in uint depth,
) @safe {
    bindLaterNames(parser, index, end, depth, /*canRepeat*/ depth != 0);
}


// As above. `canRepeat` is as for `boundUse`.
private void bindLaterNames(
    ref Parser parser,
    NodeIndex index,
    in NodeIndex end,
    in uint depth,
    in bool canRepeat,
) @safe {
    while (index != end) {
        const node = parser.node(index);
        const isInner = node.kind == Node.Kind.template_
            || node.kind == Node.Kind.aggregate
            || node.kind == Node.Kind.enumType;
        if (isInner) {
            const inside = insideScope(parser, index);
            // The bases of a class are not in the scope of its members.
            bindLaterNames(
                parser,
                parser.firstChild(index),
                inside,
                depth,
                canRepeat,
            );
            bindLaterNames(
                parser,
                inside,
                node.end,
                depth + isScope(parser, index),
                /*canRepeat*/ true,
            );
            index = node.end;
            continue;
        }
        if (node.kind == Node.Kind.name || node.kind == Node.Kind.slot)
            parser.setNode(index, boundUse(parser, index, depth, canRepeat));
        index = NodeIndex(index.value + 1);
    }
}


// Whether the names that the node at `index` has in it are those of a scope of
// its own: a template, and the members of some structs.
private bool isScope(ref Parser parser, in NodeIndex index) @safe {
    const kind = parser.node(index).kind;
    return kind == Node.Kind.template_
        || (kind == Node.Kind.aggregate
            && !parser.isAbsent(parser.parts!AggregateParts(index).record));
}


// The first node of the declaration at `index` that is in the scope of what it
// declares.
private NodeIndex insideScope(ref Parser parser, in NodeIndex index) @safe {
    return parser.node(index).kind == Node.Kind.aggregate
        ? parser.parts!AggregateParts(index).record
        : parser.firstChild(index);
}


// The use at `node` of a name in the block that the text is in, or in one of
// the `depth` templates inside it, at the end of the block. `canRepeat` says if
// the rules can read the use again after they gave it a meaning, as a default
// argument for each call.
private Node boundUse(
    ref Parser parser,
    in NodeIndex node,
    in uint depth,
    in bool canRepeat,
) @safe {
    const use = parser.node(node);
    const isOther =
        use.kind == Node.Kind.slot
            && (!canRepeat || use.slotUse.depth != depth);
    if (isOther)
        return use;
    const identifier = parser.identifierOf(use.name);
    const slot = parser.ownSlotOf(identifier);
    if (slot.isNone)
        return use;
    // D may not have the declaration in a `static if` yet when it reads the
    // use, and only the rules know.
    const name = parser.templateNameOf(identifier).get;
    const isAfter = name.isDeclaredAfter(parser.syntax.positionOf(node));
    // The rules know the fields before they read anything else.
    const canBeField = name.isAhead && isAfter;
    if (use.kind == Node.Kind.name && !canRepeat && !canBeField)
        return useOf(SlotUse(depth, slot), use.name);
    const isAhead = name.kind == TemplateName.Kind.conditional
        && !parser.templatePosition.isFunction && (name.isAhead || isAfter);
    return isAhead
        ? Node.ofLateName(use.name)
        : useOf(SlotUse(depth, slot), use.name);
}


// The use `use` of `name`. The node has no place for a large depth: the rules
// look for such a name.
private Node useOf(in SlotUse use, in NameIndex name)
    @safe @nogc nothrow pure
{
    return use.depth > SlotUse.maxDepth
        ? Node.ofLateName(name)
        : Node.ofSlot(use, name);
}


// Makes each name from `index` to `end` one that the rules look for later when
// the template that the text is in, whose block has a mixin, does not declare
// it itself. `depth` is as for `bindLaterNames`.
private void delayNames(alias accepts = null)(
    ref Parser parser,
    NodeIndex index,
    in NodeIndex end,
    in uint depth,
) @safe {
    while (index != end) {
        const node = parser.node(index);
        if (isScope(parser, index)) {
            const inside = insideScope(parser, index);
            delayNames!accepts(parser, parser.firstChild(index), inside, depth);
            delayNames!accepts(
                parser,
                inside,
                node.end,
                depth + 1,
            );
            index = node.end;
            continue;
        }
        const isOutside = node.kind == Node.Kind.slot
            && (node.slotUse.depth > depth || (node.slotUse.depth == depth
                && isParameter(parser, node.slotUse.slot)));
        if (isOutside || node.kind == Node.Kind.name) {
            static if (is(typeof(accepts) == typeof(null)))
                parser.setNode(index, Node.ofLateName(node.name));
            else if (accepts(parser, node))
                parser.setNode(index, Node.ofLateName(node.name));
        }
        index = NodeIndex(index.value + 1);
    }
}


// The nodes from `first` on are now in the template that the text is in, a new
// one in the template that they were in.
package void moveInto(ref Parser parser, in NodeIndex first) @safe {
    foreach (i; first.value .. parser.nextNode.value) {
        const index = NodeIndex(i);
        const node = parser.node(index);
        if (node.kind != Node.Kind.slot)
            continue;
        const use = SlotUse(node.slotUse.depth + 1, node.slotUse.slot);
        parser.setNode(index, useOf(use, node.name));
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
    if (parser.isLate(identifier, name)) {
        parser.add(Node.ofLateName(nameIndex), position);
        return;
    }
    if (name.isNull)
        parser.add(Node.ofName(nameIndex), position);
    else
        addUse(parser, name.get, nameIndex, position);
}


// Adds the node of a use of `name`, which is the name at `nameIndex`.
private void addUse(
    ref Parser parser,
    in TemplateName name,
    in NameIndex nameIndex,
    in uint position,
) @safe {
    const depth = parser.templatePosition.level - name.level;
    // `auto`: it gets what is known of the name.
    auto node = useOf(SlotUse(depth, name.slot), nameIndex);
    node.assigns = depth != 0 || name.kind != TemplateName.Kind.variable;
    parser.add(node, position);
}


// Adds the node of the `this` at the position, a parameter that the text does
// not declare. A function in a function uses the one of the function around it.
package void addThis(ref Parser parser) @safe {
    const name = parser.templateNameOf(thisIdentifier);
    // `auto`: it goes out to the function.
    auto template_ = parser.templatePosition.template_;
    while (!template_.isNone && !name.isNull
            && parser.template_(template_).isFunction
            && parser.template_(template_).level != name.get.level)
        template_ = parser.template_(template_).outer;
    const isInFunction = !template_.isNone && !name.isNull
        && parser.template_(template_).level == name.get.level;
    if (!isInFunction)
        parser.missing("`this` in this place");
    // No mixin can declare it.
    const nameIndex = parser.nameOf(thisIdentifier);
    addUse(parser, name.get, nameIndex, parser.token.start);
    parser.advance;
}


package(snakebite.frontends) enum thisIdentifier = IdentifierNumber(Keyword.this_);


// The slot of `identifier`, which the text declares at the position. Two
// declarations of one name are in two branches of a `static if`, so they can
// have one slot. `kindInFunction` is the kind of the name in a function.
package MemberSlot declaredSlot(
    ref Parser parser,
    in IdentifierNumber identifier,
    in TemplateName.Kind kindInFunction = TemplateName.Kind.other,
) @safe {
    if (parser.templatePosition.isFunction)
        return slotInFunction(parser, identifier, kindInFunction);
    const own = parser.ownSlotOf(identifier);
    if (!own.isNone) {
        // In the block it hides the parameter.
        if (isParameter(parser, own))
            parser.missing("a member with the name of a parameter");
        parser.declareAgain(identifier);
        const template_ = parser.templatePosition.template_;
        parser.syntax.setDeclaresTwice(template_);
        const isAfterConditional = !parser.isConditional
            && parser.templateNameOf(identifier).get.kind
                == TemplateName.Kind.conditional;
        if (isAfterConditional)
            parser.syntax.setCanHideRepeat(template_);
        return own;
    }
    const around = parser.templateNameOf(identifier);
    const slot = newSlot(parser, identifier, kindHere(parser));
    if (!around.isNull)
        hideInBlock(parser, identifier, around.get.level, slot);
    return slot;
}


// As `declaredSlot`, for a declaration of a function. D does not permit one
// with the name of another one that is visible in the function.
private MemberSlot slotInFunction(
    ref Parser parser,
    in IdentifierNumber identifier,
    in TemplateName.Kind kindOfName,
) @safe {
    const kind = kindHere(parser, kindOfName);
    const around = parser.templateNameOf(identifier);
    const isNew = around.isNull || parser.isDiscarded
        || around.get.level != parser.templatePosition.level;
    if (isNew)
        return newSlot(parser, identifier, kind);

    // D refuses it only when it analyses the body. An instance can be without
    // the declaration before it, or it can be one that D permits to hide.
    if (parser.isAlternative(around.get.slot)
            && !parser.isInInnermostBlock(identifier))
        return newSlot(parser, identifier, kind);
    const isAlternative = kind == TemplateName.Kind.conditional
        && around.get.kind == kind && parser.isInInnermostBlock(identifier);
    if (!isAlternative)
        parser.missing("a second declaration of this name in a function");
    // An instance that has both is not valid.
    const template_ = parser.templatePosition.template_;
    parser.syntax.setDeclaresTwice(template_);
    parser.syntax.setCanHideRepeat(template_);
    return around.get.slot;
}


// The kind of a name that a declaration at the position declares, which is
// `kind` when each instance has the declaration.
private TemplateName.Kind kindHere(
    in ref Parser parser,
    in TemplateName.Kind kind = TemplateName.Kind.other,
) @safe {
    return parser.isConditional ? TemplateName.Kind.conditional : kind;
}


// Gives a new slot of the template that the text is in to `identifier`.
package MemberSlot newSlot(
    ref Parser parser,
    in IdentifierNumber identifier,
    in TemplateName.Kind kind = TemplateName.Kind.other,
) @safe {
    import std.conv: text;

    if (parser.templatePosition.numSlots == SlotUse.numSlots)
        parser.missing(
            text(
                "a template or a function with more than ",
                SlotUse.numSlots,
                " names",
            ),
        );
    return parser.addSlot(identifier, kind);
}


private MemberSlot parameterSlot(
    ref Parser parser,
    in IdentifierNumber identifier,
) @safe {
    if (!parser.ownSlotOf(identifier).isNone)
        parser.fail;
    return newSlot(parser, identifier, TemplateName.Kind.parameter);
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
    if (own.isNone || isParameter(parser, own))
        return newSlot(parser, identifier, TemplateName.Kind.matched);
    const kind = parser.templateNameOf(identifier).get.kind;
    if (parser.templatePosition.isFunction && kind != TemplateName.Kind.matched)
        parser.missing("an `is()` that declares a name of the function");
    return own;
}


// The block that the text is in declares `identifier` in `slot`. The uses of
// the name before that got the slot of a template around the block, with the
// level `outerLevel`. They get `slot` when D can see the declaration before
// its use. Otherwise the rules decide which declaration is visible.
private void hideInBlock(
    ref Parser parser,
    in IdentifierNumber identifier,
    in uint outerLevel,
    in MemberSlot slot,
) @safe {
    const position = parser.templatePosition;
    const first = parser.bodyOf(position.template_);
    const numHidden = position.level - outerLevel;
    const isAhead = parser.templateNameOf(identifier).get.isAhead;
    parser.replaceUses(first, identifier, (in Node node) {
        const isHidden = node.kind == Node.Kind.slot
            && node.slotUse.depth >= numHidden;
        if (!isHidden)
            return node;
        if (isAhead)
            return Node.ofLateName(node.name);
        const depth = node.slotUse.depth - numHidden;
        return useOf(SlotUse(depth, slot), node.name);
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
    import snakebite.frontends.syntax.declarations: bases;

    const template_ = addTemplate(parser, form, name);
    parser.add(Node.ofRecord(template_), parser.token.start);
    const outer = parser.enterTemplate(template_);
    // Not `auto`, which is `const` here: it gets what the text says.
    Template record = parser.template_(template_);
    // Those around a mixin of the template count in place of these.
    if (form != Template.Form.mixinTemplate)
        record.attributes = parser.outerAttributes;
    templateParameters(parser, record);

    // The short forms of `alias` and `enum` have no constraint.
    const hasBlock = form == Template.Form.block
        || form == Template.Form.mixinTemplate || record.isAggregate;
    if (hasBlock && record.attributes.qualifiers != Qualifiers.none)
        parser.missing("a qualifier of a template");
    if (hasBlock)
        constraint(parser, record);
    else {
        record.constraint = parser.nextNode;
        parser.absent;
    }
    record.type = parser.nextNode;
    if (record.isClassOrInterface) {
        bases(parser, form.aggregateAs!TypeKeyword);
        if (parser.token == Keyword.if_)
            parser.missing("a constraint after the bases of a class");
    } else if (typeStart.isNull)
        parser.absent;
    else
        parser.typeAt(typeStart.get);

    if (hasBlock) {
        if (record.isAggregate && parser.token == Token.Kind.semicolon)
            parser.missing("a type with no body");
        record.block = templateBlock(parser);
    } else {
        // `enum f(T)(T a) {}` is a function.
        if (parser.token == Token.Kind.parenOpen
                || parser.token == Token.Kind.braceOpen)
            parser.missing("a function whose type is `enum`");
        parser.expect(Token.Kind.assign);
        record.value = parser.nextNode;
        if (form == Template.Form.alias_) {
            checkQualifiers(parser);
            parser.aliased;
        } else
            parser.wholeAssignment;
        endOfDeclaration(parser);
    }

    parser.setTemplate(template_, record);
    bindInBlock(parser, record.parameters);
    finish(parser);
    parser.leaveTemplate(outer);
    return template_;
}


// The `;` after a value that a declaration gives a name to.
package void endOfDeclaration(ref Parser parser) @safe {
    if (parser.token == Token.Kind.comma)
        parser.missing("two names in one declaration");
    parser.expect(Token.Kind.semicolon);
}


// The parameters of the template `record`, with their parentheses.
package void templateParameters(ref Parser parser, ref Template record)
    @safe
{
    record.parameters = parser.nextNode;
    parser.expect(Token.Kind.parenOpen);
    const list = parameters!parameterSlot(parser);
    parser.expect(Token.Kind.parenClose);
    record.parametersEnd = parser.nextNode;
    record.numParameters = list._numParameters;
    record.isVariadic = list._isVariadic;
}


// The constraint of the template `record`, when it has one. The body does not
// see the names that the constraint declares.
package void constraint(ref Parser parser, ref Template record) @safe {
    import snakebite.frontends.syntax.declarations: conditionInParentheses;

    record.constraint = parser.nextNode;
    if (!parser.accept(Keyword.if_))
        return parser.absent;
    const firstSlot = parser.templatePosition.numSlots;
    conditionInParentheses(parser);
    hideFrom(parser, firstSlot);
}


// The text after the token cannot use the names that a part of the text
// declared. `firstSlot` is the number of slots before that part.
package void hideFrom(ref Parser parser, in uint firstSlot) @safe {
    foreach (slot; firstSlot .. parser.templatePosition.numSlots)
        parser.hideSlot(MemberSlot(slot));
}


// Adds a template in the one that the text is in. `name` is none for a
// function literal.
package TemplateIndex addTemplate(
    ref Parser parser,
    in Template.Form form,
    in NameIndex name,
) @safe {
    import std.conv: text;

    const outer = parser.templatePosition;
    const record = Template(
        form: form,
        name: name,
        level: outer.level + 1,
        outer: outer.template_,
    );
    return parser.addTemplate(record);
}


package BlockIndex templateBlock(ref Parser parser) @safe {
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
    if (parser.accept(Token.Kind.ellipsis)) {
        // `alias a...` and `int a...` are no parameters.
        if (use.kind != ParameterUse.Kind.type)
            parser.fail;
        use.kind = ParameterUse.Kind.sequence;
    }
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
    if (kind == ParameterUse.Kind.value) {
        if (parser.token == Keyword.__FILE___
                || parser.token == Keyword.__LINE___)
            parser.missing("this default argument of a template");
        const default_ = parser.nextNode;
        parser.wholeAssignment;
        parser.stopAtPartOfPlace(default_);
    } else
        specialisation(parser, kind);
}


// Whether a parameter whose name is before the token `next` has no type.
private bool endsName(in Token next) @safe @nogc nothrow pure {
    return next == Token.Kind.comma || next == Token.Kind.parenClose
        || next == Token.Kind.colon || next == Token.Kind.assign
        || next == Token.Kind.ellipsis;
}
