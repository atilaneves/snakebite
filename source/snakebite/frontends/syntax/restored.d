module snakebite.frontends.syntax.restored;


private:


// A variable that has another value for as long as this lives, and then the
// one from before.
package(snakebite.frontends) struct Restored(T) {
    @disable this(this);
    // The result cannot go into a variable that lives longer.
    @disable void opAssign(Restored);

    private T* _variable;
    private T _before;

    package(snakebite.frontends) ~this() @safe @nogc nothrow pure {
        *_variable = _before;
    }
}


// Gives `variable` the value `value` until the result goes. `return` makes the
// compiler refuse a result that lives longer than the variable.
package(snakebite.frontends) Restored!T setUntilEnd(T)(
    return ref T variable,
    T value,
) @trusted @nogc nothrow pure {
    // `auto`: the result restores the original value and its mutability.
    auto before = variable;
    variable = value;
    return Restored!T(&variable, before);
}
