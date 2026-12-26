module snakebite.language.layout.arrayliteral;


private:

import snakebite.frontend.typefacts: typeFacts;


import snakebite.language.layout.arraystorage: arrayStorage, ArrayStorage;
import snakebite.native.value: TypeFacts;


public struct ArrayLiteralPlan {
    import snakebite.frontend.ast: Type;

    public alias Storage = ArrayStorage;
    public enum Result { slice, pointer, value }

    public Storage storage;
    public Result result;
    public Type elementType;
    public TypeFacts elementFacts;
    public size_t count;
    public size_t bytes;
}

public ArrayLiteralPlan planArrayLiteral(
    imported!"snakebite.frontend.ast".ArrayLiteralExp expression,
    imported!"snakebite.frontend.ast".FuncDeclaration function_,
) {
    import snakebite.frontend.ast: FileType, nextOf, Tarray, Tpointer, Tsarray,
        Tvoid, Type;
    import snakebite.frontend.typefacts: baseType;
    import snakebite.frontend.dmd.functions: moduleOf;

    auto type = expression.type.baseType; // DMD element types remain mutable.
    const kind = type.ty;
    assert(kind == Tarray || kind == Tpointer || kind == Tsarray);
    auto elementType = type.nextOf;
    // DMD's glue executes void[n] initializers as ubyte[n].
    if (kind == Tsarray && elementType.baseType.ty == Tvoid)
        elementType = Type.tuns8;

    ArrayLiteralPlan plan;
    plan.result = kind == Tarray ? ArrayLiteralPlan.Result.slice
        : kind == Tpointer ? ArrayLiteralPlan.Result.pointer
        : ArrayLiteralPlan.Result.value;
    plan.elementType = elementType;
    plan.elementFacts = typeFacts(elementType);
    plan.count = expression.elements is null ? 0 : expression.elements.length;
    plan.bytes = plan.count * plan.elementFacts.size;
    // Scope-local and equality transforms can set onstack after lowering.
    const isOnStack = expression.onstack || kind == Tsarray
        || (moduleOf(function_).filetype == FileType.c && kind == Tpointer);
    plan.storage = arrayStorage(plan.count, isOnStack);
    return plan;
}
