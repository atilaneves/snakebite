module snakebite.failure.inflight;


private:


import object: Throwable, TypeInfo_Class;


// Whether a guest `catch` of the class `expected` takes an exception of the class
// `actual`. Null as `actual` is an exception that no `catch` takes, such as one
// that is no `Throwable`.
public bool catchMatches(
    const TypeInfo_Class expected, const TypeInfo_Class actual,
) @safe @nogc nothrow pure {
    return expected !is null && actual !is null && expected.isBaseOf(actual);
}


// Who takes an exception: the first `catch` on the way out that matches when
// the program throws. With no such `catch` the host takes it, and all fields
// are null.
public struct Taker {
    // The function with the `catch`, and the frame of its call.
    public const(void)* function_;
    public const(void)* frame;
    // The class that the `catch` names.
    public TypeInfo_Class type;
}


// An exception from the `throw` until a `catch` takes it. The code that
// unwinds holds it, and `ExceptionsInFlight` too.
public struct InFlight {
    private enum State {
        unwinding,
        // It left the guest code that unwound it. Host code has it, or the
        // guest code that called that host code gets it next.
        leaving,
        // Another exception came out of a cleanup that this one ran, so no
        // code unwinds it any more. Druntime keeps it in the list.
        abandoned,
        // Another exception joined it. No `catch` takes it any more.
        lost,
    }

    private Throwable _object;
    private Taker _taker;
    private InFlight* _next;
    private State _state;

    public Throwable object() @safe @nogc nothrow pure {
        return _object;
    }

    public bool isTakenIn(in void* function_, in void* frame) const
        @safe @nogc nothrow pure
    {
        return _taker.function_ is function_ && _taker.frame is frame;
    }
}


// The exceptions in flight on one native stack, the last one first. More than
// one is in flight when a cleanup that an exception runs throws too.
//
// Compiled D keeps the same list (`rt.dwarfeh` of druntime), and what it does
// with two exceptions follows from the list alone. Its unwinder reads the
// tables of native code, so it cannot unwind guest code; the rules are here one
// time for the backends. They include the results that nobody planned: an
// exception that joins another one takes it away from the cleanup that still
// runs for it.
public struct ExceptionsInFlight {
    import snakebite.host.threads: heapDelete, heapNew;

    private InFlight* _last;

    @disable this(this);

    ~this() {
        clear;
    }

    // The exception `thrown` that reached the unwinding of guest code: the one
    // that left other guest code, or a new one. `takerOf` finds who takes a
    // new one. It asks, for each function, which class a `catch` there has to
    // match.
    public InFlight* enter(
        Throwable thrown,
        scope Taker delegate(
            scope TypeInfo_Class delegate(in void* function_),
        ) takerOf,
    ) {
        for (auto each = _last; each !is null; each = each._next)
            if (each._state == InFlight.State.leaving
                    && each._object is thrown) {
                each._state = InFlight.State.unwinding;
                return each;
            }
        forgetLeft;
        // `auto`: it changes.
        auto flight = heapNew!InFlight;
        flight._object = thrown;
        flight._next = _last;
        _last = flight;
        flight._taker = takerOf(function_ => classIn(flight, function_));
        return flight;
    }

    // The class that a `catch` in `function_` has to match for `flight`. An
    // exception that comes out of a cleanup of `function_` counts as the one
    // that ran the cleanup (`getClassInfo` of `rt.dwarfeh`).
    public TypeInfo_Class classIn(InFlight* flight, in void* function_) {
        // `auto`: it moves to the next one.
        auto object = flight._object;
        for (auto each = flight._next; each !is null; each = each._next) {
            if (each._taker.function_ !is function_)
                break;
            if (!isError(object) || isError(each._object))
                object = each._object;
        }
        return typeid(object);
    }

    // `flight` runs a cleanup of `function_`, or a `catch` there takes it,
    // which names the class `type`. An exception that it meets on the way
    // joins it (`__dmd_personality_v0` of `rt.dwarfeh`). The result is the
    // class of the `catch` that runs: it is the one of the other exception
    // after a join.
    public TypeInfo_Class land(
        InFlight* flight,
        in void* function_,
        TypeInfo_Class type = null,
    ) {
        const(void)* current = function_;
        // `auto`: it moves to the next one.
        auto last = flight;
        bool isBypassed;
        while (last._next !is null) {
            auto before = last._next;
            if (isError(last._object) && !isError(before._object)) {
                current = before._taker.function_;
                last = before;
                isBypassed = true;
                continue;
            }
            if (before._taker.function_ !is current)
                break;
            last._object =
                Throwable.chainTogether(before._object, last._object);
            if (before._taker.type !is type && !isBypassed) {
                type = before._taker.type;
                last._taker.function_ = function_;
                last._taker.type = type;
            }
            loseAfter(last);
        }
        if (isBypassed) {
            (cast(Error) flight._object).bypassedException =
                flight._next._object;
            loseAfter(flight);
        }
        return type;
    }

    // The `catch` that takes `flight` starts.
    public Throwable take(InFlight* flight) {
        // As `__dmd_begin_catch`: an exception that nobody unwinds any more
        // can be in front of it.
        if (flight !is _last)
            abortProcess;
        auto object = flight._object;
        _last = flight._next;
        heapDelete(flight);
        return object;
    }

    // `flight` leaves the guest code for the host code that called it. What
    // the host gets is the result.
    public Throwable leave(InFlight* flight, in bool isOutermost) {
        if (isOutermost) {
            land(flight, null);
            return take(flight);
        }
        flight._state = InFlight.State.leaving;
        return flight._object;
    }

    // Runs `cleanup`, which is code of `function_`, for `flight`. The result is
    // the exception that goes on in place of `flight`, or null when `flight`
    // goes on. `flight` is null for an exception that is not in the list.
    public Throwable runCleanup(Cleanup)(
        InFlight* flight,
        in void* function_,
        scope Cleanup cleanup,
    ) {
        if (flight !is null)
            land(flight, function_);
        try
            cleanup();
        catch (Throwable second) {
            if (flight !is null)
                abandon(flight);
            return second;
        }
        if (flight is null || flight._state != InFlight.State.lost)
            return null;
        heapDelete(flight);
        // Not `new`: a finalizer of the GC can run the cleanup. It is not
        // released, because the process ends.
        return heapNew!LostException;
    }

    // A halt ends the code that unwinds.
    public void clear() {
        while (_last !is null)
            loseFirst(_last);
    }

    private void abandon(InFlight* flight) {
        if (flight._state == InFlight.State.lost)
            heapDelete(flight);
        else
            flight._state = InFlight.State.abandoned;
    }

    // Host code took these, so guest code does not see them again.
    private void forgetLeft() {
        for (auto place = &_last; *place !is null;)
            if ((*place)._state == InFlight.State.leaving)
                loseFirst(*place);
            else
                place = &(*place)._next;
    }

    private void loseAfter(InFlight* flight) {
        loseFirst(flight._next);
    }

    // Takes the exception at `place` out of the list. The code that unwinds it,
    // if there is one, finds that when its cleanup ends.
    private void loseFirst(ref InFlight* place) {
        auto lost = place;
        place = lost._next;
        if (lost._state == InFlight.State.unwinding)
            lost._state = InFlight.State.lost;
        else
            heapDelete(lost);
    }
}


private bool isError(in Throwable object) @safe @nogc nothrow pure {
    return cast(const(Error)) object !is null;
}


// Goes on in place of an exception that is lost when its cleanup ended. Each
// cleanup runs for it and no `catch` takes it. At the end of the stack the
// process ends (`abortProcess`): the unwinder of compiled D then has an
// exception that druntime made free.
private class LostException: Throwable {
    public this() @safe @nogc nothrow pure {
        super("an exception that joined another one");
    }
}


public bool isLost(in Throwable throwable) @safe @nogc nothrow pure {
    return cast(const(LostException)) throwable !is null;
}


// What the unwinder of compiled D does when it cannot go on.
public noreturn abortProcess() @trusted @nogc nothrow {
    import core.stdc.stdlib: abort;

    abort;
}
