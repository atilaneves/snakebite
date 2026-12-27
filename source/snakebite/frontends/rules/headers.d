module snakebite.frontends.rules.headers;


// What D reads of the members of a struct in the order of the text: the types
// of the fields, the headers of the functions and the conditions. The rules
// read them at other times.
private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    AggregateParts, FieldParts, Node, StaticIfParts, Template, TemplateParts;
import std.array: Appender;


// Whether D can need the member `wanted` of the struct of `scope_`, or of a
// struct in it, when it reads what is before the byte `end`. It is also true
// when the text does not say.
package bool canNeedBefore(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber wanted,
    in uint end,
) {
    const type = elaboration.instance(scope_.instance).result.type;
    const declaration = elaboration.declaredType(type).node;
    const name = scope_.parts!AggregateParts(declaration).name;
    const template_ = elaboration.instance(scope_.instance).template_;
    // `auto`: it notes the names.
    auto search = Search(
        scope_,
        scope_.bodyOf(template_),
        scope_.isAbsent(name)
            ? IdentifierNumber.init
            : scope_.identifierAt(name),
        wanted,
        end,
    );
    return search.isInHeaders(search._members);
}


// The name of the member of the struct of `scope_` whose declaration has the
// byte `position`, or none.
package IdentifierNumber memberWith(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in Scope scope_,
    in uint position,
) {
    const body_ =
        scope_.bodyOf(elaboration.instance(scope_.instance).template_);
    // Not `auto`, which is `const` here: the last declaration before the byte.
    NodeIndex last;
    foreach (value; 0 .. cast(uint) scope_.tree(body_).length) {
        const node = NodeIndex(body_.value + value);
        const isLater = scope_.node(node).declaresMember
            && scope_.positionOf(node) <= position
            && (last.isNone
                || scope_.positionOf(last) <= scope_.positionOf(node));
        if (isLater)
            last = node;
    }
    if (last.isNone)
        return IdentifierNumber.init;
    foreach (child; scope_.children(last))
        if (scope_.node(child).kind == Node.Kind.plainName)
            return scope_.identifierOf(scope_.node(child).name);
    return IdentifierNumber.init;
}


private struct Search {
    private const Scope _scope;
    // The declarations of the struct.
    private const NodeIndex _members;
    private const IdentifierNumber _struct;
    private const IdentifierNumber _wanted;
    private const uint _end;
    // The names whose declarations it went to.
    private Appender!(IdentifierNumber[]) _known;

    // Whether something that D reads in the order of the text in the node
    // `body_` can need the member.
    private bool isInHeaders(in NodeIndex body_) @safe {
        foreach (member; _scope.children(body_)) {
            if (_scope.positionOf(member) >= _end)
                return false;
            const kind = _scope.node(member).kind;
            const isNeeded =
                (kind == Node.Kind.field
                    && isIn(_scope.parts!FieldParts(member).type))
                || (kind == Node.Kind.template_ && isInHeader(member))
                || (kind == Node.Kind.aggregate && isInHeaders(
                    _scope.parts!AggregateParts(member).members,
                ))
                || (kind == Node.Kind.staticIf && isInStaticIf(member));
            if (isNeeded)
                return true;
        }
        return false;
    }

    private bool isInStaticIf(in NodeIndex node) @safe {
        const parts = _scope.parts!StaticIfParts(node);
        return isIn(parts.condition)
            || isInHeaders(parts.body_)
            || (!_scope.isAbsent(parts.else_) && isInHeaders(parts.else_));
    }

    // D reads the header of a template only for an instance of it.
    private bool isInHeader(in NodeIndex node) @safe {
        const template_ = templateAt(node);
        return _scope.template_(template_).form == Template.Form.function_
            && isInHeader(template_);
    }

    private bool isInHeader(in TemplateIndex index) @safe {
        import std.algorithm.searching: any;

        const template_ = _scope.template_(index);
        return (!template_.type.isNone && isIn(template_.type))
            || _scope.calledWith(index).any!(node => isIn(node));
    }

    private TemplateIndex templateAt(in NodeIndex node) const @safe {
        return _scope
            .node(_scope.parts!TemplateParts(node).record)
            .template_;
    }

    // Whether the expression, the type or the declaration at `node` can need
    // the member.
    private bool isIn(in NodeIndex node) @safe {
        foreach (item; _scope.tree(node)) {
            const isNeeded = isName(item)
                ? isOf(_scope.identifierOf(item.name))
                // What a mixin or a function literal says is not here.
                : item.kind == Node.Kind.mixedPart
                    || item.kind == Node.Kind.functionLiteral;
            if (isNeeded)
                return true;
        }
        return givesStruct(node);
    }

    // Whether the member, or something that can need it, has the name
    // `identifier`.
    private bool isOf(in IdentifierNumber identifier) @safe {
        import std.algorithm.searching: canFind;

        if (identifier == _wanted)
            return true;
        if (_known[].canFind(identifier))
            return false;
        _known ~= identifier;
        foreach (value; 0 .. cast(uint) _scope.tree(_members).length) {
            const node = NodeIndex(_members.value + value);
            if (declares(node, identifier) && isInDeclaration(node))
                return true;
        }
        return false;
    }

    private bool declares(in NodeIndex node, in IdentifierNumber identifier)
        const @safe
    {
        import std.algorithm.searching: any;

        return _scope.node(node).declaresMember
            && _scope.children(node).any!((child) {
                const item = _scope.node(child);
                return item.kind == Node.Kind.plainName
                    && _scope.identifierOf(item.name) == identifier;
            });
    }

    // Whether an instance, a call or a use of the declaration at `node` can
    // need the member.
    private bool isInDeclaration(in NodeIndex node) @safe {
        import std.algorithm.searching: any;

        if (_scope.node(node).kind != Node.Kind.template_)
            return isIn(node);
        const index = templateAt(node);
        const template_ = _scope.template_(index);
        const hasConstraint = !template_.constraint.isNone
            && !_scope.isAbsent(template_.constraint);
        const isBefore = isInHeader(index)
            || (hasConstraint && isIn(template_.constraint))
            || _scope.parametersOf(index).any!(node => isIn(node));
        if (isBefore)
            return true;
        const hasValue = template_.form == Template.Form.constant
            || template_.form == Template.Form.alias_;
        const value = hasValue ? template_.value : _scope.bodyOf(index);
        // Nothing read the body when it is none.
        return value.isNone || isIn(value);
    }

    // Whether the type or the expression at `node` gives the struct itself to
    // an instance or to a call, which can use each member of it.
    private bool givesStruct(in NodeIndex node) const @safe {
        import snakebite.frontends.syntax.templates: thisIdentifier;
        import std.algorithm.searching: any;

        foreach (value; 0 .. cast(uint) _scope.tree(node).length) {
            const part = NodeIndex(node.value + value);
            const kind = _scope.node(part).kind;
            if (kind != Node.Kind.instance && kind != Node.Kind.call)
                continue;
            const isGiven = _scope.tree(part).any!((item) {
                if (!isName(item))
                    return false;
                const identifier = _scope.identifierOf(item.name);
                return identifier == _struct || identifier == thisIdentifier;
            });
            if (isGiven)
                return true;
        }
        return false;
    }
}


private bool isName(in Node node) @safe @nogc nothrow pure {
    return node.isIdentifier || node.kind == Node.Kind.plainName;
}
