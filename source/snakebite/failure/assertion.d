module snakebite.failure.assertion;


private:


// Druntime reports a failed assertion, as it does for compiled D: it calls the
// assert handler of the program, or throws an `AssertError` that is one object
// for each thread. With no `message` the handler gets null, and the error has
// druntime's own text. An empty message is a message, so null does not say
// "none" here.
public void failAssertion(
    in imported!"std.typecons".Nullable!string message,
    in string file,
    in size_t line,
) {
    import core.exception: onAssertError, onAssertErrorMsg;

    if (message.isNull)
        onAssertError(file, line);
    else
        onAssertErrorMsg(file, line, message.get);
}
