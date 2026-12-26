module snakebite.frontends.fused.typedata;


private:


import snakebite.backends.bytecode.program: Module, Program;
import snakebite.native.address: Address;


// Writes type information into the data of `_module`: the `Data` of
// `snakebite.language.statics.typedata`.
package struct TypeData {
    private Program* _program;
    private Module* _module;

    public T newObject(T)() if (is(T == class)) {
        import snakebite.language.statics.typedata: vtableSymbol;
        import snakebite.native.address: Target;
        import snakebite.native.value: TypeFacts;

        const initial = T.classinfo.m_init;
        // `auto`: it gets its bytes.
        auto placed = _module.reserveData(
            TypeFacts(initial.length, (void*).alignof),
        );
        (cast(ubyte[]) placed.bytes)[] = cast(const(ubyte)[]) initial;
        // `auto`: the store changes the name.
        auto vtable = _program.plans.names.named(vtableSymbol!T);
        storeReference(placed.ptr, Address(Target.Kind.hostSymbol, vtable));
        return cast(T) placed.ptr;
    }

    public void storeReference(void* place, in Address address) {
        *cast(size_t*) place = _program.plans.wordOf(address.target);
    }

    public void storeString(void* place, in char[] text) {
        *cast(const(char)[]*) place = zeroTerminated(text);
    }

    // The initial value of an enum of `size` bytes, which `write` sets.
    public void storeInitial(Write)(
        ref void[] place,
        in imported!"snakebite.native.value".TypeFacts facts,
        scope Write write,
    ) {
        // `auto`: it gets its bytes.
        auto placed = _module.reserveData(facts);
        write(cast(ubyte[]) placed.bytes);
        place = placed.bytes;
    }

    // A copy of `text` in the memory of the program. A zero is after it, as
    // after a literal.
    private const(char)[] zeroTerminated(in char[] text) {
        enum numZeros = 1;
        // `auto`: it gets its bytes.
        auto copy = cast(char[]) _program.store.newString(
            text.length + numZeros,
        );
        copy[0 .. text.length] = text;
        return copy[0 .. text.length];
    }
}
