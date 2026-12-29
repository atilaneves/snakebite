module snakebite.frontends.rules.aliases;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.analysisorder: DeclarationSite;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.rules.typetable:
    hasMembers, isAggregate, Type, TypeTable;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: Node;
import std.typecons: Nullable;


// What the node at `written`, which an `alias` gives a name to, means. It can
// be a value only when it is a name of one: `alias a = b.sizeof;` is an error.
package Meaning aliasedMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex written,
    DeclarationSite* target = null,
    in bool isSelection = false,
) {
    import snakebite.frontends.rules.analysisorder: hasUntracedImports;
    import snakebite.frontends.rules.compiletime: isName, meaningOf;
    import snakebite.frontends.rules.mixins: unmixed;
    import snakebite.frontends.rules.modulenames: propertyOfModule;
    import snakebite.frontends.rules.traits: isRefusedName;

    if (isSelection && !hasOrderedOperands(scope_, written)
            && hasUntracedImports(elaboration, scope_.module_))
        return Meaning.unset;
    const node = unmixed(elaboration, scope_, written);
    if (node.isNone)
        return Meaning.invalid;
    const kind = scope_.node(node).kind;
    if (kind == Node.Kind.dot)
        return aliasedMember(elaboration, scope_, node, target, isSelection);
    if (kind == Node.Kind.qualified) {
        // dmd drops the qualifier of a name that is no type.
        const named = scope_.firstChild(node);
        const inner = isName(scope_.node(named).kind)
            ? aliasedMeaning(elaboration, scope_, named, target, isSelection)
            : Meaning.unset;
        if (inner == Meaning.pendingSelection)
            return inner;
        if (inner.isValid && !inner.isType && !inner.isSequence)
            return inner;
    }
    const meaning = meaningOf(elaboration, scope_, node, target, isSelection);
    if (meaning.isRuntime)
        scope_.notImplemented(node, "an alias of this value");
    if (isRefusedName(elaboration, scope_, meaning, node))
        return Meaning.invalid;
    if (!meaning.isValue)
        return meaning;
    if (kind == Node.Kind.traits)
        scope_.notImplemented(node, "an alias of a value that a trait gives");
    // D permits it when the item is the name of a constant. The rules do not
    // know of an item if it was a name.
    if (kind == Node.Kind.index)
        scope_.notImplemented(node, "an alias of a value in a sequence");
    const hasName = scope_.node(node).isIdentifier
        || (kind == Node.Kind.moduleScope
            && propertyOfModule(elaboration, scope_, node) == Meaning.unset)
        || kind == Node.Kind.instance
        || kind == Node.Kind.functionLiteral;
    return hasName ? meaning : Meaning.invalid;
}


// The eager read can defer a name before a type uses an unproved lookup.
// Other expressions keep their ordinary first use if earlier effects are
// unknown.
private bool hasOrderedOperands(in Scope scope_, in NodeIndex node)
    @safe nothrow pure
{
    const kind = scope_.node(node).kind;
    if (kind == Node.Kind.dot || kind == Node.Kind.qualified
            || kind == Node.Kind.pointer || kind == Node.Kind.typeof_)
        return hasOrderedOperands(scope_, scope_.firstChild(node));
    return kind == Node.Kind.name || kind == Node.Kind.basicType;
}


// As `aliasedMeaning`, for `a.b` at `node`. D reads the names of such a path as
// those of declarations, where a variable stands for its type: `alias a = s.b`
// is `alias a = S.b`. From a constant or a property on, the path is an
// expression (`resolveHelper` in `typesem.d` of dmd). An alias can name only
// these members of an expression: a constant, a type and a template.
private Meaning aliasedMember(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    DeclarationSite* target,
    in bool isSelection,
) {
    import snakebite.frontends.rules.compiletime: isPlainFunction;

    const baseNode = scope_.firstChild(node);
    const base = partOfPath(elaboration, scope_, baseNode, isSelection);
    const member =
        memberOfPath(elaboration, scope_, node, base, target, isSelection);
    if (member == Meaning.unset || member.isRuntime)
        return Meaning.invalid;
    const isFunction = member.isFunction
        || (member.isSymbol && isPlainFunction(elaboration, member));
    if (!isFunction)
        return member;
    const isCalled = base.isField
        ? hasExpression(elaboration, scope_, baseNode)
        : isExpression(elaboration, base);
    return isCalled ? Meaning.invalid : member;
}


// Whether D has a part of the path at `node`, whose last part is a field, as an
// expression. A field that cannot change is one too.
private bool hasExpression(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const part = partOfPath(elaboration, scope_, node, /*isSelection*/ false);
    const isFixedField = part.isField
        && isFixed(elaboration.field(part.field).type);
    if (isFixedField || isExpression(elaboration, part))
        return true;
    return scope_.node(node).kind == Node.Kind.dot
        && hasExpression(elaboration, scope_, scope_.firstChild(node));
}


// Whether a variable of `type` cannot change.
private bool isFixed(in Type type) @safe @nogc nothrow pure {
    import snakebite.frontends.syntax.representation: Qualifiers;

    enum fixed = Qualifiers.const_ | Qualifiers.immutable_;

    return (type.qualifiers & fixed) != 0;
}


// What the part of a path at `node`, which is not its last one, means. An
// expression that an alias cannot name has the kind `runtime`, also when its
// value is known.
private Meaning partOfPath(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in bool isSelection,
) {
    import snakebite.frontends.rules.compiletime: meaningOf;

    if (scope_.node(node).kind != Node.Kind.dot) {
        const first = isSelection && scope_.node(node).kind == Node.Kind.name
            ? aliasedMeaning(elaboration, scope_, node, null, isSelection)
            : meaningOf(elaboration, scope_, node);
        // dmd takes some of these, such as `a[0].b`.
        if (first.isRuntime)
            scope_.notImplemented(node, "an alias of a member of this value");
        return first;
    }
    const first = scope_.firstChild(node);
    const base = partOfPath(elaboration, scope_, first, isSelection);
    const member =
        memberOfPath(elaboration, scope_, node, base, null, isSelection);
    if (member == Meaning.unset)
        scope_.notImplemented(node, "this property in an alias");
    return member;
}


// Whether D has a member of the part of a path that means `part` as one of an
// expression. `p.b` for a pointer `p` is `(*p).b`.
private bool isExpression(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning part,
) {
    if (part.isValue || part.isRuntime)
        return true;
    if (!part.isLocal && !part.isVariable)
        return false;
    const type = typeOfPart(elaboration, part).get;
    return isFixed(type)
        || elaboration.kindOf(type) == TypeTable.Kind.pointer;
}


// What `a.b` at `node` means in a path, where `base` is what `a` means there.
// The result is `Meaning.unset` when `b` is no declared member and no property
// that the rest of the path can need.
private Meaning memberOfPath(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning base,
    DeclarationSite* target = null,
    in bool isSelection = false,
) {
    import snakebite.frontends.rules.names: memberOfModule, QualifiedRead;
    import snakebite.frontends.rules.properties: isOfEachType, memberNamed;
    import snakebite.frontends.syntax.representation: DotParts;

    alias WellKnown = Identifiers.WellKnown;

    if (!base.isValid)
        return base;
    const name = scope_.identifierAt(scope_.parts!DotParts(node).name);
    if (base.isModule) {
        const read =
            isSelection ? QualifiedRead.selection : QualifiedRead.alias_;
        return memberOfModule(
            elaboration, scope_, node, base, name, target, read,
        );
    }
    const own = typeOfPart(elaboration, base);
    if (own.isNull) {
        const member = memberNamed(elaboration, scope_, node, base, name);
        // An instance, a module and a package have only declarations. The
        // symbol of a function or a template is a text.
        const isMade = base.isSequence || name == WellKnown.mangleof_;
        return member.isValue && isMade
            ? asExpression(elaboration.valueOf(member).type)
            : member;
    }
    const isThrough = !base.isType && !isOfEachType(name)
        && elaboration.kindOf(own.get) == TypeTable.Kind.pointer;
    // A pointer that is a field has no value without a value of the struct.
    if (isThrough && base.isField)
        return Meaning.invalid;
    const type = isThrough ? elaboration.nextOf(own.get) : own.get;
    const declared = declaredMember(elaboration, scope_, node, type);
    if (declared != Meaning.unset) {
        if (!isExpression(elaboration, base))
            return declared;
        if (declared.isField)
            return asExpression(elaboration.field(declared.field).type);
        if (declared.isSequence)
            scope_.notImplemented(node, "a sequence that is a member of this");
        return declared;
    }
    if (name == WellKnown.init_)
        return asExpression(type);
    if (name == WellKnown.tupleof_ && elaboration.kindOf(type).hasMembers) {
        if (!base.isType)
            scope_.notImplemented(node, "`.tupleof` of a value in an alias");
        return memberNamed(elaboration, scope_, node, base, name);
    }
    return Meaning.unset;
}


// An expression of a path with the type `type`.
private Meaning asExpression(in Type type) @safe @nogc nothrow pure {
    return Meaning.ofRuntime(type, /*hasAddress*/ false);
}


// The type whose members the part of a path that means `part` has, or null for
// what has no type.
private Nullable!Type typeOfPart(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning part,
) {
    final switch (part.kind) with (Meaning.Kind) {
        case type:
            return typeof(return)(part.type);
        case value:
            return typeof(return)(elaboration.valueOf(part).type);
        case local:
            return typeof(return)(elaboration.locals[part.local].type);
        case variable:
            return typeof(return)(elaboration.variableAt(part.variable).type);
        case field:
            return typeof(return)(elaboration.field(part.field).type);
        case runtime, runtimeSlice, runtimeOfEnum:
            return typeof(return)(elaboration.runtimeTypeOf(part));
        case none, symbol, sequence, function_, container, module_:
            return typeof(return).init;
    }
}


// The member of `type` that `a.b` at `node` names, or `Meaning.unset` when the
// source declares none.
private Meaning declaredMember(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    static import snakebite.frontends.rules.aggregates;
    static import snakebite.frontends.rules.enums;
    import snakebite.frontends.syntax.representation: DotParts;

    const name = scope_.identifierAt(scope_.parts!DotParts(node).name);
    const kind = elaboration.kindOf(type);
    if (kind.hasMembers)
        return snakebite.frontends.rules.aggregates
            .memberOf(elaboration, type, name, scope_, node);
    if (kind != TypeTable.Kind.enum_)
        return Meaning.unset;
    const member = snakebite.frontends.rules.enums
        .memberOf(elaboration, type, name);
    const values = elaboration.valuesOf(type);
    const isOfValues = member == Meaning.unset
        && elaboration.kindOf(values).isAggregate;
    if (isOfValues)
        scope_.notImplemented(node, "a member of the values of an `enum`");
    return member;
}
