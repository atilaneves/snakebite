module snakebite.frontends.fused.modules;


private:


import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers:
    BlockIndex, ConditionIndex, DeclarationIndex, IdentifierNumber,
    ImportIndex, ModuleIndex, TemplateIndex;
import snakebite.frontends.syntax.numbertable: NumberTable;
import snakebite.frontends.syntax.parser: Parser, Validity;
import snakebite.frontends.syntax.representation: Representation;
import snakebite.frontends.syntax.versions: Versions;


// The modules of a compile: the one of the program, and those that something
// in it asked for. It is the `Lookup` of the rules for declarations: see
// `Elaboration`. It reads a module when a name is looked up in it, and a
// declaration of it when the rules demand that declaration.
package struct Modules {
    import snakebite.frontends.syntax.column: Column;

    // The module of the program.
    package enum root = ModuleIndex(0);

    @disable this(this);

    private static struct Loaded {
        private Representation* syntax;
        private Parser parser;
        // The parts of its name. The program is in no package, so it has
        // none.
        private const(IdentifierNumber)[] path;
        // The module of each import that something asked for.
        private NumberTable!(ImportIndex, ModuleIndex) imported;
    }

    private Identifiers* _identifiers;
    private const(string)[] _importPaths;
    private const(Versions.Set)* _versions;
    private Column!(Loaded*, ModuleIndex) _modules;
    // The module `object`, or none when nothing asked for it yet.
    private ModuleIndex _object;
    // The name of the program when its source has no `module` declaration.
    private IdentifierNumber _rootFileName;

    // The program is in the file `fileName`. The compile has the version
    // identifiers `versionIdentifiers`.
    package this(
        Identifiers* identifiers,
        in string fileName,
        in string[] importPaths,
        in string[] versionIdentifiers,
    ) {
        import std.path: baseName, stripExtension;

        _identifiers = identifiers;
        _importPaths = importPaths;
        _rootFileName = identifiers.numberOf(fileName.baseName.stripExtension);
        // `auto`: it gets the version identifiers.
        auto versions = new Versions.Set;
        foreach (spelling; versionIdentifiers) {
            const identifier = identifiers.numberOf(spelling);
            if (versions.find(identifier).isNone)
                versions.add(identifier, identifier);
        }
        _versions = versions;
        add(fileName, /*path*/ null);
    }

    private ModuleIndex add(
        in string fileName,
        const(IdentifierNumber)[] path,
    ) {
        // `auto`: the parser adds to it.
        auto syntax =
            new Representation(sourceOf(fileName), Versions(_versions));
        return _modules.put(
            new Loaded(syntax, Parser(syntax, _identifiers), path),
        );
    }

    // Reads the declarations of the module of the program.
    package Validity parseProgram() {
        return _modules[root].parser.parseModule;
    }

    // Reads the function body `block` of the program.
    package Validity parseBody(in BlockIndex block) {
        return _modules[root].parser.parseBody(block);
    }

    // What the rules ask: see `Elaboration`.

    package(snakebite.frontends) Representation* syntaxOf(
        in ModuleIndex module_,
    ) @safe @nogc nothrow pure {
        return _modules[module_].syntax;
    }

    package(snakebite.frontends) ModuleIndex objectModule() {
        import snakebite.failure.report: SnakebiteException;

        if (_object.isNone) {
            const IdentifierNumber[1] path = [Identifiers.WellKnown.object_];
            _object = moduleWithName(path);
            if (_object.isNone)
                throw new SnakebiteException(
                    "the import paths have no `object.d`",
                );
        }
        return _object;
    }

    package(snakebite.frontends) ModuleIndex importedModule(
        in ModuleIndex module_,
        in ImportIndex import_,
    ) {
        // `auto`: it gets the module.
        auto importer = _modules[module_];
        const known = importer.imported.find(import_);
        if (!known.isNone)
            return known;
        const imported = moduleWithName(importer.syntax.pathOf(import_));
        if (imported.isNone)
            importer.syntax.notImplementedAt(
                importer.syntax.import_(import_).start,
                "an import of a module that the import paths do not have",
            );
        importer.imported.add(import_, imported);
        return imported;
    }

    package(snakebite.frontends) bool hasImported(
        in ModuleIndex module_,
        in ImportIndex import_,
    ) {
        return fileNameOf(syntaxOf(module_).pathOf(import_)) !is null;
    }

    // The module whose name has the parts `path`, or none when no file has it.
    // An import finds its module only one time, and a program has few modules,
    // so this looks at each of them.
    private ModuleIndex moduleWithName(in IdentifierNumber[] path) {
        import snakebite.frontends.syntax.skimmer: skim;

        foreach (index; _modules.indices)
            if (_modules[index].path == path)
                return index;
        const fileName = fileNameOf(path);
        if (fileName is null)
            return ModuleIndex.init;
        const index = add(fileName, path.dup);
        if (skim(syntaxOf(index), _identifiers) == Validity.invalid)
            syntaxOf(index).notImplementedAt(
                /*position*/ 0,
                "the syntax of this imported module",
            );
        return index;
    }

    // The name of the file of a module, or null.
    private string fileNameOf(in IdentifierNumber[] path) const {
        import std.algorithm.iteration: map;
        import std.array: join;
        import std.file: exists;
        import std.path: buildPath;

        const name = path
            .map!(part => _identifiers.spellingOf(part))
            .join("/");
        foreach (importPath; _importPaths)
            foreach (end; [".di", ".d", "/package.di", "/package.d"]) {
                const fileName = importPath.buildPath(name ~ end);
                if (fileName.exists)
                    return fileName;
            }
        return null;
    }

    package(snakebite.frontends) bool areInOnePackage(
        in ModuleIndex first,
        in ModuleIndex second,
    ) const @safe @nogc nothrow pure {
        const a = _modules[first].path;
        const b = _modules[second].path;
        // A module with one part in its name is in no package.
        return a.length > 1 && b.length > 1 && a[0 .. $ - 1] == b[0 .. $ - 1];
    }

    package(snakebite.frontends) const(char)[] spellingOf(
        in IdentifierNumber identifier,
    ) const @safe @nogc nothrow pure {
        return _identifiers.spellingOf(identifier);
    }

    package(snakebite.frontends) bool isReserved(
        in IdentifierNumber identifier,
    ) const @safe @nogc nothrow pure {
        return _identifiers.isReserved(identifier);
    }

    package(snakebite.frontends) bool startsModuleName(
        in IdentifierNumber identifier,
    ) const @safe {
        const root = _modules[root].syntax;
        // `auto`: a range.
        auto declared = root.moduleName;
        const first = declared.empty
            ? _rootFileName
            : root.identifierOf(root.node(declared.front).name);
        if (identifier == first)
            return true;
        foreach (loaded; _modules.items) {
            if (loaded.path.length && loaded.path[0] == identifier)
                return true;
            foreach (index; loaded.syntax.importIndices)
                if (loaded.syntax.pathOf(index)[0] == identifier)
                    return true;
        }
        return false;
    }

    package(snakebite.frontends) void demandDeclaration(
        in ModuleIndex module_,
        in DeclarationIndex index,
    ) {
        import snakebite.frontends.syntax.declarations: parseDeclaration;

        // `auto`: the parser changes.
        auto loaded = _modules[module_];
        const declaration = loaded.syntax.declaration(index);
        if (declaration.node.isNone)
            mustBeValid(
                *loaded.syntax,
                declaration.start,
                parseDeclaration(loaded.parser, index),
            );
    }

    package(snakebite.frontends) void demandCondition(
        in ModuleIndex module_,
        in ConditionIndex index,
    ) {
        import snakebite.frontends.syntax.declarations: parseCondition;

        // `auto`: the parser changes.
        auto loaded = _modules[module_];
        const condition = loaded.syntax.condition(index);
        if (condition.node.isNone)
            mustBeValid(
                *loaded.syntax,
                condition.start,
                parseCondition(loaded.parser, index),
            );
    }

    package(snakebite.frontends) void demandBody(
        in ModuleIndex module_,
        in TemplateIndex index,
    ) {
        const syntax = syntaxOf(module_);
        if (syntax.bodyOf(index).isNone)
            mustBeValid(
                *syntax,
                syntax.bodyStart(index),
                readBody(module_, index),
            );
    }

    package(snakebite.frontends) Validity readBody(
        in ModuleIndex module_,
        in TemplateIndex index,
    ) {
        import snakebite.frontends.syntax.templates: parseTemplateBody;

        // `auto`: the parser changes.
        auto loaded = _modules[module_];
        const isRead = loaded.syntax.template_(index).block.isNone
            || !loaded.syntax.bodyOf(index).isNone;
        return isRead
            ? Validity.valid
            : parseTemplateBody(loaded.parser, index);
    }

    // The files of the compiler have no error, so this frontend does not know
    // the syntax of what is at `position`.
    private static void mustBeValid(
        ref const Representation syntax,
        in uint position,
        in Validity validity,
    ) {
        if (validity == Validity.invalid)
            syntax.notImplementedAt(
                position,
                "the syntax of this declaration",
            );
    }
}


private imported!"snakebite.frontends.syntax.source".Source sourceOf(
    in string fileName,
) {
    import snakebite.frontends.syntax.source: notImplemented, Source;
    import std.stdio: File;

    // `auto`: a read changes it.
    auto file = File(fileName, "rb");
    // An index of the representation has 32 bits.
    if (file.size >= uint.max)
        notImplemented("a source file of 4 GiB", fileName);
    // `auto`: it gets the bytes of the file.
    auto text = new char[cast(size_t) file.size + 1];
    const read = file.rawRead(text[0 .. $ - 1]);
    text[read.length .. $] = Source.end;
    return Source(fileName, text);
}
