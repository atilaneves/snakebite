module snakebite.frontends.rules.closures;


// The variables of a function that a function in it uses.
//
// A function that is in another one gets a context, a word that says where the
// variables of that one are: in its frame, or in a closure when a function that
// uses them can run after the outer one returns. The rules know which only when
// all functions in the outer one are read. Until then the code has the places in
// the frame, and it stays open (`OpenFunction`) if it depends on the answer.
//
// When no function uses a variable of the outer one, dmd gives an inner
// function what the outer one has as its own: its context, its `this`, or null
// (`getEthis` of `toir.d`).
private:


import snakebite.backends.bytecode.closures: CapturedVariable;
import snakebite.backends.bytecode.writer: CodeWriter;
import snakebite.frontends.rules.elaboration: Elaboration, Local;
import snakebite.frontends.rules.evaluation: StoppedOperation;
import snakebite.frontends.rules.meanings:
    FunctionIndex, InstanceIndex, Meaning;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: FunctionAttributes;
import snakebite.native.value: TypeFacts;
import std.typecons: Nullable;


// A use of what a function has, by a function in it.
package struct OuterUse {
    private FunctionIndex _user;
    private FunctionIndex _owner;
    // None when the user only needs a function that the owner has.
    private Nullable!CapturedVariable _variable;
    // Whether something destroys the variable, or its storage is not in the
    // frame of the owner.
    private bool _staysInPlace;
    // Whether D refuses a result of the user that has the address of the
    // variable: this is a `ref` one, and the owner returns a `ref`.
    private bool _cannotEscape;

    private bool isOfVariableOf(in FunctionIndex index) const
        @safe @nogc nothrow pure
    {
        return _owner == index && !_variable.isNull;
    }
}


// A call of a function in another one by a function that is not the one around
// it.
package struct SiblingCall {
    private FunctionIndex _callee;
    private FunctionIndex _caller;
}


// A frame slot of a function that has the address of the variables of `_owner`,
// a function around it.
package struct OuterContext {
    private FunctionIndex _user;
    private FunctionIndex _owner;
    private size_t _slot;
}


// A function that is read, but whose code depends on whether it, or a function
// around it, has a closure.
package struct OpenFunction {
    private FunctionIndex _index;
    private CodeWriter _writer;
    // What functions in it use of it, in the order of the first use.
    private CapturedVariable[] _variables;
    // Whether one of these is an `OuterUse._staysInPlace`.
    private bool _hasFixedPlace;
    private bool _hasClosure;
    private OuterContext[] _contexts;
}


// Where a function starts in the tables of what the functions in it use.
package struct UsesMark {
    private uint _numUses;
    private uint _numCalls;
    private uint _numContexts;
    private uint _numOpen;
}


package UsesMark markUses(Lookup)(ref const Elaboration!Lookup elaboration) {
    return UsesMark(
        elaboration.outerUses.length,
        elaboration.siblingCalls.length,
        elaboration.outerContexts.length,
        elaboration.openFunctions.length,
    );
}


// The function or the members of the struct that `instance` is directly in, or
// none. For D, a mixin and a template are not around what they have
// (`toParent2`).
package InstanceIndex scopeAround(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    return declaringScope(elaboration, elaboration.instance(instance).outer);
}


// The function or the members of the struct whose declarations are in `around`,
// or none.
private InstanceIndex declaringScope(Lookup)(
    ref Elaboration!Lookup elaboration,
    InstanceIndex around,
) {
    for (; !around.isNone; around = elaboration.instance(around).outer) {
        const template_ = &elaboration.templateOf(around);
        const isMixin = template_.isMixedText
            || !elaboration.instance(around).mixin_.isNone;
        if (!isMixin && (template_.isFunction || template_.hasMembers))
            return around;
    }
    return around;
}


// Whether the function `instance` gets the context of the function that it is
// in (`isNested` of `func.d`).
package bool isNested(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    return isNestedIn(
        elaboration,
        elaboration.instance(instance).outer,
        elaboration.templateOf(instance).attributes,
    );
}


// As above, for a function that `outer` declares with these `attributes`.
private bool isNestedIn(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex outer,
    in FunctionAttributes attributes,
) {
    import snakebite.ffi.argumentplan: Linkage;

    // Most functions are directly in a module.
    if (outer.isNone)
        return false;
    const isOfD = attributes.linkage == Linkage.default_
        || attributes.linkage == Linkage.d;
    if (attributes.isStatic || !isOfD)
        return false;
    const around = declaringScope(elaboration, outer);
    return !around.isNone && elaboration.templateOf(around).isFunction;
}


// Whether `meaning` is a function that `isNested`. An instance with it as an
// argument is in the function around it too (`hasNestedArgs` of
// `templatesem.d`).
package bool isNestedFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Meaning meaning,
) {
    import snakebite.frontends.syntax.representation: Template;

    if (!meaning.isSymbol)
        return false;
    const symbol = elaboration.symbolOf(meaning);
    if (symbol.instance.isNone)
        return false;
    const scope_ = elaboration.scopeOf(symbol.module_);
    const template_ = &scope_.template_(symbol.template_);
    return template_.form == Template.Form.function_
        && isNestedIn(elaboration, symbol.instance, template_.attributes);
}


// Whether a function is around `instance`, also with a struct between them. dmd
// reads the body of such a function where it is declared.
package bool isInFunction(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex around = elaboration.instance(instance).outer;
    for (; !around.isNone; around = elaboration.instance(around).outer)
        if (elaboration.templateOf(around).isFunction)
            return true;
    return false;
}


// Whether D makes the function `instance` pure because the one around it is
// declared so (`funcDeclarationSemantic` in `funcsem.d`): the function is in
// that one, or is of a struct whose values have a context for it.
package bool isPureFromOutside(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    import snakebite.frontends.rules.definitions: isInTemplate;
    import snakebite.frontends.rules.functions: attributesOf;
    import snakebite.frontends.syntax.representation: Template;

    // Most functions are directly in a module.
    if (elaboration.instance(instance).outer.isNone)
        return false;
    // The code around a literal says it, as for one that nothing runs.
    if (elaboration.templateOf(instance).form == Template.Form.literal)
        return elaboration.promises.isPure;
    // Only a function with a context gets it from outside, or one with `this`.
    if (elaboration.templateOf(instance).thisSlot.isNone
            && !isNested(elaboration, instance))
        return false;
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex around = instance;
    do {
        if (elaboration.templateOf(around).attributes.isStatic)
            return false;
        around = scopeAround(elaboration, around);
    } while (!around.isNone && elaboration.templateOf(around).hasMembers);
    if (around.isNone || isInTemplate(elaboration, instance))
        return false;
    const result = elaboration.instance(around).result;
    // A rule reads such a function with the text of the literal around it.
    return result.isFunction
        ? attributesOf(elaboration, elaboration.functionAt(result.function_)).isPure
        : elaboration.promises.isPure;
}


// The function that has the locals of `instance`: a mixin has none of its own.
private InstanceIndex functionOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    const template_ = &elaboration.templateOf(instance);
    const isOwn = template_.isFunction && !template_.isMixedText
        && elaboration.instance(instance).mixin_.isNone;
    return isOwn ? instance : scopeAround(elaboration, instance);
}


// Whether the code that is read has the frame of a function: an expression
// that nothing runs, or that runs while the program compiles, has none.
package bool hasFrame(Reading)(ref const Reading reading) {
    return !reading.function_.isNone;
}


// The function around `inner`, a function or none when it has no context or
// the values of its struct have none.
private InstanceIndex functionAround(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex inner,
) {
    const function_ = elaboration.functionAt(indexOf(elaboration, inner));
    if (!function_.hasThis)
        return function_.hasContext
            ? scopeAround(elaboration, inner)
            : InstanceIndex.init;
    const type = elaboration.parametersOf(function_)[0].type;
    return elaboration.aggregateOf(type).contextFunction;
}


private FunctionIndex indexOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in InstanceIndex instance,
) {
    return elaboration.instance(instance).result.function_;
}


// Notes that the function of `reading` uses something that is directly in the
// function `owner`. False when it has no context that gets there: D refuses the
// use then (`getLevelAndCheck` of `funcsem.d`).
package bool reachesFunction(Reading)(
    ref Reading reading,
    in InstanceIndex owner,
    in NodeIndex node,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (elaboration.functionAt(reading.function_).instance == owner)
        return true;
    if (!hasContextOf(reading, owner, node))
        return false;
    const OuterUse use = {
        _user: reading.function_,
        _owner: indexOf(*elaboration, owner),
    };
    elaboration.outerUses.put(use);
    return true;
}


// Whether the function of `reading` has a context that gets to `owner`, another
// function.
private bool hasContextOf(Reading)(
    ref Reading reading,
    in InstanceIndex owner,
    in NodeIndex node,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const start = elaboration.functionAt(reading.function_).instance;
    if (hasPath(reading, start, owner, node))
        return true;
    // dmd finds this one only when it makes the machine code (`getEthis` of
    // `toir.d`), so its frontend has no error to print.
    if (!isWithin(*elaboration, start, owner))
        reading.notImplemented(
            node,
            "a function in a function that an argument of a template gives",
        );
    return false;
}


// Whether `outer` is `around`, or has the source of it.
private bool isWithin(Lookup)(
    ref Elaboration!Lookup elaboration,
    InstanceIndex around,
    in InstanceIndex outer,
) {
    while (!around.isNone && around != outer)
        around = elaboration.instance(around).outer;
    return !around.isNone;
}


// Whether the contexts from the function `start` on get to the function
// `owner`.
private bool hasPath(Reading)(
    ref Reading reading,
    in InstanceIndex start,
    in InstanceIndex owner,
    in NodeIndex node,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex around = functionAround(*elaboration, start);
    while (!around.isNone && around != owner) {
        // A literal that nothing runs is no function.
        if (!elaboration.instance(around).result.isFunction)
            reading.notImplemented(
                node,
                "a function in a function literal that uses what is around it",
            );
        around = functionAround(*elaboration, around);
    }
    return !around.isNone;
}


// Writes the context for something that is directly in the function `owner` to
// `target`. `reachesFunction` said that the function of `reading` gets there.
package void storeContext(Reading)(
    ref Reading reading,
    in InstanceIndex owner,
    in size_t target,
    in NodeIndex node,
) {
    const start = reading.elaboration.functionAt(reading.function_).instance;
    if (start == owner)
        return reading.loadFrameAddress(
            target,
            node.value,
            StoppedOperation.context,
        );
    reading.copyValue(target, contextOf(reading, owner), size_t.sizeof);
}


// The place of the word that says where the frame of `owner` is, for the
// function of `reading`, which is in it.
private size_t contextOf(Reading)(
    ref Reading reading,
    in InstanceIndex owner,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex inner = elaboration.functionAt(reading.function_).instance;
    size_t place = CodeWriter.firstWord;
    while (true) {
        const function_ = elaboration.functionAt(indexOf(*elaboration, inner));
        if (function_.hasThis) {
            const type = elaboration.parametersOf(function_)[0].type;
            // The layout says where the word is.
            reading.factsOf(type);
            place = CodeWriter.placeAfter(
                CodeWriter.placeBehind(slotWith(reading, place)),
                cast(size_t) elaboration
                    .field(elaboration.aggregateOf(type).context).offset,
            );
        }
        inner = functionAround(*elaboration, inner);
        if (inner == owner)
            return place;
        place = CodeWriter.placeAfter(
            frameOfOuter(reading, inner, place),
            CodeWriter.firstWord,
        );
    }
}


// The place of the variables of the function `owner`, whose address is at
// `place`.
private size_t frameOfOuter(Reading)(
    ref Reading reading,
    in InstanceIndex owner,
    in size_t place,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const slot = slotWith(reading, place);
    const index = indexOf(*elaboration, owner);
    elaboration.outerContexts.put(OuterContext(reading.function_, index, slot));
    return CodeWriter.placeBehind(slot);
}


// Whether the frame slot `slot` can have the address of the variables of a
// function around the one that is read.
package bool isOuterContext(Lookup)(
    ref const Elaboration!Lookup elaboration,
    in FunctionIndex user,
    in size_t slot,
) @safe @nogc nothrow pure {
    import std.algorithm.searching: any;

    return elaboration.outerContexts.items
        .any!(context => context._user == user && context._slot == slot);
}


// A frame slot with the word at `place`.
private size_t slotWith(Reading)(ref Reading reading, in size_t place) {
    if (CodeWriter.isInFrame(place))
        return place;
    const slot = reading.reserveTemporary(TypeFacts.pointer);
    reading.copyValue(slot, place, size_t.sizeof);
    return slot;
}


// Notes that the function of `reading` uses `local`, a variable of a function
// around it. False when D refuses it.
package bool usesOuter(Reading)(
    ref Reading reading,
    in Local local,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.lifetimes: hasLifetime;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const owner = functionOf(*elaboration, local.function_);
    if (!elaboration.instance(owner).result.isFunction)
        reading.notImplemented(
            node,
            "a function in a function literal that uses a variable of it",
        );
    // The variable is not one of the function of `reading`.
    if (!hasContextOf(reading, owner, node))
        return false;
    const index = indexOf(*elaboration, owner);
    const isInFrame = CodeWriter.isInFrame(local.place);
    const hasAddress = local.isRef || !isInFrame;
    const place = CodeWriter.frameSlotOf(local.place);
    const isParameter = place < elaboration.functionAt(index).frame.size;
    const CapturedVariable variable = {
        place: place,
        facts: hasAddress ? TypeFacts.pointer : reading.factsOf(local.type),
        isParameter: isParameter,
        isFixed: isParameter && hasAddress,
    };
    const OuterUse use = {
        _user: reading.function_,
        _owner: index,
        _variable: variable,
        _staysInPlace: !isInFrame
            || (!local.isRef && hasLifetime(reading, local.type)),
        _cannotEscape: local.isRef && returnsRef(*elaboration, index),
    };
    elaboration.outerUses.put(use);
    return !isRefusedThere(reading, owner, node);
}


private bool returnsRef(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
) {
    import snakebite.frontends.rules.mangling: isConstructor;

    const function_ = elaboration.functionAt(index);
    return function_.returnsPlace || isConstructor(elaboration, function_);
}


// Whether a function from the one of `reading` out to `owner` cannot use what
// `owner` has because of its qualifiers (`checkPurity` in `expressionsem.d`).
private bool isRefusedThere(Reading)(
    ref Reading reading,
    in InstanceIndex owner,
    in NodeIndex node,
) {
    import snakebite.frontends.syntax.representation: Qualifiers;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    // Not `auto`, which is `const` here: it goes out.
    InstanceIndex inner = elaboration.functionAt(reading.function_).instance;
    for (; inner != owner; inner = functionAround(*elaboration, inner)) {
        const qualifiers = elaboration.templateOf(inner).attributes.qualifiers;
        const isOther = (qualifiers & ~Qualifiers.immutable_) != 0
            && !elaboration.functionAt(indexOf(*elaboration, inner)).hasThis;
        if (isOther || (qualifiers & Qualifiers.shared_))
            reading.notImplemented(
                node,
                "a variable around a function with this qualifier",
            );
        if (qualifiers & Qualifiers.immutable_)
            return true;
    }
    return false;
}


// The place of `local`, for which `usesOuter` is true.
package size_t placeOfOuter(Reading)(
    ref Reading reading,
    in Local local,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.evaluation: stopNext;

    static if (!Reading.hasCode)
        return /*place*/ 0;
    else {
        const owner = functionOf(*reading.elaboration, local.function_);
        stopNext(reading, node, StoppedOperation.context);
        const frame = frameOfOuter(reading, owner, contextOf(reading, owner));
        if (!CodeWriter.isInFrame(local.place))
            return reading.behindAddressOf(frame, local.place);
        const place = CodeWriter.placeAfter(frame, local.place);
        return local.isRef
            ? CodeWriter.placeBehind(slotWith(reading, place))
            : place;
    }
}


// Notes that the function of `reading` calls the function `callee`, which gets
// a context. False when D refuses the call (`checkNestedReference` in
// `expressionsem.d`).
package bool reachesCallee(Reading)(
    ref Reading reading,
    in FunctionIndex callee,
    in NodeIndex node,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const caller = elaboration.functionAt(reading.function_).instance;
    const owner =
        scopeAround(*elaboration, elaboration.functionAt(callee).instance);
    if (owner == caller)
        return true;
    if (callee != reading.function_)
        elaboration.siblingCalls.put(SiblingCall(callee, reading.function_));
    return reachesFunction(reading, owner, node);
}


// Finds how the functions in the function of `reading` get its variables, at the
// end of its body. `start` is from the start of the body.
package void settleClosure(Reading)(ref Reading reading, in UsesMark start) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    // Most functions have no function in them and are in none.
    static if (Reading.hasCode)
        if (reading.givesFrame)
            return settleUses(reading, start);
    if (elaboration.outerUses.length != start._numUses)
        settleUses(reading, start);
}


private void settleUses(Reading)(ref Reading reading, in UsesMark start) {
    import snakebite.frontends.rules.functions: Finding;
    import snakebite.language.context.closure: needsClosure;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const index = reading.function_;
    checkEscapes(reading, start);
    // `auto`: it gets what it finds.
    auto facts = ClosureFacts!(typeof(*elaboration))(elaboration, index, start);
    const hasClosure = needsClosure(facts);
    // dmd says that the function allocates.
    if (hasClosure) {
        if (reading.promises.isNogc)
            reading.invalid;
        reading.findings.nogc = Finding.broken;
    }
    static if (Reading.hasCode)
        openCode(reading, start, hasClosure);
    dropUses(*elaboration, index, start);
}


// Stops when the result of the function of `reading` can have the address of a
// variable that `OuterUse._cannotEscape` is about: "escaping reference to outer
// local variable" of dmd (`checkReturnEscapeImpl` in `escape.d`).
private void checkEscapes(Reading)(ref Reading reading, in UsesMark start) {
    import snakebite.frontends.rules.layouts: hasPointers;
    import std.algorithm.searching: any;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const index = reading.function_;
    const function_ = elaboration.functionAt(index);
    const uses = elaboration.outerUses.items[start._numUses .. $];
    const isUser =
        uses.any!(use => use._user == index && use._cannotEscape);
    const returned = reading.findings.returnType;
    if (!isUser || returned.isNull)
        return;
    if (function_.returnsPlace || hasPointers(*elaboration, returned.get))
        reading.notImplemented(
            elaboration.templateOf(function_.instance).calledWith,
            "a result that can have the address of a `ref` variable of a"
                ~ " function around this one",
        );
}


// What `needsClosure` asks about the function `_outer`.
private struct ClosureFacts(Elaboration) {
    private Elaboration* _elaboration;
    private FunctionIndex _outer;
    // From the start of the outer function.
    private UsesMark _start;

    public auto users() {
        import std.algorithm.iteration: filter, map;

        const outer = _outer;
        return _elaboration.outerUses.items[_start._numUses .. $]
            .filter!(use => use.isOfVariableOf(outer))
            .map!(use => use._user);
    }

    public auto outwardFrom(in FunctionIndex function_) {
        // `auto`: it goes out.
        auto result = Outward!Elaboration(
            _elaboration,
            _elaboration.functionAt(function_).instance,
            _elaboration.functionAt(_outer).instance,
        );
        result.skipOthers;
        return result;
    }

    public auto callersOf(in FunctionIndex function_) {
        import std.algorithm.iteration: filter, map;

        return _elaboration.siblingCalls.items[_start._numCalls .. $]
            .filter!(call => call._callee == function_)
            .map!(call => call._caller);
    }

    public bool isMember(in FunctionIndex function_) {
        return _elaboration.functionAt(function_).hasThis;
    }

    // The rules stop at the address of a function in a function.
    public bool hasAddressTaken(in FunctionIndex) {
        return false;
    }

    public void requireFrom(in FunctionIndex function_) {
        foreach (each; outwardFrom(function_))
            foreach (ref open; _elaboration.openFunctions
                    .items[_start._numOpen .. $])
                if (open._index == each && open._variables.length != 0)
                    open._hasClosure = true;
    }
}


// The functions from the instance `_each` outward, up to `_outer`.
private struct Outward(Elaboration) {
    private Elaboration* _elaboration;
    private InstanceIndex _each;
    private InstanceIndex _outer;

    public bool empty() const {
        return _each.isNone || _each == _outer;
    }

    public FunctionIndex front() {
        return indexOf(*_elaboration, _each);
    }

    public void popFront() {
        _each = scopeAround(*_elaboration, _each);
        skipOthers;
    }

    // A struct with the function is no function.
    private void skipOthers() {
        while (!empty && _elaboration.templateOf(_each).hasMembers)
            _each = scopeAround(*_elaboration, _each);
    }
}


// Keeps the function of `reading` open if its code can change.
private void openCode(Reading)(
    ref Reading reading,
    in UsesMark start,
    in bool hasClosure,
) {
    import std.algorithm.searching: any;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const index = reading.function_;
    const uses = elaboration.outerUses.items[start._numUses .. $];
    // Only a function around this one can still ask for a closure.
    const isFinal = !hasClosure
        && !isInFunction(*elaboration, elaboration.functionAt(index).instance);
    if (isFinal && uses.any!(use => use.isOfVariableOf(index)))
        return elaboration.outerContexts.truncate(start._numContexts);
    OpenFunction open = {
        _index: index,
        _hasClosure: hasClosure,
        _contexts: elaboration.outerContexts
            .items[start._numContexts .. $].dup,
    };
    elaboration.outerContexts.truncate(start._numContexts);
    addVariables(open, uses);
    if (open._variables.length == 0) {
        reading.giveOwnContext(elaboration.functionAt(index).hasFirstWord);
        foreach (ref inner; elaboration.openFunctions
                .items[start._numOpen .. $])
            inner._writer.skipOuterFrame(slotsFor(inner, index));
    }
    if (open._variables.length != 0 || open._contexts.length != 0)
        elaboration.openFunctions.put(open);
}


// Adds the variables of the function `open` in `uses`.
private void addVariables(ref OpenFunction open, in OuterUse[] uses) {
    import std.algorithm.searching: any;

    foreach (use; uses) {
        if (!use.isOfVariableOf(open._index))
            continue;
        const variable = use._variable.get;
        open._hasFixedPlace = open._hasFixedPlace || use._staysInPlace;
        if (!open._variables.any!(each => each.place == variable.place))
            open._variables ~= variable;
    }
}


// The frame slots of `open` with the address of the variables of `owner`, the
// first one first.
private size_t[] slotsFor(ref OpenFunction open, in FunctionIndex owner) {
    import std.algorithm.searching: canFind;
    import std.algorithm.sorting: sort;

    size_t[] slots;
    foreach (context; open._contexts)
        if (context._owner == owner && !slots.canFind(context._slot))
            slots ~= context._slot;
    slots.sort;
    return slots;
}


// Takes back what only the function `index` needs. What a function around it
// has stays, and so do the calls.
private void dropUses(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
    in UsesMark start,
) {
    import std.algorithm.mutation: remove;

    const instance = elaboration.functionAt(index).instance;
    if (!isInFunction(elaboration, instance)) {
        elaboration.outerUses.truncate(start._numUses);
        elaboration.siblingCalls.truncate(start._numCalls);
        return;
    }
    const numKept = elaboration.outerUses.items[start._numUses .. $]
        .remove!(use => use._owner == index)
        .length;
    elaboration.outerUses.truncate(cast(uint) (start._numUses + numKept));
}


// Gives the function `index` the code of `writer`, or keeps it until the code
// is final. `start` is from the start of the body.
pragma(inline, true)
package void completeCode(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
    ref CodeWriter writer,
    in UsesMark start,
) {
    // Most functions have no open one in them and are not open.
    if (elaboration.openFunctions.length == start._numOpen)
        elaboration.complete(index, writer);
    else
        completeWithOpen(elaboration, index, writer, start);
}


// As above, when the function is open or has an open one in it.
pragma(inline, false)
private void completeWithOpen(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
    ref CodeWriter writer,
    in UsesMark start,
) {
    // `auto`: it gets the writer.
    auto last = &elaboration.openFunctions.items[$ - 1];
    if (last._index == index)
        last._writer = writer;
    else
        elaboration.complete(index, writer);
    if (isInFunction(elaboration, elaboration.functionAt(index).instance))
        return;
    // Not `auto`: they change.
    OpenFunction[] functions =
        elaboration.openFunctions.items[start._numOpen .. $];
    foreach (i, ref open; functions)
        if (open._hasClosure)
            moveToClosure(elaboration, open, functions[0 .. i]);
    foreach (ref open; functions)
        elaboration.complete(open._index, open._writer);
    elaboration.openFunctions.truncate(start._numOpen);
}


// Takes back what the code of an invalid function has for `completeCode`.
package void dropCode(Lookup)(
    ref Elaboration!Lookup elaboration,
    in UsesMark start,
) {
    elaboration.outerContexts.truncate(start._numContexts);
    elaboration.openFunctions.truncate(start._numOpen);
}


// Puts the variables of `owner` in a closure. The functions in it are in
// `inner`.
private void moveToClosure(Lookup)(
    ref Elaboration!Lookup elaboration,
    ref OpenFunction owner,
    OpenFunction[] inner,
) {
    import snakebite.language.context.closure: ClosureFrame;

    const function_ = elaboration.functionAt(owner._index);
    const node = elaboration.templateOf(function_.instance).calledWith;
    if (owner._hasFixedPlace)
        elaboration.scopeOf(function_.instance).notImplemented(
            node,
            "a closure with a variable that has a destructor, that the"
                ~ " function returns, or that its caller has",
        );
    ClosureFrame closure;
    foreach (ref variable; owner._variables)
        variable.closureOffset = closure.add(variable.facts);
    owner._writer.moveToClosure(
        owner._variables,
        closure,
        function_.hasFirstWord,
        node.value,
        StoppedOperation.context,
    );
    foreach (ref open; inner)
        open._writer
            .useOuterClosure(owner._variables, slotsFor(open, owner._index));
}


// The code of the function `index` for a run while the program compiles, if the
// function is open, or null. It stops where it needs a function around it.
package(snakebite.frontends) CodeWriter* openCodeOf(Lookup)(
    ref Elaboration!Lookup elaboration,
    in FunctionIndex index,
) {
    foreach (ref open; elaboration.openFunctions.items)
        if (open._index == index)
            return &open._writer;
    return null;
}
