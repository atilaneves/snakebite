module ut.backends.concurrency;


import ut.backends;
import snakebite.program: Program;
import snakebite.backends.bytecode: Bytecode;
import snakebite.backends.interpreter: Interpreter;
import snakebite.frontend.compiler: parseSnippet;
import snakebite.frontend.dmd.functions: findFunction;
import std.conv: text;


// Regression test for a race between `snakebite.language.statics.typeinfo.
// RuntimeTypes.get`'s narrowed lock and `NativeData.classValue`'s full one,
// both of which can reach `RuntimeTypes.linkedClassInfo` ->
// `RuntimeTypes.linkedInfo` -> `dmd.mangle.mangleToBuffer` for the very
// same host-linked class declaration (`object.Exception`) at once.
//
// `linkedClassInfo` returns `null` (skipping `mangleToBuffer` outright) for
// a class that only the program defines (`Program.whereDefined`), so
// only a class the host itself links - `Exception`, here - ever reaches
// `mangleToBuffer`. `mangleToBuffer` walks dmd's own AST (a
// `ClassDeclaration`'s bases, identifiers, parent module) the same way any
// other frontend call does, so it is dmd-touching work like any other and
// needs the frontend lock - but neither `linkedInfo` nor its caller
// `classinfo.classRuntimeInfo` (then guarded only by `ClassRuntimeCache`'s
// own per-instance lock, deliberately not the frontend one - its own doc
// said `make` never itself needs the frontend lock, an assumption that
// held only while `linkedClassInfo` was unreachable without it) take it.
//
// `NativeData.classValue` still wraps its whole body, `linkedClassInfo`
// included, in the frontend lock - a compile-time class literal
// (`static immutable failure = new Exception(...)`) reaches
// `mangleToBuffer` safely. `RuntimeTypes.get` no longer does (this
// branch's own narrowing): a `catch (Exception e)` clause's runtime type
// check reaches the very same `mangleToBuffer(Exception's
// ClassDeclaration, ...)` with no lock at all. Two threads hitting these
// two paths for `Exception` at once - one holding the frontend lock via
// `classValue`, the other not, via `RuntimeTypes.get` - can both be
// inside `Mangler::visit` at once, corrupting dmd's own AST/backref state
// for each other (observed as `cd.parent.ident` reading a null `parent`
// in an unrelated thread's `Mangler`, and crashing the whole process).
//
// A fresh `Bytecode`/`Interpreter` instance per thread, like this file's
// sibling `bytecode`/`interpreter` `concurrency.d` tests, keeps every
// thread's own `RuntimeTypes`/`ClassRuntimeCache` a genuine miss for
// `Exception`: dmd resolves `object.Exception` itself once, process-wide,
// but each backend instance still walks `classRuntimeInfo` ->
// `linkedClassInfo` -> `mangleToBuffer` again the first time it, itself,
// needs `Exception`'s linked `TypeInfo_Class` - so this race is live on
// every round, not only the process's first one.
private enum functionCount = 16;
private enum threadCount = 8;
private enum rounds = 6;

// Keep both compile-time class literals and runtime construction. Runtime
// construction also selects a constructor through shared parent metadata
// while other threads can force frontend semantic work.
private enum guestSource = (){
    string source =
        "module ut.backends.concurrency_guest;\n";
    foreach (i; 0 .. functionCount)
        source ~= text(
            "long f", i, "() { ",
            i % 2 == 0 ? "static immutable failure" : "auto failure", i,
            " = new Exception(\"boom", i, "\"); ",
            "try { throw failure", i, "; } ",
            "catch (Exception e) { return e.msg.length + ", i, "; } }\n",
        );
    return source;
}();

// `"boom<i>".length + i`.
private long expectedResult(in size_t index) {
    return text("boom", index).length + index;
}

@("classInfo.concurrentExceptionTypeInfoBuildsAgree")
unittest {
    import core.atomic: atomicLoad, atomicOp, atomicStore;
    import core.thread: Thread;

    auto guestModule = parseSnippet(guestSource);
    auto program = Program([guestModule]);

    foreach (round; 0 .. rounds) {
        shared size_t ready = 0;
        shared bool go = false;
        Throwable[threadCount] failures;

        // One call for each thread: the delegate then has its own index.
        // A variable of a loop body is shared by every delegate that
        // the loop makes.
        Thread threadFor(in size_t threadIndex) {
            return new Thread({
                atomicOp!"+="(ready, 1);
                while (!atomicLoad(go)) {}

                try {
                    // Alternating backend types, each a fresh instance,
                    // maximise the chance that one thread's compile-time
                    // `classValue` path and another's runtime
                    // `RuntimeTypes.get` path reach `mangleToBuffer` for
                    // `Exception` at the same moment.
                    foreach (which; 0 .. 2) {
                        const index =
                            (threadIndex * 2 + which) % functionCount;
                        auto function_ =
                            findFunction(guestModule, text("f", index));
                        long result;

                        if (threadIndex % 2 == 0) {
                            auto backend = ownedBackend!Bytecode(program);
                            backend.call(function_, &result, []);
                        } else {
                            auto backend = Owned!Interpreter(program);
                            backend.call(function_, &result, []);
                        }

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


// Several threads of one backend that ask for the initializer image of the
// same new structs at once. The first thread to ask builds the
// `TypeInfo_Struct` of each struct under the frontend lock, and each other
// thread asks for the same one without the lock first: it must get the
// finished one, with the image in it, never one that is still being
// filled.
private enum sharedStructCount = 24;
private enum sharedStructThreads = 8;
private enum sharedStructRounds = 16;

private string sharedStructSource(in size_t round) {
    string source = text("module ut.backends.shared_struct_", round, ";\n");
    foreach (i; 0 .. sharedStructCount)
        source ~= text(
            "struct T", i, " { int a = 7; int[2] b = [", i, ", 5]; ",
            "long c = 11; }\n");
    foreach (t; 0 .. sharedStructThreads) {
        source ~= text("long f", t, "() { long sum = 0;\n");
        foreach (k; 0 .. sharedStructCount) {
            const i = (t * 3 + k) % sharedStructCount;
            source ~= text(
                "    { auto image = cast(const(ubyte)[]) ",
                "__traits(initSymbol, T", i, "); ",
                "sum += image.length + image[0] + image[4]; }\n");
        }
        source ~= "    return sum; }\n";
    }
    return source;
}

private long sharedStructExpected() {
    long sum = 0;
    foreach (i; 0 .. sharedStructCount)
        sum += 24 + 7 + i;
    return sum;
}

static foreach (backend; Matrix!(
    Omit!(Native, Because.inexpressible,
        "the race is between threads of one backend and the frontend"),
    Omit!(Ctfe, Because.inexpressible,
        "DMD CTFE has no `TypeInfo_Struct` of its own"),
)) {
    @("structInfoWhileOtherThreadsAsk." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        import core.atomic: atomicLoad, atomicOp, atomicStore;
        import core.thread: Thread;

        foreach (round; 0 .. sharedStructRounds) {
            auto guestModule = parseSnippet(sharedStructSource(round));
            auto program = Program([guestModule]);
            auto guest = ownedBackend!backend(program);

            shared size_t ready = 0;
            shared bool go = false;
            Throwable[sharedStructThreads] failures;

            // One call for each thread: the delegate then has its own
            // index. A variable of a loop body is shared by every
            // delegate that the loop makes.
            Thread threadFor(in size_t threadIndex) {
                return new Thread({
                    atomicOp!"+="(ready, 1);
                    while (!atomicLoad(go)) {}
                    try {
                        auto function_ = findFunction(
                            guestModule, text("f", threadIndex));
                        long result;
                        guest.call(function_, &result, []);
                        if (result != sharedStructExpected)
                            throw new Exception(text(
                                "f", threadIndex, "() returned ", result,
                                ", expected ", sharedStructExpected));
                    } catch (Throwable throwable)
                        failures[threadIndex] = throwable;
                });
            }

            auto threads = new Thread[sharedStructThreads];
            foreach (t; 0 .. sharedStructThreads) {
                threads[t] = threadFor(t);
                threads[t].start;
            }

            while (atomicLoad(ready) < sharedStructThreads) {}
            atomicStore(go, true);

            foreach (thread; threads)
                thread.join;

            foreach (t; 0 .. sharedStructThreads)
                if (failures[t] !is null)
                    throw new UnitTestException(
                        text("round ", round, ", thread ", t, ": ",
                            failures[t].msg),
                        __FILE__, __LINE__);
        }
    }
}
