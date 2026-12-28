// The names that a function declares after a template in it.
//
// dmd analyses an instance of such a template in the scope of the block that
// has the declaration (`TemplateDeclaration._scope`), and the block gets each
// of its names when dmd comes to the declaration. So an instance can use a name
// that is declared after the template and before the use of the template.
module snakebite.frontends.rules.laternames;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: InstanceIndex, Meaning;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    noEnd, Node, Template, TemplateName;


// A local template uses a name that its declaration block gained after it.
package Meaning localTemplateName(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope outer,
    in InstanceIndex inner,
    in IdentifierNumber identifier,
) {
    const instance = elaboration.instance(inner);
    if (instance.module_ != outer.module_ || elaboration.templateOf(inner).form
            != Template.Form.functionTemplate)
        return Meaning.unset;
    const declaration = outer.localFunctionTemplate(instance.template_);
    if (declaration.isNull)
        return Meaning.unset;
    foreach (name; elaboration.namesWith(outer, identifier)) {
        if (!name.isLaterIn(declaration.get))
            continue;
        const known = elaboration.meaningIn(outer, name.slot);
        if (known != Meaning.unset)
            return known;
    }
    return Meaning.unset;
}


// Stops when a template that `symbol` means is in a function, and uses a name
// that the function declares after the template. It is seldom needed, so its
// code stays out of its caller.
pragma(inline, false)
package void checkNoLaterName(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning symbol,
) {
    const set = elaboration.symbolOf(symbol);
    if (!isInFunction(elaboration, set.instance))
        return;
    const scope_ = elaboration.scopeOf(set.module_);
    foreach (each; elaboration.overloadsOf(set)) {
        const template_ = scope_.template_(each);
        if (template_.form != Template.Form.functionTemplate)
            continue;
        // `auto`: it reads the bodies.
        auto uses = OuterUses!Lookup(
            &elaboration,
            scope_,
            set.instance,
            template_.level,
            scope_.positionOf(template_.nameNode),
            each,
        );
        uses.checkTemplate(each);
    }
}


private bool isInFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    InstanceIndex around,
) {
    for (; !around.isNone; around = elaboration.instance(around).outer)
        if (elaboration.templateOf(around).isFunction)
            return true;
    return false;
}


// The uses of a name from outside a template, in the text of the template.
private struct OuterUses(Lookup) {
    private Elaboration!Lookup* _elaboration;
    private Scope _scope;
    // What the template is in.
    private InstanceIndex _around;
    private uint _level;
    // The byte of the declaration of the template.
    private uint _position;
    private TemplateIndex _local;

    // Looks at `index`: the template, or a template or a function in it.
    private void checkTemplate(in TemplateIndex index) {
        const template_ = _scope.template_(index);
        const isFunction = template_.form == Template.Form.functionTemplate
            || template_.form == Template.Form.function_;
        if (isFunction) {
            // Not `auto`, which is `const` here: it goes to the next one.
            NodeIndex node = template_.parameters;
            const end = _scope.after(template_.constraint);
            for (; node != end; node = _scope.after(node))
                check(node, template_.level);
        }
        checkBody(index);
    }

    private void checkBody(in TemplateIndex index) {
        if (_scope.template_(index).block.isNone)
            return;
        _elaboration.demandBody(_scope.module_, index);
        check(_scope.bodyOf(index), _scope.template_(index).level);
    }

    // Looks at the node at `index`, which is in the template with the level
    // `level`.
    private void check(in NodeIndex index, in uint level) {
        const node = _scope.node(index);
        if (node.kind == Node.Kind.templateRecord)
            return checkTemplate(node.template_);
        if (node.isIdentifier) {
            const isOutside = node.kind != Node.Kind.slot
                || level - node.slotUse.depth < _level;
            if (isOutside && !isResolvedLater(index) && isDeclaredLater(index))
                _scope.notImplemented(
                    index,
                    "a template in a function that can use a name declared"
                        ~ " after it",
                );
            return;
        }
        if (node.kind == Node.Kind.functionLiteral)
            checkBody(node.template_);
        const inner = levelIn(index, level);
        foreach (child; _scope.children(index))
            check(child, inner);
    }

    // The level of what is in the node at `index`, which is in the template
    // with the level `level`.
    private uint levelIn(in NodeIndex index, in uint level) {
        import snakebite.frontends.syntax.representation: AggregateParts;

        const node = _scope.node(index);
        // Not `auto`, which is `const` here: another node has the template.
        NodeIndex record = index;
        if (node.kind == Node.Kind.aggregate)
            record = _scope.parts!AggregateParts(index).record;
        else if (node.kind != Node.Kind.functionLiteral)
            return level;
        return _scope.isAbsent(record)
            ? level
            : _scope.template_(_scope.node(record).template_).level;
    }

    // Whether the parser left this use open for the rules of a local
    // function template body.
    private bool isResolvedLater(in NodeIndex index) {
        return _scope.node(index).kind == Node.Kind.lateName
            && _scope.hasLaterLocalName(_local, _scope.identifierAt(index));
    }

    // Whether a function around the template declares the name that the node at
    // `index` uses after the template. A mixin can declare each name.
    private bool isDeclaredLater(in NodeIndex index) {
        import std.algorithm.searching: any;

        const identifier = _scope.identifierAt(index);
        const local = _scope.localFunctionTemplate(_local);
        // Not `auto`, which is `const` here: it goes out.
        InstanceIndex around = _around;
        for (; !around.isNone; around = _elaboration.instance(around).outer) {
            if (!_elaboration.templateOf(around).isFunction)
                continue;
            const own = _elaboration.scopeOf(around);
            const template_ = _elaboration.instance(around).template_;
            const position = own.placeIn(template_, _position);
            const hasLocal = !local.isNull && around == _around;
            const isLater = own.namesOf(template_).any!((name) {
                if ((!name.isMixin && name.identifier != identifier)
                        || !name.isDeclaredAfter(position))
                    return false;
                // The template itself and declarations in disjoint blocks
                // cannot change this lookup.
                return !hasLocal || (name.slot != local.get.slot
                    && name.start < local.get.end && name.end >= local.get.end);
            });
            const end = hasLocal ? local.get.end : noEnd;
            if (isLater || hasLaterImport(own, template_, position, end))
                return true;
        }
        return false;
    }
}


// The open imports of a function can add any public name of their modules.
private bool hasLaterImport(
    in Scope scope_,
    in TemplateIndex template_,
    in uint position,
    in uint blockEnd,
) {
    import std.algorithm.searching: any;

    const body_ = scope_.bodyOf(template_);
    if (scope_.functionImports.length == 0 || body_.isNone)
        return false;
    const last = scope_.positionOf(NodeIndex(scope_.after(body_).value - 1));
    const lastInBlock = blockEnd == noEnd ? last : blockEnd - 1;
    return scope_.functionImports.any!((index) {
        const import_ = scope_.import_(index);
        return import_.start > position && import_.start <= last
            && import_.isVisibleAt(lastInBlock);
    });
}
