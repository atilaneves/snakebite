module snakebite.frontends.syntax.variables;


private:


import snakebite.frontends.syntax.numbers: NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.parser: Parser;
import snakebite.frontends.syntax.representation:
    FunctionAttributes, Node, Qualifiers, TemplateName, VariableRecord;
import snakebite.frontends.syntax.token: Token;
import std.typecons: Nullable;


// Reads the variables of one declaration that are not in the frame of a
// function, as `int a, b = 2;`: those of a module, and with `static` those of a
// struct or a function. The position is at the first name. The declaration
// starts at the byte `start` with `attributes`, and has its type at the byte
// `typeStart`, or none. The nodes from `first` on, which are of it, go.
package void variables(
    ref Parser parser,
    in NodeIndex first,
    in FunctionAttributes attributes,
    in uint start,
    in Nullable!uint typeStart = Nullable!uint.init,
) @safe {
    parser.takeBack(first);
    const isShared = (attributes.qualifiers & Qualifiers.shared_) != 0;
    if (isShared && attributes.isGshared)
        return parser.fail;
    if (attributes.isRef)
        parser.missing("a `ref` variable of a module or of a template");
    // D refuses one for a member of a class here. It accepts one from a block
    // around the variable.
    const isOther = attributes.isScope || attributes.isReturn
        || attributes.isDisabled || attributes.isOfClass
        || attributes.isIntrinsic || attributes.isCrtConstructor
        || attributes.isCrtDestructor
        || (attributes.isAuto && !typeStart.isNull);
    if (isOther)
        parser.missing("this attribute of a variable");
    const all = attributes.within(parser.outerAttributes);
    if (all.isFuture)
        parser.missing("`@__future` on a variable");
    const isLikeField = !all.isStatic && parser.isInTemplate
        && isInTemplateOfStruct(parser);
    if (isLikeField) {
        const isAlone = !typeStart.isNull && typeStart.get == start
            && parser.outerAttributes == FunctionAttributes.init;
        if (!isAlone)
            parser.missing(
                "an attribute of a variable of a template in a struct",
            );
    }
    do
        variable(parser, all, start, typeStart, isLikeField);
    while (!parser.isInvalid && parser.accept(Token.Kind.comma));
    parser.expect(Token.Kind.semicolon);
}


// Whether the text, which is in a template, is directly in one that is in a
// struct. dmd permits a variable there that is not `static`, but not with each
// attribute: "cannot use template to add field to aggregate".
private bool isInTemplateOfStruct(ref Parser parser) @safe {
    if (parser.isInMembers || parser.templatePosition.isFunction)
        return false;
    // Not `auto`, which is `const` here: it goes out.
    TemplateIndex template_ = parser.ownTemplate.outer;
    while (!template_.isNone && !parser.template_(template_).hasMembers)
        template_ = parser.template_(template_).outer;
    return !template_.isNone;
}


// One name with its value. `attributes` are all those of the variables.
private void variable(
    ref Parser parser,
    in FunctionAttributes attributes,
    in uint start,
    in Nullable!uint typeStart,
    in bool isLikeField,
) @safe {
    import snakebite.frontends.syntax.templates: declaredSlot;

    const variable =
        parser.add(Node.ofKind(Node.Kind.staticVariable), start);
    parser.setAttributes(variable, attributes.lastUserAttribute);
    const isQualified = attributes.qualifiers != Qualifiers.none;
    const outer = isQualified
        ? parser.open(Node.ofQualified(attributes.qualifiers))
        : NodeIndex.init;
    if (typeStart.isNull)
        parser.absent;
    else
        parser.typeAt(typeStart.get);
    if (isQualified)
        parser.close(outer);

    const position = parser.token.start;
    const name = parser.plainName;
    if (parser.isInvalid)
        return;
    const VariableRecord record = {
        isGshared: attributes.isGshared,
        isStatic: attributes.isStatic,
        isExtern: attributes.isExtern,
        isLikeField: isLikeField,
        linkage: attributes.linkage,
        symbolName: attributes.symbolName,
    };
    const recordNode =
        parser.add(Node.ofRecord(parser.addVariable(record)), position);
    const hasValue = parser.token == Token.Kind.assign;
    const isUninitialized =
        parser.variableInitializer(/*needsValue*/ typeStart.isNull);
    // dmd: "extern symbols cannot have initializers".
    if (record.isExtern && hasValue)
        parser.fail;
    if (parser.isInvalid)
        return;
    if (isUninitialized)
        parser.setUninitialized(recordNode);
    parser.close(variable);
    if (!parser.isInTemplate)
        return;
    const slot = declaredSlot(
        parser,
        parser.identifierOf(name),
        TemplateName.Kind.numbered,
    );
    if (!parser.isInvalid)
        parser.setMemberSlot(variable, slot);
}
