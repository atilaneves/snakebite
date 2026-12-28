module snakebite.language.context.closure;


// The memory that has the variables of a function which other functions use
// after it returns: when a function needs it, and where each variable is in it.
// Nothing here depends on a frontend.
private:


// Whether the variables of a function that the functions in it use must be in a
// closure (`needsClosure` in `funcsem.d` of dmd). It is so when one of these
// functions can run after the outer one returns: a function of a struct or a
// class, one whose address the program takes, one in such a function, and one
// that such a function calls.
//
// `Facts` is about the outer function. Each of these functions is in it:
// `users` are the ones that use a variable of the outer one, `outwardFrom(f)`
// has `f` and the functions around it, the innermost first, `callersOf(f)` has
// the functions that call `f` and do not declare it, `isMember(f)` says whether
// `f` is one of a struct or a class, and `hasAddressTaken(f)` whether the
// program takes the address of `f`. `requireFrom(f)` learns that `f` and the
// functions around it need a closure too if they have such variables: a
// function that can run later gets to the outer one through them.
package(snakebite) bool needsClosure(Facts)(ref Facts facts) {
    import std.range: enumerate;

    bool isNeeded;
    foreach (user; facts.users)
        foreach (function_; facts.outwardFrom(user)) {
            const isMember = facts.isMember(function_);
            if (isMember || facts.hasAddressTaken(function_)) {
                // The user itself has no variable that matters here.
                foreach (i, around; facts.outwardFrom(function_).enumerate)
                    if (i != 0 || function_ != user) {
                        facts.requireFrom(around);
                        break;
                    }
                isNeeded = true;
            }
            if (hasLeavingCaller(facts, function_))
                isNeeded = true;
        }
    return isNeeded;
}


// Whether `callee` is called by a function that can run after the outer one
// returns, or by one that has such a caller (`checkEscapingSiblings` in
// `funcsem.d`). dmd does not ask whether a function around a caller is a member.
private bool hasLeavingCaller(Facts, Function)(
    ref Facts facts,
    Function callee,
) {
    import std.algorithm.searching: canFind;
    import std.range: empty;

    // Most functions have no such caller, and the search takes memory.
    if (facts.callersOf(callee).empty)
        return false;
    bool leaves;
    // Each function comes one time.
    Function[] found = [callee];
    for (size_t i; i < found.length; ++i)
        foreach (caller; facts.callersOf(found[i])) {
            if (found.canFind(caller))
                continue;
            found ~= caller;
            if (facts.isMember(caller)) {
                facts.requireFrom(caller);
                leaves = true;
            }
            foreach (function_; facts.outwardFrom(caller))
                if (facts.hasAddressTaken(function_)) {
                    facts.requireFrom(function_);
                    leaves = true;
                }
        }
    return leaves;
}


// The layout of a closure while variables are added to it: first the context of
// the function, then the variables in the order in which functions first use
// them (`setClosureVarOffset` in `toir.d` of dmd). A program can read this
// memory through the context of a delegate.
package(snakebite) struct ClosureFrame {
    import snakebite.native.value: TypeFacts;

    package(snakebite) size_t size = size_t.sizeof;
    package(snakebite) uint alignment = size_t.sizeof;

    // Adds a variable with `facts` and returns its offset.
    package(snakebite) size_t add(in TypeFacts facts)
        @safe @nogc nothrow pure
    {
        import snakebite.native.value: alignUp;
        import std.algorithm.comparison: max;

        const offset = alignUp(size, facts.alignment);
        size = offset + facts.size;
        alignment = max(alignment, facts.alignment);
        return offset;
    }
}
