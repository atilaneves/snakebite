module snakebite.stack.frames;


private:


import snakebite.failure.report: internalFailure;

import snakebite.stack.temporaries: TemporaryStack;
import snakebite.host.cstack: CStack;
import snakebite.stack.tls: TlsDescriptor, TlsSlots;


// Most guest frames fit in one page. The GC scans every committed byte,
// including idle space, so start small and let commit grow with demand.
// The separate reservation keeps frame addresses stable during growth.
public enum defaultFrameCapacity = 4 * 1024;
private enum defaultFrameReservation = 1024 * 1024 * 1024;


// The frame stack every guest call reserves its parameter frame from,
// bump-allocated and popped LIFO. `push` is the default way to get bytes
// from it, and the `Frame` it returns gives them back by itself: a call
// site never marks a position and pops back to it by hand, so it can
// never forget to, on a throw or any other path out of scope.
//
// `mark`/`reserve`/`release` handle reservations whose lifetimes do not
// match a host function's lexical scope: interpreter temporaries and
// bytecode activations. Their owners release each mark in LIFO order on
// both normal completion and exception unwinding.
//
// A pushed frame can hold a guest pointer into GC-owned storage (an array's
// `ptr` field, for instance) for as long as the frame is live, and nothing
// else roots that storage. The committed part of the backing buffer
// therefore stays registered with the GC for its whole lifetime.
public struct FrameStack {
    import core.memory: GC;

    // A byte position: how many bytes of the backing buffer were in use
    // at some earlier point.
    public alias Mark = size_t;

    // A backend's controlled entry owns this non-owning link. It restores
    // the previous entry before releasing the host frame that holds it.
    public void* backendEntry;

    // The reservation never moves. Only pages below `_committed` become
    // readable, so a large reservation costs address space, not physical
    // memory, until a guest call needs it.
    private ubyte* _base;
    private size_t _committed;
    private size_t _limit;
    // The end of the bytes `reserveAligned16` can hand out: committed, and
    // inside the limit.
    private ubyte* _fastEnd;
    private size_t _reservation;
    // The first byte above everything reserved. A pointer, not an offset,
    // so the bump of a call frame does not add the base. Always a multiple
    // of `topAlignment`: every reservation and claim rounds its end up, so
    // a call frame whose size is a multiple of it needs no rounding
    // (`reserveAligned16`).
    private ubyte* _top;
    private void[][] _allocations;
    // Every base address handed to `GC.addRange` so far: one per grown
    // chunk (see `commit`), each removed in turn when this frame stack
    // goes out of scope.
    private CStack!(ubyte*) _registeredRanges;
    private TemporaryStack _cleanups;
    // Fiber frame stacks on one thread share these variable slots. The program
    // that runs on the frame stack owns them. Null for a frame stack that
    // never runs a thread-local access.
    private TlsSlots* _tls;

    package(snakebite) enum baseOffset = _base.offsetof;
    package(snakebite) enum fastEndOffset = _fastEnd.offsetof;
    package(snakebite) enum topOffset = _top.offsetof;
    package(snakebite) enum cleanupMarkOffset =
        _cleanups.offsetof + TemporaryStack.markOffset;

    @disable this(this);

    public this(size_t capacity, TlsSlots* tls) @system {
        this(capacity, defaultFrameReservation, tls);
    }

    public this(
        size_t capacity,
        size_t reservation = defaultFrameReservation,
        TlsSlots* tls = null,
    ) @system {
        _tls = tls;
        import core.memory: pageSize;
        import core.sys.posix.sys.mman:
            MAP_ANON, MAP_FAILED, MAP_PRIVATE, PROT_NONE, PROT_READ,
            PROT_WRITE, mmap, mprotect;
        import std.conv: text;

        if (capacity == 0)
            capacity = 1;
        if (reservation < capacity)
            throw new Exception(
                text("frame stack reservation ", reservation,
                    " is smaller than its initial capacity ", capacity),
            );

        _limit = reservation;
        _reservation = roundUpToPage(reservation);
        const mappingSize = _reservation + pageSize;
        _base = cast(ubyte*) mmap(
            null,
            mappingSize,
            PROT_NONE,
            MAP_PRIVATE | MAP_ANON,
            -1,
            0,
        );
        if (_base == cast(ubyte*) MAP_FAILED)
            throw new Exception(
                text("could not reserve ", mappingSize,
                    " bytes for the frame stack"),
            );

        _committed = roundUpToPage(capacity);
        _top = _base;
        _fastEnd = _base + (_committed < _limit ? _committed : _limit);
        if (mprotect(_base, _committed, PROT_READ | PROT_WRITE) != 0) {
            import core.sys.posix.sys.mman: munmap;

            munmap(_base, mappingSize);
            _base = null;
            throw new Exception(
                text("could not commit ", _committed,
                    " bytes for the frame stack"),
            );
        }

        GC.addRange(_base, _committed);
        _registeredRanges.push(_base);
    }

    ~this() @system {
        import core.memory: pageSize;
        import core.sys.posix.sys.mman: munmap;

        foreach (registered; _registeredRanges[])
            GC.removeRange(registered);
        if (_base !is null) {
            const unmapped = munmap(_base, _reservation + pageSize);
            // `internalFailure()` still halts under `-release`; the call must not
            // sit inside an `assert` condition, which `-release` removes.
            if (unmapped != 0)
                internalFailure("could not release the frame stack reservation");
        }
    }

    // What `_top` is always a multiple of.
    public enum uint topAlignment = 16;

    // Whether `address` is in this stack, in use or not.
    pragma(inline, true)
    package(snakebite) bool contains(scope const(void)* address) const
        @trusted @nogc nothrow pure
    {
        // An address before the base wraps around.
        return cast(size_t) address - cast(size_t) _base < _reservation;
    }

    // Whether the stack can have bytes up to `end`.
    package(snakebite) bool hasSpaceTo(scope const(void)* end) const
        @trusted @nogc nothrow pure
    {
        return cast(size_t) end - cast(size_t) _base <= _limit;
    }

    public Mark mark() const {
        return used;
    }

    private size_t used() const {
        return _top - _base;
    }

    public size_t cleanupMark() const {
        return _cleanups.mark;
    }

    public void registerCleanup(
        size_t site,
        ubyte* address,
    ) {
        _cleanups.registerTemporary(address, site);
    }

    public void armCleanup(ubyte* address, in size_t first = 0) {
        _cleanups.arm(address, first);
    }

    public void suspendCleanup(ubyte* address, in size_t first = 0) {
        _cleanups.suspend(address, first);
    }

    public void finishCleanups(
        in size_t mark,
        scope void delegate(in size_t) destroy,
    ) {
        _cleanups.finish(mark, destroy);
    }

    public void finishCleanupsUntilThrow(
        in size_t mark,
        scope void delegate(in size_t) destroy,
    ) {
        _cleanups.finishUntilThrow(mark, destroy);
    }

    // As above, for an exception: see `TemporaryStack.finishThrown`.
    public void finishThrownCleanups(
        in size_t mark,
        scope bool delegate(in size_t, in size_t) isSameExpression,
        scope void delegate(in size_t) destroy,
    ) {
        _cleanups.finishThrown(mark, isSameExpression, destroy);
    }

    // One `push` reservation: `base` is where its bytes start, a real
    // address even for a zero-size reservation - an empty native frame
    // still has one, for a nested function's context to point at. Pops
    // itself, back to the mark it was pushed at, the moment it goes out
    // of scope - copying it would let two handles pop the same bytes, so
    // it can only be moved.
    public struct Frame {
        private FrameStack* _stack;
        private Mark _mark;
        public ubyte* base;

        @disable this(this);

        ~this() {
            if (_stack !is null)
                _stack.popTo(_mark);
        }
    }

    // Bump-allocates `size` bytes aligned to `alignment` and hands back a
    // handle that frees them again when it goes out of scope.
    public Frame push(in size_t size, in uint alignment) @system {
        const mark = this.mark;
        return Frame(&this, mark, reserve(size, alignment));
    }

    // Bump-allocates like `push`, but hands back only the bytes: the
    // caller owns giving them back with `release`, in LIFO order. See the
    // struct's own comment for who this is for.
    public ubyte* reserve(in size_t size, in uint alignment) @system {
        import core.memory: pageSize;
        import std.conv: text;

        // mmap returns a page-aligned address. A larger alignment would
        // need a separate alignment guarantee and could return a pointer
        // outside the reserved range.
        if (alignment == 0 || alignment > pageSize)
            throw new Exception(
                text("frame stack cannot honor a ", alignment,
                    "-byte alignment: the backing buffer is page-aligned"),
            );

        const alignedUsed = roundUp(used, alignment);
        // The top moves to the end rounded up to `topAlignment`, and that
        // end must not pass `_limit`: otherwise the next reservation fails
        // even for no bytes. A zero-size reservation moves nothing. The
        // sum cannot wrap when the first two tests pass.
        const end = size == 0
            ? alignedUsed : roundUp(alignedUsed + size, topAlignment);
        if (alignedUsed > _limit || size > _limit - alignedUsed
                || end > _limit)
            throw new Exception(
                text("frame stack overflow: need ", size,
                    " byte(s) at offset ", alignedUsed, " of ",
                    _limit),
            );

        // A zero-size reservation still has an address, as every native
        // activation does: a nested function's context word points at
        // its parent's frame even when that frame is empty. Nothing
        // needs committing or bumping for bytes nothing will dereference.
        if (size == 0)
            return _base + alignedUsed;

        if (end > _committed)
            commit(end);
        _top = _base + end;
        return _base + alignedUsed;
    }

    // `reserve` with an alignment of 16, for a caller that checked once
    // that `size` is a multiple of 16 and not 0. The top is aligned, so
    // the bump is one compare when the bytes are committed; every other
    // case takes `reserve`.
    pragma(inline, true)
    public ubyte* reserveAligned16(in size_t size) @system {
        static assert(topAlignment == 16);
        assert(size % topAlignment == 0,
            "a fast frame size is a multiple of 16");
        auto aligned = _top;
        // A frame size never comes near the end of the address space, so
        // the sum cannot wrap.
        auto end = aligned + size;
        if (end > _fastEnd)
            return reserve(size, topAlignment);
        _top = end;
        return aligned;
    }

    // The first byte above everything reserved.
    pragma(inline, true)
    public inout(ubyte)* top() inout @system {
        return _top;
    }

    // Makes every byte below `end` reserved, for a callee frame that the
    // caller laid out above the reservation already. The bytes up to
    // `reach` must also be committed, because the callee writes its own call
    // windows there. `end` is a multiple of `topAlignment`. `false` when the
    // bytes are not committed; `claim` then does the work with the checks.
    pragma(inline, true)
    public bool claimFast(ubyte* end, ubyte* reach) @system {
        if (reach > _fastEnd)
            return false;
        assert(cast(size_t) end % topAlignment == 0,
            "a fast claim ends on the alignment of the top");
        _top = end;
        return true;
    }

    // As `claimFast`, committing the bytes or failing as `reserve` does.
    public void claim(ubyte* end, ubyte* reach) @system {
        import std.conv: text;

        const endOffset = end - _base;
        const needed = reach > end ? reach - _base : endOffset;
        if (needed > _limit)
            throw new Exception(
                text("frame stack overflow: need offset ", needed, " of ",
                    _limit));
        if (needed > _committed)
            commit(needed);
        _top = alignedUp(end, topAlignment);
    }

    // Commits the bytes below `end` without reserving them.
    public void commitTo(ubyte* end) @system {
        import std.conv: text;

        const needed = end - _base;
        if (needed > _limit)
            throw new Exception(
                text("frame stack overflow: need offset ", needed, " of ",
                    _limit));
        if (needed > _committed)
            commit(needed);
    }

    // Reserves nothing below `address` any more. A frame that lives above
    // the reservation (a call window) stays out of the way of whatever
    // reserves next.
    public void raiseTo(ubyte* address) @system {
        if (address > top)
            claim(address, address);
    }

    // Gives back everything reserved since `mark`. Only for `reserve`d
    // bytes: a `push`ed `Frame` gives its own back.
    public void release(in Mark mark) {
        popTo(mark);
    }

    // This thread's own storage for a thread-local guest variable,
    // starting from `descriptor`'s template on this thread's own first
    // touch of it (finding 1.3). No lock: this `FrameStack`, like the
    // `Vm` that owns it, belongs to exactly one thread.
    public void[] tlsSlotFor(const(TlsDescriptor)* descriptor) {
        assert(_tls !is null, "a frame stack that runs guest code has the slots of its program");
        return _tls.slotFor(descriptor);
    }

    // Allocates aligned storage whose lifetime is the lifetime of this
    // frame stack. Used for closure objects, which can outlive the frame
    // that created them while a delegate still refers to them.
    public ubyte* allocate(in size_t size, in uint alignment) {
        import core.memory: GC, pageSize;

        if (size == 0)
            return null;
        if (alignment == 0 || alignment > pageSize)
            throw new Exception("frame stack cannot honor this alignment");

        // The garbage collector aligns each block so.
        enum alignmentOfBlock = 16;
        const padding =
            alignment > alignmentOfBlock ? alignment - alignmentOfBlock : 0;
        // Captured values can own the only references to other GC objects. Not
        // `new void[]`: a program can see the size of the block, and an array
        // has more than the bytes that compiled code asks for.
        auto allocation = GC.calloc(size + padding)[0 .. size + padding];
        _allocations ~= allocation;
        const start = -cast(size_t) allocation.ptr & (alignment - 1);
        return cast(ubyte*) allocation.ptr + start;
    }

    private void popTo(in Mark mark) {
        assert(mark <= used, "frame stack popped out of LIFO order");
        _top = _base + mark;
    }

    // Gives back everything reserved above `top`, which `top()` gave.
    pragma(inline, true)
    public void releaseTo(ubyte* top) {
        assert(top <= _top, "frame stack popped out of LIFO order");
        assert(cast(size_t) top % topAlignment == 0,
            "the top is given back as `top()` gave it, aligned");
        _top = top;
    }

    // `address` rounded up to the power of two `alignment`.
    pragma(inline, true)
    private static ubyte* alignedUp(ubyte* address, in uint alignment)
        @system @nogc nothrow pure
    {
        const mask = size_t(alignment) - 1;
        return cast(ubyte*) ((cast(size_t) address + mask) & ~mask);
    }

    private void commit(in size_t end) @system {
        import core.memory: pageSize;
        import core.sys.posix.sys.mman: PROT_READ, PROT_WRITE, mprotect;

        const needed = roundUpToPage(end);

        // Double what is committed so far until it covers `end`, capped
        // at `_reservation` (`push` already checked `end` fits there).
        // A grow step that committed exactly what the caller asked for
        // registered one GC range per page a slow-growing call chain
        // ever touched - up to about 262000 ranges for one thread's
        // 1 GiB reservation, on a process-wide list every registration
        // locks and every collection walks. Doubling makes the number
        // of grow steps, and so the number of ranges, logarithmic in
        // the reservation instead of linear in the page count
        // (finding 4).
        size_t committed = _committed;
        while (committed < needed)
            committed = committed >= _reservation / 2
                ? _reservation : committed * 2;

        if (mprotect(
                _base + _committed,
                committed - _committed,
                PROT_READ | PROT_WRITE,
            ) != 0)
            throw new Exception("could not grow the frame stack");

        // Growing used to unregister the whole committed range and then
        // register the bigger one back (`GC.removeRange` then
        // `GC.addRange`). That opened a window with nothing registered
        // for bytes that were already live - already holding a guest
        // pointer some other frame still needs - so a collection that
        // ran inside the window skipped scanning them and could free
        // storage this thread was still using. Registering only the
        // newly committed bytes, at their own base address, never
        // unregisters anything already live: the range for the bytes
        // committed so far stays registered the whole time, and the
        // fresh range covers exactly the bytes this call is about to
        // hand out for the first time - nothing in between is ever
        // dropped from the GC's sight.
        auto grown = _base + _committed;
        GC.addRange(grown, committed - _committed);
        _registeredRanges.push(grown);
        _committed = committed;
        _fastEnd = _base + (_committed < _limit ? _committed : _limit);
    }

    private static size_t roundUpToPage(in size_t value)
        @safe @nogc nothrow
    {
        import core.memory: pageSize;

        const remainder = value % pageSize;
        return remainder == 0 ? value : value + pageSize - remainder;
    }

    private static size_t roundUp(
        in size_t offset,
        in uint alignment,
    ) @safe @nogc nothrow pure {
        const mask = size_t(alignment) - 1;
        if ((alignment & mask) == 0)
            return (offset + mask) & ~mask;
        const remainder = offset % alignment;
        return remainder == 0 ? offset : offset + alignment - remainder;
    }
}


public struct ReturnPlace {
    public size_t offset = size_t.max;
    public size_t size;
    public uint alignment = 1;

    public void* bind(
        FrameStack* frames,
        void* frame,
        void* place,
    ) const @system {
        if (offset == size_t.max)
            return place;
        // A discarded MEMORY-class result still has caller-owned storage.
        if (place is null)
            place = frames.reserve(size, alignment);
        *cast(void**)(cast(ubyte*) frame + offset) = place;
        return place;
    }
}
