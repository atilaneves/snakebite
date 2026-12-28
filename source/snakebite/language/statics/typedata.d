module snakebite.language.statics.typedata;


private:


// What the type information holds of a type that is made of other types, for
// each frontend. A `Data` has the memory of the program and writes the words
// that refer to something:
//   `newObject!T`: an object of the class `T`;
//   `storeReference(place, info)`: the word at `place` refers to `info`;
//   `storeString(place, text)`: the string at `place` is a copy of `text`.


public TypeInfo_Pointer pointerInfo(Data, Info)(ref Data data, Info next) {
    // `auto`: it gets its fields. The same is true in each function below.
    auto info = data.newObject!TypeInfo_Pointer;
    data.storeReference(&info.m_next, next);
    return info;
}


public TypeInfo_Array arrayInfo(Data, Info)(ref Data data, Info element) {
    auto info = data.newObject!TypeInfo_Array;
    data.storeReference(&info.value, element);
    return info;
}


public TypeInfo_StaticArray staticArrayInfo(Data, Info)(
    ref Data data,
    Info element,
    in size_t length,
) {
    auto info = data.newObject!TypeInfo_StaticArray;
    data.storeReference(&info.value, element);
    info.len = length;
    return info;
}


// What the type information of a struct has of the struct itself. `mangled` is
// its mangled type.
public void describeStruct(Data)(
    ref Data data,
    TypeInfo_Struct info,
    in char[] mangled,
    in uint alignment,
    in bool hasPointers,
) {
    alias Flags = TypeInfo_Struct.StructFlags;

    data.storeString(&info.mangledName, mangled);
    info.m_align = alignment;
    // The default value of the enum is its first member, so a struct with no
    // pointers needs an assignment too.
    info.m_flags = hasPointers ? Flags.hasPointers : cast(Flags) 0;
}


// `deco` is the mangled function type.
public TypeInfo_Function functionInfo(Data, Info)(
    ref Data data,
    Info returned,
    in char[] deco,
) {
    auto info = data.newObject!TypeInfo_Function;
    data.storeReference(&info.next, returned);
    data.storeString(&info.deco, deco);
    return info;
}


// The qualifier that the type information of a qualified type names. The base
// is the type without it: without `shared` for a shared type, and with no
// qualifier for each other one.
public enum Qualifier {
    shared_,
    immutable_,
    inout_,
    const_,
}


// The qualifier that the type information of a type names when the type has the
// ones that the arguments say, or else `inout`: the order is the one of
// `getTypeInfoType` in `typinf.d` of dmd.
public Qualifier namedQualifier(
    in bool isShared,
    in bool isConst,
    in bool isImmutable,
) @safe @nogc nothrow pure {
    if (isShared)
        return Qualifier.shared_;
    if (isConst)
        return Qualifier.const_;
    return isImmutable ? Qualifier.immutable_ : Qualifier.inout_;
}


public TypeInfo_Const qualifiedInfo(Data, Info)(
    ref Data data,
    in Qualifier qualifier,
    Info base,
) {
    TypeInfo_Const info;
    final switch (qualifier) with (Qualifier) {
        case shared_:
            info = data.newObject!TypeInfo_Shared;
            break;
        case immutable_:
            info = data.newObject!TypeInfo_Invariant;
            break;
        case inout_:
            info = data.newObject!TypeInfo_Inout;
            break;
        case const_:
            info = data.newObject!TypeInfo_Const;
            break;
    }
    data.storeReference(&info.base, base);
    return info;
}


// The symbol of the vtable of the class `T`, as the code generator of dmd names
// it.
public enum vtableSymbol(T) = "_D" ~ T.mangleof[1 .. $] ~ "6__vtblZ";
