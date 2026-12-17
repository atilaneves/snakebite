module snakebite.language.statics.classinfo;


private:


import snakebite.frontend.ast: ClassDeclaration, Expression;
import object: TypeInfo_Class;
import snakebite.ffi.names: Linked;


// How many pointers `typeid(object)` follows from the object reference
// to its class information: the reference to the vtable, the vtable to
// the information. The vtable of an object of an interface type has the
// interface's own information in between.
public size_t typeidLoadCount(Expression object) {
    import snakebite.frontend.typefacts: baseType;

    return 2
        + (object.type.baseType.isTypeClass.sym
            .isInterfaceDeclaration !is null);
}

// The `TypeInfo_Class` built for each guest class. Every thread that
// runs guest code reads a complete entry without a lock (`find`,
// ADR-0006). An entry under construction is visible only through `in`,
// to the one thread that builds it while it holds the compiler lock:
// `RuntimeTypes.classRuntimeInfo` registers a class before its vtable and
// fields are filled, so a class that reaches itself again through a base or
// an interface finds the same object. `build` runs one construction and
// publishes everything it registered once the outermost construction
// on this thread is complete.
public struct ClassRuntimeCache {
    // Holds a `SharedTable` (finding 2.4): a copy would share its
    // storage with the original until one side grows.
    @disable this(this);

    import snakebite.host.sharedtable: SharedTable;

    private SharedTable!(ClassDeclaration, Linked!TypeInfo_Class) _published;
    // Guarded by the compiler lock (`build`).
    private Linked!TypeInfo_Class[ClassDeclaration] _pending;
    private size_t _depth;

    // A complete entry, or null.
    public Linked!TypeInfo_Class* find(ClassDeclaration declaration) {
        return declaration in _published;
    }

    // Runs `make` under the compiler lock and returns its result.
    //
    // Not a lock of this cache's own: `make` takes the compiler lock
    // (a callback entry, `CallbackBridge.entryOf`; a method's semantic),
    // and `RuntimeTypes.get` calls `build` with the compiler lock held.
    // A second lock would be taken in both orders, and two threads, one
    // in each, would wait for each other forever. The compiler lock is
    // recursive: `classRuntimeInfo` reaches `build` again, on the same
    // thread, for a base class or an interface.
    public Linked!TypeInfo_Class build(
        scope Linked!TypeInfo_Class delegate() make,
    ) {
        Linked!TypeInfo_Class info;
        run({ info = make(); });
        return info;
    }

    // Runs `work`, which can build class information (an initial image
    // does), as `build` runs `make`.
    public void run(scope void delegate() work) {
        import snakebite.frontend.compiler: withCompilerLock;

        withCompilerLock({
            ++_depth;
            scope(exit) --_depth;
            // A partial entry `work` registered (`classRuntimeInfo`
            // registers before it resolves methods and fields, so a
            // class that reaches itself finds it) must not survive a
            // throw out of the outermost construction: a later `in`
            // would then hand back an object whose vtable and fields
            // were never filled in (finding 2.6).
            scope (failure)
                if (_depth == 1)
                    _pending = null;
            work();
            if (_depth == 1)
                publish;
        });
    }

    public Linked!TypeInfo_Class* opBinaryRight(string op: "in")(
        ClassDeclaration declaration,
    ) {
        if (auto pending = declaration in _pending)
            return pending;
        return find(declaration);
    }

    public void opIndexAssign(
        Linked!TypeInfo_Class info, ClassDeclaration declaration,
    ) {
        _pending[declaration] = info;
    }

    private void publish() {
        foreach (declaration, info; _pending)
            _published.insert(declaration, info);
        _pending = null;
    }
}
