module snakebite.frontends.rules.arrayconstants;


// Array literals whose value the program needs to compile.
private:


import snakebite.frontends.rules.elaboration: Elaboration, Scope;
import snakebite.frontends.rules.meanings: Meaning;
import snakebite.frontends.rules.typetable: Type, TypeTable;
import snakebite.frontends.syntax.numbers: NodeIndex;


// What the array literal at `node` means when its use does not say which type
// it has.
package Meaning arrayMeaning(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    imported!"snakebite.frontends.rules.evaluation".PreparedEvaluation* prepared = null,
) {
    import snakebite.frontends.rules.checking: knownValue;
    import snakebite.frontends.rules.commontypes: Arm, armOf, commonTypeOf;
    import snakebite.frontends.rules.compiletime: valueMeaningOf;
    import snakebite.frontends.rules.evaluation: PreparedElement, PreparedEvaluation;
    import std.algorithm.mutation: move;
    import std.range: walkLength;
    import std.typecons: Nullable;

    if (scope_.children(node).empty)
        scope_.notImplemented(node, "an empty array literal of no known type");
    // `auto`: each element can change it.
    auto common = Nullable!Type.init;
    size_t numRead;
    const numElements = prepared is null ? 0 : scope_.children(node).walkLength;
    // `auto`: each read stores the value or its code here.
    auto elements = prepared is null ? null : new PreparedElement[numElements];
    bool hasCode;
    foreach (child; scope_.children(node)) {
        PreparedEvaluation code;
        const canWait = prepared !is null;
        // `auto`: a child can write its code here.
        auto childCode = canWait ? &code : null;
        const meaning = valueMeaningOf(
            elaboration, scope_, child, Nullable!Type.init, childCode,
        );
        const waits = canWait && meaning.isRuntime;
        if (!meaning.isValue && !waits)
            return Meaning.invalid;
        const element = waits
            ? elaboration.runtimeTypeOf(meaning)
            : elaboration.valueOf(meaning).type;
        if (waits) {
            // `auto`: the array keeps the child's code until it runs.
            auto kept = new PreparedEvaluation;
            *kept = code.move;
            elements[numRead++] = kept;
            hasCode = true;
        } else if (canWait) {
            elements[numRead++] = meaning;
        }
        if (common.isNull) {
            common = element;
            continue;
        }
        const arm = waits
            ? Arm(element)
            : armOf(elaboration, knownValue(elaboration, scope_, meaning, child));
        common = commonTypeOf(
            elaboration,
            scope_,
            node,
            Arm(common.get),
            arm,
        );
        if (common.isNull)
            return Meaning.invalid;
    }
    // D drops the qualifiers of some elements.
    if (common.get.qualifiers != 0)
        scope_.notImplemented(node, "an array literal of `const` elements");
    const type = elaboration.arrayOf(common.get);
    if (prepared is null)
        return arrayMeaningAs(elaboration, scope_, node, type);
    return hasCode
        ? prepared.array(type, elements)
        : arrayFromElements(elaboration, scope_, node, type, elements);
}


// What the array literal at `node` means as one of `type`, a dynamic or a
// static array. When `isFieldInitializer` is true, the elements also give
// the initial data of the field.
package Meaning arrayMeaningAs(Lookup)(
    ref Elaboration!Lookup elaboration,
    in Scope scope_,
    in NodeIndex node,
    in Type type,
    in bool isFieldInitializer = false,
) {
    import snakebite.frontends.rules.checking: convertedMeaningAt;
    const element = elaboration.nextOf(type);
    return arrayImage(elaboration, scope_, node, type, (in NodeIndex child) =>
        convertedMeaningAt(elaboration, scope_, child, element, isFieldInitializer)
    );
}


// Makes the image from values whose names were bound during declaration analysis.
package Meaning arrayFromElements(Lookup)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".NodeIndex node,
    in imported!"snakebite.frontends.rules.typetable".Type type,
    imported!"snakebite.frontends.rules.evaluation".PreparedElement[] elements,
) {
    import snakebite.frontends.rules.checking: convertedMeaning;
    import snakebite.frontends.rules.evaluation: executePrepared, PreparedEvaluation;
    import std.sumtype: match;

    const element = elaboration.nextOf(type);
    size_t next;
    return arrayImage(elaboration, scope_, node, type, (in NodeIndex child) {
        const meaning = elements[next++].match!(
            (in Meaning value) => value,
            (PreparedEvaluation* code) =>
                executePrepared(elaboration, scope_, child, *code),
        );
        return convertedMeaning(elaboration, scope_, meaning, element, child);
    });
}


private Meaning arrayImage(Lookup, Read)(
    ref Elaboration!Lookup elaboration,
    in imported!"snakebite.frontends.rules.elaboration".Scope scope_,
    in imported!"snakebite.frontends.syntax.numbers".NodeIndex node,
    in imported!"snakebite.frontends.rules.typetable".Type type,
    scope Read read,
) {
    import snakebite.frontends.rules.images: ofElements;
    import snakebite.frontends.rules.initials: writeImage;
    import snakebite.frontends.rules.layouts: factsOf;
    import std.range: walkLength;

    const length = scope_.children(node).walkLength;
    const isStatic = elaboration.kindOf(type) == TypeTable.Kind.staticArray;
    if (isStatic && length != elaboration.lengthOf(type))
        scope_.notImplemented(
            node,
            "an array literal with another length than its static array",
        );
    const element = elaboration.nextOf(type);
    const size = factsOf(elaboration, scope_, element).size;
    // `auto`: it gets its bytes.
    auto image = new ubyte[length * size];
    size_t start;
    foreach (child; scope_.children(node)) {
        const meaning = read(child);
        if (!meaning.isValue)
            return Meaning.invalid;
        const value = elaboration.valueOf(meaning);
        writeImage(
            elaboration,
            scope_,
            value,
            image[start .. start + size],
        );
        start += size;
    }
    return elaboration.ofValue(ofElements(elaboration, scope_, type, image));
}
