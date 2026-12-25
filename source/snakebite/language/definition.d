module snakebite.language.definition;


private:


// Where a declaration is defined, as the linker of a native build sees it
// (ADR-0009). The compile of the root modules is the one that defines what is
// "defined here".
public enum Definition {
    // Only the root modules define it, and a backend executes it: a
    // **root-owned** declaration with a body and no `extern` storage.
    rootOwned,
    // The root modules define it, and another object can define it too: what
    // a template instance holds, because a native build emits an instance
    // into each object that uses it. One copy is kept. A function literal,
    // and what is nested in a root function but declared by a dependency,
    // are the same.
    rootOrElsewhere,
    // Another object defines it, as the glossary says: a declaration with
    // no body or an `extern` one, and each declaration of a dependency
    // module that its archive defines. A missing symbol for it is a link
    // error, never a reason to use the body.
    definedElsewhere,
}


// The one decision of where a declaration is defined. A function literal and
// what a template instance holds are defined by the root modules and possibly
// elsewhere. The exception is an instance whose body no backend executes: the
// dependency image holds it (ADR-0009, decision 1). What is nested in a
// function (its static locals and nested functions) is defined where that
// function is: in the archive for a function of a dependency that is not in a
// template instance. A declaration that a dependency module declares is never
// `rootOwned`, even when it is nested in a root function (a dependency
// template instance with a lambda that captures a local): another object can
// define it too. The answer comes from the declaration alone, never from a
// loaded image, so a compile with no image gives the same answer.
//
// Each frontend has declarations of its own. `declaration` answers these
// questions, and this asks only those that it needs:
// - `isWithoutBody`: whether it is a function that has no body;
// - `isExtern`: whether its storage is `extern`;
// - `isInRootModule`: whether a root module declares it;
// - `definitionOfOuter`: where the function around it is defined, or null when
//   it is in none;
// - `isLiteral`: whether it is a function literal;
// - `isInstantiated`: whether it is in a template instance;
// - `isExecuted`: whether a backend can execute it.
public Definition definitionOf(Declaration)(Declaration declaration) {
    if (declaration.isWithoutBody || declaration.isExtern)
        return Definition.definedElsewhere;
    if (declaration.isInRootModule)
        return Definition.rootOwned;
    const outer = declaration.definitionOfOuter;
    if (!outer.isNull)
        return outer.get == Definition.rootOwned
            ? Definition.rootOrElsewhere
            : outer.get;
    if (declaration.isLiteral)
        return Definition.rootOrElsewhere;
    return declaration.isInstantiated && declaration.isExecuted
        ? Definition.rootOrElsewhere
        : Definition.definedElsewhere;
}


// The storage that the program uses for a variable. With both, it uses the
// storage of another object when the process has one, because a native build
// keeps one copy (ADR-0009).
public struct Storage {
    // Whether it uses that of the symbol of the variable.
    public bool isOfSymbol;
    // Whether it has storage of its own for the variable.
    public bool isOwn;
}


// The storage for a variable that is defined as `where` says. A missing symbol
// of a variable that only another object defines is an error, as at the link of
// a native build, never a reason to use other storage.
public Storage storageFor(in Definition where) @safe pure nothrow @nogc {
    final switch (where) with (Definition) {
        case rootOwned:
            return Storage(isOwn: true);
        case rootOrElsewhere:
            return Storage(isOfSymbol: true, isOwn: true);
        case definedElsewhere:
            return Storage(isOfSymbol: true);
    }
}


// How a compile to an SBC file defines the symbol of a declaration that is
// defined as `where` says: a strong definition (`No.weak`) for `rootOwned`, a
// weak one (`Yes.weak`) for `rootOrElsewhere`, as the glossary says, and none
// (null) for `definedElsewhere`.
public imported!"std.typecons".Nullable!(imported!"std.typecons".Flag!"weak")
definitionInFile(in Definition where) @safe pure nothrow @nogc {
    import std.typecons: Flag, No, Nullable, Yes;

    alias Defined = Nullable!(Flag!"weak");
    final switch (where) with (Definition) {
        case rootOwned:
            return Defined(No.weak);
        case rootOrElsewhere:
            return Defined(Yes.weak);
        case definedElsewhere:
            return Defined.init;
    }
}
