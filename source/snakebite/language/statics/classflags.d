module snakebite.language.statics.classflags;


private:


import object: TypeInfo_Class;


// What the flags of the class information of a class or an interface say of it,
// as the frontend that compiles it knows it.
public struct ClassFacts {
    public bool isInterface;
    public bool isCom;
    public bool isCpp;
    // Whether it has a constructor, its own or one that D makes.
    public bool hasConstructor;
    public bool isAbstract;
    // Whether the end of an object runs a function, of the class or of a base.
    public bool hasDestructor;
    // Whether an object has a field that can refer to memory.
    public bool hasPointers;
}


// The flags of such class information, as `glue/toobj.d` of dmd gives them: the
// ones of a class and of an interface differ.
public TypeInfo_Class.ClassFlags flagsOf(in ClassFacts facts)
    @safe @nogc nothrow pure
{
    alias Flags = TypeInfo_Class.ClassFlags;

    with (Flags) {
        // Not `auto`: a sum of flags is no member of the enum.
        uint flags = hasOffTi | hasTypeInfo | hasNameSig;
        if (facts.isCom)
            flags |= isCOMclass;
        if (facts.hasDestructor)
            flags |= hasDtor;
        if (facts.isInterface)
            return cast(Flags) flags;
        flags |= hasGetMembers;
        if (facts.isCpp)
            flags |= isCPPclass;
        if (facts.hasConstructor)
            flags |= hasCtor;
        if (facts.isAbstract)
            flags |= isAbstract;
        if (!facts.hasPointers)
            flags |= noPointers;
        return cast(Flags) flags;
    }
}
