module snakebite.language.control.protection;


// Which cleanups of a function run when an exception passes. dmd decides this
// when it makes code: an exception, also an `Error`, passes some functions and
// some expressions with no cleanup. The functions take facts and no nodes, so
// each frontend can ask them.
private:


// The instructions from `first` to the one before `end`.
public struct CodeRange {
    public size_t first;
    public size_t end;

    public size_t length() const @safe @nogc nothrow pure {
        return end - first;
    }

    public bool isEmpty() const @safe @nogc nothrow pure {
        return first >= end;
    }
}


// Calls `visit` with each part of `code` that is in none of `holes`, which are
// in the order of their first instruction. A way out of a scope runs the
// cleanup of the scope itself, so its code is a hole in what the cleanup
// protects: an exception there does not run the cleanup again.
public void eachOutside(Holes, Visit)(
    in CodeRange code,
    Holes holes,
    scope Visit visit,
) {
    import std.algorithm.comparison: max;

    void visitPart(in CodeRange part) {
        if (!part.isEmpty)
            visit(part);
    }

    // Not `auto`, which is `const` here: each hole moves it.
    size_t first = code.first;
    foreach (hole; holes) {
        visitPart(CodeRange(first, hole.first));
        first = max(first, hole.end);
    }
    visitPart(CodeRange(first, code.end));
}


// The ways in which dmd says that control leaves a statement (`blockExit`).
public struct StatementExits {
    // To the statement after it.
    public bool falls;
    public bool breaks;
    public bool continues;
    public bool returns;
    // Out of the program, with an operation that always ends it, such as
    // `assert(0)`.
    public bool halts;
    public bool throws;
    // To a label or a case. It says nothing of where control goes then.
    public bool jumps;

    public void add(in StatementExits other) @safe @nogc nothrow pure {
        foreach (i, ref way; this.tupleof)
            way |= other.tupleof[i];
    }

    // Whether control only ends the program: no code after it counts.
    public bool areOnlyHalting() const @safe @nogc nothrow pure {
        enum onlyHalting = StatementExits(halts: true);

        return this == onlyHalting;
    }

    // These are the exits of the body of a `finally` that has the exits
    // `finally_` (`visitTryFinally` in `blockexit.d` of dmd).
    public void endIn(StatementExits finally_) @safe @nogc nothrow pure {
        if (areOnlyHalting)
            return;
        if (finally_.areOnlyHalting)
            this = StatementExits.init;
        falls = falls && finally_.falls;
        finally_.falls = false;
        add(finally_);
    }

    // These are the exits of the statements up to now. Another one, with the
    // exits `next`, comes after them.
    public void follow(in StatementExits next) @safe @nogc nothrow pure {
        if (!falls)
            return;
        falls = false;
        add(next);
    }
}


// The values that a full expression made and destroys, for an exception that
// ends it. The glue code of dmd writes a mark where each value is complete and
// one where its end is, and `genDwarfEh` in `dwarfeh.d` pairs the marks as
// brackets, not by their value. So after `n` complete values, an exception runs
// the ends of the `n` values that *started* first, the last one of them first.
// The two orders differ for a constructor: its value starts before those that
// its arguments make, and is complete after them. An exception in the arguments
// then destroys the value that still waits for its constructor, in place of a
// complete one.
//
// `completions` has the instruction where each value is complete, in the order
// in which the values started. The result, in the same array, has the
// instruction from which on an exception runs the end of each.
//
// A backend that finds the values at run time uses
// `snakebite.stack.temporaries.TemporaryStack.selectAtThrow`.
public void endedByThrow(size_t[] completions) @safe @nogc nothrow pure {
    import std.algorithm.sorting: sort;

    completions.sort;
}


// The facts about a function that decide if it has cleanups for an exception.
public struct FunctionFacts {
    // Of the body, without the end of the parameters.
    public StatementExits body_;
    // Whether it has a `catch`. A scope guard for a failure or a success has
    // one too, and so does the end of a variable that is the result.
    public bool hasCatch;
    // Whether the destructor of a parameter can throw.
    public bool canParameterEndThrow;
}


// Whether an exception runs a cleanup of the function. If not, dmd writes no
// unwind tables for the function (`hasNoEH` in `semantic3.d`), and an `Error`
// passes it: an `assert` that can be true does not count as a way to throw.
public bool runsCleanups(in FunctionFacts facts) @safe @nogc nothrow pure {
    return facts.body_.throws || facts.body_.halts || facts.hasCatch
        || facts.canParameterEndThrow;
}


// Whether an exception in the body of a function runs the destructor of a
// parameter. `before` is of the body with the ends of the parameters before
// that one. When control can only get to the end of it, dmd writes the
// destructor as a plain statement after it (`semantic3.d`).
public bool isParameterProtected(in StatementExits before)
    @safe @nogc nothrow pure
{
    enum onlyFalling = StatementExits(falls: true);

    return before != onlyFalling;
}


// What dmd knows of a `?:` when it decides if it keeps the condition.
public struct ConditionFacts {
    // Whether dmd replaces the condition with a constant.
    public bool isConstant;
    // Whether an arm, also one that the program never takes, makes a value that
    // the full expression destroys.
    public bool hasValueToEnd;
}


// Whether the condition of a `?:` goes into a variable, `__cond` (`hookDtors`
// in `expressionsem.d` of dmd). There is one for each evaluation of the `?:`,
// written before an arm starts. The end of a value that an arm made asks each
// such variable around the value, the outermost first, if the program took the
// arm. dmd does not fold a condition that it keeps, also when it knows the
// truth of it: the effects of `f() && false` stay.
public bool isConditionKept(in ConditionFacts facts) @safe @nogc nothrow pure {
    return facts.hasValueToEnd && !facts.isConstant;
}


// What the variable `__flag` says of a value that a full expression destroys.
// The glue code of dmd (`el_ctor_dtor` in `elem.d`) writes `waiting` before the
// code that makes the value and `ended` before the code that destroys it on the
// normal path. An exception runs the same code to destroy the value, and asks
// the variable after it: with `ended`, the exception goes on no further, and
// the program continues there as if nothing threw.
//
// The path through the other arm of a `?:` does not write the variable. An
// exception after that arm then finds what an earlier evaluation of the
// expression left in it, or memory that nothing wrote. This is a defect of dmd
// that a program can see, so the backends have it too. The variable is always
// `waiting` for a value that each path makes.
public enum EndFlag: ubyte {
    waiting,
    ended,
}


// Whether an exception goes on after the end of a value whose flag is `flag`.
// Memory that nothing wrote can have another value than those of `EndFlag`:
// dmd compares the byte with `ended`.
public bool goesOnAfterEnd(in ubyte flag) @safe @nogc nothrow pure {
    return flag != EndFlag.ended;
}
