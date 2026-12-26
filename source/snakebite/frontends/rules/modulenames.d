module snakebite.frontends.rules.modulenames;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning, PackageName;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, ImportIndex, NodeIndex;


// The module or the package that `identifier` is in the module of `scope_`
// because an import starts with it, or `Meaning.unset`. The use is at the byte
// `position`.
package Meaning startOfImport(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in IdentifierNumber identifier,
    in uint position,
) {
    foreach (index; scope_.importIndices) {
        const isStart = scope_.pathOf(index)[0] == identifier
            && isUsable(elaboration, scope_, index);
        if (isStart)
            return withName(
                elaboration,
                scope_,
                PackageName(scope_.module_, index, /*numParts*/ 1),
                position,
            );
    }
    return Meaning.unset;
}


// The module or the package `name` in the package `package_`, which the node
// `node` of `user` asks for.
package Meaning partOfPackage(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope user,
    in NodeIndex node,
    in PackageName package_,
    in IdentifierNumber name,
) {
    import std.algorithm.searching: startsWith;

    const scope_ = elaboration.scopeOf(package_.module_);
    const start = scope_.pathOf(package_.import_)[0 .. package_.numParts];
    foreach (index; scope_.importIndices) {
        const path = scope_.pathOf(index);
        const hasPart = path.length > start.length
            && path.startsWith(start) && path[start.length] == name;
        if (hasPart && isUsable(elaboration, scope_, index))
            return withName(
                elaboration,
                scope_,
                PackageName(scope_.module_, index, package_.numParts + 1),
                user.positionOf(node),
            );
    }
    // Another module can import it for this one.
    user.notImplemented(node, "a module that this module does not import");
}


// The module with the name `name` when an import has it, or else the package.
private Meaning withName(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in PackageName name,
    in uint position,
) {
    import std.algorithm.searching: startsWith;

    const start = scope_.pathOf(name.import_)[0 .. name.numParts];
    // `auto`: an import gives it a value.
    auto exact = ImportIndex.init;
    bool isPackage;
    foreach (index; scope_.importIndices) {
        const path = scope_.pathOf(index);
        const starts = path.startsWith(start)
            && isUsable(elaboration, scope_, index);
        if (!starts)
            continue;
        if (path.length == start.length)
            exact = index;
        else
            isPackage = true;
    }
    if (exact.isNone)
        return elaboration.ofPackage(name);
    if (isPackage)
        scope_.notImplementedAt(
            position,
            "the name of a module that is also the one of a package",
        );
    return Meaning.ofModule(
        elaboration.importedModule(scope_.module_, exact),
    );
}


// Whether the import `index` gives the name of its module to the module that
// has it. An import that says which names it takes does not.
private bool isUsable(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in ImportIndex index,
) {
    import snakebite.frontends.rules.names: isActive;

    const import_ = scope_.import_(index);
    return import_.isOpen && !import_.isLocal
        && isActive(elaboration, scope_, import_.condition);
}
