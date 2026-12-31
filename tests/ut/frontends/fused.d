module ut.frontends.fused;


import core.thread: Thread;
import std.conv: text;
import ut.frontends;


private immutable JitSetting jitEnabled = JitSetting(/*enabled*/ true);
private immutable JitSetting jitDisabled = JitSetting(/*enabled*/ false);


@("validProgram.agreesWithDmd.jit")
unittest {
    42.shouldAgreeOnFrontends(
        q{
            struct Pair {
                int left;
                int right;

                int sum() const {
                    return left + right;
                }
            }

            int main() {
                const pair = Pair(19, 23);
                return pair.sum;
            }
        },
        jitEnabled,
    );
}


@("validProgram.agreesWithDmd.noJit")
unittest {
    42.shouldAgreeOnFrontends(
        q{
            int fib(int n) {
                if (n <= 1)
                    return n;
                return fib(n - 1) + fib(n - 2);
            }

            int main() {
                return fib(9) + 8;
            }
        },
        jitDisabled,
    );
}


@("validProgram.hotLoop.jitAndNoJit")
unittest {
    enum code = q{
        int accumulate(int limit) {
            int total;
            foreach (i; 0 .. limit)
                total += (i & 3);
            return total;
        }

        int main() {
            int result;
            foreach (_; 0 .. 200)
                result = accumulate(20);
            return result;
        }
    };

    30.shouldBeFusedStatusOf(code, jitEnabled);
    30.shouldBeFusedStatusOf(code, jitDisabled);
}


@("validProgram.programArguments")
unittest {
    enum code = q{
        int main(string[] args) {
            if (args.length != 3)
                return 1;
            return args[0] == "sb" && args[1] == "alpha" && args[2] == "beta"
                ? 42
                : 2;
        }
    };

    42.shouldBeFusedStatusOf(code, testJit, ["sb", "alpha", "beta"]);
}


@("moduleConstructor.runsBeforeMain.jitAndNoJit")
unittest {
    enum code = q{
        __gshared int steps;

        shared static this() {
            steps = 10;
        }

        int main() {
            return steps + 32;
        }
    };

    42.shouldAgreeOnFrontends(code, jitEnabled);
    42.shouldAgreeOnFrontends(code, jitDisabled);
}


@("multiModule.inMemoryImports.jitAndNoJit")
unittest {
    const sources = [
        FusedSource(
            "helper.d",
            q{
                module helper;

                __gshared int helperBonus;

                shared static this() {
                    helperBonus = 1;
                }

                int add(int left, int right) {
                    return left + right;
                }
            },
        ),
        FusedSource(
            "app.d",
            q{
                module app;

                import helper;

                int main() {
                    return add(41, helperBonus);
                }
            },
        ),
    ];

    runFused(sources, jitEnabled).should == 42;
    runFused(sources, jitDisabled).should == 42;
}


@("pragmaMsg.printsMessageAsDmd")
@Tags("captures-stderr")
unittest {
    enum code = q{
        int main() {
            pragma(msg, "fused ", 20 + 22);
            pragma(msg, "second line");
            return 42;
        }
    };

    int status;
    const output = captureStderr({
        status = runFused(code, jitEnabled);
    });

    status.should == 42;
    output.should == "fused 42\nsecond line\n";
}

// Captures bytes written to C stderr (fd 2) while `action` runs.
private string captureStderr(scope void delegate() action) {
    import core.stdc.stdio: fclose, fflush, fileno, fread, rewind, stderr,
        tmpfile;
    import core.sys.posix.unistd: close, dup, dup2, STDERR_FILENO;
    import std.array: Appender;
    import std.exception: errnoEnforce;

    // `auto`: `tmpfile` returns a mutable `FILE*`.
    auto sink = tmpfile;
    errnoEnforce(sink !is null, "tmpfile");
    scope(exit) fclose(sink);

    fflush(stderr);
    const savedFd = dup(STDERR_FILENO);
    errnoEnforce(savedFd >= 0, "dup");
    scope(exit) close(savedFd);

    dup2(fileno(sink), STDERR_FILENO);
    {
        scope(exit) {
            fflush(stderr);
            dup2(savedFd, STDERR_FILENO);
        }
        action();
    }

    fflush(sink);
    rewind(sink);
    Appender!string captured;
    enum bufferBytes = 4096;
    char[bufferBytes] buffer;
    for (;;) {
        const numRead = fread(buffer.ptr, char.sizeof, buffer.length, sink);
        if (numRead == 0)
            break;
        captured.put(buffer[0 .. numRead]);
    }
    return captured[];
}


@("invalid.syntaxErrorReturnsInvalid")
unittest {
    shouldBeInvalidInFused("int main() { return ; }\n");
}


@("invalid.semanticErrorReturnsInvalid")
unittest {
    shouldBeInvalidInFused(q{
        int main() {
            int value = "not an int";
            return value;
        }
    });
}


@("invalid.duplicateMainAcrossRootModulesReturnsInvalid")
unittest {
    const sources = [
        FusedSource("first.d", "module first; int main() { return 1; }\n"),
        FusedSource("second.d", "module second; int main() { return 2; }\n"),
    ];

    // `auto`: `FusedOwner` is non-copyable.
    auto owner = compileFusedProgram(sources);
    owner.isValid.should == false;
}


@("notImplemented.throwsWithoutExiting")
unittest {
    enum code = "void main() {\n    asm { nop; }\n}\n";

    runFused(code, testJit, fileName: "custom.d")
        .shouldThrowWithMessage!NotImplementedException(
            "custom.d(2): fused frontend: not implemented: `asm` in a function",
        );
}


@("refuse.templateRecursionThrowsWithoutExiting")
unittest {
    enum code = "enum Recurse(int n) = Recurse!(n + 1);\n"
        ~ "int main() {\n    return Recurse!0;\n}\n";

    runFused(code, testJit, fileName: "recurse.d")
        .shouldThrowWithMessage!RefusedException(
            "recurse.d(1): template instance of `Recurse` recursive expansion "
                ~ "exceeded allowed nesting limit",
        );
}


@("parallel.compilesAndRunsConcurrentlyAcrossThreads")
unittest {
    enum numWorkers = 8;
    enum baseStatus = 20;
    enum asmCode = "void main() {\n    asm { nop; }\n}\n";
    enum loopCode = "enum Loop(int n) = Loop!(n + 1);\n"
        ~ "int main() { return Loop!0; }\n";
    // `auto`: each worker writes its own error slot.
    auto errors = new string[numWorkers];
    // `auto`: `Thread.start` and `Thread.join` are not `const`.
    auto workers = new Thread[numWorkers];

    foreach (index; 0 .. numWorkers) {
        const workerIndex = index;
        workers[index] = new Thread({
            try {
                const jit = workerIndex % 2 == 0 ? jitEnabled : jitDisabled;
                const expected = cast(int) (baseStatus + workerIndex);
                const validCode = text(
                    "int main() { return ",
                    expected,
                    "; }\n",
                );
                expected.shouldBeFusedStatusOf(validCode, jit);

                shouldBeInvalidInFused("int main() { return ; }\n", jit);

                const asmFile = text("worker_", workerIndex, ".d");
                const asmMessage = text(
                    asmFile,
                    "(2): fused frontend: not implemented: `asm` in a function",
                );
                runFused(asmCode, jit, fileName: asmFile)
                    .shouldThrowWithMessage!NotImplementedException(asmMessage);

                const loopFile = text("loop_", workerIndex, ".d");
                const loopMessage = text(
                    loopFile,
                    "(1): template instance of `Loop` recursive expansion "
                        ~ "exceeded allowed nesting limit",
                );
                runFused(loopCode, jit, fileName: loopFile)
                    .shouldThrowWithMessage!RefusedException(loopMessage);
            } catch (Throwable throwable) {
                errors[workerIndex] = throwable.msg;
            }
        });
        workers[index].start;
    }

    foreach (worker; workers)
        worker.join;

    foreach (error; errors)
        error.should == "";
}
