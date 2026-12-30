module snakebite.frontends.rules.mixins;


// The mixins of a text. The text of one is read a single time: each instance
// that has the same text at the same place has the same nodes.
private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: InstanceIndex, Meaning;
import snakebite.frontends.syntax.mixins: MixedText;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, MemberSlot, ModuleIndex, NodeIndex, Number,
    TemplateIndex, TextIndex;
import snakebite.frontends.syntax.representation:
    BasicType, Declaration, Extent, noEnd, Node, Representation, TemplateName;
import std.typecons: Nullable;


// The texts of the mixins of a compile that were read.
package struct MixedTexts {
    @safe nothrow pure:

    import snakebite.frontends.rules.hashindex: HashIndex, hashOf;
    import snakebite.frontends.syntax.column: Column;

    // Where a text is.
    package static struct Place {
        package ModuleIndex module_;
        // The mixin.
        package NodeIndex node;
        // None when the text is a literal, which is the same each time.
        package TextIndex text;
    }

    private static struct Item {
        private Place _place;
        private MixedText _text;
    }

    private alias Index = Number!"mixed text";

    private Column!(Item, Index) _items;
    private HashIndex!Index _index;

    @disable this(this);
    @disable this();

    // `numExpected` is an estimate of the number of texts.
    package this(in size_t numExpected) {
        _index = HashIndex!Index(numExpected);
    }

    // The text at `place`, or null when nothing read it.
    package const(MixedText)* find(in Place place) const @nogc return {
        const index = _index.find(
            hashOf(place),
            (in Index index) => _items[index]._place == place,
        );
        return index.isNone ? null : &_items[index]._text;
    }

    // Adds the text at `place`, which `find` does not find.
    package void add(in Place place, in MixedText text) {
        _index.add(hashOf(place), _items.put(Item(place, text)));
    }
}


// The expression or the type that the text of the mixin at `node` has, or
// `node` when it is no mixin. None when the mixin is not valid.
package NodeIndex unmixed(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    // Most nodes are no mixins, and the rules ask this for each expression.
    pragma(inline, true);

    return scope_.node(node).kind == Node.Kind.mixedPart
        ? partOfMixin(elaboration, scope_, node)
        : node;
}


// As above, for the expression that `reading` reads. When the mixin is not
// valid, the code is not valid either, and the result is `node`.
package NodeIndex unmixed(Reading)(ref Reading reading, in NodeIndex node) {
    pragma(inline, true);

    return reading.node(node).kind == Node.Kind.mixedPart
        ? partOfMixin(reading, node)
        : node;
}


// Stops when the type at `node`, one of a parameter, has a mixin. dmd reads the
// text before the parameters of the template have their meanings.
package void checkNoMixin(in Scope scope_, in NodeIndex node) @safe {
    foreach (item; scope_.tree(node))
        if (item.kind == Node.Kind.mixedPart)
            scope_.notImplemented(node, "a `mixin` in the type of a parameter");
}


// What the rule `read` gives for the expression or the type that the text of
// the mixin at `node` has, or `invalid` when the mixin is not valid.
package Result ofPart(alias read, Lookup, Result, Arguments...)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Result invalid,
    in Arguments arguments,
) {
    // The rule, which calls this for few nodes, stays small.
    pragma(inline, false);

    const part = partOfMixin(elaboration, scope_, node);
    return part.isNone
        ? invalid
        : read(elaboration, scope_, part, arguments);
}


// As above, for the expression that `reading` reads.
package Result readPart(alias read, Reading, Result, Arguments...)(
    ref Reading reading,
    in NodeIndex node,
    in Result invalid,
    auto ref Arguments arguments,
) {
    pragma(inline, false);

    const part = partOfMixin(reading, node);
    return reading.isInvalid ? invalid : read(reading, part, arguments);
}


private NodeIndex partOfMixin(Reading)(ref Reading reading, in NodeIndex node) {
    // The rules that call it for each node stay small without its code.
    pragma(inline, false);

    if (reading.isInvalid)
        return node;
    const result = partOfMixin(*reading.elaboration, reading.source, node);
    if (!result.isNone)
        return result;
    reading.invalid;
    return node;
}


private NodeIndex partOfMixin(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    NodeIndex node,
) {
    // The rules that call it for each node stay small without its code.
    pragma(inline, false);

    import snakebite.frontends.rules.nesting: checkMixins;

    // A text can be a mixin of itself, without an end.
    uint numDone;
    while (!node.isNone && scope_.node(node).kind == Node.Kind.mixedPart) {
        checkMixins(scope_, node, ++numDone);
        node = mixedAt(elaboration, scope_, node).node;
    }
    return node;
}


// The innermost instance that is no mixin, from `instance` on to the outside,
// or none: the code of a mixin in a function is code of the function.
package InstanceIndex outsideMixins(Lookup)(
    ref Elaboration!Lookup elaboration,
    InstanceIndex instance,
) {
    while (!instance.isNone && !elaboration.instance(instance).mixin_.isNone)
        instance = elaboration.instance(instance).outer;
    return instance;
}


// A new instance with the statements or the declarations of the mixin at
// `node`, or none when the mixin is not valid. The slot of the mixin gets it.
package InstanceIndex mixedInstance(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const slot = scope_.node(node).memberSlot;
    const known = elaboration.meaningIn(scope_, slot);
    const previous =
        known.isContainer ? known.instance : InstanceIndex.init;
    elaboration.bind(scope_, slot, Meaning.inProgress);
    const instance = newInstance(elaboration, scope_, node, previous);
    elaboration.bind(
        scope_,
        slot,
        instance.isNone ? Meaning.invalid : Meaning(instance),
    );
    return instance;
}


// As `mixedInstance`, for a mixin in any scope, but no slot gets it.
private InstanceIndex newInstance(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in InstanceIndex previous,
) {
    import snakebite.frontends.rules.instances: Instance;

    elaboration.checkStack(scope_, node);
    if (scope_.node(node).kind == Node.Kind.templateMixin)
        return templateInstance(elaboration, scope_, node, previous);
    const text = mixedAt(elaboration, scope_, node);
    if (text.node.isNone)
        return InstanceIndex.init;
    const instance = addedInstance(
        elaboration,
        scope_,
        node,
        previous,
        Instance(module_: scope_.module_, template_: text.template_),
    );
    readForElement(elaboration, scope_, node, instance);
    return instance;
}


// Adds the names that `instance`, what a mixin made, declares to those of each
// scope that has them: the one around the mixin and, when this is a mixin too,
// the one around that.
private void addNames(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    import snakebite.frontends.rules.namelists: MixedNames;

    const inner = elaboration.scopeOf(instance);
    const template_ = elaboration.instance(instance).template_;
    foreach (scope_; ScopesOfMixin!Lookup(&elaboration, instance)) {
        const place = MixedNames.Place(scope_.around, scope_.member);
        foreach (name; inner.namesOf(template_)) {
            if (!name.isGivenByMixin)
                continue;
            checkUse(
                elaboration,
                scope_.module_,
                scope_.outer,
                name.identifier,
                elaboration.mixinOf(scope_.around).node,
            );
            elaboration.addMixedName(
                scope_.module_,
                scope_.outer,
                name.identifier,
                place,
            );
        }
    }
}


// The scopes that get the names of a mixin, as a range: the one around the
// mixin and, when this is a mixin too, the one around that.
private struct ScopesOfMixin(Lookup) {
    private Elaboration!Lookup* _elaboration;
    // The mixin that is directly in the scope, or none after the last one.
    package InstanceIndex around;
    // See `MixedNames.Place`.
    package InstanceIndex member;

    private this(
        Elaboration!Lookup* elaboration,
        in InstanceIndex instance,
    ) {
        _elaboration = elaboration;
        member = instance;
        enter(instance);
    }

    // The scope is that of `outer`, or of the module when `outer` is none.
    package InstanceIndex outer() const {
        return _elaboration.instance(around).outer;
    }

    package ModuleIndex module_() const {
        return _elaboration.mixinOf(around).module_;
    }

    public ref const(ScopesOfMixin) front() const return {
        return this;
    }

    public bool empty() const {
        return around.isNone;
    }

    public void popFront() {
        // The mixin can be in a block of a function, inside the text of
        // another mixin.
        const isInBlock = !outer.isNone
            && !slotOf(*_elaboration, _elaboration.scopeOf(outer), around)
                .isVisibleAfter;
        enter(isInBlock ? InstanceIndex.init : outer);
    }

    private void enter(in InstanceIndex instance) {
        const isMixin = !instance.isNone
            && !_elaboration.instance(instance).mixin_.isNone;
        around = isMixin ? instance : InstanceIndex.init;
        if (isMixin && !_elaboration.templateOf(instance).isMixedText)
            member = instance;
    }
}


// Stops when something before the declaration at `node`, which an instance can
// be without, used its name where the declaration gives it another meaning now.
package void checkUses(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const identifier = scope_
        .nameAt(
            elaboration.instance(scope_.instance).template_,
            scope_.node(node).memberSlot,
        )
        .identifier;
    checkUse(elaboration, scope_.module_, scope_.instance, identifier, node);
    foreach (outer; ScopesOfMixin!Lookup(&elaboration, scope_.instance))
        checkUse(
            elaboration,
            outer.module_,
            outer.outer,
            identifier,
            elaboration.mixinOf(outer.around).node,
        );
}


// Stops when something used `identifier` in the scope of `outer`, or of the
// module when `outer` is none, before the declaration at `node` of the module
// `module_` gave the name to the scope: its meaning can be another one now.
private void checkUse(Lookup)(
    ref Elaboration!Lookup elaboration,
    in ModuleIndex module_,
    in InstanceIndex outer,
    in IdentifierNumber identifier,
    in NodeIndex node,
) {
    const scope_ = elaboration.scopeOf(module_);
    bool isUsedInModule() {
        const name = elaboration.nameIn(module_, identifier);
        return elaboration.meaningOfName(module_, name) != Meaning.unset
            && elaboration.firstDeclaration(scope_, name).isNone;
    }

    if (outer.isNone ? isUsedInModule : elaboration.isNoted(outer, identifier))
        scope_.notImplemented(
            node,
            "a declaration of a name that something before it uses",
        );
}


// What the mixin that made `instance`, which can be none, made for the first
// element of its loop.
private InstanceIndex firstOf(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    if (instance.isNone)
        return instance;
    const first = elaboration.mixinOf(instance).first;
    return first.isNone ? instance : first;
}


// As `newInstance`, for the mixin of a template at `node`.
private InstanceIndex templateInstance(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in InstanceIndex previous,
) {
    import snakebite.frontends.rules.instances: Instance;
    import snakebite.frontends.rules.requests: mixinDefinition;

    const definition =
        mixinDefinition(elaboration, scope_, scope_.firstChild(node));
    if (definition.isNone)
        return InstanceIndex.init;
    if (isIn(elaboration, scope_, definition)) {
        // It is an error, but dmd does not find it when a test between the two
        // hides it: dmd then has no end.
        if (elaboration.numTests != 0)
            scope_.notImplemented(
                node,
                "a mixin of a template in itself in a compile-time test",
            );
        return InstanceIndex.init;
    }
    const defined = elaboration.instance(definition);
    const instance = addedInstance(
        elaboration,
        scope_,
        node,
        previous,
        Instance(
            module_: defined.module_,
            template_: defined.template_,
            symbol: defined.symbol,
        ),
        definition,
    );
    const template_ = elaboration.templateOf(definition);
    const from = elaboration.scopeOf(definition);
    const to = elaboration.scopeOf(instance);
    foreach (value; 0 .. template_.numParameters) {
        const slot = MemberSlot(value);
        elaboration.bind(to, slot, elaboration.meaningIn(from, slot));
    }
    return instance;
}


// Adds the instance `made`, which is directly in `scope_`, for the mixin at
// `node`, and its names. `definition` is as in `Mixin`.
private InstanceIndex addedInstance(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in InstanceIndex previous,
    imported!"snakebite.frontends.rules.instances".Instance made,
    in InstanceIndex definition = InstanceIndex.init,
) {
    import snakebite.frontends.rules.instances: Mixin;
    import snakebite.frontends.rules.nesting: originAround;

    made.outer = scope_.instance;
    made.mixin_ = elaboration.addMixin(
        Mixin(
            node: node,
            module_: scope_.module_,
            first: firstOf(elaboration, previous),
            definition: definition,
        ),
    );
    const template_ =
        elaboration.scopeOf(made.module_).template_(made.template_);
    // dmd does not count a mixin as an instance.
    const origin = originAround(elaboration, scope_.instance);
    const instance =
        elaboration.addInstance(made, template_.numSlots, origin);
    elaboration.finish(instance, Meaning(instance));
    addNames(elaboration, instance);
    return instance;
}


// Whether `scope_` is in a mixin of `definition`, which then has no end.
private bool isIn(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in Scope scope_,
    in InstanceIndex definition,
) {
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex around = scope_.instance;
    for (; !around.isNone; around = elaboration.instance(around).outer) {
        const isMixin = !elaboration.instance(around).mixin_.isNone;
        if (isMixin && elaboration.mixinOf(around).definition == definition)
            return true;
    }
    return false;
}


// Reads the functions of `instance`, which the mixin of a text at `node` made,
// when they use the variables of a `static foreach` around the mixin: these
// mean something else for the next element.
private void readForElement(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in InstanceIndex instance,
) {
    if (scope_.instance.isNone)
        return;
    const inner = elaboration.scopeOf(instance);
    const template_ = elaboration.instance(instance).template_;
    foreach (declaration; inner.children(inner.bodyOf(template_))) {
        const kind = inner.node(declaration).kind;
        const canWait = kind == Node.Kind.template_
            || kind == Node.Kind.aggregate || kind == Node.Kind.enumType;
        if (canWait
                && usesElement(elaboration, scope_, node, inner, declaration))
            scope_.notImplemented(
                node,
                "a declaration in a mixin that uses the element of a loop",
            );
    }
}


// Whether the code at `used` in `user` has the name of a variable of a `static
// foreach` around the mixin at `node`.
private bool usesElement(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Scope user,
    in NodeIndex used,
) {
    import std.algorithm.iteration: filter;
    import std.algorithm.searching: any;

    // Not `auto`, which is `const` here: they go out of each mixin.
    Scope around = scope_;
    NodeIndex mixin_ = node;
    while (true) {
        const instance = elaboration.instance(around.instance);
        const body_ = around.bodyOf(instance.template_);
        const names = around.namesOf(instance.template_);
        foreach (value; body_.value .. mixin_.value) {
            const loop = around.node(NodeIndex(value));
            const isAround = loop.kind == Node.Kind.staticForeach
                && value + around.tree(NodeIndex(value)).length > mixin_.value;
            if (!isAround)
                continue;
            const first = loop.memberSlot.value;
            // The slots of the index and of the element.
            enum numVariables = 2;
            // `auto`: a range.
            auto elements = names.filter!(name => name.slot.value >= first
                && name.slot.value < first + numVariables);
            if (elements.any!(name =>
                    hasName(elaboration, user, used, name.identifier)))
                return true;
        }
        const isInMixin = around.template_(instance.template_).isMixedText
            && !instance.outer.isNone;
        if (!isInMixin)
            return false;
        mixin_ = elaboration.mixinOf(around.instance).node;
        around = elaboration.scopeOf(instance.outer);
    }
}


// Whether the code at `node`, with the bodies of the functions and the
// templates in it, uses the name `identifier`.
private bool hasName(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in IdentifierNumber identifier,
) {
    foreach (item; scope_.tree(node)) {
        if (item.isIdentifier
                && scope_.identifierOf(item.name) == identifier)
            return true;
        const isTemplate = item.kind == Node.Kind.templateRecord
            || item.kind == Node.Kind.functionLiteral;
        if (!isTemplate || scope_.template_(item.template_).block.isNone)
            continue;
        elaboration.demandBody(scope_.module_, item.template_);
        const body_ = scope_.bodyOf(item.template_);
        if (hasName(elaboration, scope_, body_, identifier))
            return true;
    }
    return false;
}


// Reads the text of the mixin at `node`, whose declarations are of the module.
// Returns the place where they start, or null when the mixin is not valid.
package Nullable!Extent declareInModule(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import std.typecons: nullable;

    const start = scope_.end;
    return mixedAt(elaboration, scope_, node).node.isNone
        ? Nullable!Extent.init
        : nullable!Extent(start);
}


// What the text of the mixin at `node` is.
private MixedText mixedAt(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const block = blockAt(scope_, node);
    if (!block.isNone)
        return MixedText(scope_.bodyOf(block), block);
    const isLiteral = hasLiteralText(scope_, node);
    TextIndex text;
    if (!isLiteral) {
        text = textOf(elaboration, scope_, node);
        if (text.isNone)
            return MixedText.init;
    }
    const place = MixedTexts.Place(scope_.module_, node, text);
    const known = elaboration.mixedTextAt(place);
    if (known !is null)
        return *known;
    const around = scope_.instance.isNone
        ? TemplateIndex.init
        : elaboration.instance(scope_.instance).template_;
    const start = scope_.end;
    // The parser can move the storage of the texts of the literals.
    const read = elaboration.readMixed(
        scope_,
        node,
        around,
        isLiteral
            ? scope_.stringOf(scope_.node(scope_.firstChild(node)))
            : elaboration.textAt(text),
    );
    // As for the text of the module, something in a branch that nothing takes
    // can be an error.
    foreach (added; start.nodesTo(scope_.end))
        if (scope_.node(added).kind == Node.Kind.missing)
            elaboration.stopAt(scope_, added);
    elaboration.addMixedText(place, read);
    return read;
}


// The block of the mixin at `node` when it has no text: the parser makes such
// a mixin of a `static foreach` of the module. None for each other mixin.
package TemplateIndex blockAt(in Scope scope_, in NodeIndex node) @safe {
    // `auto`: a range.
    auto arguments = scope_.children(node);
    if (arguments.empty)
        return TemplateIndex.init;
    const first = scope_.node(arguments.front);
    return first.kind == Node.Kind.templateRecord
        ? first.template_
        : TemplateIndex.init;
}


// Whether the mixin at `node` has one argument, and this is a literal of
// characters of the type `char`.
private bool hasLiteralText(in Scope scope_, in NodeIndex node)
    @safe @nogc nothrow pure
{
    // `auto`: it goes to the second argument.
    auto arguments = scope_.children(node);
    if (arguments.empty)
        return false;
    const item = scope_.node(arguments.front);
    arguments.popFront;
    if (!arguments.empty || item.kind != Node.Kind.string_)
        return false;
    const postfix = scope_.postfixOf(item);
    return postfix == BasicType.void_ || postfix == BasicType.char_;
}


// The text of the mixin at `node`: that of each argument after the one before
// it. None when an argument is not valid.
private TextIndex textOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.compiletime: meaningOf, valueMeaningOf;
    import snakebite.frontends.rules.elaboration: Reads;

    const inside = scope_.reading(Reads.all);
    TextIndex result;
    void add(in TextIndex text) {
        result = result.isNone ? text : elaboration.joined(result, text);
    }
    foreach (argument; scope_.children(node)) {
        // A sequence is as many arguments as it has items. A call has a value
        // only when it runs.
        const isCall = scope_.node(argument).kind == Node.Kind.call;
        // `auto`: a function can give it a value.
        auto meaning = isCall
            ? valueMeaningOf(elaboration, inside, argument)
            : meaningOf(elaboration, inside, argument);
        const isKnown = !meaning.isValid || meaning.isValue || meaning.isType
            || meaning.isSequence;
        if (!isKnown)
            meaning = valueMeaningOf(elaboration, inside, argument);
        if (!meaning.isValid)
            return TextIndex.init;
        scope held = elaboration.startHolding;
        elaboration.holdEach(meaning);
        foreach (i; held.first .. elaboration.numHeld)
            add(textOfItem(
                elaboration,
                scope_,
                argument,
                elaboration.heldFrom(i)[0],
            ));
    }
    return result.isNone ? elaboration.ofText(null) : result;
}


// The text that dmd makes of `item`, a part of the argument at `node`.
private TextIndex textOfItem(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning item,
) {
    import snakebite.frontends.rules.meanings: textOfBits;
    import snakebite.frontends.rules.strings: isCharacter;
    import snakebite.frontends.rules.typenames: nameOf;
    import snakebite.frontends.rules.typetable: TypeTable;

    if (item.isType)
        return elaboration
            .ofText(nameOf(elaboration, scope_, node, item.type));
    if (!item.isValue)
        scope_.notImplemented(node, "this argument of a mixin");
    const value = elaboration.valueOf(item);
    if (value.type.isBasic)
        return elaboration.ofText(
            textOfBasic(scope_, node, value.type.basic, value.bits),
        );
    const kind = elaboration.kindOf(value.type);
    const isArray = kind == TypeTable.Kind.dynamicArray
        || kind == TypeTable.Kind.staticArray;
    if (!isArray || !elaboration.nextOf(value.type).isCharacter)
        scope_.notImplemented(node, "an argument of a mixin of this type");
    const text = textOfBits(value.bits);
    if (text.isNone)
        return elaboration.ofText(null);
    const element = elaboration.nextOf(value.type).basic;
    if (element == BasicType.char_)
        return text;
    const bytes = elaboration.textAt(text);
    return elaboration.ofText(
        element == BasicType.wchar_
            ? inUtf8!wchar(scope_, node, bytes)
            : inUtf8!dchar(scope_, node, bytes),
    );
}


// The characters whose bytes are `bytes`, in UTF-8.
private string inUtf8(Character)(
    in Scope scope_,
    in NodeIndex node,
    in char[] bytes,
) @safe {
    import std.conv: text;
    import std.encoding: isValid;

    // A copy, because the bytes can be at any address.
    // `auto`: it gets the bytes.
    auto characters = new Character[bytes.length / Character.sizeof];
    (cast(char[]) characters)[] = bytes[];
    if (!isValid(characters))
        scope_.notImplemented(node, "an argument that is not Unicode");
    return text(characters);
}


// How dmd writes the value with the bits `bits` of the type `type`.
private string textOfBasic(
    in Scope scope_,
    in NodeIndex node,
    in BasicType type,
    in ulong bits,
) @safe {
    import std.conv: text;

    final switch (type) with (BasicType) {
        case null_:
            return null;
        case bool_:
            return bits ? "true" : "false";
        case byte_:
            return text("cast(byte)", cast(byte) bits);
        case ubyte_:
            return text("cast(ubyte)", cast(ubyte) bits, "u");
        case short_:
            return text("cast(short)", cast(short) bits);
        case ushort_:
            return text("cast(ushort)", cast(ushort) bits, "u");
        case int_:
            return text(cast(int) bits);
        case uint_:
            return text(cast(uint) bits, "u");
        case long_:
            return text(cast(long) bits, "L");
        case ulong_:
            return text(bits, "LU");
        case char_:
            return text(cast(char) bits);
        case wchar_, dchar_:
            return text(cast(dchar) bits);
        case float_, double_, real_, ifloat_, idouble_, ireal_, cfloat_,
                cdouble_, creal_, void_, noreturn_:
            scope_.notImplemented(node, "an argument of a mixin of this type");
    }
}


// What `identifier` means as a name that the mixins of the instance of
// `scope_` declare and that the byte `position` of the text can use, or
// `Meaning.unset`. The innermost block with such a mixin has the name.
package Meaning mixedMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber identifier,
    in uint position,
) {
    const instance = elaboration.instance(scope_.instance);
    const isFunction = scope_.template_(instance.template_).isFunction;
    return foundIn!((slot, member) => isFunction
        ? slot.isVisibleAt(position)
        : position < slot.end)(elaboration, scope_, identifier);
}


// What `identifier` means as a name that the mixins of the instance of
// `scope_` declare, or `Meaning.unset`. `canUse` says if a mixin counts: it
// gets the slot of the mixin, and `MixedNames.Place.member`.
private Meaning foundIn(alias canUse, Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber identifier,
) {
    if (!elaboration.hasMixins)
        return Meaning.unset;
    // `auto`: the mixins change it.
    auto found = Found!Lookup(&elaboration, identifier);
    // `auto`: a range.
    auto places =
        elaboration.mixinsWith(scope_.module_, scope_.instance, identifier);
    foreach (place; places) {
        const slot = slotOf(elaboration, scope_, place.mixin_);
        if (canUse(slot, place.member)
                && isOf(elaboration, scope_, slot, place.mixin_))
            found.add(place.member, slot.end);
    }
    return found._meaning;
}


// Whether a mixin of the block of `scope_` that starts before the byte
// `position` declares `identifier`, or no mixin of it does.
package bool isMixedBefore(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber identifier,
    in uint position,
) {
    if (!elaboration.hasMixins)
        return true;
    // `auto`: a range.
    auto places =
        elaboration.mixinsWith(scope_.module_, scope_.instance, identifier);
    if (places.empty)
        return true;
    foreach (place; places)
        if (!slotOf(elaboration, scope_, place.mixin_)
                .isDeclaredAfter(position))
            return true;
    return false;
}


// The slot of `mixin_`, which a mixin in the instance of `scope_` made.
private TemplateName slotOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in InstanceIndex mixin_,
) {
    const node = elaboration.mixinOf(mixin_).node;
    const template_ = elaboration.instance(scope_.instance).template_;
    return scope_.nameAt(template_, scope_.node(node).memberSlot);
}


// Whether `slot`, the one of the mixin that made `mixin_`, still has it, and
// not only what the mixin made for another element of a loop.
private bool isOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in TemplateName slot,
    in InstanceIndex mixin_,
) {
    const known = elaboration.meaningIn(scope_, slot.slot);
    return known.isContainer
        && firstOf(elaboration, known.instance) == firstOf(elaboration, mixin_);
}


// The search for a name in the mixins that one scope has.
private struct Found(Lookup) {
    private Elaboration!Lookup* _elaboration;
    private IdentifierNumber _identifier;
    private Meaning _meaning = Meaning.unset;
    // The instance that has the name as a member, or none. It can have more
    // than one declaration of the name.
    private InstanceIndex _instance;
    // The end of the block of the mixin that has the name.
    private uint _end;
    // Whether the instance is of the text of a mixin: what a text declares is
    // in the scope, and hides the names of the mixin of a template there.
    private bool _isOfText;

    // Searches the members of `instance`, which a mixin in a block that ends at
    // the byte `end` gives to the scope.
    private void add(in InstanceIndex instance, in uint end) {
        if (instance == _instance)
            return;
        const meaning = memberOf(*_elaboration, instance, _identifier);
        if (meaning == Meaning.unset)
            return;
        const isOfText = _elaboration.templateOf(instance).isMixedText;
        const isFirst = _meaning == Meaning.unset || end < _end
            || (end == _end && isOfText && !_isOfText);
        const isHidden = !isFirst && (end > _end || isOfText != _isOfText);
        if (isHidden)
            return;
        _meaning = isFirst ? meaning : ofBoth(instance, meaning);
        _instance = instance;
        _end = end;
        _isOfText = isOfText;
    }

    // What the name means when `instance` gives it `meaning` and another mixin
    // of the same scope has it too.
    //
    // Two names of one type or of one symbol are no conflict for D. Two
    // constants are, also when they are equal.
    private Meaning ofBoth(in InstanceIndex instance, in Meaning meaning) {
        const isSame = meaning == _meaning;
        if (isSame && !meaning.isValue)
            return meaning;
        const mixin_ = _elaboration.mixinOf(instance);
        if (_meaning.isSymbol && meaning.isSymbol)
            _elaboration.scopeOf(mixin_.module_).notImplemented(
                mixin_.node,
                "a function that two mixins declare",
            );
        const areConstants = isConstant(instance) && isConstant(_instance);
        if (isSame && !areConstants)
            _elaboration.scopeOf(mixin_.module_).notImplemented(
                mixin_.node,
                "a value that two mixins give one name",
            );
        return Meaning.invalid;
    }

    // Whether `instance` itself declares the name as a constant.
    private bool isConstant(in InstanceIndex instance) {
        import snakebite.frontends.rules.declarations: memberAt;

        const scope_ = _elaboration.scopeOf(instance);
        foreach (name; _elaboration.namesWith(scope_, _identifier)) {
            const node = memberAt(*_elaboration, scope_, name.slot);
            if (!node.isNone)
                return scope_.node(node).kind == Node.Kind.enumConstant;
        }
        return false;
    }
}


// What `identifier` means as a name that the mixins of texts in the block of
// the instance of `scope_` declare, or `Meaning.unset`.
package Meaning textMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber identifier,
) {
    return foundIn!((slot, member) =>
        elaboration.templateOf(member).isMixedText)(
            elaboration,
            scope_,
            identifier,
        );
}


// What `identifier` means as a name that the instances of the mixins at the
// level of the module of `scope_` declare, or `Meaning.unset`.
package Meaning mixedInModule(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber identifier,
) {
    // `auto`: the mixins change it.
    auto found = Found!Lookup(&elaboration, identifier);
    // `auto`: a range.
    auto places = elaboration.mixinsWith(
        scope_.module_,
        /*outer*/ InstanceIndex.init,
        identifier,
    );
    foreach (place; places)
        found.add(place.member, noEnd);
    return found._meaning;
}


// What the name of `own`, which the function of `scope_` declares, means at the
// byte `position` when a mixin of a template in a block inside the block of
// `own` declares it too. `Meaning.unset` when there is no such mixin.
package Meaning hidingMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in TemplateName own,
    in uint position,
) {
    const template_ = elaboration.instance(scope_.instance).template_;
    // The body of a function is a block inside the one of its parameters.
    const isParameter =
        scope_.template_(template_).isBeforeBody(own.slot);
    return foundIn!((slot, member) =>
        !elaboration.templateOf(member).isMixedText
        && slot.isVisibleAt(position) && own.start < slot.start
        && (slot.end < own.end || isParameter))(
            elaboration,
            scope_,
            own.identifier,
        );
}


// What `identifier` means as a member of `instance`, a mixin or an instance of
// a template with a block, or `Meaning.unset`.
package Meaning memberOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
    in IdentifierNumber identifier,
) {
    import snakebite.frontends.rules.names: ownMeaning;

    // The byte after each text.
    enum afterText = noEnd - 1;

    const scope_ = elaboration.scopeOf(instance);
    const own = ownMeaning(elaboration, scope_, identifier, afterText);
    return own == Meaning.unset
        ? mixedMeaning(elaboration, scope_, identifier, afterText)
        : own;
}


// Whether the block of the instance of `scope_` has a mixin that the rules did
// not come to.
package bool hasWaitingMixin(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    import std.algorithm.searching: any;

    return scope_
        .namesOf(elaboration.instance(scope_.instance).template_)
        .any!(name => name.isMixin
            && elaboration.meaningIn(scope_, name.slot) == Meaning.unset);
}


// Reads the declarations of the mixin at `node` in a block of declarations.
// The result says whether they are valid.
package bool declareMixed(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const instance = mixedInstance(elaboration, scope_, node);
    return !instance.isNone && hasOwnNames(elaboration, instance)
        && declareIn(elaboration, instance);
}


// Whether the declaration in `scope_` comes from a mixin of an aggregate.
package bool mixesIntoAggregate(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    // Not `auto`, which is `const` here: it goes out of the mixin.
    InstanceIndex around = scope_.instance;
    if (around.isNone || elaboration.instance(around).mixin_.isNone)
        return false;
    while (!around.isNone && !elaboration.instance(around).mixin_.isNone)
        around = elaboration.instance(around).outer;
    return !around.isNone && elaboration.templateOf(around).hasMembers;
}


// Reads the declarations of `instance`, what a mixin made. The result says
// whether they are valid.
private bool declareIn(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    import snakebite.frontends.rules.declarations: declare;
    import snakebite.frontends.rules.nesting: countedMixin;

    const inner = elaboration.scopeOf(instance);
    const outerCount = countedMixin(elaboration, instance);
    const open = elaboration.openBlock(inner);
    return declare(
        elaboration,
        inner,
        inner.bodyOf(elaboration.instance(instance).template_),
    );
}


// Reads the declarations of the mixin at `node`, one of a template or of a
// block, in the module. The result says whether they are valid.
package bool declareTemplate(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.syntax.restored: setUntilEnd;

    const instance =
        newInstance(elaboration, scope_, node, /*previous*/ InstanceIndex.init);
    if (instance.isNone)
        return false;
    elaboration.addModuleMixin(instance);
    elaboration.endWaiting(scope_.module_, waitingPartAt(scope_, node));
    const inProgress = elaboration.numModuleMixinsInProgress
        .setUntilEnd(elaboration.numModuleMixinsInProgress + 1);
    return hasOwnNames(elaboration, instance)
        && declareIn(elaboration, instance);
}


// What the node at `node`, which adds names to the module, is.
package imported!"snakebite.frontends.syntax.representation".Representation.Waiting
waitingPartAt(
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".NodeIndex node,
) @safe {
    import snakebite.failure.report: internalFailure;
    import std.conv: text;

    alias Waiting = Representation.Waiting;
    const kind = scope_.node(node).kind;
    final switch (kind) with (Node.Kind) {
        case staticIf:
            return Waiting.staticIf;
        case staticForeach:
            return Waiting.staticForeach;
        case expansion:
            return blockAt(scope_, node).isNone
                ? Waiting.mixin_
                : Waiting.staticForeach;
        case templateMixin:
            return Waiting.mixin_;
        case basicType, name, parameter, integer, boolean, absent, break_,
                continue_, breakTo, continueTo, goto_, gotoDefault, slot,
                plainName, null_, floating_, string_, dollar, obsoleteType,
                typeKeyword, templateRecord, importedName, functionLiteral,
                foreachForm, variableRecord, variable, uninitialized, compound,
                expression, if_, while_, do_, for_, switch_, finalSwitch, case_,
                caseRange, default_, gotoCase, label, foreach_, return_,
                throw_, comma, assign, with_, conditional, andAnd, orOr, binary,
                unary, not, prefixStep, postfixStep, cast_, call, addressOf,
                dereference, moduleScope, dot, instance, index, slice,
                arrayLiteral, qualified, pointer, functionType, parameterType,
                namedArgument, typeof_, vector, is_, traits, enumMember, bases,
                super_, new_, typeid_, successor, field, templateParameter,
                aliasAssign, staticAssert, assert_, attribute, fullImport,
                message, lateName, mixedPart, fileName, lineNumber, scopeGuard,
                tryFinally, missing, enumConstant, enumType, alias_, template_,
                aggregate, staticVariable:
            internalFailure(text(kind, " does not add names"));
    }
}


// Whether D permits the names that `instance`, a mixin, declares. For a mixin
// of a text, the function or the block around it cannot declare the same ones,
// but it can have more than one function with one name.
package bool hasOwnNames(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    const inner = elaboration.scopeOf(instance);
    const template_ = elaboration.instance(instance).template_;
    foreach (name; inner.namesOf(template_)) {
        if (name.identifier.isNone || !name.isVisibleAfter)
            continue;
        // Not `auto`, which is `const` here: it goes out of each mixin.
        InstanceIndex around = instance;
        while (!around.isNone && elaboration.templateOf(around).isMixedText) {
            const isPermitted = elaboration.instance(around).outer.isNone
                ? isAloneInModule(elaboration, instance, name, around)
                : isAlone(elaboration, instance, name, around);
            if (!isPermitted)
                return false;
            around = elaboration.instance(around).outer;
        }
    }
    return true;
}


// Whether D permits `name`, one of the names of `instance`, with those of the
// scope that the mixin `around` is in. `around` is `instance` or has it.
private bool isAlone(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
    in TemplateName name,
    in InstanceIndex around,
) {
    const outer = elaboration.scopeOf(elaboration.instance(around).outer);
    const template_ = elaboration.instance(outer.instance).template_;
    const isFunction = outer.template_(template_).isFunction;
    const own = slotOf(elaboration, outer, around);
    // Whether a block has both of them.
    bool isTogether(in TemplateName other) {
        return !isFunction || other.isVisibleAt(own.start)
            || own.isVisibleAt(other.start);
    }
    foreach (other; elaboration.namesWith(outer, name.identifier))
        if (!other.isParameter && isTogether(other)) {
            stopUnlessInvalid(elaboration, instance, name, outer, other);
            return false;
        }
    // `auto`: a range.
    auto places =
        elaboration.mixinsWith(outer.module_, outer.instance, name.identifier);
    foreach (place; places) {
        const canConflict = place.mixin_ != around
            && elaboration.templateOf(place.member).isMixedText;
        if (!canConflict)
            continue;
        const slot = slotOf(elaboration, outer, place.mixin_);
        if (!isTogether(slot) || !isOf(elaboration, outer, slot, place.mixin_))
            continue;
        const declaring = elaboration.scopeOf(place.member);
        foreach (other; elaboration.namesWith(declaring, name.identifier))
            if (other.isVisibleAfter) {
                stopUnlessInvalid(
                    elaboration,
                    instance,
                    name,
                    declaring,
                    other,
                );
                return false;
            }
    }
    return true;
}


// As `isAlone`, when the scope is the module.
private bool isAloneInModule(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
    in TemplateName name,
    in InstanceIndex around,
) {
    import snakebite.frontends.rules.declarations: memberAt;

    const mixin_ = elaboration.mixinOf(around);
    const outer = elaboration.scopeOf(mixin_.module_);
    const node =
        memberAt(elaboration, elaboration.scopeOf(instance), name.slot);
    const declaration = Declaration(
        name: elaboration.nameIn(mixin_.module_, name.identifier),
        node: node,
    );
    // `auto`: it goes to each declaration.
    auto other = elaboration.firstDeclaration(outer, declaration.name);
    if (!other.isNone) {
        const otherNode = outer.declaration(other).node;
        // Not each declaration of a loop is there for each element.
        const isInvalid = !node.isNone && !otherNode.isNone && areInConflict(
            elaboration.scopeOf(instance).node(node).kind,
            outer.node(otherNode).kind,
        );
        return isInvalid ? false : stopAtSecond(outer, mixin_.node);
    }
    return
        isAloneInModule(elaboration, outer, mixin_.node, declaration, around);
}


// Whether D permits the declaration `declaration` of the module, which the
// mixin at `node` adds, with the names of the blocks that the module has.
// `own` is the instance of the mixin when it is such a block, or none.
package bool isAloneInModule(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Declaration declaration,
    in InstanceIndex own = InstanceIndex.init,
) {
    // `auto`: a range.
    auto places = elaboration.mixinsWith(
        scope_.module_,
        /*outer*/ InstanceIndex.init,
        scope_.identifierOf(declaration.name),
    );
    foreach (place; places)
        if (place.mixin_ != own
                && elaboration.templateOf(place.member).isMixedText)
            return stopAtSecond(scope_, node);
    return true;
}


private noreturn stopAtSecond(in Scope scope_, in NodeIndex node) @safe {
    scope_.notImplemented(
        node,
        "a mixin that declares a name that is there already",
    );
}


// Stops unless it is an error that `instance` has `name` and that the text of
// `outer` has `other`, the same name.
private void stopUnlessInvalid(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
    in TemplateName name,
    in Scope outer,
    in TemplateName other,
) {
    import snakebite.frontends.rules.declarations: memberAt;

    const inner = elaboration.scopeOf(instance);
    const first = memberAt(elaboration, inner, name.slot);
    const second = memberAt(elaboration, outer, other.slot);
    // An instance can be without one of them, or D can permit that it hides the
    // other one.
    static bool isAlternative(in TemplateName.Kind kind) {
        with (TemplateName.Kind)
            return kind == conditional || kind == enumMember;
    }

    const isInvalid = elaboration.templateOf(instance).isFunction
        ? !isAlternative(name.kind) && !isAlternative(other.kind)
        : !first.isNone && !second.isNone
            && areInConflict(inner.node(first).kind, outer.node(second).kind);
    if (!isInvalid)
        stopAtSecond(inner, elaboration.mixinOf(instance).node);
}


// Whether the block of the instance of `scope_` declares the name of the
// declaration at `node` a second time, which is an error. The rules come to
// each declaration one time, in the order of the text.
package bool isSecondDeclaration(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    pragma(inline, true);

    if (scope_.instance.isNone)
        return false;
    const template_ = elaboration.instance(scope_.instance).template_;
    // The rules for the other declarations see a second one without this.
    return scope_.template_(template_).hasHiddenRepeat
        && isRepeated(elaboration, scope_, node);
}


private bool isRepeated(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    // The rules that call it for each node stay small without its code.
    pragma(inline, false);

    const item = scope_.node(node);
    if (!item.declaresName)
        return false;
    const before = elaboration.declareNode(scope_, item.memberSlot, node);
    if (before.isNone || before == node)
        return false;
    const kind = scope_.node(before).kind;
    // They are overloads.
    if (kind == Node.Kind.template_ && item.kind == kind)
        return false;
    if (!areInConflict(kind, item.kind))
        scope_.notImplemented(node, secondDeclaration);
    return true;
}


package enum secondDeclaration = "a second declaration of this name";


// Whether two declarations of one name, with the kinds `first` and `second`,
// are an error in each case: only functions, templates and an alias of one can
// share a name.
package bool areInConflict(in Node.Kind first, in Node.Kind second)
    @safe @nogc nothrow pure
{
    static bool isAlone(in Node.Kind kind) {
        with (Node.Kind)
            return kind == enumConstant || kind == enumType
                || kind == aggregate || kind == variable
                || kind == uninitialized || kind == templateMixin;
    }

    return first != Node.Kind.alias_ && second != Node.Kind.alias_
        && (isAlone(first) || isAlone(second));
}
