module snakebite.frontends.fused.modules;


private:


import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbertable: NumberTable;
import snakebite.frontends.syntax.parser: Validity;
import snakebite.frontends.syntax.representation: Representation;


// The modules of a compile: the one of the program, and those that something
// in it asked for. It is the host of the rules for declarations. It reads a
// module when a name is looked up in it, and a declaration of it when the
// rules demand that declaration.
package struct Modules {
    // The number of the module of the program.
    package enum uint root = 0;

    @disable this(this);

    private static struct Loaded {
        private Representation* syntax;
        // The numbers of the parts of its name. The program is in no package.
        private const(uint)[] path;
        // From the index of an import to the number of the module.
        private NumberTable imported;
    }

    private Identifiers* _identifiers;
    private const(string)[] _importPaths;
    private NumberTable _versions;
    private Loaded*[] _modules;
    // The number of the module `object`, when something asked for it.
    private uint _object = NumberTable.none;

    package this(
        Identifiers* identifiers, in string fileName,
        in string[] importPaths, in string[] versionIdentifiers,
    ) {
        _identifiers = identifiers;
        _importPaths = importPaths;
        foreach (spelling; versionIdentifiers) {
            const number = identifiers.numberOf(spelling);
            if (_versions.find(number) == NumberTable.none)
                _versions.add(number, number);
        }
        add(fileName, null);
    }

    private uint add(in string fileName, const(uint)[] path) {
        import snakebite.frontends.syntax.versions: Versions;

        // The object that has `_versions` does not move after the compile
        // starts.
        auto versions = (() @trusted => Versions(&_versions))();
        auto syntax = new Representation(sourceOf(fileName), versions);
        _modules ~= new Loaded(syntax, path);
        return cast(uint) _modules.length - 1;
    }

    // What the rules ask: see `Elaboration`.

    package(snakebite.frontends) Representation* syntaxOf(in uint module_) {
        return _modules[module_].syntax;
    }

    package(snakebite.frontends) uint objectModule() {
        if (_object == NumberTable.none) {
            const uint[1] path = [_identifiers.numberOf("object")];
            _object = moduleWithName(path);
            if (_object == NumberTable.none)
                throw new Exception("the import paths have no `object.d`");
        }
        return _object;
    }

    package(snakebite.frontends) uint importedModule(
        in uint module_, in uint import_,
    ) {
        const known = _modules[module_].imported.find(import_);
        if (known != NumberTable.none)
            return known;
        const syntax = syntaxOf(module_);
        const number = moduleWithName(syntax.pathOf(import_));
        if (number == NumberTable.none)
            syntax.source.notImplemented(syntax.imports[import_].start,
                "an import of a module that the import paths do not have");
        _modules[module_].imported.add(import_, number);
        return number;
    }

    package(snakebite.frontends) bool hasImported(
        in uint module_, in uint import_,
    ) {
        return fileOf(syntaxOf(module_).pathOf(import_)) !is null;
    }

    // The number of the module whose name has the parts `path`, or
    // `NumberTable.none` when no file has it. An import finds its module only
    // one time, and a program has few modules, so this looks at each of them.
    private uint moduleWithName(in uint[] path) {
        import snakebite.frontends.syntax.parser: Validity;
        import snakebite.frontends.syntax.skimmer: skim;

        foreach (number, loaded; _modules)
            if (loaded.path == path)
                return cast(uint) number;
        const fileName = fileOf(path);
        if (fileName is null)
            return NumberTable.none;
        const number = add(fileName, path.dup);
        auto syntax = syntaxOf(number);
        if (skim(syntax, _identifiers) == Validity.invalid)
            syntax.source.notImplemented(
                0, "the syntax of this imported module");
        return number;
    }

    // The name of the file of a module, or null.
    private string fileOf(in uint[] path) {
        import std.algorithm.iteration: map;
        import std.array: join;
        import std.file: exists;
        import std.path: buildPath;

        const name = path.map!(part => _identifiers.spellingOf(part))
            .join("/").idup;
        foreach (importPath; _importPaths)
            foreach (end; [".di", ".d", "/package.di", "/package.d"]) {
                const fileName = importPath.buildPath(name ~ end);
                if (fileName.exists)
                    return fileName;
            }
        return null;
    }

    package(snakebite.frontends) bool areInOnePackage(
        in uint first, in uint second,
    ) const {
        const a = _modules[first].path;
        const b = _modules[second].path;
        return a.length > 1 && b.length > 1 && a[0 .. $ - 1] == b[0 .. $ - 1];
    }

    package(snakebite.frontends) const(char)[] spellingOf(
        in uint identifier,
    ) const {
        return _identifiers.spellingOf(identifier);
    }

    package(snakebite.frontends) void demandDeclaration(
        in uint module_, in uint declaration,
    ) {
        import snakebite.frontends.syntax.declarations: parseDeclaration;
        import snakebite.frontends.syntax.representation: Declaration;

        auto syntax = syntaxOf(module_);
        const item = syntax.declarations[declaration];
        if (item.node == Declaration.none)
            mustBeValid(syntax, item.start,
                parseDeclaration(syntax, _identifiers, declaration));
    }

    package(snakebite.frontends) void demandCondition(
        in uint module_, in uint condition,
    ) {
        import snakebite.frontends.syntax.declarations: parseCondition;
        import snakebite.frontends.syntax.representation: Declaration;

        auto syntax = syntaxOf(module_);
        const item = syntax.conditions[condition];
        if (item.node == Declaration.none)
            mustBeValid(syntax, item.start,
                parseCondition(syntax, _identifiers, condition));
    }

    package(snakebite.frontends) void demandBody(
        in uint module_, in uint template_,
    ) {
        import snakebite.frontends.syntax.representation: Block;

        auto syntax = syntaxOf(module_);
        const block = syntax.blocks[syntax.templates[template_].block];
        if (block.firstNode == Block.noNode)
            mustBeValid(syntax, block.textStart,
                readBody(module_, template_));
    }

    // Reads the body of a template if nothing did before.
    package(snakebite.frontends) Validity readBody(
        in uint module_, in uint template_,
    ) {
        import snakebite.frontends.syntax.representation: Block;
        import snakebite.frontends.syntax.templates: parseTemplateBody;

        auto syntax = syntaxOf(module_);
        const block = syntax.blocks[syntax.templates[template_].block];
        return block.firstNode == Block.noNode
            ? parseTemplateBody(syntax, _identifiers, template_)
            : Validity.valid;
    }

    // The files of the compiler have no error, so this frontend does not know
    // the syntax of what is at `position`.
    private static void mustBeValid(
        in Representation* syntax, in uint position, in Validity validity,
    ) {
        if (validity == Validity.invalid)
            syntax.source.notImplemented(
                position, "the syntax of this declaration");
    }
}


private imported!"snakebite.frontends.syntax.source".Source sourceOf(
    in string fileName,
) {
    import snakebite.frontends.syntax.source: notImplemented, Source;
    import std.stdio: File;

    auto file = File(fileName, "rb");
    // An index of the representation has 32 bits.
    if (file.size >= uint.max)
        notImplemented("a source file of 4 GiB", fileName);
    auto text = new char[cast(size_t) file.size + 1];
    const read = file.rawRead(text[0 .. $ - 1]);
    text[read.length .. $] = Source.end;
    return Source(fileName, text);
}
