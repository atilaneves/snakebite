module snakebite.ffi.callplanstore;


private:

import snakebite.ffi.callback: CallbackBridge, CallbackHandler;
import snakebite.ffi.callplan: CallPlan, NativeSignature, Pending, planOf;
import snakebite.ffi.names: asksProcess, chosenCopy, DefinitionHere,
    GuestFunction, Linked, Name, Names;
import snakebite.ffi.symbol: Resolver;
import snakebite.image.dependency: DependencyImage;
import snakebite.image.rootexports: RootBinding;
import snakebite.native.address: DatumRef, Target;
import snakebite.native.staticstore: startOf;
import std.array: Appender;
import std.sumtype: match;
import std.typecons: Flag, No, Yes;


// The owner of the call plans of one backend, of the resolver that they bind
// symbols with and of the callback bridge. It holds nothing of the frontend.
// A struct that its owner holds by value: its address, and the addresses of
// what it owns, do not change.
public struct CallPlanStore {
    @disable this(this);

    // `image` is the dependency image that symbols resolve in, or null. The
    // owner must outlive this.
    public this(const(DependencyImage)* image) {
        resolver = Resolver(image);
    }

    // A word of the program that refers to the name `target`.
    private struct NamedWord {
        size_t* place;
        Target target;
    }

    // Whether the program gets its dependency image after the compile
    // (`expectImage`).
    private bool _expectsImage;
    // The words that `useImage` writes again. The relocations of the program
    // cannot say them: the code of a function drops its relocations when it is
    // ready to run (`Program.complete`), because the compiler writes the ones
    // of the next function in the same memory, and a word of the data of a type
    // has none.
    private Appender!(NamedWord[]) _namedWords;

    // The program gets a dependency image when it is compiled (`useImage`).
    // Until then, a symbol has the address that the process gives, which the
    // compile can need for code that runs while the program compiles.
    public void expectImage() @safe @nogc nothrow pure {
        _expectsImage = true;
    }

    // `image` is the dependency image that symbols resolve in, or null, for a
    // program that expects one and did not run yet. The image goes before the
    // process, so each symbol is looked up again. As with the image of the
    // constructor, the owner must outlive this.
    public void useImage(const(DependencyImage)* image) {
        import core.atomic: atomicLoad, atomicStore;

        resolver = Resolver(image);
        _expectsImage = false;
        names.forgetAddresses;
        // `auto`: the loop changes it. Without `shared`: a plan in the list is
        // changed by no other thread before the program runs.
        for (auto entry = cast(PlanEntry*) atomicLoad(_plans);
                entry !is null; entry = entry.next) {
            if (entry.pending.name is null)
                continue;
            entry.plan.pending = &entry.pending;
            entry.plan.bindAddress(null);
        }
        shared(PlanEntry)* none;
        atomicStore(_boundPlans, none);
        bindNewPlans;
        foreach (word; _namedWords[])
            putWord(word.place, word.target);
        _namedWords = typeof(_namedWords).init;
    }

    // Writes the word that refers to `target` at `place`, which stays until
    // the program has its dependency image.
    public void putWord(size_t* place, in Target target) {
        if (!isNamed(target)) {
            *place = addressOfTarget(target);
            return;
        }
        *place = wordOfName(target);
        if (_expectsImage)
            _namedWords ~= NamedWord(place, target);
    }

    // A stored callback for a root definition uses the original native
    // address when the image exposes that definition.
    public size_t addressOfTarget(in Target target) {
        if (target.kind == Target.Kind.callbackEntry && callbacks !is null)
            return cast(size_t) callbacks.originalOf(
                cast(const(void)*) target.address);
        return target.address;
    }

    // The root definition uses the entry of the guest function `word`.
    public const(void)* bindRoot(const(void)* word, const(RootBinding)* root) {
        return callbacks.bindRoot(word, root);
    }

    // The resolver of the symbols that the call plans bind to.
    public Resolver resolver;

    // The names of the symbols that the program refers to.
    public Names names;

    // The address of the symbol `name`: the one place where a program that
    // a compile to RAM made, or that a load read, finds the address of a
    // symbol that it names. The answer is kept in the name. A symbol that no
    // object defines is an error that names the symbol and its declaration.
    public void* addressOf(Name* name) {
        if (auto address = addressIfPresent(name))
            return address;
        const symbol = symbolOf(name);
        throw missing(symbol.symbol, symbol.declaredBy);
    }

    // A weak reference that no object defines has a null address.
    public void* addressOfReference(Name* name) {
        return name.isWeakReference ? addressIfPresent(name) : addressOf(name);
    }

    // As `addressOf`, but null for a symbol that no object defines. The order
    // is that of a linker: a function or a datum that an SBC file defines
    // (`Names.defineHere`), then, for any other symbol, the copy that
    // `chosenCopy` decides, which is the process or the program's copy: the
    // own copy (`Names.namedWithOwn`) or a weak datum of an SBC file
    // (`asksProcess`).
    public void* addressIfPresent(Name* name) {
        import core.atomic: atomicLoad, atomicStore, MemoryOrder;

        auto found = cast(void*) atomicLoad!(MemoryOrder.acq)(name.address);
        if (found is null) {
            if (auto adjusted = name.adjusted) {
                auto code = addressIfPresent(adjusted.code);
                found = code is null
                    ? Name.absent
                    : cast(void*) callbacks.adjustedEntryOf(
                        code,
                        adjusted.signature,
                        adjusted.adjustment,
                    );
                atomicStore!(MemoryOrder.rel)(
                    name.address, cast(shared(void*)) found);
            }
            else
                found = keptAddressOfSymbol(name);
        }
        return found is Name.absent ? null : found;
    }

    // The address that `name`, which no adjustment reaches, keeps for its
    // symbol (`addressIfPresent`). The process is asked only when its copy
    // can be the one that the program uses, and outside the lock of `keep`.
    private void* keptAddressOfSymbol(Name* name) {
        const here = names.definitionHere(name.symbol);
        if (here !is null)
            if (auto redirect = resolver.redirected(name.symbol))
                return names.keep(name, (own) => redirect + name.distance);
        // `auto`: `chosenCopy` takes a mutable pointer.
        auto processCopy = here.asksProcess
            ? resolver.resolve(name.symbol)
            : null;
        return names.keep(name, (own) {
            // `auto`: the address that `keep` takes is mutable.
            auto copy = here.chosenCopy(
                processCopy, own, &addressOfDefinition,
            );
            return copy is null ? Name.absent : copy + name.distance;
        });
    }

    // The address of `definition`, which an SBC file holds: host code calls
    // a guest function through its callback entry.
    private void* addressOfDefinition(in DefinitionHere definition) {
        return definition.match!(
            (in GuestFunction guest) => cast(void*) callbacks.originalOf(
                callbacks.entryOf(guest.code)),
            (in DatumRef datum) => cast(void*) startOf(datum),
        );
    }

    // The guest function that an SBC file defines for the code that `plan`
    // names (`Names.defineHere`), or null when the program asks the process
    // for the symbol (`asksProcess`) or no function defines it.
    public const(void)* guestDefinitionOf(const(CallPlan)* plan) const {
        const name = plan.name;
        if (name is null)
            return null;
        const here = names.definitionHere(name.symbol);
        if (here.asksProcess || resolver.redirected(name.symbol) !is null)
            return null;
        return here.definition.match!(
            (in GuestFunction guest) => guest.code,
            (in DatumRef datum) => cast(const(void)*) null,
        );
    }

    // The name of the symbol that `name` reaches: an entry that host code
    // calls with an adjustment reaches its code.
    private static Name* symbolOf(Name* name) @safe pure nothrow @nogc {
        return name.adjusted ? name.adjusted.code : name;
    }

    // This thread's copy of the thread-local symbol `symbol`, or null when the
    // program makes it from its own template. `copyOf` gives this thread's
    // copy for a definition in an SBC file (`chosenCopy`). The answer is never
    // kept in a `Name`: it is wrong for every other thread.
    public void* threadLocalCopy(CopyOf)(
        in char[] symbol, scope CopyOf copyOf,
    ) const {
        const here = names.definitionHere(symbol);
        if (here !is null)
            if (auto redirect = resolver.redirected(symbol))
                return redirect;
        // `auto`: `chosenCopy` takes a mutable pointer.
        auto processCopy = here.asksProcess
            ? resolver.resolveThreadLocal(symbol)
            : null;
        enum noOwnCopy = null;
        return here.chosenCopy(processCopy, noOwnCopy, copyOf);
    }

    // `linked` as the program uses it when it runs: a name gives the
    // address of its symbol.
    public T ready(T)(Linked!T linked) {
        auto name = linked.name;
        if (name is null)
            return linked.held;
        static if (is(T == E[], E))
            return (cast(E*) addressOfReference(name))[0 .. linked.length];
        else
            return cast(T) addressOfReference(name);
    }

    // The word that refers to `target`, which is a name (`isNamed`), in a
    // program made ready to run: the address of its symbol, or the table or
    // the record of an interface of the class information that it names. A
    // symbol that no object defines is no error here: the word is an address
    // where a use of the symbol fails (`absentReferenceOf`), as a call of the
    // symbol fails only when it runs (`bound`). Before the program has its
    // dependency image, the word of such a symbol is not an address to use: it
    // is another one than null and than that of each other symbol.
    public size_t wordOfName(in Target target) {
        import snakebite.failure.report: SnakebiteException;
        import snakebite.native.address: interfaceWordOf;

        auto name = cast(Name*) target.address;
        const address = addressIfPresent(name);
        if (address is null) {
            if (_expectsImage)
                return cast(size_t) name;
            return name.isWeakReference ? 0 : cast(size_t) absentReferenceOf(name);
        }
        if (target.kind == Target.Kind.hostSymbol)
            return cast(size_t) address;
        const info = cast(const(TypeInfo_Class)) address;
        if (target.index >= info.interfaces.length)
            throw new SnakebiteException(
                "the program file names an interface that a class does not "
                ~ "have");
        return interfaceWordOf(target.kind, info, target.index);
    }

    // The word that a reference to the symbol `name`, which no object
    // defines, holds in a program made ready to run: an address where a use
    // of the symbol fails with the failure that names the symbol and its
    // declaration (`snakebite.ffi.names.absentAddressOf`).
    private void* absentReferenceOf(Name* name) {
        import snakebite.ffi.names: absentAddressOf;

        auto symbol = symbolOf(name);
        auto start = absentAddressOf(
            symbol.symbol,
            () => missingText(symbol.symbol, symbol.declaredBy),
        );
        return start + symbol.distance;
    }

    // Whether the word that refers to `target` is found only when the
    // program is made ready to run.
    public bool isNamed(in Target target) const @trusted nothrow @nogc {
        with (Target.Kind) switch (target.kind) {
            case hostSymbol:
            case interfaceTable:
            case interfaceRecord:
                return names.nameAt(cast(const(void)*) target.address) !is null;
            default:
                return false;
        }
    }

    // The failure of a symbol `symbol` that no object defines, as the link
    // of a native build reports it: the one place that makes it.
    // `declaredBy` names the declaration, when there is one.
    public static Exception missing(in char[] symbol, in char[] declaredBy) {
        return new Exception(missingText(symbol, declaredBy));
    }

    private static string missingText(in char[] symbol, in char[] declaredBy) {
        import std.conv: text;

        const declaration = declaredBy.length
            ? text(" declared by `", declaredBy, "`")
            : "";
        return text(
            "ffi cannot resolve the symbol `",
            symbol,
            "`",
            declaration,
            ": it is not in this process",
        );
    }

    // The registry of the guest function words, and the owner of their
    // callback entries (ADR-0003). Null until `bindCallbacks`. It stays a
    // heap block, reached by pointer: plans and the entries of the host
    // code point to it, and it keeps its owner reachable.
    public CallbackBridge* callbacks;

    // The owner binds the bridge before any plan is prepared. `owner` is
    // what `handler` gets back with each callback.
    public void bindCallbacks(
        CallbackHandler handler, void* owner,
        void function(void*, const(void)*) prepare = null,
    ) {
        callbacks = new CallbackBridge(handler, owner, prepare);
    }

    // A plan with the inputs that `plan` made it from: the file of a
    // program holds these, and a load makes the plan again from them.
    private struct PlanEntry {
        CallPlan plan;
        NativeSignature signature;
        Pending pending;
        PlanEntry* next;
    }
    // The prepared plans, newest first. Threads that run guest code prepare
    // plans without a lock, so a plan joins the list with a compare and
    // swap.
    private shared(PlanEntry)* _plans;
    // The newest plan that `bindNewPlans` bound with the plans older than it.
    private shared(PlanEntry)* _boundPlans;

    // Whether no plan was made.
    public bool isEmpty() const @safe nothrow pure @nogc {
        return _plans is null;
    }

    // A plan that lays out the call of `signature` to the code that `name`
    // names, kept for the life of this. A null `name` is a plan with no code
    // to call.
    //
    // The plan holds the name of the code, not its address: `bound` binds it
    // at the first call, as the dynamic linker binds a PLT entry, or throws
    // `failure`, or, when `failure` is empty, the failure of a symbol that no
    // object defines (`addressOf`). With no `name` the plan is not laid out,
    // and `bound` always throws `failure`. Every plan of this store is made
    // here, so the plans of a load are the plans of a compile.
    public CallPlan* plan(
        NativeSignature signature, Name* name = null, string failure = null,
    ) {
        return planAt(signature, name, null, failure);
    }

    // As `plan`, for the symbol `symbol`, which a declaration with the name
    // `declaredBy` stands for.
    public CallPlan* planOfSymbol(
        NativeSignature signature,
        in char[] symbol,
        in char[] declaredBy,
    ) {
        // `auto`: the plan finds the address of the symbol at the first call.
        auto name = names.named(symbol, /*distance*/ 0, declaredBy);
        return plan(signature, name);
    }

    // As `plan`, for a caller that found the address of `name` itself:
    // `address` is what `addressOf` answered.
    public CallPlan* planAt(
        NativeSignature signature, Name* name, void* address,
        string failure = null,
    ) {
        import core.atomic: atomicLoad, cas;

        auto entry = new PlanEntry;
        entry.signature = signature;
        entry.pending = Pending(name, failure, &this);
        if (name !is null || failure.length == 0)
            entry.plan = planOf(signature, address, callbacks);
        if (address is null && (name !is null || failure.length != 0))
            entry.plan.pending = &entry.pending;
        // Plans are only pushed, never popped or reused, so a head that
        // compares equal is the same node: no ABA.
        shared(PlanEntry)* head;
        do {
            head = atomicLoad(_plans);
            entry.next = cast(PlanEntry*) head;
        } while (!cas(&_plans, head, cast(shared(PlanEntry)*) entry));
        return &entry.plan;
    }

    // The plans, oldest first, with the name of the code and the failure
    // text of `plan` that made each.
    public void eachPlan(
        scope void delegate(const(CallPlan)*, in NativeSignature, Name*,
            in string) visit,
    ) const {
        import core.atomic: atomicLoad;
        import std.algorithm: reverse;

        const(PlanEntry)*[] entries;
        for (auto entry = cast(const(PlanEntry)*) atomicLoad(_plans);
                entry !is null; entry = entry.next)
            entries ~= entry;
        foreach (entry; entries.reverse)
            visit(&entry.plan, entry.signature, cast(Name*) entry.pending.name,
                entry.pending.failure);
    }

    // `plan` with its code address set, which is `plan` itself when it has
    // one. The code of a symbol that the process did not have when the plan
    // was made is bound here, at the first call of the plan: this throws the
    // failure text of the plan if the symbol is still absent. A call of a bound
    // plan runs the one test of its address.
    public static const(CallPlan)* bound(return const(CallPlan)* plan) {
        if (plan.address !is null || plan.pending is null)
            return plan;
        return bind(plan);
    }

    // Binds each plan made since the last call when this process has the
    // symbol that it names, as a function that calls it is made ready to
    // run: a first call can then run where no allocation is allowed, in a
    // finalizer. A plan whose symbol no object defines stays unbound, and
    // its call throws the failure. A plan of a symbol that an SBC file
    // defines is not bound here: a call to that name is connected to the
    // bytecode of the definition (`CallSite.connect`), and only a native site
    // uses the entry through which native code calls the definition
    // (`bindDefinedHere`). A plan is bound once; threads that bind the same
    // plan write the same address.
    pragma(inline, true)
    public void bindNewPlans() {
        import core.atomic: atomicLoad, MemoryOrder;

        // Inline: each function that is made ready to run asks, and most
        // find no new plan.
        auto head = atomicLoad!(MemoryOrder.acq)(_plans);
        auto bound = atomicLoad!(MemoryOrder.acq)(_boundPlans);
        if (head !is bound)
            bindPlans(head, bound);
    }

    private void bindPlans(
        shared(PlanEntry)* head, shared(PlanEntry)* bound,
    ) {
        import core.atomic: cas;

        for (auto entry = cast(PlanEntry*) head;
                entry !is null && entry !is cast(PlanEntry*) bound;
                entry = entry.next)
            bindIfPresent!(No.definedHere)(&entry.plan);
        cas(&_boundPlans, bound, head);
    }

    // Binds `plan`, which a native site holds, when an SBC file defines the
    // symbol that it names, as the function of the site is made ready to
    // run: `bindNewPlans` leaves such a plan unbound. The address is the
    // entry through which native code calls the definition.
    public static void bindDefinedHere(const(CallPlan)* plan) {
        bindIfPresent!(Yes.definedHere)(plan);
    }

    // Binds `plan` when the process or an SBC file has the symbol that it
    // names, and an SBC file defines the symbol only if `definedHere`.
    private static void bindIfPresent(Flag!"definedHere" definedHere)(
        const(CallPlan)* plan,
    ) {
        const name = plan.name;
        if (plan.address !is null || name is null)
            return;
        auto store = cast(CallPlanStore*) plan.pending.store;
        if ((store.names.definitionHere(name.symbol) !is null) != definedHere)
            return;
        if (auto address = store.addressIfPresent(cast(Name*) name))
            plan.bindAddress(address);
    }

    private static const(CallPlan)* bind(return const(CallPlan)* plan) {
        const pending = plan.pending;
        auto name = cast(Name*) pending.name;
        auto store = cast(CallPlanStore*) pending.store;
        if (name is null || pending.failure.length != 0
                && store.addressIfPresent(name) is null)
            throw new Exception(pending.failure);
        plan.bindAddress(store.addressOfReference(name));
        return plan;
    }
}
