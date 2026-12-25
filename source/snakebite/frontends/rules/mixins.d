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
    NodeIndex node,
) {
    // A text can be a mixin of itself, without an end. This is the number of
    // expansions in each other that D permits.
    enum maxInEachOther = 500;

    uint numDone;
    while (scope_.node(node).kind == Node.Kind.mixin_) {
        if (++numDone > maxInEachOther)
            scope_.notImplemented(node, "so many mixins in each other");
        node = mixedAt(elaboration, scope_, node).node;
        if (node.isNone)
            break;
    }
    return node;
}


// As above, for the expression that `reading` reads: its code is not valid when
// the result is none.
package NodeIndex unmixed(Reading)(ref Reading reading, in NodeIndex node) {
    if (reading.isInvalid || reading.node(node).kind != Node.Kind.mixin_)
        return node;
    const result = unmixed(*reading.elaboration, reading.source, node);
    if (result.isNone)
        reading.invalid;
    return result;
}


// A new instance with the statements or the declarations of the mixin at
// `node`, or none when the mixin is not valid. The slot of the mixin gets it.
package InstanceIndex mixedInstance(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.instances: Instance;

    elaboration.checkStack(scope_, node);
    const slot = scope_.node(node).memberSlot;
    const known = elaboration.meaningIn(scope_, slot);
    elaboration.bind(scope_, slot, Meaning.inProgress);
    const text = mixedAt(elaboration, scope_, node);
    if (text.node.isNone) {
        elaboration.bind(scope_, slot, Meaning.invalid);
        return InstanceIndex.init;
    }
    const made = Instance(
        module_: scope_.module_,
        template_: text.template_,
        outer: scope_.instance,
        mixin_: node,
        previous: known.isContainer ? known.instance : InstanceIndex.init,
    );
    const instance = elaboration.addInstance(
        made,
        scope_.template_(text.template_).numSlots,
    );
    elaboration.finish(instance, Meaning(instance));
    elaboration.bind(scope_, slot, Meaning(instance));
    return instance;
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
    import std.utf: UTFException;

    // `@trusted`: the bytes can be at any address, so this copies them.
    // `auto`: it gets the bytes.
    auto characters = new Character[bytes.length / Character.sizeof];
    (cast(char[]) characters)[] = bytes[];
    try
        return text(characters);
    catch (UTFException)
        scope_.notImplemented(node, "an argument that is not Unicode");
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


// Whether the mixins around a use of a name declared their names: D reads the
// text of one when it comes to it, and most bodies of functions after that.
package enum AreAllDeclared : bool {
    no,
    yes,
}


// What `identifier` means as a name that the mixins of the instance of
// `scope_` declare and that the byte `position` of the text can use, or
// `Meaning.unset`.
package Meaning mixedMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber identifier,
    in uint position,
    in AreAllDeclared areAllDeclared,
) {
    const template_ = elaboration.instance(scope_.instance).template_;
    const isFunction = scope_.template_(template_).isFunction;
    // `auto`: a mixin gives it a value.
    auto result = Meaning.unset;
    // Not a `foreach`: a mixin can add names to the representation.
    foreach (i; 0 .. scope_.namesOf(template_).length) {
        const name = scope_.namesOf(template_)[i];
        const isUsable = name.kind == TemplateName.Kind.mixin_
            && (isFunction ? name.isVisibleAt(position) : position < name.end);
        if (!isUsable)
            continue;
        // Not `auto`, which is `const` here: it goes to the elements before.
        InstanceIndex mixin_ =
            demandMixin(elaboration, scope_, name.slot, areAllDeclared);
        while (!mixin_.isNone) {
            const meaning = memberOf(elaboration, mixin_, identifier);
            if (result != Meaning.unset && meaning != Meaning.unset)
                scope_.notImplemented(
                    elaboration.instance(mixin_).mixin_,
                    "a name that two mixins declare",
                );
            if (meaning != Meaning.unset)
                result = meaning;
            mixin_ = elaboration.instance(mixin_).previous;
        }
    }
    return result;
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
        ? mixedMeaning(
            elaboration,
            scope_,
            identifier,
            afterText,
            AreAllDeclared.no,
        )
        : own;
}


// The instance with the declarations of the mixin with the slot `slot`, or
// none when the instance of `scope_` does not have the mixin.
private InstanceIndex demandMixin(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in MemberSlot slot,
    in AreAllDeclared areAllDeclared,
) {
    const known = elaboration.meaningIn(scope_, slot);
    if (known.isContainer)
        return known.instance;
    const instance = elaboration.instance(scope_.instance);
    const isOutside = known != Meaning.unset
        || areAllDeclared == AreAllDeclared.no
        || instance.result != Meaning.inProgress
        || scope_.template_(instance.template_).isFunction;
    if (isOutside)
        return InstanceIndex.init;
    foreach (node; scope_.children(scope_.bodyOf(instance.template_))) {
        const item = scope_.node(node);
        if (item.kind == Node.Kind.mixinDeclaration && item.memberSlot == slot)
            return mixedInstance(elaboration, scope_, node);
    }
    scope_.notImplemented(
        scope_.bodyOf(instance.template_),
        "a name in a block with a mixin in a `static if`",
    );
}


// Reads the declarations of the mixin at `node` in a block of declarations.
// The result says whether they are valid.
package bool declareMixed(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.declarations: declare;

    const known = elaboration.meaningIn(scope_, scope_.node(node).memberSlot);
    // A use before it can have asked for it.
    const isKnown = known.isContainer
        && !elaboration.instance(known.instance).isDeclared;
    const instance = isKnown
        ? known.instance
        : mixedInstance(elaboration, scope_, node);
    if (instance.isNone || !hasOwnNames(elaboration, instance))
        return false;
    elaboration.setDeclared(instance);
    const inner = elaboration.scopeOf(instance);
    return declare(
        elaboration,
        inner,
        inner.bodyOf(elaboration.instance(instance).template_),
    );
}


// Whether D permits the names that `instance`, a mixin, declares: the function
// or the block around it cannot declare the same ones, but it can have more
// than one function with one name.
package bool hasOwnNames(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    // Not `auto`, which is `const` here: it goes out of each mixin.
    InstanceIndex inner = instance;
    while (true) {
        const mixin_ = elaboration.instance(inner);
        const outer = elaboration.scopeOf(mixin_.outer);
        const template_ = elaboration.instance(mixin_.outer).template_;
        if (!isAlone(elaboration, instance, mixin_, outer))
            return false;
        if (!outer.template_(template_).isMixedText)
            return true;
        inner = mixin_.outer;
    }
}


// Whether D permits the names of `instance` with those of the text of `outer`
// around the mixin `around`, which is `instance` or has it.
private bool isAlone(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
    in imported!"snakebite.frontends.rules.instances".Instance around,
    in Scope outer,
) {
    import std.algorithm.searching: find;

    const names = outer.namesOf(elaboration.instance(outer.instance).template_);
    const position = outer.positionOf(around.mixin_);
    const slot = outer.node(around.mixin_).memberSlot;
    const own = names.find!(name => name.slot == slot)[0];
    const isFunction = outer
        .template_(elaboration.instance(outer.instance).template_)
        .isFunction;
    foreach (other; names) {
        const isTogether = !isFunction || other.isVisibleAt(position)
            || own.isVisibleAt(other.start);
        if (!isTogether || other.isParameter)
            continue;
        if (other.kind != TemplateName.Kind.mixin_) {
            if (!isPermitted(elaboration, instance, outer, other))
                return false;
            continue;
        }
        const known = elaboration.meaningIn(outer, other.slot);
        // Not `auto`, which is `const` here: it goes to the elements before.
        InstanceIndex mixin_ =
            known.isContainer ? known.instance : InstanceIndex.init;
        for (; !mixin_.isNone; mixin_ = elaboration.instance(mixin_).previous) {
            if (elaboration.instance(mixin_).mixin_ == around.mixin_
                    && mixin_.value >= instance.value)
                continue;
            const scope_ = elaboration.scopeOf(mixin_);
            const template_ = elaboration.instance(mixin_).template_;
            foreach (name; scope_.namesOf(template_))
                if (name.isVisibleAs(name.identifier)
                        && !isPermitted(elaboration, instance, scope_, name))
                    return false;
        }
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
            elaboration.instance(instance).mixin_,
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
