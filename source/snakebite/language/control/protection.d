module snakebite.language.control.protection;


// Which cleanups of a function run when an exception passes. dmd decides this
// when it makes code: an exception, also an `Error`, passes some functions and
// some expressions with no cleanup. The functions take facts and no nodes, so
// each frontend can ask them.
private:


// The ways in which dmd says that control leaves a statement (`blockExit`),
// as far as they decide about cleanups.
public struct StatementExits {
    // To the statement after it.
    public bool falls;
    public bool throws;
    // With an operation that always ends the program, such as `assert(0)`.
    public bool halts;
    // To another place in the function, or out of it with a `return`.
    public bool jumps;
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


// Whether an exception in a full expression runs the destructors of the
// temporaries that it made before. `canThrow` says if dmd finds a call in the
// expression, or a destructor of a temporary, that can throw (`toElemDtor` in
// `e2ir.d`): a check of an index that fails does not count.
public bool areTemporariesProtected(in bool canThrow)
    @safe @nogc nothrow pure
{
    return canThrow;
}
