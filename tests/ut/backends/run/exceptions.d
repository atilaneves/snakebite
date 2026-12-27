module ut.backends.run.exceptions;


// The expected exit status of each guest is what `dmd -run` gives it,
// so each test states what compiled D does. A backend joins a test's
// `Matrix` when it agrees.


import ut.backends;


static foreach (backend; Matrix!()) {
    @("conditionalScopeExitAtFunctionEnd." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            int make(ref int value, bool cleanup, bool fail) {
                scope(exit) {
                    if (cleanup) value += 1;
                }
                if (fail) throw new Exception("failure");
                return 42;
            }

            void main() {
                foreach (cleanup; [false, true]) {
                    int value;
                    assert(make(value, cleanup, false) == 42);
                    assert(value == (cleanup ? 1 : 0));

                    bool caught;
                    try {
                        make(value, cleanup, true);
                    } catch (Exception exception) {
                        caught = exception.msg == "failure";
                    }
                    assert(caught);
                    assert(value == (cleanup ? 2 : 0));
                }
            }
        });
    }
}


static foreach (backend; Matrix!()) {
    @("innerFinallyRunsBeforeOuterCatch." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            int run(ref int order) {
                try {
                    try {
                        throw new Exception("failure");
                    } finally {
                        order = order * 10 + 1;
                    }
                } catch (Exception) {
                    order = order * 10 + 2;
                    return order;
                }

                return 0;
            }

            void main() {
                int order;
                assert(run(order) == 12);
                assert(order == 12);
            }
        });
    }
}


static foreach (backend; Matrix!()) {
    @("nestedFinallyRunsForReturnAndBreak." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            int run(ref int order) {
                try {
                    try {
                        return 7;
                    } finally {
                        order = order * 10 + 1;
                    }
                } finally {
                    order = order * 10 + 2;
                }
            }

            void main() {
                int order;
                assert(run(order) == 7);
                assert(order == 12);

                order = 0;
                for (int i; i < 1; ++i) {
                    try {
                        try {
                            break;
                        } finally {
                            order = order * 10 + 1;
                        }
                    } finally {
                        order = order * 10 + 2;
                    }
                }

                assert(order == 12);
            }
        });
    }
}


// A closure keeps the caught exception alive past the handler, so the
// `catch` variable lives in the closure and not in the frame.
static foreach (backend; Matrix!()) {
    @("catchVariableCapturedByClosure." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            int run() {
                try {
                    throw new Exception("boom");
                } catch (Exception caught) {
                    auto length = () => caught.msg.length;
                    return cast(int) length();
                }
            }

            void main() {
                assert(run() == 4);
            }
        });
    }
}

static foreach (backend; Matrix!()) {
    @("catchMatchesGuestClassByBaseType." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            class Expected : Exception {
                this() {
                    super(null);
                }
            }

            class Other : Exception {
                this() {
                    super(null);
                }
            }

            void main() {
                int value = 1;

                try {
                    throw new Expected;
                } catch (Other) {
                    value = 100;
                } catch (Exception) {
                    value = 9;
                }

                assert(value == 9);
            }
        });
    }
}


// A guest class over a native class further from `Object` than
// `Throwable`, `Exception` or `Error` themselves (`RangeError`, a native
// class `core.exception` declares) must still carry that native
// grandparent's own identity in its ancestor chain, the same as one
// directly over `Exception` does: `catch` matches by walking a chain of
// real `TypeInfo_Class` objects, so collapsing the guest class's native
// base to a nearer well-known ancestor (`Error`) instead of the native
// class actually named would make a `catch` naming that native class
// silently stop matching.
static foreach (backend; Matrix!()) {
    @("catchMatchesNativeGrandparentClass." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            import core.exception: RangeError;

            class GuestRangeError : RangeError {
                this() {
                    super();
                }
            }

            void main() {
                int value = 1;

                try {
                    throw new GuestRangeError;
                } catch (RangeError) {
                    value = 9;
                }

                assert(value == 9);
            }
        });
    }
}


// A `catch` naming a guest class two levels up the hierarchy still matches:
// the middle guest class's own runtime type must appear in the thrown
// leaf's base chain, not be skipped in favour of jumping straight to the
// native `Exception` it eventually derives from.
static foreach (backend; Matrix!()) {
    @("catchMatchesGuestGrandchildClassByBaseType." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            class Root : Exception {
                this() {
                    super(null);
                }
            }

            class Leaf : Root {
                this() {
                    super();
                }
            }

            void main() {
                int value = 1;

                try {
                    throw new Leaf;
                } catch (Root) {
                    value = 9;
                } catch (Exception) {
                    value = 100;
                }

                assert(value == 9);
            }
        });
    }
}


// `catch` matches a thrown class against the declared type by walking the
// base-class chain, not by exact type, so a `catch` naming a base class
// catches a derived exception while a `catch` naming a sibling class does
// not.
static foreach (backend; Matrix!()) {
    @("catchMatchesThrownClassByBaseType." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            class Expected : Exception {
                this(string msg) {
                    super(msg);
                }
            }

            class Other : Exception {
                this(string msg) {
                    super(msg);
                }
            }

            void main() {
                int value = 1;

                try {
                    throw new Expected("expected");
                } catch (Other) {
                    value = 100;
                } catch (Exception caught) {
                    value += cast(int) caught.msg.length;
                }

                assert(value == 9);
            }
        });
    }
}

// `catch (Exception)` matches a thrown native `Exception` with no guest
// subclass in its chain at all.
static foreach (backend; Matrix!()) {
    @("catchMatchesBareNativeException." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            void main() {
                bool threw = false;

                try {
                    throw new Exception("boom");
                } catch (Exception e) {
                    threw = true;
                }

                assert(threw);
            }
        });
    }
}

// `throw` is an expression, so it can be a branch of a ternary whose other
// branch has a value.
static foreach (backend; Matrix!()) {
    @("throwAsExpressionInTernary." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            string makeMessage(int value) {
                return value == 7 ? "expected" : "other";
            }

            int choose(int value, bool shouldThrow) {
                return shouldThrow
                    ? throw new Exception(makeMessage(value))
                    : value + 1;
            }

            void main() {
                int seed;
                int normal = choose(seed + 7, seed != 0);

                assert(normal == 8);

                int length;

                try {
                    choose(normal - 1, normal == 8);
                } catch (Exception caught) {
                    length = cast(int) caught.msg.length;
                }

                assert(length == 8);
            }
        });
    }
}


// A `throw` expression has type `noreturn`, so as the right operand of `||`
// used as a statement it is the whole effect of the statement.
static foreach (backend; Matrix!()) {
    @("throwAsRightOperandOfOr." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            void pick(Throwable thrown, int a) {
                int unused = 1;
                a || throw thrown;
            }

            int main() {
                try pick(new Exception("x"), 0); catch (Exception e) return 0;
                return 1;
            }
        });
    }
}

// The type of `a || throw e` is `bool`: when the left operand decides, that
// is the value, and the `throw` never completes.
static foreach (backend; Matrix!()) {
    @("throwAsRightOperandOfOrValue." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            bool pick(Throwable thrown, int a) {
                return a || throw thrown;
            }

            int main() {
                if (!pick(new Exception("x"), 3))
                    return 2;
                try pick(new Exception("x"), 0); catch (Exception e) return 0;
                return 1;
            }
        });
    }
}

// The non-throwing arm can be first. The compiler must keep its return path
// while the other arm ends in a throw.
static foreach (backend; Matrix!()) {
    @("throwAsExpressionInTernaryFalseArm." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            int choose(bool shouldThrow) {
                return shouldThrow
                    ? 9
                    : throw new Exception("false");
            }

            void main() {
                assert(choose(true) == 9);

                bool caught;
                try {
                    choose(false);
                } catch (Exception exception) {
                    caught = exception.msg == "false";
                }
                assert(caught);
            }
        });
    }
}


// When both arms throw, no path falls through the expression's caller, and
// either thrown object must still reach the enclosing catch.
static foreach (backend; Matrix!()) {
    @("bothTernaryArmsThrow." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            int fail(bool left) {
                return left
                    ? throw new Exception("left")
                    : throw new Exception("right");
            }

            void main() {
                bool caughtLeft;
                try {
                    fail(true);
                } catch (Exception exception) {
                    caughtLeft = exception.msg == "left";
                }
                assert(caughtLeft);

                bool caughtRight;
                try {
                    fail(false);
                } catch (Exception exception) {
                    caughtRight = exception.msg == "right";
                }
                assert(caughtRight);
            }
        });
    }
}


// A native callee (phobos, called through FFI, no guest frame in between)
// throws a native `Exception`; the guest's `catch (Exception)` matches it.
static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "CTFE cannot call `getenv`"),
)) {
    @("catchMatchesExceptionThrownByNativeCallee." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            import std.process: environment;

            void main() {
                bool threw = false;
                try {
                    auto value = environment["snakebite_definitely_unset_xyz"];
                } catch (Exception e) {
                    threw = true;
                }
                assert(threw);
            }
        });
    }
}

// The same native-callee throw, caught as `Throwable`: the thrown value's
// own classinfo is the real linked `Exception` one.
static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "CTFE cannot call `getenv`"),
)) {
    @("nativeCalleeThrowCarriesLinkedClassInfo." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            import std.process: environment;

            void main() {
                bool threw = false;
                try {
                    auto value = environment["snakebite_definitely_unset_xyz"];
                } catch (Throwable t) {
                    threw = t.classinfo is Exception.classinfo;
                }
                assert(threw);
            }
        });
    }
}


// A type qualifier on a `catch` parameter does not change which exceptions
// the clause catches: the match is on the class.
static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "DMD CTFE does not catch with a qualified `catch` type"),
)) {
    @("catchClauseWithConstTypeCatches." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            int run() {
                try {
                    throw new Exception("boom");
                } catch (const Exception caught) {
                    return cast(int) caught.msg.length;
                }
            }

            void main() {
                assert(run() == 4);
            }
        });
    }
}


// A `immutable` qualifier on a `catch` parameter does not change which
// exceptions the clause catches: the match is on the class.
static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "DMD CTFE does not catch with a qualified `catch` type"),
)) {
    @("catchClauseWithImmutableTypeCatches." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            int run() {
                try {
                    throw new Exception("boom");
                } catch (immutable Exception caught) {
                    return cast(int) caught.msg.length;
                }
            }

            void main() {
                assert(run() == 4);
            }
        });
    }
}


// A `shared` qualifier on a `catch` parameter does not change which
// exceptions the clause catches: the match is on the class.
static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "DMD CTFE does not catch with a qualified `catch` type"),
)) {
    @("catchClauseWithSharedTypeCatches." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            int run() {
                try {
                    throw new Exception("boom");
                } catch (shared Exception caught) {
                    return cast(int) caught.msg.length;
                }
            }

            void main() {
                assert(run() == 4);
            }
        });
    }
}


// A `const shared` qualifier on a `catch` parameter does not change which
// exceptions the clause catches: the match is on the class.
static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "DMD CTFE does not catch with a qualified `catch` type"),
)) {
    @("catchClauseWithConstSharedTypeCatches." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            int run() {
                try {
                    throw new Exception("boom");
                } catch (const shared Exception caught) {
                    return cast(int) caught.msg.length;
                }
            }

            void main() {
                assert(run() == 4);
            }
        });
    }
}


// `inout` is only valid in an `inout` function; the clause still matches on
// the class alone.
static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "DMD CTFE does not catch with a qualified `catch` type"),
)) {
    @("catchClauseWithInoutTypeCatches." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            int run(inout(int)[] values) {
                try {
                    throw new Exception("boom");
                } catch (inout Exception caught) {
                    return cast(int) caught.msg.length;
                }
            }

            void main() {
                assert(run([1]) == 4);
            }
        });
    }
}


// The temporary of a `throw` operand is destroyed before the `catch` body runs.
static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "dmd's CTFE stops with: static variable `log` cannot be read at compile time"),
)) {
    @("throwOperandTemporaryDestructorRunsBeforeCatch." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            string log;
            struct T { int v; ~this() { log ~= "d"; } }
            T mk() { return T(1); }
            void f() { throw new Exception(mk().v ? "x" : "y"); }
            void main() {
                try
                    f;
                catch (Exception) {
                    log ~= "c";
                }
                assert(log == "dc");
            }
        });
    }
}


// dmd ends the full expression of a `throw` operand before the throw
// starts. A destructor of an operand temporary that throws then throws in
// its place: the object that the operand made is never thrown.
static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "dmd CTFE throws the object of the operand, not the one that the destructor of its temporary throws"),
)) {
    @("throwOperandTemporaryDestructorThrowReplacesObject." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            class First : Exception { this() { super("first"); } }
            class Second : Exception { this() { super("second"); } }
            struct T {
                int v;
                ~this() { if (v) throw new Second; }
            }
            T make() { return T(1); }
            void fail() { throw make().v ? new First : null; }
            void main() {
                try
                    fail();
                catch (Exception e) {
                    assert(cast(Second) e !is null);
                    assert(e.next is null);
                    return;
                }
                assert(0);
            }
        });
    }
}

// A `throw` operand that names a variable in memory, in a full expression
// with a temporary that has a destructor: dmd's glue code reads the
// variable after the destructor ran, so the throw sees what the destructor
// wrote.
static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "dmd's CTFE stops with: static variable `saved` cannot be read at compile time"),
)) {
    @("throwReadsOperandAfterTemporaryDestructor." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            __gshared Exception saved;
            __gshared Exception replacement;
            struct T {
                int v;
                ~this() { saved = replacement; }
            }
            void fail() { throw T(1).v ? saved : saved; }
            void main() {
                saved = new Exception("before");
                replacement = new Exception("after");
                try
                    fail();
                catch (Exception e) {
                    assert(e is replacement);
                    return;
                }
                assert(0);
            }
        });
    }
}


// --- exceptions that meet ----------------------------------------------------

// When an exception out of a cleanup goes on in place of another one, native
// code keeps the first one in the list of its thread. A later exception of the
// test runner on that thread must not meet it, so each program has its own
// thread.

// An `Error` out of a `finally` goes on in place of the first one, so the
// handler for its class runs.
static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "CTFE cannot read the static data of `Fiber` and `Thread`"),
)) {
    @("errorOfFinallyRunsHandlerOfItsClass." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            import core.exception: RangeError;
            import core.thread: Thread;

            void index(int[] values, size_t position) { values[position] = 1; }

            void run(ref string log) {
                try {
                    try
                        throw new Error("first");
                    finally
                        index([], 0);
                } catch (RangeError error)
                    log ~= "range";
            }

            void main() {
                string log;
                auto thread = new Thread({
                    try
                        run(log);
                    catch (Error)
                        log ~= "outside";
                });
                thread.start;
                thread.join;
                assert(log == "range");
            }
        });
    }
}


// The first exception is for `main` and the second one for `run`. Exceptions for
// two functions do not join.
static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "CTFE cannot read the static data of `Fiber` and `Thread`"),
)) {
    @("exceptionForAnotherFunctionDoesNotJoin." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            import core.thread: Thread;

            class First: Exception { this() { super("first"); } }
            class Second: Exception { this() { super("second"); } }

            void run(ref string log) {
                try {
                    try
                        throw new First;
                    finally
                        throw new Second;
                } catch (Second second)
                    log ~= second.next is null ? "alone" : "joined";
            }

            void main() {
                string log;
                auto thread = new Thread({
                    try
                        run(log);
                    catch (First)
                        log ~= "outside";
                });
                thread.start;
                thread.join;
                assert(log == "alone");
            }
        });
    }
}


// Druntime has one object for the errors of failed checks, and the failed
// `assert` writes its error over that of the failed index. The `catch` was for
// the index, so it does not take the exception, which stays in flight. The next
// exception that passes `run` joins it.
static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "CTFE cannot read the static data of `Fiber` and `Thread`"),
)) {
    @("exceptionThatNoHandlerTookJoinsTheNextOne." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            import core.exception: RangeError;
            import core.thread: Thread;

            int[2] values;

            void check(int x) { assert(x != 3, "check"); }

            void run(int x) {
                try {
                    try {
                        if (x == 4)
                            throw new Exception("later");
                        values[x] = 1;
                    } finally
                        check(x);
                } catch (RangeError)
                    assert(0);
            }

            void main() {
                string log;
                auto thread = new Thread({
                    foreach (x; [3, 4, 4])
                        try
                            run(x);
                        catch (Throwable thrown)
                            log ~= thrown.msg ~ " ";
                });
                thread.start;
                thread.join;
                assert(log == "check check later ");
            }
        });
    }
}


// The first call of `run` does not catch the `Failure`: the failed index in the
// call that it made changes the class that a handler has to match. The process
// ends only when such an exception leaves the function, and the `finally` runs
// before that. What it throws goes on.
static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "CTFE cannot read the static data of `Fiber` and `Thread`"),
)) {
    @("finallyRunsBeforeExceptionLeavesItsFunction." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            import core.thread: Thread;

            class First: Exception { this() { super("first"); } }
            class Failure: Error { this() { super("failure"); } }

            void fail(bool isError) {
                if (isError)
                    throw new Failure;
                throw new First;
            }

            void index(int[] values, size_t position) { values[position] = 1; }

            void guarded(bool isNested, ref string log) {
                scope(exit) log ~= "exit ";
                scope(exit) fail(true);
                if (isNested)
                    runNested(log);
            }

            void runNested(ref string log) {
                try
                    run(false, log);
                finally
                    index([], 0);
            }

            void run(bool isNested, ref string log) {
                try
                    guarded(isNested, log);
                catch (Failure failure) {
                    log ~= "caught ";
                    throw failure;
                } finally {
                    log ~= "finally ";
                    void replace() {
                        try {
                            scope(exit) if (isNested) runNested(log);
                            fail(false);
                        } catch (First first)
                            throw first;
                    }
                    replace;
                }
            }

            void main() {
                string log;
                auto thread = new Thread({
                    try
                        run(true, log);
                    catch (Error)
                        log ~= "error";
                });
                thread.start;
                thread.join;
                assert(log == "exit caught finally exit finally exit finally error");
            }
        });
    }
}


// Each Fiber has its own exceptions in flight: the one of the Fiber that waits
// does not meet the ones of the thread.
static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "CTFE cannot read the static data of `Fiber` and `Thread`"),
)) {
    @("fiberHasItsOwnExceptionsInFlight." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            import core.thread: Fiber, Thread;

            class First: Exception { this() { super("first"); } }
            class Second: Exception { this() { super("second"); } }

            void fail(bool isSecond) {
                if (isSecond)
                    throw new Second;
                throw new First;
            }

            void run(scope void delegate() pause, ref string log) {
                try {
                    try
                        fail(false);
                    finally {
                        pause();
                        fail(true);
                    }
                } catch (Second second)
                    log ~= second.next is null ? "alone" : "joined";
            }

            void main() {
                string own, other;
                auto fiber = new Fiber({
                    try
                        run({ Fiber.yield; }, other);
                    catch (First)
                        other ~= "outside";
                });
                auto thread = new Thread({
                    fiber.call;
                    try
                        run({ fiber.call; }, own);
                    catch (First)
                        own ~= "outside";
                });
                thread.start;
                thread.join;
                assert(fiber.state == Fiber.State.TERM);
                assert(own == "alone");
                assert(other == "alone");
            }
        });
    }
}


// Each thread has its own exceptions in flight. Both threads have one in flight
// at the same time.
static foreach (backend; Matrix!(
    Omit!(Ctfe, Because.inexpressible,
        "CTFE cannot read the static data of `Fiber` and `Thread`"),
)) {
    @("threadHasItsOwnExceptionsInFlight." ~ backend.stringof)
    @Tags(backend.stringof)
    unittest {
        0.shouldBeStatusOf!(backend, q{
            import core.sync.semaphore: Semaphore;
            import core.thread: Thread;

            class First: Exception { this() { super("first"); } }
            class Second: Exception { this() { super("second"); } }

            void fail(bool isSecond) {
                if (isSecond)
                    throw new Second;
                throw new First;
            }

            void run(scope void delegate() pause, ref string log) {
                try {
                    try
                        fail(false);
                    finally {
                        pause();
                        fail(true);
                    }
                } catch (Second second)
                    log ~= second.next is null ? "alone" : "joined";
            }

            void main() {
                string own, other;
                auto started = new Semaphore;
                auto resumed = new Semaphore;
                auto thread = new Thread({
                    try
                        run({ started.notify; resumed.wait; }, other);
                    catch (First)
                        other ~= "outside";
                });
                auto second = new Thread({
                    thread.start;
                    started.wait;
                    try
                        run({ resumed.notify; thread.join; }, own);
                    catch (First)
                        own ~= "outside";
                });
                second.start;
                second.join;
                assert(own == "alone");
                assert(other == "alone");
            }
        });
    }
}
