module snakebite.language.traversal.expressionend;


private:


public enum FullExpressionKind {
    effect,
    value,
}


// Where a full expression ends, and whether its result is read before or after
// the destructors of its temporaries. The functions take facts and no nodes, so
// each frontend can ask them.
public struct FullExpressionEnd {
    // The places where dmd's glue code (`toElemDtor`) ends a full
    // expression: the destructors of the temporaries made inside it run
    // there. A backend names the position, and `kindOf` and `endsWithin`
    // give the answer for all of them.
    public enum Position {
        expressionStatement,
        loopIncrement,
        switchError,
        returnOperand,
        throwOperand,
        withOperand,
        condition,
        switchOperand,
        logicalOperand,
        assertMessage,
    }

    public static FullExpressionKind kindOf(in Position position)
        @safe @nogc nothrow pure
    {
        final switch (position) with (Position) {
            case expressionStatement:
            case loopIncrement:
            case switchError:
            case withOperand:
                return FullExpressionKind.effect;
            case returnOperand:
            case throwOperand:
            case condition:
            case switchOperand:
            case logicalOperand:
            case assertMessage:
                return FullExpressionKind.value;
        }
    }

    // Whether the position ends a full expression that is part of a larger
    // one: the right operand of `&&` and `||`, the operand of a `throw`
    // expression and the message of an `assert`, as dmd's glue code does.
    // The temporaries of the enclosing expression stay alive, and the ones
    // made inside the operand die when the operand ends.
    public static bool endsWithin(in Position position)
        @safe @nogc nothrow pure
    {
        final switch (position) with (Position) {
            case throwOperand:
            case logicalOperand:
            case assertMessage:
                return true;
            case expressionStatement:
            case loopIncrement:
            case switchError:
            case withOperand:
            case returnOperand:
            case condition:
            case switchOperand:
                return false;
        }
    }

    // What dmd's glue code knows of an expression that is no `?:`.
    public struct Operand {
        // Whether it names storage: a variable, a field that is no bit field,
        // a dereference or an element.
        public bool isStorage;
        // Whether the address of the storage is the result of a call.
        public bool isOfCall;
        // With position independent code, a call gives the address of a
        // thread-local variable.
        public bool isThreadLocal;
    }

    // Whether dmd's glue code turns an expression into a memory reference
    // (`elemIsLvalue`).
    public static bool isLvalue(in Operand operand)
        @safe @nogc nothrow pure
    {
        return operand.isStorage && !operand.isOfCall
            && !operand.isThreadLocal;
    }

    // As above, for a `?:` whose arms have these answers.
    public static bool isLvalueOfArms(in bool first, in bool second)
        @safe @nogc nothrow pure
    {
        return first && second;
    }

    // What decides when the result of a full expression is read.
    public struct Result {
        // See `FullExpressionEnd.isLvalue`.
        public bool isLvalue;
        // Whether the expression made temporaries that it destroys.
        public bool hasDestructors;
    }

    // dmd's glue code (`appendDtors`) ends a full expression whose value
    // is wanted and whose result is an lvalue by taking its address,
    // running the destructors and then reading the result. A backend
    // resolves the address inside the full expression and reads the value
    // after it ends.
    //
    // dmd and ldc disagree for some of these, and this follows dmd, the
    // host compiler of `bin/ut`. With a destructor that zeroes `value`,
    // `return make(3).value` gives 0 with dmd and 3 with ldc, which reads
    // the value before the destructor. A `return` or an `if` condition
    // through a same-width cast, the message of an `assert`, a bit field
    // and a thread-local variable differ the same way. An `if` condition
    // that names a field, an element or a dereference, a `switch` operand
    // and a `throw` operand read after the destructors with both.
    public static bool readsResultAfter(in Position position, in Result result)
        @safe @nogc nothrow pure
    {
        return kindOf(position) == FullExpressionKind.value
            && result.isLvalue && result.hasDestructors;
    }
}
