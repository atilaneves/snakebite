module snakebite.frontends.syntax.templatescope;


private:


import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, MemberSlot, TemplateIndex;
import snakebite.frontends.syntax.representation:
    Representation, SlotUse, TemplateName;


// The names of the templates that the text of a parse is in.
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
    }
    private Position _position;
    // The innermost last.
    private Column!TemplateName _names;

    package Position position() const @nogc {
        return _position;
    }

    package bool isInTemplate() const @nogc {
        return !_position.template_.isNone;
    }

    // Goes out of each template, and then into `template_`, whose names
    // `syntax` has, and into the templates around it.
    package void moveInto(
        scope const Representation* syntax,
        in TemplateIndex template_,
    ) {
        _names.truncate(0);
        _position = Position.init;
        enter(syntax, template_);
    }

    private void enter(
        scope const Representation* syntax,
        in TemplateIndex template_,
    ) {
        if (template_.isNone)
            return;
        const record = syntax.template_(template_);
        enter(syntax, record.outer);
        foreach (name; syntax.namesOf(template_))
            _names.put(name);
        _position = Position(template_, record.level, record.numSlots);
    }

    // Goes into `template_`, a template in the one that the text is in, which
    // has no names yet. Returns what `leave` needs.
    package Position start(in TemplateIndex template_) @nogc {
        const outer = _position;
        _position = Position(template_, outer.level + 1, /*numSlots*/ 0);
        return outer;
    }

    // Goes out of the template that `start` went into.
    package void leave(in Position outer) @nogc {
        _names.truncate(_names.length - ownNames.length);
        _position = outer;
    }

    // The names of the template that the text is in.
    package const(TemplateName)[] ownNames() const @nogc {
        size_t start = _names.length;
        while (start != 0 && _names.items[start - 1].level == _position.level)
            --start;
        return _names.items[start .. $];
    }

    // The innermost name that `identifier` is, or null.
    package imported!"std.typecons".Nullable!TemplateName find(
        in IdentifierNumber identifier,
    ) const @nogc {
        import std.typecons: nullable, Nullable;

        foreach_reverse (name; _names.items)
            if (name.identifier == identifier)
                return nullable(cast() name);
        return Nullable!TemplateName.init;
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

    // Whether the template that the text is in can have no more slots.
    package bool isFull() const @nogc {
        return _position.numSlots == SlotUse.numSlots;
    }

    // Gives a new slot to `identifier`.
    package MemberSlot add(in IdentifierNumber identifier) {
        const slot = MemberSlot(_position.numSlots++);
        _names.put(TemplateName(identifier, slot, _position.level));
        return slot;
    }

    // The text that follows cannot use the name with `slot`.
    package void hide(in MemberSlot slot) @nogc {
        foreach_reverse (ref name; _names.items)
            if (name.level == _position.level && name.slot == slot) {
                name.identifier = IdentifierNumber.init;
                return;
            }
    }
}
