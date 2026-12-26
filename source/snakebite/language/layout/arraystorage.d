module snakebite.language.layout.arraystorage;


private:


// Where the code of an array literal that runs has its elements: see
// `visitArrayLiteral` in the glue layer of dmd.
public enum ArrayStorage {
    // It has no element.
    empty,
    temporary,
    // Memory that druntime allocates.
    lowering,
}


// The storage of a literal with `numElements` elements. `isOnStack` says that
// nothing can refer to the elements after the expression.
public ArrayStorage arrayStorage(in size_t numElements, in bool isOnStack)
    @safe @nogc nothrow pure
{
    if (numElements == 0)
        return ArrayStorage.empty;
    return isOnStack ? ArrayStorage.temporary : ArrayStorage.lowering;
}
