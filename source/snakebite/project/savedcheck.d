// The saved check of the modules that a program imports (ADR-0023).
module snakebite.project.savedcheck;


private:


import snakebite.image.record: FileStamp;
import snakebite.project.dub: SourceSet;


// Identifies what the check of a program depends on in its root modules.
private alias Digest = imported!"std.digest".DigestType!(
    imported!"std.digest.sha".SHA256);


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
    import std.datetime.systime: SysTime;
    import std.typecons: Nullable;

    private const(SourceSet) _sources;
    // A file that changed since this time can have another text for dmd than
    // for the record.
    private SysTime _start;
    private string _recordPath;
    private string _settings;
    // Null when the text of a root module cannot be read as D (`rootDigestOf`).
    // There is no record then, and dmd or the fused frontend says why.
    private Nullable!Digest _rootDigest;

    // `hostImportPaths` are the import paths that the frontend has before
    // those of `sources`.
    public this(
        in string directory,
        in SourceSet sources,
        in string[] hostImportPaths,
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
        // One record for each build of `sb` (ADR-0020), as the record of the
        // dependency image, which is in the same directory.
        _recordPath = projectStateDirectory(directory)
            .buildPath("images", text("imports-", generatorKey, ".bin"));
        _settings = settingsOf(sources, hostImportPaths);
        _rootDigest = rootDigestOf(sources);
    }

    // Uses the record. When it does not hold, calls `runDmd`, which runs dmd
    // on the program and throws the errors that it finds, and writes the
    // record.
    public void ensure(RunDmd)(scope RunDmd runDmd) {
        import snakebite.frontend.compiler: filesLoadedBy;

        if (isRecorded)
            return;
        const record = recordOf(filesLoadedBy(runDmd));
        if (!record.isNull)
            save(record.get);
    }

    private void save(in Record record) const {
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

    // The record of `loaded`, or null when it would not say all that decided
    // the check, or when a file changed since the start.
    private Nullable!Record recordOf(in LoadedFiles loaded) const {
        import std.algorithm.iteration: map;
        import std.algorithm.searching: any;
        import std.array: array;
        import std.typecons: nullable;

        const none = Nullable!Record.init;
        if (_rootDigest.isNull || !loaded.isComplete)
            return none;

        const readFiles = loaded.fileNames
            ~ loaded.reachedRoots.map!(index => _sources.files[index]).array;
        const paths = (readFiles ~ loaded.places)
            .map!(path => RecordedPath(path, FileStamp.of(path)))
            .array;
        const isReadFileMissing =
            paths[0 .. readFiles.length].any!(path => path._stamp.isMissing);
        const isChanged =
            paths.any!(path => path._stamp.isChangedSince(_start))
            || _sources.files
                .any!(name => FileStamp.of(name).isChangedSince(_start));
        const isReplaced = paths.any!(path => !isTextOnDisk(path));
        if (isReadFileMissing || isChanged || isReplaced)
            return none;
        return Record(_settings, _rootDigest.get, paths).nullable;
    }

    // Whether the record on disk is for this program and nothing that it
    // names changed.
    private bool isRecorded() const {
        import std.algorithm.searching: all;

        if (_rootDigest.isNull)
            return false;
        const decoded = Record.decoded(contentsOf(_recordPath));
        if (decoded.isNull)
            return false;
        const record = decoded.get;
        return record._settings == _settings
            && record._rootDigest == _rootDigest.get
            && record._paths.all!(path => isTextOnDisk(path));
    }

    // Whether the text that dmd gets for `path` is the one on disk that has
    // the stamp. A root module can have another text than its file.
    private bool isTextOnDisk(in RecordedPath path) const {
        return path._path !in _sources.sourceOverrides
            && FileStamp.of(path._path) == path._stamp;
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


// The digest of the names of the root files, and of the part of each text that
// decides which modules dmd loads and in which order it analyses them. Null
// when a text has a syntax error, is not D, or has an encoding that the fused
// frontend does not have.
private imported!"std.typecons".Nullable!Digest rootDigestOf(
    in SourceSet sources,
) {
    import snakebite.frontends.syntax.identifiers: Identifiers;
    import snakebite.frontends.syntax.imports: ImportText, importTextOf;
    import snakebite.frontends.syntax.source: Source, SourceFile;
    import std.algorithm.searching: any;
    import std.digest.sha: SHA256;
    import std.path: extension;
    import std.string: representation;
    import std.typecons: Nullable, nullable;

    // An estimate for a small program.
    enum numExpectedIdentifiers = 256;

    // `auto`: a new identifier gets a number.
    auto identifiers = Identifiers(numExpectedIdentifiers);
    Source[] texts;
    ImportText[] imports;
    foreach (fileName; sources.files) {
        // dmd compiles a C file too, and its imports have another grammar.
        if (fileName.extension != ".d" && fileName.extension != ".di")
            return Nullable!Digest.init;
        const replacement = fileName in sources.sourceOverrides;
        const file = replacement is null
            ? SourceFile.read(fileName)
            : SourceFile.of(fileName, *replacement);
        if (file.missing.length)
            return Nullable!Digest.init;
        const found = importTextOf(file.source, &identifiers);
        if (found.isNull)
            return Nullable!Digest.init;
        texts ~= file.source;
        imports ~= found.get;
    }

    const dependsOnBodies = imports.any!(text => text.dependsOnBodies);
    SHA256 digest;
    // No text and no path has a zero byte.
    void put(in char[] text) {
        digest.put(text.representation);
        digest.put(ubyte(0));
    }
    foreach (index, fileName; sources.files) {
        put(fileName);
        put(dependsOnBodies ? texts[index].text : imports[index].text);
    }
    return digest.finish.nullable;
}


// What decides the check and is not in a file: the flags, the paths as they
// are written, and the working directory.
private string settingsOf(in SourceSet sources, in string[] hostImportPaths) {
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
    return result[];
}


// A path and what was there at the time of the check.
private struct RecordedPath {
    private const(char)[] _path;
    private FileStamp _stamp;
}


// What the record on disk says. Its bytes are a header, the stamps of the
// paths, the position after each text, and the texts: the settings and the
// paths.
private struct Record {
    import std.typecons: Nullable;

    private const(char)[] _settings;
    private Digest _rootDigest;
    private const(RecordedPath)[] _paths;

    private static struct Header {
        private ulong _numPaths;
        private Digest _rootDigest;
    }
    static assert(Header.sizeof % FileStamp.alignof == 0);

    // The settings come before the paths in the texts.
    private enum numSettings = 1;

    private const(ubyte)[] encoded() const {
        import std.algorithm.iteration: map;
        import std.array: Appender, array;
        import std.conv: to;

        Appender!(char[]) texts;
        uint[] ends;
        void put(in char[] text) {
            texts.put(text);
            ends ~= texts[].length.to!uint;
        }
        put(_settings);
        foreach (path; _paths)
            put(path._path);

        const header = Header(_paths.length, _rootDigest);
        const stamps = _paths.map!(path => path._stamp).array;
        return bytesOf((&header)[0 .. 1])
            ~ bytesOf(stamps)
            ~ bytesOf(ends)
            ~ bytesOf(texts[]);
    }

    private static const(ubyte)[] bytesOf(in void[] values) {
        return cast(const(ubyte)[]) values;
    }

    // The record in `contents`, or null when they are not one. The texts are
    // slices of `contents`.
    private static Nullable!Record decoded(const(void)[] contents) {
        import std.algorithm.iteration: map;
        import std.algorithm.sorting: isSorted;
        import std.array: array;
        import std.range: iota, zip;
        import std.typecons: nullable;

        const none = Nullable!Record.init;
        if (contents.length < Header.sizeof)
            return none;
        const header = (cast(const(Header)[]) contents[0 .. Header.sizeof])[0];
        const numPaths = header._numPaths;
        // Then the sizes below do not overflow.
        if (numPaths > contents.length / FileStamp.sizeof)
            return none;
        const numTexts = numSettings + numPaths;
        const stampsEnd = Header.sizeof + numPaths * FileStamp.sizeof;
        const endsEnd = stampsEnd + numTexts * uint.sizeof;
        if (contents.length < endsEnd)
            return none;

        const stamps =
            cast(const(FileStamp)[]) contents[Header.sizeof .. stampsEnd];
        const ends = cast(const(uint)[]) contents[stampsEnd .. endsEnd];
        const texts = cast(const(char)[]) contents[endsEnd .. $];
        if (!ends.isSorted || ends[$ - 1] != texts.length)
            return none;

        const(char)[] textAt(in size_t index) {
            const start = index == 0 ? 0 : ends[index - 1];
            return texts[start .. ends[index]];
        }
        return Record(
            textAt(0),
            header._rootDigest,
            iota(numSettings, numTexts)
                .map!textAt
                .zip(stamps)
                .map!(entry => RecordedPath(entry.expand))
                .array,
        ).nullable;
    }
}
