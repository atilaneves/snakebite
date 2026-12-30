module snakebite.frontends.fused.modules;


private:


import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.mixins: MixedText;
import snakebite.frontends.syntax.numbers:
    ConditionIndex, DeclarationIndex, IdentifierNumber,
    ImportIndex, ModuleIndex, NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.numbertable: NumberTable;
import snakebite.frontends.syntax.parser: Parser, Validity;
import snakebite.frontends.syntax.representation: Extent, Representation;
import snakebite.frontends.syntax.moduletext: isPackageFile;
import snakebite.frontends.syntax.versions: Versions;


// A source file of the program.
package(snakebite) struct RootFile {
    package(snakebite) string path;
    // The name of the file as the program sees it.
    package(snakebite) string name;
    // What the compile reads in the place of the file, or null.
    package(snakebite) string text;
}


// The modules of a compile: the ones of the program, which are the root
// modules, and those that something in it asked for. It is the `Lookup` of the
// rules for declarations: see `Elaboration`. It reads a module when a name is
// looked up in it, and a declaration of it when the rules demand that
// declaration.
package(snakebite.frontends) struct Modules {
    import snakebite.frontends.rules.modulepaths: ModulePath, ModulePaths;
    import snakebite.frontends.syntax.column: Column;
    import snakebite.frontends.syntax.moduletext: ModuleText;

    @disable this(this);

    private static struct Loaded {
        private Representation* _syntax;
        alias _syntax this;
        private Parser _parser;
        private ModulePath _path;
        // The name of its file as the program sees it.
        private string _fileName;
        // The module of each import that something asked for.
        private NumberTable!(ImportIndex, ModuleIndex) _imported;
    }

    // What the compile knows of a module path.
    private static struct Place {
        // The module with the name, or none when nothing read it yet.
        private ModuleIndex _module;
        // The file that an import of it reads, or null when nothing found it
        // yet.
        private string _fileName;
    }

    private Identifiers* _identifiers;
    private const(string)[] _importPaths;
    private const(Versions.Common)* _versions;
    // The first ones are the root modules.
    private Column!(Loaded*, ModuleIndex) _modules;
    private uint _numRoots;
    private NamingModules _naming;
    private ModulePaths _modulePaths;
    // It can have fewer items than `modulePaths`.
    private Column!(Place, ModulePath) _places;
    // Gets the name of the file of each imported module before the read of it,
    // or null when no file has the module.
    // A delegate: with a template parameter, the modules and each user of them
    // would be templates.
    private void delegate(string) _onImportedFile;
    // Called for each `pragma(msg)`. Prints what dmd prints for the program.
    private void delegate() _onMessage;
    // The module `object`, or none when nothing asked for it yet.
    private ModuleIndex _object;

    @disable this();

    package this(
        Identifiers* identifiers,
        in string[] importPaths,
        const(Versions.Common)* versions,
        void delegate(string) onImportedFile,
        void delegate() onMessage,
    ) {
        // An estimate for a program that imports a module of traits.
        enum numExpectedPaths = 256;

        _identifiers = identifiers;
        _importPaths = importPaths;
        _onImportedFile = onImportedFile;
        _onMessage = onMessage;
        _versions = versions;
        _modulePaths = ModulePaths(numExpectedPaths);
    }

    // Reads the source files of the program. All are known before a rule asks
    // for the module of an import. The result says whether their syntax and
    // their names are valid.
    package Validity parseProgram(in RootFile[] files) {
        _numRoots = cast(uint) files.length;
        foreach (file; files) {
            const index = add(
                file.text is null
                    ? sourceOf(file.path)
                    : sourceWith(file.path, file.text),
                file.name,
                /*isOfLibrary*/ false,
            );
            // `auto`: the parser changes.
            auto root = _modules[index];
            if (root._parser.parseModule == Validity.invalid
                    || !nameRoot(index, file.path))
                return Validity.invalid;
        }
        if (hasNameOfPackage)
            return Validity.invalid;
        foreach (root; roots)
            checkRootName(root);
        return Validity.valid;
    }

    // Gives a root module its name: the one that the source declares, or the
    // one of the file. The result says whether the name is a valid one that no
    // other root module has.
    private bool nameRoot(in ModuleIndex index, in string filePath) {
        import std.path: baseName, stripExtension;

        const declared = syntaxOf(index).moduleName;
        const fileName = filePath.baseName.stripExtension;
        if (declared.length == 0 && !isIdentifier(fileName))
            return false;
        _modules[index]._path = declared.length == 0
            ? pathOf(_identifiers.numberOf(fileName))
            : _modulePaths.pathOf(declared);
        // `auto`: it gets the module.
        auto place = &placeOf(_modules[index]._path);
        const other = place._module;
        // dmd accepts two files `package.d` with one module name.
        if (!other.isNone && isPackage(other) && isPackage(index))
            syntaxOf(index).notImplementedAt(
                /*position*/ 0,
                "a second `package.d` with this module name",
            );
        place._module = index;
        return other.isNone;
    }

    private static bool isIdentifier(in char[] name) @safe {
        import snakebite.frontends.stop: notImplemented;
        import std.algorithm.searching: all;
        import std.ascii: isAlphaNum, isASCII, isDigit;
        import std.utf: byCodeUnit;

        if (!name.byCodeUnit.all!isASCII)
            notImplemented(
                "a file name with a character that is not ASCII, for a module "
                    ~ "with no declaration",
                name.idup,
            );
        return name.length != 0 && !name[0].isDigit
            && name.byCodeUnit.all!(c => c.isAlphaNum || c == '_');
    }

    // Whether a module of the program has the name of a package that another
    // one is in, and is not the `package.d` of it.
    private bool hasNameOfPackage() {
        foreach (i; 0 .. _numRoots) {
            // `auto`: it goes out.
            auto path = _modulePaths.packageOf(_modules[ModuleIndex(i)]._path);
            for (; !path.isNone; path = _modulePaths.packageOf(path)) {
                const module_ = loadedModule(path);
                if (!module_.isNone && !isPackage(module_))
                    return true;
            }
        }
        return false;
    }

    // Stops when the name of the root module `root` is also the one of a module
    // or of a package in the import paths, or starts with the one of a module
    // there that is no `package.d`. dmd refuses the program when it reads that
    // module, and it reads each module that another one of the compile imports:
    // always `object`, for example, and all that `object` imports.
    private void checkRootName(in ModuleIndex root) {
        import std.algorithm.iteration: map;
        import std.algorithm.searching: any;
        import std.array: join;
        import std.file: exists;
        import std.path: absolutePath, buildNormalizedPath, buildPath;

        // `auto`: a file can have the name of a package.
        auto syntax = syntaxOf(root);
        const path = pathOf(root);
        const parts = partsOf(path);
        string fileNameIn(in string importPath, in IdentifierNumber[] parts) {
            return importPath.buildPath(
                parts.map!(part => _identifiers.spellingOf(part)).join("/"),
            );
        }
        // Many programs have a name that nothing in the import paths starts
        // with.
        enum ends = ["", ".d", ".di"];
        const isFree = !_importPaths.any!(
            importPath => ends
                .any!(end => (fileNameIn(importPath, parts[0 .. 1]) ~ end)
                    .exists)
        );
        if (isFree)
            return;

        const own = syntax.fileName.absolutePath.buildNormalizedPath;
        const sought = fileNameOf(path);
        const isOther = sought !is null
            && sought.absolutePath.buildNormalizedPath != own;
        const hasPackage = !isPackage(root) && _importPaths
            .any!(importPath => fileNameIn(importPath, parts).exists);
        // Not `auto`, which is `const` here: it goes out.
        ModulePath outer = packageOf(path);
        while (!outer.isNone && !isModuleFile(fileNameOf(outer)))
            outer = packageOf(outer);
        if (isOther || hasPackage || !outer.isNone)
            syntax.notImplementedAt(
                /*position*/ 0,
                "a program with a name that the import paths have",
            );
    }

    // Whether `fileName`, which can be null, is the one of a module that is not
    // the `package.d` of a package.
    private static bool isModuleFile(in string fileName) @safe nothrow pure {
        return fileName !is null && !isPackageFile(fileName);
    }

    private ModuleIndex add(
        ModuleText source,
        in string fileName,
        in bool isOfLibrary,
    ) {
        // `auto`: the parser adds to it.
        auto syntax =
            new Representation(source, Versions(_versions, isOfLibrary));
        // `auto`: it gets its name.
        auto loaded = new Loaded(syntax, Parser(syntax, _identifiers));
        loaded._fileName = fileName;
        return _modules.put(loaded);
    }

    private ref Place placeOf(in ModulePath path) return @safe nothrow pure {
        while (_places.length <= path.value)
            _places.put(Place.init);
        return _places[path];
    }

    package(snakebite.frontends) auto roots() const @safe @nogc nothrow pure {
        import std.algorithm.iteration: map;
        import std.range: iota;

        return iota(_numRoots).map!(index => ModuleIndex(index));
    }

    // The name of the file of the module as the program sees it.
    package string programFileName(in ModuleIndex module_) const
        @safe @nogc nothrow pure
    {
        return _modules[module_]._fileName;
    }

    // What the rules ask: see `Elaboration`.

    package(snakebite.frontends) inout(Representation)* syntaxOf(
        in ModuleIndex module_,
    ) inout @safe @nogc nothrow pure {
        return _modules[module_]._syntax;
    }

    // The parts of the name of the module.
    package(snakebite.frontends) const(IdentifierNumber)[] nameOf(
        in ModuleIndex module_,
    ) const @safe nothrow pure {
        return partsOf(_modules[module_]._path);
    }

    package(snakebite.frontends) ModulePath pathOf(in ModuleIndex module_) const
        @safe @nogc nothrow pure
    {
        return _modules[module_]._path;
    }

    package(snakebite.frontends) ModulePath pathOf(
        in ModuleIndex module_,
        in ImportIndex import_,
    ) @safe nothrow pure {
        return _modulePaths.pathOf(syntaxOf(module_).pathOf(import_));
    }

    package(snakebite.frontends) ModulePath pathOf(in IdentifierNumber name)
        @safe nothrow pure
    {
        return _modulePaths.pathOf([name]);
    }

    package(snakebite.frontends) ModulePath pathIn(
        in ModulePath package_,
        in IdentifierNumber name,
    ) @safe nothrow pure {
        return _modulePaths.pathIn(package_, name);
    }

    package(snakebite.frontends) ModulePath packageOf(in ModulePath path) const
        @safe @nogc nothrow pure
    {
        return _modulePaths.packageOf(path);
    }

    package(snakebite.frontends) bool isIn(
        in ModulePath path,
        in ModulePath outer,
    ) const @safe @nogc nothrow pure {
        return _modulePaths.isIn(path, outer);
    }

    package(snakebite.frontends) bool isRoot(in ModuleIndex module_) const
        @safe @nogc nothrow pure
    {
        return module_.value < _numRoots;
    }

    // The line of the byte at `position`.
    package(snakebite.frontends) size_t lineOf(
        in ModuleIndex module_,
        in uint position,
    ) @safe nothrow pure {
        return syntaxOf(module_).placeOf(position).line;
    }

    package(snakebite.frontends) auto modulesNaming(
        in IdentifierNumber identifier,
    ) @safe nothrow pure {
        while (_naming._numModules != _modules.length) {
            const module_ = ModuleIndex(_naming._numModules);
            _naming.add(module_, *syntaxOf(module_));
        }
        return _naming.of(identifier);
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
            _object = moduleAt(
                _modulePaths.pathOf([Identifiers.WellKnown.object_]),
            );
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
        const imported = moduleAt(pathOf(module_, import_));
        if (imported.isNone)
            importer.notImplementedAt(
                importer.import_(import_).start,
                "an import of a module that the import paths do not have",
            );
        importer._imported.add(import_, imported);
        return imported;
    }

    package(snakebite.frontends) void onMessage() {
        if (_onMessage !is null)
            _onMessage();
    }

    package(snakebite.frontends) bool hasImported(
        in ModuleIndex module_,
        in ImportIndex import_,
    ) {
        return canHaveModule(pathOf(module_, import_));
    }

    // The module with the name `path`, or none when nothing read it yet.
    package(snakebite.frontends) ModuleIndex loadedModule(in ModulePath path)
        const @safe @nogc nothrow pure
    {
        return path.value < _places.length
            ? _places[path]._module
            : ModuleIndex.init;
    }

    // As `loadedModule`, but reads the module. The result is none when no file
    // has it.
    package(snakebite.frontends) ModuleIndex moduleAt(in ModulePath path) {
        import snakebite.frontends.syntax.skimmer: skim;

        const known = loadedModule(path);
        if (!known.isNone)
            return known;
        const fileName = fileNameOf(path);
        if (_onImportedFile !is null)
            _onImportedFile(fileName);
        if (fileName is null)
            return ModuleIndex.init;
        const index =
            add(sourceOf(fileName), fileName, /*isOfLibrary*/ true);
        const syntax = syntaxOf(index);
        if (skim(syntaxOf(index), _identifiers) == Validity.invalid)
            syntax.notImplementedAt(
                /*position*/ 0,
                "the syntax of this imported module",
            );
        // dmd gives a module with no declaration the last part of the name in
        // the import.
        const hasOtherName = syntax.moduleName.length == 0
            ? !_modulePaths.packageOf(path).isNone
            : _modulePaths.pathOf(syntax.moduleName) != path;
        if (hasOtherName)
            syntax.notImplementedAt(
                /*position*/ 0,
                "an imported file whose module has another name",
            );
        _modules[index]._path = path;
        placeOf(path)._module = index;
        _modules[index]._parser.isImported = true;
        return index;
    }

    // Whether the compile read the module with the name `path`, or a file has it.
    package(snakebite.frontends) bool canHaveModule(in ModulePath path) {
        return !loadedModule(path).isNone || fileNameOf(path) !is null;
    }

    // Whether there can be a module with the name `path`, or one in the package
    // `path`. A module that the compile did not read can have loaded it for
    // dmd.
    package(snakebite.frontends) bool canBeLoaded(in ModulePath path) {
        import std.algorithm.iteration: map;
        import std.algorithm.searching: any;
        import std.array: join;
        import std.file: exists;
        import std.path: buildPath;

        const isRead = _modules.items
            .any!(module_ => _modulePaths.isIn(module_._path, path));
        if (isRead || fileNameOf(path) !is null)
            return true;
        const directory = partsOf(path)
            .map!(part => _identifiers.spellingOf(part))
            .join("/");
        return _importPaths
            .any!(importPath => importPath.buildPath(directory).exists);
    }

    private const(IdentifierNumber)[] partsOf(ModulePath path) const
        @safe nothrow pure
    {
        import std.algorithm.mutation: reverse;

        IdentifierNumber[] parts;
        for (; !path.isNone; path = _modulePaths.packageOf(path))
            parts ~= _modulePaths.nameOf(path);
        return parts.reverse;
    }

    // The name of the file of a module, or null.
    private string fileNameOf(in ModulePath path) {
        // `auto`: it gets the name.
        auto place = &placeOf(path);
        if (place._fileName is null)
            place._fileName = soughtFileName(partsOf(path));
        return place._fileName;
    }

    private string soughtFileName(in IdentifierNumber[] parts) const {
        import std.algorithm.iteration: map;
        import std.array: join;
        import std.file: exists;
        import std.path: buildPath;

        const name = parts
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

    // Whether the module is the `package.d` of a package: it has the name
    // of the package.
    package(snakebite.frontends) bool isPackage(in ModuleIndex module_) const
        @safe nothrow pure
    {
        return isPackageFile(syntaxOf(module_).fileName);
    }

    package(snakebite.frontends) bool isInPackageOf(
        in ModuleIndex user,
        in ModuleIndex module_,
    ) const @safe nothrow pure {
        const path = _modules[module_]._path;
        const package_ =
            isPackage(module_) ? path : _modulePaths.packageOf(path);
        // A module with one part in its name is in no package.
        return !package_.isNone
            && _modulePaths.isIn(_modules[user]._path, package_);
    }

    package(snakebite.frontends) bool isInPackageOf(
        in ModuleIndex user,
        in ModuleIndex module_,
        in uint numNameParts,
    ) const @safe @nogc nothrow pure {
        const numParts = syntaxOf(module_).moduleName.length;
        // Not `const`: the loop goes to the packages around it.
        ModulePath package_ = _modules[module_]._path;
        foreach (_; numNameParts .. numParts)
            package_ = _modulePaths.packageOf(package_);
        return _modulePaths.isIn(_modules[user]._path, package_);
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

        // `auto`: the parser adds to it.
        auto syntax = syntaxOf(module_);
        const start = syntax.end;
        const result =
            parseMixed(_modules[module_]._parser, mixin_, around, text);
        if (around.isNone)
            _naming.addNew(module_, *syntax, start);
        return result;
    }

    // The files of a library have no error, so this frontend does not know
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


// For each identifier, the modules whose text gives it a meaning at the level
// of the module: see `Representation.names`. Only a lookup in many modules needs
// it, so the first such lookup adds the modules.
private struct NamingModules {
    @safe nothrow pure:

    import snakebite.frontends.syntax.column: Column;
    import snakebite.frontends.syntax.numbers: Number;

    private alias Index = Number!"naming module";

    private static struct Item {
        private ModuleIndex _module;
        // The next one with the same identifier, or none.
        private Index _next;
    }

    private Column!(Item, Index) _items;
    private Column!(Index, IdentifierNumber) _first;
    // The first modules of the compile are here, and this is how many.
    private uint _numModules;

    private void add(
        in ModuleIndex module_,
        ref const Representation syntax,
    ) {
        ++_numModules;
        addNew(module_, syntax, Extent.init);
    }

    // Adds what a mixin added to the module from `start` on, if the module is
    // here already.
    private void addNew(
        in ModuleIndex module_,
        ref const Representation syntax,
        in Extent start,
    ) {
        if (module_.value >= _numModules)
            return;
        const end = syntax.end;
        foreach (index; start.declarationsTo(end)) {
            const declaration = syntax.declaration(index);
            if (!declaration.isLocal)
                add(module_, syntax.identifierOf(declaration.name));
        }
        foreach (index; start.importsTo(end)) {
            const import_ = syntax.import_(index);
            if (import_.namesModule && !import_.isLocal)
                add(module_, syntax.pathOf(index)[0]);
        }
    }

    private void add(in ModuleIndex module_, in IdentifierNumber identifier) {
        if (_first.length <= identifier.value)
            _first.extend(identifier.value + 1 - _first.length);
        const first = _first[identifier];
        if (!first.isNone && _items[first]._module == module_)
            return;
        _first[identifier] = _items.put(Item(module_, first));
    }

    private auto of(in IdentifierNumber identifier) const @nogc {
        static struct Range {
            @safe @nogc nothrow pure:

            private const(Item)[] _items;
            private Index _index;

            public bool empty() const {
                return _index.isNone;
            }

            public ModuleIndex front() const {
                return _items[_index.value]._module;
            }

            public void popFront() {
                _index = _items[_index.value]._next;
            }

            public Range save() const {
                return this;
            }
        }

        return identifier.value < _first.length
            ? Range(_items.items, _first[identifier])
            : Range.init;
    }
}


private imported!"snakebite.frontends.syntax.moduletext".ModuleText sourceOf(
    in string fileName,
) {
    import snakebite.frontends.stop: notImplemented;
    import snakebite.frontends.syntax.moduletext: ModuleText;
    import core.sys.posix.fcntl: O_CLOEXEC, O_RDONLY, open;
    import core.sys.posix.sys.stat: fstat, stat_t;
    import core.sys.posix.unistd: close, read;
    import std.exception: assumeUnique, errnoEnforce;
    import std.string: toStringz;

    // The compile reads many small files, and `std.stdio.File` needs ten
    // system calls for each of them.
    const file = open(fileName.toStringz, O_RDONLY | O_CLOEXEC);
    errnoEnforce(file >= 0, fileName);
    scope(exit) close(file);
    stat_t status;
    errnoEnforce(fstat(file, &status) == 0, fileName);
    // An index of the representation has 32 bits.
    if (status.st_size >= uint.max)
        notImplemented("a source file of 4 GiB", fileName);
    // `auto`: it gets the bytes of the file.
    auto text = new char[cast(size_t) status.st_size + 1];
    size_t numRead;
    while (numRead + 1 < text.length) {
        const length = read(file, &text[numRead], text.length - 1 - numRead);
        errnoEnforce(length >= 0, fileName);
        // The file is shorter now.
        if (length == 0)
            break;
        numRead += length;
    }
    text[numRead .. $] = ModuleText.end;
    return ModuleText(fileName, text.assumeUnique);
}


// As `sourceOf`, for a file that the compile does not read: it has `text`.
private imported!"snakebite.frontends.syntax.moduletext".ModuleText sourceWith(
    in string fileName,
    in string text,
) @safe pure {
    import snakebite.frontends.syntax.moduletext: ModuleText;

    return ModuleText(fileName, text ~ ModuleText.end);
}
