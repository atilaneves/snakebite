module snakebite.frontends.syntax.templatescope;


private:


import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, MemberSlot, Number, TemplateIndex;
import snakebite.frontends.syntax.representation:
    Representation, Template, TemplateName;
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
        // The place of the first name of the innermost block.
        private Place blockStart = Place(0);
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
    // How many of the names are those of mixins.
    private uint _numMixins;

    // `numIdentifiers` is an estimate of the number of identifiers.
    package this(in size_t numIdentifiers) {
        _latest = typeof(_latest)(numIdentifiers);
    }

    package Position position() const @nogc {
        return _position;
    }

    package bool isInTemplate() const @nogc {
        return !_position.template_.isNone;
    }

    // Goes out of each template, and then into `template_`, whose names
    // `syntax` has, and into the templates around it. Of these names, the text
    // can use the ones that it can use at the byte `start`.
    package void moveInto(
        scope const Representation* syntax,
        in TemplateIndex template_,
        in uint start,
    ) {
        removeFrom(Place(0));
        _position = Position.init;
        enter(syntax, template_, start);
    }

    private void enter(
        scope const Representation* syntax,
        in TemplateIndex template_,
        in uint position,
    ) {
        if (template_.isNone)
            return;
        const record = syntax.template_(template_);
        const start = syntax.placeIn(template_, position);
        enter(syntax, record.outer, start);
        foreach (name; syntax.namesOf(template_)) {
            // The names of a template can be used before their declarations.
            if (record.isFunction && name.start > start)
                continue;
            // Not `auto`, which is `const` here: it can get another end.
            TemplateName entered = name;
            // The text of this parse is all before the end.
            if (name.end > start)
                entered.end = uint.max;
            put(entered);
        }
        _position = Position(
            template_,
            record.level,
            record.numSlots,
            record.isFunction,
            record.form == Template.Form.mixin_
                ? record.level
                : _position.mixinLevel,
            _names.next,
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
        _numMixins += name.mixin_ != TemplateName.Mixin.none;
    }

    // Takes out the names from `first` on.
    private void removeFrom(in Place first) @nogc {
        while (_names.length != first.value) {
            const last = Place(_names.length - 1);
            const identifier = _names[last].identifier;
            _numMixins -= _names[last].mixin_ != TemplateName.Mixin.none;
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
        _position = Position(
            template_,
            outer.level + 1,
            /*numSlots*/ 0,
            isFunction,
            outer.mixinLevel,
            _names.next,
        );
        return outer;
    }

    // Goes out of the template that `start` went into.
    package void leave(in Position outer) @nogc {
        removeFrom(ownStart);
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
    package Nullable!TemplateName find(in IdentifierNumber identifier) const
        @nogc
    {
        const place = placeOf(identifier);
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
        return _names[place].end == uint.max;
    }

    // Whether only the rules can know what `name` means, which is null when the
    // text finds none: a mixin can hide it, or a mixin has the text.
    //
    // A mixin of a text can hide only a parameter among the names of the same
    // template. The one of a template can also hide a name of a block around it.
    package bool isLate(in Nullable!TemplateName name) const @nogc {
        const isOutside = _position.mixinLevel != 0
            && (name.isNull || name.get.level < _position.mixinLevel);
        if (isOutside)
            return true;
        if (_numMixins == 0)
            return false;
        foreach_reverse (index; 0 .. _names.length) {
            const mixin_ = _names.items[index];
            if (mixin_.mixin_ == TemplateName.Mixin.none
                    || !isVisible(Place(index)))
                continue;
            const canHideOwn = !name.isNull && (name.get.isParameter
                || (mixin_.mixin_ == TemplateName.Mixin.template_
                    && name.get.start < mixin_.start));
            if (name.isNull || mixin_.level > name.get.level
                    || (mixin_.level == name.get.level && canHideOwn))
                return true;
        }
        return false;
    }

    // Whether the block of the template that the text is in has a mixin.
    package bool hasOwnMixin() const @nogc {
        import std.algorithm.searching: any;

        return _numMixins != 0
            && ownNames
                .any!(name => name.mixin_ != TemplateName.Mixin.none);
    }

    // The slot that `identifier` has in the template that the text is in, or
    // none.
    package MemberSlot ownSlotOf(in IdentifierNumber identifier) const @nogc {
        const name = find(identifier);
        return !name.isNull && name.get.level == _position.level
            ? name.get.slot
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
        };
        put(name);
        return slot;
    }

    // The slot is the one of a mixin.
    package void setMixin(in MemberSlot slot, in TemplateName.Mixin mixin_)
        @nogc
    {
        foreach_reverse (ref name; _names.items)
            if (name.level == _position.level && name.slot == slot) {
                name.mixin_ = mixin_;
                ++_numMixins;
                return;
            }
    }

    // The text from the byte `end` on cannot use the name with `slot`.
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
                name.end = uint.max;
                return;
            }
    }

    // Goes into a block of the function that the text is in. Returns what
    // `leaveBlock` needs.
    package Position enterBlock() @nogc {
        const outer = _position;
        _position.blockStart = _names.next;
        return outer;
    }

    // Goes out of the block. The text from the byte `end` on cannot use the
    // names of the block.
    package void leaveBlock(in Position outer, in uint end) @nogc {
        foreach_reverse (index; _position.blockStart.value .. _names.length) {
            const place = Place(index);
            // `auto`: it gets its end.
            auto name = &_names[place];
            if (name.end != uint.max)
                continue;
            name.end = end;
            // So that a search does not go over it.
            if (!name.identifier.isNone && _latest[name.identifier] == place)
                _latest[name.identifier] = _hidden[place];
        }
        _position.blockStart = outer.blockStart;
    }

    // Whether the innermost block declares `identifier`.
    package bool isInBlock(in IdentifierNumber identifier) const @nogc {
        const place = placeOf(identifier);
        return !place.isNone && place.value >= _position.blockStart.value;
    }
}
