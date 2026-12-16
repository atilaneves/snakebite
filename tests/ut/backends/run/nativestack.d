module ut.backends.run.nativestack;


import ut.backends;
import ut.threadsync: beginExplicitCollect, endExplicitCollect;
import core.memory: GC;
import core.thread: Fiber, Thread;
import snakebite.program: Program;
import snakebite.frontend.compiler: parseSnippet;
import snakebite.frontend.dmd.functions: findFunction;


// A guest `Fiber` of the default size (16 KiB) runs the guest code: a
// collection at the bottom of a deep recursion, while the Fiber is
// suspended, and right after it resumes must keep the objects that the
// recursion holds. Native code is not here: it runs no code of this
// project. CTFE cannot call `Fiber`'s constructor, `call` or `yield`. A
// loaded bytecode program runs on the same virtual machine as `Bytecode`.
static foreach (backend; AliasSeq!(Interpreter, Bytecode)) {
    @("nativeStack.deepFiberRecursionSurvivesGcAndYield." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        beginExplicitCollect;
        scope(exit) endExplicitCollect;

        0.shouldBeStatusOf!(backend, q{
            import core.memory: GC;
            import core.thread.fiber: Fiber;

            enum depth = 40;
            int deepest;

            void walk(int level) {
                if (level > deepest)
                    deepest = level;
                if (level >= depth) {
                    GC.collect();
                    Fiber.yield();
                    // Right after resume, before any unwinding starts.
                    GC.collect();
                    return;
                }
                walk(level + 1);
            }

            void entry() {
                walk(0);
            }

            void main() {
                auto fiber = new Fiber(&entry);
                fiber.call();
                assert(fiber.state != Fiber.State.TERM);
                // The fiber is suspended mid-recursion, `depth` frames
                // deep, while this collection runs from the main
                // context.
                GC.collect();
                while (fiber.state != Fiber.State.TERM)
                    fiber.call();
                assert(deepest == depth);
            }
        });
    }
}


// This depth is several times what the walker holds in the 8 MiB stack of a
// default Linux thread (about 3,000 guest calls): the walker needs more stack
// than the thread gives it. A guest that recurses this deep is a valid
// program, and compiled D does it.
static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "dmd's CTFE stops at a fixed recursion limit far below this depth"),
)) {
    @("nativeStack.recursionDeeperThanTheThreadStackRuns." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        size_t(10_000).shouldBeRetOf!(backend, q{
            size_t salt = 1;

            size_t walk(size_t n) {
                import core.volatile: volatileLoad;

                if (n == 0)
                    return 0;
                return walk(n - 1) + volatileLoad(&salt);
            }

            size_t answer() {
                return walk(10_000);
            }
        }, "answer");
    }
}


// Finite recursion must not stop at a fixed walker stack bound. Compiled D
// completes this depth on a default thread stack.
static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "dmd's CTFE stops at a fixed recursion limit far below this depth"),
)) {
    @("nativeStack.finiteRecursionHasNoWalkerStackBound." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            int depth(int n) {
                return n == 0 ? 0 : 1 + depth(n - 1);
            }

            void main() {
                assert(depth(100_000) == 100_000);
            }
        });
    }
}


// A `Throwable` that a host function throws at depth reaches a guest
// `catch` far above it, and the guest `finally` in between runs.
static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "dmd's CTFE stops at a fixed recursion limit far below this depth"),
)) {
    @("nativeStack.hostThrowableAtDepthReachesGuestCatch." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            import core.exception: UnicodeException, onUnicodeError;

            int finallyRuns;
            int catches;

            int guarded(int level) {
                try
                    return descend(level + 1) + 1;
                catch (UnicodeException) {
                    ++catches;
                    return -1;
                }
            }

            int cleaned(int level) {
                scope(exit) ++finallyRuns;
                return descend(level + 1) + 1;
            }

            int descend(int level) {
                if (level == 10_000) {
                    onUnicodeError("thrown by the host", 0);
                    return 0;
                }
                if (level == 6_000)
                    return cleaned(level);
                if (level == 2_000)
                    return guarded(level);
                return descend(level + 1) + 1;
            }

            void main() {
                assert(descend(0) == 1_999);
                assert(finallyRuns == 1);
                assert(catches == 1);
            }
        });
    }
}


// A host function that a guest function calls at depth can call back into
// guest code, which recurses deeply again.
static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "CTFE cannot pass a function to a native function such as `qsort`"),
)) {
    @("nativeStack.guestCallbackUnderHostCallAtDepth." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            import core.stdc.stdlib: qsort;

            enum depth = 10_000;
            size_t walked;

            size_t walk(size_t n) {
                return n == 0 ? 0 : 1 + walk(n - 1);
            }

            extern(C) int compare(scope const void* a, scope const void* b) {
                walked += walk(depth);
                return *cast(const(int)*) a - *cast(const(int)*) b;
            }

            size_t descend(size_t n) {
                if (n == 0) {
                    int[2] values = [2, 1];
                    qsort(values.ptr, values.length, int.sizeof, &compare);
                    assert(values[0] == 1);
                    return 0;
                }
                return 1 + descend(n - 1);
            }

            void main() {
                assert(descend(depth) == depth);
                assert(walked == depth);
            }
        });
    }
}


// Execution that a guest runs on a `Fiber` after a deep recursion that
// made callbacks is not confused with the recursion that came before.
static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "CTFE cannot pass a function to a native function such as `qsort`"),
)) {
    @("nativeStack.callbackInAFiberAfterDeepRecursion." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            import core.stdc.stdlib: qsort;
            import core.thread.fiber: Fiber;

            enum depth = 10_000;
            size_t walked;

            size_t walk(size_t n) {
                return n == 0 ? 0 : 1 + walk(n - 1);
            }

            extern(C) int deepCompare(scope const void* a, scope const void* b) {
                walked += walk(depth);
                return *cast(const(int)*) a - *cast(const(int)*) b;
            }

            extern(C) int compare(scope const void* a, scope const void* b) {
                double first = *cast(const(int)*) a;
                const double second = *cast(const(int)*) b;
                first = first + second;
                first = first * 2;
                first = first - second;
                first = first - second;
                return cast(int) (first - second * 2);
            }

            size_t descend(size_t n) {
                if (n == 0) {
                    int[2] values = [2, 1];
                    qsort(values.ptr, values.length, int.sizeof, &deepCompare);
                    return 0;
                }
                return 1 + descend(n - 1);
            }

            void main() {
                assert(descend(depth) == depth);
                int[2] values = [2, 1];
                auto fiber = new Fiber({
                    qsort(values.ptr, values.length, int.sizeof, &compare);
                });
                fiber.call;
                assert(values[0] == 1);
                assert(walked == depth);
            }
        });
    }
}


// A guest destructor that the collector runs has stack to run on, when the
// collection starts at a depth that made the thread use its pieces.
static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "CTFE cannot call `GC.collect`"),
)) {
    @("nativeStack.destructorRunByCollectionAtDepth."
        ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        beginExplicitCollect;
        scope(exit) endExplicitCollect;

        0.shouldBeStatusOf!(backend, q{
            import core.memory: GC;
            import core.atomic: atomicLoad, atomicOp;

            class Dying {
                ~this() {
                    atomicOp!"+="(destroyed, 1);
                }
            }

            // A concurrent collection can run these finalizers on another thread.
            shared int destroyed;

            void garbage() {
                foreach (_; 0 .. 1_000)
                    new Dying;
            }

            size_t walk(size_t n) {
                if (n == 0) {
                    garbage;
                    GC.collect;
                    return 0;
                }
                return 1 + walk(n - 1);
            }

            void main() {
                assert(walk(10_000) == 10_000);
                assert(atomicLoad(destroyed) > 0);
            }
        });
    }
}


// The same in a `Fiber` of the default size, which has no room for the
// walker and thus always runs on a piece.
static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "CTFE cannot call native functions such as "
        ~ "`core.thread.fiber.Fiber`'s constructor or `GC.collect`"),
)) {
    @("nativeStack.destructorRunByCollectionInAFiber." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        beginExplicitCollect;
        scope(exit) endExplicitCollect;

        0.shouldBeStatusOf!(backend, q{
            import core.memory: GC;
            import core.atomic: atomicLoad, atomicOp;
            import core.thread.fiber: Fiber;

            class Dying {
                ~this() {
                    atomicOp!"+="(destroyed, 1);
                }
            }

            // A concurrent collection can run these finalizers on another thread.
            shared int destroyed;

            void garbage() {
                foreach (_; 0 .. 1_000)
                    new Dying;
            }

            void main() {
                auto fiber = new Fiber({
                    garbage;
                    GC.collect;
                });
                fiber.call;
                assert(atomicLoad(destroyed) > 0);
            }
        });
    }
}


// A value that a host `Fiber` keeps only in its own frame survives a
// collection that a guest call starts.
static foreach (backend; Matrix!(
    Omit!(Native, Because.inexpressible,
        "the test calls one parsed guest function through `call`"),
    Omit!(Ctfe, Because.inexpressible,
        "the test calls one parsed guest function through `call`"),
)) {
    @("nativeStack.hostFiberOwnStackSurvivesCollectionDuringGuestCall."
        ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        beginExplicitCollect;
        scope(exit) endExplicitCollect;

        auto guestModule = parseSnippet(q{
            void forceCollection() {
                import core.memory: GC;

                GC.collect;
            }
        });
        auto function_ = findFunction(guestModule, "forceCollection");
        auto evaluator = ownedBackend!backend(Program([guestModule]));

        static class Box {
            int value;
        }

        int survivorValue = -1;
        auto fiber = new Fiber({
            auto box = new Box;
            box.value = 42;

            evaluator.call(function_, null, []);

            // A block that the collection freed is the first one that a
            // same-size allocation gets back.
            foreach (_; 0 .. 64)
                cast(void) new Box;

            survivorValue = box.value;
        });
        fiber.call;

        survivorValue.should == 42;
    }
}


// A host thread can collect guest objects before it first calls guest code.
static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "CTFE cannot read the static counter changed by native finalizers"),
)) {
    @("nativeStack.firstGuestDestructorOnHostFiber." ~ backend.stringof)
    @Tags(backend.stringof, "forced-finalizers")
    unittest {
        beginExplicitCollect;
        scope(exit) endExplicitCollect;

        enum code = q{
            static shared int destroyed;

            class Dying {
                ~this() {
                    import core.atomic: atomicOp;

                    atomicOp!"+="(destroyed, 1);
                }
            }

            void garbage() {
                foreach (_; 0 .. 1_000)
                    new Dying;
            }

            int count() {
                return destroyed;
            }
        };
        static if (is(backend == Native)) {
            mixin(code);
            garbage;
        } else {
            auto guestModule = parseSnippet(code);
            auto evaluator = ownedBackend!backend(Program([guestModule]));
            evaluator.call(findFunction(guestModule, "garbage"), null, []);
        }
        int before;
        static if (is(backend == Native))
            before = count;
        else
            evaluator.call(findFunction(guestModule, "count"), &before, []);
        auto thread = new Thread({
            auto fiber = new Fiber({ GC.collect; });
            fiber.call;
        });
        thread.start.join;
        int result;
        static if (is(backend == Native))
            result = count;
        else
            evaluator.call(findFunction(guestModule, "count"), &result, []);
        (result > before).should == true;
    }
}

static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "CTFE cannot pass a function to a native function such as qsort"),
)) {
    @("nativeStack.integerFieldRegionInsideFiberCallback." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOfWithJitCode!(backend, q{
            import core.stdc.stdlib: qsort;
            import core.thread.fiber: Fiber;

            struct Record {
                int marker;
                int net;
                int code;
                int distance;
                int adjustment;
                int mask;
            }

            Record* current;

            extern(C) int compare(scope const void* a, scope const void* b) {
                auto record = current;
                assert(record.marker == 23);
                record.net = record.net - record.adjustment;
                record.code = record.code ^ record.mask;
                record.distance = record.distance + record.adjustment;
                if (record.code != 7)
                    record.marker = -3;
                else if (record.distance > 11)
                    record.marker = 19;
                else if (record.code == record.distance)
                    record.marker = 31;
                return *cast(const(int)*) a - *cast(const(int)*) b;
            }

            int main() {
                Record record;
                current = &record;
                auto fiber = new Fiber({
                    foreach (round; 0 .. 300) {
                        record = Record(23, 16, 5, 3, 4, 2);
                        int[2] values = [2, 1];
                        qsort(values.ptr, values.length, int.sizeof, &compare);
                        assert(values == [1, 2]);
                        assert(record == Record(31, 12, 7, 7, 4, 2));
                    }
                }, 16 * 1024);
                fiber.call;
                return 0;
            }
        }, ["compare"]);
    }
}


// A host `Fiber` runs a guest delegate that captures a local of its caller.
static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "CTFE cannot call native functions such as the constructors of "
        ~ "`core.thread.Fiber` and `core.thread.Thread`"),
)) {
    @("nativeStack.fiberRunsCapturingDelegate." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            import core.thread: Fiber;

            void main() {
                enum stackSize = 64 * 1024;
                enum guardPageSize = 0;
                int value;
                auto fiber = new Fiber({
                    value = 17;
                    value += 25;
                }, stackSize, guardPageSize);
                fiber.call();
                assert(value == 42);
                assert(fiber.state == Fiber.State.TERM);
            }
        });
    }

    // Each `Fiber` keeps its own guest execution state across a yield.
    @("nativeStack.fibersYieldWithOwnState." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            import core.thread: Fiber;

            int fiberStarts;

            int useStack(int value) {
                int[128] values;
                values[127] = value;
                return values[127];
            }

            void main() {
                int first, second;
                auto firstFiber = new Fiber({
                    int local = 17;
                    ++fiberStarts;
                    first = local;
                    Fiber.yield();
                    first = local + 25;
                });
                auto secondFiber = new Fiber({
                    int local = 31;
                    ++fiberStarts;
                    second = local;
                    Fiber.yield();
                    second = local + 26;
                });
                firstFiber.call();
                secondFiber.call();
                assert(first == 17 && second == 31);
                assert(fiberStarts == 2);
                firstFiber.call();
                assert(first == 42);
                assert(useStack(73) == 73);
                secondFiber.call();
                assert(second == 57);
                assert(firstFiber.state == Fiber.State.TERM);
                assert(secondFiber.state == Fiber.State.TERM);
            }
        });
    }

    // A `Fiber` yields from the deepest of several guest interface calls.
    @("nativeStack.fiberYieldsUnderInterfaceRecursion." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            import core.thread: Fiber;

            interface Walker { void walk(uint depth); }

            class RecursiveWalker: Walker {
                int count;
                override void walk(uint depth) {
                    ++count;
                    if (depth) {
                        Walker next = this;
                        next.walk(depth - 1);
                    } else {
                        Fiber.yield();
                    }
                }
            }

            void main() {
                auto walker = new RecursiveWalker;
                auto fiber = new Fiber({ walker.walk(6); });
                fiber.call();
                assert(walker.count == 7);
                assert(fiber.state == Fiber.State.HOLD);
                fiber.call();
                assert(fiber.state == Fiber.State.TERM);
            }
        });
    }

    // A `Fiber` yields from the deepest of many guest calls, and the
    // `scope(exit)` of each call runs only after the resume.
    @("nativeStack.fiberYieldsUnderDeepRecursion." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            import core.thread: Fiber;

            int finished;

            int descend(int depth) {
                scope(exit) ++finished;
                if (depth == 0) {
                    Fiber.yield();
                    return 3;
                }
                return descend(depth - 1) + depth;
            }

            void main() {
                int result;
                auto fiber = new Fiber({ result = descend(64); });
                fiber.call();
                assert(finished == 0);
                assert(fiber.state == Fiber.State.HOLD);
                fiber.call();
                assert(result == 2083);
                assert(finished == 65);
                assert(fiber.state == Fiber.State.TERM);
            }
        });
    }

    // As `nativeStack.finiteRecursionHasNoWalkerStackBound`, in a guest
    // thread.
    @("nativeStack.deepRecursionInAGuestThread." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            import core.thread: Thread;

            int depth(int n) {
                return n == 0 ? 0 : 1 + depth(n - 1);
            }

            void main() {
                int result;
                auto thread = new Thread({ result = depth(100_000); });
                thread.start();
                thread.join();
                assert(result == 100_000);
            }
        });
    }

    // A thread that `std.concurrency` started receives a message that one
    // of several handlers takes.
    @("nativeStack.threadReceivesAMessageWithSeveralHandlers."
        ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            import core.time: seconds;
            import std.concurrency;

            struct Flush {}

            void writer(Tid parent) {
                const received = receiveTimeout(30.seconds,
                    (string message, Tid origin) {
                        assert(origin == parent);
                        parent.send(message);
                    },
                    (Flush message, Tid origin) { assert(false); },
                );
                assert(received);
            }

            void main() {
                auto thread = spawn(&writer, thisTid);
                thread.send("worker output", thisTid);
                string echoed;
                assert(receiveTimeout(40.seconds,
                    (string message) { echoed = message; },
                ));
                assert(echoed == "worker output");
            }
        });
    }
}
