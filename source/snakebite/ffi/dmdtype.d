module snakebite.ffi.dmdtype;


private:


import snakebite.ffi.abi: ValueKind;
import snakebite.ffi.argumentplan: Linkage;


// The `Linkage` of dmd's `linkage`.
public Linkage linkageOf(in imported!"snakebite.frontend.ast".LINK linkage)
    @safe @nogc nothrow pure
{
    import snakebite.frontend.ast: LINK;

    final switch (linkage) with (LINK) {
        case default_:
            return Linkage.default_;
        case d:
            return Linkage.d;
        case c:
            return Linkage.c;
        case cpp:
            return Linkage.cpp;
        case windows:
            return Linkage.windows;
        case objc:
            return Linkage.objc;
        case system:
            return Linkage.system;
    }
}


// The facts of a dmd type that `snakebite.ffi.abi` asks for.
public struct DmdType {
    import snakebite.frontend.ast: Type;

    // Never an enum: it is its base type here.
    private Type _type;

    public this(Type type) {
        import snakebite.frontend.typefacts: baseType;

        _type = type.baseType;
    }

    public ValueKind kind() {
        import snakebite.failure.report: internalFailure;
        import snakebite.frontend.ast: isUnsigned, TY;
        import std.conv: text;

        final switch (_type.ty) with (TY) {
            case Tvoid:
                return ValueKind.void_;
            case Tnoreturn:
                return ValueKind.noreturn_;
            case Tbool, Tchar, Twchar, Tdchar, Tint8, Tuns8, Tint16, Tuns16,
                    Tint32, Tuns32, Tint64, Tuns64, Tint128, Tuns128:
                return _type.isUnsigned
                    ? ValueKind.unsigned
                    : ValueKind.signed;
            case Tfloat32, Tfloat64, Timaginary32, Timaginary64:
                return ValueKind.floating;
            case Tfloat80, Timaginary80:
                return ValueKind.extended;
            case Tcomplex32, Tcomplex64:
                return ValueKind.complex;
            case Tcomplex80:
                return ValueKind.complexExtended;
            case Tpointer:
                return pointsToFunction
                    ? ValueKind.functionPointer
                    : ValueKind.pointer;
            case Tclass, Taarray, Tnull:
                return ValueKind.pointer;
            case Tdelegate:
                return ValueKind.delegate_;
            case Tarray:
                return ValueKind.slice;
            case Tvector:
                return ValueKind.vector;
            case Tsarray:
                return ValueKind.staticArray;
            case Tstruct:
                return ValueKind.aggregate;
            // These cannot occur in a value after `toBasetype` and semantic
            // analysis.
            case Tfunction, Treference, Tident, Tnone, Terror, Tenum,
                    Tinstance, Ttypeof, Ttuple, Tslice, Treturn, Ttraits,
                    Tmixin, Ttag:
                internalFailure(text(_type.ty, " is no type of a value"));
        }
    }

    private bool pointsToFunction() {
        import snakebite.frontend.ast: nextOf;

        return _type.nextOf.isTypeFunction !is null;
    }

    public size_t numBytes() {
        import snakebite.frontend.typefacts: representationSize;

        return representationSize(_type);
    }

    public size_t alignment() {
        import snakebite.frontend.typefacts: representationAlignment;

        return representationAlignment(_type);
    }

    public DmdType element() {
        import snakebite.frontend.ast: nextOf;

        return DmdType(_type.nextOf);
    }

    public size_t numElements() {
        import snakebite.frontend.typefacts: integerValue;

        return cast(size_t) _type.isTypeSArray.dim.integerValue;
    }

    public auto fields() {
        import std.algorithm.iteration: filter, map;

        static struct Field {
            public DmdType type;
            public size_t offset;
        }

        return _type.isTypeStruct.sym.fields[]
            .filter!(field => field.type !is null)
            .map!(field => Field(DmdType(field.type), field.offset));
    }

    public bool isTriviallyCopyable() {
        import snakebite.frontend.compiler: inFrontend;

        return inFrontend!"isPOD"(_type.isTypeStruct.sym);
    }
}
