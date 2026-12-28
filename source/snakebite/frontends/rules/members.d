module snakebite.frontends.rules.members;


private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.syntax.representation: Children;


// The members of an enum, a struct, a union or a class.
package struct Members {
    // Where the names in the members mean what they mean.
    package Scope scope_;
    package Children nodes;
}


// The members of `type`. `Parts` is the type for the parts of its declaration,
// and the members follow the last of them.
package Members membersOf(Parts, Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    const declaration = elaboration.declaredType(type);
    const scope_ = elaboration.scopeOfDeclared(type);
    const parts = scope_.parts!Parts(declaration.node);
    return Members(
        scope_,
        scope_.childrenAfter(declaration.node, parts.tupleof[$ - 1]),
    );
}
