// The rules for array literals.
//
// The type of a literal can depend on all of its elements, and the ones of an
// inner literal can depend on the use of the outer one. Each element is still
// read one time. The rules hold the numbers of a literal until they know the
// type of all of them. An element of type `noreturn` can take that type.
// For other elements the first one gives the type: D
// converts between such types only for some literals, and this frontend stops
// there.
module snakebite.frontends.rules.arrayliterals;


private:


import snakebite.frontends.rules.arrayconstants: arrayMeaning, arrayMeaningAs;
import snakebite.frontends.rules.elaboration: Elaboration;
import snakebite.frontends.rules.functions: Finding;
import snakebite.frontends.rules.reading: Wanted;
import snakebite.frontends.rules.typetable: isArray, Type, TypeTable;
import snakebite.frontends.rules.value: Access, Owner, Value;
import snakebite.frontends.syntax.numbers: NodeIndex;
import snakebite.frontends.syntax.representation: BasicType, Node;
import std.typecons: nullable, Nullable;


// The value of the array literal at `node` as one of the array `type`, or null
// when `type` is no array.
package Nullable!Value literalOf(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
) {
    if (!reading.elaboration.kindOf(type).isArray)
        return Nullable!Value.init;
    if (isForCompile(reading))
        return knownLiteral!arrayMeaningAs(reading, node, type).nullable;
    const wanted = reading.takeWanted;
    Choice choice;
    choice._type = type;
    const level = 0;
    // `auto`: a `Nullable` of a `const` value has another type.
    auto literal = typedLiteral(reading, node, choice, level, type, wanted);
    if (reading.isInvalid && canBeEach(reading, node, type))
        reading.notImplemented(node, "an array literal for each element");
    return literal.value.nullable;
}


// Whether dmd can give the array literal at `node` to each element of `type`,
// as in `int[][2] a = [1, 2];`, when it is no value of `type`.
private bool canBeEach(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
) {
    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (elaboration.kindOf(type) != TypeTable.Kind.staticArray)
        return false;
    const kind = elaboration.kindOf(elaboration.nextOf(type));
    const isOfArrays = kind == TypeTable.Kind.dynamicArray
        || kind == TypeTable.Kind.staticArray;
    const elements = reading.children(node);
    return isOfArrays && !elements.empty
        && reading.node(elements.front).kind != Node.Kind.arrayLiteral;
}


// The value of the array literal at `node`, whose use does not say its type.
package Value literalValue(Reading)(ref Reading reading, in NodeIndex node) {
    return literalAsOneOf(reading, node, []);
}


// Whether the program needs the expression that the rules read to compile, and
// no function has it.
private bool isForCompile(Reading)(ref Reading reading) {
    return !reading.elaboration.isInTypeof && !reading.source.isInTest
        && !reading.isOfBody;
}


// The value of the array literal at `node` in such an expression, which `rule`
// gives.
private Value knownLiteral(alias rule, Reading, Arguments...)(
    ref Reading reading,
    in NodeIndex node,
    in Arguments arguments,
) {
    import snakebite.frontends.rules.checking: knownValue;
    import snakebite.frontends.rules.images: hasOwnForm;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const meaning = rule(*elaboration, reading.source, node, arguments);
    if (!meaning.isValid)
        return reading.invalid;
    const value = knownValue(*elaboration, reading.source, meaning, node);
    // The text has the image of each element, and not what a program has.
    if (Reading.hasCode && value.isText && hasOwnForm(
        *elaboration,
        reading.source,
        elaboration.nextOf(value.type),
    ))
        reading.notImplemented(node, "an array constant that a program uses");
    return value;
}


// The value of the array literal at `node` as one of the first type of
// `candidates` that D converts it to, or with the type of its elements when
// there is no such type.
package Value literalAsOneOf(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type[] candidates,
)
in (candidates.length <= maxCandidates)
{
    return literalAndType(reading, node, candidates).value;
}


// As above, with the type that the elements alone give the literal.
package Literal literalAndType(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type[] candidates,
)
in (candidates.length <= maxCandidates)
{
    if (isForCompile(reading)) {
        const value = knownAsOneOf(reading, node, candidates);
        return reading.isInvalid
            ? Literal.init
            : Literal(value, knownLiteral!arrayMeaning(reading, node).type);
    }
    // `auto`: the elements choose the type.
    auto choice = choiceFor(reading, node, candidates);
    const level = 0;
    if (choice._type.isNull)
        return outerLiteral(reading, node, choice, level);
    const type = choice._type.get;
    return typedLiteral(reading, node, choice, level, type, Wanted.init);
}


// As above, for an expression that the program needs to compile.
private Value knownAsOneOf(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type[] candidates,
) {
    import snakebite.frontends.rules.checking: knownValue;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    foreach (candidate; candidates) {
        if (!elaboration.kindOf(candidate).isArray)
            continue;
        const meaning =
            arrayMeaningAs(*elaboration, reading.source, node, candidate);
        if (meaning.isValid)
            return knownValue(*elaboration, reading.source, meaning, node);
    }
    return knownLiteral!arrayMeaning(reading, node);
}


// An array literal that the rules read.
package struct Literal {
    package Value value;
    // The type that the elements give it, whatever its use needs.
    package Type own;
}


private bool isVoid(in Type type) @safe @nogc nothrow pure {
    return type.unqualified.isAny(BasicType.void_);
}


private bool isLiteral(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.mixins: unmixed;

    const kind = reading.node(node).kind;
    const isMixed = kind == Node.Kind.mixedPart
        && reading.node(unmixed(reading, node)).kind == Node.Kind.arrayLiteral;
    if (isMixed)
        reading.notImplemented(node, "a `mixin` that is an array literal");
    return kind == Node.Kind.arrayLiteral;
}


// An append takes a literal as an array or as one element.
private enum maxCandidates = 2;


// The type of an array literal and of the ones in it, which the first element
// that is no array literal can decide.
private struct Choice {
    // The types that the literal can get when that element converts, the first
    // one first. Each has as many arrays in each other as the literal has.
    private Type[maxCandidates] _candidates;
    private uint _numCandidates;
    // That element, or none.
    private NodeIndex _leaf;
    // How many array literals are around it.
    private uint _depth;
    // Null until it is known.
    private Nullable!Type _type;
    // Whether the elements alone gave the type.
    private bool _isOwn;

    // The type of a literal with `level` others around it.
    private Type typeAt(Lookup)(
        ref Elaboration!Lookup elaboration,
        in uint level,
    ) const {
        // Not `auto`, which is `const` here: it goes to the inner types.
        Type result = _type.get;
        foreach (_; 0 .. level)
            result = elaboration.nextOf(result);
        return result;
    }

    // The first element that is no array literal has the type `element`, and
    // `converts` says whether D converts that part of the literal to elements
    // of a type.
    private void decide(Lookup, Converts)(
        ref Elaboration!Lookup elaboration,
        in Type element,
        scope Converts converts,
    ) {
        foreach (candidate; _candidates[0 .. _numCandidates]) {
            _type = candidate;
            const target = elaboration.nextOf(typeAt(elaboration, _depth - 1));
            if (target.isVoid || converts(target))
                return;
        }
        takeOwn(elaboration, element);
    }

    private void takeOwn(Lookup)(
        ref Elaboration!Lookup elaboration,
        in Type element,
    ) {
        // Not `auto`, which is `const` here: it goes to the outer types.
        Type result = element;
        foreach (_; 0 .. _depth)
            result = elaboration.arrayOf(result);
        _type = result;
        _isOwn = true;
    }
}


private Choice choiceFor(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type[] candidates,
) {
    Choice choice;
    choice._leaf = firstLeaf(reading, node, /*level*/ 1, choice._depth);
    if (choice._leaf.isNone)
        choice._depth = depthOfEmpty(reading, node);
    foreach (candidate; candidates) {
        const form = formOf(reading, node, choice, candidate);
        if (form == Form.other)
            continue;
        if (form == Form.converts && choice._numCandidates == 0) {
            choice._type = candidate;
            return choice;
        }
        choice._candidates[choice._numCandidates++] = candidate;
    }
    if (choice._leaf.isNone)
        choice.takeOwn(*reading.elaboration, Type(BasicType.void_));
    return choice;
}


// The first part of the array literal at `node` that is no array literal, or
// none. `level` is how many literals are around the elements, and `depth` gets
// how many are around that part.
private NodeIndex firstLeaf(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in uint level,
    ref uint depth,
) {
    foreach (child; reading.children(node)) {
        if (!isLiteral(reading, child)) {
            depth = level;
            return child;
        }
        const leaf = firstLeaf(reading, child, level + 1, depth);
        if (!leaf.isNone)
            return leaf;
    }
    return NodeIndex.init;
}


// How many array literals are in each other at `node`, from the first element
// of each one on. There is nothing else in them.
private uint depthOfEmpty(Reading)(ref Reading reading, in NodeIndex node) {
    const elements = reading.children(node);
    return elements.empty ? 1 : 1 + depthOfEmpty(reading, elements.front);
}


// The element of the array literal at `node` that `leaf` is a part of.
private NodeIndex elementAround(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in NodeIndex leaf,
) {
    // `auto`: it goes to each element. A part of a node comes after it.
    auto result = NodeIndex.init;
    foreach (child; reading.children(node)) {
        if (child.value > leaf.value)
            break;
        result = child;
    }
    return result;
}


// What the number of arrays in each other says of a conversion.
private enum Form {
    other,
    // The first element that is no array literal decides.
    possible,
    converts,
}


private Form formOf(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Choice choice,
    in Type type,
) {
    import std.range: walkLength;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    // Not `auto`, which is `const` here: they go to the inner literals.
    NodeIndex literal = node;
    Type target = type;
    foreach (level; 1 .. choice._depth + 1) {
        const kind = elaboration.kindOf(target);
        const isStatic = kind == TypeTable.Kind.staticArray;
        if (!isStatic && kind != TypeTable.Kind.dynamicArray)
            return Form.other;
        if (isStatic && reading.children(literal).walkLength
                != elaboration.lengthOf(target))
            return Form.other;
        target = elaboration.nextOf(target);
        if (!isStatic && target.isVoid)
            return Form.converts;
        if (level == choice._depth)
            break;
        literal = choice._leaf.isNone
            ? reading.children(literal).front
            : elementAround(reading, literal, choice._leaf);
    }
    return choice._leaf.isNone ? Form.converts : Form.possible;
}


// Reads the array literal at `node`, whose type `choice` does not know yet: the
// element that decides is in it. `level` is how many literals are around it.
private Literal outerLiteral(Reading)(
    ref Reading reading,
    in NodeIndex node,
    ref Choice choice,
    in uint level,
) {
    const isOnStack = takeOnStack(reading);
    if (level + 1 == choice._depth)
        return innermostLiteral(reading, node, choice, isOnStack);
    const inner = outerLiteral(
        reading,
        elementAround(reading, node, choice._leaf),
        choice,
        level + 1,
    );
    if (reading.isInvalid)
        return Literal.init;
    const type = choice.typeAt(*reading.elaboration, level);
    const storage = storageFor(reading, node, type, isOnStack, Wanted.init);
    return writeElements(
        reading,
        node,
        type,
        storage,
        choice,
        level,
        Nullable!Literal(inner),
    );
}


private bool takeOnStack(Reading)(ref Reading reading) {
    const isOnStack = reading.isLiteralOnStack;
    reading.isLiteralOnStack = false;
    return isOnStack;
}


// As `outerLiteral`, for the literal around the element that decides.
private Literal innermostLiteral(Reading)(
    ref Reading reading,
    in NodeIndex node,
    ref Choice choice,
    in bool isOnStack,
) {
    import snakebite.frontends.rules.expressions:
        AllowsNoreturn, anyOperand, implicitlyConverted;
    import snakebite.frontends.rules.reading: canConvert;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const level = choice._depth - 1;
    const leaf = choice._leaf;
    const first = reading.readFolded(
        leaf, () => anyOperand(reading, leaf, AllowsNoreturn.yes),
    );
    if (reading.isInvalid)
        return Literal.init;
    const isHeld = first.type.isNumber || first.type.isAny(BasicType.noreturn_);
    scope truncated = elaboration.heldNumbers.truncatedAtEnd;
    const held = isHeld
        ? holdNumbers(reading, node, leaf, first)
        : HeldNumbers.init;
    const value = isHeld ? first : reading.settled(first);
    if (reading.isInvalid)
        return Literal.init;
    const own = isHeld ? held._common : first.type;
    choice.decide(
        *elaboration,
        own,
        (in Type element) => isHeld
            ? held.canBecome(reading, element)
            : canConvert(reading, value, element, leaf),
    );

    const type = choice.typeAt(*elaboration, level);
    // An array of `void` gets its type after the literal has its elements.
    const typed =
        elaboration.nextOf(type).isVoid ? elaboration.arrayOf(own) : type;
    const canFinish = !isHeld || held.canFinish(reading);
    const storage = storageFor(
        reading, node, typed, isOnStack, Wanted.init, canFinish,
    );
    const literal = isHeld
        ? writeNumbers(reading, node, typed, storage, held, canFinish)
        : writeElements(
            reading,
            node,
            typed,
            storage,
            choice,
            level,
            Nullable!Literal(Literal(value, own)),
        );
    return Literal(
        implicitlyConverted(reading, literal.value, type, node),
        literal.own,
    );
}


// Reads the array literal at `node`, which has the type that `choice` knows.
// `level` is how many literals are around it.
private Literal typedLiteral(Reading)(
    ref Reading reading,
    in NodeIndex node,
    ref Choice choice,
    in uint level,
    in Type type,
    in Wanted wanted,
) {
    import snakebite.frontends.rules.expressions: implicitlyConverted;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (elaboration.nextOf(type).isVoid && !reading.children(node).empty) {
        if (elaboration.kindOf(type) == TypeTable.Kind.staticArray)
            reading.notImplemented(
                node,
                "an array literal as a static array of `void`",
            );
        // No element has this type: the slice gets it after the literal.
        const own = literalValue(reading, node);
        return Literal(
            implicitlyConverted(reading, own, type, node),
            own.type,
        );
    }
    const isOnStack = takeOnStack(reading);
    const storage = storageFor(reading, node, type, isOnStack, wanted);
    return reading.isInvalid
        ? Literal.init
        : writeElements(
            reading,
            node,
            type,
            storage,
            choice,
            level,
            /*first*/ Nullable!Literal.init,
        );
}


// Where the elements of an array literal go.
private struct Storage {
    // The literal: a new static array, or a slice.
    private Value _value;
    // The place of the first element.
    private size_t _elements;
}


// Makes the storage of the array literal at `node`, which has the type `type`.
// `wanted` says where the value goes.
private Storage storageFor(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
    in bool isOnStack,
    in Wanted wanted,
    in bool canFinish = true,
) {
    import snakebite.backends.bytecode.writer: CodeWriter;
    import snakebite.frontends.rules.calls: callOfObject;
    import snakebite.frontends.rules.expressions: checkRunnable;
    import snakebite.frontends.rules.lifetimes: hasLifetime;
    import snakebite.frontends.rules.returns: IsConstructed, placeForNew;
    import snakebite.language.call.druntimehook: ObjectMember;
    import snakebite.language.layout.arraystorage: ArrayStorage, arrayStorage;
    import snakebite.native.value:
        arrayLengthOffset, arrayPointerOffset, TypeFacts;
    import std.range: walkLength;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const numElements = reading.children(node).walkLength;
    if (elaboration.kindOf(type) == TypeTable.Kind.staticArray) {
        if (numElements != elaboration.lengthOf(type))
            reading.notImplemented(
                node,
                "an array literal with another length than its static array",
            );
        if (!canFinish)
            return Storage(Value.unreachable(type));
        checkRunnable(reading, Value.ofInitial(type), node);
        const place = placeForNew(reading, wanted, type, IsConstructed.no);
        return Storage(Value.ofNew(place, type), place);
    }
    const storage = arrayStorage(numElements, isOnStack);
    if (storage == ArrayStorage.empty)
        return Storage(Value.ofInitial(type));
    if (storage == ArrayStorage.lowering)
        reading.findings.nogc = Finding.broken;
    if (!canFinish)
        return Storage(Value.unreachable(type));

    checkRunnable(reading, Value.ofInitial(type), node);
    const element = elaboration.nextOf(type);
    const slice = reading.temporary(type);
    const pointer = slice + arrayPointerOffset;
    reading.loadWord(slice + arrayLengthOffset, numElements);
    const value = Value.ofPlace(slice, type).withLength(numElements);
    if (storage == ArrayStorage.temporary) {
        if (hasLifetime(reading, element))
            reading.notImplemented(
                node,
                "an array literal of such elements in a comparison",
            );
        const place =
            reading.temporary(elaboration.staticArrayOf(element, numElements));
        reading.loadAddress(pointer, place);
        return Storage(value, place);
    }
    const Type[1] types = [element.unqualified];
    const Value[1] arguments =
        [Value.ofConstant(numElements, BasicType.ulong_)];
    const memory = callOfObject(
        reading,
        node,
        ObjectMember._d_arrayliteralTX,
        types,
        arguments,
    );
    if (reading.isInvalid)
        return Storage.init;
    const settled = reading.settled(memory);
    reading.copyValue(pointer, settled.place, TypeFacts.pointer.size);
    return Storage(value, CodeWriter.placeBehind(pointer));
}


// Writes the elements of the array literal at `node`, of the type `type`, to
// `storage`. `first` is the first one that is not `[]` when the rules read it
// already.
private Literal writeElements(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
    in Storage storage,
    ref Choice choice,
    in uint level,
    Nullable!Literal first,
) {
    import snakebite.backends.bytecode.writer: CodeWriter;
    import snakebite.frontends.rules.expressions:
        AllowsNoreturn, anyOperand, implicitlyConverted;
    import snakebite.frontends.rules.lifetimes: constructPart;
    import snakebite.frontends.rules.value: joined;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const element = elaboration.nextOf(type);
    const size = reading.factsOf(element).size;
    // `auto`: each element can change it.
    auto points = Owner.other;
    Nullable!Type common;
    bool hasEmpty;
    bool isUnreachable;
    size_t offset;
    foreach (child; reading.children(node)) {
        if (reading.isInvalid)
            return Literal.init;
        const place = CodeWriter.placeAfter(storage._elements, offset);
        const isLiteral = isLiteral(reading, child);
        const isEmpty = isLiteral && reading.children(child).empty;
        // `auto`: it gets the element.
        auto part = Literal.init;
        if (!isEmpty && !first.isNull) {
            part = first.get;
            first.nullify;
        } else {
            const wanted = element.isNumber
                ? Wanted.init
                : Wanted(Wanted.Taker.part, place);
            if (isLiteral)
                part = innerLiteral(
                    reading,
                    child,
                    choice,
                    level + 1,
                    element,
                    wanted,
                );
            else {
                reading.wanted = wanted;
                part.value = reading.readFolded(
                    child, () => anyOperand(reading, child, AllowsNoreturn.yes),
                );
                part.own = part.value.type;
            }
        }
        if (reading.isInvalid)
            return Literal.init;
        const isBottom = part.own.isAny(BasicType.noreturn_);
        if ((part.value.type.isNumber || isBottom) && !hasEmpty && common.isNull) {
            scope truncated = elaboration.heldNumbers.truncatedAtEnd;
            const held = holdNumbers(reading, node, child, part.value);
            // The literal beside this one gave the type.
            if (choice._isOwn && held._common != element)
                stopAtTwoTypes(reading, child);
            return reading.isInvalid
                ? Literal.init
                : writeNumbers(
                    reading, node, type, storage, held, held.canFinish(reading),
                );
        }
        // `[]` takes the type of the other elements.
        hasEmpty = hasEmpty || isEmpty;
        if (!isEmpty && !isBottom) {
            if (part.value.isNumber
                    || (!common.isNull && common.get != part.own))
                stopAtTwoTypes(reading, child);
            common = part.own;
        }
        const value = implicitlyConverted(reading, part.value, element, child);
        if (reading.isInvalid)
            return Literal.init;
        isUnreachable = isUnreachable || value.isUnreachable;
        if (!isUnreachable)
            constructPart(reading, value, place, child);
        else
            reading.settled(value);
        points = points.joined(value.points);
        offset += size;
    }
    const none = Type(BasicType.void_);
    const own = common.get(hasEmpty ? elaboration.arrayOf(none) : none);
    checkOwn(reading, node, choice, element, own, hasEmpty);
    return Literal(
        isUnreachable
            ? Value.unreachable(type) : completed(reading, node, storage, points),
        elaboration.arrayOf(own),
    );
}


// Stops when D can give the array literal at `node` elements of another type
// than `element`, or can refuse it. `own` is the type that its elements give.
private void checkOwn(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Choice choice,
    in Type element,
    in Type own,
    in bool hasEmpty,
) {
    import snakebite.frontends.rules.typeconversions: conversionOf, Match;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    const isEmpty = own == elaboration.arrayOf(Type(BasicType.void_));
    if (choice._isOwn && !own.isVoid && !isEmpty && own != element)
        stopAtTwoTypes(reading, node);
    // D gives `[]` the type of the others, and then it is no literal that
    // converts to another type.
    if (hasEmpty && !isEmpty
            && conversionOf(*elaboration, own, element) == Match.none)
        reading.notImplemented(
            node,
            "`[]` in an array literal that D converts",
        );
}


private noreturn stopAtTwoTypes(Reading)(
    ref Reading reading,
    in NodeIndex node,
) {
    reading.notImplemented(node, "an array literal with elements of two types");
}


// Reads the array literal at `node` as an element of the type `element` of
// another one.
private Literal innerLiteral(Reading)(
    ref Reading reading,
    in NodeIndex node,
    ref Choice choice,
    in uint level,
    in Type element,
    in Wanted wanted,
) {
    if (reading.elaboration.kindOf(element).isArray)
        return typedLiteral(reading, node, choice, level, element, wanted);
    const own = literalValue(reading, node);
    return Literal(own, own.type);
}


// The value of the array literal at `node`, whose elements are in `storage`.
// `points` is the owner of what they refer to.
private Value completed(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Storage storage,
    in Owner points,
) {
    import snakebite.frontends.rules.lifetimes: addUnowned;

    // Not `auto`, which is `const` here: it gets the owner.
    Value result = storage._value;
    result.points = points;
    if (result.isNew)
        addUnowned(reading, result, node);
    return result;
}


// The numbers of an array literal, which `Elaboration.heldNumbers` has.
private struct HeldNumbers {
    private uint _first;
    private uint _end;
    // The type of a `?:` with all of them.
    private Type _common;
    // Whether they have more than one type.
    private bool _isMixed;

    private bool canFinish(Reading)(ref Reading reading) const {
        import std.algorithm.searching: any;

        return !reading.elaboration.heldNumbers.items[_first .. _end]
            .any!(element => element.value.isUnreachable);
    }

    // Whether D converts each of them to `type`. No code does it.
    private bool canBecome(Reading)(ref Reading reading, in Type type) const {
        import snakebite.frontends.rules.checking: checkingOf;
        import std.algorithm.searching: all;
        import std.range: iota;

        // `auto`: the rules change it.
        auto trial = checkingOf(*reading.elaboration, reading.source);
        return iota(_first, _end)
            .all!(index => !converted(trial, index, type).isNull);
    }

    // The number `index` as one of the type `type`, or null when D does not
    // convert it. D converts it to the type of a `?:` with the numbers before
    // it, then to the type of a `?:` with all of them, and then to `type`. So
    // the -1 in `[4u, -1, 3L]` is 4294967295.
    private Nullable!Value converted(Reading)(
        ref Reading reading,
        in uint index,
        in Type type,
    ) const {
        import snakebite.frontends.rules.expressions:
            castTo, implicitlyConverted;
        import snakebite.frontends.rules.reading: canConvert;
        import snakebite.frontends.syntax.representation: isFloating;

        const number = reading.elaboration.heldNumbers[index];
        if (number.value.isUnreachable)
            return implicitlyConverted(reading, number.value, type, number.node)
                .nullable;
        // Not `auto`, which is `const` here: it gets the conversions.
        Value value = number.value;
        bool isCast;
        if (!number.merged.isNull) {
            isCast = number.merged.get != value.basic;
            value = castTo(reading, value, number.merged.get);
        }
        if (_isMixed && _common.basicOfValues != value.basic) {
            value = isCast
                ? castTo(reading, value, _common.basic)
                : implicitlyConverted(reading, value, _common, number.node);
            isCast = true;
        }
        if (reading.isInvalid || value.type == type)
            return Nullable!Value(value);
        // D looks at the value of a constant, but not of a cast of one.
        if (isCast && value.isInteger && type.isBasic
                && type.basic.isFloating) {
            // `auto`: it gets the qualifiers.
            auto floating = castTo(reading, value, type.basic);
            floating.type = type;
            return floating.nullable;
        }
        return canConvert(reading, value, type, number.node)
            ? implicitlyConverted(reading, value, type, number.node).nullable
            : Nullable!Value.init;
    }
}


// A number that is an element of an array literal.
package struct HeldNumber {
    package Value value;
    package NodeIndex node;
    // The type of a `?:` with this one and the ones before it, when it is not
    // the type of this one.
    package Nullable!BasicType merged;
}


// Reads the elements of the array literal at `node` from the one at `first` on,
// which has the value `value`, a number.
private HeldNumbers holdNumbers(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in NodeIndex first,
    in Value value,
) {
    import snakebite.frontends.rules.expressions: AllowsNoreturn, anyOperand;

    // `auto`: the rules change it.
    auto elaboration = reading.elaboration;
    if (reading.firstChild(node) != first)
        stopAtTwoTypes(reading, node);
    HeldNumbers held;
    held._first = elaboration.heldNumbers.length;
    held._common = value.type;
    // Known when a variable needs it.
    Nullable!NodeIndex lastChange;
    foreach (child; reading.children(node)) {
        if (isLiteral(reading, child))
            stopAtTwoTypes(reading, child);
        const isFirst = child == first;
        const number = isFirst ? value : reading.readFolded(
            child, () => anyOperand(reading, child, AllowsNoreturn.yes),
        );
        if (reading.isInvalid)
            return HeldNumbers.init;
        auto merged = Nullable!BasicType.init;
        if (held._common.isAny(BasicType.noreturn_))
            held._common = number.type;
        else if (number.type != held._common
                && !number.type.isAny(BasicType.noreturn_)) {
            held._common = mergedType(reading, held._common, number, child);
            if (reading.isInvalid)
                return HeldNumbers.init;
            held._isMixed = true;
            merged = held._common.basic;
        }
        const kept = keptNumber(reading, node, child, number, lastChange);
        elaboration.heldNumbers.put(HeldNumber(kept, child, merged));
    }
    held._end = elaboration.heldNumbers.length;
    return held;
}


// `value`, the element at `child` of the array literal at `node`, where the
// elements after it cannot change it. `lastChange` gets the last element that
// can change a variable, or none.
private Value keptNumber(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in NodeIndex child,
    in Value value,
    ref Nullable!NodeIndex lastChange,
) {
    import snakebite.frontends.rules.order: canAssign;

    if (!value.isShared || !Reading.hasCode)
        return reading.settled(value);
    // The load can fail, and then nothing after it runs.
    if (value.access != Access.direct)
        return reading.owned(value);
    if (lastChange.isNull) {
        lastChange = NodeIndex.init;
        foreach (element; reading.children(node))
            if (canAssign(reading, element))
                lastChange = element;
    }
    const canChange =
        !lastChange.get.isNone && lastChange.get.value > child.value;
    return canChange ? reading.owned(value) : value;
}


// Writes `held`, the elements of the array literal at `node`, of the type
// `type`, to `storage`.
private Literal writeNumbers(Reading)(
    ref Reading reading,
    in NodeIndex node,
    in Type type,
    in Storage storage,
    in HeldNumbers held,
    in bool canFinish,
) {
    import snakebite.backends.bytecode.writer: CodeWriter;
    import snakebite.frontends.rules.lifetimes: constructPart;

    const element = reading.elaboration.nextOf(type);
    const size = canFinish ? reading.factsOf(element).size : 0;
    size_t offset;
    foreach (index; held._first .. held._end) {
        const value = held.converted(reading, index, element);
        if (value.isNull)
            reading.invalid;
        if (reading.isInvalid)
            return Literal.init;
        if (canFinish)
            constructPart(
                reading,
                value.get,
                CodeWriter.placeAfter(storage._elements, offset),
                reading.elaboration.heldNumbers[index].node,
            );
        offset += size;
    }
    return Literal(
        canFinish
            ? completed(reading, node, storage, Owner.other)
            : Value.unreachable(type),
        reading.elaboration.arrayOf(held._common),
    );
}


// The type of a `?:` with a value of the type `before` and `value`, which has
// another type.
private Type mergedType(Reading)(
    ref Reading reading,
    in Type before,
    in Value value,
    in NodeIndex node,
) {
    import snakebite.frontends.rules.commontypes: commonTypeOfNumbers;

    if (!before.isNumber || !value.isNumber)
        stopAtTwoTypes(reading, node);
    const common = commonTypeOfNumbers(before, value.type);
    if (common.isNull)
        reading.invalid;
    return common.get(before);
}


// Whether an element of the array literal at `node` has a side effect. The
// elements get no code.
package bool hasEffects(Reading)(ref Reading reading, in NodeIndex node) {
    import snakebite.frontends.rules.expressions: anyOperand;

    foreach (child; reading.children(node)) {
        // The memory of a literal is not an effect.
        if (reading.node(child).kind == Node.Kind.arrayLiteral) {
            if (hasEffects(reading, child))
                return true;
            continue;
        }
        const start = reading.mark;
        anyOperand(reading, child);
        const hasEffect = reading.hasEffectSince(start);
        reading.discardSince(start);
        if (hasEffect)
            return true;
    }
    return false;
}
