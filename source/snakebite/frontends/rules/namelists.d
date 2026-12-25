module snakebite.frontends.rules.namelists;


// The declarations of each name in the scopes that have mixins.
private:


import snakebite.frontends.rules.hashindex: HashIndex;
import snakebite.frontends.rules.meanings: InstanceIndex;
import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, ModuleIndex, Number, TemplateIndex;
import snakebite.frontends.syntax.representation: TemplateName;


// A list of items for each key: a mixin adds an item to a list, so the time
// for a name does not depend on how many mixins there are.
private struct Lists(Key, Item) {
    @safe nothrow pure:

    private alias Place = Number!"list item";
    private alias ListIndex = Number!"list";

    private static struct List {
        private Key _key;
        private Place _last;
    }

    private static struct Entry {
        private Item _item;
        // The one before it in the list, or none.
        private Place _before;
    }

    private Column!(List, ListIndex) _lists;
    private Column!(Entry, Place) _entries;
    private HashIndex!ListIndex _index;

    @disable this(this);
    // Such an object would have no table.
    @disable this();

    // `numExpected` is an estimate of the number of the lists.
    private this(in size_t numExpected) {
        _index = HashIndex!ListIndex(numExpected);
    }

    private ListIndex find(in Key key) const @nogc {
        import snakebite.frontends.rules.hashindex: hashOf;

        return _index.find(
            hashOf(key),
            (in ListIndex index) => _lists[index]._key == key,
        );
    }

    // The last item of the list `key`, or none.
    private Place lastOf(in Key key) const @nogc {
        const index = find(key);
        return index.isNone ? Place.init : _lists[index]._last;
    }

    private void add(in Key key, in Item item) {
        import snakebite.frontends.rules.hashindex: hashOf;

        // Not `auto`, which is `const` here: the key can be new.
        ListIndex index = find(key);
        if (index.isNone) {
            index = _lists.put(List(key));
            _index.add(hashOf(key), index);
        }
        const place = _entries.put(Entry(item, _lists[index]._last));
        _lists[index]._last = place;
    }
}


// The names that the mixins declare.
package struct MixedNames {
    @safe nothrow pure:

    // Where a mixin declares a name.
    package static struct Place {
        // The instance of a mixin that has the declaration.
        package InstanceIndex declaring;
        // The mixin that is directly in the scope: `declaring`, or one that has
        // it.
        package InstanceIndex mixin_;
        // Whether each mixin from `declaring` up to the scope is one of a text.
        package bool isOfTexts;
    }

    private static struct Key {
        // The scope. The instance is none for the level of the module.
        private ModuleIndex _module;
        private InstanceIndex _instance;
        private IdentifierNumber _identifier;
    }

    private alias Names = Lists!(Key, Place);

    private Names _names;

    @disable this(this);
    // Such an object would have no table.
    @disable this();

    // `numExpected` is an estimate of the number of the names.
    package this(in size_t numExpected) {
        _names = Names(numExpected);
    }

    // The mixins that declare `identifier` in the scope, the last one first.
    package auto of(
        in ModuleIndex module_,
        in InstanceIndex instance,
        in IdentifierNumber identifier,
    ) const return @nogc {
        const last = _names.lastOf(Key(module_, instance, identifier));
        return Places(&_names, last);
    }

    package static struct Places {
        private const(Names)* _names;
        private Names.Place _place;

        public bool empty() const @safe @nogc nothrow pure {
            return _place.isNone;
        }

        public Place front() const @safe @nogc nothrow pure {
            return _names._entries[_place]._item;
        }

        public void popFront() @safe @nogc nothrow pure {
            _place = _names._entries[_place]._before;
        }
    }

    // `place` declares `identifier` in the scope.
    package void add(
        in ModuleIndex module_,
        in InstanceIndex instance,
        in IdentifierNumber identifier,
        in Place place,
    ) {
        _names.add(Key(module_, instance, identifier), place);
    }
}


// The names that the templates themselves declare, by identifier.
package struct OwnNames {
    @safe nothrow pure:

    private static struct Key {
        private ModuleIndex _module;
        private TemplateIndex _template;
        // The rules can read a function before its body has names.
        private uint _numNames;
        // None for the list that says that the template has its lists.
        private IdentifierNumber _identifier;
    }

    // An item is the place of a name in the names of the template.
    private alias Names = Lists!(Key, uint);

    private Names _names;

    @disable this(this);
    // Such an object would have no table.
    @disable this();

    // `numExpected` is an estimate of the number of the names.
    package this(in size_t numExpected) {
        _names = Names(numExpected);
    }

    // Those of `names`, the names of the template, that are `identifier`, the
    // last one first.
    package auto of(
        in ModuleIndex module_,
        in TemplateIndex template_,
        return const(TemplateName)[] names,
        in IdentifierNumber identifier,
    ) return {
        // To look at so many names is faster than to find a list.
        enum maxWithNoList = 8;

        if (names.length <= maxWithNoList)
            return Matches(names, identifier);
        const numNames = cast(uint) names.length;
        const all = Key(module_, template_, numNames);
        if (_names.find(all).isNone) {
            _names.add(all, /*item*/ 0);
            foreach (i, name; names) {
                if (name.identifier.isNone)
                    continue;
                const key = Key(module_, template_, numNames, name.identifier);
                _names.add(key, cast(uint) i);
            }
        }
        const key = Key(module_, template_, numNames, identifier);
        return Matches(names, identifier, &_names, _names.lastOf(key));
    }

    package static struct Matches {
        @safe @nogc nothrow pure:

        // The names that can come, up to the present one, when there is no
        // list, and all the names when there is one.
        private const(TemplateName)[] _names;
        private IdentifierNumber _identifier;
        // Null when there is no list.
        private const(Names)* _lists;
        private Names.Place _place;

        private this(
            return const(TemplateName)[] names,
            in IdentifierNumber identifier,
        ) {
            _names = upToLast(names, identifier);
            _identifier = identifier;
        }

        private this(
            return const(TemplateName)[] names,
            in IdentifierNumber identifier,
            return const(Names)* lists,
            in Names.Place place,
        ) {
            _names = names;
            _identifier = identifier;
            _lists = lists;
            _place = place;
        }

        // `names` up to the last one that is `identifier`.
        private static const(TemplateName)[] upToLast(
            return scope const(TemplateName)[] names,
            in IdentifierNumber identifier,
        ) {
            while (names.length != 0 && names[$ - 1].identifier != identifier)
                names = names[0 .. $ - 1];
            return names;
        }

        public bool empty() const scope {
            return _lists is null ? _names.length == 0 : _place.isNone;
        }

        public TemplateName front() const scope {
            return _lists is null
                ? _names[$ - 1]
                : _names[_lists._entries[_place]._item];
        }

        public void popFront() scope {
            if (_lists !is null) {
                _place = _lists._entries[_place]._before;
                return;
            }
            _names = upToLast(_names[0 .. $ - 1], _identifier);
        }
    }
}
