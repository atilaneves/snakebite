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


@("unittest.passingWithMain.jitAndNoJit")
unittest {
    enum code = q{
        __gshared int steps;

        shared static this() {
            steps = 10;
        }

        unittest {
            assert(steps == 10);
            steps += 32;
        }

        int main() {
            return steps;
        }
    };

    42.shouldAgreeOnFrontends(code, jitEnabled);
    42.shouldAgreeOnFrontends(code, jitDisabled);
}


@("unittest.passingWithoutMain")
unittest {
    enum code = q{
        int twice(int value) {
            return value * 2;
        }

        unittest {
            assert(twice(21) == 42);
        }
    };

    0.shouldAgreeOnFrontends(code, jitEnabled);
    0.shouldAgreeOnFrontends(code, jitDisabled);
}


@("unittest.failingSkipsMain")
unittest {
    enum code = q{
        unittest {
            assert(false);
        }

        int main() {
            return 42;
        }
    };

    1.shouldBeFusedStatusOf(code, jitEnabled);
    1.shouldBeFusedStatusOf(code, jitDisabled);
}


@("multiModule.inMemoryImportsAndUnittests.jitAndNoJit")
unittest {
    const sources = [
        FusedSource(
            "helper.d",
            q{
                module helper;

                __gshared int helperTested;

                int add(int left, int right) {
                    return left + right;
                }

                unittest {
                    assert(add(2, 3) == 5);
                    helperTested = 1;
                }
            },
        ),
        FusedSource(
            "app.d",
            q{
                module app;

                import helper;

                unittest {
                    assert(add(20, 21) == 41);
                }

                int main() {
                    return add(41, helperTested);
                }
            },
        ),
    ];

    runFused(sources, jitEnabled).should == 42;
    runFused(sources, jitDisabled).should == 42;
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
    // `auto`: each thread writes its own error slot.
    auto errors = new string[numWorkers];
    auto workers = new Thread[numWorkers];

    foreach (index; 0 .. numWorkers) {
        const workerIndex = index;
        workers[index] = new Thread({
            try {
                const jit = workerIndex % 2 == 0 ? jitEnabled : jitDisabled;
                const expected = cast(int) (baseStatus + workerIndex);
                const validCode = text(
                    "int main() { return ", expected, "; }\n",
                );
                const status = runFused(validCode, jit);
                if (status != expected)
                    errors[workerIndex] = text(
                        "expected status ", expected, ", got ", status,
                    );

                // `auto`: `FusedOwner` is non-copyable.
                auto invalid = compileFusedProgram(
                    "int main() { return ; }\n",
                    jit,
                );
                if (invalid.isValid)
                    errors[workerIndex] = "expected invalid program";

                bool sawNotImplemented;
                try
                    cast(void) compileFusedProgram(
                        "void main() {\n    asm { nop; }\n}\n",
                        jit,
                        text("worker_", workerIndex, ".d"),
                    );
                catch (NotImplementedException exception)
                    sawNotImplemented = exception.msg == text(
                        "worker_",
                        workerIndex,
                        ".d(2): fused frontend: not implemented: `asm` in a "
                            ~ "function",
                    );
                if (!sawNotImplemented)
                    errors[workerIndex] = "missing NotImplementedException";

                bool sawRefused;
                try
                    cast(void) compileFusedProgram(
                        "enum Loop(int n) = Loop!(n + 1);\n"
                            ~ "int main() { return Loop!0; }\n",
                        jit,
                        text("loop_", workerIndex, ".d"),
                    );
                catch (RefusedException exception)
                    sawRefused = exception.msg == text(
                        "loop_",
                        workerIndex,
                        ".d(1): template instance of `Loop` recursive "
                            ~ "expansion exceeded allowed nesting limit",
                    );
                if (!sawRefused)
                    errors[workerIndex] = "missing RefusedException";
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
