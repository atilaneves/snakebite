// A copy of the process as it was at one time.
module snakebite.host.snapshot;


private:


// A copy of this process that waits, in the state of the time when it was
// taken, until the process asks it something. It answers each question in one
// more copy of that same state, so that the work for one question changes
// nothing for another one. No copy changes this process.
//
// Without a copy, for example when the system permits no more processes, each
// answer is no.
public struct Snapshot {
    import core.sys.posix.sys.types: pid_t;

    // This process and the copy each have one end.
    private int _socket = none;
    private pid_t _process;

    private enum none = -1;

    @disable this(this);

    // Takes the copy. `answer` gets one question. It runs only in a copy. An
    // answer is no when `answer` throws or prints something, also if it returns
    // true.
    public void take(scope bool delegate(in char[]) answer) {
        import core.stdc.stdio: fflush;
        import core.sys.posix.fcntl: F_SETFD, fcntl, FD_CLOEXEC;
        import core.sys.posix.sys.socket: AF_UNIX, SOCK_STREAM, socketpair;
        import core.sys.posix.sys.resource: rlimit, RLIMIT_CORE, setrlimit;
        import core.sys.posix.unistd: _exit, close, fork;

        assert(_socket == none, "there is a copy already");
        int[2] sockets;
        if (socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) != 0)
            return;
        // A program that this process starts must not keep the socket open.
        foreach (socket; sockets)
            fcntl(socket, F_SETFD, FD_CLOEXEC);
        // If not, a copy can print it too.
        fflush(null);
        const process = fork();
        if (process == 0) {
            close(sockets[0]);
            // The end of a copy, by a signal too, is an answer and no failure.
            const rlimit noFile;
            setrlimit(RLIMIT_CORE, &noFile);
            try
                answerAll(sockets[1], answer);
            catch (Throwable) {
                // The process reads no answer, which is the answer no.
            }
            _exit(0);
        }
        close(sockets[1]);
        if (process == none) {
            close(sockets[0]);
            return;
        }
        _socket = sockets[0];
        _process = process;
    }

    // The answer to each of `questions`. The texts have no zero byte. The copy
    // ends after it.
    public bool[] ask(in char[][] questions) {
        import core.sys.posix.sys.socket: SHUT_WR, shutdown;
        import std.array: join;

        // Not `auto`, which is `const` here: it gets the answers.
        bool[] answers = new bool[questions.length];
        if (_socket == none || questions.length == 0)
            return answers;
        const request = questions.join(separator);
        if (writeAll(_socket, request)) {
            shutdown(_socket, SHUT_WR);
            foreach (index; cast(const(uint)[]) readAll(_socket))
                answers[index] = true;
        }
        end;
        return answers;
    }

    public ~this() {
        end;
    }

    private void end() {
        import core.stdc.errno: EINTR, errno;
        import core.sys.posix.sys.wait: waitpid;
        import core.sys.posix.unistd: close;

        if (_socket == none)
            return;
        // A copy that waits for questions ends at the end of its input.
        close(_socket);
        _socket = none;
        while (waitpid(_process, null, 0) == none && errno == EINTR) {}
    }

    // What a copy does: reads the questions from `socket` and writes the index
    // of each one with the answer yes.
    private static void answerAll(
        in int socket,
        scope bool delegate(in char[]) answer,
    ) {
        import core.sys.posix.sys.wait: wait;
        import core.sys.posix.unistd: _exit, fork;
        import std.array: split;
        import std.parallelism: totalCPUs;

        const request = cast(const(char)[]) readAll(socket);
        if (request.length == 0)
            return;
        size_t numRunning;
        foreach (index, question; request.split(separator)) {
            if (numRunning == totalCPUs && wait(null) != none)
                --numRunning;
            const process = fork();
            if (process == 0) {
                if (isYes(() => answer(question))) {
                    const uint[1] yes = [cast(uint) index];
                    writeAll(socket, yes);
                }
                _exit(0);
            }
            if (process != none)
                ++numRunning;
        }
        while (wait(null) != none) {}
    }

    private static bool isYes(scope bool delegate() answer) {
        import core.stdc.stdio: fflush, SEEK_END, tmpfile;
        import core.sys.posix.stdio: fileno;
        import core.sys.posix.unistd:
            dup2, lseek, STDERR_FILENO, STDOUT_FILENO;

        // Not `const`: `fileno` takes a mutable pointer.
        auto file = tmpfile;
        if (file is null)
            return false;
        const output = file.fileno;
        foreach (stream; [STDOUT_FILENO, STDERR_FILENO])
            if (dup2(output, stream) == none)
                return false;
        bool result;
        try
            result = answer();
        catch (Throwable)
            return false;
        fflush(null);
        return result && lseek(output, 0, SEEK_END) == 0;
    }

    private enum separator = "\0";
}


// Writes `bytes` to `socket`. The result says whether the other side took all.
private bool writeAll(in int socket, in void[] bytes) {
    import core.stdc.errno: EINTR, errno;
    import core.sys.posix.sys.socket: MSG_NOSIGNAL, send;

    size_t numWritten;
    while (numWritten != bytes.length) {
        const rest = bytes[numWritten .. $];
        const count = send(socket, rest.ptr, rest.length, MSG_NOSIGNAL);
        if (count >= 0)
            numWritten += count;
        else if (errno != EINTR)
            return false;
    }
    return true;
}


// What comes from `socket` until all of the other side closed it.
private const(void)[] readAll(in int socket) {
    import core.stdc.errno: EINTR, errno;
    import core.sys.posix.unistd: read;

    enum chunkSize = 4096;
    ubyte[] bytes;
    while (true) {
        ubyte[chunkSize] chunk = void;
        const count = read(socket, chunk.ptr, chunk.length);
        if (count > 0)
            bytes ~= chunk[0 .. count];
        else if (count == 0 || errno != EINTR)
            return bytes;
    }
}
