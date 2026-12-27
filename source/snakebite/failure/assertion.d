module snakebite.failure.assertion;


private:


// Druntime reports a failed assertion, as it does for compiled D: it calls the
// assert handler of the program, or throws an `AssertError` that is one object
// for each thread. With no message, which is null, the handler gets null, and
// the error has druntime's own text. An empty message (`messageOf`) is one.
public void failAssertion(
    in string message,
    in string file,
    in size_t line,
) {
    import core.exception: onAssertError, onAssertErrorMsg;

    if (message is null)
        onAssertError(file, line);
    else
        onAssertErrorMsg(file, line, message);
}


// `text` as the message of an assertion, which is not null: an empty array that
// D copies is null.
public string messageOf(in const(char)[] text) @safe nothrow pure {
    return text.length == 0 ? "" : text.idup;
}
