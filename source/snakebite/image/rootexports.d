module snakebite.image.rootexports;


private:


// A definition of the root program that the image can call.
public struct RootExport {
    // The name of the function in a native object.
    public string symbol;
    // The module that declares the types in the signature.
    public string moduleName;
    // The signature as a D declaration with names for the arguments.
    public string declaration;
    // The signature as a function pointer type.
    public string pointerType;
    // The names of the arguments in declaration order.
    public string arguments;

    public string text() const {
        import std.json: JSONValue;

        return JSONValue([this.tupleof]).toString;
    }

    public static RootExport parse(in string source) {
        import snakebite.failure.report: internalFailure;
        import std.json: parseJSON;

        const fields = source.parseJSON.array;
        RootExport result;
        if (fields.length != result.tupleof.length)
            internalFailure("a root export has an invalid image source record");
        foreach (index, ref field; result.tupleof)
            field = fields[index].str;
        return result;
    }
}


// The generated provider is a dependency of the image of the same run.
// Names refer to that run's directory because other runs can load their own
// instances of a single cached image.
public enum providerName = "snakebite-root-provider.so";

public string providerPath(in string image) @safe pure nothrow {
    return image ~ ".root-provider";
}

public string originalName(in size_t index) {
    import std.conv: text;

    return text("snakebite_original_root_", index);
}


public string forwarderSource(in RootExport[] exports) {
    import std.array: Appender;
    import std.format: formattedWrite;

    Appender!string source;
    source.formattedWrite!(q{
module snakebite_root_forwarders;
extern extern(C) __gshared void*[%s] snakebite_root_targets;
})(exports.length);
    foreach (index, exported; exports)
        source.formattedWrite!(q{
mixin template Forwarder%s() {
    import %s;
    pragma(mangle, %(%s%))
    export %s {
        alias Target = %s;
        return (cast(Target) snakebite_root_targets[%s])(%s);
    }
}
mixin Forwarder%s!() root%s;
})(index, exported.moduleName, [exported.symbol], exported.declaration,
            exported.pointerType, index, exported.arguments, index, index);
    return source[];
}


public string providerSource(in RootExport[] exports) {
    import std.array: Appender;
    import std.format: formattedWrite;

    Appender!string source;
    source.formattedWrite!(q{
module snakebite_root_provider;
alias Activate = extern(C) void function(void*, void*);
export extern(C) __gshared void*[%s] snakebite_root_targets;
export extern(C) __gshared void* snakebite_root_owner;
export extern(C) __gshared Activate snakebite_root_activate;
export extern(C) __gshared size_t snakebite_num_root_symbols = %s;
export extern(C) __gshared const(char)*[%s] snakebite_root_symbols = [
})(exports.length, exports.length, exports.length);
    foreach (exported; exports)
        source.formattedWrite!"    %(%s%),\n"([exported.symbol]);
    source.put("];\n");
    return source[];
}


public enum activationName = "snakebite_activate_dependency_image";

// The loader runs the hook as the image's initializer. The original
// initializer and the other constructors run with the resolver in place.
public string activationSource(in string initializer) {
    import std.format: format;

    const prior = initializer.length ? initializer : "_init";
    return format!(q"C_SOURCE
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdlib.h>
extern void (*snakebite_root_activate)(void*, void*);
extern void* snakebite_root_owner;
extern void prior(int, char**, char**) __asm__(%(%s%))
    __attribute__((weak));
__attribute__((visibility("hidden"))) void %s(
    int argc, char** argv, char** environment
) {
    Dl_info info;
    void *image = dladdr(&%s, &info)
        ? dlopen(info.dli_fname, RTLD_NOLOAD | RTLD_LAZY) : NULL;
    snakebite_root_activate(snakebite_root_owner, image);
    if (image)
        dlclose(image);
    if (prior)
        prior(argc, argv, environment);
}
C_SOURCE")([prior], activationName, activationName);
}
