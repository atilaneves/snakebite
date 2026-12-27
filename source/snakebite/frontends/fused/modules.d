module snakebite.frontends.fused.modules;


private:


import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.mixins: MixedText;
import snakebite.frontends.syntax.numbers:
    ConditionIndex, DeclarationIndex, IdentifierNumber,
    ImportIndex, ModuleIndex, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.numbertable: NumberTable;
import snakebite.frontends.syntax.parser: Parser, Validity;
import snakebite.frontends.syntax.representation: Representation;
import snakebite.frontends.syntax.versions: Versions;


// The modules of a compile: the one of the program, and those that something
// in it asked for. It is the `Lookup` of the rules for declarations: see
// `Elaboration`. It reads a module when a name is looked up in it, and a
// declaration of it when the rules demand that declaration.
package(snakebite.frontends) struct Modules {
    import snakebite.frontends.syntax.column: Column;

    // The module of the program.
    package enum root = ModuleIndex(0);

    @disable this(this);

    private static struct Loaded {
        private Representation* _syntax;
        alias _syntax this;
        private Parser _parser;
        // The parts of its name.
        private const(IdentifierNumber)[] _path;
        // The module of each import that something asked for.
        private NumberTable!(ImportIndex, ModuleIndex) _imported;
        // Where each line starts. It is empty until something asks for a line.
        private uint[] _lineStarts;

        private Validity parseModule() {
            return _parser.parseModule;
        }
    }

    private Identifiers* _identifiers;
    private const(string)[] _importPaths;
    private const(Versions.Set)* _versions;
    private Column!(Loaded*, ModuleIndex) _modules;
    // Gets the name of the file of each imported module before the read of it,
    // or null when no file has the module.
    // A delegate: with a template parameter, the modules and each user of them
    // would be templates.
    private void delegate(string) _onImportedFile;
    // Called for each `pragma(msg)`. Prints what dmd prints for the program.
    private void delegate() _onMessage;
    // The module `object`, or none when nothing asked for it yet.
    private ModuleIndex _object;

    // The program is in the file `fileName`. The compile has the version
    // identifiers `versionIdentifiers`.
    package this(
        Identifiers* identifiers,
        in string fileName,
        in string[] importPaths,
        in string[] versionIdentifiers,
        void delegate(string) onImportedFile,
        void delegate() onMessage,
    ) {
        import std.path: baseName, stripExtension;

        _identifiers = identifiers;
        _importPaths = importPaths;
        _onImportedFile = onImportedFile;
        _onMessage = onMessage;
        // `auto`: it gets the version identifiers.
        auto versions = new Versions.Set;
        foreach (spelling; versionIdentifiers) {
            const identifier = identifiers.numberOf(spelling);
            if (versions.find(identifier).isNone)
                versions.add(identifier, identifier);
        }
        _versions = versions;
        // The program has this name when its source declares none.
        const name = identifiers.numberOf(fileName.baseName.stripExtension);
        add(fileName, [name]);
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
        import std.algorithm.iteration: map;
        import std.array: array;

        // `auto`: it changes.
        auto program = _modules[root];
        const validity = program.parseModule;
        // The name can then have a part that is no identifier.
        if (validity != Validity.valid)
            return validity;
        // `auto`: a range.
        auto declared = program.moduleName;
        if (!declared.empty)
            program._path = declared
                .map!(node => program.identifierOf(program.node(node).name))
                .array;
        checkProgramName;
        return validity;
    }

    // Stops when the name of the program is also the one of a module or of a
    // package in the import paths, or starts with the one of a module there.
    // dmd refuses the program when it reads that module, and it reads each
    // module that another one of the compile imports: always `object`, for
    // example, and all that `object` imports.
    private void checkProgramName() {
        import std.algorithm.iteration: map;
        import std.algorithm.searching: any;
        import std.array: join;
        import std.file: exists;
        import std.path: absolutePath, buildNormalizedPath, buildPath;

        const program = _modules[root];
        const path = program._path;
        string fileNameIn(in string importPath, in size_t numParts) {
            return importPath.buildPath(path[0 .. numParts]
                .map!(part => _identifiers.spellingOf(part))
                .join("/"));
        }
        // Most programs have a name that nothing in the import paths starts
        // with.
        enum ends = ["", ".d", ".di"];
        const isFree = !_importPaths.any!(
            importPath => ends
                .any!(end => (fileNameIn(importPath, 1) ~ end).exists)
        );
        if (isFree)
            return;

        const own = program.fileName.absolutePath.buildNormalizedPath;
        bool isOther(in string fileName) {
            return fileName !is null
                && fileName.absolutePath.buildNormalizedPath != own;
        }
        // `auto`: a loop changes it.
        auto isTaken = _importPaths
            .any!(importPath => fileNameIn(importPath, path.length).exists);
        foreach (numParts; 1 .. path.length + 1)
            isTaken |= isOther(fileNameOf(path[0 .. numParts]));
        if (isTaken)
            program.notImplementedAt(
                /*position*/ 0,
                "a program with a name that the import paths have",
            );
    }

    // What the rules ask: see `Elaboration`.

    package(snakebite.frontends) Representation* syntaxOf(
        in ModuleIndex module_,
    ) @safe @nogc nothrow pure {
        return _modules[module_]._syntax;
    }

    // The parts of the name of the module.
    package(snakebite.frontends) const(IdentifierNumber)[] nameOf(
        in ModuleIndex module_,
    ) const @safe @nogc nothrow pure {
        return _modules[module_]._path;
    }

    package(snakebite.frontends) bool isRoot(in ModuleIndex module_) const
        @safe @nogc nothrow pure
    {
        return module_ == root;
    }

    // The line of the byte at `position`. A function can have many checks that
    // fail with their line, so the lines are found one time for a module.
    package(snakebite.frontends) size_t lineOf(
        in ModuleIndex module_,
        in uint position,
    ) {
        import std.array: appender;
        import std.range: assumeSorted;
        import std.string: indexOf;

        // `auto`: it gets the lines.
        auto loaded = _modules[module_];
        if (loaded.source.isMixed(position))
            return loaded.source.lineOf(position);
        if (loaded._lineStarts.length == 0) {
            // `auto`: it gets the lines.
            auto lineStarts = appender!(uint[]);
            // Not `size_t`, which `indexOf` does not return.
            ptrdiff_t length;
            for (uint start; length != -1; start += cast(uint) length + 1) {
                lineStarts ~= start;
                length = loaded.text[start .. $].indexOf('\n');
            }
            loaded._lineStarts = lineStarts[];
        }
        const starts = loaded._lineStarts;
        return starts.length
            - starts.assumeSorted.upperBound(position).length;
    }

    package(snakebite.frontends) void chainOverload(
        in ModuleIndex module_,
        in TemplateIndex template_,
        in TemplateIndex next,
    ) @safe @nogc nothrow pure {
        syntaxOf(module_).chainOverload(template_, next);
    }

    package(snakebite.frontends) ModuleIndex objectModule() {
        import snakebite.failure.report: SnakebiteException;

        if (_object.isNone) {
            _object = moduleWithName([Identifiers.WellKnown.object_]);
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
        const known = importer._imported.find(import_);
        if (!known.isNone)
            return known;
        const imported = moduleWithName(importer.pathOf(import_));
        if (imported.isNone)
            importer.notImplementedAt(
                importer.import_(import_).start,
                "an import of a module that the import paths do not have",
            );
        importer._imported.add(import_, imported);
        return imported;
    }

    package(snakebite.frontends) void onMessage() {
        _onMessage();
    }

    package(snakebite.frontends) bool hasImported(
        in ModuleIndex module_,
        in ImportIndex import_,
    ) {
        const path = syntaxOf(module_).pathOf(import_);
        return !loadedModule(path).isNone || fileNameOf(path) !is null;
    }

    // The module whose name has the parts `path`, or none when nothing read it
    // yet. An import finds its module only one time, and a program has few
    // modules, so this looks at each of them.
    private ModuleIndex loadedModule(in IdentifierNumber[] path) const
        @safe @nogc nothrow pure
    {
        foreach (index; _modules.indices)
            if (_modules[index]._path == path)
                return index;
        return ModuleIndex.init;
    }

    // As `loadedModule`, but reads the module. The result is none when no file
    // has it.
    private ModuleIndex moduleWithName(in IdentifierNumber[] path) {
        import snakebite.frontends.syntax.skimmer: skim;

        const known = loadedModule(path);
        if (!known.isNone)
            return known;
        const fileName = fileNameOf(path);
        _onImportedFile(fileName);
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

    package(snakebite.frontends) bool isInPackageOf(
        in ModuleIndex user,
        in ModuleIndex module_,
    ) const @safe nothrow pure {
        import std.algorithm.searching: startsWith;
        import std.path: baseName;

        const declaring = _modules[module_];
        const path = declaring._path;
        // The module in this file has the name of its package.
        const isPackage = declaring.fileName.baseName(".d") == "package";
        const package_ = isPackage ? path : path[0 .. $ - 1];
        // A module with one part in its name is in no package.
        return package_.length != 0
            && _modules[user]._path.startsWith(package_);
    }

    package(snakebite.frontends) const(char)[] spellingOf(
        in IdentifierNumber identifier,
    ) const @safe @nogc nothrow pure {
        return _identifiers.spellingOf(identifier);
    }

    package(snakebite.frontends) IdentifierNumber numberOf(
        in char[] spelling,
    ) @safe nothrow pure {
        return _identifiers.numberOf(spelling);
    }

    package(snakebite.frontends) bool isReserved(
        in IdentifierNumber identifier,
    ) const @safe @nogc nothrow pure {
        return _identifiers.isReserved(identifier);
    }

    package(snakebite.frontends) bool startsModuleName(
        in IdentifierNumber identifier,
    ) const @safe {
        foreach (loaded; _modules.items) {
            if (loaded._path[0] == identifier)
                return true;
            foreach (index; loaded.importIndices)
                if (loaded.pathOf(index)[0] == identifier)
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
        const declaration = loaded.declaration(index);
        if (declaration.node.isNone)
            mustBeValid(
                *loaded._syntax,
                declaration.start,
                parseDeclaration(loaded._parser, index),
            );
    }

    package(snakebite.frontends) void demandCondition(
        in ModuleIndex module_,
        in ConditionIndex index,
    ) {
        import snakebite.frontends.syntax.declarations: parseCondition;

        // `auto`: the parser changes.
        auto loaded = _modules[module_];
        const condition = loaded.condition(index);
        if (condition.node.isNone)
            mustBeValid(
                *loaded._syntax,
                condition.start,
                parseCondition(loaded._parser, index),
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
        const isRead = loaded.template_(index).block.isNone
            || !loaded.bodyOf(index).isNone;
        return isRead
            ? Validity.valid
            : parseTemplateBody(loaded._parser, index);
    }

    package(snakebite.frontends) MixedText readMixed(
        in ModuleIndex module_,
        in NodeIndex mixin_,
        in TemplateIndex around,
        in char[] text,
    ) {
        import snakebite.frontends.syntax.mixins: parseMixed;

        return parseMixed(_modules[module_]._parser, mixin_, around, text);
    }

    // The files of the compiler have no error, so this frontend does not know
    // the syntax of what is at `position`.
    private static void mustBeValid(
        ref const Representation syntax,
        in uint position,
        in Validity validity,
    ) {
        if (validity == Validity.invalid)
            syntax.notImplementedAt(position, "the syntax of this declaration");
    }
}


private imported!"snakebite.frontends.syntax.source".Source sourceOf(
    in string fileName,
) {
    import snakebite.frontends.syntax.source: notImplemented, Source;
    import std.exception: assumeUnique;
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
    return Source(fileName, text.assumeUnique);
}
