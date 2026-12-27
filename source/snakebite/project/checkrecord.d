// The record on disk of a saved check (ADR-0023).
module snakebite.project.checkrecord;


private:


// A path and the stamp of what was there at the time of the check, or null
// when nothing was there.
package struct RecordedPath {
    import snakebite.host.files: FileStamp;
    import std.typecons: Nullable;

    public const(char)[] path;
    public Nullable!FileStamp stamp;
}


// What a root module was at the time of the check.
package struct RecordedRoot {
    import snakebite.frontends.syntax.roottext: RootText;
    import snakebite.host.files: FileStamp;
    import std.typecons: Nullable;

    // Null when the text was not that of the file.
    public Nullable!FileStamp stamp;
    public RootText.Digest digest;
    // The function bodies in the digest.
    public const(RootText.DecidingBody)[] bodies;
    // What the digest is of besides the bodies.
    public RootText.Extent extent;
}


// What the record on disk says. Its bytes are a digest of the other ones, a
// header, the fixed part of each root module, the stamps of the paths, the
// function bodies, the offset after each text, and the texts: the settings and
// the paths.
package struct CheckRecord {
    import snakebite.host.files: FileStamp;
    import std.digest.murmurhash: MurmurHash3;
    import std.typecons: Nullable;

    // What decides the check and is not in a file.
    public const(char)[] settings;
    public const(RecordedRoot)[] roots;
    // The files of the imported modules that dmd checked. Sorted.
    public const(RecordedPath)[] checkedFiles;
    // The other paths that decide the check.
    public const(RecordedPath)[] otherPaths;

    private static struct Header {
        private ulong _numRoots;
        private ulong _numCheckedFiles;
        private ulong _numOtherPaths;
        private ulong _numBodies;
    }

    // The part of a root module that has the same size for each one.
    private static struct Root {
        import snakebite.frontends.syntax.roottext: RootText;

        private FileStamp _stamp;
        private RootText.Digest _digest;
        private uint _numBodies;
        private RootText.Extent _extent;
    }

    // It finds a byte that the disk or another program changed. It is not a
    // digest that is hard to imitate: that would be the main cost of a check
    // that holds.
    private alias Checksum = MurmurHash3!(checksumBits, wordBits);
    private enum checksumBits = 128;
    private enum wordBits = 64;

    // Stands for no stamp: a file system gives no file the inode 0.
    private enum noStamp = FileStamp.init;

    // The settings come before the paths in the texts.
    private enum numSettings = 1;

    package const(ubyte)[] encoded() const @safe pure {
        import std.algorithm.iteration: joiner, map;
        import std.array: Appender, array;
        import std.conv: to;
        import std.digest: digest;

        const paths = checkedFiles ~ otherPaths;
        Appender!(char[]) texts;
        uint[] ends;
        void put(in char[] text) {
            texts.put(text);
            ends ~= texts[].length.to!uint;
        }
        put(settings);
        foreach (path; paths)
            put(path.path);

        const fixedRoots = roots
            .map!(root => Root(
                root.stamp.get(noStamp),
                root.digest,
                root.bodies.length.to!uint,
                root.extent,
            ))
            .array;
        const bodies = roots.map!(root => root.bodies).joiner.array;
        const stamps = paths.map!(path => path.stamp.get(noStamp)).array;
        const header = [Header(
            roots.length,
            checkedFiles.length,
            otherPaths.length,
            bodies.length,
        )];
        const parts = bytesOf(header)
            ~ bytesOf(fixedRoots)
            ~ bytesOf(stamps)
            ~ bytesOf(bodies)
            ~ bytesOf(ends)
            ~ bytesOf(texts[]);
        return digest!Checksum(parts) ~ parts;
    }

    // @trusted: the values have no pointers and no padding, and a reader of
    // the bytes cannot change them.
    private static const(ubyte)[] bytesOf(T)(return scope const(T)[] values)
        @trusted @nogc nothrow pure
    {
        return cast(const(ubyte)[]) values;
    }

    // The record in `contents`, or null when they are not one. The texts are
    // slices of `contents`.
    package static Nullable!CheckRecord decoded(const(void)[] contents) {
        import std.algorithm.iteration: map, sum;
        import std.algorithm.sorting: isSorted;
        import std.array: array;
        import std.digest: digest, DigestType;
        import std.range: iota, zip;
        import std.typecons: nullable;
        import snakebite.frontends.syntax.roottext: RootText;

        const none = Nullable!CheckRecord.init;
        enum checksumSize = DigestType!Checksum.sizeof;
        const isChanged = contents.length < checksumSize
            || contents[0 .. checksumSize]
                != digest!Checksum(contents[checksumSize .. $]);
        if (isChanged)
            return none;
        // `auto`: each part is taken from its start.
        auto rest = contents[checksumSize .. $];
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

        enum numHeaders = 1;
        const headers = take!Header(numHeaders);
        if (isShort)
            return none;
        const header = headers[0];
        const roots = take!Root(header._numRoots);
        const checkedStamps = take!FileStamp(header._numCheckedFiles);
        const otherStamps = take!FileStamp(header._numOtherPaths);
        const bodies =
            take!(RootText.DecidingBody)(header._numBodies);
        const numPaths = checkedStamps.length + otherStamps.length;
        const ends = take!uint(numSettings + numPaths);
        if (isShort)
            return none;
        const texts = cast(const(char)[]) rest;
        const numRootBodies =
            roots.map!(root => size_t(root._numBodies)).sum;
        if (!ends.isSorted || ends[$ - 1] != texts.length
                || numRootBodies != bodies.length)
            return none;

        const(char)[] textAt(in size_t index) {
            const start = index == 0 ? 0 : ends[index - 1];
            return texts[start .. ends[index]];
        }
        RecordedPath[] pathsOf(in FileStamp[] stamps, in size_t firstText) {
            return iota(firstText, firstText + stamps.length)
                .map!textAt
                .zip(stamps.map!stampOf)
                .map!(entry => RecordedPath(entry.expand))
                .array;
        }
        CheckRecord record;
        record.settings = textAt(0);
        record.checkedFiles = pathsOf(checkedStamps, numSettings);
        record.otherPaths =
            pathsOf(otherStamps, numSettings + checkedStamps.length);
        size_t numDone;
        foreach (root; roots) {
            const end = numDone + root._numBodies;
            record.roots ~= RecordedRoot(
                stampOf(root._stamp),
                root._digest,
                bodies[numDone .. end],
                root._extent,
            );
            numDone = end;
        }
        return record.nullable;
    }

    private static Nullable!FileStamp stampOf(in FileStamp stamp)
        @safe @nogc nothrow pure
    {
        return stamp == noStamp
            ? Nullable!FileStamp.init
            : Nullable!FileStamp(stamp);
    }
}
