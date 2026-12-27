module snakebite.failure.inflight;


private:


import object: Throwable, TypeInfo_Class;
import snakebite.failure.halt: abortProcess, haltProcess;


// Whether a guest `catch` of the class `expected` takes an exception of the class
// `actual`. Null as `actual` is an exception that no `catch` takes, such as one
// that is no `Throwable`.
public bool catchMatches(
    const TypeInfo_Class expected, const TypeInfo_Class actual,
) @safe @nogc nothrow pure {
    return expected !is null && actual !is null && expected.isBaseOf(actual);
}


// One call of a guest function. A function that calls itself has more than one.
// The initial value is no call: host code.
public struct GuestCall {
    public const(void)* function_;
    // The start of the frame of the call.
    public const(void)* frame;
}


// Who takes an exception: the first `catch` on the way out that matches when
// the program throws. With no such `catch` the host takes it, and all fields
// are null.
public struct Taker {
    // The call that runs the `try`.
    public GuestCall call;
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
    // What the unwinder of compiled D keeps: a join does not change it.
    private Taker _taker;
    // What the entry in the list of druntime says about the `catch`: the
    // function that has it, and the class that it names. A join changes it.
    private const(void)* _entryFunction;
    private TypeInfo_Class _entryType;
    private InFlight* _next;
    private State _state;
    // Whether the unwinding got to the call that takes it.
    private bool _isAtTaker;

    public Throwable object() @safe @nogc nothrow pure {
        return _object;
    }

    // The unwinding gets to code of `call`. When it was in the call that takes
    // the exception and is now out of it, no `catch` there took it: another
    // exception changed the class that the `catch` has to match. The unwinder
    // of compiled D ends the process then. A cleanup of the call that takes it
    // still runs, and an exception out of that cleanup goes on in its place.
    private void arrive(in GuestCall call) {
        const isAtTaker = _taker.call !is GuestCall.init && _taker.call is call;
        if (_isAtTaker && !isAtTaker)
            abortProcess;
        _isAtTaker = isAtTaker;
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
//
// Druntime has one list for each thread, and a Fiber that starts or stops puts
// its own list there. A backend has one state for each native stack, which is a
// thread or a Fiber (ADR-0006), and this list is a part of that state.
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
        // `auto`: a `const` pointer is no `InFlight*`.
        auto flight = heapNew!InFlight;
        flight._object = thrown;
        flight._next = _last;
        _last = flight;
        flight._taker = takerOf(function_ => classIn(flight, function_));
        flight._entryFunction = flight._taker.call.function_;
        flight._entryType = flight._taker.type;
        return flight;
    }

    // The unwinding of `flight` gets to `call`. The result is the class that a
    // `catch` there has to match.
    public TypeInfo_Class arrive(InFlight* flight, in GuestCall call) {
        flight.arrive(call);
        return classIn(flight, call.function_);
    }

    // The class that a `catch` in `function_` has to match for `flight`. An
    // exception that comes out of a cleanup of `function_` counts as the one
    // that ran the cleanup (`getClassInfo` of `rt.dwarfeh`).
    private TypeInfo_Class classIn(InFlight* flight, in void* function_) {
        // `auto`: a `const` object has no `TypeInfo_Class` that can change.
        auto object = flight._object;
        for (auto each = flight._next; each !is null; each = each._next) {
            if (each._entryFunction !is function_)
                break;
            if (!isError(object) || isError(each._object))
                object = each._object;
        }
        return typeid(object);
    }

    // The clause of a `try` of `call` that runs for `flight`. The first clause
    // that takes `flight` is the one for the class `matched`. An exception that
    // joins another one runs the clause for the class that the other one was
    // for. The code of dmd compares the clauses of this `try` only, and it
    // traps when there is no such clause. `clauseOf` gives the clause for
    // exactly one class, or null.
    public auto clauseThatRuns(ClauseOf)(
        InFlight* flight,
        in GuestCall call,
        TypeInfo_Class matched,
        scope ClauseOf clauseOf,
    ) {
        const clause = clauseOf(land(flight, call.function_, matched));
        if (clause is null)
            haltProcess;
        return clause;
    }

    // `flight` runs a cleanup of `function_`, or a `catch` there takes it,
    // which names the class `type`. An exception that it meets on the way
    // joins it (`__dmd_personality_v0` of `rt.dwarfeh`). The result is the
    // class of the `catch` that runs: it is the one of the other exception
    // after a join.
    private TypeInfo_Class land(
        InFlight* flight,
        in void* function_,
        TypeInfo_Class type,
    ) {
        const(void)* current = function_;
        InFlight* last = flight; // Not `auto`, so that it is no `const` one.
        bool isBypassed;
        while (last._next !is null) {
            auto before = last._next; // Not `const`: `last` gets it.
            if (isError(last._object) && !isError(before._object)) {
                current = before._entryFunction;
                last = before;
                isBypassed = true;
                continue;
            }
            if (before._entryFunction !is current)
                break;
            last._object =
                Throwable.chainTogether(before._object, last._object);
            if (before._entryType !is type && !isBypassed) {
                type = before._entryType;
                last._entryFunction = function_;
                last._entryType = type;
            }
            loseAfter(last);
        }
        if (isBypassed) {
            // `isError` says that it is one, and only an `Error` has the field.
            auto error = cast(Error) flight._object;
            error.bypassedException = flight._next._object;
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
        auto object = flight._object; // Not `const`: guest code gets it.
        _last = flight._next;
        heapDelete(flight);
        return object;
    }

    // `flight` goes on, through host code, to more code of the same call.
    public Throwable handOn(InFlight* flight) {
        flight._state = InFlight.State.leaving;
        return flight._object;
    }

    // `thrown` leaves a guest function for the host code that called it.
    // `flight` is its entry, or null for an exception that has none, such as a
    // halt. `isOutermost` says that no other guest code is on this native
    // stack. What the host gets is the result.
    public Throwable leave(
        Throwable thrown,
        InFlight* flight,
        in bool isOutermost,
    ) {
        const hostCode = GuestCall.init;
        if (flight !is null) {
            flight.arrive(hostCode);
            if (!isOutermost)
                return handOn(flight);
            land(flight, hostCode.function_, Taker.init.type);
            return take(flight);
        }
        if (!isOutermost)
            return thrown;
        // The unwinder of compiled D then has an exception that druntime made
        // free.
        if (isLost(thrown))
            abortProcess;
        clear;
        return thrown;
    }

    // Runs `cleanup`, which is code of `call`, for `flight`. The result is the
    // exception that goes on in place of `flight`, or null when `flight` goes
    // on. `flight` is null for an exception that is not in the list.
    public Throwable runCleanup(Cleanup)(
        InFlight* flight,
        in GuestCall call,
        scope Cleanup cleanup,
    ) {
        if (flight !is null) {
            flight.arrive(call);
            land(flight, call.function_, Taker.init.type);
        }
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
    private void clear() {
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
        auto lost = place; // Not `const`: it changes or is released.
        place = lost._next;
        if (lost._state == InFlight.State.unwinding)
            lost._state = InFlight.State.lost;
        else
            heapDelete(lost);
    }
}


// The rules of druntime ask for the class of the object, as here.
private bool isError(in Throwable object) @safe @nogc nothrow pure {
    return cast(const(Error)) object !is null;
}


// Goes on in place of an exception that is lost when its cleanup ended. Each
// cleanup runs for it and no `catch` takes it. At the end of the stack the
// process ends.
private class LostException: Throwable {
    public this() @safe @nogc nothrow pure {
        super("an exception that joined another one");
    }
}


// The host code between two parts of guest code passes it on as a `Throwable`,
// so its class says what it is.
public bool isLost(in Throwable throwable) @safe @nogc nothrow pure {
    return cast(const(LostException)) throwable !is null;
}
