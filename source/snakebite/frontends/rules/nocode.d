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

    mixin WithNoCode;

    package CodeWriter.Mark mark() const {
        return CodeWriter.Mark.init;
    }

    package CallSite.Window windowOf(Arguments...)(
        scope auto ref Arguments,
    ) const {
        return CallSite.Window.init;
    }
}


// Each function of a `CodeWriter` that gives nothing, a truth, a place in the
// code, or a number, which is a place of storage or of an instruction. It does
// nothing here, and nothing reads what it gives.
private mixin template WithNoCode() {
    static foreach (name; __traits(allMembers, CodeWriter)) {
        static if (givesNothing!name)
            mixin("package void ", name, "(Arguments...)(",
                "scope auto ref Arguments) {}");
        else static if (givesValue!name)
            mixin("package ResultOf!name ", name, "(Arguments...)(",
                "scope auto ref Arguments) const ",
                "{ return ResultOf!name.init; }");
    }
}


private enum bool givesNothing(string name) =
    isRule!name && is(ResultOf!name == void);


private enum bool givesValue(string name) = isRule!name
    && (is(ResultOf!name == size_t) || is(ResultOf!name == bool)
        || is(ResultOf!name == CodeWriter.Position));


// Whether the rules can call the function `name` of a `CodeWriter`.
private template isRule(string name) {
    static if (__traits(getOverloads, CodeWriter, name).length != 0)
        enum isRule = __traits(getVisibility, OverloadOf!name) == "package";
    else
        enum isRule = false;
}


private alias OverloadOf(string name) =
    __traits(getOverloads, CodeWriter, name)[0];


private template ResultOf(string name) {
    import std.traits: ReturnType;

    alias ResultOf = ReturnType!(OverloadOf!name);
}
