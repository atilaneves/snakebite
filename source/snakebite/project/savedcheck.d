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
    // the record. If not, a root module changed since the record, but nothing
    // that dmd read before it was done with the modules that the record has.
    private bool _isSameProgram;
    // The files of the modules that dmd checked for the record. Sorted.
    private const(RecordedPath)[] _checkedFiles;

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
        const record = recordThatHolds;
        if (record.isNull)
            return check;
        _checkedFiles = record.get.checkedFiles;
        _isSameProgram = record.get.roots.enumerate
            .all!(root => isSameText(root.expand));
    }

    // As `ensure`, for a module in the file `fileName` that the program turns
    // out to import, or null when no file has it. An edit of a function body
    // can make dmd load a module that it did not load for the record, or use
    // one that has an error which dmd did not report.
    public void ensureModule(in string fileName) {
        import std.algorithm.iteration: map;
        import std.range: assumeSorted;

        const isChecked = _checkedFiles
            .map!(file => file.path)
            .assumeSorted
            .contains(fileName);
        if (!isChecked)
            ensureProgram;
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
        const loaded = filesLoadedBy(_runDmd);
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
        import std.algorithm.searching: any;
        import std.array: array;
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
        import snakebite.host.files: ContentHash, FileStamp;
        import std.digest: digest;
        import std.typecons: nullable;

        RecordedRoot[] roots;
        foreach (index, fileName; _sources.files) {
            const source = sourceOf(index);
            const text = readRoot(index, source);
            if (text.isNull)
                return typeof(return).init;
            // `auto`: the stamp and the digests are added.
            auto root = decidingPartOf(index, text.get, loaded);
            if (fileName !in _sources.sourceOverrides)
                root.stamp = FileStamp.of(fileName);
            root.text = source.digest!ContentHash;
            root.digest =
                text.get.digestOf(root.extent, root.tests, root.bodies);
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
        import std.algorithm.searching: all;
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
        return RecordedRoot(
            bodies: text.decidingBodies(statements, located),
            extent: areInBodies
                ? RootText.Extent.declarations
                : RootText.Extent.positions,
            tests: decidingTestsOf(index, text, loaded),
        );
    }

    // The plain unit tests of the root module with the index `index` that dmd
    // came to before it was done with the last imported module.
    private static RootText.DecidingTests decidingTestsOf(
        in size_t index,
        in RootText text,
        in LoadedFiles loaded,
    ) @safe @nogc nothrow pure {
        const noTests = RootText.DecidingTests.init;
        if (loaded.dependsOnUnitTests)
            return text.allTests;
        if (loaded.lastDeclaration.isNull)
            return noTests;
        const last = loaded.lastDeclaration.get;
        if (index > last.root)
            return noTests;
        return index < last.root
            ? text.allTests
            : text.testsUntil(last.offset);
    }

    // The text of the root module with the index `index` and the source
    // `source`, or null when it cannot be read as D (`rootTextOf`).
    private Nullable!RootText readRoot(in size_t index, in string source)
        const
    {
        import snakebite.frontends.syntax.roottext: rootTextOf;
        import std.algorithm.comparison: among;
        import std.path: extension;

        const fileName = _sources.files[index];
        // dmd compiles a C file too, and its imports have another grammar.
        return fileName.extension.among(".d", ".di")
            ? rootTextOf(fileName, source)
            : typeof(return).init;
    }

    private string sourceOf(in size_t index) const {
        const fileName = _sources.files[index];
        const replacement = fileName in _sources.sourceOverrides;
        return replacement is null
            ? cast(string) contentsOf(fileName)
            : *replacement;
    }

    // The record on disk, or null when it is not for this program or when
    // something that it names changed.
    private Nullable!CheckRecord recordThatHolds() const {
        import std.range: chain;

        // `auto`: the caller gets it.
        auto record = CheckRecord.decoded(contentsOf(_recordPath));
        if (record.isNull)
            return record;
        const holds = record.get.settings == _settings
            && record.get.roots.length == _sources.files.length
            && record.get.checkedFiles
                .chain(record.get.otherPaths)
                .all!(path => isUnchanged(path))
            && record.get.roots.enumerate
                .all!(root => hasSameText(root.expand));
        return holds ? record : typeof(return).init;
    }

    // Whether the text of the root module with the index `index` still decides
    // the same as at the time of the record.
    private bool hasSameText(in size_t index, in RecordedRoot recorded) const {
        if (isSameText(index, recorded))
            return true;
        const text = readRoot(index, sourceOf(index));
        return !text.isNull && recorded.digest == text.get.digestOf(
            recorded.extent,
            recorded.tests,
            recorded.bodies,
        );
    }

    // Whether the text is the one of the record. The stamp says it with no
    // read. A file with another stamp can have the same text.
    private bool isSameText(in size_t index, in RecordedRoot recorded) const {
        import snakebite.host.files: ContentHash, FileStamp;
        import std.digest: digest;

        const fileName = _sources.files[index];
        const hasSameStamp = !recorded.stamp.isNull
            && fileName !in _sources.sourceOverrides
            && FileStamp.of(fileName) == recorded.stamp;
        return hasSameStamp
            || sourceOf(index).digest!ContentHash == recorded.text;
    }

    // Whether dmd finds at the path what the record says. A root module can
    // have another text than its file.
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
