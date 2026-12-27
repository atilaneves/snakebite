module snakebite.backends.bytecode.positions;


// Finds the storage of a variable by its name in a run while the program
// compiles. dmd keeps the variable, and not an address, in a pointer that the
// program takes with `&v` and in a `ref` to a full variable. Such a pointer has
// a handle in a run: a word with the number of the variable. The position of a
// variable is its storage in the last call that made one.
private:


import snakebite.backends.bytecode.homes: Home;


// The first bit of a word that is a handle. No address of a process has it.
private enum size_t handleBit = size_t(1) << 63;


// The bit of a handle that has the address of the value that a function is
// called on. dmd has a reference to the value for the address of `this`, and
// not to the variable that has the value. No address of a process has this bit.
private enum size_t objectBit = size_t(1) << 62;


// A handle of no variable. dmd refuses each use of it.
package enum size_t noVariable = size_t.max;


// Says that the array of a variable is always where the frame has the variable.
package enum size_t noHome = size_t.max;


package bool isHandle(in size_t word) @safe @nogc nothrow pure {
    return (word & handleBit) != 0;
}


// Whether `word` is the address that a function took of its `this`.
package bool isObject(in size_t word) @safe @nogc nothrow pure {
    enum bits = handleBit | objectBit;
    return (word & bits) == bits && word != noVariable;
}


// The word for the address of the `this` that is at `address`.
package size_t objectAt(in size_t address) @safe @nogc nothrow pure {
    return handleBit | objectBit | address;
}


// The address that `word`, a handle that names no variable, has, or null.
//
// Not inline: the hot path would load the masks for each address.
pragma(inline, false)
private const(ubyte)* addressWithoutVariable(in size_t word)
    @trusted @nogc nothrow pure
{
    return word == noVariable
        ? null
        : cast(const(ubyte)*) (word & ~(handleBit | objectBit));
}


package size_t handleOf(in uint variable) @safe @nogc nothrow pure {
    return handleBit | variable;
}


// The positions of the variables that the functions of a compile take by their
// names.
package struct Positions {
    private struct Position {
        // Where the frame of the call has the variable, or null for none. A
        // `ref` parameter has the word of its argument there.
        private const(ubyte)* address;
        private const(ubyte)* frame;
        private bool hasValue;
        // Whether a `ref` parameter is the variable of an earlier call of the
        // same function.
        private bool isAlias;
    }

    private struct Variable {
        // What the owner of the variable is known by.
        private const(void)* function_;
        private bool isReference;
        // Where a frame of that function has the variable.
        private size_t offset;
        // Where such a frame has the home of the variable, or `noHome`.
        private size_t home;
        private Position position;

        // Where the value of the variable is that has the position `position`.
        private const(ubyte)* arrayOf(in Position position) const
            @nogc nothrow
        {
            return home == noHome
                ? position.address
                : homeIn(position).place;
        }

        private Home* homeIn(in Position position) const @nogc nothrow {
            const frame = position.address - offset;
            return cast(Home*) (frame + home);
        }
    }

    // What a call that runs replaced.
    private struct Saved {
        private uint variable;
        private const(ubyte)* frame;
        private Position position;
    }

    private Variable[] _variables;
    private Saved[] _saved;
    private size_t _numSaved;

    // Gives a new variable of `function_` a number. The parameters are fields
    // of `Variable`.
    package uint add(
        const(void)* function_,
        in bool isReference,
        in size_t offset,
        in size_t home,
    ) {
        _variables ~= Variable(function_, isReference, offset, home);
        return cast(uint) (_variables.length - 1);
    }

    // Whether a call that runs, or that ended, gave a variable a position.
    pragma(inline, true)
    package bool hasSaved() const @safe @nogc nothrow pure {
        return _numSaved != 0;
    }

    // The call of `frame` runs, and each call after it has ended: their
    // variables get back the positions that they had.
    pragma(inline, true)
    package void endAfter(const(ubyte)* frame) @nogc nothrow {
        while (_numSaved != 0 && _saved[_numSaved - 1].frame > frame) {
            const saved = _saved[--_numSaved];
            _variables[saved.variable].position = saved.position;
        }
    }

    // Gives `variable` a new position, with no value, in the call of `frame`.
    package void enter(in uint variable, const(ubyte)* frame) nothrow {
        // `auto`: it gets the position.
        auto place = &_variables[variable].position;
        if (place.frame !is frame) {
            save(Saved(variable, frame, *place));
            place.frame = frame;
            place.address = frame + _variables[variable].offset;
        }
        place.hasValue = false;
        place.isAlias = false;
    }

    private void save(in Saved saved) nothrow {
        if (_numSaved == _saved.length) {
            enum firstCapacity = 64;
            _saved.length = _numSaved == 0 ? firstCapacity : 2 * _numSaved;
        }
        _saved[_numSaved++] = saved;
    }

    // The position that `variable` has now gets its value.
    package void setValue(in uint variable) @nogc nothrow {
        _variables[variable].position.hasValue = true;
    }

    // Whether `argument`, the word that a call gives a `ref` parameter, is a
    // variable of the function `callee`, which the call is of.
    package bool isOwn(in size_t argument, const(void)* callee) const
        @nogc nothrow
    {
        // `noVariable` has the bit too.
        return argument.isHandle && (argument & objectBit) == 0
            && _variables[numberOf(argument)].function_ is callee;
    }

    // Whether the variable that `argument` names has a position in the call of
    // `frame`.
    package bool isIn(in size_t argument, const(ubyte)* frame) const
        @nogc nothrow
    {
        return _variables[numberOf(argument)].position.frame is frame;
    }

    // The word for a `ref` parameter of a new call, of `frame`, whose argument
    // is the variable `argument` of the same function. dmd lets the parameter
    // have the position that the variable had, and the variable gets a new one.
    // `isAlias` tells whether the parameter is the variable itself.
    package size_t aliased(
        in size_t argument,
        const(ubyte)* frame,
        out bool isAlias,
    ) nothrow {
        const number = numberOf(argument);
        const old = _variables[number].position;
        enter(number, frame);
        if (old.address is null || !old.hasValue || old.frame is frame)
            return noVariable;
        if (!_variables[number].isReference) {
            isAlias = true;
            return cast(size_t) _variables[number].arrayOf(old);
        }
        isAlias = old.isAlias;
        return *cast(const(size_t)*) old.address;
    }

    // The `ref` parameter `variable` is a variable of an earlier call.
    package void setAlias(in uint variable) @nogc nothrow {
        _variables[variable].position.isAlias = true;
    }

    // The word for a `ref` to what the `ref` parameter `variable` refers to,
    // which has the word `word`.
    package size_t referenceTo(in uint variable, in size_t word) const
        @nogc nothrow
    {
        return !word.isHandle && _variables[variable].position.isAlias
            ? handleOf(variable)
            : word;
    }

    // The address of the value of the variable that `handle` names, or null
    // when dmd cannot read it.
    package const(ubyte)* addressOf(in size_t handle) const @nogc nothrow {
        // Not `auto`, which is `const` here: a `ref` can name another variable.
        size_t word = handle;
        while (word.isHandle) {
            // One test, because this is the hot path. `noVariable` has the bit
            // too.
            if (word & objectBit)
                return addressWithoutVariable(word);
            const variable = &_variables[numberOf(word)];
            if (variable.position.address is null
                    || !variable.position.hasValue)
                return null;
            if (!variable.isReference)
                return variable.arrayOf(variable.position);
            word = *cast(const(size_t)*) variable.position.address;
        }
        return cast(const(ubyte)*) word;
    }

    // Whether `word`, or the `ref` parameter that it names, refers to the
    // `this` of a function.
    package bool isOfObject(in size_t word) const @nogc nothrow {
        // Not `auto`: as above.
        size_t next = word;
        while (next.isHandle && next != noVariable && !next.isObject) {
            const variable = &_variables[numberOf(next)];
            if (variable.position.address is null || !variable.isReference)
                return false;
            next = *cast(const(size_t)*) variable.position.address;
        }
        return next.isObject;
    }

    // The home of the variable that `handle` names, or null when it has none or
    // when dmd cannot read it.
    package Home* homeOf(in size_t handle) const @nogc nothrow {
        // Not `auto`: as above.
        size_t word = handle;
        while (word.isHandle && word != noVariable && !word.isObject) {
            const variable = &_variables[numberOf(word)];
            if (variable.position.address is null)
                return null;
            if (!variable.isReference)
                return variable.home == noHome
                    ? null
                    : variable.homeIn(variable.position);
            word = *cast(const(size_t)*) variable.position.address;
        }
        return null;
    }

    // Whether dmd refuses to return the pointer `handle` from the call of
    // `frame`: it names a variable of that call, or one that no call has.
    package bool isLeaving(in size_t handle, const(ubyte)* frame) const
        @nogc nothrow
    {
        // Not `auto`: as above.
        size_t word = handle;
        while (word.isHandle) {
            if (word == noVariable)
                return true;
            // The caller of the function can have the value.
            if (word.isObject)
                return false;
            const variable = &_variables[numberOf(word)];
            const position = variable.position;
            if (position.address is null)
                return true;
            if (!variable.isReference)
                return position.frame is frame;
            word = *cast(const(size_t)*) position.address;
        }
        return false;
    }

    private static uint numberOf(in size_t handle) @safe @nogc nothrow pure {
        return cast(uint) handle;
    }
}
