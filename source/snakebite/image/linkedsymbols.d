module snakebite.image.linkedsymbols;


private:


// A **linked symbol**, as the glossary says.
public struct LinkedSymbol {
    // As the linker names it.
    public string name;
    // Whether each thread has its own copy, which another kind of reference
    // reaches.
    public bool isThreadLocal;

    public int opCmp(in LinkedSymbol other) const @safe pure nothrow @nogc {
        import std.algorithm.comparison: cmp;

        return cmp(name, other.name);
    }
}


// The linked symbol of the record (`ModuleInfo`) that druntime starts the module
// `moduleName` with. The record of a module names those of the modules that it
// imports, and that is what makes the linker take a module that only its
// constructors need.
public LinkedSymbol moduleRecord(in string moduleName) @safe pure {
    import std.algorithm.iteration: splitter;
    import std.ascii: letters = lowercase, upperLetters = uppercase;
    import std.conv: text;

    // As the specification of D says: an identifier that was there before is
    // `Q` and the distance back to it, in base 26 with a small last digit.
    string symbol = "_D";
    size_t[string] places;
    foreach (identifier; moduleName.splitter('.')) {
        const place = symbol.length;
        if (const earlier = identifier in places) {
            const distance = place - *earlier;
            string number = text(letters[distance % letters.length]);
            for (size_t rest = distance / letters.length; rest;
                    rest /= letters.length)
                number = upperLetters[rest % letters.length] ~ number;
            symbol ~= "Q" ~ number;
        } else {
            places[identifier] = place;
            symbol ~= text(identifier.length, identifier);
        }
    }
    return LinkedSymbol(symbol ~ "12__ModuleInfoZ");
}


// An entry of the table of an image. The module of `linkedSymbolsModule` has a
// copy of this type, with the same layout.
private struct TableEntry {
    string name;
    // Null for a thread-local symbol.
    void* address;
    // The address of the copy of the calling thread, for a thread-local symbol.
    extern(C) void* function() addressOnThread;
}


// The names of the table and of its length in the image.
private enum tableSymbol = "snakebite_dependency_linked_symbols_v1";
private enum lengthSymbol = "snakebite_dependency_num_linked_symbols_v1";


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
            "pragma(mangle, %(%s%)) extern extern(C) %sbyte symbol%s;\n"
        )([symbol.name], symbol.isThreadLocal ? "" : "__gshared ", i);
        if (symbol.isThreadLocal)
            references.formattedWrite!(
                "extern(C) void* onThread%s() { return &symbol%s; }\n"
            )(i, i);
        entries.formattedWrite!"    Entry(%(%s%), %s%s),\n"(
            [symbol.name],
            symbol.isThreadLocal ? "null, &onThread" : "&symbol",
            i,
        );
    }
    Appender!string result;
    result.formattedWrite!(q{module snakebite_dependency_linked_symbols;
struct Entry {
    string name;
    void* address;
    extern(C) void* function() addressOnThread;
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
    import std.algorithm.iteration: filter, splitter;
    import std.algorithm.searching: canFind;
    import std.array: array;
    import std.string: lineSplitter;

    // GNU ld writes: undefined reference to `name'. LLD and mold write:
    // undefined symbol: name
    bool[string] undefined;
    foreach (line; linkerOutput.lineSplitter)
        if (line.canFind("undefined"))
            foreach (word; line.splitter!(c => " `'\"".canFind(c)))
                undefined[word] = true;
    return symbols.filter!(symbol => symbol.name !in undefined).array;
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
    // one that a search by name finds, and null else. The loader finds a symbol
    // that is not in the image first in the process, and then in the libraries
    // of the image. The libraries of the program go first, so the search of the
    // image by name has to find such a symbol.
    public void* resolve(in char[] name) const {
        import core.sys.linux.dlfcn: RTLD_DEFAULT;
        import core.sys.posix.dlfcn: dlsym;
        import std.range: assumeSorted;
        import std.string: toStringz;

        if (_entries.length == 0)
            return null;
        // `auto`: a range has no `const` primitives.
        auto found = _entries
            .assumeSorted!((a, b) => nameOf(a) < nameOf(b))
            .equalRange(name);
        if (found.empty)
            return null;
        const entry = found.front;
        // `auto`: the caller can write through it.
        auto address = entry.addressOnThread is null
            ? cast(void*) entry.address
            : entry.addressOnThread();
        return address is dlsym(RTLD_DEFAULT, name.toStringz) ? null : address;
    }

    private static const(char)[] nameOf(in TableEntry entry) {
        return entry.name;
    }

    private static const(char)[] nameOf(return scope const(char)[] name) {
        return name;
    }
}
