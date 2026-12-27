module snakebite.frontends.rules.modulenames;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.syntax.numbers: NodeIndex;


// What `.stringof` or `.mangleof` at `node`, which is a `.` and a name, means
// as a property of the module, which has no other one. `Meaning.unset` when it
// is something else: a declaration can have the name.
package Meaning propertyOfModule(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.mangling: mangledModuleName;
    import snakebite.frontends.rules.names: moduleMeaning;
    import snakebite.frontends.rules.properties: isTextOf;
    import snakebite.frontends.rules.strings: textMeaning;
    import snakebite.frontends.syntax.identifiers: Identifiers;

    const nameNode = scope_.firstChild(node);
    const identifier = scope_.identifierAt(nameNode);
    if (!identifier.isTextOf)
        return Meaning.unset;
    const name = scope_.node(nameNode).name;
    const isDeclared = !scope_.declarationOf(name).isNone
        || moduleMeaning(elaboration, scope_, name, nameNode).isValid;
    const isStringof = identifier == Identifiers.WellKnown.stringof_;
    if (isDeclared && isStringof)
        return Meaning.unset;
    // In an expression dmd takes the one of the module before it looks for a
    // declaration, but not where it reads a type.
    if (isDeclared)
        scope_.notImplemented(node, "`.mangleof` with a declaration of it");
    return textMeaning(
        elaboration,
        isStringof
            ? "module " ~ lastNameOf(elaboration, scope_)
            : mangledModuleName(elaboration, scope_),
    );
}


// The last part of the name of the module of `scope_`.
private const(char)[] lastNameOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    return elaboration.spellingOf(elaboration.nameOf(scope_.module_)[$ - 1]);
}
