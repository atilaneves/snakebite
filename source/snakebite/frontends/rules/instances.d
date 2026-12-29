module snakebite.frontends.rules.instances;


private:


// A function here with `pragma(inline, true)` and no other reason is a short
// read: see `CONTEXT.md`.


import snakebite.frontends.rules.hashindex: HashIndex;
import snakebite.frontends.rules.meanings: InstanceIndex, Meaning;
import snakebite.frontends.rules.nesting: Origin;
import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbers:
    MemberSlot, ModuleIndex, NodeIndex, Number, TemplateIndex;


// The place of a request in `Instances`.
package alias RequestIndex = Number!"request";


// The place of a mixin in `Instances`.
package alias MixinIndex = Number!"mixin";


// What the rules know of an instance that a mixin made.
package struct Mixin {
    // The node of the mixin, and the module of it.
    package NodeIndex node;
    package ModuleIndex module_;
    // Of a mixin in a `static foreach`: what the same mixin made for the first
    // element, or none when this is it. The names of all of them are there.
    package InstanceIndex first;
    // Of a mixin of a template: the instance of this for the arguments, which
    // is where its declaration is. None for a mixin of a text.
    package InstanceIndex definition;
}


// A template with arguments, or one use of a function literal. It has no copy
// of the nodes of the template: a slot for each name that the template
// declares says what the name means here.
package struct Instance {
    package(snakebite.frontends) ModuleIndex module_;
    package(snakebite.frontends) TemplateIndex template_;
    // The instance around it, or none.
    package InstanceIndex outer;
    // What the name of the template means in it.
    package Meaning symbol;
    // What the instance stands for: `Meaning.inProgress` until it is known.
    package Meaning result = Meaning.inProgress;
    // Of a mixin, or none.
    package MixinIndex mixin_;
    private Origin _origin;
    // The first request that it is for, or none.
    private RequestIndex _request;
    // The first of its slots in `Instances`, and how many it has.
    private uint _firstSlot;
    private uint _numSlots;
}


// The instances of a compile, and the requests that made them. A request that
// is the same as one before it finds the instance with one search.
package struct Instances {
    @safe nothrow pure:

    // A template and the arguments in the source. More than one request can
    // be for one instance, because of default arguments and conversions.
    private static struct Request {
        private Meaning _symbol;
        private uint _firstArgument;
        private uint _numArguments;
        // None until the template is chosen.
        private InstanceIndex _instance;
    }

    private Column!(Instance, InstanceIndex) _items;
    private Column!Meaning _slots;
    private Column!(Mixin, MixinIndex) _mixins;
    private Column!(Request, RequestIndex) _requests;
    // The arguments of the requests.
    private Column!Meaning _arguments;
    private HashIndex!RequestIndex _index;
    // One request for each symbol of the first `_numIndexed` requests.
    private HashIndex!RequestIndex _symbols;
    private uint _numIndexed;

    @disable this(this);
    // Such an object would have no table.
    @disable this();

    // `numExpected` is an estimate of the number of instances.
    package this(in size_t numExpected) {
        enum slotsPerInstance = 4;
        enum argumentsPerRequest = 2;

        _items = typeof(_items)(numExpected);
        _slots = Column!Meaning(slotsPerInstance * numExpected);
        _requests = typeof(_requests)(numExpected);
        _arguments = Column!Meaning(argumentsPerRequest * numExpected);
        _index = HashIndex!RequestIndex(numExpected);
        // Most programs do not use it.
        _symbols = HashIndex!RequestIndex(/*numExpected*/ 1);
    }

    // The instance stays where it is only until a new one comes. It is one
    // read, so there is no call for it.
    pragma(inline, true)
    package ref const(Instance) instance(in InstanceIndex index) const return
        @nogc
    {
        return _items[index];
    }

    pragma(inline, true)
    package Origin originOf(in InstanceIndex index) const @nogc {
        return _items[index]._origin;
    }

    pragma(inline, true)
    package void setOrigin(in InstanceIndex index, in Origin origin) @nogc {
        _items[index]._origin = origin;
    }

    // The instance that is `depth` instances out of `instance`.
    package InstanceIndex outerOf(InstanceIndex instance, in uint depth) const
        @nogc
    {
        foreach (_; 0 .. depth)
            instance = _items[instance].outer;
        return instance;
    }

    // Adds `instance` with `numSlots` slots, which have no meaning.
    package InstanceIndex addInstance(
        Instance instance,
        in uint numSlots,
        in Origin origin,
    ) {
        instance._origin = origin;
        instance._firstSlot = _slots.length;
        instance._numSlots = numSlots;
        const index = _items.put(instance);
        addSlots(numSlots);
        return index;
    }

    private void addSlots(in uint numSlots) {
        // Most blocks have few slots: a call to copy an array costs more.
        foreach (ref slot; _slots.addUnset(numSlots))
            slot = Meaning.unset;
    }

    package MixinIndex addMixin(in Mixin mixin_) {
        return _mixins.put(mixin_);
    }

    package bool hasMixins() const @nogc {
        return _mixins.length != 0;
    }

    package Mixin mixinOf(in InstanceIndex index) const @nogc {
        return _mixins[_items[index].mixin_];
    }

    // Whether a request asked for `symbol` with arguments.
    package bool isRequested(in Meaning symbol) {
        import snakebite.frontends.rules.hashindex: hashOf;

        RequestIndex find(in uint hash, in Meaning wanted) {
            return _symbols.find(
                hash,
                (in RequestIndex index) =>
                    _requests[index]._symbol == wanted && isUsable(index),
            );
        }

        // Few programs ask, so the requests from after the last question get
        // their entries now.
        for (; _numIndexed != _requests.length; ++_numIndexed) {
            const index = RequestIndex(_numIndexed);
            const own = _requests[index]._symbol;
            const hash = hashOf(own);
            if (isUsable(index) && find(hash, own).isNone)
                _symbols.add(hash, index);
        }
        return !find(hashOf(symbol), symbol).isNone;
    }

    // An active request detects recursion. A finished request can answer only
    // if it could read the declarations at its use.
    private bool isUsable(in RequestIndex index) const @nogc {
        const instance = instanceOf(index);
        return instance.isNone
            || _items[instance].result != Meaning.pendingSelection;
    }

    // Gives `index` `numSlots` slots, which are not less than it has.
    package void extend(in InstanceIndex index, in uint numSlots) {
        // `auto`: it gets the slots.
        auto instance = &_items[index];
        const numOld = instance._numSlots;
        if (numOld == numSlots)
            return;
        const first = instance._firstSlot;
        if (first + numOld != _slots.length) {
            // Another instance has the storage after the slots.
            instance._firstSlot = _slots.length;
            foreach (offset; 0 .. numOld)
                _slots.put(_slots[first + offset]);
        }
        instance._numSlots = numSlots;
        addSlots(numSlots - numOld);
    }

    // It is a few reads, so there is no call for it.
    pragma(inline, true)
    package Meaning meaningOf(in InstanceIndex index, in MemberSlot slot)
        const @nogc
    {
        return _slots[_items[index]._firstSlot + slot.value];
    }

    pragma(inline, true)
    package void bind(
        in InstanceIndex index,
        in MemberSlot slot,
        in Meaning meaning,
    ) @nogc {
        _slots[_items[index]._firstSlot + slot.value] = meaning;
    }

    // Says what the instance stands for.
    pragma(inline, true)
    package void finish(in InstanceIndex index, in Meaning result) @nogc {
        _items[index].result = result;
    }

    package static uint hashOf(in Meaning symbol, in Meaning[] arguments)
        @nogc
    {
        import snakebite.frontends.rules.hashindex: hashOf;

        // `auto`: each argument changes it.
        auto hash = hashOf(symbol);
        foreach (argument; arguments)
            hash = hashOf(argument, hash);
        return hash;
    }

    // The request for `symbol` with `arguments`, or none. `hash` is the one
    // that `hashOf` gives.
    package RequestIndex find(
        in uint hash,
        in Meaning symbol,
        in Meaning[] arguments,
    ) const @nogc {
        return _index.find(
            hash,
            (in RequestIndex index) {
                pragma(inline, true);
                return _requests[index]._symbol == symbol
                    && areSame(argumentsOf(index), arguments)
                    && isUsable(index);
            },
        );
    }

    // Whether `left` and `right` are equal. Most requests have one or two
    // arguments, which is too few for `==`: it calls a function of the C
    // library. `equal` of Phobos also costs more than this loop: 0.4 % more
    // instructions for a whole program with many templates.
    pragma(inline, true)
    private static bool areSame(in Meaning[] left, in Meaning[] right) @nogc {
        if (left.length != right.length)
            return false;
        foreach (i, item; left)
            if (item != right[i])
                return false;
        return true;
    }

    // Adds a request that `find` does not find.
    package RequestIndex addRequest(
        in uint hash,
        in Meaning symbol,
        scope const Meaning[] arguments,
        in InstanceIndex instance = InstanceIndex.init,
    ) {
        const first = _arguments.length;
        // As for the slots.
        foreach (i, ref item; _arguments.addUnset(arguments.length))
            item = arguments[i];
        const index = _requests.put(
            Request(symbol, first, cast(uint) arguments.length, instance),
        );
        _index.add(hash, index);
        return index;
    }

    // Says which instance the request is for.
    package void answer(in RequestIndex index, in InstanceIndex instance)
        @nogc
    {
        _requests[index]._instance = instance;
        if (_items[instance]._request.isNone)
            _items[instance]._request = index;
    }

    // The arguments in the source that made the instance. D keeps those of the
    // first request.
    package const(Meaning)[] givenTo(in InstanceIndex index) const @nogc
        return
    {
        const request = _items[index]._request;
        return request.isNone ? null : argumentsOf(request);
    }

    // The instance that the request is for, or none when the template is not
    // chosen yet.
    pragma(inline, true)
    package InstanceIndex instanceOf(in RequestIndex index) const @nogc {
        return _requests[index]._instance;
    }

    // The arguments stay where they are only until a new request comes.
    package const(Meaning)[] argumentsOf(in RequestIndex index) const @nogc
        return
    {
        const request = _requests[index];
        return _arguments.items[request._firstArgument
            .. request._firstArgument + request._numArguments];
    }
}
