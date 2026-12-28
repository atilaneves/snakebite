module snakebite.project.imagesource;


private:


import std.typecons: Flag, No, Yes;


// What the root code of a program needs of the dependency image.
public struct ImageNeeds {
    import snakebite.image.linkedsymbols: LinkedSymbol;
    import snakebite.image.rootexports: RootExport;

    // As in `ImageSource`.
    public string declarations;
    public const(LinkedSymbol)[] linkedSymbols;
    public const(RootExport)[] rootExports;
}


// What `program` needs of the image. The linked symbols are found only with
// `Yes.withLinkedSymbols`, for a project whose linker arguments can decide what
// a symbol means. The declarations are those of the image source of `program`
// (`ImageSource`), or empty when the program needs no native template instance. The part of the
// registry of the image source is one of them
// (`DependencyImage.registryPartName`).
//
// Takes the frontend lock: a parse on another thread appends template
// instances to the member list of a root module it does not own, and that
// must not happen while this walk iterates the list.
public ImageNeeds imageNeeds(
    imported!"snakebite.program".Program program,
    in Flag!"withLinkedSymbols" withLinkedSymbols,
    in Flag!"withRootExports" withRootExports = No.withRootExports,
) {
    import snakebite.frontend.compiler: withCompilerLock;

    ImageNeeds needs;
    withCompilerLock({
        scope collector = new Collector(program, withLinkedSymbols);
        foreach (module_; program.rootModules)
            module_.accept(collector);
        needs = ImageNeeds(collector.source, collector.linkedSymbols,
            withRootExports ? rootExportsOf(program) : null);
    });
    return needs;
}


// The host compiler can make the entry of a function with an ordinary
// parameter list and an exact source signature.
private imported!"snakebite.image.rootexports".RootExport[] rootExportsOf(
    imported!"snakebite.program".Program program,
) {
    import snakebite.frontend.ast: LINK, STC, VarArg;
    import snakebite.frontend.dmd.functions:
        moduleOf, prettyNameOf, typeFunctionOf;
    import snakebite.image.rootexports: RootExport;
    import snakebite.language.definition: Definition;
    import std.algorithm.sorting: sort;
    import std.array: join;
    import std.conv: text;
    import std.string: fromStringz;

    RootExport[] result;
    program.eachLinkableFunction((name, function_) {
        if (program.whereDefined(function_) != Definition.rootOwned
                || function_.isThis !is null || function_ is program.main.func)
            return;
        // The source gives this function the same linkage as its definition.
        const linkage = function_.resolvedLinkage;
        if (linkage != LINK.c && linkage != LINK.d)
            return;
        auto type = typeFunctionOf(function_);
        if (type.parameterList.varargs != VarArg.none)
            return;
        string[] parameters, arguments;
        foreach (index; 0 .. type.parameterList.length) {
            auto parameter = type.parameterList[index];
            const storage = parameter.storageClass;
            // Forwarding a lazy expression needs its original context.
            if (storage & STC.lazy_)
                return;
            const argument = text("argument", index);
            const mode = (storage & STC.ref_) != 0 ? "ref "
                : (storage & STC.out_) != 0 ? "out " : "";
            parameters ~= mode ~ sourceSpelling(parameter.type.toChars.fromStringz)
                ~ " " ~ argument;
            arguments ~= argument;
        }
        const link = linkage == LINK.c ? "extern(C) " : "extern(D) ";
        const returnType = sourceSpelling(type.next.toChars.fromStringz);
        const refResult = type.isRef ? "ref " : "";
        const prefix = text(link, refResult, returnType);
        const parameterList = parameters.join(", ");
        const declaration = text(prefix, " forward(", parameterList, ")");
        const pointer = text(prefix, " function(", parameterList, ")");
        result ~= RootExport(name, function_.moduleOf.prettyNameOf, declaration,
            pointer, arguments.join(", "));
    });
    result.sort!((a, b) => a.symbol < b.symbol);
    return result;
}


// The files that a compile of the image source of `program` can read: the
// imported source files and the text files that their `import(...)` reads. A
// change of one can change the code of a template instance while its name stays
// the same.
//
// Takes the frontend lock for the same reason as `imageNeeds`.
public string[] imageInputs(imported!"snakebite.program".Program program) {
    import std.algorithm.iteration: filter;
    import std.algorithm.sorting: sort;
    import std.array: array;
    import std.file: exists;

    // The compiler makes some modules with no file. The order of the files is
    // part of the identity of an image.
    return importedFilesOf(program, No.withTextsOfRoots)
        .filter!exists
        .array
        .sort
        .release;
}


// The files that, with the root files, decide the image source of `program`:
// `imageInputs`, and the text files that a root module reads.
public string[] importedFiles(imported!"snakebite.program".Program program) {
    return importedFilesOf(program, Yes.withTextsOfRoots);
}


private string[] importedFilesOf(
    imported!"snakebite.program".Program program,
    in Flag!"withTextsOfRoots" withTextsOfRoots,
) {
    import snakebite.frontend.ast: Module;
    import snakebite.frontend.compiler: withCompilerLock;
    import std.string: fromStringz;

    bool[Module] visited;
    bool[string] paths;
    void add(in char[] path) {
        if (path !in paths)
            paths[path.idup] = true;
    }
    void collect(Module module_) {
        if (module_ in visited)
            return;
        visited[module_] = true;
        const isRoot = program.isRootOwned(module_);
        if (!isRoot)
            add(module_.srcfile.toString);
        if (!isRoot || withTextsOfRoots)
            foreach (path; module_.contentImportedFiles)
                add(path.fromStringz);
        foreach (dependency; module_.aimports)
            collect(dependency);
    }
    withCompilerLock({
        foreach (module_; program.rootModules)
            collect(module_);
    });
    return paths.keys;
}


// Named distinctly from `inlineasm.d`'s `InlineAsmCollector` and
// `InlineAsmVersionGate`, and from `DeclarationCollector`
// (`declarationcollector.d`), the shared base this class extends: all are
// plain `extern(C++) class`es with no explicit C++ namespace, so identical
// class names mangle to the identical C++ symbol and the linker keeps only
// one definition - silently routing calls meant for this class into
// another one's vtable instead of a link error.
private extern(C++) class Collector
        : imported!"snakebite.frontend.declarationcollector".DeclarationCollector {
    import snakebite.frontend.declarationcollector: DeclarationCollector;
    alias visit = DeclarationCollector.visit;

    import snakebite.frontend.ast: CallExp, ClassDeclaration, Declaration,
        DelegateExp, Dsymbol, FuncDeclaration, Module, NewExp, SymOffExp,
        TemplateInstance, Type, VarExp;
    import snakebite.image.linkedsymbols: LinkedSymbol;
    import snakebite.language.call.selection: CallSelection;
    import snakebite.program: Program;
    import std.string: fromStringz;
    import std.conv: text;

    private Program _program;
    private bool[FuncDeclaration] _visited;
    private FuncDeclaration _current;
    private FuncDeclaration[][FuncDeclaration] _callees;
    private bool[FuncDeclaration] _needsRoot;
    private bool[FuncDeclaration] _rootTyped;
    private Type[Dsymbol] _opaqueTypes;
    private string _opaqueDeclarations;
    private bool[string] _imports;
    private bool[Module] _modules;
    private struct Reference {
        FuncDeclaration[] functions;
    }
    private Reference[string] _references;

    // What the image compiles for an instance whose root types it names with
    // opaque stand-ins: the template spelling and the stand-in signature.
    private struct Instance {
        string key;
        imported!"snakebite.frontend.ast".TypeFunction type;
    }
    private Instance[FuncDeclaration] _opaque;

    private enum Aggregate: string {
        struct_ = "struct",
        class_ = "class",
        interface_ = "interface",
    }

    private Flag!"withLinkedSymbols" _withLinkedSymbols;
    // The symbols that a reference in the program names, by their names.
    private LinkedSymbol[string] _linkedSymbols;
    // The declarations that `refer` got.
    private bool[Declaration] _referred;
    private CallSelection _selection;

    extern(D) this(
        Program program, in Flag!"withLinkedSymbols" withLinkedSymbols,
    ) {
        _program = program;
        _withLinkedSymbols = withLinkedSymbols;
        _selection.whereDefined = (function_) =>
            _program.whereDefined(function_);
        foreach (module_; program.rootModules) {
            collectModules(module_);
            if (withLinkedSymbols)
                referToImportsOf(module_);
        }
    }

    // The code generator of dmd names only the records of the modules that the
    // analysis says to have one.
    private extern(D) void referToImportsOf(Module module_) {
        import snakebite.frontend.dmd.functions: prettyNameOf;
        import snakebite.frontends.rules.manglednames: moduleRecordSymbol;

        if (_program.checks.betterC)
            return;
        foreach (imported_; module_.aimports)
            if (imported_.needmoduleinfo && !_program.isRootOwned(imported_))
                addSymbol(LinkedSymbol(imported_.prettyNameOf.moduleRecordSymbol));
    }

    private extern(D) LinkedSymbol[] linkedSymbols() {
        import std.algorithm.sorting: sort;
        import std.array: array;

        return _linkedSymbols.values.sort.array;
    }

    private extern(D) void addSymbol(in LinkedSymbol symbol) {
        if (const seen = symbol.name in _linkedSymbols)
            if (*seen <= symbol)
                return;
        _linkedSymbols[symbol.name] = symbol;
    }

    // The code around the visit refers to `declaration`. The symbol is one for
    // the linker when the build compiles that code and another object defines
    // the declaration.
    private extern(D) void refer(Declaration declaration) {
        import snakebite.frontend.dmd.mangle:
            isWeakReference, mangledNameOf, nativeSymbolName;
        import snakebite.frontend.typefacts: isThreadLocalStorage;

        if (!_withLinkedSymbols || declaration in _referred)
            return;
        // A function that the build does not compile can come before one that
        // it does.
        if (_current !is null && !isDefinedByProgram(_current))
            return;
        _referred[declaration] = true;
        if (isDefinedByProgram(declaration))
            return;
        if (auto function_ = declaration.isFuncDeclaration) {
            if (!_selection.replacesCall(function_) && _selection
                        .decisionOf(function_).route == CallSelection.Route.native
                    && !isMain(function_))
                addSymbol(LinkedSymbol(mangledNameOf(function_).idup,
                    /*isThreadLocal*/ false, function_.isWeakReference));
        } else if (auto variable = declaration.isVarDeclaration)
            if (variable.isDataseg)
                addSymbol(LinkedSymbol(nativeSymbolName(variable),
                    variable.isThreadLocalStorage, variable.isWeakReference));
    }

    // The C `main` that the compiler adds declares the `main` of the program
    // under its symbol.
    private extern(D) bool isMain(FuncDeclaration function_) {
        import snakebite.frontend.dmd.mangle: mangledNameOf;

        auto main = _program.main.func; // DMD declarations are mutable.
        return main !is null && mangledNameOf(main) == mangledNameOf(function_);
    }

    private extern(D) void referToClass(ClassDeclaration declaration) {
        import snakebite.language.statics.typeinfo: classInfoSymbol;

        if (_withLinkedSymbols && !isDefinedByProgram(declaration)
                && (_current is null || isDefinedByProgram(_current)))
            addSymbol(LinkedSymbol(classInfoSymbol(declaration)));
    }

    private extern(D) bool isDefinedByProgram(Dsymbol declaration) {
        import snakebite.language.definition: Definition;

        final switch (_program.whereDefined(declaration)) with (Definition) {
            case rootOwned:
            case rootOrElsewhere:
                return true;
            case definedElsewhere:
                return false;
        }
    }

    private extern(D) void collectModules(Module module_) {
        if (module_ in _modules)
            return;
        _modules[module_] = true;
        foreach (dependency; module_.aimports)
            collectModules(dependency);
    }

    // Address references retain unambiguous instances. Calls in unused anchor
    // bodies select ambiguous overloads through their argument types. Aliasing
    // one template overload can change recursive lookup inside its body in LDC.
    // Both forms emit the original symbols that the backends call through FFI.
    // Inaccessible instances keep the normal guest fallback.
    private extern(D) string source() {
        if (!_references.length)
            return "";
        import std.algorithm: sort;
        import std.array: array;
        import snakebite.image.dependency: DependencyImage;
        import snakebite.frontend.dmd.mangle: completeFunctionType, mangledNameOf;
        foreach (key; _references.keys.sort)
            foreach (function_; _references[key].functions)
                if (function_ in _rootTyped && function_ !in _needsRoot
                        && !opaqueInstance(function_))
                    _needsRoot[function_] = true;
        // A dependency template can import a root module internally, even
        // when its template arguments contain no root-owned declarations.
        // Propagate through cycles before deciding which bodies can be linked.
        bool changed = true;
        while (changed) {
            changed = false;
            foreach (caller, callees; _callees) {
                if (caller in _needsRoot)
                    continue;
                foreach (callee; callees) {
                    if (_program.isRootOwned(callee) || callee in _needsRoot) {
                        _needsRoot[caller] = true;
                        changed = true;
                        break;
                    }
                }
            }
        }
        string result;
        foreach (name; _imports.keys.sort)
            result ~= "import " ~ name ~ ";\n";
        result ~= _opaqueDeclarations;
        string registry = "void* " ~ DependencyImage.registryPartName
            ~ "(const(char)[] name) {\n";
        foreach (i, guestKey; _references.keys.sort.array) {
            auto reference = _references[guestKey]; // Function identities are mutable AST nodes.
            import std.algorithm: canFind;
            if (reference.functions.canFind!(function_ => function_ in _needsRoot))
                continue;
            const key = reference.functions[0] in _opaque
                ? _opaque[reference.functions[0]].key : guestKey;
            // `addressGuard` below prints each function's own declared
            // signature (its pointer type's `toChars`), so its type must
            // already be complete the same way `mangledNameOf` needs it -
            // forced here, once, for every use in this reference's own
            // `guard`/`registry`/`result` text.
            foreach (function_; reference.functions)
                completeFunctionType(function_);
            // Diagnostic type spellings are not always valid D expressions.
            // Parse each candidate inside the guarded mixin so an inaccessible
            // instance can keep its normal guest fallback.
            const guard = addressGuard(reference, key);
            result ~= text("static if (", guard, ") {\n",
                "    export __gshared auto retained", i, " = mixin(q{&", key, "});\n",
                "} else {\n");
            registry ~= text("    static if (", guard,
                ") { static if (!is(typeof(mixin(q{&", key,
                "})) == delegate)) {\n");
            // An eponymous template's .mangleof can name its template
            // instance rather than the function returned by its address.
            foreach (function_; reference.functions)
                registry ~= text("if (name == q{",
                    mangledNameOf(function_),
                    "}) return cast(void*) mixin(q{&", key, "});\n");
            registry ~= "}\n} else {\n";
            foreach (j, function_; reference.functions) {
                registry ~= overloadRegistry(function_, key);
                const anchor = overloadAnchor(function_, key, text("retained", i, "_", j));
                if (!anchor.length)
                    continue;
                result ~= text("static if (__traits(compiles, { mixin(q{", anchor,
                    "}); })) mixin(q{export ", anchor, "});\n");
            }
            registry ~= "}\n";
            result ~= "}\n";
        }
        registry ~= "    return null;\n}\n";
        result ~= registry;
        return result;
    }

    // The signature that the image source spells: the stand-in one for an
    // instance that the image compiles over opaque types.
    private extern(D) imported!"snakebite.frontend.ast".TypeFunction signatureOf(
        FuncDeclaration function_,
    ) {
        if (auto instance = function_ in _opaque)
            return instance.type;
        return function_.type.isTypeFunction; // DMD printers use mutable types.
    }

    // dmd can home another program's instances on a root module. Their
    // types are not dependencies of the program being compiled into an image.
    private extern(D) bool isRootSymbol(Dsymbol symbol) {
        auto module_ = symbol.getModule; // DMD symbol queries are mutable.
        return module_ !is null
            && (_program.isRootOwned(module_) || module_ !in _modules);
    }

    private extern(D) bool mentionsRoot(Type type) {
        bool[Type] visited;
        return eachTemplateArgumentSymbol(type, visited, &isRootSymbol);
    }

    // The image holds only instances that no backend can execute, so such an
    // instance needs the native one even when a template argument is a root
    // type, which the image source cannot name. For such an instance the
    // image compiles the template over stand-ins whenever it
    // handles a root type only as a pointer, a class reference or an enum
    // value: an opaque aggregate for a pointee or a class, and the base type
    // for an enum. Any other instance keeps its guest body: a template
    // decides at compile time from its type argument, and a stand-in answers
    // differently. Returns false when the instance needs the root type itself.
    private extern(D) bool opaqueInstance(FuncDeclaration function_) {
        import snakebite.frontend.ast: isType, Parameter, ParameterList,
            TypeFunction;
        import snakebite.frontend.compiler: inFrontend;
        import snakebite.frontend.dmd.mangle: completeFunctionType;

        completeFunctionType(function_);
        auto instance = function_.parent.isTemplateInstance;
        auto original = function_.type.isTypeFunction;

        // dmd prints an instance from its own template arguments, so print
        // it with the stand-ins in place of the root types.
        string spelling;
        {
            auto originalArguments = (*instance.tiargs)[].dup; // The AST keeps its own arguments.
            scope(exit)
                foreach (i, argument; originalArguments)
                    (*instance.tiargs)[i] = argument;
            foreach (i, argument; originalArguments) {
                if (auto type = isType(argument)) {
                    auto standIn = opaqueType(type, false);
                    if (standIn is null)
                        return false;
                    (*instance.tiargs)[i] = standIn;
                } else {
                    // A symbol argument has no stand-in.
                    bool[Type] visited;
                    if (eachTemplateArgument(argument, visited, &isRootSymbol))
                        return false;
                }
            }
            spelling = sourceSpelling(instance.toPrettyChars(true).fromStringz);
        }

        auto next = opaqueType(original.next, false);
        if (next is null)
            return false;
        auto parameters = inFrontend!(Parameter.arraySyntaxCopy)(original.parameterList.parameters);
        foreach (i; 0 .. original.parameterList.length) {
            auto parameter = (*parameters)[i]; // DMD declarations take mutable parameters.
            auto standIn = opaqueType(parameter.type, false);
            if (standIn is null)
                return false;
            parameter.type = standIn;
        }

        auto type = inFrontend!TypeFunction(
            ParameterList(parameters, original.parameterList.varargs, original.parameterList.stc),
            next, original.linkage,
        );
        _opaque[function_] = Instance(spelling, type);
        return true;
    }

    // The stand-in for `type`, with the qualifiers of `type`, or null when
    // `type` holds a root type in any way but as a pointee, a class reference
    // or an enum.
    private extern(D) Type opaqueType(Type type, in bool pointee) {
        import snakebite.frontend.compiler: inFrontend;

        if (!mentionsRoot(type))
            return type;
        Type standIn;
        if (auto enumType = type.isTypeEnum) {
            standIn = opaqueType(enumType.sym.memtype, false);
        } else if (auto structType = type.isTypeStruct) {
            if (pointee)
                standIn = opaqueAggregate(structType.sym, Aggregate.struct_);
        } else if (auto classType = type.isTypeClass) {
            standIn = opaqueAggregate(classType.sym,
                classType.sym.isInterfaceDeclaration ? Aggregate.interface_ : Aggregate.class_);
        } else if (auto pointerType = type.isTypePointer) {
            if (auto next = opaqueType(pointerType.next, true))
                standIn = inFrontend!"pointerTo"(next);
        }
        if (standIn is null)
            return null;
        return inFrontend!"addMod"(standIn, type.mod);
    }

    // One aggregate without members per root symbol, named after the order in
    // which the sorted references first use it.
    private extern(D) Type opaqueAggregate(Dsymbol symbol, in Aggregate kind) {
        import snakebite.frontend.ast: ClassDeclaration, Identifier,
            InterfaceDeclaration, Loc, StructDeclaration;
        import snakebite.frontend.compiler: inFrontend;

        if (auto known = symbol in _opaqueTypes)
            return *known;
        const name = text("SnakebiteOpaque", _opaqueTypes.length);
        auto identifier = inFrontend!(Identifier.idPool)(name); // DMD takes a mutable identifier.
        Type type;
        string body_ = ";";
        final switch (kind) {
            case Aggregate.struct_:
                type = inFrontend!StructDeclaration(Loc.initial, identifier, false).type;
                break;
            case Aggregate.interface_:
                type = inFrontend!InterfaceDeclaration(Loc.initial, identifier, null).type;
                break;
            case Aggregate.class_:
                // A class without members still has a size, which
                // `core.atomic` reads when it exchanges a class reference.
                type = inFrontend!ClassDeclaration(Loc.initial, identifier, null, null, false).type;
                body_ = " {}";
                break;
        }
        _opaqueDeclarations ~= text(cast(string) kind, " ", name, body_, "\n");
        _opaqueTypes[symbol] = type;
        return type;
    }

    // `mixin(q{&key})` takes the address of a diagnostic instantiation
    // spelling, not of a specific `FuncDeclaration`: when `key` names one
    // member of an eponymous template, two sibling overloads share the
    // exact same spelling and the plain `auto pointer = mixin(q{&key})`
    // check already fails on that ambiguity alone. When `key` instead names
    // one of several distinct, separately declared function templates (e.g.
    // `std.regex.regex`'s single-pattern and array-of-patterns overloads),
    // dmd's template partial ordering can pick a *different* overload than
    // the one this `key` was recorded for, with no ambiguity error at all:
    // `auto pointer = mixin(q{&key})` happily accepts whichever declaration
    // dmd silently settled on. Assigning that same, freshly re-resolved
    // `pointer` value into a variable of each referenced function's own
    // pointer type forces an exact type match, closing that hole the same
    // way `overloadRegistry`'s typed selection already does, and sends a
    // mismatch to the safe, ordinal-selected fallback instead. The typed
    // declaration is parsed through a nested `mixin(q{...})`, the same
    // deferral `overloadRegistry` below relies on: a printed pointer type
    // can carry a linkage attribute (`extern(C) ... function(...)`), and
    // `__traits(compiles, ...)` only gags a semantic error, not a parse
    // error from source sitting directly in its block - deferring the
    // parse into a nested mixin makes it happen speculatively too.
    private extern(D) string addressGuard(Reference reference, in string key) {
        import snakebite.frontend.compiler: inFrontend;

        const untyped = text("mixin(q{&", key, "})");
        string guard = text("__traits(compiles, { auto pointer = ", untyped, "; })");
        foreach (function_; reference.functions) {
            auto type = signatureOf(function_);
            if (type is null)
                continue;
            auto pointerType = inFrontend!"pointerTo"(type);
            const declaration = text(sourceSpelling(pointerType.toChars.fromStringz),
                " matched = pointer;");
            guard ~= text(" && __traits(compiles, { auto pointer = ", untyped,
                "; mixin(q{", declaration, "}); })");
        }
        return guard;
    }

    private extern(D) string overloadRegistry(
        FuncDeclaration function_, in string key,
    ) {
        import snakebite.frontend.compiler: inFrontend;
        import snakebite.frontend.dmd.mangle: mangledNameOf;

        auto type = signatureOf(function_);
        if (type is null)
            return "";
        // Forces `function_`'s type complete first (`mangledNameOf`'s own
        // doc): `pointerTo`/`toChars` below print its declared signature,
        // an inferred return type or attribute set dmd has not resolved
        // yet would otherwise print incomplete.
        const mangled = mangledNameOf(function_);
        auto pointerType = inFrontend!"pointerTo"(type);
        const pointer = text(sourceSpelling(pointerType.toChars.fromStringz),
            " pointer = &", key, ";");
        const result = text("{\nstatic if (__traits(compiles, { mixin(q{", pointer,
            "}); })) {\nmixin(q{", pointer, "});\n",
            "if (name == q{", mangled,
            "}) return cast(void*) pointer;\n} else {\n");
        const selected = selectedOverload(
            function_, key, sourceSpelling(pointerType.toChars.fromStringz), mangled,
        );
        return result ~ selected ~ "}\n}\n";
    }

    // Empty when the function does not come from a module-scope template
    // whose overload can be selected by ordinal.
    private extern(D) string selectedOverload(
        FuncDeclaration function_, in string key, in const(char)[] pointerSpelling, in const(char)[] mangled,
    ) {
        import snakebite.frontend.ast: Dsymbol, overloadApply;
        import std.algorithm: startsWith;

        auto instance = function_.parent.isTemplateInstance; // AST queries require mutable nodes.
        auto declaration = instance.tempdecl; // AST queries require mutable nodes.
        if (declaration.parent.isModule is null)
            return "";
        const moduleName = declaration.getModule.toPrettyChars.fromStringz;
        const identifier = declaration.ident.toChars.fromStringz;
        const prefix = text(moduleName, ".", identifier);
        if (!key.startsWith(prefix ~ "!("))
            return "";
        auto head = declaration.getModule.symtab.lookup(declaration.ident); // Overload traversal requires mutable nodes.
        if (head is null)
            return "";
        if (auto template_ = head.isTemplateDeclaration) {
            if (template_.funcroot !is null)
                head = template_.funcroot;
        }
        size_t ordinal;
        bool found;
        overloadApply(head, (Dsymbol symbol) {
            if (symbol is declaration) {
                found = true;
                return 1;
            }
            if (symbol.isFuncDeclaration !is null || symbol.isTemplateDeclaration !is null)
                ++ordinal;
            return 0;
        });
        if (!found)
            return "";
        const candidate = "overload" ~ key[prefix.length .. $];
        // Selecting the template declaration first avoids ambiguous source
        // expressions. Distinct declarations can also share a mangled name,
        // so use the same traversal order as __traits(getOverloads).
        const selection = text("alias overload = __traits(getOverloads, ",
            moduleName, ", \"", identifier, "\", true)[", ordinal, "];\n");
        const selectedPointer = text("mixin(q{", pointerSpelling,
            " pointer = &", candidate, ";});\n");
        return text("static if (__traits(compiles, { ", selection,
            selectedPointer, "})) {\n", selection, selectedPointer,
            "if (name == q{", mangled,
            "}) return cast(void*) pointer;\n",
            "}\n");
    }

    private extern(D) string overloadAnchor(
        FuncDeclaration function_, in string key, in string name,
    ) {
        import snakebite.frontend.ast: STC;

        // Speculative template instances can retain an error type.
        auto type = signatureOf(function_);
        if (type is null)
            return "";
        string parameters;
        string arguments;
        const count = type.parameterList.length;
        foreach (i; 0 .. count) {
            auto parameter = type.parameterList[i]; // DMD printers use mutable types.
            if (i) {
                parameters ~= ", ";
                arguments ~= ", ";
            }
            if (parameter.storageClass & STC.ref_)
                parameters ~= "ref ";
            else if (parameter.storageClass & STC.out_)
                parameters ~= "out ";
            else if (parameter.storageClass & STC.lazy_)
                parameters ~= "lazy ";
            const argument = text("argument", i);
            parameters ~= sourceSpelling(parameter.type.toChars.fromStringz)
                ~ " " ~ argument;
            arguments ~= argument;
        }
        return text("void ", name, "(", parameters, ") { ",
            key, "(", arguments, "); }");
    }

    override void visit(FuncDeclaration function_) {
        if (_current !is null)
            _callees[_current] ~= function_;
        if (function_ in _visited || function_.fbody is null
                || function_.parent is null)
            return;
        _visited[function_] = true;
        auto previous = _current; // DMD visitors require mutable declarations.
        _current = function_;
        scope(exit) _current = previous;
        if (auto instance = function_.parent.isTemplateInstance) {
            import snakebite.frontend.dmd.functions: backendExecutes;

            // A backend executes every other instance (docs/adr/0009); the
            // walk of the body comes after the cheap tests.
            if (instance.tempdecl !is null
                    && !onlyRootDefines(instance.tempdecl)
                    && !isImportCBuiltins(instance.tempdecl.getModule)
                    && !function_.needThis && !function_.isNested
                    && !hasFunctionLocalType(instance)
                    && isNamedByInstance(function_, instance)
                    && !backendExecutes(function_)) {
                const name = instance.tempdecl.getModule.toPrettyChars.fromStringz.idup;
                _imports[name] = true;
                import snakebite.frontend.ast: Type;
                bool[Type] visited;
                // Pointer, array, delegate parameter, associative array
                // key, tuple element, and nested template instance
                // arguments can all also name dependency types.
                bool rooted;
                eachTemplateArgument(instance, visited, (symbol) {
                    if (isRootSymbol(symbol))
                        rooted = true;
                    else if (auto module_ = symbol.getModule) // DMD symbol queries are mutable.
                        _imports[module_.toPrettyChars.fromStringz.idup] = true;
                    return false;
                });
                if (rooted)
                    _rootTyped[function_] = true;
                const key = sourceSpelling(instance.toPrettyChars(true).fromStringz);
                if (key !in _references)
                    _references[key] = Reference.init;
                _references[key].functions ~= function_;
            }
        }
        function_.fbody.accept(this);
    }

    // A function that the instance holds besides its eponymous member, such as
    // a lambda in a template that yields a type, is not named by the spelling
    // of the instance. Without an eponymous member the spelling names the
    // instance scope, and every function in it is kept.
    private extern(D) bool isNamedByInstance(FuncDeclaration function_, TemplateInstance instance) {
        import snakebite.frontend.ast: Dsymbol, overloadApply, toAlias;

        if (instance.aliasdecl is null)
            return true;
        // `overloadApply` reports an error for a member that is not a function.
        const target = toAlias(instance.aliasdecl);
        if (target.isFuncDeclaration is null && target.isOverDeclaration is null
                && target.isFuncAliasDeclaration is null && target.isAliasDeclaration is null
                && target.isTemplateDeclaration is null && target.isOverloadSet is null)
            return false;
        bool named;
        overloadApply(instance.aliasdecl, (Dsymbol symbol) {
            named = symbol is function_;
            return named;
        });
        return named;
    }

    // Whether only the root modules define `declaration`.
    private extern(D) bool onlyRootDefines(Dsymbol declaration) {
        import snakebite.language.definition: Definition;

        final switch (_program.whereDefined(declaration)) with (Definition) {
            case rootOwned:
                return true;
            case rootOrElsewhere:
            case definedElsewhere:
                return false;
        }
    }

    override void visit(CallExp expression) {
        import snakebite.frontend.dmd.dispatch: usesVtable;

        if (expression.f !is null) {
            // A call through the vtable names no symbol.
            if (!usesVtable(expression.f, expression.directcall))
                refer(expression.f);
            expression.f.accept(this);
        }
        super.visit(expression);
    }

    override void visit(NewExp expression) {
        import snakebite.frontend.typefacts: baseType;

        if (expression.member !is null)
            refer(expression.member);
        if (auto type = expression.newtype.baseType.isTypeClass)
            referToClass(type.sym);
        super.visit(expression);
    }

    override void visit(ClassDeclaration declaration) {
        import snakebite.language.statics.typeinfo: methodAt;

        if (_withLinkedSymbols && isDefinedByProgram(declaration)) {
            foreach (base; *declaration.baseclasses)
                referToClass(base.sym);
            // The vtable has the inherited functions.
            foreach (slot; 0 .. declaration.vtbl.length)
                if (auto method = declaration.methodAt(slot))
                    refer(method);
        }
        super.visit(declaration);
    }

    override void visit(SymOffExp expression) {
        refer(expression.var);
    }

    override void visit(VarExp expression) {
        if (_current !is null && _program.isRootOwned(expression.var))
            _needsRoot[_current] = true;
        refer(expression.var);
        if (auto function_ = expression.var.isFuncDeclaration)
            function_.accept(this);
    }

    override void visit(DelegateExp expression) {
        import snakebite.frontend.dmd.dispatch: usesVtable;

        const isDirect = expression.e1.isSuperExp !is null;
        if (!usesVtable(expression.func, isDirect))
            refer(expression.func);
        expression.func.accept(this);
        super.visit(expression);
    }
}


// The module that dmd imports into every C file for the `__builtin_*`
// functions. Its file is `__importc_builtins.di`, not `__builtins.d`, so no
// `import` of it from another module finds it; its functions run from their
// bodies.
private bool isImportCBuiltins(imported!"snakebite.frontend.ast".Module module_) {
    return module_.ident.toString == "__builtins";
}


// Function-local types cannot be named from an independent module. Their
// enclosing dependency body can still instantiate them when it is compiled.
private bool hasFunctionLocalType(imported!"snakebite.frontend.ast".TemplateInstance instance) {
    import snakebite.frontend.ast: Type;

    bool[Type] visited;
    return eachTemplateArgument(instance, visited, (symbol) {
        for (auto ancestor = symbol.parent; ancestor !is null; ancestor = ancestor.parent)
            if (ancestor.isFuncDeclaration)
                return true;
        return false;
    });
}


// A template argument's type can hide a dependency-relevant symbol several
// levels deep: through a pointer/array/delegate return type (dmd's own
// `nextOf` chain), through a function or delegate parameter type, through an
// associative array's key type, through a tuple's element types, or through
// the arguments of a nested template instance (e.g. `Outer!(Inner!Deep)`,
// or a member such as `Appender!Deep.Appender.Data`). Visit every symbol
// reachable this way and hand it to `each`; returning `true` from `each`
// stops the walk early. A previously-seen type also stops the walk, guarding
// against cycles through self-referential template instances.
private bool eachTemplateArgumentSymbol(
    imported!"snakebite.frontend.ast".Type type,
    ref bool[imported!"snakebite.frontend.ast".Type] visited,
    scope bool delegate(imported!"snakebite.frontend.ast".Dsymbol) each,
) {
    import snakebite.frontend.ast: nextOf, toDsymbol;

    while (type !is null) {
        if (type in visited)
            return false;
        visited[type] = true;

        if (auto function_ = type.isTypeFunction) {
            foreach (i; 0 .. function_.parameterList.length)
                if (eachTemplateArgumentSymbol(function_.parameterList[i].type, visited, each))
                    return true;
        } else if (auto associativeArray = type.isTypeAArray) {
            if (eachTemplateArgumentSymbol(associativeArray.index, visited, each))
                return true;
        } else if (auto tuple = type.isTypeTuple) {
            if (tuple.arguments !is null)
                foreach (parameter; *tuple.arguments)
                    if (eachTemplateArgumentSymbol(parameter.type, visited, each))
                        return true;
        }

        if (auto symbol = type.toDsymbol(null)) {
            if (eachFoundSymbol(symbol, visited, each))
                return true;
        }

        type = type.nextOf;
    }
    return false;
}


// A found symbol (whether named by a type or directly by an alias argument)
// is handed to `each`, then it and its ancestors are climbed: any enclosing
// `TemplateInstance` (or the symbol itself, when it is one) can carry
// tiargs that name further dependency-relevant symbols (e.g.
// `Bucket!(string, X)` found through a type reaches here for `Bucket`,
// whose enclosing instance's tiargs still need inspecting for `X`; an alias
// argument such as `apply!(pick!Thing)` for a single-member eponymous
// `pick` reaches here for `pick`, whose enclosing instance's tiargs still
// need inspecting for `Thing` - but for a multi-member `pick`, dmd does not
// collapse the argument to a member: it reaches here as the `pick!Thing`
// `TemplateInstance` itself, so the climb must inspect its own tiargs too,
// not just an enclosing instance's). One rule, shared by both callers below.
private bool eachFoundSymbol(
    imported!"snakebite.frontend.ast".Dsymbol symbol,
    ref bool[imported!"snakebite.frontend.ast".Type] visited,
    scope bool delegate(imported!"snakebite.frontend.ast".Dsymbol) each,
) {
    if (each(symbol))
        return true;
    for (auto ancestor = symbol; ancestor !is null; ancestor = ancestor.parent)
        if (auto instance = ancestor.isTemplateInstance)
            if (eachTemplateArgument(instance, visited, each))
                return true;
    return false;
}


// An alias argument names a symbol directly, with no type to recurse through.
private bool eachTemplateArgument(
    imported!"snakebite.frontend.ast".RootObject argument,
    ref bool[imported!"snakebite.frontend.ast".Type] visited,
    scope bool delegate(imported!"snakebite.frontend.ast".Dsymbol) each,
) {
    import snakebite.frontend.ast: getType, isDsymbol;

    if (auto type = getType(argument))
        return eachTemplateArgumentSymbol(type, visited, each);
    if (auto symbol = isDsymbol(argument))
        return eachFoundSymbol(symbol, visited, each);
    return false;
}


// Walks every one of a `TemplateInstance`'s own tiargs, stopping early when
// `each` (reached through `eachTemplateArgument` above) returns `true`. The
// three sites that inspect a `TemplateInstance`'s tiargs share this loop.
private bool eachTemplateArgument(
    imported!"snakebite.frontend.ast".TemplateInstance instance,
    ref bool[imported!"snakebite.frontend.ast".Type] visited,
    scope bool delegate(imported!"snakebite.frontend.ast".Dsymbol) each,
) {
    if (instance.tiargs is null)
        return false;
    foreach (argument; *instance.tiargs)
        if (eachTemplateArgument(argument, visited, each))
            return true;
    return false;
}


// DMD's diagnostic printer abbreviates single integer template arguments,
// even when their type requires a cast. Such casts require parentheses in
// source. Token boundaries keep nested instances and string arguments intact.
private string sourceSpelling(in char[] spelling) {
    import snakebite.frontend.ast: TOK;
    import snakebite.frontend.compiler: lex;

    const tokens = lex(spelling);
    string result;
    size_t copied;
    size_t next;
    TOK value() => tokens[next].value;

    while (value != TOK.endOfFile) {
        if (value != TOK.not) {
            ++next;
            continue;
        }
        ++next;
        if (value != TOK.cast_)
            continue;
        const start = tokens[next].offset;
        // Folded pointer and enum values can have more than one cast.
        while (value == TOK.cast_) {
            ++next;
            assert(value == TOK.leftParenthesis);
            size_t depth;
            do {
                if (value == TOK.leftParenthesis)
                    ++depth;
                else if (value == TOK.rightParenthesis)
                    --depth;
                assert(value != TOK.endOfFile);
                ++next;
            } while (depth);
        }
        if (value == TOK.min || value == TOK.add)
            ++next;
        ++next;
        const end = tokens[next].offset;
        result ~= spelling[copied .. start] ~ "(" ~ spelling[start .. end] ~ ")";
        copied = end;
    }
    result ~= spelling[copied .. $];
    return result;
}
