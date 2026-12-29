module snakebite.frontends.rules.classes;


// The classes of a program: the base class of each, the functions of its
// objects, and which of them a call finds through the object. For dmd this is
// `ClassDeclaration` and `classFuncSemantic` in `funcsem.d`.
private:


import snakebite.frontends.rules.aggregates: Aggregate;
import snakebite.frontends.rules.elaboration:
    Elaboration, orderOfAnalysis, Scope;
import snakebite.frontends.rules.meanings: FieldIndex, FunctionIndex, Meaning;
import snakebite.frontends.rules.typetable: isClassOrInterface, Type, TypeTable;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.native.address: Address;
import snakebite.frontends.syntax.numbers: NodeIndex, TemplateIndex;
import snakebite.frontends.syntax.representation:
    AggregateParts, FunctionAttributes, Safety, Template, Visibility;
import std.typecons: nullable, Nullable;


// What the rules know of a class besides its members.
package(snakebite.frontends) struct ClassRecord {
    package Aggregate.State baseState;
    // Null for the class that has none.
    package Nullable!Type base;
    package Aggregate.State methodsState;
    // The functions of an object that a derived class can replace, in the
    // order of its virtual table. The word for the class information, which is
    // the first one of the table, is not here.
    package(snakebite.frontends) FunctionIndex[] methods;
    // Whether a program can make no object of it.
    package(snakebite.frontends) bool isAbstract;
    // Where the program has its class information. Empty until something needs
    // that.
    package Address info;
}


// The number of words before the functions in a virtual table: the class
// information.
package(snakebite.frontends) enum uint firstMethod = 1;


// The base class of the class `type`, with no qualifier, or null for the class
// that has none.
package(snakebite.frontends) Nullable!Type baseOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    if (readBase(elaboration, type) != Aggregate.State.known) {
        elaboration.notImplementedAt(type, "a class whose base is an error");
    }
    return elaboration.classOf(type).base;
}


// Finds the base class of the class `type` if nothing did before.
package Aggregate.State readBase(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    if (elaboration.kindOf(type) != TypeTable.Kind.class_)
        stopAtInterface(elaboration, type);
    const state = elaboration.classOf(type).baseState;
    if (state == Aggregate.State.inProgress)
        elaboration.notImplementedAt(type, orderOfAnalysis);
    if (state != Aggregate.State.unread)
        return state;
    elaboration.classOf(type).baseState = Aggregate.State.inProgress;
    const base = writtenBase(elaboration, type);
    // `auto`: it gets the base.
    auto class_ = &elaboration.classOf(type);
    if (base.isNull)
        return class_.baseState = Aggregate.State.invalid;
    class_.base = base.get == type.unqualified ? Nullable!Type.init : base;
    return class_.baseState = Aggregate.State.known;
}


package noreturn stopAtInterface(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    elaboration.notImplementedAt(type, "the members of an interface");
}


// The base class that the declaration of the class `type` has, or `type` itself
// for the class with no base. Null when it is not valid.
private Nullable!Type writtenBase(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.compiletime: typeAt;

    // `auto`: the class can be an instance of a template, which has the bases.
    auto scope_ = elaboration.scopeOfDeclared(type);
    const node = elaboration.declaredType(type).node;
    const instance = elaboration.declaredType(type).instance;
    const isOfTemplate = !instance.isNone
        && elaboration.templateOf(instance).isClassOrInterface;
    const bases = isOfTemplate
        ? elaboration.templateOf(instance).type
        : scope_.parts!AggregateParts(node).keyword;
    // `auto`: it goes to the interfaces.
    auto written = scope_.children(bases);
    if (written.empty)
        return implicitBase(elaboration, type);
    const first = typeAt(elaboration, scope_, written.front);
    if (first.isNull)
        return Nullable!Type.init;
    const kind = elaboration.kindOf(first.get);
    if (kind == TypeTable.Kind.interface_)
        scope_.notImplemented(written.front, "a class with an interface");
    if (kind != TypeTable.Kind.class_)
        return Nullable!Type.init;
    if (isFinalClass(elaboration, first.get))
        return Nullable!Type.init;
    written.popFront;
    if (!written.empty)
        scope_.notImplemented(written.front, "a class with an interface");
    // It also looks for a class that is its own base.
    baseOf(elaboration, first.get);
    return Nullable!Type(first.get.unqualified);
}


package bool isFinalClass(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    const members = elaboration.aggregateOf(type).members;
    return elaboration.templateOf(members).attributes.isFinal;
}


// The class that each class without a base has as one.
private Nullable!Type implicitBase(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    const root =
        classOfObjectModule(elaboration, Identifiers.WellKnown.Object_);
    if (root.isNull)
        elaboration.notImplementedAt(
            type,
            "a class when the module `object` has no `Object`",
        );
    return root;
}


// The class with the name `identifier` in the module `object`, or null.
package Nullable!Type classOfObjectModule(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Identifiers.WellKnown identifier,
) {
    import snakebite.frontends.rules.names: moduleMeaningAt;

    const object = elaboration.scopeOf(elaboration.objectModule);
    const name = elaboration.nameIn(object.module_, identifier);
    const found = moduleMeaningAt(elaboration, object, name, /*position*/ 0);
    const isClass = found.isType
        && elaboration.kindOf(found.type) == TypeTable.Kind.class_;
    return isClass
        ? Nullable!Type(found.type.unqualified)
        : Nullable!Type.init;
}


// Whether `base` is `type` or a class that `type` derives from. The qualifiers
// do not count.
package bool isSameOrBase(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type base,
    in Type type,
) {
    return !elaboration
        .firstOfClasses!(each => each == base.unqualified)(type).isNull;
}


// The first one of `type` and the classes that it derives from, from the
// nearest one on, for which `isWanted` says yes. Null for none.
package Nullable!Type firstOfClasses(alias isWanted, Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    // `auto`: it goes to each base.
    auto each = Nullable!Type(type.unqualified);
    while (!each.isNull && !isWanted(each.get))
        each = elaboration.kindOf(each.get) == TypeTable.Kind.class_
            ? baseOf(elaboration, each.get)
            : Nullable!Type.init;
    return each;
}


// The class `type` and each one that it derives from, from the nearest one on.
package Type[] classesOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    Type[] classes;
    bool isLast(in Type each) {
        classes ~= each;
        return false;
    }
    elaboration.firstOfClasses!isLast(type);
    return classes;
}


// Whether the end of an object of the class `type` runs a function, of the
// class or of a base class. A field with a destructor does not count for dmd.
package bool hasDestructor(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.aggregates: declares;

    enum name = Identifiers.WellKnown.__dtor_;
    return !elaboration
        .firstOfClasses!(each => declares(elaboration, each, name))(type)
        .isNull;
}


// Whether a value of `type` has the field: its own, or one of a base class.
package bool hasField(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in FieldIndex field,
) {
    if (elaboration.aggregateOf(type).has(field))
        return true;
    if (elaboration.kindOf(type) != TypeTable.Kind.class_)
        return false;
    const owner = elaboration.field(field).owner;
    return elaboration.kindOf(owner).isClassOrInterface
        && isSameOrBase(elaboration, owner, type);
}


// Whether a class that `type` derives from is one of an instance of a template.
package bool hasBaseInstance(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    const base = baseOf(elaboration, type);
    return !base.isNull && !elaboration.firstOfClasses!(
        each => !elaboration.declaredType(each).instance.isNone,
    )(base.get).isNull;
}


// Whether a call of the function `index` on an object takes the function from
// the virtual table of the object: the word there, or null.
package Nullable!uint tableSlotOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
) {
    import snakebite.frontends.rules.aggregates: aggregateOfMembers;

    alias None = Nullable!uint;

    if (!elaboration.functionAt(index).hasThis)
        return None.init;
    const instance = elaboration.functionAt(index).instance;
    const owner = aggregateOfMembers(
        elaboration,
        elaboration.instance(instance).outer,
    );
    if (owner.isNull || !elaboration.kindOf(owner.get).isClassOrInterface)
        return None.init;
    const scope_ = elaboration.scopeOf(instance);
    if (!isVirtual(scope_, elaboration.instance(instance).template_)
            || isFinal(elaboration, index))
        return None.init;
    foreach (i, method; methodsOf(elaboration, owner.get))
        if (method == index)
            return nullable(firstMethod + cast(uint) i);
    scope_.notImplemented(
        elaboration.templateOf(instance).calledWith,
        orderOfAnalysis,
    );
}


// Whether the function of `template_`, a member of a class, is one that an
// object finds in its virtual table: `isVirtual` in `funcsem.d`.
package bool isVirtual(in Scope scope_, in TemplateIndex template_)
    @safe @nogc nothrow pure
{
    const record = scope_.template_(template_);
    if (record.form != Template.Form.function_ || record.thisSlot.isNone
            || record.name.isNone)
        return false;
    if (Identifiers.isOfLifetime(scope_.identifierOf(record.name)))
        return false;
    final switch (record.attributes.visibility.kind) with (Visibility.Kind) {
        case private_, package_, namedPackage:
            return false;
        case public_, protected_:
            return true;
    }
}


// Whether no class can replace the function `index`, a member of a class.
private bool isFinal(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
) {
    return isFinal(elaboration, elaboration.functionAt(index).instance);
}


// As above, for the function that `instance` stands for.
package bool isFinal(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.meanings".InstanceIndex instance,
) {
    const outer = elaboration.instance(instance).outer;
    return elaboration.templateOf(instance).attributes.isFinal
        || elaboration.templateOf(outer).attributes.isFinal;
}


// Whether a program can make no object of the class `type`.
package(snakebite.frontends) bool isAbstract(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    methodsOf(elaboration, type);
    return elaboration.classOf(type).isAbstract;
}


// The functions in the virtual table of the class `type`.
package(snakebite.frontends) const(FunctionIndex)[] methodsOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    if (readMethods(elaboration, type) != Aggregate.State.known)
        elaboration.notImplementedAt(
            type,
            "a class with a function that is an error",
        );
    return elaboration.classOf(type).methods;
}


// Finds the functions in the virtual table of the class `type` if nothing did
// before. The result is `invalid` when one replaces a function that it cannot
// replace, or none when it has to.
package Aggregate.State readMethods(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    const state = elaboration.classOf(type).methodsState;
    if (state == Aggregate.State.inProgress)
        elaboration.notImplementedAt(type, orderOfAnalysis);
    if (state != Aggregate.State.unread)
        return state;
    elaboration.classOf(type).methodsState = Aggregate.State.inProgress;
    const isValid = findMethods(elaboration, type);
    return elaboration.classOf(type).methodsState = isValid
        ? Aggregate.State.known
        : Aggregate.State.invalid;
}


private bool findMethods(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.aggregates:
        eachFunctionOf, demandFields, readDeclarations;
    import snakebite.frontends.rules.hiddenfunctions: checkHiddenFunctions;
    import snakebite.frontends.rules.requests: plainFunction;
    import std.algorithm.searching: any;

    if (readBase(elaboration, type) != Aggregate.State.known)
        return false;
    const base = elaboration.classOf(type).base;
    demandFields(elaboration, type);
    if (readDeclarations(elaboration, type) != Aggregate.State.known)
        return false;
    // `auto`: the functions of the class change it.
    auto methods = Methods(type);
    if (!base.isNull) {
        methods.ofBase = methodsOf(elaboration, base.get);
        methods.functions = methods.ofBase.dup;
    }
    const scope_ = elaboration.scopeOfMembers(type);
    const isValid = eachFunctionOf(elaboration, type, (
        in Meaning symbol,
        in TemplateIndex template_,
    ) {
        const node = scope_.template_(template_).calledWith;
        const set = elaboration.symbolOf(symbol);
        const meaning =
            plainFunction(elaboration, scope_, node, set, template_);
        return meaning.isFunction
            && addMethod(elaboration, methods, meaning.function_);
    });
    if (!isValid)
        return false;
    checkHiddenFunctions(elaboration, type, methods.ofBase, methods.functions);
    // `auto`: it gets what was found.
    auto class_ = &elaboration.classOf(type);
    class_.methods = methods.functions;
    const own = elaboration.templateOf(scope_.instance).attributes;
    const hasAbstract = methods.hasAbstract || methods.functions
        .any!(each => isAbstract(elaboration, each));
    elaboration.classOf(type).isAbstract = own.isAbstract || hasAbstract;
    return true;
}


// The virtual table of a class while the rules read its functions.
private struct Methods {
    private Type type;
    private const(FunctionIndex)[] ofBase;
    private FunctionIndex[] functions;
    // Whether the class itself declares an `abstract` function.
    private bool hasAbstract;
}


// Whether the text says `abstract` of the function `index`.
package bool isAbstract(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
) {
    const instance = elaboration.functionAt(index).instance;
    return elaboration.templateOf(instance).attributes.isAbstract;
}

// Whether the source marks the function `index` with `@__future`.
package bool isFuture(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
) {
    const instance = elaboration.functionAt(index).instance;
    return elaboration.templateOf(instance).attributes.isFuture;
}


// Puts the function `index` of the class in its virtual table: in the place of
// the function that it replaces, or at the end. False when D refuses it.
private bool addMethod(Lookup)(
    ref Elaboration!Lookup elaboration,
    ref Methods methods,
    in FunctionIndex index,
) {
    const instance = elaboration.functionAt(index).instance;
    const scope_ = elaboration.scopeOf(instance);
    const template_ = elaboration.instance(instance).template_;
    const record = scope_.template_(template_);
    const attributes = record.attributes;
    const node = record.calledWith;
    const name = scope_.identifierOf(record.name);
    const isMade = Identifiers.isOfLifetime(name);
    const canReplace = isVirtual(scope_, template_);
    // The linker finds no such function that the class information refers to. A
    // module that the program only imports has it in another object.
    const isInClassInfo = canReplace || isMade;
    const isAllowed = isMade ? attributes.isDisabled : attributes.isAbstract;
    const isLeftOut = record.block.isNone && !isAllowed;
    if (isInClassInfo && isLeftOut && elaboration.isRoot(scope_.module_))
        scope_.notImplemented(node, "a function of a class with no body");
    if (!canReplace) {
        if (!isMade)
            return !attributes.isAbstract && !attributes.isOverride;
        // D accepts these attributes here.
        if (attributes.isAbstract || attributes.isOverride)
            scope_.notImplemented(node, "this attribute of a constructor");
        return true;
    }
    if (attributes.isAbstract && isFinal(elaboration, index)) {
        // The attribute of the class is not the one of the function.
        if (attributes.isFinal)
            return false;
        scope_.notImplemented(
            node,
            "an `abstract` function of a `final` class",
        );
    }
    methods.hasAbstract = methods.hasAbstract || attributes.isAbstract;

    // Null when it replaces none.
    Nullable!size_t replaced;
    bool isExact;
    bool hasSameName;
    foreach (i, each; methods.ofBase) {
        const other = elaboration.functionAt(each).instance;
        const otherScope = elaboration.scopeOf(other);
        const otherName = elaboration.templateOf(other).name;
        if (otherScope.identifierOf(otherName) != name)
            continue;
        hasSameName = true;
        final switch (comparedTo(elaboration, index, each)) with (Covariance) {
            case distinct:
                break;
            case covariant:
                if (!isExact)
                    replaced = i;
                break;
            case exact:
                // An exact `@__future` method has the same priority as a
                // covariant match. dmd prefers the last of these matches.
                if (isFuture(elaboration, each)) {
                    if (!isExact)
                        replaced = i;
                    break;
                }
                if (isExact)
                    scope_.notImplemented(
                        node,
                        "a function that replaces more than one",
                    );
                replaced = i;
                isExact = true;
                break;
        }
    }
    const hasNoType = scope_.isAbsent(record.type);
    if (hasSameName && hasNoType)
        return false;
    const introducesOverFuture = !attributes.isOverride && !replaced.isNull
        && isFuture(elaboration, methods.ofBase[replaced.get]);
    const isNew = replaced.isNull
        || introducesOverFuture
        || isBesides(elaboration, methods, index, replaced.get);
    if (isNew) {
        // D also looks in the base class for a `final` function that is not in
        // the table, and for one that another one hides.
        if (attributes.isOverride && replaced.isNull
                || introducesOverFuture
                && isFinal(elaboration, methods.ofBase[replaced.get]))
            return false;
        checkFinalInBase(elaboration, methods.type, name, node);
        if (!isFinal(elaboration, index))
            methods.functions ~= index;
        return true;
    }
    const before = methods.ofBase[replaced.get];
    // Another function of the class replaces it already.
    if (methods.functions[replaced.get] != before)
        return false;
    if (isFinal(elaboration, before))
        return false;
    if (!attributes.isOverride || !inheritFrom(elaboration, index, before))
        return false;
    methods.functions[replaced.get] = index;
    return true;
}


// Whether the function `index` is a new one although it could replace the one
// of the base class at `place` in the table: another function of the class does
// so with the same qualifiers of `this`, and `index` has others.
private bool isBesides(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Methods methods,
    in FunctionIndex index,
    in size_t place,
) {
    const before = methods.ofBase[place];
    const present = methods.functions[place];
    if (present == before)
        return false;
    auto qualifiersOf(in FunctionIndex function_) {
        return elaboration
            .templateOf(elaboration.functionAt(function_).instance)
            .attributes.qualifiers;
    }
    return qualifiersOf(present) == qualifiersOf(before)
        && qualifiersOf(index) != qualifiersOf(before);
}


// How a function is to one of a base class with the same name.
private enum Covariance {
    // It is another function.
    distinct,
    // It can replace that one, but has another type.
    covariant,
    exact,
}


// How the function `index` is to the function `other` of a base class:
// `covariant` in `typesem.d`, without the attributes that a function gets from
// the one that it replaces.
private Covariance comparedTo(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
    in FunctionIndex other,
) {
    import snakebite.frontends.rules.typeconversions: canQualify;
    import std.range: lockstep;

    const own = elaboration.functionAt(index);
    const base = elaboration.functionAt(other);
    const ownScope = elaboration.scopeOf(own.instance);
    const baseScope = elaboration.scopeOf(base.instance);
    const ownTemplate = elaboration.instance(own.instance).template_;
    const baseTemplate = elaboration.instance(base.instance).template_;
    const ownRecord = ownScope.template_(ownTemplate);
    const baseRecord = baseScope.template_(baseTemplate);
    const node = ownRecord.calledWith;
    if (ownRecord.extraArguments != baseRecord.extraArguments
            || own.numParameters != base.numParameters)
        return Covariance.distinct;
    // `auto`: the parameters change it.
    auto isExact = true;
    enum withoutThis = 1;
    foreach (ownParameter, baseParameter; lockstep(
        elaboration.parametersOf(own)[withoutThis .. $],
        elaboration.parametersOf(base)[withoutThis .. $],
    )) {
        if (ownParameter.type == baseParameter.type)
            continue;
        if (canBeCovariant(elaboration, ownParameter.type, baseParameter.type))
            ownScope.notImplemented(
                node,
                "an override with another type of a parameter",
            );
        return Covariance.distinct;
    }
    foreach (ownNode, baseNode; lockstep(
        ownScope.calledWith(ownTemplate),
        baseScope.calledWith(baseTemplate),
    )) {
        const isSame =
            ownScope.node(ownNode).passedAs == baseScope.node(baseNode).passedAs
            && ownScope.storageOf(ownNode) == baseScope.storageOf(baseNode);
        if (!isSame)
            ownScope.notImplemented(
                node,
                "an override with another storage class of a parameter",
            );
    }
    const ownThis = ownRecord.attributes.qualifiers;
    const baseThis = baseRecord.attributes.qualifiers;
    if (!canQualify(baseThis, ownThis))
        return Covariance.distinct;
    isExact = ownThis == baseThis;
    if (ownRecord.attributes.linkage != baseRecord.attributes.linkage
            || ownRecord.attributes.isRef != baseRecord.attributes.isRef
            || ownRecord.attributes.isReturn != baseRecord.attributes.isReturn
            || ownRecord.attributes.isScope != baseRecord.attributes.isScope)
        ownScope.notImplemented(
            node,
            "an override that returns its value in another way",
        );
    // D refuses the function when it infers its type.
    if (ownScope.isAbsent(ownRecord.type))
        return Covariance.exact;
    if (baseScope.isAbsent(baseRecord.type))
        ownScope.notImplemented(
            node,
            "an override of a function whose return type D infers",
        );
    const result = own.returnType;
    const baseResult = base.returnType;
    if (result == baseResult)
        return isExact ? Covariance.exact : Covariance.covariant;
    const isDerived = elaboration.kindOf(result) == TypeTable.Kind.class_
        && elaboration.kindOf(baseResult) == TypeTable.Kind.class_
        && isSameOrBase(elaboration, baseResult, result)
        && canQualify(result.qualifiers, baseResult.qualifiers);
    if (!isDerived)
        ownScope.notImplemented(node, "an override with another return type");
    return Covariance.covariant;
}


// Whether a function with a parameter of the type `own` can replace one that
// has the other type `base` there.
private bool canBeCovariant(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type own,
    in Type base,
) {
    const kind = elaboration.kindOf(own);
    final switch (kind) with (TypeTable.Kind) {
        case struct_, union_, class_, interface_:
            return own.unqualified == base.unqualified;
        case pointer, delegate_, dynamicArray:
            return kind == elaboration.kindOf(base);
        case basic, enum_, staticArray, associativeArray, functionLiteral,
                function_, parameter, placeholder:
            return false;
    }
}


// Gives the function `index` each attribute that the function `before`, which
// it replaces, has and that the text of `index` does not have. False when the
// text refuses one.
private bool inheritFrom(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
    in FunctionIndex before,
) {
    import snakebite.frontends.rules.functions:
        attributesOf, inherit, InheritedAttributes;

    const own = attributesOf(elaboration, elaboration.functionAt(index));
    const base = attributesOf(elaboration, elaboration.functionAt(before));
    static bool isSafe(in FunctionAttributes attributes) {
        return attributes.safety == Safety.safe
            || attributes.safety == Safety.trusted;
    }
    if (isSafe(base) && own.safety == Safety.system)
        return false;
    const InheritedAttributes inherited = {
        isSafe: isSafe(base) && !isSafe(own),
        isPure: base.isPure && !own.isPure,
        isNothrow: base.isNothrow && !own.isNothrow,
        isNogc: base.isNogc && !own.isNogc,
    };
    if (inherited != InheritedAttributes.init)
        inherit(elaboration, index, inherited);
    return true;
}


// Stops at the function with the name `name` at `node` in the class `type` when
// a base class has a function with that name that no table has: it can be a
// `final` one that D does not let a class replace.
private void checkFinalInBase(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in imported!"snakebite.frontends.syntax.numbers".IdentifierNumber name,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.aggregates: memberOf;

    const scope_ = elaboration.scopeOfMembers(type);
    const base = elaboration.classOf(type).base;
    if (base.isNull)
        return;
    const member = memberOf(elaboration, base.get, name, scope_, node);
    if (!member.isSymbol)
        return;
    const set = elaboration.symbolOf(member);
    const module_ = elaboration.scopeOf(set.module_);
    foreach (each; elaboration.overloadsOf(set))
        if (module_.template_(each).attributes.isFinal)
            scope_.notImplemented(
                node,
                "a function with the name of a `final` one of a base class",
            );
}


// Whether the class `type`, whose members are known, is valid as a class: its
// functions replace what they can, it has no non-disabled identity `opAssign`,
// and it can have a constructor.
package bool isValidClass(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.aggregates: identityOpAssign;

    if (readMethods(elaboration, type) != Aggregate.State.known)
        return false;
    const identity = identityOpAssign(elaboration, type);
    if (!identity.isNone) {
        const instance = elaboration.functionAt(identity).instance;
        if (!elaboration.templateOf(instance).attributes.isDisabled)
            return false;
    }
    return canBeMade(elaboration, type);
}


// Whether D can make the constructor of the class `type` when its text has
// none: it calls the one of the base class with no arguments.
private bool canBeMade(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.aggregates: declares;

    if (declares(elaboration, type, Identifiers.WellKnown.__ctor_))
        return true;
    const maker = classWithConstructor(elaboration, type);
    checkFieldsLeft(elaboration, type, /*hasConstructor*/ !maker.isNull);
    if (maker.isNull)
        return true;
    stopAtHiddenConstructor(elaboration, type, maker.get);
    return hasSimpleConstructor(elaboration, maker.get);
}


// Stops when the class `base`, a base class of `type` in another module, has a
// constructor that is not public: the one that D makes for `type` can be a call
// of a constructor that its module has no access to.
private void stopAtHiddenConstructor(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in Type base,
) {
    import snakebite.frontends.rules.aggregates: constructors;

    const scope_ = elaboration.scopeOfMembers(base);
    if (elaboration.declaredType(type).module_ == scope_.module_)
        return;
    foreach (each; constructors(elaboration, base)) {
        const record = scope_.template_(each);
        final switch (record.attributes.visibility.kind) with (Visibility.Kind) {
            case public_, protected_:
                break;
            case private_, package_, namedPackage:
                scope_.notImplemented(
                    record.calledWith,
                    "a constructor that is not public, for another module",
                );
        }
    }
}


// Stops when the class `type`, whose fields are known and whose text has no
// constructor, leaves a field with no value that must have one.
// `hasConstructor` says if D makes a constructor for the class. With none, D
// lets a `const` field have the initial value of its type.
private void checkFieldsLeft(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
    in bool hasConstructor,
) {
    import snakebite.frontends.rules.aggregates: canBeAbsent, needsConstructor;
    import snakebite.frontends.rules.constructors: fieldWithNoValue;
    import snakebite.frontends.rules.layouts: aggregateIn;

    foreach (index; elaboration.aggregateOf(type).indices) {
        const inner =
            aggregateIn(elaboration, elaboration.field(index).type);
        const hasContext = inner !is null && inner.hasContext;
        const isLeft = hasConstructor
            ? hasContext || needsConstructor(elaboration, type, index)
            : !canBeAbsent(elaboration, type, index);
        if (isLeft)
            elaboration.notImplementedAt(type, fieldWithNoValue);
    }
}


// The class nearest to `type`, itself or a base, that declares a constructor,
// or null.
package Nullable!Type classWithConstructor(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.aggregates: declares;

    enum name = Identifiers.WellKnown.__ctor_;
    return elaboration
        .firstOfClasses!(each => declares(elaboration, each, name))(type);
}


// Whether a constructor of the class `type` takes a call with no arguments.
private bool hasSimpleConstructor(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    import snakebite.frontends.rules.aggregates: constructors;
    import snakebite.frontends.syntax.representation:
        ParameterParts, Qualifiers;

    const scope_ = elaboration.scopeOfMembers(type);
    bool isFound;
    // Each one counts: dmd chooses from all of them, also from those with
    // `@disable`.
    foreach (each; constructors(elaboration, type)) {
        const record = scope_.template_(each);
        const node = record.calledWith;
        const hasNone = record.numCalledWith == 0
            || !scope_.isAbsent(scope_.parts!ParameterParts(node).default_);
        const isPlain = !record.attributes.isDisabled
            && record.attributes.qualifiers == Qualifiers.none;
        if (record.form != Template.Form.function_ || (hasNone && !isPlain)
                || record.extraArguments != Template.ExtraArguments.none)
            scope_.notImplemented(
                node,
                "this constructor of a base class with no arguments",
            );
        if (isFound && hasNone)
            scope_.notImplemented(
                node,
                "two constructors of a base class that take no arguments",
            );
        isFound = isFound || hasNone;
    }
    return isFound;
}
