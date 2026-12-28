module snakebite.image.rootexports;


private:


// The loader and the generated modules share these declarations. The
// forwarders use the offsets of these fields in the host's native layout.
private enum providerDeclarations = q{
// One callable definition of the root program.
public struct RootBinding {
    public string symbol;
    // The bridge entry to which the image's forwarder jumps.
    public const(void)* target;
    // The image's own address of the definition.
    public const(void)* original;
}

// The root bindings and activation state of one loaded image.
public struct RootProvider {
    public alias Activate = extern(C) void function(void*, void*);
    public RootBinding* bindings;
    public size_t numBindings;
    public void* owner;
    public Activate activate;
}
};
mixin(providerDeclarations);


public alias RootCallback = const(void)* delegate(in string, const(RootBinding)*);


// Other runs can load their own instances of this image and its provider.
public enum providerName = "snakebite-root-provider.so";
public enum providerSymbol = "snakebite_root_provider_v1";
public enum activationName = "snakebite_activate_dependency_image";
private enum previousInitializer = "snakebite_previous_image_initializer";

public string providerPath(in string image) @safe pure nothrow {
    return image ~ ".root-provider";
}

public string originalName(in size_t index) {
    import std.conv: text;

    return text("snakebite_original_root_", index);
}


// A native reference and the original name reach the same entry. A tail
// jump uses only a scratch register, so the callback receives the arguments
// and return address from the original caller (System V AMD64).
public string forwarderSource(in string[] symbols, in string initializer) {
    import std.array: Appender;
    import std.format: format, formattedWrite;

    Appender!string source;
    source.put(".text\n");
    foreach (index, symbol; symbols) {
        const name = format!"%(%s%)"([symbol]);
        const original = originalName(index);
        const target = index * RootBinding.sizeof + RootBinding.target.offsetof;
        source.formattedWrite!(q{
.globl %1$s, %2$s
.type %1$s, @function
.type %2$s, @function
%1$s:
%2$s:
.cfi_startproc
    movq %3$s@GOTPCREL(%%rip), %%r11
    movq %4$s(%%r11), %%r11
    jmp *%5$s(%%r11)
.cfi_endproc
.size %1$s, . - %1$s
.size %2$s, . - %2$s
})(name, original, providerSymbol, RootProvider.bindings.offsetof, target);
    }
    const prior = initializer.length ? initializer : "_init";
    const previous = format!"%(%s%)"([prior]);
    source.formattedWrite!(q{
.section .data.rel.ro,"aw",@progbits
.balign %1$s
.weak %2$s
.globl %3$s
.hidden %3$s
.type %3$s, @object
%3$s:
    .quad %2$s
.size %3$s, . - %3$s
.section .note.GNU-stack,"",@progbits
})(size_t.alignof, previous, previousInitializer);
    return source[];
}


public string providerSource(in string[] symbols) {
    import std.array: Appender;
    import std.format: formattedWrite;

    Appender!string source;
    source.put("module snakebite_root_provider;\n" ~ providerDeclarations);
    source.formattedWrite!(q{
private __gshared RootBinding[%s] bindings = [
})(symbols.length);
    foreach (symbol; symbols)
        source.formattedWrite!"    RootBinding(%(%s%)),\n"([symbol]);
    source.formattedWrite!(q{
];
export extern(C) __gshared RootProvider %s =
    RootProvider(bindings.ptr, bindings.length);
})(providerSymbol);
    return source[];
}


// The loader runs this hook before the previous initializer and the other
// constructors, so those calls can use the resolver and callback entries.
public string activationSource() {
    import std.format: format;

    return "module snakebite_root_activation;\n" ~ providerDeclarations
        ~ format!(q{
import core.sys.posix.dlfcn: Dl_info, dladdr, dlclose, dlopen,
    RTLD_LAZY, RTLD_NOLOAD;

extern extern(C) __gshared RootProvider %1$s;
extern extern(C) __gshared typeof(&%3$s) %2$s;

extern(C) void %3$s(int argc, char** argv, char** environment) {
    Dl_info info;
    auto image = dladdr(&%3$s, &info)
        ? dlopen(info.dli_fname, RTLD_NOLOAD | RTLD_LAZY) : null;
    %1$s.activate(%1$s.owner, image);
    if (image !is null)
        dlclose(image);
    if (%2$s !is null)
        %2$s(argc, argv, environment);
}
})(providerSymbol, previousInitializer, activationName);
}
