module snakebite.frontends.rules.value;


private:


import snakebite.frontends.rules.downcasts: IsDowncast;
import snakebite.frontends.rules.ranges: Range;
import snakebite.frontends.rules.typetable: Type;
import snakebite.frontends.syntax.numbers: TextIndex;
import snakebite.frontends.syntax.representation:
    BasicType, isFloating, isIntegerOrVoid, isNumberOrVoid;
import std.bitmanip: bitfields;


// The types that D converts an expression to with no cast.
package struct Targets {
    package enum Answer {
        refused,
        permitted,
        // Only what dmd finds for the expression gives the answer, and this
        // frontend does not have it.
        undecided,
    }

    // Two sets with a bit for each type of the rules for functions: the types
    // that are permitted, and above them the types that are not refused. The
    // rules join the targets of a value for each operand, so one operation on
    // one small number does it for both sets.
    private uint _bits;

    // The number of bits of one set.
    private enum bitsOfSet = 16;
    private enum uint permittedTypes = (1U << bitsOfSet) - 1;

    package Answer answerFor(in BasicType type) const
        @safe @nogc nothrow pure
    {
        // A type that is no integer type has no bit in either set, also when its
        // number is more than the number of the bits.
        const permitted = _bits & permittedTypes;
        const possible = _bits >> bitsOfSet;
        if (permitted >> type & 1)
            return Answer.permitted;
        return possible >> type & 1 ? Answer.undecided : Answer.refused;
    }

    package void add(in BasicType type, in Answer answer)
        @safe @nogc nothrow pure
    in (type.isIntegerOrVoid)
    {
        const permittedBit = 1U << type;
        const possibleBit = permittedBit << bitsOfSet;
        final switch (answer) with (Answer) {
            case refused:
                break;
            case permitted:
                _bits |= permittedBit | possibleBit;
                break;
            case undecided:
                _bits |= possibleBit;
                break;
        }
    }

    // The same types, but none of them is certain.
    package Targets doubted() const @safe @nogc nothrow pure {
        return Targets(_bits & ~permittedTypes);
    }

    // The targets of both, or of one of them.
    package Targets opBinary(string op)(in Targets other) const
        @safe @nogc nothrow pure
    if (op == "&" || op == "|")
    {
        return Targets(mixin("_bits " ~ op ~ " other._bits"));
    }
}


// The targets of an expression because of what it was made of: D looks through
// a cast, and at each arm of `?:`. dmd folds the constants of the expression
// while it looks for an answer, and a folded constant has fewer targets: for
// example `cast(uint) -1` converts to `byte`, and 4294967295 does not. So the
// targets depend on what dmd has folded.
package struct Conversions {
    // With nothing folded.
    package Targets asWritten;
    // With the operand of the outermost cast folded.
    package Targets operandFolded;
    // With all folded.
    package Targets folded;
    package EnumTarget enum_;
}


// The enum that D converts an expression of another type to. D has no
// conversion from an integer to an enum, but it looks for a value of the enum
// in the expression: for an enum of `ubyte`, `cast(int) e` and `e & e` convert
// to the type of `e`. A value of an enum has one too: that of the expression
// after a cast to the type below the enum, which dmd makes with no cast.
package struct EnumTarget {
    @safe @nogc nothrow pure:

    package enum Match : ubyte {
        // There is no such enum.
        none,
        // It depends on what dmd has folded.
        undecided,
        // D converts the expression to the enum.
        converts,
        // All that D finds in the expression has the type of the enum.
        exact,
        // Folding takes the conversion to the other type away, so this is the
        // type of the folded expression, as for `true ? e : 0`.
        folded,
    }

    private enum uint numTypeBits = 29;
    static assert(Match.max <= uint.max >> numTypeBits);

    // The number of the type and, in the bits after it, the `Match`. A
    // value has one of these, so it is small.
    private uint _bits;

    package this(in Type type, in Match match)
    in (type.number < 1U << numTypeBits)
    {
        _bits = type.number | match << numTypeBits;
    }

    package Match match() const {
        return cast(Match) (_bits >> numTypeBits);
    }

    package bool isNone() const {
        return match == Match.none;
    }

    package bool isFolded() const {
        return match == Match.folded;
    }

    package Type type() const
    in (!isNone)
    {
        return Type.ofNumber(_bits & ((1U << numTypeBits) - 1));
    }

    package EnumTarget with_(in Match match) const {
        return isNone ? this : EnumTarget(type, match);
    }

    // The target as a number, which `ofNumber` makes a target again.
    package uint number() const {
        return _bits;
    }

    package static EnumTarget ofNumber(in uint number) {
        EnumTarget target;
        target._bits = number;
        return target;
    }
}


// Whether a value is true whatever the program does. The expression that gives
// it can still have effects.
package enum Truth : ubyte {
    unknown,
    alwaysFalse,
    alwaysTrue,
}


package Truth truthOf(in bool value) @safe @nogc nothrow pure {
    return value ? Truth.alwaysTrue : Truth.alwaysFalse;
}


// Whether D sees an expression as `a = b`, which it refuses as a condition: it
// is usually a `==` with a fault.
package enum Assignment : ubyte {
    none,
    // It is below a cast that hides it. But dmd folds the condition of a loop
    // before it looks for an assignment, and that can take the cast away.
    belowCast,
    // It is the arm of a `?:` that D does not choose. D refuses this too, but
    // for the condition of a loop.
    inDroppedArm,
    // One arm is as `belowCast`, and another one as `inDroppedArm`.
    belowCastAndDropped,
    itself,
}


// Whether D refuses such an expression as a condition that is not the one of a
// loop.
package bool isSeen(in Assignment assignment) @safe @nogc nothrow pure {
    return assignment >= Assignment.inDroppedArm;
}


// What a `?:` is whose arms are `first` and `second`, when D keeps both.
package Assignment assignmentOfBoth(in Assignment first, in Assignment second)
    @safe @nogc nothrow pure
{
    import std.algorithm.comparison: max, min;

    const less = min(first, second);
    const more = max(first, second);
    return less == Assignment.belowCast && more == Assignment.inDroppedArm
        ? Assignment.belowCastAndDropped
        : more;
}


// As `assignmentOfBoth`, when D always chooses the arm `chosen` and drops `other`.
package Assignment assignmentWithDropped(
    in Assignment chosen,
    in Assignment other,
) @safe @nogc nothrow pure {
    return chosen.assignmentOfBoth(
        other.isSeen ? Assignment.inDroppedArm : Assignment.none,
    );
}


// Where the storage of a value comes from.
package enum Origin : ubyte {
    other,
    // It was made for this value alone, so that a variable can take it. This is
    // the value of a literal with more than one part: D folds the constants of
    // one.
    new_,
    // It is new and the one of a literal of a struct, with each field in the
    // text: dmd takes a field of it for that text.
    structLiteral,
}


// What D says of an expression with no effect when nothing uses it.
package enum Unused : ubyte {
    // It is an error.
    refused,
    // It is a property of a value, such as `.length`: an error, also when the
    // value is one of a call. D looks only at the operation on the outside.
    ofProperty,
    // It is a variable that dmd made, as that of `foreach (i; 0 .. n)`, and D
    // permits it.
    ofTemporary,
    // It is a static member of a value, for which dmd makes `value, member`. D
    // permits it, also below a cast.
    ofComma,
    // An operator makes a call, so the rules for a call decide.
    ofCall,
}


// Whether the value names storage. A choice between places can use only the
// forms of access that each arm permits.
package enum Addressable : ubyte {
    no,
    // D did not say: this frontend stops where that has an effect.
    unknown,
    // A cast of a constant can lose its place when dmd folds it.
    untilFolded,
    yes,
}


package bool hasKnownAddress(in Addressable state) @safe @nogc nothrow pure {
    return state >= Addressable.untilFolded;
}


// Deduction asks dmd to keep the place of a reference argument when it folds
// an arm of a runtime choice. Ordinary calls fold the cast to a value.
package Addressable forCall(in Addressable state, in bool keepsPlace)
    @safe @nogc nothrow pure
{
    return state == Addressable.untilFolded && !keepsPlace
        ? Addressable.no
        : state;
}


// The answer for an expression that D can replace with the one that has the
// answer `ofPart`.
package Addressable doubted(in Addressable ofPart) @safe @nogc nothrow pure {
    return ofPart == Addressable.no ? Addressable.no : Addressable.unknown;
}


// Whose storage a value with an address is in: a `ref` to some of it cannot
// leave the function.
package enum Owner : ubyte {
    other,
    // It can be each of the others.
    unknown,
    // The argument of a `ref` parameter.
    caller,
    // A parameter or a variable of the function.
    function_,
}


// How an instruction gets to the storage of a value.
package enum Access : ubyte {
    direct,
    // Through a pointer that nothing changes. It can be null.
    behindPointer,
    // Through a pointer that is itself in a variable.
    behindVariable,
}


// How an expression gets to the storage of its value. dmd rewrites `&a[1]` for
// some of them while it analyses the program, and it cannot run the result.
package struct Path {
    package enum Kind : ubyte {
        other,
        // It is the name of a variable.
        variable,
        // It is `this`, which can be implicit.
        object,
        // A value that a function is called on and that no name has.
        receiver,
        // `*p`, which can be implicit.
        pointee,
        // The full value that a call or a `?:` gives a `ref` to.
        referent,
        // A field of another struct.
        field,
        // `p.field`, where `p` is a pointer.
        fieldOfPointee,
        // `a[i]`.
        element,
        // As above, for an array in a struct: `s.a[i]`.
        elementOfField,
        // `a[1]`, where `a` is a static array that is a variable.
        elementOfVariable,
        // As above, for an element of such an element.
        elementOfElement,
        // `a[i][1]` or `p.field[1]`.
        misplaced,
    }

    private Kind _kind;

    // The path to an element of a static array that has this path.
    package Path toElement(in bool isIndexConstant) const
        @safe @nogc nothrow pure
    {
        return Path(kindOfElement(isIndexConstant));
    }

    private Kind kindOfElement(in bool isIndexConstant) const
        @safe @nogc nothrow pure
    {
        if (!isIndexConstant)
            return isInStruct ? Kind.elementOfField : Kind.element;
        final switch (_kind) with (Kind) {
            case other, object, receiver, pointee, referent:
                return element;
            case field:
                return elementOfField;
            case variable:
                return elementOfVariable;
            case elementOfVariable, elementOfElement:
                return elementOfElement;
            case fieldOfPointee, element, elementOfField, misplaced:
                return misplaced;
        }
    }

    // The path to a field of a struct that has this path.
    package Path toField() const @safe @nogc nothrow pure {
        return Path(
            _kind == Kind.pointee ? Kind.fieldOfPointee : Kind.field,
        );
    }

    package bool isField() const @safe @nogc nothrow pure {
        return _kind == Kind.field || _kind == Kind.fieldOfPointee;
    }

    // Whether it is a field, or can be a part of one.
    package bool isInStruct() const @safe @nogc nothrow pure {
        return isField || _kind == Kind.elementOfField
            || _kind == Kind.misplaced;
    }

    package bool isVariable() const @safe @nogc nothrow pure {
        return _kind == Kind.variable;
    }

    package bool isObject() const @safe @nogc nothrow pure {
        return _kind == Kind.object;
    }

    package bool isReceiver() const @safe @nogc nothrow pure {
        return _kind == Kind.receiver;
    }

    // The path to what a function is called on, for that function. It has its
    // own reference to the value.
    package Path asReceiver() const @safe @nogc nothrow pure {
        if (isVariable)
            return this;
        return Path(isObject || isPointee ? Kind.pointee : Kind.receiver);
    }

    // Whether it is all of what an address refers to.
    package bool isPointee() const @safe @nogc nothrow pure {
        return _kind == Kind.pointee || _kind == Kind.referent;
    }

    // Whether dmd refuses the address of what has this path (`SymOffExp`).
    package bool isRefused() const @safe @nogc nothrow pure {
        return _kind == Kind.elementOfElement;
    }

    // Whether dmd adds the index to a pointer to the whole array. A use of the
    // result fails or ends dmd with a crash.
    package bool isMisplaced() const @safe @nogc nothrow pure {
        return _kind == Kind.misplaced;
    }
}


// The owner of what a value refers to that has parts that refer to storage of
// `left` and of `right`.
package Owner joined(in Owner left, in Owner right) @safe @nogc nothrow pure {
    if (left == right || right == Owner.other)
        return left;
    return left == Owner.other ? right : Owner.unknown;
}


// What the rules know of an expression after they read it: its type, and
// where its value is. No tree of the expression is kept.
package(snakebite.frontends) struct Value {
    @safe @nogc nothrow pure:

    private enum Location : ubyte {
        // No code gives the value: the expression has the type `void`, it is
        // not valid D, or nothing uses it.
        nowhere,
        // The expression cannot finish its evaluation.
        unreachable,
        constant,
        // At a storage operand of an instruction.
        stored,
        // An instruction makes the value, and its destination is not set yet.
        result,
    }

    // The bits of a constant, as `normalised` gives them, the storage operand
    // of a stored value, or the instruction that makes a result. For a constant
    // of a type that is not an integer it is what `bitsOf` gives. The rules
    // copy a value for each operand, so this is no `SumType`: such a field
    // makes D assign the whole value field by field and not as one block.
    private ulong _payload;
    package Type type;
    package Addressable addressable;
    package Owner owner;
    // Whose storage a slice or a pointer refers to, as far as D looks: it does
    // not look through a variable.
    package Owner points;
    private Location _location;
    // Whether the storage is that of a variable or of an element: the value
    // changes when that does, and no instruction may use the storage for
    // something else.
    package bool isShared;
    package Access access;
    // Whether the storage is all of that of a variable, and an instruction gets
    // to it with no pointer.
    package bool isVariable;
    package Origin origin;
    package Unused unused;
    // What the constant arms of a `?:` lose when code stores them as a number,
    // in one byte: see `maxSize`.
    package static struct Rounded {
        // The smallest floating point type that has the value of each arm.
        package enum Needed : ubyte { float_, double_, real_ }

        mixin(bitfields!(
            Needed, "needed", 2,
            // Whether a `float` made of the `double` is not the nearest one.
            bool, "isTwiceRounded", 1,
            // Whether a cast to another integer type can have changed an arm.
            bool, "isCast", 1,
            uint, "", 4,
        ));

        package bool isKnown() const @safe @nogc nothrow pure {
            return needed != Needed.float_ || isTwiceRounded;
        }

        // Whether `type`, a floating point one, does not have the value of an
        // arm.
        package bool isInexactIn(in BasicType type) const
            @safe @nogc nothrow pure
        {
            if (type == BasicType.float_)
                return needed > Needed.float_;
            return type == BasicType.double_ && needed > Needed.double_;
        }
    }
    package Rounded rounded;
    // Whether an instruction of native code makes this `float` or `double`. When
    // dmd tests such a value for zero, a NaN can be zero, and it can leave out
    // the cast that made the value. A variable and the result of a call or of an
    // assignment have no such fault.
    package enum Computed : ubyte {
        no,
        // It is a cast to a type with more bits, which is wrong only where the
        // value itself is the condition.
        widened,
        yes,
    }
    // In one byte: see `maxSize`.
    mixin(bitfields!(
        // Whether native code can have more bits of this `float` or `double`
        // than the type: see
        // `snakebite.language.operators.floating.keepsExcess`.
        bool, "hasExcess", 1,
        Computed, "computed", 2,
        // A conversion of such a value to a base class can use the operand of
        // the cast.
        IsDowncast, "isDowncast", 3,
        uint, "", 2,
    ));
    package Path path;
    // The values that an integer can have, or the lengths that a slice can
    // have. For the address of a constant text, the length of that text.
    package Range range;
    // The conversions that the type and the range do not show.
    package Conversions conversions;
    // Whether this is the value of a `?:`. D casts each arm of it alone.
    package bool isChoice;
    package Assignment assignment;
    // Whether a call that returns `ref` gave the place of the value.
    package bool isOfCall;
    // What D knows of the truth of a value that is no constant.
    private Truth _truth;

    // The rules copy a value often, and a copy of this size is a few
    // instructions and no call. An `in` parameter is such a copy too, so the
    // rules that run for most operands take a value with `in ref`, or with
    // `auto ref in` when they also get a new one.
    private enum maxSize = 64;
    static assert(Value.sizeof <= maxSize);

    // Whether the value is a cast of a constant. dmd does not fold it before a
    // conversion to a floating point type, and its type is enough there.
    package bool isOfCast() const @safe @nogc nothrow pure {
        return isConstant && !isChoice && conversions != Conversions.init;
    }

    // Calls and ref returns fold a cast of a constant variable into a value.
    package bool losesPlaceWhenFolded() const @safe @nogc nothrow pure {
        return addressable == Addressable.untilFolded;
    }

    package bool isNew() const {
        return origin != Origin.other;
    }

    package bool isLiteral() const {
        return origin == Origin.structLiteral;
    }

    // The same storage, for a use that does not find it by the name of a
    // variable.
    package Value withoutName() const {
        // Not `auto`, which is `const` here: it loses the name.
        Value value = this;
        value.isVariable = false;
        value.path = Path.init;
        return value;
    }

    package bool hasAddress() const {
        return addressable.hasKnownAddress;
    }

    package bool isAddressUnknown() const {
        return addressable == Addressable.unknown;
    }

    // The type of the expression after dmd folds it.
    package Type foldedType() const {
        return conversions.enum_.isFolded ? conversions.enum_.type : type;
    }

    // The value is a new one: it is not where the one from before was.
    package void dropAddress() {
        if (hasAddress)
            addressable = Addressable.no;
    }

    // The type without its qualifiers, for the rules of the operators: that of
    // the values of an enum. They have no value of the type of `null`, and it
    // stands for each type that is not a basic one.
    package BasicType basic() const {
        return type.basicOfValues;
    }

    // Whether the operators on integers take the value.
    package bool isInteger() const {
        return isTypedOperand && basic.isIntegerOrVoid;
    }

    package bool isFloating() const {
        return isTypedOperand && basic.isFloating;
    }

    // Whether the operators on numbers take the value.
    package bool isNumber() const {
        return isInteger || isFloating;
    }

    package static Value ofConstant(in ulong constant, in BasicType type) {
        import snakebite.frontends.rules.types: normalised;

        const bits = constant.normalised(type);
        Value value;
        value._payload = bits;
        value._location = Location.constant;
        value.type = Type(type);
        value.range = Range.ofConstant(bits, type);
        return value;
    }

    // The initial value of `type`, which is not a basic type. dmd does not
    // know such a value when it folds constants.
    package static Value ofInitial(in Type type) {
        Value value;
        value._location = Location.constant;
        value.type = type;
        return value;
    }

    // The constant of the floating point type `type` with the bits `bits`: see
    // `Meanings.bitsOf`.
    package static Value ofFloating(in ulong bits, in Type type) {
        // `auto`: it gets the bits.
        auto value = ofInitial(type);
        value._payload = bits;
        return value;
    }

    // The string constant of `type` with the text at `text`, or the initial
    // value of `type` for none. A static array has the text itself.
    package static Value ofText(in TextIndex text, in Type type) {
        import snakebite.frontends.rules.meanings: bitsOf;

        return ofBits(bitsOf(text), type);
    }

    // The constant of `type`, which is not a basic type, that has `bits` at
    // compile time: those of a text, or those of the number for an enum of
    // numbers.
    package static Value ofBits(in ulong bits, in Type type) {
        // `auto`: it gets the bits.
        auto value = ofInitial(type);
        value._payload = bits;
        return value;
    }

    package bool isText() const {
        return isConstant && !basic.isNumberOrVoid
            && _payload != 0;
    }

    // Whether this is a string constant that keeps its type: see
    // `keptTypeBit`.
    package bool keepsType() const {
        import snakebite.frontends.rules.meanings: keptTypeBit;

        return isText && (_payload & keptTypeBit) != 0;
    }

    // This value, which keeps its type from now on if it is a string constant.
    package Value withKeptType() const {
        import snakebite.frontends.rules.meanings: keptTypeBit;

        // Not `auto`, which is `const` here: it gets the bit.
        Value kept = this;
        if (isText)
            kept._payload |= keptTypeBit;
        return kept;
    }

    // The place of the text of a string constant.
    package TextIndex text() const
    in (isText)
    {
        import snakebite.frontends.rules.meanings: textOfBits;

        return textOfBits(_payload);
    }

    package static Value ofPlace(in size_t place, in BasicType type) {
        return ofPlace(place, Type(type));
    }

    // It is made for most operands, so there is no call for it.
    pragma(inline, true)
    package static Value ofPlace(in size_t place, in Type type) {
        Value value;
        value._payload = place;
        value._location = Location.stored;
        value.type = type;
        value.range = rangeOf(type);
        return value;
    }

    // The value of a literal, whose storage at `place` has no other use.
    package static Value ofNew(in size_t place, in Type type) {
        // `auto`: it gets the storage.
        auto value = ofPlace(place, type);
        value.origin = Origin.new_;
        return value;
    }

    // The value of a variable or of an element, whose storage is at `place`.
    // As `ofPlace`, there is no call for it.
    pragma(inline, true)
    package static Value ofStorage(in size_t place, in Type type) {
        return asStorage(ofPlace(place, type));
    }

    // A place in D whose evaluation cannot reach its storage.
    package static Value unreachableStorage(in Type type) {
        return asStorage(unreachable(type));
    }

    private static Value asStorage(Value value) @safe @nogc nothrow pure {
        value.isShared = true;
        value.addressable = Addressable.yes;
        return value;
    }

    // What `instruction` makes.
    package static Value ofResult(in Type type, in size_t instruction) {
        Value value;
        value._payload = instruction;
        value._location = Location.result;
        value.type = type;
        value.range = rangeOf(type);
        return value;
    }

    // Each value asks it, so there is no call for it.
    pragma(inline, true)
    private static Range rangeOf(in Type type) {
        const basic = type.basicOfValues;
        return basic.isIntegerOrVoid
            ? Range.of(basic)
            : Range.of(BasicType.ulong_);
    }

    // A value of `type` that nothing uses and that is no constant.
    package static Value unusedOf(in BasicType type) {
        Value value;
        value.type = Type(type);
        return value;
    }

    // The expression has `type`, but execution never reaches its result.
    package static Value unreachable(in Type type = Type(BasicType.noreturn_))
        @safe @nogc nothrow pure
    {
        return unreachable(type, rangeOf(type));
    }

    package static Value unreachable(in Type type, in Range range)
        @safe @nogc nothrow pure
    {
        Value value;
        value._location = Location.unreachable;
        value.type = type;
        value.range = range;
        return value;
    }

    // The same expression when evaluation cannot reach its result.
    package Value withoutStorage() const @safe @nogc nothrow pure {
        // Not `auto`, which keeps `const`: the expression loses its storage.
        Value value = this;
        value._payload = 0;
        value._location = Location.unreachable;
        return value;
    }

    // The same value at `place`, which is not the storage of a variable.
    package Value movedTo(in size_t place) const {
        // Not `auto`, which is `const` here: it gets the place.
        Value value = this;
        value._payload = place;
        value._location = Location.stored;
        value.isShared = false;
        value.access = Access.direct;
        value.origin = Origin.other;
        value.isOfCall = false;
        value.isDowncast = IsDowncast.no;
        value.dropAddress;
        value.owner = Owner.other;
        return value;
    }

    // The bytes of the value as one of `type`, which are the same.
    package Value reinterpreted(in Type type) const {
        // Not `auto`, which is `const` here: it gets the type.
        Value value = this;
        value.type = type;
        value.dropAddress;
        value.owner = Owner.other;
        return value;
    }

    // The same slice, whose length is always `length`.
    package Value withLength(in ulong length) const {
        // Not `auto`, which is `const` here: it gets the length.
        Value value = this;
        value.range = Range.ofConstant(length, BasicType.ulong_);
        return value;
    }

    // Whether the lengths that two slices can have include one that is equal.
    package bool canHaveLengthOf(in Value other) const {
        return range.least <= other.range.greatest
            && other.range.least <= range.greatest;
    }

    // The same value when its code is there but nothing uses it.
    package Value withNoUse() const {
        if (isConstant || isUnreachable)
            return this;
        // Not `auto`, which is `const` here.
        Value value = this;
        value._payload = 0;
        value._location = Location.nowhere;
        value.isShared = false;
        value.access = Access.direct;
        return value;
    }

    // The same value as a part of the storage of `other`.
    package Value withStorageOf(in Value other) const {
        // Not `auto`, which is `const` here: it gets the storage.
        Value value = this;
        value.isShared = other.isShared;
        value.access = other.access;
        return value;
    }

    // The same variable, whose storage is also at `place`: it gets there
    // through a pointer that nothing changes.
    package Value withFixedAddress(in size_t place) const {
        // Not `auto`, which is `const` here: it gets the place.
        Value value = this;
        value._payload = place;
        value.access = Access.behindPointer;
        return value;
    }

    // The same value, of which D knows the truth `truth`.
    package Value withTruth(in Truth truth) const
    in (!isConstant)
    {
        // Not `auto`, which is `const` here.
        Value value = this;
        value._truth = truth;
        return value;
    }

    package bool isConstant() const {
        return _location == Location.constant;
    }

    // Whether an instruction makes the value and has no destination.
    package bool isResult() const {
        return _location == Location.result;
    }

    // Whether D can use the expression as an operand of its declared type.
    package bool isTypedOperand() const @safe @nogc nothrow pure {
        return isUsable || (isUnreachable
            && !type.isAny(BasicType.void_) && !type.isAny(BasicType.noreturn_));
    }

    // Whether the expression produces a value that the code can use.
    package bool isUsable() const @safe @nogc nothrow pure {
        return _location != Location.nowhere && !isUnreachable;
    }

    package bool isUnreachable() const @safe @nogc nothrow pure {
        return _location == Location.unreachable;
    }

    // The bits of a constant, as `normalised` gives them.
    package ulong constant() const {
        import snakebite.failure.report: internalFailure;

        if (!isConstant)
            internalFailure("this value is not a constant");
        return _payload;
    }

    // The instruction that makes the value and has no destination.
    package size_t instruction() const {
        import snakebite.failure.report: internalFailure;

        if (!isResult)
            internalFailure("this value has a place");
        return _payload;
    }

    // Whether this value is where `other` is, or is the same constant.
    package bool hasPlaceOf(in Value other) const {
        return _location == other._location && _payload == other._payload;
    }

    // Whether the storage of the value is at `place`.
    package bool isAt(in size_t place) const {
        return _location == Location.stored && _payload == place;
    }

    // The storage operand of an instruction for the value.
    package size_t place() const {
        import snakebite.failure.report: internalFailure;

        if (_location != Location.stored)
            internalFailure("this value is not in the frame");
        return _payload;
    }

    package Truth truth() const {
        import snakebite.frontends.rules.meanings: isZeroOfBits;

        if (!isConstant)
            return _truth;
        return truthOf(
            basic.isFloating ? !isZeroOfBits(constant) : constant != 0,
        );
    }
}
