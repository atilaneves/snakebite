module snakebite.frontends.rules.definitions;


private:


import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.meanings: InstanceIndex;
import snakebite.frontends.rules.variables: DeclaredVariable;
import snakebite.frontends.syntax.numbers: ModuleIndex;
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
        final switch (elaboration.templateOf(around).form)
                with (Template.Form) {
            // A mixin is no instance (`isInstantiated` in `dsymbol.d`).
            case function_, members, classMembers, literal, mixinTemplate,
                    mixedStatements, mixedDeclarations:
                break;
            case block, functionTemplate, constant, alias_, struct_, union_,
                    class_, interface_:
                return true;
        }
    }
    return false;
}


// What `definitionOf` asks of a function, or of a type with the members
// `_instance`.
private struct DeclaredInstance(Lookup) {
    private Elaboration!Lookup* _elaboration;
    private InstanceIndex _instance;

    private ref const(Template) template_() {
        return _elaboration.templateOf(_instance);
    }

    public bool isWithoutBody() {
        return template_.isFunction && template_.block.isNone;
    }

    public bool isExtern() {
        return template_.attributes.isExtern;
    }

    // The declarations of a mixin are in the module that the mixin is in.
    public bool isInRootModule() {
        const instance = _elaboration.instance(_instance);
        // Not `auto`, which is `const` here: a mixin on the way out changes it.
        ModuleIndex module_ = instance.module_;
        // Not `auto`, which is `const` here: it goes out.
        InstanceIndex around = instance.outer;
        for (; !around.isNone; around = _elaboration.instance(around).outer)
            if (!_elaboration.instance(around).mixin_.isNone)
                module_ = _elaboration.mixinOf(around).module_;
        return _elaboration.isRoot(module_);
    }

    public Nullable!Definition definitionOfOuter() {
        const outer = _elaboration.instance(_instance).outer;
        return definitionAround(*_elaboration, outer);
    }

    public bool isLiteral() {
        return template_.form == Template.Form.literal;
    }

    // The compile stops at a body that it cannot make code of, so no other
    // object can have one that a backend does not execute.
    public bool isExecutedInstance() {
        return isInTemplate(*_elaboration, _instance);
    }
}


// Where the innermost function that `instance` is, or is in, is defined. Null
// when there is none.
private Nullable!Definition definitionAround(Lookup)(
    ref Elaboration!Lookup elaboration,
    InstanceIndex instance,
) {
    for (; !instance.isNone; instance = elaboration.instance(instance).outer)
        if (elaboration.templateOf(instance).isFunction)
            return Nullable!Definition(whereDefined(elaboration, instance));
    return Nullable!Definition.init;
}


// Where `variable` is defined.
package(snakebite.frontends) Definition whereDefined(Lookup)(
    ref Elaboration!Lookup elaboration,
    in DeclaredVariable variable,
) {
    return definitionOf(VariableOf!Lookup(&elaboration, &variable));
}


// What `definitionOf` asks of a variable.
private struct VariableOf(Lookup) {
    private Elaboration!Lookup* _elaboration;
    private const(DeclaredVariable)* _variable;

    public bool isWithoutBody() const @safe @nogc nothrow pure {
        return false;
    }

    public bool isExtern() const @safe @nogc nothrow pure {
        return _variable.record.isExtern;
    }

    public bool isInRootModule() {
        return _elaboration.isRoot(_variable.module_);
    }

    public Nullable!Definition definitionOfOuter() {
        return definitionAround(*_elaboration, _variable.instance);
    }

    public bool isLiteral() const @safe @nogc nothrow pure {
        return false;
    }

    public bool isExecutedInstance() {
        return isInTemplate(*_elaboration, _variable.instance);
    }
}
