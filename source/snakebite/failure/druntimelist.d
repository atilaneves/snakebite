// The list of exceptions in flight that druntime keeps (`rt.dwarfeh`), for the
// exceptions of guest code. Druntime's own functions make, add, remove and
// release the entries. They are internal to druntime, so no module declares
// them: this one does, and it checks at the start of the process that they
// work with the layout that it gives an entry.
module snakebite.failure.druntimelist;


private:


import core.internal.backtrace.unwind: _Unwind_Exception, _Unwind_Ptr;
import object: Throwable, TypeInfo_Class;


// An exception in flight: `ExceptionHeader` of druntime.
public struct Entry {
    public Throwable object;
    // What the unwinder keeps. An unwinder of a backend has its state at
    // `private_1`.
    public _Unwind_Exception unwinding;
    // Which `catch` takes the exception. Only native code uses it.
    private int _handler;
    // What native code has here is the table of the function that has the
    // `catch`. Druntime only compares it, so here it is the function.
    public const(void)* function_;
    // Where native code starts the `catch`. Druntime does not use it for an
    // entry that its own unwinder did not make. Here it is the class that the
    // `catch` names.
    private _Unwind_Ptr _landing;
    public Entry* next;

    public TypeInfo_Class caughtClass() @trusted @nogc nothrow pure {
        return cast(TypeInfo_Class) cast(void*) _landing;
    }

    public void caughtClass(TypeInfo_Class class_) @trusted @nogc nothrow pure {
        _landing = cast(_Unwind_Ptr) cast(void*) class_;
    }
}


// The list of one native stack. Host code uses the same functions for its own
// exceptions, and druntime has one list for each thread. So this one is in its
// place only while a function of druntime runs on it.
public struct DruntimeList {
    import core.memory: GC;

    private Entry* _first;

    @disable this(this);

    public Entry* first() @safe @nogc nothrow pure {
        return _first;
    }

    public Entry* add(Throwable thrown) {
        auto entry = createEntry(thrown); // Not `const`: it goes in the list.
        // The GC does not see an entry on the C heap.
        GC.addRange(entry, Entry.sizeof);
        const installed = Installed(this);
        pushEntry(entry);
        return entry;
    }

    // Removes the first entry and gives it back to druntime.
    public void removeFirst() {
        Entry* entry; // Not `auto`: the list comes back before the release.
        {
            const installed = Installed(this);
            entry = popEntry;
        }
        release(entry);
    }

    // Removes the entry after `entry` and gives it back to druntime.
    public static void removeAfter(Entry* entry) {
        auto removed = entry.next; // Not `const`: druntime clears it.
        entry.next = removed.next;
        release(removed);
    }

    // The class that a `catch` in `function_` has to match for the exception of
    // `entry`. One that comes out of a cleanup of `function_` counts as the one
    // that ran the cleanup.
    public static TypeInfo_Class classToMatch(
        Entry* entry,
        in void* function_,
    ) {
        return getClassInfo(&entry.unwinding, cast(const(ubyte)*) function_);
    }

    private static void release(Entry* entry) {
        GC.removeRange(entry);
        freeEntry(entry);
    }
}


// Takes the exceptions in flight of host code out of the list of the thread and
// puts them back when its scope ends. No exception can leave the scope, because
// it is in the list that is there now.
public struct HostExceptions {
    private void* _list;

    @disable this(this);

    public static HostExceptions putAway() @nogc nothrow {
        return HostExceptions(_d_eh_swapContextDwarf(null));
    }

    ~this() @nogc nothrow {
        _d_eh_swapContextDwarf(_list);
    }
}


// Has the list of a native stack in the place of the one of the thread, which
// is the one of host code, until its scope ends.
private struct Installed {
    private DruntimeList* _list;
    private void* _host;

    @disable this(this);

    this(return ref DruntimeList list) @nogc nothrow {
        _list = &list;
        _host = _d_eh_swapContextDwarf(list._first);
    }

    ~this() @nogc nothrow {
        _list._first = cast(Entry*) _d_eh_swapContextDwarf(_host);
    }
}


pragma(mangle, "_D2rt7dwarfeh15ExceptionHeader6createFNiC6object9ThrowableZ"
    ~ "PSQChQChQCc")
private extern(D) Entry* createEntry(Throwable thrown) @nogc;

pragma(mangle, "_D2rt7dwarfeh15ExceptionHeader4pushMFZv")
private extern(D) void pushEntry(Entry* entry);

pragma(mangle, "_D2rt7dwarfeh15ExceptionHeader3popFZPSQBkQBkQBf")
private extern(D) Entry* popEntry();

pragma(mangle, "_D2rt7dwarfeh15ExceptionHeader4freeFPSQBkQBkQBfZv")
private extern(D) void freeEntry(Entry* entry);

pragma(mangle, "_D2rt7dwarfeh12getClassInfoFPS4core8internal9backtrace6unwind"
    ~ "17_Unwind_ExceptionPxhZC14TypeInfo_Class")
private extern(D) TypeInfo_Class getClassInfo(
    _Unwind_Exception* exception,
    const(ubyte)* currentTable,
);

private extern(C) void* _d_eh_swapContextDwarf(void* list) @nogc nothrow;


// Whether an entry of druntime has the layout of `Layout`: two entries that
// druntime makes and links have their values where `Layout` says, and druntime
// finds the class to match from what is written there.
public bool isLayoutOfDruntime(Layout)() {
    // `auto`: an exception in flight can change.
    auto outer = new Exception(null);
    auto inner = new LayoutProbe;
    DruntimeList list;
    auto below = cast(Layout*) list.add(outer);
    auto above = cast(Layout*) list.add(inner);
    scope(exit) {
        list.removeFirst;
        list.removeFirst;
    }
    if (below.object !is outer || above.object !is inner)
        return false;
    if (below.next !is null || cast(void*) above.next !is below)
        return false;
    if (above.unwinding.exception_class == 0
            || above.unwinding.exception_class
                != below.unwinding.exception_class)
        return false;

    const(int)[2] functions;
    // For the function of `below`, `above` counts as `below`.
    below.function_ = &functions[0];
    return classOf(above, &functions[1]) is typeid(LayoutProbe)
        && classOf(above, &functions[0]) is typeid(Exception);
}


private TypeInfo_Class classOf(Layout)(Layout* entry, in void* function_) {
    return getClassInfo(&entry.unwinding, cast(const(ubyte)*) function_);
}


private class LayoutProbe: Exception {
    public this() @safe @nogc nothrow pure {
        super(null);
    }
}


// The linker finds a function that is not there. It does not see that druntime
// changed what an entry has.
shared static this() {
    import snakebite.failure.report: internalFailure;

    if (!isLayoutOfDruntime!Entry)
        internalFailure("druntime has another list of exceptions in flight");
}
