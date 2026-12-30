module snakebite.frontends.rules.mangling;


private:


import snakebite.ffi.argumentplan: Linkage;
import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.functions: DeclaredFunction;
import snakebite.frontends.rules.meanings: InstanceIndex, Meaning;
import snakebite.frontends.rules.symbols: ownSymbolOf;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.rules.variables: DeclaredVariable;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers:
    IdentifierNumber, MemberSlot, NodeIndex;
import snakebite.frontends.syntax.representation:
    BasicType, FunctionAttributes, ParameterStorage, Qualifiers, Safety,
    Template, TemplateName;
import std.typecons: Nullable;


// The linker symbol of `function_`, as dmd makes it. The body of a function
// whose attributes D infers was read. The text is there only until the rules
// write another symbol.
package(snakebite.frontends) const(char)[] symbolOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in DeclaredFunction function_,
) {
    import snakebite.language.call.druntimehook: mainSymbol;

    // `auto`: it writes the symbol.
    auto writer = start(elaboration);
    const own = ownSymbolOf(elaboration, function_);
    if (!own.isNone)
        return elaboration.spellingOf(own);
    const template_ = &elaboration.templateOf(function_.instance);
    const isInModule = elaboration.instance(function_.instance).outer.isNone
        && template_.form == Template.Form.function_;
    if (isInModule) {
        const scope_ = elaboration.scopeOf(function_.instance);
        const name = scope_.identifierOf(template_.name);
        if (name == Identifiers.WellKnown.main_)
            return mainSymbol;
    }
    writer.put("_D");
    writer.functionName(function_.instance);
    writer.functionType(function_, FunctionRole.own);
    return writer.text;
}


// The linker symbol of `variable`, as dmd makes it. The text is there only
// until the rules write another symbol.
package(snakebite.frontends) const(char)[] symbolOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in DeclaredVariable variable,
) {
    const own = ownSymbolOf(elaboration, variable);
    if (!own.isNone)
        return elaboration.spellingOf(own);
    // `auto`: it writes the symbol.
    auto writer = start(elaboration);
    writer.put("_D");
    const scope_ = elaboration.scopeOf(variable);
    writer.around(variable.instance, scope_);
    writer.localParent(
        variable.instance,
        scope_,
        variable.node,
        variable.name,
    );
    writer.identifier(variable.name);
    writer.type(variable.type, Qualifiers.none);
    return writer.text;
}


// The mangled `type`. The text is there only until the rules write a symbol.
package const(char)[] mangledType(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    // `auto`: it writes the type.
    auto writer = start(elaboration);
    writer.type(type, Qualifiers.none);
    return writer.text;
}


// The linker symbol of the `TypeInfo` of `type`, as dmd makes it. The text is
// there only until the rules write another symbol.
package const(char)[] typeInfoSymbol(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    const name = "TypeInfo_" ~ mangledType(elaboration, type);
    // `auto`: it writes the symbol.
    auto symbol = start(elaboration);
    symbol.put("_D");
    symbol.putCounted(name);
    symbol.put("6__initZ");
    return symbol.text;
}


// `a.mangleof` at `node`, where `meaning` is what `a` means: a type, a function
// or a symbol. Null when that is not valid.
package const(char)[] mangledMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning meaning,
) {
    import snakebite.frontends.rules.requests: plainFunction;

    if (meaning.isType) {
        // `auto`: it writes the text.
        auto writer = start(elaboration);
        writer.type(meaning.type, Qualifiers.none);
        return writer.text;
    }
    if (meaning.isFunction)
        return mangledFunction(elaboration, scope_, node, meaning);
    const symbol = elaboration.symbolOf(meaning);
    const declared = elaboration.scopeOf(symbol.module_);
    const template_ = &declared.template_(symbol.template_);
    const isOnly = symbol.isAlone || template_.nextOverload.isNone;
    if (template_.form == Template.Form.function_ && isOnly) {
        const function_ = plainFunction(
            elaboration,
            declared,
            template_.calledWith,
            symbol,
            symbol.template_,
        );
        return mangledFunction(elaboration, scope_, node, function_);
    }
    // dmd gives only the name of what is not one thing.
    // `auto`: it writes the text.
    auto writer = start(elaboration);
    writer.around(symbol.instance, declared);
    const name = declared.identifierOf(template_.name);
    writer.localParent(symbol.instance, declared, template_.nameNode, name);
    writer.identifier(name);
    return writer.text;
}


// The linker symbol of the class information of the class `type`.
package const(char)[] classInfoSymbol(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    // `auto`: it writes the symbol.
    auto writer = start(elaboration);
    writer.put("_D");
    writer.declaredName(type);
    writer.put("7__ClassZ");
    return writer.text;
}


// The name of the module of `scope_` as each symbol in it has it.
package const(char)[] mangledModuleName(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
) {
    // `auto`: it writes the text.
    auto writer = start(elaboration);
    writer.around(InstanceIndex.init, scope_);
    return writer.text;
}


// Whether `function_` is a constructor, which gives the value that it made as a
// function that returns `ref` does.
package bool isConstructor(Lookup)(
    ref Elaboration!Lookup elaboration,
    in DeclaredFunction function_,
) {
    import snakebite.frontends.rules.constructors: isConstructor;

    return function_.hasThis && isConstructor(
        elaboration.scopeOf(function_.instance),
        elaboration.instance(function_.instance).template_,
    );
}


private const(char)[] mangledFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Meaning function_,
) {
    import snakebite.frontends.rules.definitions: isInTemplate;
    import snakebite.frontends.rules.functions:
        canBeReplaced, demandInherited, isInferred, readNow;

    if (!function_.isFunction)
        return null;
    const index = function_.function_;
    if (elaboration.functionAt(index).hasObject)
        demandInherited(elaboration, index);
    const instance = elaboration.functionAt(index).instance;
    if (needsCall(elaboration, instance))
        scope_.notImplemented(
            node,
            "the symbol of a template that only a call makes a function of",
        );
    if (isInferred(elaboration, index)) {
        if (!readNow(elaboration, index))
            return null;
    } else if (isInTemplate(elaboration, instance)
            && !canBeReplaced(elaboration, instance))
        scope_.notImplemented(
            node,
            "the symbol of a function in an instance of a template",
        );
    return symbolOf(elaboration, elaboration.functionAt(index));
}


// Whether dmd can make no function of the function template of `instance`
// before a call: the arguments of the call can add to those of the template, or
// choose another template (`needsTypeInference` in `expressionsem.d`). The
// symbol is then that of the template with its arguments.
private bool needsCall(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    import std.algorithm.searching: any;

    const template_ = &elaboration.templateOf(instance);
    if (template_.form != Template.Form.functionTemplate)
        return false;
    const scope_ = elaboration.scopeOf(instance);
    const made = elaboration.instance(instance);
    const set = elaboration.symbolOf(made.symbol);
    const isOnly = set.template_ == made.template_
        && (set.isAlone || template_.nextOverload.isNone);
    return !isOnly || template_.isVariadic || scope_
        .calledWith(made.template_)
        .any!(node => scope_.node(node).passedAs.isAuto);
}


private Mangler!Lookup start(Lookup)(ref Elaboration!Lookup elaboration) {
    elaboration.mangledName.clear;
    return Mangler!Lookup(&elaboration);
}


// Whether the symbol of a function of a module is its name.
package(snakebite.frontends) bool hasPlainSymbol(in Linkage linkage)
    @safe @nogc nothrow pure
{
    final switch (linkage) with (Linkage) {
        case default_, d:
            return false;
        // The parser has no `extern(C++)`.
        case c, cpp, windows, objc, system:
            return true;
    }
}


// Whether `Mangler.functionType` writes a function's own symbol or the
// function as an enclosing parent of a local symbol.
private enum FunctionRole {
    own,
    parent,
}


// Writes the parts of a symbol to `Elaboration.mangledName`. The specification
// of D has the grammar.
private struct Mangler(Lookup) {
    private Elaboration!Lookup* _elaboration;

    private ref auto output() {
        return _elaboration.mangledName;
    }

    alias output this;

    // The name of the function `instance`, with what is around it.
    private void functionName(in InstanceIndex instance) {
        const template_ = &_elaboration.templateOf(instance);
        const outer = _elaboration.instance(instance).outer;
        const scope_ = _elaboration.scopeOf(instance);
        around(outer, scope_);
        const name = scope_.identifierOf(template_.name);
        if (template_.form != Template.Form.function_)
            templateInstance(instance);
        localParent(outer, scope_, template_.nameNode, name);
        identifier(scope_, instance);
    }

    // DMD counts earlier declarations of the same name in this function
    // so that declarations in different blocks have distinct linker names.
    private void localParent(
        InstanceIndex outer,
        in Scope scope_,
        in NodeIndex node,
        in IdentifierNumber name,
    ) {
        import std.conv: toChars;
        import std.range.primitives: walkLength;

        uint numEarlier;
        for (; !outer.isNone; outer = _elaboration.instance(outer).outer) {
            const template_ = _elaboration.templateOf(outer);
            if (!template_.isFunction)
                break;
            const own = _elaboration.scopeOf(outer);
            const index = _elaboration.instance(outer).template_;
            const position = own.placeIn(index, scope_.positionOf(node));
            foreach (each; own.namesOf(index)) {
                const canPrecede = each.isMixin
                    ? each.start < position
                    : each.identifier == name
                        && (each.end <= position || each.last > each.end);
                if (!canPrecede
                        || _elaboration.meaningIn(own, each.slot)
                            == Meaning.unset)
                    continue;
                if (each.isMixin || each.last > each.end
                        || each.kind == TemplateName.Kind.conditional
                        || each.kind == TemplateName.Kind.loopVariable)
                    scope_.notImplemented(
                        node,
                        "the number of declarations with one name in a function",
                    );
                if (each.kind == TemplateName.Kind.numbered
                        || each.kind == TemplateName.Kind.variable)
                    ++numEarlier;
            }
            if (!template_.isMixedText)
                break;
        }
        if (numEarlier == 0)
            return;
        enum prefix = "__S";
        putNumber(prefix.length + numEarlier.toChars.walkLength);
        put(prefix);
        putNumber(numEarlier);
    }

    // The names of `instance` and of what is around it, or the name of the
    // module of `scope_` when it is none.
    private void around(in InstanceIndex instance, in Scope scope_) {
        import snakebite.failure.report: internalFailure;

        if (instance.isNone) {
            foreach (part; _elaboration.nameOf(scope_.module_))
                identifier(part);
            return;
        }
        const outer = _elaboration.instance(instance).outer;
        final switch (_elaboration.templateOf(instance).form)
                with (Template.Form) {
            case members, classMembers:
                const type = _elaboration.instance(instance).result.type;
                aroundDeclared(type);
                return declaredIdentifier(type);
            case function_, functionTemplate:
                functionName(instance);
                return functionType(
                    functionOf(instance, scope_),
                    FunctionRole.parent,
                );
            // For D, what the text declares is directly in what is around it.
            case mixedStatements, mixedDeclarations:
                return around(outer, scope_);
            case mixinTemplate:
                scope_.notImplementedAt(
                    /*position*/ 0,
                    "the symbol of something in a mixin of a template",
                );
            case block, struct_, union_, class_, interface_, constant, alias_:
                around(outer, scope_);
                return templateInstance(instance);
            case literal:
                scope_.notImplementedAt(
                    /*position*/ 0,
                    "the symbol of something in a function literal",
                );
        }
    }

    private DeclaredFunction functionOf(
        in InstanceIndex instance,
        in Scope scope_,
    ) {
        const meaning = _elaboration.instance(instance).result;
        if (!meaning.isFunction)
            scope_.notImplementedAt(
                /*position*/ 0,
                "the symbol of something in a function that is not complete",
            );
        return _elaboration.functionAt(meaning.function_);
    }

    private void identifier(in Scope scope_, in InstanceIndex instance) {
        const name = _elaboration.templateOf(instance).name;
        identifier(scope_.identifierOf(name));
    }

    private void identifier(
        in imported!"snakebite.frontends.syntax.numbers"
            .IdentifierNumber number,
    ) {
        if (!output.refersBackTo(number))
            output.putCounted(_elaboration.spellingOf(number));
    }

    // The name of the enum or the type with members `type`, with what is
    // around it, for a use of the type.
    private void declaredName(in Type type) {
        if (!hasReservedClassName(type))
            aroundDeclared(type);
        declaredIdentifier(type);
    }

    // Whether `type` is a class whose name dmd keeps for itself. A symbol of
    // something in the class has the module all the same.
    private bool hasReservedClassName(in Type type) {
        import snakebite.frontends.rules.typenames: nameOfDeclared;
        import snakebite.frontends.rules.typetable: isClassOrInterface;

        if (!_elaboration.kindOf(type).isClassOrInterface)
            return false;
        const declared = _elaboration.declaredType(type);
        const name = nameOfDeclared(*_elaboration, type);
        const isInObject = declared.instance.isNone
            && declared.module_ == _elaboration.objectModule;
        return isReservedName(_elaboration.spellingOf(name), isInObject);
    }

    // The names of what is around the declaration of `type`.
    private void aroundDeclared(in Type type) {
        import snakebite.frontends.rules.typenames: nameOfDeclared;

        const declared = _elaboration.declaredType(type);
        const scope_ = _elaboration.scopeOfDeclared(type);
        around(declared.instance, scope_);
        localParent(
            declared.instance,
            scope_,
            declared.node,
            nameOfDeclared(*_elaboration, type),
        );
    }

    private void declaredIdentifier(in Type type) {
        import snakebite.frontends.rules.typenames: nameOfDeclared;

        identifier(nameOfDeclared(*_elaboration, type));
    }

    // `__T`, the name of the template and the arguments of `instance`.
    private void templateInstance(in InstanceIndex instance) {
        import snakebite.frontends.syntax.representation:
            TemplateParameterParts;

        const scope_ = _elaboration.scopeOf(instance);
        const index = _elaboration.instance(instance).template_;
        output.put("__T");
        identifier(scope_, instance);
        uint numDone;
        foreach (node; scope_.parametersOf(index)) {
            const parts = scope_.parts!TemplateParameterParts(node);
            if (!scope_.isAbsent(parts.specialisation))
                scope_.notImplemented(
                    node,
                    "the symbol of an instance of a specialised template",
                );
            const slot = MemberSlot(numDone++);
            const meaning = _elaboration.meaningIn(scope_, slot);
            checkDefault(scope_, node, meaning);
            argument(scope_, node, meaning);
        }
        output.put('Z');
    }

    // Stops when `meaning`, the argument for the `alias` parameter at `node`,
    // is also its default argument. `a!b` and `a!()` are then one instance. For
    // its symbol, dmd takes the type or the value of `b`, or the declaration
    // `b`, as the first of them that it reads says.
    private void checkDefault(
        in Scope scope_,
        in NodeIndex node,
        in Meaning meaning,
    ) {
        import snakebite.frontends.rules.arguments: defaultMeaning;
        import snakebite.frontends.syntax.representation:
            ParameterUse, TemplateParameterParts;

        const default_ = scope_.parts!TemplateParameterParts(node).default_;
        if (scope_.node(node).parameterUse.kind != ParameterUse.Kind.alias_
                || scope_.isAbsent(default_))
            return;
        if (defaultMeaning(*_elaboration, scope_, node) == meaning)
            scope_.notImplemented(
                default_,
                "the symbol of a template with this default argument",
            );
    }

    // The argument `meaning` for the parameter of a template at `node`.
    private void argument(
        in Scope scope_,
        in NodeIndex node,
        in Meaning meaning,
    ) {
        if (meaning.isType) {
            output.put('T');
            return type(meaning.type, Qualifiers.none);
        }
        if (meaning.isSequence) {
            // Not one slice of the items: an argument can add a sequence,
            // which moves them.
            foreach (i; 0 .. _elaboration.itemsOf(meaning).length)
                argument(scope_, node, _elaboration.itemsOf(meaning)[i]);
            return;
        }
        if (!meaning.isValue)
            scope_.notImplemented(
                node,
                "the symbol of a template with this argument",
            );
        const value = _elaboration.valueOf(meaning);
        output.put('V');
        type(value.type, Qualifiers.none);
        this.value(scope_, node, value);
    }

    private void value(
        in Scope scope_,
        in NodeIndex node,
        in imported!"snakebite.frontends.rules.meanings".TypedValue value,
    ) {
        import snakebite.frontends.rules.meanings: textOfBits;
        import snakebite.frontends.syntax.representation: isIntegerOrVoid;

        const plain = _elaboration.valuesOf(value.type);
        if (plain.isAny(BasicType.null_))
            return output.put('n');
        if (plain.isBasic && plain.basic.isIntegerOrVoid) {
            const isNegative = cast(long) value.bits < 0;
            output.put(isNegative ? 'N' : 'i');
            return output.putNumber(isNegative ? -value.bits : value.bits);
        }
        const isString = _elaboration.kindOf(plain)
                == TypeTable.Kind.dynamicArray
            && _elaboration.nextOf(plain).isAny(BasicType.char_)
            && !textOfBits(value.bits).isNone;
        if (!isString)
            scope_.notImplemented(
                node,
                "the symbol of a template with this value",
            );
        const text = _elaboration.textAt(textOfBits(value.bits));
        output.put('a');
        output.putNumber(text.length);
        output.put('_');
        foreach (c; text) {
            enum digits = "0123456789abcdef";
            enum numBits = 4;

            output.put(digits[c >> numBits]);
            output.put(digits[c & (1 << numBits) - 1]);
        }
    }

    // The type of the function, and first whether it gets the address of
    // something as a hidden argument.
    private void functionType(
        in DeclaredFunction function_,
        in FunctionRole role,
    ) {
        import snakebite.frontends.rules.functions: attributesOf;

        const isOwn = role == FunctionRole.own;
        const template_ = &_elaboration.templateOf(function_.instance);
        const scope_ = _elaboration.scopeOf(function_.instance);
        // As a parent of a local symbol, dmd mangles `originalType`: only the
        // attributes written on the declaration here; `declaredFindings` adds
        // enclosing purity in `functionAttributes`.
        const attributes = isOwn
            ? attributesOf(*_elaboration, function_)
            : template_.attributes;
        if (function_.hasFirstWord)
            output.put('M');
        qualifiers(attributes.qualifiers);
        output.put(letterOf(attributes.linkage));
        const givesThis = isConstructor(*_elaboration, function_);
        const result = givesThis
            ? Nullable!Type(_elaboration.qualified(
                _elaboration.thisParameterOf(function_).type,
                Qualifiers.none,
            ))
            : function_.findings.returnType;
        const returnsRef = function_.returnsPlace
            || (givesThis && _elaboration.thisParameterOf(function_).isRef);
        functionAttributes(
            function_,
            attributes,
            result,
            returnsRef,
            role,
        );

        // `this` has no node in the text.
        const parameters =
            _elaboration.parametersOf(function_)[function_.hasThis .. $];
        const isTyped =
            template_.extraArguments == Template.ExtraArguments.typed;
        const lastIndex = parameters.length - 1;
        foreach (i, parameter; parameters) {
            // `auto`: it loses what D does not count.
            auto storage = scope_.storageOf(parameter.node);
            const isLast = i == lastIndex;
            const isOnStack = isTyped && isLast
                && _elaboration.kindOf(parameter.type)
                    == TypeTable.Kind.dynamicArray;
            if (isOnStack && !storage.isScope)
                storage.isReturn = false;
            const losesReturn = !parameter.isRef && !returnsRef
                && !result.isNull && !result.get.isAny(BasicType.void_)
                && !hasPointers(result.get);
            if (losesReturn && storage.isReturn) {
                // dmd drops `return` on a parameter only after it infers the
                // return type of an `auto` function, so types merged inside
                // the body keep `Nk` in their cached `.deco` while symbols
                // mangled after inference drop it.
                if (!isOwn && scope_.isAbsent(template_.type))
                    scope_.notImplemented(
                        parameter.node,
                        "the symbol of something in an `auto` function with a "
                            ~ "`return` parameter",
                    );
                storage.isReturn = false;
            }
            storageOf(storage, parameter.isRef);
            type(
                parameter.type,
                storage.isIn ? Qualifiers.const_ : Qualifiers.none,
            );
        }
        output.put(endOf(template_.extraArguments));
        if (isOwn)
            type(result.get, Qualifiers.none);
    }

    private void functionAttributes(
        in DeclaredFunction function_,
        in FunctionAttributes attributes,
        in Nullable!Type result,
        in bool returnsRef,
        in FunctionRole role,
    ) {
        import snakebite.frontends.rules.functions:
            certainFindings, declaredFindings, Finding;

        const isOwn = role == FunctionRole.own;
        const findings = isOwn
            ? certainFindings(*_elaboration, function_)
            : declaredFindings(function_, attributes);
        if (findings.pure_ == Finding.kept)
            output.put("Na");
        if (findings.nothrow_ == Finding.kept)
            output.put("Nb");
        if (returnsRef)
            output.put("Nc");
        if (attributes.isProperty)
            output.put("Nd");
        if (findings.nogc == Finding.kept)
            output.put("Ni");
        // `scope` says nothing of a value that refers to nothing. A destructor
        // of a class has it with no word in the source (`DtorDeclaration` in
        // `dsymbolsem.d` of dmd).
        const isScope = isClassDestructor(function_)
            || (attributes.isScope && (!function_.hasThis
                || hasPointers(_elaboration.thisParameterOf(function_).type)));
        // As a parent of a local symbol, dmd keeps `return scope` (`NjNl`) on
        // `originalType` even when `this` has no pointers.
        const isReturnScope = attributes.isReturnScope
            && (!isOwn || isScope || !function_.hasThis);
        const keepsReturn = !isOwn || returnsRef
            || hasPointers(result.get);
        const isReturn = attributes.isReturn && keepsReturn
            && (isReturnScope || !attributes.isReturnScope);
        if (isReturnScope)
            output.put("NjNl");
        else {
            if (isScope)
                output.put("Nl");
            if (isReturn)
                output.put("Nj");
        }
        if (attributes.isLive)
            output.put("Nm");
        if (attributes.safety == Safety.trusted)
            output.put("Ne");
        else if (findings.safe == Finding.kept)
            output.put("Nf");
    }

    private bool isClassDestructor(in DeclaredFunction function_) {
        const instance = function_.instance;
        const name = _elaboration.templateOf(instance).name;
        const isDestructor = !name.isNone
            && _elaboration.scopeOf(instance).identifierOf(name)
                == Identifiers.WellKnown.__dtor_;
        return function_.hasObject && isDestructor;
    }

    private void storageOf(in ParameterStorage storage, in bool isRef) {
        const letter = storage.isOut ? 'J' : 'K';
        // `return scope` of a value that has an address is of the value.
        const isReturnFirst = !isRef || storage.isReturnScope
            || !storage.isScope;
        if (storage.isReturn && isReturnFirst)
            output.put("Nk");
        if (storage.isScope)
            output.put('M');
        if (storage.isReturn && !isReturnFirst)
            output.put("Nk");
        if (storage.isIn)
            output.put('I');
        if (isRef)
            output.put(letter);
        if (storage.isLazy)
            output.put('L');
    }

    // Writes `type`, which is in something that has the qualifiers `outer`.
    private void type(in Type type, in Qualifiers outer) {
        const own = type.qualifiers;
        if (own != outer)
            qualifiers(own);
        if (type.isBasic && hasShortName(type.basic))
            return output.put(letterOf(type.basic));
        if (output.refersBackTo(type))
            return;
        final switch (_elaboration.kindOf(type)) with (TypeTable.Kind) {
            case basic:
                return output.put(type.isAny(BasicType.null_) ? "n" : "Nn");
            case pointer:
                output.put('P');
                return this.type(_elaboration.nextOf(type), own);
            case delegate_:
                output.put('D');
                return this.type(_elaboration.nextOf(type), own);
            case dynamicArray:
                output.put('A');
                return this.type(_elaboration.nextOf(type), own);
            case staticArray:
                output.put('G');
                output.putNumber(_elaboration.lengthOf(type));
                return this.type(_elaboration.nextOf(type), own);
            case associativeArray:
                output.put('H');
                this.type(_elaboration.keyOf(type), Qualifiers.none);
                return this.type(_elaboration.nextOf(type), own);
            case enum_:
                output.put('E');
                return declaredName(type);
            case struct_, union_:
                output.put('S');
                return declaredName(type);
            case class_, interface_:
                output.put('C');
                return declaredName(type);
            case function_:
                return functionType(type);
            case functionLiteral, parameter, placeholder:
                _elaboration.scopeOfDeclared(type).notImplementedAt(
                    /*position*/ 0,
                    "the symbol of something with this type",
                );
        }
    }

    // Writes the type of a function that a pointer points to.
    private void functionType(in Type type) {
        const use = _elaboration.useOf(type);
        output.put(letterOf(use.linkage));
        if (use.isPure)
            output.put("Na");
        if (use.isNothrow)
            output.put("Nb");
        if (use.isRef)
            output.put("Nc");
        if (use.isNogc)
            output.put("Ni");
        if (use.safety == Safety.trusted)
            output.put("Ne");
        else if (use.safety == Safety.safe)
            output.put("Nf");
        foreach (parameter; _elaboration.parameterTypes(type)) {
            const storage = parameter.passing.storage;
            storageOf(storage, parameter.passing.isRef);
            this.type(
                parameter.type,
                storage.isIn ? Qualifiers.const_ : Qualifiers.none,
            );
        }
        output.put(endOf(use.extraArguments));
        this.type(_elaboration.nextOf(type), Qualifiers.none);
    }

    private void qualifiers(in Qualifiers qualifiers) {
        if (qualifiers & Qualifiers.immutable_)
            return output.put('y');
        if (qualifiers & Qualifiers.shared_)
            output.put('O');
        if (qualifiers & Qualifiers.inout_)
            output.put("Ng");
        if (qualifiers & Qualifiers.const_)
            output.put('x');
    }

    // Whether a value of `type` can refer to something.
    private bool hasPointers(in Type type) {
        import snakebite.frontends.rules.layouts: hasPointers;

        return hasPointers(*_elaboration, type);
    }
}


// Whether the linker symbol of the class or the interface `name` has no name of
// a module in it: dmd keeps these names for itself (`dmangle`). `isInObject`
// says whether the module `object` declares it.
private bool isReservedName(in char[] name, in bool isInObject) @safe pure {
    import snakebite.language.call.druntimehook:
        exceptionName, ObjectMember, typeInfoName;
    import std.algorithm.searching: startsWith;
    import std.conv: text;

    enum objectName = ObjectMember.Object.text;
    return name == typeInfoName || name.startsWith(typeInfoName ~ "_")
        || (isInObject && (name == objectName || name == exceptionName));
}


private bool hasShortName(in BasicType type) @safe @nogc nothrow pure {
    return type != BasicType.null_ && type != BasicType.noreturn_;
}


private char letterOf(in BasicType type) @safe @nogc nothrow pure {
    import snakebite.failure.report: internalFailure;

    final switch (type) with (BasicType) {
        case void_: return 'v';
        case bool_: return 'b';
        case byte_: return 'g';
        case ubyte_: return 'h';
        case short_: return 's';
        case ushort_: return 't';
        case int_: return 'i';
        case uint_: return 'k';
        case long_: return 'l';
        case ulong_: return 'm';
        case char_: return 'a';
        case wchar_: return 'u';
        case dchar_: return 'w';
        case float_: return 'f';
        case double_: return 'd';
        case real_: return 'e';
        case ifloat_: return 'o';
        case idouble_: return 'p';
        case ireal_: return 'j';
        case cfloat_: return 'q';
        case cdouble_: return 'r';
        case creal_: return 'c';
        case null_, noreturn_:
            internalFailure("this basic type has no letter of its own");
    }
}


private char letterOf(in Linkage linkage) @safe @nogc nothrow pure {
    final switch (linkage) with (Linkage) {
        case default_, d:
            return 'F';
        // `extern(System)` is `extern(C)` here.
        case c, system:
            return 'U';
        case windows:
            return 'W';
        case cpp:
            return 'R';
        case objc:
            return 'Y';
    }
}


// What ends the parameters of a function.
private char endOf(in Template.ExtraArguments extraArguments)
    @safe @nogc nothrow pure
{
    final switch (extraArguments) with (Template.ExtraArguments) {
        case none: return 'Z';
        case untyped: return 'Y';
        case typed: return 'X';
    }
}
