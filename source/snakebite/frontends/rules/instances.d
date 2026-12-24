module snakebite.frontends.rules.instances;


private:


import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbertable: mixed;


// A template with arguments, or one use of a function literal. It has no copy
// of the nodes of the template: a slot for each name that the template
// declares says what the name means here.
package struct Instance {
    package uint module_;
    // The index in `Representation.templates`.
    package uint template_;
    // The instance around it, or `Instances.none`.
    package uint outer;
    // The first of its slots in `Instances.slots`.
    package uint firstSlot;
    // What the name of the template means in it.
    package Meaning symbol;
    // What the instance stands for: `Meaning.inProgress` until it is known.
    package Meaning result = Meaning.inProgress;
}


// The instances of a compile, and the requests that made them. A request that
// is the same as one before it finds the instance with one search.
package struct Instances {
    @safe nothrow pure:

    package enum uint none = uint.max;

    // A template and the arguments in the source. More than one request can
    // be for one instance, because of default arguments and conversions.
    private static struct Request {
        private Meaning symbol;
        private uint hash;
        private uint firstArgument;
        private uint numArguments;
        private uint instance;
    }

    @disable this(this);

    package Column!Instance items;
    package Column!Meaning slots;
    private Column!Request _requests;
    // The arguments of the requests.
    private Column!Meaning _arguments;
    // The index in `_requests` plus one, or 0 for a free slot.
    private uint[] _table;

    // A request that the search did not find.
    package static struct Missed {
        private uint hash;
    }

    // Such an object would have no table.
    @disable this();

    // `numExpected` is an estimate of the number of instances.
    package this(in size_t numExpected) {
        import std.math.algebraic: nextPow2;

        items = Column!Instance(numExpected);
        slots = Column!Meaning(4 * numExpected);
        _requests = Column!Request(numExpected);
        _arguments = Column!Meaning(2 * numExpected);
        _table = new uint[nextPow2(2 * numExpected)];
    }

    // The instance of `symbol` with `arguments`, or `none`; `missed` is then
    // what `add` needs.
    package uint find(
        in Meaning symbol, in Meaning[] arguments, out Missed missed,
    ) const @nogc {
        uint hash = symbol.number;
        foreach (argument; arguments)
            hash = mixed(hash, argument.number);
        const mask = _table.length - 1;
        size_t slot = hash & mask;
        while (_table[slot] != 0) {
            const request = _requests[_table[slot] - 1];
            if (request.hash == hash && request.symbol == symbol
                    && argumentsOf(request) == arguments)
                return request.instance;
            slot = (slot + 1) & mask;
        }
        missed = Missed(hash);
        return none;
    }

    // Adds the request that `missed` is for. Returns its number.
    package uint add(
        in Missed missed, in Meaning symbol, in Meaning[] arguments,
        in uint instance,
    ) {
        const first = _arguments.length;
        foreach (argument; arguments)
            _arguments.put(argument);
        const number = _requests.put(Request(symbol, missed.hash, first,
            cast(uint) arguments.length, instance));
        if (2 * _requests.length > _table.length)
            _table = new uint[2 * _table.length];
        else {
            put(number);
            return number;
        }
        foreach (index; 0 .. _requests.length)
            put(index);
        return number;
    }

    private void put(in uint request) @nogc {
        const mask = _table.length - 1;
        size_t slot = _requests[request].hash & mask;
        while (_table[slot] != 0)
            slot = (slot + 1) & mask;
        _table[slot] = request + 1;
    }

    // Says which instance the request with the number `request` is for.
    package void answer(in uint request, in uint instance) @nogc {
        _requests[request].instance = instance;
    }

    package const(Meaning)[] argumentsOf(in uint request) const @nogc {
        return argumentsOf(_requests[request]);
    }

    private const(Meaning)[] argumentsOf(in Request request) const @nogc {
        return _arguments.items[request.firstArgument
            .. request.firstArgument + request.numArguments];
    }

    // Gives `instance` the slots from its slot `numKept` to `numSlots`, with
    // no meaning.
    package void extend(
        in uint instance, in uint numKept, in uint numSlots,
    ) {
        if (numKept == numSlots)
            return;
        auto item = &items[instance];
        if (item.firstSlot + numKept != slots.length) {
            // Another instance has the storage after the slots.
            const first = slots.length;
            foreach (slot; 0 .. numKept)
                slots.put(slots[item.firstSlot + slot]);
            item.firstSlot = first;
        }
        foreach (_; numKept .. numSlots)
            slots.put(Meaning.unset);
    }
}
