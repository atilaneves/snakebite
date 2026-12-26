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
    import snakebite.frontends.syntax.imports: ImportText;
    import snakebite.project.checkrecord:
        CheckRecord, RecordedPath, RecordedRoot;
    import snakebite.project.dub: SourceSet;
    import std.datetime.systime: SysTime;
    import std.typecons: Nullable;

    private const(SourceSet) _sources;
    private void delegate() _runDmd;
    // A file that changed since this time can have another text for dmd than
    // for the record.
    private SysTime _start;
    private string _recordPath;
    private string _settings;
    // Whether dmd checked the program in this process. If not, a record says
    // that the check holds.
    private bool _isCheckedByDmd;
    // The files that dmd read at the check of the record. Sorted.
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
        if (!isRecorded)
            check;
    }

    // As `ensure`, for a module in the file `fileName` that the program turns
    // out to import, or null when no file has it. An edit of a function body
    // can make dmd load a module that the check of the record did not see.
    public void ensureModule(in string fileName) {
        import std.algorithm.iteration: map;
        import std.range: assumeSorted;

        const isRead = _checkedFiles
            .map!(file => file.path)
            .assumeSorted
            .contains(fileName);
        if (!isRead)
            ensureOutput;
    }

    // As `ensure`, for a program for which dmd prints something, such as the
    // text of a `pragma(msg)` in a function body that an edit changed. dmd
    // printed nothing at the check of a record, so then no record is enough.
    public void ensureOutput() {
        if (!_isCheckedByDmd)
            check;
    }

    private void check() {
        import snakebite.frontend.compiler: filesLoadedBy;

        _isCheckedByDmd = true;
        const loaded = filesLoadedBy(_runDmd);
        if (loaded.isNull)
            return;
        const record = recordOf(loaded.get);
        if (!record.isNull)
            save(record.get);
    }

    private void save(in CheckRecord record) const {
        import snakebite.image.record: publishRecord;
        import std.file: FileException;
        import std.stdio: stderr;

        try
            publishRecord(_recordPath, record.encoded);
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
        import snakebite.image.record: FileStamp;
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
                .map!(path => RecordedPath(path, FileStamp.of(path)))
                .array;
        }
        const reachedRoots =
            loaded.reachedRoots.map!(index => _sources.files[index]).array;
        // `auto` does not take the names of the fields.
        const CheckRecord record = {
            settings: _settings,
            roots: roots.get,
            readFiles: recorded(loaded.fileNames),
            otherPaths: recorded(reachedRoots ~ loaded.emptyPaths),
        };
        // An empty path must stay empty, so only its stamp can be null.
        const textFiles =
            record.readFiles ~ record.otherPaths[0 .. reachedRoots.length];
        const isTextMissing = textFiles.any!(file => file.stamp.isNull);
        const isChanged = record.readFiles
            .chain(record.otherPaths, recorded(_sources.files))
            .any!(path => !path.stamp.isNull
                && path.stamp.get.isChangedSince(_start));
        const isOverridden = record.readFiles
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
        import snakebite.image.record: FileStamp;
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
        in ImportText text,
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
        const outside = areInBodies
            ? ImportText.Extent.declarations
            : ImportText.Extent.positions;
        const statements = offsetsIn(loaded.decidingStatements);
        return RecordedRoot(
            bodies: text.decidingBodies(statements, located),
            extent: loaded.dependsOnAllText
                ? ImportText.Extent.everything
                : outside,
        );
    }

    // The text of the root module with the index `index`, or null when it
    // cannot be read as D (`importTextOf`).
    private Nullable!ImportText readRoot(in size_t index) const {
        import snakebite.frontends.syntax.imports: importTextOf;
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
        return importTextOf(fileName, text);
    }

    // Whether the record on disk is for this program and nothing that it
    // names changed.
    private bool isRecorded() {
        import std.algorithm.searching: all;
        import std.range: chain, enumerate;

        const decoded = CheckRecord.decoded(contentsOf(_recordPath));
        if (decoded.isNull)
            return false;
        const record = decoded.get;
        const isSame = record.settings == _settings
            && record.roots.length == _sources.files.length
            && record.readFiles
                .chain(record.otherPaths)
                .all!(path => isUnchanged(path))
            && record.roots.enumerate.all!(root => hasSameText(root.expand));
        if (isSame)
            _checkedFiles = record.readFiles;
        return isSame;
    }

    // Whether the text of the root module with the index `index` still decides
    // the same as at the time of the record. The stamp says it with no read.
    private bool hasSameText(in size_t index, in RecordedRoot recorded) const {
        const file = RecordedPath(_sources.files[index], recorded.stamp);
        if (!file.stamp.isNull && isUnchanged(file))
            return true;
        const text = readRoot(index);
        return !text.isNull && recorded.digest
            == text.get.digestOf(recorded.extent, recorded.bodies);
    }

    // Whether dmd finds at the path what the record says. A root module can
    // have another text than its file.
    private bool isUnchanged(in RecordedPath path) const {
        import snakebite.image.record: FileStamp;

        return path.path !in _sources.sourceOverrides
            && FileStamp.of(path.path) == path.stamp;
    }
}


// The bytes of the file `fileName`, or null when it cannot be read.
private const(void)[] contentsOf(in string fileName) {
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
