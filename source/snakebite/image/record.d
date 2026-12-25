// What the records on disk that belong to one build of `sb` have in common.
module snakebite.image.record;


private:


// What says that a file is unchanged. The change time and the inode show an
// edit that keeps the size and restores the modification time, and an atomic
// replacement. The access time is not here: a read must not change the stamp.
// The stamp of a file that has no status has only `error`.
public struct FileStamp {
    import std.datetime.systime: SysTime;

    public ulong device;
    public ulong inode;
    public long size;
    public long modifiedSeconds;
    public long modifiedNanoseconds;
    public long changedSeconds;
    public long changedNanoseconds;
    // The `errno` that says why the file has no status, or 0.
    public long error;

    public static FileStamp of(in char[] path) @safe nothrow {
        import core.stdc.errno: errno;
        import core.sys.posix.sys.stat: stat, stat_t;
        import std.string: toStringz;

        const name = path.toStringz;
        stat_t info;
        const error = (() @trusted => stat(name, &info) == 0 ? 0 : errno)();
        if (error != 0) {
            FileStamp missing = { error: error };
            return missing;
        }
        return FileStamp(
            info.st_dev,
            info.st_ino,
            info.st_size,
            info.st_mtim.tv_sec,
            info.st_mtim.tv_nsec,
            info.st_ctim.tv_sec,
            info.st_ctim.tv_nsec,
        );
    }

    public bool isMissing() const @safe pure nothrow @nogc {
        return error != 0;
    }

    public bool isChangedSince(in SysTime time) const @safe {
        import core.time: nsecs, seconds;

        return SysTime.fromUnixTime(changedSeconds)
            + changedNanoseconds.nsecs >= time;
    }
}


// Writes the record `contents` to `path`. A process that reads the record at
// the same time gets the old one or the new one, never a part.
public void publishRecord(in string path, in void[] contents) {
    import std.conv: text;
    import std.file: exists, mkdirRecurse, remove, rename, write;
    import std.path: dirName;
    import std.uuid: randomUUID;

    path.dirName.mkdirRecurse;
    const temporary = text(path, ".", randomUUID);
    scope(failure)
        if (temporary.exists)
            temporary.remove;
    temporary.write(contents);
    rename(temporary, path);
}
