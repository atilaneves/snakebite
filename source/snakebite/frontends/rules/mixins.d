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
    BasicType, Extent, Node, TemplateName;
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

    return scope_.node(node).kind == Node.Kind.mixin_
        ? partOfMixin(elaboration, scope_, node)
        : node;
}


// As above, for the expression that `reading` reads: its code is not valid when
// the result is none.
package NodeIndex unmixed(Reading)(ref Reading reading, in NodeIndex node) {
    pragma(inline, true);

    return reading.node(node).kind == Node.Kind.mixin_
        ? partOfMixin(reading, node)
        : node;
}


private NodeIndex partOfMixin(Reading)(ref Reading reading, in NodeIndex node) {
    if (reading.isInvalid)
        return node;
    const result = partOfMixin(*reading.elaboration, reading.source, node);
    if (result.isNone)
        reading.invalid;
    return result;
}


private NodeIndex partOfMixin(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    NodeIndex node,
) {
    // A text can be a mixin of itself, without an end.
    enum maxInEachOther = 500;

    uint numDone;
    while (!node.isNone && scope_.node(node).kind == Node.Kind.mixin_) {
        if (++numDone > maxInEachOther)
            scope_.notImplemented(node, "so many mixins in each other");
        node = mixedAt(elaboration, scope_, node).node;
    }
    return node;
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
    import snakebite.frontends.rules.instances: Instance, Mixin;

    elaboration.checkStack(scope_, node);
    if (scope_.node(node).kind == Node.Kind.templateMixin)
        return templateInstance(elaboration, scope_, node, previous);
    const text = mixedAt(elaboration, scope_, node);
    if (text.node.isNone)
        return InstanceIndex.init;
    const mixin_ = elaboration.addMixin(
        Mixin(node: node, module_: scope_.module_, previous: previous),
    );
    const made = Instance(
        module_: scope_.module_,
        template_: text.template_,
        outer: scope_.instance,
        mixin_: mixin_,
    );
    const instance = elaboration.addInstance(
        made,
        scope_.template_(text.template_).numSlots,
    );
    elaboration.finish(instance, Meaning(instance));
    readForElement(elaboration, scope_, node, instance);
    return instance;
}


// As `newInstance`, for the mixin of a template at `node`.
private InstanceIndex templateInstance(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in InstanceIndex previous,
) {
    import snakebite.frontends.rules.instances: Instance, Mixin;
    import snakebite.frontends.rules.requests: mixinDefinition;

    const definition =
        mixinDefinition(elaboration, scope_, scope_.firstChild(node));
    if (definition.isNone || isIn(elaboration, scope_, definition))
        return InstanceIndex.init;
    const mixin_ = elaboration.addMixin(
        Mixin(
            node: node,
            module_: scope_.module_,
            previous: previous,
            definition: definition,
        ),
    );
    const defined = elaboration.instance(definition);
    const made = Instance(
        module_: defined.module_,
        template_: defined.template_,
        outer: scope_.instance,
        symbol: defined.symbol,
        mixin_: mixin_,
    );
    const template_ = elaboration.templateOf(definition);
    const instance = elaboration.addInstance(made, template_.numSlots);
    const from = elaboration.scopeOf(definition);
    const to = elaboration.scopeOf(instance);
    foreach (value; 0 .. template_.numParameters) {
        const slot = MemberSlot(value);
        elaboration.bind(to, slot, elaboration.meaningIn(from, slot));
    }
    elaboration.finish(instance, Meaning(instance));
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
    const inner = elaboration.scopeOf(instance);
    const template_ = elaboration.instance(instance).template_;
    foreach (declaration; inner.children(inner.bodyOf(template_))) {
        const kind = inner.node(declaration).kind;
        const canWait = kind == Node.Kind.template_
            || kind == Node.Kind.aggregate || kind == Node.Kind.enumType;
        if (canWait && usesElement(elaboration, scope_, node, inner, declaration))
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
        if (!around.template_(instance.template_).isMixedText)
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
        const isName = item.kind == Node.Kind.slot
            || item.kind == Node.Kind.lateName || item.kind == Node.Kind.name;
        if (isName && scope_.identifierOf(item.name) == identifier)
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
    const isLiteral = hasLiteralText(scope_, node);
    TextIndex text;
    if (!isLiteral) {
        text = textOf(elaboration, scope_, node);
        if (text.isNone)
            return MixedText.init;
    }
    const place = MixedTexts.Place(scope_.module_, node, text);
    const known = elaboration.mixedTexts.find(place);
    if (known !is null)
        return *known;
    const around = scope_.instance.isNone
        ? TemplateIndex.init
        : elaboration.instance(scope_.instance).template_;
    // The parser can move the storage of the texts of the literals.
    const read = elaboration.readMixed(
        scope_,
        node,
        around,
        isLiteral
            ? scope_.stringOf(scope_.node(scope_.firstChild(node)))
            : elaboration.textAt(text),
    );
    elaboration.mixedTexts.add(place, read);
    return read;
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
) @trusted {
    import std.conv: text;
    import std.encoding: isValid;

    // `@trusted`: the bytes can be at any address, so this copies them.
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
        case float_, double_, real_, void_, noreturn_:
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
    const template_ = elaboration.instance(scope_.instance).template_;
    const isFunction = scope_.template_(template_).isFunction;
    // `auto`: the mixins change it.
    auto found = Found!Lookup(&elaboration, identifier);
    // Not a `foreach`: a mixin can add names to the representation.
    foreach (i; 0 .. scope_.namesOf(template_).length) {
        const name = scope_.namesOf(template_)[i];
        const isUsable = name.mixin_ != TemplateName.Mixin.none
            && (isFunction ? name.isVisibleAt(position) : position < name.end);
        if (!isUsable)
            continue;
        const known = elaboration.meaningIn(scope_, name.slot);
        const isWaiting = known == Meaning.unset && !isFunction
            && elaboration.instance(scope_.instance).result
                == Meaning.inProgress;
        // D does not find a name in a mixin that it did not come to.
        if (isWaiting && elaboration.canReadEarly)
            scope_.notImplemented(
                scope_.bodyOf(template_),
                "a test of a function in a block with a mixin",
            );
        if (known.isContainer)
            found.search(known.instance, name.mixin_, name.end);
    }
    return found._meaning;
}


// The search for a name in the mixins that one scope has.
private struct Found(Lookup) {
    private Elaboration!Lookup* _elaboration;
    private IdentifierNumber _identifier;
    private Meaning _meaning = Meaning.unset;
    // The end of the block of the mixin that has the name, and the kind of it.
    private uint _end;
    private TemplateName.Mixin _mixin;

    // Searches `last`, a mixin whose block ends at the byte `end`, and what it
    // made for the elements before.
    private void search(
        in InstanceIndex last,
        in TemplateName.Mixin mixin_,
        in uint end,
    ) {
        // Not `auto`, which is `const` here: it goes to the elements before.
        InstanceIndex instance = last;
        for (; !instance.isNone;
                instance = _elaboration.mixinOf(instance).previous) {
            const meaning = memberOf(*_elaboration, instance, _identifier);
            if (meaning == Meaning.unset)
                continue;
            const isFirst = _meaning == Meaning.unset || end < _end
                || (end == _end && mixin_ < _mixin);
            const isHidden = !isFirst
                && (end > _end || mixin_ != _mixin);
            if (isHidden)
                continue;
            _meaning = isFirst ? meaning : ofBoth(instance, meaning);
            _end = end;
            _mixin = mixin_;
        }
    }

    // What the name means when `instance` gives it `meaning` and another mixin
    // of the same scope has it too.
    private Meaning ofBoth(in InstanceIndex instance, in Meaning meaning) {
        const mixin_ = _elaboration.mixinOf(instance);
        if (_meaning.isSymbol && meaning.isSymbol)
            _elaboration.scopeOf(mixin_.module_).notImplemented(
                mixin_.node,
                "a function that two mixins declare",
            );
        return Meaning.invalid;
    }
}


// What `identifier` means as a name that the mixins of texts in the block of
// the instance of `scope_` declare, or `Meaning.unset`.
package Meaning textMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber identifier,
) {
    const template_ = elaboration.instance(scope_.instance).template_;
    // `auto`: the mixins change it.
    auto found = Found!Lookup(&elaboration, identifier);
    foreach (i; 0 .. scope_.namesOf(template_).length) {
        const name = scope_.namesOf(template_)[i];
        if (name.mixin_ != TemplateName.Mixin.text)
            continue;
        const known = elaboration.meaningIn(scope_, name.slot);
        if (known.isContainer)
            found.search(known.instance, name.mixin_, name.end);
    }
    return found._meaning;
}


// What `identifier` means as a name that the mixins of templates at the level
// of the module of `scope_` declare, or `Meaning.unset`.
package Meaning mixedInModule(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber identifier,
    in uint position,
) {
    // `auto`: the mixins change it.
    auto found = Found!Lookup(&elaboration, identifier);
    foreach (i; 0 .. elaboration.moduleMixins.length) {
        const index = elaboration.moduleMixins[i];
        if (elaboration.mixinOf(index).module_ == scope_.module_)
            found.search(index, TemplateName.Mixin.template_, uint.max);
    }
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
    const record = scope_.template_(template_);
    // The body of a function is a block inside the one of its parameters.
    const isParameter =
        own.slot.value < record.numParameters + record.numCalledWith;
    // `auto`: the mixins change it.
    auto found = Found!Lookup(&elaboration, own.identifier);
    foreach (i; 0 .. scope_.namesOf(template_).length) {
        const name = scope_.namesOf(template_)[i];
        const canHide = name.mixin_ == TemplateName.Mixin.template_
            && name.isVisibleAt(position) && own.start < name.start
            && (name.end < own.end || isParameter);
        if (!canHide)
            continue;
        const known = elaboration.meaningIn(scope_, name.slot);
        if (known.isContainer)
            found.search(known.instance, name.mixin_, name.end);
    }
    return found._meaning;
}


// What `identifier` means as a member of `instance`, a mixin or an instance of
// a template with a block, or `Meaning.unset`.
package Meaning memberOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
    in IdentifierNumber identifier,
) {
    import snakebite.frontends.rules.names: ownMeaning;

    // The text after the last byte.
    enum afterText = uint.max - 1;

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
        .any!(name => name.mixin_ != TemplateName.Mixin.none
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


private bool declareIn(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    import snakebite.frontends.rules.declarations: declare;

    const inner = elaboration.scopeOf(instance);
    return declare(
        elaboration,
        inner,
        inner.bodyOf(elaboration.instance(instance).template_),
    );
}


// Reads the declarations of the mixin of a template at `node`, a node of the
// module. The result says whether they are valid.
package bool declareTemplate(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    const instance =
        newInstance(elaboration, scope_, node, /*previous*/ InstanceIndex.init);
    if (instance.isNone)
        return false;
    checkUses(elaboration, scope_, node, instance);
    elaboration.addModuleMixin(instance);
    return declareIn(elaboration, instance);
}


// Stops when something before the mixin at `node` used a name that `instance`,
// what the mixin made, declares: its meaning can be another one now.
private void checkUses(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in InstanceIndex instance,
) {
    const inner = elaboration.scopeOf(instance);
    foreach (own; inner.namesOf(elaboration.instance(instance).template_)) {
        if (own.identifier.isNone || own.isParameter || own.end != uint.max)
            continue;
        const name = elaboration.nameIn(scope_.module_, own.identifier);
        const isUsed =
            elaboration.meaningOfName(scope_.module_, name) != Meaning.unset
            && scope_.declarationOf(name).isNone;
        if (isUsed)
            scope_.notImplemented(
                node,
                "a mixin that declares a name that something before it uses",
            );
    }
}


// Whether D permits the names that `instance`, a mixin, declares. For a mixin
// of a text, the function or the block around it cannot declare the same ones,
// but it can have more than one function with one name.
package bool hasOwnNames(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    // Not `auto`, which is `const` here: it goes out of each mixin.
    InstanceIndex inner = instance;
    while (true) {
        const made = elaboration.instance(inner);
        if (!elaboration.templateOf(inner).isMixedText)
            return true;
        if (!isAlone(elaboration, instance, inner))
            return false;
        inner = made.outer;
    }
}


// Whether D permits the names of `instance` with those of the scope that the
// mixin `around` is in. `around` is `instance` or has it.
private bool isAlone(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
    in InstanceIndex around,
) {
    import std.algorithm.searching: find;

    const mixin_ = elaboration.mixinOf(around).node;
    const outer = elaboration.scopeOf(elaboration.instance(around).outer);
    const template_ = elaboration.instance(outer.instance).template_;
    const isFunction = outer.template_(template_).isFunction;
    const names = outer.namesOf(template_);
    const position = outer.positionOf(mixin_);
    const slot = outer.node(mixin_).memberSlot;
    const own = names.find!(name => name.slot == slot)[0];
    foreach (other; names) {
        const isTogether = !isFunction || other.isVisibleAt(position)
            || own.isVisibleAt(other.start);
        if (!isTogether || other.isParameter)
            continue;
        if (!isPermitted(elaboration, instance, outer, other))
            return false;
        const known = elaboration.meaningIn(outer, other.slot);
        if (other.mixin_ != TemplateName.Mixin.text || !known.isContainer)
            continue;
        // Not `auto`, which is `const` here: it goes to the elements before.
        InstanceIndex each = known.instance;
        if (each == around)
            each = elaboration.mixinOf(each).previous;
        for (; !each.isNone; each = elaboration.mixinOf(each).previous)
            if (!isPermittedWith(elaboration, instance, each))
                return false;
    }
    return true;
}


// Whether D permits the names of `instance` with those of `other`, a mixin of a
// text at the same level.
private bool isPermittedWith(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
    in InstanceIndex other,
) {
    const scope_ = elaboration.scopeOf(other);
    foreach (name; scope_.namesOf(elaboration.instance(other).template_)) {
        if (name.end != uint.max)
            continue;
        if (!isPermitted(elaboration, instance, scope_, name))
            return false;
        const known = elaboration.meaningIn(scope_, name.slot);
        const isText =
            name.mixin_ == TemplateName.Mixin.text && known.isContainer;
        if (isText && !isPermittedWith(elaboration, instance, known.instance))
            return false;
    }
    return true;
}


// Whether D permits the names of `instance` with `other`, a name of the text of
// `outer`.
private bool isPermitted(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
    in Scope outer,
    in TemplateName other,
) {
    import snakebite.frontends.rules.declarations: memberAt;

    if (other.identifier.isNone)
        return true;
    const inner = elaboration.scopeOf(instance);
    const template_ = elaboration.instance(instance).template_;
    foreach (name; inner.namesOf(template_)) {
        if (!name.isVisibleAs(other.identifier))
            continue;
        const first = memberAt(elaboration, inner, name.slot);
        const second = memberAt(elaboration, outer, other.slot);
        const isAlternative = name.kind == TemplateName.Kind.conditional
            || other.kind == TemplateName.Kind.conditional;
        const isInvalid = inner.template_(template_).isFunction
            ? !isAlternative
            : !first.isNone && !second.isNone
                && areInConflict(inner.node(first).kind, outer.node(second).kind);
        if (isInvalid)
            return false;
        inner.notImplemented(
            elaboration.mixinOf(instance).node,
            "a mixin that declares a name that is there already",
        );
    }
    return true;
}


// Whether two declarations of one name, with the kinds `first` and `second`,
// are an error in each case: only functions, templates and an alias of one can
// share a name.
package bool areInConflict(in Node.Kind first, in Node.Kind second)
    @safe @nogc nothrow pure
{
    static bool isAlone(in Node.Kind kind) {
        with (Node.Kind)
            return kind == enumConstant || kind == enumType
                || kind == aggregate;
    }

    return first != Node.Kind.alias_ && second != Node.Kind.alias_
        && (isAlone(first) || isAlone(second));
}
