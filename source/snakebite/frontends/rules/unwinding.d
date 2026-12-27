module snakebite.frontends.rules.unwinding;


// The code that runs when control leaves a scope before its end: when an
// exception passes, and when a `return`, a `break` or a `continue` goes through
// a scope guard or a `finally`.
//
// The VM knows from a range of instructions which cleanup an exception runs, so
// a program pays nothing for one that does not come. The destructor of a value
// has its own copy for that at the end of the function. The statement of a
// guard is read one time: each path to it is a jump, and after it the code goes
// on in the way that the path asked for.
private:


import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.lifetimes: destroy, Live, StoredValue;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.syntax.numbers: MemberSlot, NodeIndex;
import snakebite.native.value: TypeFacts;
import std.algorithm.iteration: filter;
import std.array: array;
import std.typecons: Nullable;


// A way out of a scope that is not the end of it. The code writes the number of
// one to `OpenGuard.selector`.
package enum Exit : ubyte {
    // Control gets to the end of the scope.
    none,
    return_,
    break_,
    continue_,
}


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


// A `finally` or a scope guard whose scope is being read.
package struct OpenGuard {
    // The statement that runs, and where its names have their meaning.
    package Scope source;
    package NodeIndex statement;
    // Whether D read the statement before the scope, as it does for a scope
    // guard but not for a `finally`.
    package bool isRead;
    // Whether a statement comes after it in its scope. Without one, dmd drops
    // the guard for a failure.
    package bool hasRest;
    // Of each `static foreach` around the guard that is in the same scope, the
    // innermost first.
    package ElementNames[] names;
    // The frame slot for the way that control goes after the statement.
    package size_t selector;
    // The jumps to the statement.
    package CodeWriter.PendingJumps jumps;
    // The ways out that go through the statement: a bit for each `Exit`.
    private ubyte _exits;

    package bool hasExits() const @safe @nogc nothrow pure {
        return _exits != 0;
    }

    package bool has(in Exit exit) const @safe @nogc nothrow pure {
        return (_exits >> exit & 1) != 0;
    }

    private void add(in Exit exit) @safe @nogc nothrow pure {
        _exits |= 1 << exit;
    }
}


// What an exception runs when it passes the instructions from `first` to `end`.
private struct Handler {
    private enum Kind : ubyte {
        // The end of `value`, whose code is written later.
        end,
        // The code from `code` to `codeEnd`.
        cleanup,
        // The code from `code` on, which gets the exception at `exception`.
        catch_,
        // As above, in the postblit of a struct, which is a function of its own
        // for dmd: what dmd says of the function around it does not count.
        catchInPostblit,
    }

    private Kind kind;
    private size_t first;
    private size_t end;
    private StoredValue value;
    private size_t code;
    private size_t codeEnd;
    private size_t exception;

    private bool hasCode() const @safe @nogc nothrow pure {
        // The first instruction is never the code of a handler.
        return code != 0;
    }
}


// The instructions that write a way out from the end of the value `live` on:
// an exception there does not end the value again.
private struct Hole {
    private uint live;
    private size_t first;
    private size_t end;
}


// The state of a reading for the exceptions. Most functions have none.
package struct Unwinding {
    // The guards that are open, the innermost last.
    package OpenGuard[] guards;
    // An exception runs the innermost first.
    private Handler[] _handlers;
    private Hole[] _holes;
    // How many of the holes have an end.
    private size_t _numClosed;
    // Whether the function has a `catch` for dmd.
    package bool hasCatch;
    // Whether the position is in a statement that runs at each end of a scope:
    // D permits no `return` there.
    package bool isInCleanup;
    // Whether the position is in the statement of a guard for a failure.
    package bool isInFailure;
    // Where the result of the function waits for the guards, or null.
    package Nullable!Result result;

    package static struct Result {
        package size_t place;
        package size_t width;
    }

    // A statement comes in the innermost scope.
    package void noteRest() @safe @nogc nothrow pure {
        if (guards.length == 0 || guards[$ - 1].hasRest)
            return;
        guards[$ - 1].hasRest = true;
        hasCatch = true;
    }

    // Takes back what is for the instructions from `position` on.
    package void discardSince(in size_t position) @safe @nogc nothrow pure {
        while (_handlers.length != 0 && _handlers[$ - 1].first >= position)
            _handlers = _handlers[0 .. $ - 1];
        while (_holes.length != 0 && _holes[$ - 1].first >= position)
            _holes = _holes[0 .. $ - 1];
        if (_numClosed > _holes.length)
            _numClosed = _holes.length;
    }

    package size_t numHandlers() const @safe @nogc nothrow pure {
        return _handlers.length;
    }

    private void startHole(in uint live, in size_t position)
        @safe nothrow pure
    {
        _holes ~= Hole(live, position);
    }

    package void closeHoles(in size_t position) @safe @nogc nothrow pure {
        foreach (ref hole; _holes[_numClosed .. $])
            hole.end = position;
        _numClosed = _holes.length;
    }

    // Adds `handler` for each part of its instructions that is in no hole of
    // the value `live`. The holes of that value and of those after it go.
    private void add(Handler handler, in uint live) @safe nothrow pure {
        const end = handler.end;
        foreach (hole; _holes) {
            if (hole.live != live)
                continue;
            handler.end = hole.first;
            addOne(handler);
            handler.first = hole.end;
        }
        handler.end = end;
        addOne(handler);
        dropHoles(live);
    }

    // The value `live` and those after it are no more.
    package void dropHoles(in uint live) @safe nothrow pure {
        if (_holes.length == 0)
            return;
        _holes = _holes.filter!(hole => hole.live < live).array;
        _numClosed = _holes.length;
    }

    private void addOne(in Handler handler) @safe nothrow pure {
        if (handler.first < handler.end)
            _handlers ~= handler;
    }

    // Takes back the handlers after the first `num`.
    package void truncateHandlers(in size_t num) @safe @nogc nothrow pure {
        _handlers = _handlers[0 .. num];
    }

    // `Reading.exchange` moved instructions. `moved` gives the new place of the
    // start of a range from the old one of its first instruction.
    package void moveHandlers(Moved)(scope Moved moved) {
        foreach (ref handler; _handlers) {
            const numInstructions = handler.end - handler.first;
            const toCode = handler.code - handler.first;
            handler.first = moved(handler.first);
            handler.end = handler.first + numInstructions;
            // An expression has the code of a handler in the same part.
            if (handler.hasCode)
                handler.code = handler.first + toCode;
        }
    }
}


// Calls `read`, which reads the statement of `guard`, with the names as they were
// where the guard is.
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


// Whether a `return` goes through the statement of a guard.
package bool returnsThroughGuard(Reading)(ref Reading reading) {
    if (!reading.hasUnwinding)
        return false;
    foreach (i; reading.firstLive .. reading.numLives)
        if (reading.live(i).kind == Live.Kind.finally_
                || reading.live(i).kind == Live.Kind.success)
            return true;
    return false;
}


// Control goes out of each scope whose values to end have the numbers from
// `first` on, in the way `exit`: the code ends them, the last one first. They
// stay for the code after it. False when a guard takes control: the code after
// its statement then does the rest, and when the program is not valid. If not,
// the caller writes the jump or the return, and then calls `endExit`.
pragma(inline, true)
package bool leave(Reading)(ref Reading reading, in uint first, in Exit exit) {
    // Most exits have nothing to end.
    return reading.numLives == first || endValues(reading, first, exit);
}


private bool endValues(Reading)(
    ref Reading reading,
    in uint first,
    in Exit exit,
) {
    foreach_reverse (i; first .. reading.numLives) {
        if (reading.isInvalid)
            return false;
        const live = reading.live(i);
        if (live.state == Live.State.moved)
            continue;
        static if (Reading.hasCode)
            reading.unwinding.startHole(i, reading.numInstructions);
        final switch (live.kind) with (Live.Kind) {
            case value:
                // The end of the scope says whether the destructor can throw.
                reading.uncounted({ destroy(reading, live.value); });
                break;
            case result, failure:
                break;
            case finally_, success:
                goThrough(reading, live.guard, exit);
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


// Control goes to the statement of the guard with the number `guard` on its way
// `exit`.
private void goThrough(Reading)(
    ref Reading reading,
    in size_t guard,
    in Exit exit,
) {
    // `auto`: it gets the jump.
    auto open = &reading.unwinding.guards[guard];
    open.add(exit);
    reading.loadWord(open.selector, exit);
    reading.addPending(open.jumps, reading.jump);
}


// Control goes out of the innermost loop in the way `exit`.
package void leaveLoop(Reading)(ref Reading reading, in Exit exit) {
    if (!leave(reading, reading.loop.get.firstLive, exit))
        return;
    const jump = reading.jump;
    if (exit == Exit.break_)
        reading.addPending(reading.loop.get.breaks, jump);
    else
        reading.addPending(reading.loop.get.continues, jump);
    endExit(reading);
}


// After the statement of the guard with the number `guard`: control goes on in
// each way that goes through it. `falls` says whether it can also get here with
// no way out of the scope.
package void goOn(Reading)(
    ref Reading reading,
    in size_t guard,
    in bool falls,
) {
    import snakebite.backends.bytecode.vm: Comparison, CompareKind;
    import snakebite.frontends.rules.value: Value;
    import snakebite.frontends.syntax.representation: BasicType;
    import std.traits: EnumMembers;

    const open = reading.unwinding.guards[guard];
    // `auto`: each way takes one of them.
    auto numLeft = 0;
    foreach (exit; [EnumMembers!Exit])
        numLeft += open.has(exit);
    numLeft += falls;
    foreach (exit; [EnumMembers!Exit]) {
        if (!open.has(exit))
            continue;
        CodeWriter.PendingJumps toNext;
        if (--numLeft != 0) {
            const number = Value.ofConstant(exit, BasicType.ulong_);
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
        if (exit == Exit.return_)
            returnResult(reading);
        else
            leaveLoop(reading, exit);
        reading.resolveHere(toNext);
    }
}


// The function returns the result that waits for the guards.
private void returnResult(Reading)(ref Reading reading) {
    if (!leave(reading, reading.firstLive, Exit.return_))
        return;
    const result = reading.unwinding.result;
    if (result.isNull)
        reading.returnVoid;
    else
        reading.returnLast(result.get.place, result.get.width);
    endExit(reading);
}


// Where the result of the function, with the layout `facts`, waits until the
// statements of the guards ran.
package size_t placeOfResult(Reading)(
    ref Reading reading,
    in TypeFacts facts,
) {
    if (reading.unwinding.result.isNull)
        reading.unwinding.result = Unwinding.Result(
            reading.reserveTemporary(facts),
            facts.size,
        );
    return reading.unwinding.result.get.place;
}


// The value `live`, the last one that the code has to end, is no more. An
// exception in the code from its start to the instruction `end` ends it.
package void endProtection(Reading)(
    ref Reading reading,
    in uint live,
    in size_t end,
) {
    static if (Reading.hasCode) {
        const ended = reading.live(live);
        const Handler handler = {
            kind: Handler.Kind.end,
            first: ended.firstProtected,
            end: end,
            value: ended.value,
        };
        if (handler.first < end)
            reading.unwinding.add(handler, live);
    }
    reading.dropLives(live);
}


// As above, for a value or a guard that has nothing to do for an exception.
package void dropLast(Reading)(ref Reading reading, in uint live) {
    if (reading.hasUnwinding)
        reading.unwinding.dropHoles(live);
    reading.dropLives(live);
}


// An exception in the code from the first protected instruction of `live`, a
// value that a full expression made, to the instruction `end` ends the value.
package void protectTemporary(Reading)(
    ref Reading reading,
    in Live live,
    in size_t end,
) {
    const Handler handler = {
        kind: Handler.Kind.end,
        first: live.firstProtected,
        end: end,
        value: live.value,
    };
    if (handler.first < end)
        reading.unwinding.addOne(handler);
}


// The scope of the guard `live`, the last value that the code has to end, ends.
// An exception in its code runs `write`, which writes the statement. A caller
// of this function that has no other path to the statement jumps over it.
package void writeCleanup(Reading, Write)(
    ref Reading reading,
    in uint live,
    in size_t end,
    scope Write write,
) {
    const numBefore = addGuarded(reading, live, end, Handler.Kind.cleanup);
    const numHandlers = reading.unwinding.numHandlers;
    write();
    if (reading.isInvalid || numBefore == numHandlers)
        return;
    writeEnds(reading, numHandlers);
    foreach (ref handler; reading.unwinding._handlers[numBefore .. numHandlers])
        handler.codeEnd = reading.numInstructions;
    reading.endRange;
}


// As above, for a `catch` that dmd makes: it gets the exception and throws it
// again at the end of its code. `write` says if control gets there.
package void writeCatch(Reading, Write)(
    ref Reading reading,
    in uint live,
    in size_t end,
    scope Write write,
) {
    const numBefore = addGuarded(reading, live, end, Handler.Kind.catch_);
    const exception = reading.reserveTemporary(TypeFacts.pointer);
    static if (Reading.hasCode)
        foreach (ref handler; reading.unwinding._handlers[numBefore .. $])
            handler.exception = exception;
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
    const Handler handler = {
        kind: Handler.Kind.catchInPostblit,
        first: first,
        end: reading.numInstructions,
        code: reading.numInstructions,
        exception: reading.reserveTemporary(TypeFacts.pointer),
    };
    reading.unwinding.addOne(handler);
    write();
    reading.throwObject(handler.exception);
}


// Adds the handlers of the guard `live`, whose code starts here. Returns the
// number of the handlers before them.
private size_t addGuarded(Reading)(
    ref Reading reading,
    in uint live,
    in size_t end,
    in Handler.Kind kind,
) {
    const numBefore = reading.unwinding.numHandlers;
    static if (Reading.hasCode) {
        const Handler handler = {
            kind: kind,
            first: reading.live(live).firstProtected,
            end: end,
            code: reading.numInstructions,
        };
        reading.unwinding.add(handler, live);
    }
    dropLast(reading, live);
    return numBefore;
}


// Writes the code of each end of a value for the handlers from `first` on. In a
// cleanup, it is a part of that cleanup, so the normal path jumps over it.
private void writeEnds(Reading)(ref Reading reading, in size_t first) {
    if (first == reading.unwinding.numHandlers)
        return;
    CodeWriter.PendingJumps over;
    reading.addPending(over, reading.jump);
    writeEach(reading, first);
    reading.resolveHere(over);
}


private void writeEach(Reading)(ref Reading reading, in size_t first) {
    // What these calls do for the attributes of the function counted before.
    const findings = reading.findings;
    foreach (i; first .. reading.unwinding.numHandlers) {
        // `auto`: it gets its code. No end of a value adds another handler.
        auto handler = &reading.unwinding._handlers[i];
        if (handler.hasCode)
            continue;
        if (i != first) {
            const before = reading.unwinding._handlers[i - 1];
            // A way out made two ranges of one.
            const isSame =
                before.kind == handler.kind && before.value == handler.value;
            if (isSame) {
                handler.code = before.code;
                handler.codeEnd = before.codeEnd;
                continue;
            }
        }
        handler.code = reading.numInstructions;
        destroy(reading, handler.value);
        handler.codeEnd = reading.numInstructions;
        reading.endRange;
    }
    reading.findings = findings;
}


// The code of the function is complete. `runsCleanups` says if an exception
// runs the cleanups of the function.
package void finish(Reading)(ref Reading reading, in bool runsCleanups) {
    // `auto`: it loses handlers.
    auto unwinding = reading.unwinding;
    if (!runsCleanups)
        unwinding._handlers = unwinding._handlers
            .filter!(each => each.kind == Handler.Kind.catchInPostblit)
            .array;
    if (unwinding.numHandlers == 0)
        return;
    writeEach(reading, /*first*/ 0);
    // `auto`: each handler gets it.
    auto throwable = reading.elaboration.throwableInfo;
    foreach (handler; unwinding._handlers) {
        const isCatch = handler.kind == Handler.Kind.catch_
            || handler.kind == Handler.Kind.catchInPostblit;
        if (isCatch)
            reading.addCatch(
                throwable,
                handler.first,
                handler.end,
                handler.code,
                handler.exception,
            );
        else
            reading.addCleanup(
                throwable,
                handler.first,
                handler.end,
                handler.code,
                handler.codeEnd,
            );
    }
}
