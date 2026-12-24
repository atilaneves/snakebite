module snakebite.frontends.syntax.templatescope;


private:


import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.representation:
    Representation, SlotUse, Template, TemplateName;
import std.typecons: Nullable;


// The names of the templates that the text of a parse is in, and the uses of
// names that are not one of them.
package struct TemplateScope {
    @safe nothrow pure:

    // The template that the text is in, or `Template.none`.
    package uint current = Template.none;
    // How many templates the text is in.
    package uint level;
    package uint numSlots;
    // The names, the innermost last.
    private Column!TemplateName _names;

    // A name that no declaration before it has. One after it can.
    package static struct Use {
        package uint node;
        package uint level;
    }
    private Column!Use _uses;

    // The number of an identifier that no name has.
    private enum uint noIdentifier = uint.max;

    // Goes into the template `template_`, whose names `syntax` has.
    package void enter(in Representation* syntax, in uint template_) {
        const record = syntax.templates[template_];
        foreach (index; record.firstName .. record.firstName + record.numNames)
            _names.put(syntax.templateNames[index]);
        current = template_;
        level = record.level;
        numSlots = record.numSlots;
    }

    // Where the names and the uses of a template start.
    package static struct Mark {
        private uint firstName;
        private uint firstUse;
    }

    package Mark mark() const {
        return Mark(_names.length, _uses.length);
    }

    // Leaves the template whose names start at `mark`: `syntax` gets them.
    package void leave(
        in Mark mark, Representation* syntax, in uint template_,
    ) {
        auto record = &syntax.templates[template_];
        record.firstName = syntax.templateNames.length;
        record.numNames = _names.length - mark.firstName;
        record.numSlots = numSlots;
        foreach (index; mark.firstName .. _names.length)
            syntax.templateNames.put(_names[index]);
        _names.truncate(mark.firstName);
    }

    // The innermost name with the number `identifier`, or null.
    package Nullable!TemplateName find(in uint identifier) const @nogc {
        foreach_reverse (name; _names.items)
            if (name.identifier == identifier)
                return Nullable!TemplateName(name);
        return Nullable!TemplateName.init;
    }

    // The number of the identifier that has `slot` in the innermost template.
    package uint identifierOf(in uint slot) const @nogc {
        foreach_reverse (name; _names.items)
            if (name.level == level && name.slot == slot)
                return name.identifier;
        return noIdentifier;
    }

    // Gives a new slot to `identifier`.
    package uint add(in uint identifier) {
        _names.put(TemplateName(identifier, numSlots, level));
        return numSlots++;
    }

    // Makes the name with `slot` invisible for the text that follows.
    package void hide(in uint slot) @nogc {
        foreach_reverse (ref name; _names.items)
            if (name.level == level && name.slot == slot) {
                name.identifier = noIdentifier;
                return;
            }
    }

    package void addUse(in uint node) {
        _uses.put(Use(node, level));
    }

    // Forgets the uses since `mark`, whose nodes are taken back.
    package void discardUses(in Mark mark) @nogc {
        _uses.truncate(mark.firstUse);
    }

    // The nodes from `first` on move by one.
    package void shiftUses(in uint first) @nogc {
        foreach_reverse (ref use; _uses.items) {
            if (use.node < first)
                return;
            ++use.node;
        }
    }

    // Keeps the uses since `mark` that `keep` says yes to.
    package void filterUses(Keep)(in Mark mark, scope Keep keep) {
        uint end = mark.firstUse;
        foreach (index; mark.firstUse .. _uses.length)
            if (keep(_uses[index]))
                _uses[end++] = _uses[index];
        _uses.truncate(end);
    }
}
