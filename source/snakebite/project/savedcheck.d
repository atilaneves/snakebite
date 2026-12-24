// The saved check of the modules that a program imports (ADR-0022).
module snakebite.project.savedcheck;


private:


import snakebite.image.record: FileStamp;
import snakebite.project.dub: SourceSet;


// Says that dmd finds no error in the declarations of the modules that a
// program imports, with the flags and the paths of the program. dmd rejects a
// program with such an error also when nothing uses the declaration. A
// frontend that reads a declaration only when something uses it does not see
// the error, so dmd checks the program one time, and a record on disk says for
// the next processes that the check holds.
//
// The working directory must be the one that the frontend runs in.
public struct SavedCheck {
    import std.datetime.systime: SysTime;
    import std.typecons: Nullable;

    private const(SourceSet) _sources;
    // Runs dmd on the program, and throws the errors that it finds.
    private void delegate() _runDmd;
    // A file that changed since this time can have another text for dmd than
    // for the record.
    private SysTime _start;
    private string _recordPath;
    private string _settings;
    // Null when the text of a root module has a syntax error: dmd reports it,
    // and there is no record.
    private Nullable!RootText _roots;
    // The modules of the check. Sorted.
    private const(char)[][] _modules;

    // `hostImportPaths` are the import paths that the frontend has before
    // those of `sources`.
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
        _roots = rootTextOf(sources);
    }

    // Uses the record, or runs dmd when the record does not hold.
    public void ensure() {
        if (!isRecorded)
            renew;
    }

    // Whether the check saw the module `moduleName`, or it is a root module.
    // The fused frontend asks this for each import declaration that it
    // analyses: with the answer no, the record is not for this program, and
    // `renew` must run before the program is compiled.
    public bool covers(in char[] moduleName) const {
        import std.algorithm.searching: canFind;
        import std.range: assumeSorted;

        return _modules.assumeSorted.contains(moduleName)
            || (!_roots.isNull && _roots.get.names.canFind(moduleName));
    }

    // Runs dmd on the program, throws the errors that it finds, and writes
    // the record when there is none.
    public void renew() {
        import snakebite.frontend.compiler: filesLoadedBy;
        import std.algorithm.iteration: map;
        import std.array: array;
        import std.file: FileException;

        const loaded = filesLoadedBy(_runDmd);
        _modules = loaded.modules.map!(name => cast(const(char)[]) name).array;
        if (_roots.isNull || !loaded.isComplete)
            return;
        try
            save(loaded);
        catch (FileException) {
            // A project that cannot be written to runs with no record.
        }
    }

    // Writes the record of `loaded`, unless a file changed since the start.
    private void save(
        in imported!"snakebite.frontend.loaded".LoadedFiles loaded,
    ) const {
        import snakebite.image.record: publishRecord;
        import std.algorithm.iteration: map;
        import std.algorithm.searching: any;
        import std.array: array;
        import std.string: toStringz;

        static FileStamp stampOf(in string file) {
            return FileStamp.of(file.toStringz);
        }
        bool isUnreliable(in FileStamp stamp) {
            return stamp.isMissing || stamp.isChangedSince(_start);
        }

        const reached =
            loaded.reachedRoots.map!(index => _sources.files[index]).array;
        // The text of such a file is not the one on disk.
        if (reached.any!(file => file in _sources.sourceOverrides))
            return;
        const files = loaded.files ~ reached;
        const fileStamps = files.map!stampOf.array;
        const placeStamps = loaded.places.map!stampOf.array;
        if (fileStamps.any!isUnreliable
                || placeStamps.any!(stamp => stamp.isChangedSince(_start))
                || _sources.files.any!(file =>
                    stampOf(file).isChangedSince(_start)))
            return;
        publishRecord(_recordPath, encoded(
            _settings,
            _roots.get.importsDigest,
            files ~ loaded.places,
            fileStamps ~ placeStamps,
            loaded.modules,
        ));
    }

    // Whether the record on disk is for this program and nothing that it
    // names changed. Sets the modules of the check.
    private bool isRecorded() {
        import std.algorithm.searching: any;
        import std.file: exists, read;
        import std.range: assumeSorted;

        if (_roots.isNull || !_recordPath.exists)
            return false;
        const decoded = Record.decode(_recordPath.read);
        if (decoded.isNull)
            return false;
        const record = decoded.get;
        if (record.settings != _settings
                || record.importsDigest != _roots.get.importsDigest)
            return false;
        foreach (index, stamp; record.stamps)
            if (FileStamp.of(record.path(index)) != stamp)
                return false;
        _modules = record.modules;
        return !_roots.get.names.any!(name =>
            _modules.assumeSorted.contains(name));
    }
}


// What the record needs from the text of the root modules.
private struct RootText {
    private string[] names;
    // The digest of all the import declarations, in the order of the root
    // files and of the text.
    private ubyte[32] importsDigest;
}


// Null when a text has a syntax error.
private imported!"std.typecons".Nullable!RootText rootTextOf(in SourceSet sources) {
    import snakebite.frontends.fused.compile: sourceOf;
    import snakebite.frontends.syntax.identifiers: Identifiers;
    import snakebite.frontends.syntax.imports: importTextOf;
    import snakebite.frontends.syntax.source: Source;
    import std.digest.sha: SHA256;
    import std.path: baseName, stripExtension;
    import std.string: representation;
    import std.typecons: Nullable, nullable;

    // An estimate for a small program.
    enum numExpectedIdentifiers = 256;

    auto identifiers = Identifiers(numExpectedIdentifiers);
    RootText result;
    SHA256 digest;
    foreach (file; sources.files) {
        const replacement = file in sources.sourceOverrides;
        auto source = replacement is null
            ? sourceOf(file)
            : Source(file, *replacement ~ '\0');
        const found = importTextOf(source, identifiers);
        if (found.isNull)
            return Nullable!RootText.init;
        const text = found.get;
        digest.put(text.imports.representation);
        result.names ~= text.moduleName.length
            ? text.moduleName : file.baseName.stripExtension;
    }
    result.importsDigest = digest.finish;
    return result.nullable;
}


// What decides the check and is not in a file: the flags, the paths as they
// are written, and the working directory.
private string settingsOf(
    in SourceSet sources, in string[] hostImportPaths,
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
    return result[];
}


// The record on disk. A new process reads it, so each part is a slice of the
// bytes of the file: the header, the stamps, the end of each string in the
// text, and the text. The text has the settings, then the paths, with a zero
// byte after each, then the names of the modules.
private struct Record {
    private static struct Header {
        private uint settingsLength;
        private uint numPaths;
        private uint numModules;
        private uint textLength;
        private ubyte[32] importsDigest;
    }
    static assert(Header.sizeof % FileStamp.alignof == 0);

    private const(Header)* _header;
    private const(FileStamp)[] _stamps;
    private const(uint)[] _ends;
    private const(char)[] _text;

    // The record in `contents`, or null when they are not one.
    private static imported!"std.typecons".Nullable!Record decode(
        const(void)[] contents,
    ) {
        import std.algorithm.sorting: isSorted;
        import std.typecons: Nullable, nullable;

        if (contents.length < Header.sizeof)
            return Nullable!Record.init;
        auto header = cast(const(Header)*) contents.ptr;
        // `ulong`: the sums of the sizes do not overflow.
        const ulong stampsEnd =
            Header.sizeof + ulong(header.numPaths) * FileStamp.sizeof;
        const ulong endsEnd = stampsEnd
            + (ulong(header.numPaths) + header.numModules) * uint.sizeof;
        if (contents.length != endsEnd + header.textLength)
            return Nullable!Record.init;

        Record result;
        result._header = header;
        result._stamps =
            cast(const(FileStamp)[]) contents[Header.sizeof .. stampsEnd];
        result._ends = cast(const(uint)[]) contents[stampsEnd .. endsEnd];
        result._text = cast(const(char)[]) contents[endsEnd .. $];
        const ends = header.settingsLength ~ result._ends
            ~ header.textLength;
        return ends.isSorted ? result.nullable : Nullable!Record.init;
    }

    private const(char)[] settings() const {
        return _text[0 .. _header.settingsLength];
    }

    private ubyte[32] importsDigest() const {
        return _header.importsDigest;
    }

    // The stamp of each path.
    private const(FileStamp)[] stamps() const {
        return _stamps;
    }

    // The path `index`, with a zero byte after it.
    private const(char)* path(in size_t index) const {
        return entry(index).ptr;
    }

    private const(char)[][] modules() const {
        auto result = new const(char)[][_header.numModules];
        foreach (index, ref name; result)
            name = entry(_header.numPaths + index);
        return result;
    }

    private const(char)[] entry(in size_t index) const {
        const start = index == 0 ? _header.settingsLength : _ends[index - 1];
        return _text[start .. _ends[index]];
    }
}


// The bytes of the record. `stamps` are those of `paths`.
private const(ubyte)[] encoded(
    in string settings,
    in ubyte[32] importsDigest,
    in string[] paths,
    in FileStamp[] stamps,
    in string[] modules,
) {
    import std.array: Appender;
    import std.conv: to;

    Appender!(char[]) text;
    uint[] ends;
    text.put(settings);
    foreach (path; paths) {
        text.put(path);
        text.put('\0');
        ends ~= text[].length.to!uint;
    }
    foreach (name; modules) {
        text.put(name);
        ends ~= text[].length.to!uint;
    }
    const header = Record.Header(
        settings.length.to!uint,
        paths.length.to!uint,
        modules.length.to!uint,
        text[].length.to!uint,
        importsDigest,
    );
    return cast(const(ubyte)[]) (&header)[0 .. 1]
        ~ cast(const(ubyte)[]) stamps
        ~ cast(const(ubyte)[]) ends
        ~ cast(const(ubyte)[]) text[];
}
