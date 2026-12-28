module snakebite.frontends.syntax.templatescope;


private:


import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, MemberSlot, Number, TemplateIndex;
import snakebite.frontends.syntax.representation:
    noEnd, Representation, Template, TemplateName;
import std.typecons: Nullable;


// The names of the templates and the functions that the text of a parse is in.
package struct TemplateScope {
    @safe nothrow pure:

    // Which template the text is in.
    package static struct Position {
        // None when the text is in no template.
        package TemplateIndex template_;
        // How many templates the text is in.
        package uint level;
        // How many slots the template has.
        package uint numSlots;
        // Whether the template is a function: a name of a function is known
        // only after its declaration.
        package bool isFunction;
        // The level of the innermost `mixin template` that the text is in, or
        // 0. A name from outside it has the meaning of the place of the mixin.
        package uint mixinLevel;
        // The level of the innermost class or interface whose members the text
        // is in, or 0. A base class can have a name before the text outside the
        // class has it.
        private uint classLevel;
        // The place of the first name of the innermost block.
        private Place blockStart = Place(0);
        // How many mixins the text could use when it went into the template or
        // the block around the innermost one.
        private uint numMixins;
    }

    // A mixin whose names the text can use.
    private static struct VisibleMixin {
        // The level of its template.
        private uint _level;
        private uint _start;
        // Whether the template is a function.
        private bool _isInFunction;
        // The place of the first name of the block that it is in, or none when
        // the parse did not start before the mixin.
        private Place _blockStart;
    }

    // A template that has many names, in which the text is. A search goes to
    // the representation for a name of it.
    private static struct Indexed {
        private TemplateIndex _template;
        private uint _level;
        // The byte that the text sees the names from.
        private uint _position;
    }

    // The place of a name among those of the templates.
    private alias Place = Number!"visible name";

    private Position _position;
    // The innermost last.
    private Column!(TemplateName, Place) _names;
    // For each name, the one before it with the same identifier, or none.
    private Column!(Place, Place) _hidden;
    // For each identifier, the last name that has it, or none. An identifier
    // with no item has none.
    private Column!(Place, IdentifierNumber) _latest;
    // The innermost last.
    private Column!VisibleMixin _mixins;
    private Column!Indexed _indexed;
    private Representation* _syntax;
    // Whether the text is that of a mixin.
    private bool _isMixedText;

    // The templates are those of `syntax`. `numIdentifiers` is an estimate of
    // the number of identifiers.
    package this(Representation* syntax, in size_t numIdentifiers) {
        _syntax = syntax;
        _latest = typeof(_latest)(numIdentifiers);
    }

    package Position position() const @nogc {
        return _position;
    }

    package bool isInTemplate() const @nogc {
        return !_position.template_.isNone;
    }

    // Goes out of each template, and then into `template_` and the templates
    // around it, to read a part of the text of `template_`, which starts at the
    // byte `start`. The part can declare names of the template.
    package void moveInto(in TemplateIndex template_, in uint start) {
        moveOut;
        if (template_.isNone)
            return;
        const record = _syntax.template_(template_);
        enter(record.outer, _syntax.placeIn(template_, start));
        foreach (name; _syntax.namesOf(template_)) {
            // Not `auto`, which is `const` here: it can get another end.
            TemplateName entered = name;
            // The text of this parse is all before the end.
            if (name.end > start)
                entered.end = noEnd;
            put(entered);
        }
        goInto(template_, /*numMixins*/ _mixins.length);
    }

    // As `moveInto`, for the text of a mixin at the byte `start` in
    // `template_`, which can be none. The text declares no names of the
    // template, so the time does not depend on how many names there are.
    package void moveAround(in TemplateIndex template_, in uint start) {
        moveOut;
        _isMixedText = true;
        enter(template_, start);
    }

    private void moveOut() @nogc {
        removeFrom(Place(0));
        _mixins.truncate(0);
        _indexed.truncate(0);
        _position = Position.init;
        _isMixedText = false;
    }

    private void goInto(in TemplateIndex template_, in uint numMixins) @nogc {
        const record = _syntax.template_(template_);
        _position = Position(
            template_,
            record.level,
            record.numSlots,
            record.isFunction,
            record.form == Template.Form.mixinTemplate
                ? record.level
                : _position.mixinLevel,
            record.hasClassMembers ? record.level : _position.classLevel,
            _names.next,
            numMixins,
        );
    }

    // Goes into `template_`, which can be none, for a text that declares no
    // names of it and that sees the names from the byte `position`.
    private void enter(in TemplateIndex template_, in uint position) {
        if (template_.isNone)
            return;
        const record = _syntax.template_(template_);
        const start = _syntax.placeIn(template_, position);
        enter(record.outer, start);
        const numMixins = _mixins.length;
        if (_syntax.hasManyNames(template_)) {
            _indexed.put(Indexed(template_, record.level, start));
            const mixin_ = nameIn(_indexed.items[$ - 1], IdentifierNumber.init);
            if (!mixin_.isNull)
                addMixin(mixin_.get, record.isFunction, Place.init);
        } else
            foreach (name; _syntax.namesOf(template_)) {
                // The names of a block of declarations can be used before
                // their declarations, but not the variables of a loop.
                const isOnlyAfter = record.isFunction || !name.isVisibleAfter;
                if (name.end <= start || (isOnlyAfter && name.start > start))
                    continue;
                // Not `auto`, which is `const` here: it gets another end.
                TemplateName entered = seenFrom(name, record, start);
                entered.end = noEnd;
                put(entered);
                if (name.isMixin)
                    addMixin(name, record.isFunction, Place.init);
            }
        goInto(template_, numMixins);
    }

    // The innermost name `identifier` of `indexed` that the text can use, or
    // null. With no identifier, the innermost mixin.
    private Nullable!TemplateName nameIn(
        in Indexed indexed,
        in IdentifierNumber identifier,
    ) {
        import snakebite.frontends.syntax.sortednames: NamePlace;

        const template_ = indexed._template;
        const names = _syntax.namesOf(template_);
        const isFunction = _syntax.template_(template_).isFunction;
        const sorted = &_syntax.sortedNamesOf(template_);
        // Not `auto`, which is `const` here: another one can hide it.
        NamePlace place = sorted.lastAt(identifier, indexed._position);
        // As in `enter`.
        const hasOther = !isFunction
            && (place.isNone || names[place.value].isVisibleAfter);
        if (hasOther)
            place = sorted.lastWithNoEnd(identifier);
        return place.isNone
            ? Nullable!TemplateName.init
            : Nullable!TemplateName(
                seenFrom(
                    names[place.value],
                    _syntax.template_(template_),
                    indexed._position,
                ),
            );
    }

    // `name`, one of `template_`, as the text at the byte `position` sees it.
    // The body of a template or a function in it needs no mark: the rules read
    // that after the declarations.
    private TemplateName seenFrom(
        TemplateName name,
        in Template template_,
        in uint position,
    ) const @nogc {
        const isAfter = name.kind == TemplateName.Kind.conditional
            && !template_.isFunction && _isMixedText
            && name.isDeclaredAfter(position);
        name.isAhead = name.isAhead || isAfter;
        return name;
    }

    private void addMixin(
        in TemplateName name,
        in bool isInFunction,
        in Place blockStart,
    ) {
        _mixins.put(
            VisibleMixin(name.level, name.start, isInFunction, blockStart),
        );
    }

    private void put(in TemplateName name) {
        const identifier = name.identifier;
        // `auto`: a name before it replaces it.
        Place before;
        if (!identifier.isNone) {
            if (identifier.value >= _latest.length)
                _latest.extend(identifier.value + 1 - _latest.length);
            before = _latest[identifier];
            _latest[identifier] = _names.next;
        }
        _names.put(name);
        _hidden.put(before);
    }

    // Takes out the names from `first` on.
    private void removeFrom(in Place first) @nogc {
        while (_names.length != first.value) {
            const last = Place(_names.length - 1);
            const identifier = _names[last].identifier;
            if (!identifier.isNone && _latest[identifier] == last)
                _latest[identifier] = _hidden[last];
            _names.truncate(last.value);
            _hidden.truncate(last.value);
        }
    }

    // Goes into `template_`, a template in the one that the text is in, which
    // has no names yet. Returns what `leave` needs.
    package Position start(in TemplateIndex template_, in bool isFunction)
        @nogc
    {
        const outer = _position;
        const level = outer.level + 1;
        _position = Position(
            template_,
            level,
            /*numSlots*/ 0,
            isFunction,
            outer.mixinLevel,
            _syntax.template_(template_).hasClassMembers
                ? level
                : outer.classLevel,
            _names.next,
            _mixins.length,
        );
        return outer;
    }

    // Goes out of the template that `start` went into.
    package void leave(in Position outer) @nogc {
        removeFrom(ownStart);
        _mixins.truncate(_position.numMixins);
        _position = outer;
    }

    private Place ownStart() const @nogc {
        // `auto`: the loop moves it.
        auto start = _names.length;
        while (start != 0 && _names.items[start - 1].level == _position.level)
            --start;
        return Place(cast(uint) start);
    }

    // The names of the template that the text is in.
    package const(TemplateName)[] ownNames() const @nogc {
        return _names.items[ownStart.value .. $];
    }

    // The innermost name that `identifier` is, or null.
    package Nullable!TemplateName find(in IdentifierNumber identifier) {
        const place = placeOf(identifier);
        const level = place.isNone ? 0 : _names[place].level;
        foreach_reverse (indexed; _indexed.items) {
            if (indexed._level < level)
                break;
            const name = nameIn(indexed, identifier);
            if (!name.isNull)
                return name;
        }
        return place.isNone
            ? Nullable!TemplateName.init
            : Nullable!TemplateName(_names[place]);
    }

    private Place placeOf(in IdentifierNumber identifier) const @nogc {
        if (identifier.value >= _latest.length)
            return Place.init;
        // Not `auto`, which is `const` here: it goes over the names that the
        // text can no longer use.
        Place place = _latest[identifier];
        while (!place.isNone && !isVisible(place))
            place = _hidden[place];
        return place;
    }

    // Whether the text can use the name.
    private bool isVisible(in Place place) const @nogc {
        return _names[place].isVisibleAfter;
    }

    // Whether only the rules can know what `identifier` means, which `find`
    // finds as `name` or does not find: a mixin or a base class can hide it, or
    // a mixin has the text.
    //
    // A mixin in a block hides the parameters of the template and the names of
    // the blocks around that one.
    package bool isLate(
        in IdentifierNumber identifier,
        in Nullable!TemplateName name,
    ) const @nogc {
        import std.algorithm.comparison: max;

        const level = max(_position.mixinLevel, _position.classLevel);
        const isOutside =
            level != 0 && (name.isNull || name.get.level < level);
        if (isOutside || (!name.isNull && name.get.isAhead))
            return true;
        if (_mixins.length == 0)
            return false;
        // It is the last one of the innermost block that has one.
        const mixin_ = _mixins.items[$ - 1];
        if (name.isNull || mixin_._level > name.get.level)
            return true;
        if (mixin_._level < name.get.level)
            return false;
        if (name.get.isParameter)
            return true;
        return mixin_._isInFunction && name.get.start < mixin_._start
            && (mixin_._blockStart.isNone
                || placeOf(identifier).value < mixin_._blockStart.value);
    }

    // Whether the block of the template that the text is in has a mixin.
    package bool hasOwnMixin() const @nogc {
        return _mixins.length != 0
            && _mixins.items[$ - 1]._level == _position.level;
    }

    // The slot that `identifier` has in the template that the text is in, or
    // none.
    package MemberSlot ownSlotOf(in IdentifierNumber identifier) const @nogc {
        const place = placeOf(identifier);
        return !place.isNone && _names[place].level == _position.level
            ? _names[place].slot
            : MemberSlot.init;
    }

    // The identifier that has `slot` in the template that the text is in.
    package IdentifierNumber identifierOf(in MemberSlot slot) const @nogc {
        foreach (name; ownNames)
            if (name.slot == slot)
                return name.identifier;
        return IdentifierNumber.init;
    }

    // Gives a new slot to `identifier`, whose declaration is at the byte
    // `start`.
    package MemberSlot add(
        in IdentifierNumber identifier,
        in TemplateName.Kind kind,
        in uint start,
    ) {
        const slot = MemberSlot(_position.numSlots++);
        const TemplateName name = {
            identifier: identifier,
            slot: slot,
            level: _position.level,
            kind: kind,
            start: start,
            last: start,
            isAhead: kind == TemplateName.Kind.conditional
                && _syntax.template_(_position.template_).hasMembers,
        };
        put(name);
        return slot;
    }

    // The slot is the one of a mixin.
    package void setMixin(in MemberSlot slot) {
        foreach_reverse (ref name; _names.items)
            if (name.level == _position.level && name.slot == slot) {
                name.isMixin = true;
                addMixin(name, _position.isFunction, _position.blockStart);
                return;
            }
    }

    // The text from the byte `end` on cannot use the name with `slot`.
    // The name `identifier` of the template that the text is in has another
    // declaration, at the byte `position`.
    package void declareAgain(
        in IdentifierNumber identifier,
        in uint position,
    ) @nogc {
        _names[_latest[identifier]].last = position;
    }

    // The text at the byte `end` is after a loop that starts at the byte
    // `start`. Each element of the loop declares the names in it.
    package void endLoop(in uint start, in uint end) @nogc {
        foreach (ref name; _names.items[ownStart.value .. $])
            if (name.last > start)
                name.last = end;
    }

    package void hide(in MemberSlot slot, in uint end) @nogc {
        foreach_reverse (ref name; _names.items)
            if (name.level == _position.level && name.slot == slot) {
                name.end = end;
                return;
            }
    }

    // Only the module can use the names of the template that the text is in
    // whose slots are `first` or after it.
    package void makePrivate(in uint first) @nogc {
        foreach (ref name; _names.items[ownStart.value .. $])
            if (name.slot.value >= first)
                name.isPrivate = true;
    }

    // The text from the byte `start` on, and no text before it, can use the
    // name with `slot`, which was hidden.
    package void show(in MemberSlot slot, in uint start) @nogc {
        foreach_reverse (ref name; _names.items)
            if (name.level == _position.level && name.slot == slot) {
                name.start = start;
                name.end = noEnd;
                return;
            }
    }

    // Goes into a block of the function that the text is in. Returns what
    // `leaveBlock` needs.
    package Position enterBlock() @nogc {
        const outer = _position;
        _position.blockStart = _names.next;
        _position.numMixins = _mixins.length;
        return outer;
    }

    // Goes out of the block. The text from the byte `end` on cannot use the
    // names of the block.
    package void leaveBlock(in Position outer, in uint end) @nogc {
        foreach_reverse (index; _position.blockStart.value .. _names.length) {
            const place = Place(index);
            // `auto`: it gets its end.
            auto name = &_names[place];
            if (!name.isVisibleAfter)
                continue;
            name.end = end;
            // So that a search does not go over it.
            if (!name.identifier.isNone && _latest[name.identifier] == place)
                _latest[name.identifier] = _hidden[place];
        }
        _mixins.truncate(_position.numMixins);
        _position.blockStart = outer.blockStart;
        _position.numMixins = outer.numMixins;
    }

    // Whether the innermost block declares `identifier`.
    package bool isInBlock(in IdentifierNumber identifier) const @nogc {
        const place = placeOf(identifier);
        return !place.isNone && place.value >= _position.blockStart.value;
    }
}
