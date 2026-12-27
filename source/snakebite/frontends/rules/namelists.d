module snakebite.frontends.rules.namelists;


// The declarations of each name in the scopes that have mixins.
private:


import snakebite.frontends.rules.hashindex: HashIndex;
import snakebite.frontends.rules.meanings: InstanceIndex;
import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, MemberSlot, ModuleIndex, NodeIndex, Number;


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


// The names that a use did not find in a scope that can still get them.
package struct NotedUses {
    @safe nothrow pure:

    private static struct Use {
        private InstanceIndex _instance;
        private IdentifierNumber _identifier;
    }

    private alias UseIndex = Number!"noted use";

    private Column!(Use, UseIndex) _uses;
    private HashIndex!UseIndex _index;

    @disable this(this);
    // Such an object would have no table.
    @disable this();

    // `numExpected` is an estimate of the number of the uses.
    package this(in size_t numExpected) {
        _index = HashIndex!UseIndex(numExpected);
    }

    package bool empty() const @nogc {
        return _uses.length == 0;
    }

    package bool has(
        in InstanceIndex instance,
        in IdentifierNumber identifier,
    ) const @nogc {
        import snakebite.frontends.rules.hashindex: hashOf;

        // Most programs have none.
        if (empty)
            return false;
        const use = Use(instance, identifier);
        return !_index
            .find(hashOf(use), (in UseIndex index) => _uses[index] == use)
            .isNone;
    }

    package void add(
        in InstanceIndex instance,
        in IdentifierNumber identifier,
    ) {
        import snakebite.frontends.rules.hashindex: hashOf;

        if (!has(instance, identifier)) {
            const use = Use(instance, identifier);
            _index.add(hashOf(use), _uses.put(use));
        }
    }
}


// The names that the mixins declare.
package struct MixedNames {
    @safe nothrow pure:

    // Where a mixin declares a name.
    package static struct Place {
        // The mixin that is directly in the scope.
        package InstanceIndex mixin_;
        // The one whose member the name is: `mixin_`, or one that is in it with
        // only mixins of texts around it. What these declare is as what is in
        // the scope. So this is what a text made that has the declaration, or
        // the first one of a template on the way from the scope to it.
        package InstanceIndex member;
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


// The declarations of the instances of the templates whose text declares a name
// two times.
package struct DeclaredNodes {
    @safe nothrow pure:

    private static struct Key {
        private InstanceIndex _instance;
        private MemberSlot _slot;
    }

    private Lists!(Key, NodeIndex) _nodes;

    @disable this(this);
    // Such an object would have no table.
    @disable this();

    // `numExpected` is an estimate of the number of the names.
    package this(in size_t numExpected) {
        _nodes = typeof(_nodes)(numExpected);
    }

    // Adds the declaration at `node`, which gives `slot` of `instance` its
    // meaning. Returns the last one before it for the slot, or none.
    package NodeIndex add(
        in InstanceIndex instance,
        in MemberSlot slot,
        in NodeIndex node,
    ) {
        const key = Key(instance, slot);
        const last = _nodes.lastOf(key);
        const before = last.isNone
            ? NodeIndex.init
            : _nodes._entries[last]._item;
        _nodes.add(key, node);
        return before;
    }
}
