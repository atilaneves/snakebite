module snakebite.frontends.rules.nocode;


private:


import snakebite.backends.bytecode.vm: CallSite;
import snakebite.backends.bytecode.writer: CodeWriter;


// It has the functions of a `CodeWriter` that the rules call, and writes no
// code. D checks an expression that nothing runs, such as the operand of
// `typeof`, with the rules for one that runs, so the rules take the writer as
// a parameter.
package struct NoCode {
    @safe @nogc nothrow pure:

    private bool _isAbandoned;

    package void abandon() {
        _isAbandoned = true;
    }

    package bool isAbandoned() const {
        return _isAbandoned;
    }

    static foreach (name; [
        "beginFrame", "addDeclared", "loadConstant", "copyValue", "combine",
        "convert", "negate", "complement", "reduceToBool", "reduceToNot",
        "addPending", "resolve", "resolveHere", "compareBytes", "compareElements",
        "compareSlices", "copyElements", "fillElements",
        "returnValue", "returnVoid",
        "callInWindow", "placeResult", "dropResult", "loadAddress", "loadFixedAddress",
        "loadWord", "loadElementAddress", "checkAssertion",
        "callFileLineHook", "discardSince", "trapAtEnd",
    ])
        mixin("package void ", name, "(Arguments...)(",
            "scope auto ref Arguments) {}");

    // The place of storage, or of an instruction. Nothing reads it.
    static foreach (name; [
        "reserveVariable", "reserveTemporary", "numInstructions", "jump",
        "branch", "branchOnComparison",
    ])
        mixin("package size_t ", name, "(Arguments...)(",
            "scope auto ref Arguments) const { return 0; }");

    package CodeWriter.Mark mark() const {
        return CodeWriter.Mark.init;
    }

    package CallSite.Window windowOf(Arguments...)(
        scope auto ref Arguments,
    ) const {
        return CallSite.Window.init;
    }
}
