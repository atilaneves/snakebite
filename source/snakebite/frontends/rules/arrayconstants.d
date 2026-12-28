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
) {
    import snakebite.frontends.rules.checking: knownValue;
    import snakebite.frontends.rules.commontypes: Arm, armOf, commonTypeOf;
    import snakebite.frontends.rules.compiletime: valueMeaningOf;
    import std.typecons: Nullable;

    if (scope_.children(node).empty)
        scope_.notImplemented(node, "an empty array literal of no known type");
    // `auto`: each element can change it.
    auto common = Nullable!Type.init;
    foreach (child; scope_.children(node)) {
        const meaning = valueMeaningOf(elaboration, scope_, child);
        if (!meaning.isValue)
            return Meaning.invalid;
        const value = knownValue(elaboration, scope_, meaning, child);
        if (common.isNull) {
            common = value.type;
            continue;
        }
        common = commonTypeOf(
            elaboration,
            scope_,
            node,
            Arm(common.get),
            armOf(elaboration, value),
        );
        if (common.isNull)
            return Meaning.invalid;
    }
    // D drops the qualifiers of some elements.
    if (common.get.qualifiers != 0)
        scope_.notImplemented(node, "an array literal of `const` elements");
    const type = elaboration.arrayOf(common.get);
    return arrayMeaningAs(elaboration, scope_, node, type);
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
        const meaning = convertedMeaningAt(
            elaboration,
            scope_,
            child,
            element,
            isFieldInitializer,
        );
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
