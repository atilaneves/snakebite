module snakebite.frontends.stop;


private:


// A compile-time stop of the fused frontend: either a construct that it does
// not implement, or an error after which dmd does not go on.
public class FusedStopException: Exception {
    public this(
        string message,
        string file = __FILE__,
        size_t line = __LINE__,
    ) @safe @nogc nothrow pure scope {
        super(message, file, line);
    }
}


// Thrown when the fused frontend stops at a construct that it does not
// implement (ADR-0022).
public final class NotImplementedException: FusedStopException {
    public this(
        string message,
        string file = __FILE__,
        size_t line = __LINE__,
    ) @safe @nogc nothrow pure scope {
        super(message, file, line);
    }
}


// Thrown when the fused frontend stops at an error after which dmd does not
// go on.
public final class RefusedException: FusedStopException {
    public this(
        string message,
        string file = __FILE__,
        size_t line = __LINE__,
    ) @safe @nogc nothrow pure scope {
        super(message, file, line);
    }
}


// Stops the compile with the message that the fused frontend does not have
// `construct`. `place` is the file and line, file, or directory that has it,
// or null for an option of the command line.
package(snakebite) noreturn notImplemented(
    in char[] construct,
    in string place = null,
) @safe pure {
    import std.conv: text;

    const separator = place.length ? ": " : "";
    throw new NotImplementedException(text(
        place,
        separator,
        "fused frontend: not implemented: ",
        construct,
    ));
}


// Stops the compile with the error `message` at `place`. It is for an error
// after which dmd does not go on.
package(snakebite.frontends) noreturn refuse(
    in char[] message,
    in string place,
) @safe pure {
    import std.conv: text;

    throw new RefusedException(text(place, ": ", message));
}
