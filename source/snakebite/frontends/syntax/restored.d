module snakebite.frontends.syntax.restored;


private:


// A variable that has another value for as long as this lives, and then the
// one from before.
package(snakebite.frontends) struct Restored(T) {
    @disable this(this);

    private T* _variable;
    private T _before;

    package(snakebite.frontends) ~this() @safe @nogc nothrow pure {
        *_variable = _before;
    }
}


// Gives `variable` the value `value` until the result goes. The variable has to
// live for as long as the result.
package(snakebite.frontends) Restored!T setUntilEnd(T)(
    ref T variable,
    in T value,
) @trusted @nogc nothrow pure {
    const before = variable;
    variable = value;
    return Restored!T(&variable, before);
}
