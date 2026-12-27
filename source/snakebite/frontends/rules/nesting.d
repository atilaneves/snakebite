// How dmd counts the instances that it is reading, each of them for the one
// before it. It refuses a program with more than `maxNested` of them. It has
// three counts, and this module has the same three. dmd has the same limit for
// functions and for sizes that need each other.
module snakebite.frontends.rules.nesting;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings:
    FunctionIndex, InstanceIndex, Meaning;
import snakebite.frontends.rules.typetable: isAggregate, Type;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: Template;
import snakebite.frontends.syntax.restored: Restored, setUntilEnd;


private enum maxNested = 500;


// What dmd is reading at one moment.
package struct Nesting {
    // The instances whose declarations it is reading (`tryExpandMembers`).
    package ushort numBlocks;
    // The instances whose functions it is reading (`trySemantic3`).
    package ushort numBodies;

    package Nesting inBlock() const @safe @nogc nothrow pure {
        return Nesting(cast(ushort) (numBlocks + 1), numBodies);
    }

    private Nesting inBody() const @safe @nogc nothrow pure {
        return Nesting(numBlocks, cast(ushort) (numBodies + 1));
    }
}


// What asked for an instance.
package struct Origin {
    // What dmd was reading then.
    private Nesting _nesting;
    // How many instances are in the chain in which each one asked for the next
    // one, up to this one (`TemplateInstance.tinst`). An instance in a test or
    // in a constraint starts a new chain.
    private ushort _length;
    // Whether the code of a function or a test asked for it.
    private bool _isInCode;
    // The first instance of the chain. None when it is this one.
    private InstanceIndex _first;

    // The origin while dmd looks if a function template matches: it does that
    // before it knows what asks for the instance.
    package Origin whileMatched() const @safe @nogc nothrow pure {
        return Origin(_nesting, /*_length*/ 1);
    }

    private bool isFirst() const @safe @nogc nothrow pure {
        return _first.isNone;
    }
}


// The origin of an instance of a template that the source of `scope_` asks for.
package Origin originIn(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    const around = scope_.isDetached
        ? Origin.init
        : originAround(elaboration, scope_.instance);
    return Origin(
        elaboration.nesting,
        cast(ushort) (around._length + 1),
        scope_.isInCode || scope_.isInTest,
        around._first,
    );
}


// The origin of something in `outer`, or in no instance, that dmd does not
// count as an instance: a function that is no template, for example.
package Origin originAround(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in InstanceIndex outer,
) {
    if (outer.isNone)
        return Origin.init;
    // `auto`: it gets its first instance.
    auto result = elaboration.originOf(outer);
    if (result.isFirst && result._length != 0)
        result._first = outer;
    return result;
}


// What dmd is reading while it reads the declarations of `instance`. Ends the
// compile when there is no room for one more.
package Nesting nestingOfBlock(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in InstanceIndex instance,
) {
    const now = elaboration.nesting;
    if (!isCounted(elaboration, instance))
        return now;
    if (now.numBlocks >= maxNested && !isArgument(elaboration, instance))
        refuse(elaboration, scope_, node, instance);
    return now.inBlock;
}


// What dmd is reading when it reads the `static assert` declarations of the
// instance whose block the rules are reading: it does so after the block.
package Nesting nestingAfterBlock(in Nesting nesting)
    @safe @nogc nothrow pure
{
    return nesting.numBlocks == 0
        ? nesting
        : Nesting(cast(ushort) (nesting.numBlocks - 1), nesting.numBodies);
}


// Ends the compile when `instance`, which stands for `result`, is one too many
// in its chain or among the instances whose functions dmd is reading.
package void checkOrigin(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in InstanceIndex instance,
    in Meaning result,
) {
    const origin = elaboration.originOf(instance);
    // Neither the first instance nor this one counts for dmd.
    enum maxLength = maxNested + 2;
    if (origin._length <= maxLength && origin._nesting.numBodies < maxNested)
        return;
    if (!isCounted(elaboration, instance) || isArgument(elaboration, instance))
        return;
    const readsFunctions = origin._isInCode
        && (origin.isFirst || isFunction(elaboration, result));
    if (origin._length > maxLength
            || (readsFunctions && origin._nesting.numBodies >= maxNested))
        refuse(elaboration, scope_, node, instance);
}


// What dmd is reading when it reads the body of the function `index`, which
// something asked for.
package Nesting nestingOfBody(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
) {
    import snakebite.frontends.rules.functions:
        hasNameOfTemplate, isInferred;

    const instance = elaboration.functionAt(index).instance;
    if (elaboration.templateOf(instance).form == Template.Form.functionTemplate)
        return ofFunctionsIn(elaboration.originOf(instance));
    const outer = outerInstance(elaboration, instance);
    const isInFunction =
        !outer.isNone && elaboration.templateOf(outer).isFunction;
    // dmd reads one that it infers nothing for after all the declarations.
    if (outer.isNone && !isInferred(elaboration, index))
        return Nesting.init;
    if (outer.isNone || isInFunction)
        return elaboration.functionAt(index).nesting;
    const owner = elaboration.originOf(outer);
    const isOfFunction =
        isFunction(elaboration, elaboration.instance(outer).result)
        || hasNameOfTemplate(elaboration, instance);
    if (owner.isFirst || isOfFunction)
        return ofFunctionsIn(owner);
    if (isInferred(elaboration, index))
        return owner._nesting;
    // dmd reads it after the functions of the first instance of the chain.
    const first = elaboration.originOf(owner._first);
    return first._isInCode ? first._nesting : Nesting.init;
}


// The instance that `instance` is in, or none. The scope of the members of a
// struct and a mixin are no instance for dmd.
private InstanceIndex outerInstance(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    import snakebite.frontends.rules.mixins: outsideMixins;

    // `auto`: it goes to the outside.
    auto outer =
        outsideMixins(elaboration, elaboration.instance(instance).outer);
    while (!outer.isNone && elaboration.templateOf(outer).hasMembers)
        outer = outsideMixins(elaboration, elaboration.instance(outer).outer);
    return outer;
}


private Nesting ofFunctionsIn(in Origin origin) @safe @nogc nothrow pure {
    return origin._isInCode ? origin._nesting.inBody : origin._nesting;
}


// Ends the compile when there are too many bodies in each other. `node` is in
// the function that the rules are about to read.
package void checkBodies(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    if (elaboration.nesting.numBodies > maxNested)
        refuse(elaboration, scope_, node, scope_.instance);
}


// Counts `instance` until the result goes, when it is a function that is no
// template and the rules start to read it. dmd refuses more than `maxNested`
// calls that it reads for each other (`visit(CallExp)`). Not each of the
// functions here is read for a call, so more of them stop the compile.
package Restored!uint countedFunction(Lookup)(
    return ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in InstanceIndex instance,
) {
    const num = elaboration.numFunctionsRead + isPlain(elaboration, instance);
    if (num > maxNested)
        scope_.notImplemented(node, "so many functions that need each other");
    return elaboration.numFunctionsRead.setUntilEnd(num);
}


// Counts `mixin_`, which a mixin made, until the result goes: the rules start
// to read its declarations. dmd refuses more than `maxNested` mixins of
// templates that it reads for each other (`visit(TemplateMixin)`), and it
// counts no mixin of a text.
package Restored!uint countedMixin(Lookup)(
    return ref Elaboration!Lookup elaboration,
    in InstanceIndex mixin_,
) {
    const num = elaboration.numMixinsRead
        + (elaboration.templateOf(mixin_).form == Template.Form.mixinTemplate);
    const place = elaboration.mixinOf(mixin_);
    checkMixins(elaboration.scopeOf(place.module_), place.node, num);
    return elaboration.numMixinsRead.setUntilEnd(num);
}


// Stops at `node`, a mixin, when it is one too many of the `num` mixins that
// need each other.
package void checkMixins(in Scope scope_, in NodeIndex node, in uint num)
    @safe
{
    if (num > maxNested)
        scope_.notImplemented(node, "so many mixins in each other");
}


// Something asks at `node` for the size, the alignment or the initial value of
// `type`. dmd then reads the values that the fields of an aggregate start with,
// and these can ask for the size of another one. It refuses more than
// `maxNested` of these questions in each other (`noMember`), but it does not
// ask again for a size that it knows. That depends on the order in which it
// reads the program, so the compile stops when there can be so many.
package void countSize(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
) {
    import std.algorithm.comparison: max;

    if (!elaboration.kindOf(type).isAggregate)
        return countSizesIn(elaboration, type);
    const outer = elaboration.numSizes;
    countSizesIn(elaboration, type);
    const num = elaboration.aggregateOf(type).numSizes + 1;
    if (num > maxNested)
        scope_.notImplemented(node, tooManySizes);
    elaboration.numSizes = max(outer, num);
}


private enum tooManySizes = "so many sizes that need each other";


// Something needs the layout of `type`. When it is an aggregate or a static
// array of one, dmd then reads the values that its fields start with.
package void countSizesIn(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.aggregates:
        Aggregate, hasValidInitials, readFields;
    import snakebite.frontends.rules.layouts: innermost;
    import std.algorithm.comparison: max;

    const inner = innermost(elaboration.types, type);
    const isKnown = elaboration.kindOf(inner).isAggregate
        && readFields(elaboration, inner) == Aggregate.State.known;
    if (!isKnown)
        return;
    // Only the count matters here: the check of the declaration of `inner`
    // refuses a value that is not valid.
    hasValidInitials(elaboration, inner);
    elaboration.numSizes = max(
        elaboration.numSizes,
        elaboration.aggregateOf(inner).numSizes,
    );
}


// Whether `instance` can be an instance of a template for dmd. A function that
// is no template and a mixin are none.
private bool isCounted(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    return !isPlain(elaboration, instance)
        && elaboration.templateOf(instance).form != Template.Form.mixinTemplate;
}


// Whether `instance` is a function that is no template.
private bool isPlain(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    return elaboration.templateOf(instance).form == Template.Form.function_;
}


// Whether `instance` stands for its argument alone. dmd makes no instance then.
private bool isArgument(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    import snakebite.frontends.syntax.argumentalias: isAliasOfParameter;

    const item = elaboration.instance(instance);
    const scope_ = elaboration.scopeOf(instance);
    const form = elaboration.templateOf(instance).form;
    if (form == Template.Form.block)
        elaboration.demandBody(item.module_, item.template_);
    const template_ = scope_.template_(item.template_);
    return !template_.argumentAlias.isNone
        || (form == Template.Form.alias_
            && isAliasOfParameter(scope_.syntax, template_, template_.value));
}


private bool isFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    if (meaning.isFunction)
        return true;
    if (!meaning.isSymbol)
        return false;
    const symbol = elaboration.symbolOf(meaning);
    return elaboration.scopeOf(symbol.module_)
        .template_(symbol.template_).form == Template.Form.function_;
}


private noreturn refuse(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in InstanceIndex instance,
) {
    import std.conv: text;

    // dmd can read these values later, when it knows some of the instances.
    if (elaboration.isReadingInitials)
        scope_.notImplemented(node, tooManySizes);
    const name = elaboration.templateOf(instance).name;
    const identifier = elaboration.scopeOf(instance).identifierOf(name);
    scope_.refuse(
        node,
        text(
            "template instance of `",
            elaboration.spellingOf(identifier),
            "` recursive expansion exceeded allowed nesting limit",
        ),
    );
}
