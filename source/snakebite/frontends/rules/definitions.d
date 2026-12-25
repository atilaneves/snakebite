module snakebite.frontends.rules.definitions;


private:


import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.meanings: InstanceIndex;
import snakebite.frontends.syntax.representation: Template;
import snakebite.language.definition: Definition, definitionOf;
import std.typecons: Nullable;


// Whether another object has the code of the function that `instance` is, so
// that this compile gives it none.
package bool isDefinedElsewhere(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    return whereDefined(elaboration, instance) == Definition.definedElsewhere;
}


private Definition whereDefined(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    return definitionOf(DeclaredInstance!Lookup(&elaboration, instance));
}


// Whether `instance` is one of a template, or is in one.
package bool isInTemplate(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex around = instance;
    for (; !around.isNone; around = elaboration.instance(around).outer) {
        const form = elaboration.templateOf(around).form;
        const isAlone = form == Template.Form.function_
            || form == Template.Form.members
            || form == Template.Form.literal;
        if (!isAlone)
            return true;
    }
    return false;
}


// What `definitionOf` asks of a function.
private struct DeclaredInstance(Lookup) {
    private Elaboration!Lookup* _elaboration;
    private InstanceIndex _instance;

    private ref const(Template) template_() {
        return _elaboration.templateOf(_instance);
    }

    public bool isWithoutBody() {
        return template_.block.isNone;
    }

    public bool isExtern() {
        return template_.attributes.isExtern;
    }

    public bool isInRootModule() {
        return _elaboration
            .isRoot(_elaboration.instance(_instance).module_);
    }

    public Nullable!Definition definitionOfOuter() {
        // Not `auto`, which is `const` here: it goes out.
        InstanceIndex outer = _elaboration.instance(_instance).outer;
        for (; !outer.isNone; outer = _elaboration.instance(outer).outer)
            if (_elaboration.templateOf(outer).isFunction)
                return Nullable!Definition(
                    whereDefined(*_elaboration, outer),
                );
        return Nullable!Definition.init;
    }

    public bool isLiteral() {
        return template_.form == Template.Form.literal;
    }

    public bool isInstantiated() {
        return isInTemplate(*_elaboration, _instance);
    }

    // The compile stops at what it cannot make code of.
    public bool isExecuted() const @safe @nogc nothrow pure {
        return true;
    }
}
