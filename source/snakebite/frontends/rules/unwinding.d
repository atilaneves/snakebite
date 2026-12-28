module snakebite.frontends.rules.unwinding;


// The code that runs when control leaves a scope before its end: when an
// exception passes, and when a `return` or a jump goes through a scope guard or
// a `finally`.
//
// The VM knows from a range of instructions which cleanup an exception runs, so
// a program pays nothing for one that does not come. The destructor of a value
// runs the code that a path with no exception has for it. When no such path
// destroys the value, the function has a copy of the destructor at its end. The
// statement of a guard is read one time: each path to it is a jump, and after
// it the code goes on in the way that the path asked for.
private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.failure.report: internalFailure;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.functions: Finding;
import snakebite.frontends.rules.jumps: jumpOn;
import snakebite.frontends.rules.lifetimes: destroy, Live, StoredValue;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.rules.reading: FieldsSet;
import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbers: MemberSlot, NodeIndex;
import snakebite.frontends.syntax.representation: ScopeGuard;
import snakebite.language.control.protection: CodeRange;
import snakebite.native.value: TypeFacts;
import std.sumtype: match, SumType;
import std.typecons: Flag, Nullable;


// A control transfer to another statement of the function.
package struct Jump {
    package enum Kind : ubyte {
        break_,
        continue_,
        // A `goto` whose label comes before it, and one whose label comes after
        // it.
        backward,
        forward,
        gotoCase,
        gotoNextCase,
        gotoDefault,
    }

    package Kind kind;
    // Where the jump goes, a number in a column of `Elaboration`: in `targets`
    // for a `break` or a `continue`, in `labels`, in `gotos`, in `caseJumps`
    // for `gotoCase`, and in `switches` for the last two.
    package uint target;
}


// The control transfer to the caller.
private struct Return {
}


package alias ControlTransfer = SumType!(Return, Jump);
package enum returning = ControlTransfer(Return.init);


// What the names of a `static foreach` meant for the element that has a guard:
// the next element gives them another meaning before the guard is read.
package struct ElementNames {
    private Scope _source;
    private uint _firstSlot;
    private Meaning[] _meanings;

    // The names of the slots from `firstSlot` to `endSlot` of `source`, now.
    package static ElementNames of(Lookup)(
        ref const Elaboration!Lookup elaboration,
        in Scope source,
        in uint firstSlot,
        in uint endSlot,
    ) {
        // `auto`: the result keeps it.
        auto meanings = new Meaning[endSlot - firstSlot];
        foreach (i, ref meaning; meanings)
            meaning = elaboration
                .meaningIn(source, MemberSlot(firstSlot + cast(uint) i));
        return ElementNames(source, firstSlot, meanings);
    }

    // The names mean this, and what they meant until now is here instead.
    private void exchange(Lookup)(ref Elaboration!Lookup elaboration) {
        foreach (i, ref meaning; _meanings) {
            const slot = MemberSlot(_firstSlot + cast(uint) i);
            const now = elaboration.meaningIn(_source, slot);
            elaboration.bind(_source, slot, meaning);
            meaning = now;
        }
    }
}


// A `finally` or a scope guard whose scope is being read. `synchronized` has
// one too, whose statement is a call of druntime.
package struct OpenGuard {
    // The statement that runs, and where its names have their meaning.
    package Scope source;
    package NodeIndex statement;
    // When it runs. A `finally` is one that runs at each exit.
    package ScopeGuard kind;
    // Whether D read the statement before the scope, as it does for a scope
    // guard but not for a `finally`.
    package bool isRead;
    // The fields that the constructor gave a value before a scope guard.
    package FieldsSet fieldsSet;
    // Whether a statement comes after it in its scope. Without one, dmd drops
    // the guard for a failure.
    package bool hasRest;
    // Where the code of a `synchronized` has the address of its critical
    // section. Null for the other ones.
    package Nullable!size_t section;
    // Of each `static foreach` around the guard that is in the same scope, the
    // innermost first.
    package ElementNames[] names;
    // The frame slot for where control goes after the statement: 0 when
    // control got to the end of the scope, or else one more than the position
    // of the control transfer in `_transfers`.
    package size_t selector;
    // The jumps to the statement.
    package CodeWriter.PendingJumps jumps;
    // The control transfers that go through the statement.
    private ControlTransfer[] _transfers;
    // For a `scope(success)` with a label: the frame slot, one byte, that says
    // whether an exception left the scope. dmd writes `false` to it before the
    // labels (`scopeCode` in `statementsem.d`), so a `goto` to one of them
    // skips that, and the value of an earlier run of the scope stays. Null for
    // the other ones: with no label, each normal end of the scope finds
    // `false`.
    package Nullable!size_t isThrown;

    package enum size_t atEnd = 0;

    package bool hasTransfers() const @safe @nogc nothrow pure {
        return _transfers.length != 0;
    }

    // Returns the value of the selector for `transfer`.
    private size_t add(in ControlTransfer transfer) @safe nothrow pure {
        import std.algorithm.searching: countUntil;

        const known = _transfers.countUntil(transfer);
        if (known != -1)
            return selectorOf(known);
        _transfers ~= transfer;
        return selectorOf(_transfers.length - 1);
    }

    private static size_t selectorOf(in size_t position)
        @safe @nogc nothrow pure
    {
        return position + 1;
    }
}


// What an exception runs is the end of a value, whose code comes later.
private struct ValueEnd {
    private StoredValue value;
}


// What an exception runs is this code, and then the exception goes on.
private struct Cleanup {
    private CodeRange code;
}


// What an exception runs is the code from the instruction `first` on, which
// gets the exception in the frame at `exception`.
private struct Catch {
    private size_t first;
    private size_t exception;
    // Whether it is in the postblit of a struct, which is a function of its own
    // for dmd: what dmd says of the function around it does not count.
    private bool isInPostblit;
}


private alias Action = SumType!(ValueEnd, Cleanup, Catch);


// An exception that passes the instructions in `code` runs an action.
private struct Handler {
    private CodeRange code;
    // The number in `Unwinding._actions`. A way out of a scope makes two
    // handlers of one, with the same action.
    private uint action;
}


// The instructions that write a way out from the end of the value `live` on:
// an exception there does not end the value again.
private struct Hole {
    private uint live;
    private CodeRange code;
    // The part of it that ends the value, or null when another part of the
    // function has that code already.
    private Nullable!Ending ending;
}


// Code that destroys a value, and whether it can throw.
private struct Ending {
    private CodeRange code;
    private Finding throwing;
}


// The state of a reading for the exceptions. Most functions have none. One
// function after the other uses the storage of its columns.
package struct Unwinding {
    // The guards that are open, the innermost last.
    private Column!OpenGuard _guards;
    // An exception runs the innermost first.
    private Column!Handler _handlers;
    private Column!Action _actions;
    private Column!Hole _holes;
    // How many of the holes have an end.
    private uint _numClosed;
    // Whether the function has a `catch` for dmd.
    package bool hasCatch;
    // Whether the position is in a statement that runs at each end of a scope:
    // D permits no `return` there.
    package bool isInCleanup;
    // Whether dmd ends the program at a place that control can get to, if the
    // function has no unwind tables.
    package bool hasTrap;
    // Where the result of the function waits for the guards, or null.
    private Nullable!Result _result;

    private static struct Result {
        private size_t place;
        private size_t width;
    }

    // Makes this the state of another function.
    package void clear() @safe @nogc nothrow pure {
        _guards.truncate(0);
        _handlers.truncate(0);
        _actions.truncate(0);
        _holes.truncate(0);
        _numClosed = 0;
        hasCatch = isInCleanup = hasTrap = false;
        _result.nullify;
    }

    // Opens `guard` and returns its number.
    package uint open(OpenGuard guard) @safe nothrow pure {
        return _guards.put(guard);
    }

    // Whether the function had a guard up to now.
    package bool hasGuards() const @safe @nogc nothrow pure {
        return _guards.length != 0;
    }

    package ref OpenGuard guard(in uint number) return
        @safe @nogc nothrow pure
    {
        return _guards[number];
    }

    // The guards as they are now. A read of code that is taken back changes
    // them. Few functions have a guard, so the code of this stays out of the
    // callers, and that of `restoreGuards` too.
    pragma(inline, false)
    package OpenGuard[] savedGuards() @safe nothrow pure {
        return _guards.length == 0 ? null : _guards.items.dup;
    }

    pragma(inline, false)
    package void restoreGuards(OpenGuard[] saved) @safe @nogc nothrow pure {
        _guards.truncate(saved.length);
        _guards.items[] = saved[];
    }

    // A statement comes in the innermost scope.
    package void noteRest() @safe @nogc nothrow pure {
        if (_guards.length == 0 || _guards.items[$ - 1].hasRest)
            return;
        _guards.items[$ - 1].hasRest = true;
        hasCatch = true;
    }

    // Takes back what is for the instructions from `position` on.
    package void discardSince(in size_t position) @safe @nogc nothrow pure {
        import std.algorithm.comparison: min;

        while (_handlers.length != 0
                && _handlers.items[$ - 1].code.first >= position)
            _handlers.takeLast;
        while (_holes.length != 0
                && _holes.items[$ - 1].code.first >= position)
            _holes.takeLast;
        _numClosed = min(_numClosed, _holes.length);
    }

    package uint numHandlers() const @safe @nogc nothrow pure {
        return _handlers.length;
    }

    // Takes back the handlers after the first `num`.
    package void truncateHandlers(in uint num) @safe @nogc nothrow pure {
        _handlers.truncate(num);
    }

    // A way out that ends the value `live` starts at `position`.
    private void startHole(in uint live, in size_t position)
        @safe nothrow pure
    {
        _holes.put(Hole(live, CodeRange(position, position)));
    }

    // The code that destroys the value `live` on a way out, or null.
    private Nullable!Ending endingOf(in uint live) const
        @safe @nogc nothrow pure
    {
        foreach (hole; _holes.items)
            if (hole.live == live && !hole.ending.isNull)
                return hole.ending;
        return Nullable!Ending.init;
    }

    // The code from the start of the last hole on ends its value. `throwing`
    // says if it can throw.
    private void addEnding(Reading)(ref Reading reading, in Finding throwing) {
        // `auto`: it gets the code.
        auto hole = &_holes.items[$ - 1];
        if (!endingOf(hole.live).isNull)
            return;
        const code = CodeRange(hole.code.first, reading.numInstructions);
        reading.endRange;
        hole.ending = Ending(code, throwing);
    }

    package void closeHoles(in size_t position) @safe @nogc nothrow pure {
        foreach (ref hole; _holes.items[_numClosed .. $])
            hole.code.end = position;
        _numClosed = _holes.length;
    }

    // The value `live` and those after it are no more.
    package void dropHoles(in uint live) @safe @nogc nothrow pure {
        import std.algorithm.mutation: remove;

        const numLeft = _holes.items.remove!(hole => hole.live >= live).length;
        _holes.truncate(numLeft);
        _numClosed = _holes.length;
    }

    // An exception in `code` runs `action`.
    private void protect(in CodeRange code, Action action) nothrow {
        if (!code.isEmpty)
            _handlers.put(Handler(code, _actions.put(action)));
    }

    // As above, but not in the holes of the value `live`, whose end the action
    // is. The holes go.
    private void protectLive(
        in uint live,
        in CodeRange code,
        Action action,
    ) nothrow {
        import snakebite.language.control.protection: eachOutside;
        import std.algorithm.iteration: filter, map;

        // Most functions have no way out before their end.
        if (_holes.length == 0)
            return protect(code, action);
        const number = _actions.put(action);
        code.eachOutside(
            _holes.items
                .filter!(hole => hole.live == live)
                .map!(hole => hole.code),
            (in CodeRange part) { _handlers.put(Handler(part, number)); },
        );
        dropHoles(live);
    }

    // `Reading.exchange` moved instructions from `start` on. `moved` gives the
    // new place of the start of a range from the old one of its first
    // instruction.
    package void move(Moved)(in size_t start, scope Moved moved) {
        CodeRange movedRange(in CodeRange code) {
            const first = moved(code.first);
            return CodeRange(first, first + code.length);
        }

        foreach (ref handler; _handlers.items)
            handler.code = movedRange(handler.code);
        foreach (ref action; _actions.items)
            action = action.match!(
                (ValueEnd end) => Action(end),
                (Cleanup cleanup) => Action(Cleanup(movedRange(cleanup.code))),
                (Catch catch_) {
                    // The code that a `catch` protects comes before it, so one
                    // at `start` is around the moved code: control still has
                    // to come to what is first there now.
                    if (catch_.first != start)
                        catch_.first = moved(catch_.first);
                    return Action(catch_);
                },
            );
    }

    // The scope of the guard `live`, the last value that the code has to end,
    // ends. An exception in `code`, the code of the scope, runs `write`, which
    // writes the statement. A caller of this function that has no other path to
    // the statement jumps over it.
    private void writeCleanup(Reading, Write)(
        ref Reading reading,
        in uint live,
        in CodeRange code,
        scope Write write,
    ) {
        const numBefore = numHandlers;
        const first = reading.numInstructions;
        protectLive(live, code, Action(Cleanup(CodeRange(first, first))));
        const numWithCleanup = numHandlers;
        const number = _actions.length - 1;
        write();
        if (reading.isInvalid || numBefore == numWithCleanup)
            return;
        writeEndsInside(reading, numWithCleanup);
        const last = reading.numInstructions;
        _actions[number] = Action(Cleanup(CodeRange(first, last)));
        reading.endRange;
    }

    // Writes the code of each end of a value for the handlers from `first` on,
    // as a part of a cleanup: the normal path jumps over it.
    private void writeEndsInside(Reading)(ref Reading reading, in uint first) {
        if (first == numHandlers)
            return;
        reading.writeAside(/*isReached*/ true, { writeEnds(reading, first); });
    }

    private void writeEnds(Reading)(ref Reading reading, in uint first) {
        // What these calls do for the attributes of the function counted
        // before.
        const findings = reading.findings;
        // No end of a value adds another handler.
        foreach (handler; _handlers.items[first .. $])
            _actions[handler.action] = _actions[handler.action].match!(
                (ValueEnd end) => Action(written(reading, end)),
                (other) => Action(other),
            );
        reading.findings = findings;
    }

    private static Cleanup written(Reading)(
        ref Reading reading,
        in ValueEnd end,
    ) {
        const first = reading.numInstructions;
        destroy(reading, end.value);
        const last = reading.numInstructions;
        reading.endRange;
        return Cleanup(CodeRange(first, last));
    }

    // The code of the function is complete. `runsCleanups` says if an exception
    // runs the cleanups of the function.
    package void finish(Reading)(ref Reading reading, in bool runsCleanups) {
        if (!runsCleanups)
            keepPostblits;
        if (numHandlers == 0)
            return;
        writeEnds(reading, /*first*/ 0);
        // `auto`: each handler gets it.
        auto throwable = reading.elaboration.throwableInfo;
        foreach (handler; _handlers.items)
            _actions[handler.action].match!(
                (in Cleanup cleanup) {
                    reading.addCleanup(throwable, handler.code, cleanup.code);
                },
                (in Catch catch_) {
                    reading.addCatch(
                        throwable,
                        handler.code,
                        catch_.first,
                        catch_.exception,
                    );
                },
                (in ValueEnd) {
                    internalFailure("the end of a value has no code");
                },
            );
    }

    // Takes back each handler but those that are in the postblit of a struct.
    private void keepPostblits() {
        import std.algorithm.mutation: remove;

        bool isOther(in Handler handler) {
            return _actions[handler.action].match!(
                (in Catch catch_) => !catch_.isInPostblit,
                (in _) => true,
            );
        }

        _handlers.truncate(_handlers.items.remove!isOther.length);
    }
}


// Calls `read`, which reads the statement of `guard`, with the names as they
// were where the guard is.
package Result withNamesOf(Reading, Result)(
    ref Reading reading,
    OpenGuard guard,
    scope Result delegate() read,
) {
    // The outer ones have the names of the inner ones too.
    foreach_reverse (ref names; guard.names)
        names.exchange(*reading.elaboration);
    const result = read();
    foreach (ref names; guard.names)
        names.exchange(*reading.elaboration);
    return result;
}


// Whether a `return` or a jump runs a guard of the kind `kind`.
private bool runsOnExit(in ScopeGuard kind) @safe @nogc nothrow pure {
    final switch (kind) with (ScopeGuard) {
        case exit, success:
            return true;
        case failure:
            return false;
    }
}


// Whether a `return` goes through the statement of a guard.
package bool returnsThroughGuard(Reading)(ref Reading reading) {
    if (!reading.hasUnwinding)
        return false;
    foreach (i; reading.firstLive .. reading.numLives) {
        const guard = reading.live(i).guard;
        if (!guard.isNull && runsOnExit(reading.guard(guard.get).kind))
            return true;
    }
    return false;
}


// Control goes out of each scope whose values to end have the numbers from
// `first` on, with `transfer`: the code ends them, the last one first. They
// stay for the code after it. False when a guard takes control: the code after
// its statement then does the rest, and when the program is not valid. If not,
// the caller writes the jump or the return, and then calls `endExit`.
pragma(inline, true)
package bool leave(Reading)(
    ref Reading reading,
    in uint first,
    in ControlTransfer transfer,
) {
    // Most exits have nothing to end.
    return reading.numLives == first || endValues(reading, first, transfer);
}


private bool endValues(Reading)(
    ref Reading reading,
    in uint first,
    in ControlTransfer transfer,
) {
    foreach_reverse (i; first .. reading.numLives) {
        if (reading.isInvalid)
            return false;
        const live = reading.live(i);
        if (live.state == Live.State.moved)
            continue;
        static if (Reading.hasCode)
            reading.unwinding.startHole(i, reading.numInstructions);
        if (live.guard.isNull) {
            if (live.isResult)
                continue;
            // The end of the scope says whether the destructor can throw.
            const throwing =
                reading.uncounted({ destroy(reading, live.value); });
            static if (Reading.hasCode)
                if (!reading.isInvalid)
                    reading.unwinding.addEnding(reading, throwing);
        } else if (runsOnExit(reading.guard(live.guard.get).kind)) {
            goThrough(reading, live.guard.get, transfer);
            endExit(reading);
            return false;
        }
    }
    return !reading.isInvalid;
}


// The code of a way out ends here.
pragma(inline, true)
package void endExit(Reading)(ref Reading reading) {
    if (reading.hasUnwinding)
        reading.unwinding.closeHoles(reading.numInstructions);
}


// Control goes to the statement of the guard with the number `guard` as a part
// of `transfer`.
package void goThrough(Reading)(
    ref Reading reading,
    in uint guard,
    in ControlTransfer transfer,
) {
    // `auto`: it gets the jump.
    auto open = &reading.guard(guard);
    reading.loadWord(open.selector, open.add(transfer));
    reading.addPending(open.jumps, reading.jump);
}


// After the statement of the guard with the number `guard`: each control
// transfer that goes through it goes on. `falls` says whether control can also
// get here from the end of the scope.
package void goOn(Reading)(ref Reading reading, in uint guard, in bool falls) {
    import snakebite.backends.bytecode.vm: Comparison, CompareKind;
    import snakebite.frontends.rules.value: Value;
    import snakebite.frontends.syntax.representation: BasicType;

    const open = reading.guard(guard);
    foreach (i, transfer; open._transfers) {
        const isLast = !falls && i + 1 == open._transfers.length;
        CodeWriter.PendingJumps toNext;
        if (!isLast) {
            const number =
                Value.ofConstant(OpenGuard.selectorOf(i), BasicType.ulong_);
            const branch = reading.branchOnComparison(
                Comparison.equal,
                CompareKind.unsigned,
                /*jumpWhen*/ false,
                open.selector,
                reading.constantOf(number),
                size_t.sizeof,
            );
            reading.addPending(toNext, branch);
        }
        transfer.match!(
            (in Return _) => returnResult(reading),
            (in Jump jump) => jumpOn(reading, jump),
        );
        reading.resolveHere(toNext);
    }
}


// The function returns the result that waits for the guards.
private void returnResult(Reading)(ref Reading reading) {
    if (!leave(reading, reading.firstLive, returning))
        return;
    const result = reading.unwinding._result;
    if (result.isNull)
        reading.returnVoid;
    else
        reading.returnLast(result.get.place, result.get.width);
    endExit(reading);
}


// Where the result of the function, with the layout `facts`, waits until the
// statements of the guards ran.
package size_t placeOfResult(Reading)(ref Reading reading, in TypeFacts facts) {
    const known = reading.unwinding._result;
    if (!known.isNull)
        return known.get.place;
    const place = reading.reserveTemporary(facts);
    reading.unwinding._result = Unwinding.Result(place, facts.size);
    return place;
}


// Whether the destructor of the value `live` can throw, or null when no way out
// has the code for it.
package Nullable!Finding throwingOfWayOut(Reading)(
    ref Reading reading,
    in uint live,
) {
    static if (Reading.hasCode)
        if (reading.hasUnwinding) {
            const ending = reading.unwinding.endingOf(live);
            if (!ending.isNull)
                return Nullable!Finding(ending.get.throwing);
        }
    return Nullable!Finding.init;
}


// Whether the code from an instruction to the position ends a value.
package alias IsEnding = Flag!"IsEnding";


// The value `live`, the last one that the code has to end, is no more. An
// exception in the code from its start to the instruction `end` ends it.
// `isEnding` is for the code from `end` on.
package void endProtection(Reading)(
    ref Reading reading,
    in uint live,
    in size_t end,
    in IsEnding isEnding,
) {
    static if (Reading.hasCode) {
        const ended = reading.live(live);
        const ending = reading.unwinding.endingOf(live);
        const action = !ending.isNull
            ? Action(Cleanup(ending.get.code))
            : endOf(reading, ended.value, end, isEnding);
        reading.unwinding.protectLive(
            live,
            CodeRange(ended.firstProtected.get, end),
            action,
        );
    }
    reading.dropLives(live);
}


// What an exception runs to end `value`. `isEnding` is for the code from `end`
// on.
private Action endOf(Reading)(
    ref Reading reading,
    in StoredValue value,
    in size_t end,
    in IsEnding isEnding,
) {
    if (!isEnding)
        return Action(ValueEnd(value));
    const code = CodeRange(end, reading.numInstructions);
    reading.endRange;
    return Action(Cleanup(code));
}


// As above, for a value or a guard that has nothing to do for an exception.
package void dropLast(Reading)(ref Reading reading, in uint live) {
    if (reading.hasUnwinding)
        reading.unwinding.dropHoles(live);
    reading.dropLives(live);
}


// An exception in the code from the first protected instruction of `live`, a
// value that a full expression made, to the instruction `end` ends the value.
// `isEnding` is for the code from `end` on.
package void protectTemporary(Reading)(
    ref Reading reading,
    in Live live,
    in size_t end,
    in IsEnding isEnding,
) {
    if (live.firstProtected.isNull)
        return;
    reading.unwinding.protect(
        CodeRange(live.firstProtected.get, end),
        endOf(reading, live.value, end, isEnding),
    );
}


// As above, for a value that is made in an arm of a `?:`. An exception up to
// the instruction `end` runs the code from the instruction `first` on.
package void protectInArm(Reading)(
    ref Reading reading,
    in Live live,
    in size_t end,
    in size_t first,
) {
    const cleanup = CodeRange(first, reading.numInstructions);
    reading.endValue(live.endFlag.get);
    if (!live.firstProtected.isNull)
        reading.unwinding.protect(
            CodeRange(live.firstProtected.get, end),
            Action(Cleanup(cleanup)),
        );
}


// The scope of the guard `live`, the last value that the code has to end, ends
// at the instruction `end`: see `Unwinding.writeCleanup`.
package void writeCleanup(Reading, Write)(
    ref Reading reading,
    in uint live,
    in size_t end,
    scope Write write,
) {
    static if (Reading.hasCode) {
        const code = CodeRange(reading.live(live).firstProtected.get, end);
        reading.dropLives(live);
        reading.unwinding.writeCleanup(reading, live, code, write);
    } else {
        dropLast(reading, live);
        write();
    }
}


// As above, for a `catch` that dmd makes: it gets the exception and throws it
// again at the end of its code. `write` says if control gets there.
package void writeCatch(Reading, Write)(
    ref Reading reading,
    in uint live,
    in size_t end,
    scope Write write,
) {
    const exception = reading.reserveTemporary(TypeFacts.pointer);
    static if (Reading.hasCode) {
        const code = CodeRange(reading.live(live).firstProtected.get, end);
        const catch_ = Catch(reading.numInstructions, exception);
        reading.unwinding.protectLive(live, code, Action(catch_));
    }
    dropLast(reading, live);
    if (write())
        reading.throwObject(exception);
}


// An exception from the instruction `first` on, in the postblits of the fields
// of a struct, runs `write`, and then goes on.
package void writePostblitCatch(Reading, Write)(
    ref Reading reading,
    in size_t first,
    scope Write write,
) {
    const end = reading.numInstructions;
    const exception = reading.reserveTemporary(TypeFacts.pointer);
    reading.unwinding.protect(
        CodeRange(first, end),
        Action(Catch(end, exception, isInPostblit: true)),
    );
    write();
    reading.throwObject(exception);
}
