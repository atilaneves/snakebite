module snakebite.image.linkedsymbols;


private:

import std.typecons: Nullable, nullable;


// A **linked symbol**, as the glossary says.
public struct LinkedSymbol {
    // As the linker names it.
    public string name;
    // Whether each thread has its own copy, which another kind of reference
    // reaches.
    public bool isThreadLocal;
    // Whether the linker can leave its address null.
    public bool isWeakReference;

    public int opCmp(in LinkedSymbol other) const @safe pure nothrow @nogc {
        import std.algorithm.comparison: cmp;

        const byName = cmp(name, other.name);
        return byName != 0 ? byName
            : cast(int) isWeakReference - cast(int) other.isWeakReference;
    }
}


// An entry of the table of an image. The module of `linkedSymbolsModule` has a
// copy of this type, with the same layout.
private struct TableEntry {
    string name;
    // Null for a thread-local symbol.
    void* address;
    // The address of the copy of the calling thread, for a thread-local symbol.
    extern(C) void* function() addressOnThread;
    // A weak reference can have a null address after a successful link.
    bool isWeakReference;
}


// The names of the table and of its length in the image.
private enum tableSymbol = "snakebite_dependency_linked_symbols_v2";
private enum lengthSymbol = "snakebite_dependency_num_linked_symbols_v2";


// The text of the D module that refers to `symbols`, which are sorted, and puts
// the addresses that the linker gives them in the table of the image. A
// reference is what makes the linker take the member of a static library that
// defines the symbol, or give the symbol another meaning (`--wrap`). `dlsym` in
// the image cannot say which meaning that is.
public string linkedSymbolsModule(in LinkedSymbol[] symbols) {
    import std.array: Appender;
    import std.format: formattedWrite;

    Appender!string references;
    Appender!string entries;
    foreach (i, symbol; symbols) {
        // `%(%s%)` writes the name as a D string literal. The type of the
        // variable has no effect: only its address is used.
        references.formattedWrite!(
            "pragma(mangle, %(%s%)) %sextern extern(C) %sbyte symbol%s;\n"
        )([symbol.name],
            symbol.isWeakReference ? "pragma(LDC_extern_weak) " : "",
            symbol.isThreadLocal ? "" : "__gshared ", i);
        if (symbol.isThreadLocal)
            references.formattedWrite!(
                "extern(C) void* onThread%s() { return &symbol%s; }\n"
            )(i, i);
        const reference = symbol.isThreadLocal ? "null, &onThread" : "&symbol";
        entries.formattedWrite!"    Entry(%(%s%), %s%s%s, %s),\n"(
            [symbol.name],
            reference,
            i,
            symbol.isThreadLocal ? "" : ", null",
            symbol.isWeakReference,
        );
    }
    Appender!string result;
    result.formattedWrite!(q{module snakebite_dependency_linked_symbols;
struct Entry {
    string name;
    void* address;
    extern(C) void* function() addressOnThread;
    bool isWeakReference;
}
%s
export extern(C) __gshared Entry[%s] %s = [
%s];
export extern(C) __gshared size_t %s = %s;
})(
        references[], symbols.length, tableSymbol, entries[], lengthSymbol,
        symbols.length,
    );
    return result[];
}


// The symbols of `symbols` that no line of `linkerOutput`, the messages of a
// link that failed, reports as undefined.
public const(LinkedSymbol)[] definedOf(
    in LinkedSymbol[] symbols, in string linkerOutput,
) @safe {
    import std.algorithm.iteration: filter;
    import std.array: array;

    const undefined = undefinedSymbols(linkerOutput);
    return symbols.filter!(symbol => symbol.name !in undefined).array;
}


// The symbols that the linker says have no definition.
public bool[string] undefinedSymbols(in string linkerOutput) @safe {
    import std.algorithm.searching: findSplit;
    import std.string: lineSplitter;

    bool[string] undefined;
    foreach (line; linkerOutput.lineSplitter) {
        // LLD and mold print the symbol as the rest of the diagnostic.
        const symbol = line.findSplit(": undefined symbol: ")[2];
        if (symbol.length) {
            undefined[symbol] = true;
            continue;
        }
        // GNU ld and gold enclose the name in quotes.
        const reference = line.findSplit(": undefined reference to ")[2];
        if (reference.length >= 2
                && ((reference[0] == '\x60' || reference[0] == '\'')
                    && reference[$ - 1] == '\''))
            undefined[reference[1 .. $ - 1]] = true;
    }
    return undefined;
}


// The table of a loaded image, which is empty for an image without one.
public struct LinkedSymbolTable {
    private const(TableEntry)[] _entries;

    // `handle` is what the loader gave for the image.
    public static LinkedSymbolTable of(void* handle) {
        import core.sys.posix.dlfcn: dlsym;

        const length = cast(const(size_t)*) dlsym(handle, lengthSymbol.ptr);
        if (length is null)
            return LinkedSymbolTable.init;
        const start = cast(const(TableEntry)*) dlsym(handle, tableSymbol.ptr);
        return LinkedSymbolTable(start[0 .. *length]);
    }

    // The address that the linker gave the symbol `name` when that is not the
    // one that a search by name finds, or the null result of a weak reference.
    // The loader searches the process before the libraries of the image.
    // A search by name in the image gives the libraries of the program
    // priority over the process.
    public Nullable!(void*) resolve(in char[] name) const {
        import core.sys.linux.dlfcn: RTLD_DEFAULT;
        import core.sys.posix.dlfcn: dlsym;
        import std.range: assumeSorted;
        import std.string: toStringz;

        if (_entries.length == 0)
            return typeof(return).init;
        // `auto`: a range has no `const` primitives.
        auto found = _entries
            .assumeSorted!((a, b) => nameOf(a) < nameOf(b))
            .equalRange(name);
        if (found.empty)
            return typeof(return).init;
        const entry = found.front;
        // `auto`: the caller can write through it.
        auto address = entry.addressOnThread is null
            ? cast(void*) entry.address
            : entry.addressOnThread();
        if ((entry.isWeakReference && address is null)
                || address !is dlsym(RTLD_DEFAULT, name.toStringz))
            return nullable(address);
        return typeof(return).init;
    }

    private static const(char)[] nameOf(in TableEntry entry) {
        return entry.name;
    }

    private static const(char)[] nameOf(return scope const(char)[] name) {
        return name;
    }
}
