// Files that stay the same, or that another process reads at the same time.
module snakebite.host.files;


private:


// What says that a file is unchanged. The change time and the inode show an
// edit that keeps the size and restores the modification time, and an atomic
// replacement. The access time is not here: a read must not change the stamp.
// Finds that contents changed. It is not a digest that is hard to imitate: that
// would be a large part of the cost of a run that reads many files.
public alias ContentHash =
    imported!"std.digest.murmurhash".MurmurHash3!(contentBits, wordBits);
public alias ContentDigest = imported!"std.digest".DigestType!ContentHash;
private enum contentBits = 128, wordBits = 64;


public struct FileStamp {
    import std.datetime.systime: SysTime;
    import std.typecons: Nullable;

    public ulong device;
    public ulong inode;
    public long size;
    public long modifiedSeconds;
    public long modifiedNanoseconds;
    public long changedSeconds;
    public long changedNanoseconds;

    // The stamp of the file `path`, or null when the file has no status:
    // `errno` says why.
    public static Nullable!FileStamp of(in char[] path) @safe nothrow {
        import core.sys.posix.sys.stat: stat, stat_t;
        import std.string: toStringz;
        import std.typecons: nullable;

        const name = path.toStringz;
        stat_t info;
        const status = (() @trusted => stat(name, &info))();
        if (status != 0)
            return typeof(return).init;
        return FileStamp(
            info.st_dev,
            info.st_ino,
            info.st_size,
            info.st_mtim.tv_sec,
            info.st_mtim.tv_nsec,
            info.st_ctim.tv_sec,
            info.st_ctim.tv_nsec,
        ).nullable;
    }

    public bool isChangedSince(in SysTime time) const @safe nothrow {
        import core.time: nsecs, seconds;

        return SysTime.fromUnixTime(changedSeconds)
            + changedNanoseconds.nsecs >= time;
    }
}


// Makes `contents` the contents of the file `path`, in a directory that can be
// missing. A process that reads the file at the same time gets the old
// contents or the new ones, never a part.
public void replaceFile(in string path, in void[] contents) {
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
