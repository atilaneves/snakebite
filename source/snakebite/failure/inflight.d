module snakebite.failure.inflight;


private:


import object: Throwable, TypeInfo_Class;
import snakebite.failure.druntimelist: Entry;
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


// What an unwinder of guest code knows of an exception, from the `throw` until
// a `catch` takes it. The code that unwinds holds it. The exception and the
// `catch` that it is for are in its entry in the list of druntime.
public struct InFlight {
    private enum State {
        unwinding,
        // It left the guest code that unwound it. Host code has it, or the
        // guest code that called that host code gets it next.
        leaving,
        // A cleanup that this one ran threw another exception or did not let
        // this one go on, so no code unwinds it any more. Druntime keeps it in
        // the list.
        abandoned,
        // Another exception joined it. No `catch` takes it any more, and
        // druntime has its entry back.
        lost,
    }

    private Entry* _entry;
    // The call that takes it. A join changes the entry, and not this.
    private GuestCall _taker;
    private State _state;
    // Whether the unwinding got to the call that takes it.
    private bool _isAtTaker;

    public Throwable object() @safe @nogc nothrow pure {
        return _entry.object;
    }

    private static InFlight* of(Entry* entry) @trusted @nogc nothrow pure {
        return cast(InFlight*) entry.unwinding.private_1;
    }

    // The unwinding gets to code of `call`. When it was in the call that takes
    // the exception and is now out of it, no `catch` there took it: another
    // exception changed the class that the `catch` has to match. The unwinder
    // of compiled D ends the process then. A cleanup of the call that takes it
    // still runs, and an exception out of that cleanup goes on in its place.
    private void arrive(in GuestCall call) {
        const isAtTaker = _taker !is GuestCall.init && _taker is call;
        if (_isAtTaker && !isAtTaker)
            abortProcess;
        _isAtTaker = isAtTaker;
    }
}


// Runs `guestCode`, which host code calls. `isOutermost` says that no other guest
// code is on this native stack. The exceptions in flight of host code are then
// not of the program: the unwinder of the host, which a backend throws through,
// would write one in `bypassedException` of an `Error` of the program.
public void runForHost(GuestCode)(
    in bool isOutermost,
    scope GuestCode guestCode,
) {
    import snakebite.failure.druntimelist: HostExceptions;

    if (!isOutermost)
        return guestCode();

    Throwable thrown;
    {
        const host = HostExceptions.putAway;
        try
            guestCode();
        catch (Throwable each)
            thrown = each;
    }
    if (thrown !is null)
        throw thrown;
}


// The exceptions in flight on one native stack, the last one first. More than
// one is in flight when a cleanup that an exception runs throws too.
//
// The list is the one of druntime. What compiled D does with two exceptions
// follows from it and from the loop that joins them, which druntime has only
// inside its unwinder. That one reads the tables of native code, so it cannot
// unwind guest code, and the loop is here one time for the backends (ADR-0004).
// It includes the results that nobody planned: an exception that joins another
// one takes it away from the cleanup that still runs for it.
//
// A backend has one state for each native stack, which is a thread or a Fiber
// (ADR-0006), and this list is a part of that state.
public struct ExceptionsInFlight {
    import snakebite.failure.druntimelist: DruntimeList;
    import snakebite.host.threads: heapDelete, heapNew;

    private DruntimeList _list;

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
        for (auto entry = _list.first; entry !is null; entry = entry.next) {
            // `auto`: a `const` pointer is no `InFlight*`.
            auto each = InFlight.of(entry);
            if (each._state == InFlight.State.leaving
                    && entry.object is thrown) {
                each._state = InFlight.State.unwinding;
                return each;
            }
        }
        forgetLeft;
        // `auto`: a `const` pointer is no `InFlight*`.
        auto flight = heapNew!InFlight;
        auto entry = _list.add(thrown);
        entry.unwinding.private_1 = cast(size_t) flight;
        flight._entry = entry;
        // `auto`: a `const` class has no `TypeInfo_Class` that can change.
        auto taker = takerOf(function_ => classIn(flight, function_));
        flight._taker = taker.call;
        entry.function_ = taker.call.function_;
        entry.caughtClass = taker.type;
        return flight;
    }

    // The unwinding of `flight` gets to `call`. The result is the class that a
    // `catch` there has to match.
    public TypeInfo_Class arrive(InFlight* flight, in GuestCall call) {
        flight.arrive(call);
        return classIn(flight, call.function_);
    }

    // The class that a `catch` in `function_` has to match for `flight`.
    private static TypeInfo_Class classIn(
        InFlight* flight,
        in void* function_,
    ) {
        return DruntimeList.classToMatch(flight._entry, function_);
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
        auto last = flight._entry; // Not `const`: it goes to the next one.
        bool isBypassed;
        while (last.next !is null) {
            auto before = last.next; // Not `const`: `last` gets it.
            if (isError(last.object) && !isError(before.object)) {
                current = before.function_;
                last = before;
                isBypassed = true;
                continue;
            }
            if (before.function_ !is current)
                break;
            last.object = Throwable.chainTogether(before.object, last.object);
            if (before.caughtClass !is type && !isBypassed) {
                type = before.caughtClass;
                last.function_ = function_;
                last.caughtClass = type;
            }
            loseAfter(last);
        }
        if (isBypassed) {
            // `isError` says that it is one, and only an `Error` has the field.
            auto error = cast(Error) flight.object;
            error.bypassedException = flight._entry.next.object;
            loseAfter(flight._entry);
        }
        return type;
    }

    // The `catch` that takes `flight` starts.
    public Throwable take(InFlight* flight) {
        // As `__dmd_begin_catch`: an exception that nobody unwinds any more
        // can be in front of it.
        if (flight._entry !is _list.first)
            abortProcess;
        auto object = flight.object; // Not `const`: guest code gets it.
        _list.removeFirst;
        heapDelete(flight);
        return object;
    }

    // `flight` goes on, through host code, to more code of the same call.
    public Throwable handOn(InFlight* flight) {
        flight._state = InFlight.State.leaving;
        return flight.object;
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

    // Runs `cleanup`, which is code of `call`, for `flight`. When it returns a
    // `bool`, that says whether `flight` goes on after it: see
    // `snakebite.language.control.protection.goesOnAfterEnd`. The result is the
    // exception that goes on in place of `flight`, or null. `flight` is null
    // for an exception that is not in the list.
    public Throwable runCleanup(Cleanup)(
        InFlight* flight,
        in GuestCall call,
        scope Cleanup cleanup,
    ) {
        if (flight !is null) {
            flight.arrive(call);
            land(flight, call.function_, Taker.init.type);
        }
        enum decides = !is(typeof(cleanup()) == void);
        // Not `auto`, which is `const` here: a cleanup can change it.
        bool goesOn = true;
        try
            static if (decides)
                goesOn = cleanup();
            else
                cleanup();
        catch (Throwable second) {
            if (flight !is null)
                abandon(flight);
            return second;
        }
        if (flight is null)
            return null;
        if (!goesOn) {
            abandon(flight);
            return null;
        }
        if (flight._state != InFlight.State.lost)
            return null;
        heapDelete(flight);
        // Not `new`: a finalizer of the GC can run the cleanup. It is not
        // released, because the process ends.
        return heapNew!LostException;
    }

    // A halt ends the code that unwinds.
    private void clear() {
        while (_list.first !is null)
            loseFirst;
    }

    private void abandon(InFlight* flight) {
        if (flight._state == InFlight.State.lost)
            heapDelete(flight);
        else
            flight._state = InFlight.State.abandoned;
    }

    // Host code took these, so guest code does not see them again.
    private void forgetLeft() {
        while (_list.first !is null && hasLeft(_list.first))
            loseFirst;
        for (auto entry = _list.first; entry !is null;)
            if (entry.next !is null && hasLeft(entry.next))
                loseAfter(entry);
            else
                entry = entry.next;
    }

    private static bool hasLeft(Entry* entry) {
        return InFlight.of(entry)._state == InFlight.State.leaving;
    }

    private void loseFirst() {
        noteLost(InFlight.of(_list.first));
        _list.removeFirst;
    }

    private static void loseAfter(Entry* entry) {
        noteLost(InFlight.of(entry.next));
        DruntimeList.removeAfter(entry);
    }

    // `flight` goes out of the list. The code that unwinds it, if there is any,
    // finds that when its cleanup ends.
    private static void noteLost(InFlight* flight) {
        if (flight._state == InFlight.State.unwinding)
            flight._state = InFlight.State.lost;
        else
            heapDelete(flight);
    }
}


// The loop of druntime asks for the class of the object, as here.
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
