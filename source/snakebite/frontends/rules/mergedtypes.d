module snakebite.frontends.rules.mergedtypes;


private:


import snakebite.frontends.rules.elaboration: Scope;
import snakebite.frontends.rules.typetable: combined;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, IndexParts, Node, Qualifiers;


// Whether the parser of dmd knows the full type at `node`, which is in a type
// that has the qualifiers `outer`. It puts the qualifiers on each part inside,
// and that makes the part known when it is made only from basic types. A part
// that has all of them already stays as it is, and so does what it is in.
//
// dmd then does not compare the type part by part.
package bool isMerged(
    in Scope scope_,
    in NodeIndex node,
    in Qualifiers outer,
) @safe {
    const item = scope_.node(node);
    final switch (item.kind) with (Node.Kind) {
        case basicType:
            return true;
        case qualified: {
            const inner = withoutQualifiers(scope_, node);
            const all = combined(outer, inner._qualifiers);
            return all != inner._qualifiers
                && isMerged(scope_, inner._node, all);
        }
        case pointer:
        case Node.Kind.slice:
            return isMergedPart(scope_, scope_.firstChild(node), outer);
        case Node.Kind.index: {
            const parts = scope_.parts!IndexParts(node);
            const index = scope_.node(parts.index);
            if (!isMergedPart(scope_, parts.base, outer))
                return false;
            if (index.kind != integer)
                return isMergedKey(scope_, parts.index);
            // Only a length with the type `size_t` makes the type known.
            if (index.type != BasicType.int_)
                scope_.notImplemented(node, "an array with such a length");
            return false;
        }
        case name, parameter, integer, boolean, absent, break_, continue_,
                breakTo, continueTo, goto_, gotoDefault, slot, plainName, null_,
                floating_, string_, dollar, obsoleteType, typeKeyword,
                templateRecord, importedName, functionLiteral, foreachForm,
                variableRecord, namedArgument, with_, missing, variable,
                uninitialized, compound, expression, if_, while_, do_, for_,
                switch_, finalSwitch, case_, caseRange, default_, gotoCase,
                label, foreach_, return_, throw_, comma, assign, conditional,
                andAnd,
                orOr, binary, unary, not, prefixStep, postfixStep, cast_, call,
                addressOf, dereference, moduleScope, dot, instance,
                arrayLiteral, typeof_, functionType, parameterType, vector, is_,
                traits, alias_, enumConstant, enumType, enumMember, successor,
                aggregate, bases, super_, new_, typeid_, field, template_,
                templateParameter, aliasAssign, staticVariable, staticIf,
                staticForeach, staticAssert, assert_, attribute, fullImport,
                message, lateName, mixedPart, expansion, templateMixin,
                fileName, lineNumber, scopeGuard, tryFinally:
            return false;
    }
}


// As `isMerged`, for a part that another one is made of with `*` or `[]`.
private bool isMergedPart(
    in Scope scope_,
    in NodeIndex node,
    in Qualifiers outer,
) @safe {
    const inner = withoutQualifiers(scope_, node);
    const isUnchanged = inner._qualifiers != Qualifiers.none
        && combined(outer, inner._qualifiers) == inner._qualifiers;
    // dmd has only one such type, and knows it from the time when something
    // else in the compile asked for it.
    if (isUnchanged && scope_.node(inner._node).kind == Node.Kind.basicType)
        scope_.notImplemented(node, "a qualifier that the type has already");
    return isMerged(scope_, node, outer);
}


// A type in the source that has no qualifiers of its own, and those that were
// around it, as in `shared(const(T))`.
private struct Inner {
    private NodeIndex _node;
    private Qualifiers _qualifiers;
}


private Inner withoutQualifiers(in Scope scope_, NodeIndex part)
    @safe @nogc nothrow pure
{
    Qualifiers qualifiers;
    while (scope_.node(part).kind == Node.Kind.qualified) {
        qualifiers = combined(qualifiers, scope_.node(part).qualifiers);
        part = scope_.firstChild(part);
    }
    return Inner(part, qualifiers);
}


// Whether the parser of dmd knows the full type of the keys of an associative
// array in a type with a qualifier. The type is at `node`. The qualifier does
// not go to the keys.
private bool isMergedKey(in Scope scope_, in NodeIndex node) @safe {
    const item = scope_.node(node);
    final switch (item.kind) with (Node.Kind) {
        case basicType:
            return true;
        case qualified: {
            const child = scope_.firstChild(node);
            if (!isMerged(scope_, child, item.qualifiers))
                return false;
            if (scope_.node(child).kind == basicType)
                return true;
            stopAtKeys(scope_, node);
        }
        case pointer:
        case Node.Kind.slice:
        case Node.Kind.index: {
            const next =
                withoutQualifiers(scope_, scope_.firstChild(node))._node;
            if (scope_.node(next).kind != basicType)
                return false;
            stopAtKeys(scope_, node);
        }
        case name, parameter, integer, boolean, absent, break_, continue_,
                breakTo, continueTo, goto_, gotoDefault, slot, plainName, null_,
                floating_, string_, dollar, obsoleteType, typeKeyword,
                templateRecord, importedName, functionLiteral, foreachForm,
                variableRecord, namedArgument, with_, missing, variable,
                uninitialized, compound, expression, if_, while_, do_, for_,
                switch_, finalSwitch, case_, caseRange, default_, gotoCase,
                label, foreach_, return_, throw_, comma, assign, conditional,
                andAnd,
                orOr, binary, unary, not, prefixStep, postfixStep, cast_, call,
                addressOf, dereference, moduleScope, dot, instance,
                arrayLiteral, typeof_, functionType, parameterType, vector, is_,
                traits, alias_, enumConstant, enumType, enumMember, successor,
                aggregate, bases, super_, new_, typeid_, field, template_,
                templateParameter, aliasAssign, staticVariable, staticIf,
                staticForeach, staticAssert, assert_, attribute, fullImport,
                message, lateName, mixedPart, expansion, templateMixin,
                fileName, lineNumber, scopeGuard, tryFinally:
            return false;
    }
}


// The type at `node` of the keys of an associative array is known and is not a
// basic type. dmd then does not make the contents of the keys `const`, as it
// does for each other associative array.
private noreturn stopAtKeys(in Scope scope_, in NodeIndex node) @safe {
    scope_.notImplemented(
        node,
        "the keys of an associative array in a type with a qualifier",
    );
}


// Stops when the type at `part`, which has a qualifier, has an associative
// array in it whose keys dmd does not change: see `stopAtKeys`.
package void checkTables(in Scope scope_, NodeIndex part) @safe {
    Qualifiers outer;
    bool isInside;
    while (true) {
        const item = scope_.node(part);
        final switch (item.kind) with (Node.Kind) {
            case qualified:
                outer = combined(outer, item.qualifiers);
                break;
            case Node.Kind.index:
                if (isInside)
                    checkTable(scope_, part, outer);
                goto case;
            case pointer:
            case Node.Kind.slice:
                isInside = true;
                break;
            case basicType, name, parameter, integer, boolean, absent, break_,
                    continue_, breakTo, continueTo, goto_, gotoDefault, slot,
                    plainName, null_, floating_, string_, dollar, obsoleteType,
                    typeKeyword, templateRecord, importedName, functionLiteral,
                    foreachForm, variableRecord, namedArgument, with_, missing,
                    variable, uninitialized, compound, expression, if_, while_,
                    do_, for_, switch_, finalSwitch, case_, caseRange, default_,
                    gotoCase, label, foreach_, return_, throw_, comma, assign,
                    conditional, andAnd, orOr, binary, unary, not, prefixStep,
                    postfixStep, cast_, call, addressOf, dereference,
                    moduleScope, dot, instance, arrayLiteral, typeof_,
                    functionType, parameterType, vector, is_, traits, alias_,
                    enumConstant, enumType, enumMember, successor, aggregate,
                    bases, super_, new_, typeid_, field, template_,
                    templateParameter, aliasAssign, staticVariable, staticIf,
                    staticForeach, staticAssert, assert_, attribute, fullImport,
                    message, lateName, mixedPart, expansion, templateMixin,
                    fileName, lineNumber, scopeGuard, tryFinally:
                return;
        }
        part = scope_.firstChild(part);
    }
}


// Stops when this frontend does not know what dmd makes of the array type at
// `node`, such as for the keys of `stopAtKeys`. `outer` has the qualifiers that
// are around it.
private void checkTable(
    in Scope scope_,
    in NodeIndex node,
    in Qualifiers outer,
) @safe {
    // The question stops at such a type. Its answer has no use here.
    isMerged(scope_, node, outer);
}
