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
    // Whether dmd checked the program in this process. If not, a record says
    // that the check holds.
    private bool _isCheckedByDmd;
    // The files that dmd read at the check of the record. Sorted.
    private const(RecordedPath)[] _checkedFiles;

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
    }

    // Uses the record. When it does not hold, calls `runDmd`, which runs dmd
    // on the program and throws the errors that it finds, and writes the
    // record.
    public void ensure(RunDmd)(scope RunDmd runDmd) {
        if (!isRecorded)
            check(runDmd);
    }

    // As `ensure`, for a module in the file `fileName` that the program turns
    // out to import. An edit of a function body can make dmd load a module
    // that the check of the record did not see.
    public void ensureModule(RunDmd)(
        in char[] fileName,
        scope RunDmd runDmd,
    ) {
        import std.algorithm.iteration: map;
        import std.range: assumeSorted;

        const isChecked = _isCheckedByDmd || _checkedFiles
            .map!(file => file._path)
            .assumeSorted
            .contains(fileName);
        if (!isChecked)
            check(runDmd);
    }

    private void check(RunDmd)(scope RunDmd runDmd) {
        import snakebite.frontend.compiler: filesLoadedBy;

        _isCheckedByDmd = true;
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
        if (!loaded.isComplete)
            return none;
        const roots = recordedRoots(loaded);
        if (roots.isNull)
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
        return Record(
            _settings,
            roots.get,
            paths,
            loaded.fileNames.length,
        ).nullable;
    }

    // What the record says of the root modules, or null when the text of one
    // cannot be read as D (`importTextOf`).
    private Nullable!(RecordedRoot[]) recordedRoots(in LoadedFiles loaded)
        const
    {
        import std.typecons: nullable;

        RecordedRoot[] roots;
        foreach (index, fileName; _sources.files) {
            const read = readRoot(index);
            if (read.isNull)
                return typeof(return).init;
            const text = read.get;
            const bodies = text.decidingBodies(index, loaded);
            const isReplaced = (fileName in _sources.sourceOverrides) !is null;
            const stamp = isReplaced ? FileStamp.init : FileStamp.of(fileName);
            roots ~= RecordedRoot(stamp, text.digestOf(bodies), bodies);
        }
        return roots.nullable;
    }

    // The text of the root module with the index `index`, or null when it
    // cannot be read as D.
    private Nullable!RootText readRoot(in size_t index) const {
        import snakebite.frontends.syntax.identifiers: Identifiers;
        import snakebite.frontends.syntax.imports: importTextOf;
        import snakebite.frontends.syntax.source: SourceFile;
        import std.algorithm.comparison: among;
        import std.path: extension;
        import std.typecons: nullable;

        // An estimate for a small file.
        enum numExpectedIdentifiers = 256;

        const fileName = _sources.files[index];
        // dmd compiles a C file too, and its imports have another grammar.
        if (!fileName.extension.among(".d", ".di"))
            return typeof(return).init;
        const replacement = fileName in _sources.sourceOverrides;
        const file = replacement is null
            ? SourceFile.read(fileName)
            : SourceFile.of(fileName, *replacement);
        if (file.missing.length)
            return typeof(return).init;
        // `auto`: a new identifier gets a number.
        auto identifiers = Identifiers(numExpectedIdentifiers);
        // `auto`: the result has it as mutable.
        auto imports = importTextOf(file.source, &identifiers);
        return imports.isNull
            ? typeof(return).init
            : RootText(file.source.text, imports.get).nullable;
    }

    // Whether the record on disk is for this program and nothing that it
    // names changed.
    private bool isRecorded() {
        import std.algorithm.searching: all;
        import std.range: enumerate;

        const decoded = Record.decoded(contentsOf(_recordPath));
        if (decoded.isNull)
            return false;
        const record = decoded.get;
        const isSame = record._settings == _settings
            && record._roots.length == _sources.files.length
            && record._paths.all!(path => isTextOnDisk(path))
            && record._roots.enumerate.all!(root => hasSameText(root.expand));
        if (isSame)
            _checkedFiles = record.readFiles;
        return isSame;
    }

    // Whether the text of the root module with the index `index` still decides
    // the same as at the time of the record. The stamp says it with no read.
    private bool hasSameText(in size_t index, in RecordedRoot recorded) const {
        const fileName = _sources.files[index];
        if (isTextOnDisk(RecordedPath(fileName, recorded._stamp)))
            return true;
        const read = readRoot(index);
        return !read.isNull
            && read.get.digestOf(recorded._bodies) == recorded._digest;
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


// The text of a root module, and what of it can decide the check.
private struct RootText {
    import snakebite.frontend.loaded: LoadedFiles;
    import snakebite.frontends.syntax.imports: ImportText;

    private string _text;
    private ImportText _imports;

    // The numbers of the bodies that decided the check `loaded`. This is the
    // root module with the index `root`. Sorted.
    private uint[] decidingBodies(in size_t root, in LoadedFiles loaded) const
    {
        import std.algorithm.iteration: filter, map;
        import std.algorithm.searching: any;
        import std.array: array;
        import std.range: iota;

        const offsets = loaded.decidingPlaces
            .filter!(place => place.root == root)
            .map!(place => place.offset)
            .array;
        return iota(cast(uint) _imports.bodies.length)
            .filter!(number => loaded.dependsOnAllBodies || offsets.any!(
                offset => offset >= _imports.bodies[number].start
                    && offset < _imports.bodies[number].end,
            ))
            .array;
    }

    // The digest of the part of the text that decides the check, where
    // `bodies` are the numbers of the function bodies in it.
    private Digest digestOf(in uint[] bodies) const {
        import std.digest.sha: SHA256;
        import std.string: representation;

        SHA256 digest;
        digest.put(_imports.text.representation);
        foreach (number; bodies) {
            // An edit outside the bodies can remove one, but changes the text
            // before this.
            if (number >= _imports.bodies.length)
                break;
            const body_ = _imports.bodies[number];
            digest.put(_text[body_.start .. body_.end].representation);
        }
        return digest.finish;
    }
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
    put("files:", sources.files);
    return result[];
}


// A path and what was there at the time of the check.
private struct RecordedPath {
    private const(char)[] _path;
    private FileStamp _stamp;
}


// What a root module was at the time of the check. A text that is not the one
// of the file has the initial stamp, which no file has.
private struct RecordedRoot {
    private FileStamp _stamp;
    private Digest _digest;
    // The numbers of the function bodies in the digest. Sorted.
    private const(uint)[] _bodies;
}


// What the record on disk says. Its bytes are a header, then the fixed part of
// each root module, the stamps of the paths, the numbers of the bodies, the
// position after each text, and the texts: the settings and the paths.
private struct Record {
    import std.typecons: Nullable;

    private const(char)[] _settings;
    private const(RecordedRoot)[] _roots;
    private const(RecordedPath)[] _paths;
    // The first ones of the paths are the files that dmd read, sorted.
    private size_t _numReadFiles;

    private static struct Header {
        private ulong _numRoots;
        private ulong _numPaths;
        private ulong _numReadFiles;
        private ulong _numBodies;
    }

    // The part of a root module that has the same size for each one.
    private static struct Root {
        private FileStamp _stamp;
        private Digest _digest;
        private ulong _numBodies;
    }

    // The settings come before the paths in the texts.
    private enum numSettings = 1;

    private const(RecordedPath)[] readFiles() const {
        return _paths[0 .. _numReadFiles];
    }

    private const(ubyte)[] encoded() const {
        import std.algorithm.iteration: joiner, map;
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

        const roots = _roots
            .map!(root => Root(root._stamp, root._digest, root._bodies.length))
            .array;
        const bodies = _roots.map!(root => root._bodies).joiner.array;
        const stamps = _paths.map!(path => path._stamp).array;
        const header = Header(
            roots.length,
            stamps.length,
            _numReadFiles,
            bodies.length,
        );
        return bytesOf((&header)[0 .. 1])
            ~ bytesOf(roots)
            ~ bytesOf(stamps)
            ~ bytesOf(bodies)
            ~ bytesOf(ends)
            ~ bytesOf(texts[]);
    }

    private static const(ubyte)[] bytesOf(in void[] values) {
        return cast(const(ubyte)[]) values;
    }

    // The record in `contents`, or null when they are not one. The texts are
    // slices of `contents`.
    private static Nullable!Record decoded(const(void)[] contents) {
        import std.algorithm.iteration: map, sum;
        import std.algorithm.searching: any;
        import std.algorithm.sorting: isSorted;
        import std.array: array;
        import std.range: iota, zip;
        import std.typecons: nullable;

        // `auto`: each part is taken from its start.
        auto rest = contents;
        bool isShort;
        const(T)[] take(T)(in ulong numValues) {
            // The size does not overflow after this.
            isShort = isShort || numValues > rest.length / T.sizeof;
            if (isShort)
                return null;
            const size = cast(size_t) numValues * T.sizeof;
            scope(exit) rest = rest[size .. $];
            return cast(const(T)[]) rest[0 .. size];
        }

        const none = Nullable!Record.init;
        const headers = take!Header(1);
        if (isShort)
            return none;
        const header = headers[0];
        const roots = take!Root(header._numRoots);
        const stamps = take!FileStamp(header._numPaths);
        const bodies = take!uint(header._numBodies);
        const ends = take!uint(numSettings + stamps.length);
        if (isShort || header._numReadFiles > stamps.length)
            return none;
        const texts = cast(const(char)[]) rest;
        // Then the sum does not overflow.
        const isEachPossible =
            !roots.any!(root => root._numBodies > bodies.length);
        const hasAllBodies = isEachPossible
            && roots.map!(root => root._numBodies).sum == bodies.length;
        if (!ends.isSorted || ends[$ - 1] != texts.length || !hasAllBodies)
            return none;

        const(char)[] textAt(in size_t index) {
            const start = index == 0 ? 0 : ends[index - 1];
            return texts[start .. ends[index]];
        }
        RecordedRoot[] recordedRoots;
        size_t numDone;
        foreach (root; roots) {
            const end = numDone + cast(size_t) root._numBodies;
            recordedRoots ~=
                RecordedRoot(root._stamp, root._digest, bodies[numDone .. end]);
            numDone = end;
        }
        return Record(
            textAt(0),
            recordedRoots,
            iota(numSettings, ends.length)
                .map!textAt
                .zip(stamps)
                .map!(entry => RecordedPath(entry.expand))
                .array,
            cast(size_t) header._numReadFiles,
        ).nullable;
    }
}
