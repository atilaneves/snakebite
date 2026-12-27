module snakebite.frontends.rules.classdata;


// The data of a class that a program has when it runs: its class information,
// its virtual table and the initial image of its objects, with the layout that
// `ClassInfoToDt` in `glue/toobj.d` of dmd gives them.
private:


import snakebite.frontends.rules.classes: classesOf;
import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.meanings: FunctionIndex;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.rules.value: Value;
import snakebite.frontends.syntax.identifiers: Identifiers;
import snakebite.frontends.syntax.numbers: TemplateIndex, TextIndex;
import snakebite.frontends.syntax.representation: BasicType;
import snakebite.native.address: Address;
import snakebite.native.value: TypeFacts;


// The address of the class information of the class `type`. If another object
// has it, it is the one there, and otherwise the program gets it.
package Address classInfoOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Type type,
) {
    const known = elaboration.classOf(type).info;
    return known == Address.init
        ? ClassData!Lookup(&elaboration).infoOf(type)
        : known;
}


private struct ClassData(Lookup) {
    private Elaboration!Lookup* _elaboration;

    private Address infoOf(in Type type) {
        import snakebite.frontends.rules.definitions: isDefinedElsewhere;
        import snakebite.frontends.rules.mangling: classInfoSymbol;

        const members = _elaboration.aggregateOf(type).members;
        if (!isDefinedElsewhere(*_elaboration, members))
            return newInfo(type);
        const symbol = classInfoSymbol(*_elaboration, type);
        return _elaboration.classOf(type).info =
            _elaboration.addressOfSymbol(symbol);
    }

    private Address newInfo(in Type type) {
        import snakebite.frontends.rules.classes: baseOf, firstMethod;
        import snakebite.frontends.rules.layouts: layoutOfObject;
        import snakebite.frontends.rules.pointermaps: pointerBitmapOf;
        import snakebite.frontends.rules.typenames: prettyNameOf;
        import snakebite.language.call.druntimehook:
            ClassContent, collectorDataOf, writeClassInfo;

        const placed = emptyInfo;
        // A method can refer to the class, so the class has its information
        // before that is complete.
        _elaboration.classOf(type).info = placed;
        const name = prettyNameOf(*_elaboration, type);
        const layout = layoutOfObject(*_elaboration, type);
        // `auto`: they get their words.
        auto image = cast(ubyte[]) reserve(
            cast(size_t) layout.size,
            layout.alignment,
        );
        // `auto`: the loop needs it with each function in its place.
        auto methods = _elaboration.classOf(type).methods.dup;
        auto table = cast(void*[]) reserve(
            (firstMethod + methods.length) * size_t.sizeof,
            size_t.alignof,
        );
        table[0] = cast(void*) placed.word;
        foreach (i, method; methods)
            table[firstMethod + i] = entryOf(method);
        *cast(void**) image.ptr = table.ptr;
        writeFieldsOf(type, image);
        const base = baseOf(*_elaboration, type);
        ClassContent content = {
            facts: factsOf(type),
            name: _elaboration.newText(name),
            depth: classesOf(*_elaboration, type).length,
            collectorData: addressOf(
                collectorDataOf(pointerBitmapOf(*_elaboration, type)),
            ),
            base: cast(void*) _elaboration.classInfoOf(base.get).word,
            initialImage: image,
            virtualTable: table,
            defaultConstructor: defaultConstructorOf(type),
            destructor: destructorOf(type),
        };
        writeClassInfo(cast(void*) placed.word, content);
        return placed;
    }

    // The address of `words` in the program, or null for none. The same words
    // have the same address, as the ones that a template instance has.
    private const(void)* addressOf(in size_t[] words) {
        if (words.length == 0)
            return null;
        const text = _elaboration.ofText(cast(const(char)[]) words);
        const type = Type(BasicType.void_);
        return cast(void*)
            _elaboration.addressOfText(Value.ofText(text, type)).word;
    }

    private noreturn stop(in Type type, in string construct) {
        _elaboration.notImplementedAt(type, construct);
    }

    private void[] reserve(in size_t size, in uint alignment) {
        const address = _elaboration.constantOf(
            TypeFacts(size, alignment),
            (scope ubyte[] bytes) {},
        );
        return (cast(void*) address.word)[0 .. size];
    }

    // New class information with no content.
    private Address emptyInfo() {
        import snakebite.language.call.druntimehook:
            classInfoTableSymbol, emptyClassInfo;

        const initial = emptyClassInfo;
        return _elaboration.constantOf(
            TypeFacts(initial.length, size_t.alignof),
            (scope ubyte[] bytes) {
                bytes[] = initial;
                *cast(size_t*) bytes.ptr =
                    _elaboration.addressOfSymbol(classInfoTableSymbol).word;
            },
        );
    }

    private auto factsOf(in Type type) {
        import snakebite.frontends.rules.classes:
            classWithConstructor, hasDestructor;
        import snakebite.language.call.druntimehook: ClassFacts;

        ClassFacts facts;
        facts.hasConstructor =
            !classWithConstructor(*_elaboration, type).isNull;
        facts.isAbstract = _elaboration.classOf(type).isAbstract;
        facts.hasPointers = hasPointers(type);
        facts.hasDestructor = hasDestructor(*_elaboration, type);
        return facts;
    }

    private bool hasPointers(in Type type) {
        import std.algorithm.searching: any;

        return classesOf(*_elaboration, type)
            .any!(each => hasOwnPointers(each));
    }

    // Whether a field that the class `type` itself declares can refer to
    // memory.
    private bool hasOwnPointers(in Type type) {
        import snakebite.frontends.rules.layouts: hasPointers;

        foreach (index; _elaboration.aggregateOf(type).indices)
            if (hasPointers(*_elaboration, _elaboration.field(index).type))
                return true;
        return false;
    }

    // The address that calls the function `index`, as each reader of a virtual
    // table finds it, or null for a function with no body.
    private void* entryOf(in FunctionIndex index) {
        import snakebite.frontends.rules.functions: demandBody, isWithoutBody;
        import snakebite.frontends.rules.mangling: symbolOf;
        import snakebite.frontends.rules.nativecalls: nativeSignatureOf;

        const function_ = _elaboration.functionAt(index);
        if (isWithoutBody(*_elaboration, function_))
            return null;
        demandBody(*_elaboration, index);
        if (_elaboration.functionAt(index).findings.returnType.isNull)
            _elaboration.scopeOf(function_.instance).notImplemented(
                _elaboration.templateOf(function_.instance).calledWith,
                "a virtual function whose return type D infers",
            );
        if (function_.isCompiled)
            return cast(void*) _elaboration.addressOfSymbol(
                symbolOf(*_elaboration, _elaboration.functionAt(index)),
            ).word;
        return cast(void*) _elaboration.entryOf(
            function_,
            nativeSignatureOf(*_elaboration, _elaboration.functionAt(index)),
        );
    }

    // The constructor that makes an object of the class `type` with no
    // arguments. One that has only parameters with default arguments is none
    // for dmd.
    private void* defaultConstructorOf(in Type type) {
        import snakebite.frontends.rules.aggregates: constructors;
        import snakebite.frontends.rules.classes: classWithConstructor;
        import snakebite.frontends.syntax.representation: Template;

        const maker = classWithConstructor(*_elaboration, type);
        if (maker.isNull)
            return null;
        const scope_ = _elaboration.scopeOfMembers(maker.get);
        foreach (each; constructors(*_elaboration, maker.get)) {
            const record = scope_.template_(each);
            const isDefault = record.form == Template.Form.function_
                && record.numCalledWith == 0
                && record.extraArguments == Template.ExtraArguments.none
                && !record.attributes.isDisabled;
            if (isDefault)
                return entryOf(plainMember(
                    maker.get,
                    Identifiers.WellKnown.__ctor_,
                    each,
                ));
        }
        // The one that D makes for a derived class has no parameters.
        if (maker.get != type.unqualified)
            stop(type, "a class with a base class whose constructor needs "
                ~ "default arguments");
        return null;
    }

    // The function that ends the part of an object that the class `type` itself
    // declares.
    private void* destructorOf(in Type type) {
        import snakebite.frontends.rules.aggregates: declares;

        if (!_elaboration.aggregateOf(type).hasDestructor)
            return null;
        enum name = Identifiers.WellKnown.__dtor_;
        foreach (index; _elaboration.aggregateOf(type).indices) {
            const field = _elaboration.field(index).type;
            if (isDestroyed(field))
                stop(type, "a class with a field that has a destructor");
        }
        const set = memberIn(type, name);
        return entryOf(plainMember(
            type,
            name,
            _elaboration.symbolOf(set).template_,
        ));
    }

    private bool isDestroyed(in Type type) {
        import snakebite.frontends.rules.layouts: aggregateIn;

        const aggregate = aggregateIn(*_elaboration, type);
        return aggregate !is null && aggregate.hasDestructor;
    }

    private auto memberIn(in Type type, in Identifiers.WellKnown name) {
        import snakebite.frontends.rules.aggregates: memberOf;

        const scope_ = _elaboration.scopeOfDeclared(type);
        const node = _elaboration.declaredType(type).node;
        return memberOf(*_elaboration, type, name, scope_, node);
    }

    // The function that the text `template_` declares with the name `name` in
    // the class `type`.
    private FunctionIndex plainMember(
        in Type type,
        in Identifiers.WellKnown name,
        in TemplateIndex template_,
    ) {
        import snakebite.frontends.rules.requests: plainFunction;

        const scope_ = _elaboration.scopeOfMembers(type);
        const meaning = plainFunction(
            *_elaboration,
            scope_,
            scope_.template_(template_).calledWith,
            _elaboration.symbolOf(memberIn(type, name)),
            template_,
        );
        if (!meaning.isFunction)
            stop(type, "a class with this constructor or destructor");
        return meaning.function_;
    }

    // Writes the initial value of each field of an object of the class `type`
    // to `image`, which has the bytes of the object.
    private void writeFieldsOf(in Type type, scope ubyte[] image) {
        import snakebite.frontends.rules.images: eachText;
        import snakebite.frontends.rules.initials: writeFields;
        import snakebite.native.value: arrayPointerOffset;

        foreach (each; classesOf(*_elaboration, type)) {
            const scope_ = _elaboration.scopeOfMembers(each);
            writeFields(*_elaboration, each, image);
            eachText(
                *_elaboration,
                each,
                image,
                /*start*/ 0,
                (in Type part, in TextIndex text, in size_t start) {
                    const address =
                        _elaboration.addressOfText(Value.ofText(text, part));
                    *cast(size_t*) &image[start + arrayPointerOffset] =
                        address.word;
                },
            );
        }
    }
}
