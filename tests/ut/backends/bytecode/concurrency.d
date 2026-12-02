module ut.backends.bytecode.concurrency;


import ut;
import ut.backends: ownedBackend;
import snakebite.program: Program;
import snakebite.backends.bytecode: Bytecode;
import snakebite.frontend.compiler: parseSnippet;
import snakebite.frontend.dmd.functions: findFunction;
import std.conv: text;
import core.sync.semaphore: Semaphore;
import core.thread: Thread;
import core.time: seconds;
import snakebite.frontend.compiler: withCompilerLock;


// Regression test for issue #278. `Bytecode.call` used to compile a guest
// function - walking dmd's AST and calling dmd frontend semantic helpers -
// without holding the compiler lock the CTFE and interpreter backends
// already take for their own dmd-touching entry points (see
// `snakebite.frontend.compiler.withCompilerLock`). Two threads compiling
// different guest functions at once could then race on dmd's own
// process-global state and corrupt it for both - exactly what `bin/ut`'s
// parallel runner does, one guest function's first (cold) call per test
// thread. Before the fix, this test's rounds/thread count against the
// unlocked `Bytecode.call` reliably reproduced wrong results within the
// first round or two; against the locked version it passes every time.
//
// Every function's element type rotates through a handful of scalar
// widths and, every other round, a struct - each combination forces dmd to
// instantiate druntime's array-append template for that element type for
// the first time, the same construct
// `arrays.append.elementThroughIndexedSlice.Bytecode` (one of the tests
// seen failing under the parallel runner in issue #278) exercises. That
// first instantiation is a semantic operation, not a cache read, so
// `functionCount` concurrent first reaches of it is the race this guards
// against. Each round parses a freshly worded module (the element types
// rotate by round too) so `parseSnippet`'s source cache never turns a
// later round's compile into a cache hit that skips the race window.
//
// Every function returns a value unique to its index, so corruption is
// caught as a wrong answer even where it does not crash outright: one
// thread's compile reading back another's operand, type or AST node
// produces a value (or an unrelated compile failure) that belongs to no
// function here.
// Small enough for CI to afford (finding 12, issue #278 review): 8
// threads racing to compile 16 functions for the first time, across 6
// freshly worded rounds, still gives every thread a distinct pair of
// cold functions per round - the same race, at a size that used to
// cost 30 rounds * 32 threads before this test could run there at all.
private enum functionCount = 16;
private enum threadCount = 8;
private enum rounds = 6;
private static immutable elementTypes = [
    "ubyte", "short", "int", "long", "float", "double",
];

private string guestSource(in size_t round) {
    string source = text(
        "module ut.backends.bytecode.concurrency_guest", round, ";\n",
        "struct S", round, " { long value; }\n",
    );
    foreach (i; 0 .. functionCount) {
        const useStruct = i % (elementTypes.length + 1) == elementTypes.length;
        if (useStruct)
            source ~= text(
                "long f", i, "() { S", round, "[] a; ",
                "foreach (j; 0 .. 3) a ~= S", round, "(", i, " + j); ",
                "long sum = 0; foreach (v; a) sum += v.value; ",
                "return sum; }\n",
            );
        else
            source ~= text(
                "long f", i, "() { ",
                elementTypes[i % elementTypes.length], "[] a; ",
                "foreach (j; 0 .. 3) a ~= cast(",
                elementTypes[i % elementTypes.length], ") (", i, " + j); ",
                "long sum = 0; foreach (v; a) sum += cast(long) v; ",
                "return sum; }\n",
            );
    }
    return source;
}

// `sum(i + j)` for `j` in `[0, 3)`.
private long expectedResult(in size_t index) {
    return 3 * index + 0 + 1 + 2;
}

@("compileFunction.concurrentCompilesOfDifferentFunctionsAgree")
unittest {
    import core.atomic: atomicLoad, atomicOp, atomicStore;
    import core.thread: Thread;

    foreach (round; 0 .. rounds) {
        auto guestModule = parseSnippet(guestSource(round));
        auto program = Program([guestModule]);

        shared size_t ready = 0;
        shared bool go = false;
        Throwable[threadCount] failures;

        // Each call gives the delegate its own copy of the worker index.
        Thread threadFor(in size_t threadIndex) {
            return new Thread({
                atomicOp!"+="(ready, 1);
                while (!atomicLoad(go)) {}

                try {
                    auto backend = ownedBackend!Bytecode(program);
                    foreach (which; 0 .. 2) {
                        const index =
                            (threadIndex * 2 + which) % functionCount;
                        auto function_ =
                            findFunction(guestModule, text("f", index));
                        long result;
                        backend.call(function_, &result, []);

                        const expected = expectedResult(index);
                        if (result != expected)
                            throw new Exception(text(
                                "f", index, "() returned ", result,
                                ", expected ", expected,
                            ));
                    }
                } catch (Throwable throwable)
                    failures[threadIndex] = throwable;
            });
        }

        auto threads = new Thread[threadCount];
        foreach (t; 0 .. threadCount) {
            threads[t] = threadFor(t);
            threads[t].start;
        }

        while (atomicLoad(ready) < threadCount) {}
        atomicStore(go, true);

        foreach (t; 0 .. threadCount)
            threads[t].join;

        foreach (t; 0 .. threadCount)
            if (failures[t] !is null)
                throw new UnitTestException(
                    text(
                        "round ", round, ", thread ", t, ": ",
                        failures[t].msg,
                    ),
                    __FILE__, __LINE__,
                );
    }
}


// Regression test for `compileFunction`'s own redesign away from one
// `Mutex` shared by every compile on this backend (measured on master:
// 5,231 acquisitions, 15-28s wait, *and* 80-92s hold, in a parallel
// `bin/ut` run - every unrelated function this backend ever compiled, on
// every thread, serialized behind that one hold). The test above already
// covers dmd's own frontend races (issue #278) with a fresh `Bytecode`
// per thread; this one shares *one* `Bytecode` instance across every
// thread instead, so it is `_compiled`/`state.compiling`/`_hostLayouts`
// - this backend's own bookkeeping, not dmd's - that a race could
// corrupt. Every thread calls `sharedG0` first, a deliberate race over
// the very same function's first compile (`_compiled.insert`'s "two
// threads that build the same answer end up with the one answer"
// guarantee), then its own pair of otherwise-distinct functions
// (genuinely concurrent compiles of *different* functions on the same
// backend, the capability the redesign exists for), then a recursive
// function every thread also races into (recursion, via this thread's
// own `state.compiling`, has to keep working while unrelated compiles
// for other threads run at the same time on the same backend).
//
// This test cannot be made red against master: master's single global
// `_compileLock` is always correct, only serial, so no wrong answer or
// crash distinguishes the two - only wall time does, which a unittest
// cannot assert on without flakiness. It stays as a same-instance
// correctness regression test for the new design.
private enum sharedFunctionCount = 12;
private enum sharedThreadCount = 8;
private enum sharedRounds = 4;

private string sharedGuestSource(in size_t round) {
    string source = text(
        "module ut.backends.bytecode.concurrency_shared", round, ";\n",
        "struct U", round, " { long value; }\n",
    );
    foreach (i; 0 .. sharedFunctionCount)
        source ~= text(
            "long sharedG", i, "() { U", round, "[] a; ",
            "foreach (j; 0 .. 3) a ~= U", round, "(", i, " + j); ",
            "long sum = 0; foreach (v; a) sum += v.value; ",
            "return sum; }\n",
        );
    source ~= text(
        "long sharedCountDown", round, "(long n) { ",
        "return n <= 0 ? 0 : 1 + sharedCountDown", round, "(n - 1); }\n",
    );
    return source;
}

@("compileFunction.sharedInstanceConcurrentCompilesAgree")
unittest {
    import core.atomic: atomicLoad, atomicOp, atomicStore;
    import core.thread: Thread;

    foreach (round; 0 .. sharedRounds) {
        auto guestModule = parseSnippet(sharedGuestSource(round));
        auto program = Program([guestModule]);
        auto backend = ownedBackend!Bytecode(program);

        shared size_t ready = 0;
        shared bool go = false;
        Throwable[sharedThreadCount] failures;

        // Each call gives the delegate its own copy of the worker index.
        Thread threadFor(in size_t threadIndex) {
            return new Thread({
                atomicOp!"+="(ready, 1);
                while (!atomicLoad(go)) {}

                try {
                    auto zero = findFunction(guestModule, "sharedG0");
                    long zeroResult;
                    backend.call(zero, &zeroResult, []);
                    if (zeroResult != expectedResult(0))
                        throw new Exception(text(
                            "sharedG0() returned ", zeroResult,
                            ", expected ", expectedResult(0),
                        ));

                    foreach (which; 0 .. 2) {
                        const index = 1
                            + (threadIndex * 2 + which)
                                % (sharedFunctionCount - 1);
                        auto function_ = findFunction(
                            guestModule, text("sharedG", index));
                        long result;
                        backend.call(function_, &result, []);

                        const expected = expectedResult(index);
                        if (result != expected)
                            throw new Exception(text(
                                "sharedG", index, "() returned ", result,
                                ", expected ", expected,
                            ));
                    }

                    auto countDown = findFunction(
                        guestModule, text("sharedCountDown", round));
                    long depth = 50;
                    long countResult;
                    backend.call(
                        countDown, &countResult, [cast(void*) &depth]);
                    if (countResult != depth)
                        throw new Exception(text(
                            "sharedCountDown", round, "(", depth,
                            ") returned ", countResult,
                            ", expected ", depth,
                        ));
                } catch (Throwable throwable)
                    failures[threadIndex] = throwable;
            });
        }

        auto threads = new Thread[sharedThreadCount];
        foreach (t; 0 .. sharedThreadCount) {
            threads[t] = threadFor(t);
            threads[t].start;
        }

        while (atomicLoad(ready) < sharedThreadCount) {}
        atomicStore(go, true);

        foreach (t; 0 .. sharedThreadCount)
            threads[t].join;

        foreach (t; 0 .. sharedThreadCount)
            if (failures[t] !is null)
                throw new UnitTestException(
                    text(
                        "round ", round, ", thread ", t, ": ",
                        failures[t].msg,
                    ),
                    __FILE__, __LINE__,
                );
    }
}


// A new call site can target a body that another call already compiled.
// Executing that body must not wait for unrelated frontend work.
@("compileFunction.completedCalleeDoesNotWaitForUnrelatedSemantic")
unittest {
    auto guestModule = parseSnippet(q{
        int leaf() { return 42; }
        int caller(bool useLeaf) { return useLeaf ? leaf() : 0; }
    });
    auto program = Program([guestModule]);
    auto backend = ownedBackend!Bytecode(program);
    auto leaf = findFunction(guestModule, "leaf");
    auto caller = findFunction(guestModule, "caller");
    auto ready = new Semaphore;
    auto repeat = new Semaphore;
    auto finished = new Semaphore;
    Throwable failure;
    auto worker = new Thread({
        int result;
        bool useLeaf;
        try {
            backend.call(caller, &result, [cast(void*) &useLeaf]);
            result.should == 0;
            backend.call(leaf, &result, []);
            result.should == 42;
        } catch (Throwable error) {
            failure = error;
        }
        ready.notify;
        repeat.wait;
        scope(exit) finished.notify;
        try {
            useLeaf = true;
            backend.call(caller, &result, [cast(void*) &useLeaf]);
            result.should == 42;
        } catch (Throwable error) {
            failure = error;
        }
    });
    worker.start;
    ready.wait;
    bool completed;
    withCompilerLock({
        repeat.notify;
        completed = finished.wait(5.seconds);
    });
    worker.join;
    if (failure !is null)
        throw failure;
    completed.should == true;
}


// Several threads make the first call of one start handle, whose function is
// not compiled yet. Each must get the result of the function.
@("startHandle.firstCallFromSeveralThreadsAgrees")
unittest {
    import core.atomic: atomicLoad, atomicOp, atomicStore;
    import snakebite.start.data: FunctionHandle;

    enum threads = 8;
    foreach (round; 0 .. 6) {
        auto program = Program([parseSnippet(text(
            "int main() { int sum = 0; foreach (i; 0 .. 10) sum += i; ",
            "return sum + ",
            round,
            "; }",
        ))]);
        auto backend = ownedBackend!Bytecode(program);
        FunctionHandle handle = backend.startData.main.get.function_;

        shared size_t ready = 0;
        shared bool go = false;
        int[threads] results;
        Throwable[threads] failures;

        Thread worker(in size_t index) {
            return new Thread({
                atomicOp!"+="(ready, 1);
                while (!atomicLoad(go)) {}
                try
                    handle.call(&results[index], []);
                catch (Throwable error)
                    failures[index] = error;
            });
        }

        Thread[threads] workers;
        foreach (t; 0 .. threads) {
            workers[t] = worker(t);
            workers[t].start;
        }
        while (atomicLoad(ready) < threads) {}
        atomicStore(go, true);
        foreach (thread; workers)
            thread.join;

        foreach (t; 0 .. threads) {
            if (failures[t] !is null)
                throw failures[t];
            results[t].should == 45 + cast(int) round;
        }
    }
}
