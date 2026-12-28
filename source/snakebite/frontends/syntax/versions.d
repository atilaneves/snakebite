module snakebite.frontends.syntax.versions;


private:


import snakebite.frontends.syntax.numbers: IdentifierNumber;
import snakebite.frontends.syntax.numbertable: NumberTable;
import std.typecons: BitFlags;


// Compiler previews that change how the frontend reads a construct.
package(snakebite) enum Preview : ubyte {
    dip1000 = 1 << 0,
    dip1008 = 1 << 1,
}

package(snakebite) alias Previews = BitFlags!Preview;


// The identifiers of the conditions `version(...)` and `debug(...)` that are
// true in a module: those of the compile, which all modules share, and those
// that the module defines.
package(snakebite.frontends) struct Versions {
    // What the compile defines.
    package(snakebite.frontends) static struct Common {
        // The identifiers of `version`, and those of `debug`.
        package(snakebite.frontends) IdentifierSet[Kind.max + 1] identifiers;
        // The identifiers of `version` that only an imported module has.
        package(snakebite.frontends) IdentifierSet ofLibraries;
        // Whether a `debug` with no identifier is true.
        package(snakebite.frontends) bool isDebug;
    }

    // Which condition an identifier is for.
    package(snakebite.frontends) enum Kind : ubyte {
        version_,
        debug_,
    }

    // What a module says of the identifiers of one kind.
    private static struct Own {
        private IdentifierSet _defined;
        // Those that a condition used and that were not defined.
        private IdentifierSet _absent;
        // Those that only a condition used which dmd reads later.
        private IdentifierSet _absentReadLater;
    }

    private const(Common)* _common;
    private Own[Kind.max + 1] _own;

    // `isOfLibrary` says whether the program only imports the module.
    package(snakebite.frontends) this(
        const(Common)* common,
        in bool isOfLibrary,
    ) @safe nothrow pure {
        _common = common;
        if (isOfLibrary)
            _own[Kind.version_]._defined = common.ofLibraries.dup;
    }

    package bool isDebug() const @safe @nogc nothrow pure {
        return _common.isDebug;
    }

    package bool has(in Kind kind, in IdentifierNumber identifier) const
        @safe @nogc nothrow pure
    {
        return _common.identifiers[kind].has(identifier)
            || _own[kind]._defined.has(identifier);
    }

    // A condition of the module used `identifier`, which is not defined.
    // `isReadLater` says whether dmd reads the condition after the definitions
    // of the module.
    package void useAbsent(
        in Kind kind,
        in IdentifierNumber identifier,
        in bool isReadLater,
    ) @safe nothrow pure {
        // `auto`: it gets the identifier.
        auto own = &_own[kind];
        if (isReadLater)
            own._absentReadLater.add(identifier);
        else
            own._absent.add(identifier);
    }

    package enum Definition {
        valid,
        // dmd refuses the definition of an identifier that a condition before
        // it used.
        afterUse,
        // dmd reads what is in a `static if` and the members of a type after
        // the other declarations of the module: a condition there sees the
        // definition.
        afterUseReadLater,
    }

    package Definition define(in Kind kind, in IdentifierNumber identifier)
        @safe nothrow pure
    {
        // `auto`: it gets the identifier.
        auto own = &_own[kind];
        if (own._absent.has(identifier))
            return Definition.afterUse;
        if (own._absentReadLater.has(identifier))
            return Definition.afterUseReadLater;
        own._defined.add(identifier);
        return Definition.valid;
    }
}


// Whether only the compiler defines the identifier `spelling` of a `version`.
package bool isReservedVersion(in char[] spelling)
    @safe @nogc nothrow pure
{
    import std.algorithm.searching: startsWith;
    import std.utf: byCodeUnit;

    switch (spelling) {
        case "AArch64", "AIX", "all", "Alpha", "Alpha_HardFloat",
                "Alpha_SoftFloat", "Android", "Apple", "ARM", "ARM_HardFloat",
                "ARM_SoftFloat", "ARM_SoftFP", "ARM_Thumb", "AsmJS", "assert",
                "AVR", "BigEndian", "BSD", "CppRuntime_LLVM",
                "CppRuntime_DigitalMars", "CppRuntime_GNU",
                "CppRuntime_Microsoft", "CppRuntime_Sun", "CRuntime_Bionic",
                "CRuntime_DigitalMars", "CRuntime_Glibc", "CRuntime_Microsoft",
                "CRuntime_Musl", "CRuntime_Newlib", "CRuntime_UClibc",
                "CRuntime_WASI", "Cygwin", "DigitalMars", "DragonFlyBSD",
                "Emscripten", "ELFv1", "ELFv2", "Epiphany", "FreeBSD",
                "FreeStanding", "GNU", "Haiku", "HPPA", "HPPA64", "Hurd",
                "IA64", "iOS", "LDC", "linux", "LittleEndian", "LoongArch32",
                "LoongArch64", "LoongArch_HardFloat", "LoongArch_SoftFloat",
                "MinGW", "MIPS32", "MIPS64", "MIPS_EABI", "MIPS_HardFloat",
                "MIPS_N32", "MIPS_N64", "MIPS_O32", "MIPS_O64",
                "MIPS_SoftFloat", "MSP430", "NetBSD", "none", "NVPTX",
                "NVPTX64", "OpenBSD", "OSX", "PlayStation", "PlayStation4",
                "Posix", "PPC", "PPC64", "PPC_HardFloat", "PPC_SoftFloat",
                "RISCV32", "RISCV64", "S390", "S390X", "SDC", "SH", "SkyOS",
                "Solaris", "SPARC", "SPARC64", "SPARC_HardFloat",
                "SPARC_SoftFloat", "SPARC_V8Plus", "SystemZ", "SysV3", "SysV4",
                "TVOS", "unittest", "VisionOS", "WASI", "WatchOS",
                "WebAssembly", "Win32", "Win64", "Windows", "Xtensa", "X86",
                "X86_64":
            return true;
        default:
            return spelling.byCodeUnit.startsWith("D_".byCodeUnit);
    }
}


package(snakebite.frontends) struct IdentifierSet {
    // The value of each key is the key.
    private NumberTable!(IdentifierNumber, IdentifierNumber) _items;

    package(snakebite.frontends) bool has(in IdentifierNumber identifier) const
        @safe @nogc nothrow pure
    {
        return !_items.find(identifier).isNone;
    }

    private IdentifierSet dup() const @safe nothrow pure {
        return IdentifierSet(_items.dup);
    }

    package(snakebite.frontends) void add(in IdentifierNumber identifier)
        @safe nothrow pure
    {
        if (!has(identifier))
            _items.add(identifier, identifier);
    }
}
