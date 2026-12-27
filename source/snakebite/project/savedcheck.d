// The saved check of the modules that a program imports (ADR-0023).
module snakebite.project.savedcheck;


private:


// Says that dmd finds no error in the declarations of the modules that a
// program imports, with the flags and the paths of the program. dmd rejects a
// program with such an error also when nothing uses the declaration. A
// frontend that reads a declaration only when something uses it does not see
// the error, so dmd checks the program one time, and a record on disk says for
// the next processes that the check holds.
//
// A program for which dmd prints something has no record. dmd then runs each
// time and prints it, as it does with `--frontend=dmd`.
//
// A record that cannot be read is no record, so dmd checks the program again.
// A record that cannot be written changes no result: the user gets a message,
// because each run is then a slow one.
//
// The working directory must be the one that the frontend runs in.
public struct SavedCheck {
    import snakebite.frontend.loaded: LoadedFiles;
    import snakebite.frontends.syntax.roottext: RootText;
    import snakebite.host.files: ContentDigest;
    import snakebite.project.checkrecord:
        CheckRecord, RecordedPath, RecordedRoot;
    import snakebite.project.dub: SourceSet;
    import std.algorithm.searching: all;
    import std.datetime.systime: SysTime;
    import std.range: enumerate;
    import std.typecons: Nullable;

    private const(SourceSet) _sources;
    private void delegate() _runDmd;
    // A file that changed since this time can have another text for dmd than
    // for the record.
    private SysTime _start;
    private string _recordPath;
    private string _settings;
    // Whether dmd checked this same program, in this process or at the time of
    // the record. If not, a root module changed since the record in a way that
    // does not decide the check of the modules that the record has.
    private bool _isSameProgram;
    // The files of the modules that dmd checked for the record. Sorted.
    private const(RecordedPath)[] _checkedFiles;
    // `CheckRecord.orderedFiles`.
    private const(uint)[] _orderedFiles;
    // `CheckRecord.provenImports`, also of a record that does not hold.
    private const(ContentDigest)[] _provenImports;

    // `hostImportPaths` are the import paths that the frontend has before
    // those of `sources`. `runDmd` runs dmd on the program and throws the
    // errors that it finds.
    public this(
        in string directory,
        in SourceSet sources,
        in string[] hostImportPaths,
        void delegate() runDmd,
    ) {
        import core.time: ClockType;
        import snakebite.image.preparation: generatorKey;
        import snakebite.project.state: projectStateDirectory;
        import std.conv: text;
        import std.datetime.systime: Clock;
        import std.datetime.timezone: UTC;
        import std.path: buildPath;

        // The clock that a file system takes the time of a change from.
        _start = Clock.currTime!(ClockType.coarse)(UTC());
        _sources = sources;
        _runDmd = runDmd;
        // One record for each build of `sb` (ADR-0020), as the record of the
        // dependency image, which is in the same directory.
        _recordPath = projectStateDirectory(directory)
            .buildPath("images", text("imports-", generatorKey, ".bin"));
        _settings = settingsOf(sources, hostImportPaths);
    }

    // Uses the record. When it does not hold, runs dmd and writes the record.
    public void ensure() {
        const record = CheckRecord.decoded(contentsOf(_recordPath));
        if (record.isNull || record.get.settings != _settings)
            return check;
        _provenImports = record.get.provenImports;
        if (!holds(record.get))
            return check;
        _checkedFiles = record.get.checkedFiles;
        _orderedFiles = record.get.orderedFiles;
        _isSameProgram = record.get.roots.enumerate
            .all!(root => hasSameStamp(root.expand));
    }

    // As `ensure`, for a module in the file `fileName` that the program turns
    // out to import, or null when no file has it. An edit of a function body
    // can make dmd load a module that dmd did not check for the record, or
    // that dmd read only where it reports no error.
    public void ensureModule(in string fileName) {
        if (checkedIndexOf(fileName).isNull)
            ensureProgram;
    }

    // As `ensureModule`, for a module that an inner import names: one that is
    // not at module level. The edit of a function body can make another inner
    // import the first one that dmd comes to. So a module that can then be
    // another one is not checked for the edited program.
    public void ensureInnerImport(in string fileName) {
        import std.algorithm.searching: canFind;

        const index = checkedIndexOf(fileName);
        if (index.isNull || _orderedFiles.canFind(index.get))
            ensureProgram;
    }

    // The index in `_checkedFiles` of the file `fileName`, which can be null.
    private Nullable!size_t checkedIndexOf(in string fileName) const {
        import std.algorithm.iteration: map;
        import std.range: assumeSorted;

        // `auto`: the search takes a mutable range.
        auto paths = _checkedFiles.map!(file => file.path).assumeSorted;
        const index = paths.lowerBound(fileName).length;
        return index != paths.length && paths[index] == fileName
            ? Nullable!size_t(index)
            : Nullable!size_t.init;
    }

    // Runs dmd on the program, if it did not check this same program before.
    // It then also prints what dmd prints for the program, such as the text of
    // a `pragma(msg)` in a function body that an edit changed. dmd printed
    // nothing at the check of a record.
    public void ensureProgram() {
        if (!_isSameProgram)
            check;
    }

    private void check() {
        import snakebite.frontend.compiler: filesLoadedBy;

        _isSameProgram = true;
        const loaded = filesLoadedBy(_provenImports, _runDmd);
        if (loaded.isNull)
            return;
        const record = recordOf(loaded.get);
        if (!record.isNull)
            save(record.get);
    }

    private void save(in CheckRecord record) const {
        import snakebite.host.files: replaceFile;
        import std.file: FileException;
        import std.stdio: stderr;

        try
            replaceFile(_recordPath, record.encoded);
        catch (FileException exception)
            stderr.writeln(
                "snakebite: cannot save the check of the imported modules, ",
                "so each run does it again: ",
                exception.msg,
            );
    }

    // The record of `loaded`, or null when a text cannot be read as D or when
    // a file changed since the start.
    private Nullable!CheckRecord recordOf(in LoadedFiles loaded) const {
        import snakebite.host.files: FileStamp;
        import std.algorithm.iteration: map;
        import std.algorithm.searching: any, countUntil;
        import std.array: array;
        import std.conv: to;
        import std.range: chain;

        const none = Nullable!CheckRecord.init;
        const roots = recordedRoots(loaded);
        if (roots.isNull)
            return none;

        static RecordedPath[] recorded(in string[] paths) {
            return paths
                .map!(path => RecordedPath(
                    path,
                    FileStamp.of(path),
                    digestOf(path),
                ))
                .array;
        }
        const reachedRoots =
            loaded.reachedRoots.map!(index => _sources.files[index]).array;
        const textPaths = reachedRoots ~ loaded.otherFiles;
        // `auto` does not take the names of the fields.
        const CheckRecord record = {
            settings: _settings,
            roots: roots.get,
            checkedFiles: recorded(loaded.checkedFiles),
            orderedFiles: loaded.orderedFiles
                .map!(file => loaded.checkedFiles.countUntil(file).to!uint)
                .array,
            provenImports: loaded.provenImports,
            otherPaths: recorded(textPaths ~ loaded.emptyPaths),
        };
        // An empty path must stay empty, so only its stamp can be null.
        const textFiles =
            record.checkedFiles ~ record.otherPaths[0 .. textPaths.length];
        const isTextMissing = textFiles.any!(file => file.stamp.isNull);
        const isChanged = record.checkedFiles
            .chain(record.otherPaths)
            .map!(path => path.stamp)
            .chain(_sources.files.map!(file => FileStamp.of(file)))
            .any!(stamp => !stamp.isNull && stamp.get.isChangedSince(_start));
        const isOverridden = record.checkedFiles
            .chain(record.otherPaths)
            .any!(path => path.path in _sources.sourceOverrides);
        if (isTextMissing || isChanged || isOverridden)
            return none;
        return Nullable!CheckRecord(record);
    }

    // What the record says of the root modules, or null when the text of one
    // cannot be read as D.
    private Nullable!(RecordedRoot[]) recordedRoots(in LoadedFiles loaded)
        const
    {
        import snakebite.host.files: FileStamp;
        import std.typecons: nullable;

        RecordedRoot[] roots;
        foreach (index, fileName; _sources.files) {
            const text = readRoot(index);
            if (text.isNull)
                return typeof(return).init;
            // `auto`: the stamp and the digest are added.
            auto root = decidingPartOf(index, text.get, loaded);
            if (fileName !in _sources.sourceOverrides)
                root.stamp = FileStamp.of(fileName);
            root.digest = text.get.digestOf(root.extent, root.bodies);
            roots ~= root;
        }
        return roots.nullable;
    }

    // The part of the root module with the index `index` and the text `text`
    // that decided the check `loaded`, with no stamp and no digest.
    private static RecordedRoot decidingPartOf(
        in size_t index,
        in RootText text,
        in LoadedFiles loaded,
    ) @safe {
        import snakebite.frontend.loaded: RootPosition;
        import std.algorithm.iteration: filter, map, uniq;
        import std.algorithm.searching: all, any;
        import std.algorithm.sorting: sort;
        import std.array: array;

        uint[] offsetsIn(in RootPosition[] positions) {
            return positions
                .filter!(position => position.root == index)
                .map!(position => cast(uint) position.offset)
                .array
                .sort
                .uniq
                .array;
        }
        const located = offsetsIn(loaded.decidingPositions);
        // The position of a function body is in the digest with the body. For
        // any other one, the digest has all of them.
        const areInBodies = located.all!(offset => text.isInBody(offset));
        const statements = offsetsIn(loaded.decidingStatements);
        const readsPlainTest = (statements ~ located)
            .any!(offset => text.isInPlainTest(offset));
        RootText.Extent extent() {
            with (RootText.Extent) {
                if (loaded.dependsOnAllText)
                    return everything;
                if (!areInBodies)
                    return positions;
                return loaded.dependsOnUnitTests || readsPlainTest
                    ? declarations
                    : otherThanTests;
            }
        }
        return RecordedRoot(
            bodies: text.decidingBodies(extent, statements, located),
            extent: extent,
        );
    }

    // The text of the root module with the index `index`, or null when it
    // cannot be read as D (`rootTextOf`).
    private Nullable!RootText readRoot(in size_t index) const {
        import snakebite.frontends.syntax.roottext: rootTextOf;
        import std.algorithm.comparison: among;
        import std.path: extension;

        const fileName = _sources.files[index];
        // dmd compiles a C file too, and its imports have another grammar.
        if (!fileName.extension.among(".d", ".di"))
            return typeof(return).init;
        const replacement = fileName in _sources.sourceOverrides;
        const text = replacement is null
            ? cast(string) contentsOf(fileName)
            : *replacement;
        return rootTextOf(fileName, text);
    }

    // Whether nothing changed of what `record`, which has the settings of the
    // program, names.
    private bool holds(in CheckRecord record) const {
        import std.range: chain;

        return record.roots.length == _sources.files.length
            && record.checkedFiles
                .chain(record.otherPaths)
                .all!(path => isUnchanged(path))
            && record.roots.enumerate
                .all!(root => hasSameText(root.expand));
    }

    // Whether the text of the root module with the index `index` still decides
    // the same as at the time of the record. The stamp says it with no read.
    private bool hasSameText(in size_t index, in RecordedRoot recorded) const {
        if (hasSameStamp(index, recorded))
            return true;
        const text = readRoot(index);
        return !text.isNull && recorded.digest
            == text.get.digestOf(recorded.extent, recorded.bodies);
    }

    private bool hasSameStamp(in size_t index, in RecordedRoot recorded) const {
        import snakebite.host.files: FileStamp;

        const fileName = _sources.files[index];
        return !recorded.stamp.isNull
            && fileName !in _sources.sourceOverrides
            && FileStamp.of(fileName) == recorded.stamp;
    }

    // Whether dmd finds at the path what the record says. A root module can
    // have another text than its file. The stamp says it with no read. A file
    // with another stamp can have the same text.
    private bool isUnchanged(in RecordedPath path) const {
        import snakebite.host.files: FileStamp;

        if (path.path in _sources.sourceOverrides)
            return false;
        return FileStamp.of(path.path) == path.stamp
            || !path.digest.isNull && digestOf(path.path) == path.digest;
    }
}


// The digest of the file `fileName`, or null when it cannot be read.
private imported!"std.typecons".Nullable!(
    imported!"snakebite.host.files".ContentDigest
) digestOf(in char[] fileName) {
    import snakebite.host.files: ContentHash;
    import std.digest: digest;
    import std.typecons: nullable;

    const contents = contentsOf(fileName);
    return contents is null
        ? typeof(return).init
        : contents.digest!ContentHash.nullable;
}


// The bytes of the file `fileName`, or null when it cannot be read.
private const(void)[] contentsOf(in char[] fileName) {
    import std.file: exists, FileException, read;

    if (!fileName.exists)
        return null;
    try
        return fileName.read;
    catch (FileException)
        return null;
}


// What decides the check and is not in a file: the flags, the paths as they
// are written, and the working directory.
private string settingsOf(
    in imported!"snakebite.project.dub".SourceSet sources,
    in string[] hostImportPaths,
) {
    import std.array: Appender;
    import std.file: getcwd;

    // No argument and no path has this character.
    enum separator = '\0';

    Appender!string result;
    void put(in char[] name, in string[] values) {
        result.put(name);
        result.put(separator);
        foreach (value; values) {
            result.put(value);
            result.put(separator);
        }
    }
    put("directory:", [getcwd]);
    put("host import paths:", hostImportPaths);
    put("import paths:", sources.importPaths);
    put("string import paths:", sources.stringImportPaths);
    put("arguments:", sources.flags.compilerArguments);
    put("files:", sources.files);
    return result[];
}
