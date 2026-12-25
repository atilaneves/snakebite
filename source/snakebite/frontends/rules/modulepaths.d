module snakebite.frontends.rules.modulepaths;


private:


import snakebite.frontends.rules.hashindex: HashIndex;
import snakebite.frontends.syntax.column: Column;
import snakebite.frontends.syntax.numbers: IdentifierNumber, Number;


// The number of a **module path**: the name of a module or of a package with
// all its parts, such as `std.range.primitives` or `std.range`.
package(snakebite.frontends) alias ModulePath = Number!"module path";


// The module paths of a compile. Each has one number, so that a comparison of
// two of them is one of two numbers.
package(snakebite.frontends) struct ModulePaths {
    @safe nothrow pure:

    private static struct Item {
        // The path without the last part, or none.
        private ModulePath _package;
        private IdentifierNumber _name;
    }

    private Column!(Item, ModulePath) _items;
    private HashIndex!ModulePath _index;

    @disable this(this);
    @disable this();

    // `numExpected` is an estimate of the number of paths.
    package(snakebite.frontends) this(in size_t numExpected) {
        _items = typeof(_items)(numExpected);
        _index = HashIndex!ModulePath(numExpected);
    }

    // The path `name` in the package `package_`, which can be none.
    package(snakebite.frontends) ModulePath pathIn(
        in ModulePath package_,
        in IdentifierNumber name,
    ) {
        import snakebite.frontends.syntax.numbertable: mixed;

        const item = Item(package_, name);
        const hash = mixed(package_.value, name.value);
        const known =
            _index.find(hash, (in ModulePath path) => _items[path] == item);
        if (!known.isNone)
            return known;
        const path = _items.put(item);
        _index.add(hash, path);
        return path;
    }

    // The path with the parts `parts`.
    package(snakebite.frontends) ModulePath pathOf(
        in IdentifierNumber[] parts,
    ) {
        // Not `auto`, which is `const` here: it gets each part.
        ModulePath path;
        foreach (part; parts)
            path = pathIn(path, part);
        return path;
    }

    // The package that the module or the package `path` is in, or none.
    package(snakebite.frontends) ModulePath packageOf(in ModulePath path) const
        @nogc
    {
        return _items[path]._package;
    }

    // Whether `path` is `outer`, or is in the package `outer`.
    package(snakebite.frontends) bool isIn(
        in ModulePath path,
        in ModulePath outer,
    ) const @nogc {
        // Not `auto`, which is `const` here: it goes out.
        ModulePath around = path;
        while (!around.isNone && around != outer)
            around = _items[around]._package;
        return !around.isNone;
    }

    package(snakebite.frontends) IdentifierNumber nameOf(in ModulePath path)
        const @nogc
    {
        return _items[path]._name;
    }

    package(snakebite.frontends) const(ModulePath) next() const @nogc {
        return _items.next;
    }
}
