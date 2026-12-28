module snakebite.image.dependency;


private:


public struct TestHooks {
    import core.runtime: Runtime;

    private typeof(Runtime.moduleUnitTester) _legacy;
    private typeof(Runtime.extendedModuleUnitTester) _extended;

    public static TestHooks of(
        typeof(Runtime.moduleUnitTester) legacy,
        typeof(Runtime.extendedModuleUnitTester) extended,
    ) {
        return TestHooks(legacy, extended);
    }

    public static TestHooks current() {
        return TestHooks(Runtime.moduleUnitTester, Runtime.extendedModuleUnitTester);
    }

    public void install() const {
        Runtime.moduleUnitTester = _legacy;
        Runtime.extendedModuleUnitTester = _extended;
    }

    // Runtime hooks are function pointers, so they need a shared slot.
    // Each nested run must restore the enclosing run's tracking state.
    public struct Watch {
        private TestHooks _hooks;
        private Watch* _previous;
        public bool escaped;

        public void install(in TestHooks hooks) {
            _hooks = hooks;
            _previous = _watch;
            _watch = &this;
            TestHooks(
                hooks._legacy is null ? null : &watchedLegacy,
                hooks._extended is null ? null : &watchedExtended,
            ).install;
        }

        public void restore() {
            _watch = _previous;
        }
    }

    private static bool watchedLegacy() {
        try
            return _watch._hooks._legacy();
        catch (Throwable throwable) {
            _watch.escaped = true;
            throw throwable;
        }
    }

    private static typeof(Runtime.extendedModuleUnitTester()()) watchedExtended() {
        try
            return _watch._hooks._extended();
        catch (Throwable throwable) {
            _watch.escaped = true;
            throw throwable;
        }
    }
}

private __gshared TestHooks.Watch* _watch;


// The hooks of the unit test runner that `image` names, none for no image.
public TestHooks testHooksOf(in DependencyImage* image) {
    return image is null ? TestHooks.init : image.testHooks;
}


// A project's dependency image stays loaded until the executable exits.
// This value describes the image; its scope does not limit that lifetime.
public struct DependencyImage {
    private void* _handle;
    private string _path;
    private alias Modules = extern(C) const(ModuleInfo*)* function(size_t*);
    private Modules _modules;
    import snakebite.host.runtimeentry: RuntimeEntry;
    import snakebite.image.linkedsymbols: LinkedSymbolTable;
    import std.typecons: Nullable;
    private LinkedSymbolTable _linkedSymbols;
    private void*[string] _rootEntries;
    // The image's own function for each function of `RuntimeEntry`, or null.
    // Code in the image calls it and takes its address, so a guest
    // reference must give the same address.
    private void*[RuntimeEntry.symbols.length] _wrappers;
    public TestHooks testHooks;

    // The image exports its function registry under this name. The image
    // module defines the registry (`imageModuleText`) and `resolve` looks it
    // up.
    public enum registrySymbol = "snakebite_dependency_image_symbols_v1";
    // The name of the function that is the part of the registry of an image
    // source, in the module of the image source (`imageNeeds`). The
    // registry asks each part in turn.
    public enum registryPartName = "symbols";
    public enum entryStartupSettings = deferredRegistrySource;

    public string path() @safe @nogc nothrow pure const return scope {
        return _path;
    }

    public bool needsRootEntries() const @safe pure nothrow @nogc {
        return _path.length != 0 && _handle is null;
    }

    public bool hasRootEntries() const @safe pure nothrow @nogc {
        return _rootEntries.length != 0;
    }

    // The original definition. The linked reference table can instead refer
    // to a wrapper for references from another object.
    public void* rootEntry(in char[] name) const {
        if (const entry = name in _rootEntries)
            return cast(void*) *entry;
        return null;
    }

    public const(ModuleInfo*)[] deferredModules() const {
        if (_modules is null)
            return null;
        size_t count;
        const records = _modules(&count);
        return records[0 .. count];
    }

    // The address the linker gave a reference that it redirected, for example
    // with `--wrap`. A library can define a symbol of the root package too.
    // Such an ordinary definition keeps its name in the shared object.
    public void* redirected(in char[] name) const {
        import core.sys.posix.dlfcn: dlsym;
        import std.string: toStringz;

        // `auto`: the address in the binding can be a writable datum.
        auto binding = _linkedSymbols.resolve(name);
        if (!binding.isNull) {
            const original = rootEntry(name);
            const own = original is null
                ? dlsym(cast(void*) _handle, name.toStringz) : original;
            if (binding.get !is own)
                return binding.get;
        }
        return null;
    }

    public void* resolve(in char[] name) const {
        // `auto`: the address in the binding can be a writable datum.
        auto binding = bindingOf(name);
        return binding.isNull ? null : binding.get;
    }

    // A binding can be null when the symbol belongs to a weak reference.
    public Nullable!(void*) bindingOf(in char[] name) const {
        import core.sys.posix.dlfcn: dlerror, dlsym;
        import std.string: toStringz;
        import std.typecons: nullable;

        if (_handle is null)
            return typeof(return).init;
        // `auto`: the address in the binding can be a writable datum.
        auto binding = _linkedSymbols.resolve(name);
        if (!binding.isNull)
            return binding;
        dlerror;
        // const qualifies this description, not the loader's opaque handle.
        const address = dlsym(cast(void*) _handle, name.toStringz);
        if (dlerror is null) {
            foreach (i, function_; RuntimeEntry.druntime)
                if (_wrappers[i] !is null && address == function_)
                    return nullable(cast(void*) _wrappers[i]);
            return nullable(cast(void*) address);
        }

        alias Registry = extern(C) void* function(const(char)[]);
        dlerror;
        const registry = cast(Registry) dlsym(cast(void*) _handle,
            registrySymbol.toStringz);
        if (dlerror !is null || registry is null)
            return typeof(return).init;
        if (auto registered = registry(name))
            return nullable(registered);
        return typeof(return).init;
    }
}


// A build opens both outputs while it holds the same lock as when it opens
// the program. A later build can replace their names before this run loads.
public struct RootImageFiles {
    import std.stdio: File;

    private File _image;
    private File _provider;

    public static RootImageFiles of(in string path) {
        import snakebite.image.rootexports: providerPath;

        if (!hasRootProvider(path))
            return RootImageFiles.init;
        return RootImageFiles(File(path, "rb"), File(providerPath(path), "rb"));
    }

    public void close() {
        _provider.close;
        _image.close;
    }

    private bool hasProvider() const @safe pure nothrow {
        return _provider.isOpen;
    }

    private void copyTo(in string image, in string provider) const {
        import std.conv: text;
        import std.file: copy;

        enum descriptorPath = "/proc/self/fd/";
        copy(text(descriptorPath, _image.fileno), image);
        copy(text(descriptorPath, _provider.fileno), provider);
    }
}


// An instance whose provider slots are bound to just one runner. The provider
// and image use distinct files because an already loaded image stays loaded
// and an earlier runner's callbacks can still run.
public void attachRootEntries(
    ref DependencyImage image,
    scope const(void)* delegate(in string, const(void)*) entryOf,
    scope void delegate() ready = null,
    in RootImageFiles* rootFiles = null,
) {
    import core.sys.posix.dlfcn:
        dlclose, dlsym, RTLD_LAZY, RTLD_NODELETE;
    import snakebite.failure.report: internalFailure;
    import snakebite.host.runlock: guestRunLock;
    import snakebite.image.rootexports: originalName, providerName, providerPath;
    import std.file: copy, mkdir, rmdirRecurse, tempDir;
    import std.path: buildPath;
    import std.string: fromStringz, toStringz;
    import std.uuid: randomUUID;

    alias Activate = extern(C) void function(void*, void*);
    struct Activation {
        DependencyImage* image;
        const(char*)[] names;
        const(void)*[] targets;
        const(void)* delegate(in string, const(void)*) entryOf;
        void delegate() ready;
    }
    static extern(C) void activate(void* context, void* handle) {
        import snakebite.image.linkedsymbols: LinkedSymbolTable;

        if (handle is null)
            internalFailure("cannot activate the dependency image");
        auto activation = cast(Activation*) context;
        auto owner = activation.image;
        owner._handle = handle;
        owner._linkedSymbols = LinkedSymbolTable.of(handle);
        foreach (index, name; activation.names) {
            const symbol = name.fromStringz.idup;
            auto original = dlsym(handle, originalName(index).toStringz);
            if (original is null)
                internalFailure("the image has no original root definition " ~ symbol);
            owner._rootEntries[symbol] = original;
        }
        foreach (index, name; activation.names) {
            const symbol = name.fromStringz.idup;
            const address = activation.entryOf(symbol, owner.rootEntry(symbol));
            if (address is null)
                internalFailure("the runner has no callback entry for " ~ symbol);
            activation.targets[index] = address;
        }
        if (activation.ready !is null)
            activation.ready();
    }

    const directory = tempDir.buildPath("snakebite-roots-" ~ randomUUID.toString);
    directory.mkdir;
    scope(exit) directory.rmdirRecurse;
    const imagePath = directory.buildPath("image.so");
    const provider = directory.buildPath(providerName);
    if (rootFiles !is null)
        rootFiles.copyTo(imagePath, provider);
    else {
        image._path.copy(imagePath);
        providerPath(image._path).copy(provider);
    }

    guestRunLock.lock;
    scope(exit) guestRunLock.unlock;
    // `auto`: the loader's opaque handle is mutable.
    auto handle = openNativeImage(provider, RTLD_LAZY | RTLD_NODELETE);
    scope(exit) dlclose(handle);
    const count = cast(const(size_t)*) dlsym(handle, "snakebite_num_root_symbols");
    const names = cast(const(char)**) dlsym(handle, "snakebite_root_symbols");
    auto targets = cast(const(void)**) dlsym(handle, "snakebite_root_targets");
    auto owner = cast(void**) dlsym(handle, "snakebite_root_owner");
    auto setup = cast(Activate*) dlsym(handle, "snakebite_root_activate");
    if (count is null || names is null || targets is null || owner is null
            || setup is null)
        internalFailure("the image has an invalid root provider");
    scope activation = Activation(&image, names[0 .. *count],
        targets[0 .. *count], entryOf, ready);
    *owner = &activation;
    *setup = &activate;
    loadImageLocked(image, imagePath);
}


// Loads an image that is already built, instead of having `prepareImage`
// (in `snakebite.image.preparation`) make one.
public DependencyImage loadImage(
    in string path, in RootImageFiles* rootFiles = null,
) {
    import snakebite.host.runlock: guestRunLock;
    import std.path: absolutePath;

    DependencyImage image;
    image._path = path;
    const hasProvider = rootFiles is null
        ? hasRootProvider(path) : rootFiles.hasProvider;
    if (hasProvider) {
        image._path = path.absolutePath;
        return image;
    }

    // Hooks belong to the process, and a guest run installs and watches them
    // under this lock. A load must not capture or restore a run's hooks.
    guestRunLock.lock;
    scope(exit) guestRunLock.unlock;
    loadImageLocked(image, path);
    return image;
}


private bool hasRootProvider(in string path) @safe nothrow {
    import snakebite.host.files: FileStamp;
    import snakebite.image.rootexports: providerPath;

    const provider = FileStamp.of(providerPath(path));
    return !provider.isNull && provider.get.size != 0;
}


private void* openNativeImage(in string path, in int flags) {
    import core.sys.posix.dlfcn: dlerror, dlopen;
    import snakebite.failure.report: SnakebiteException;
    import std.conv: text;
    import std.string: fromStringz, toStringz;

    auto handle = dlopen(path.toStringz, flags);
    if (handle is null)
        throw new SnakebiteException(text("Cannot load dependency image ",
            path, ": ", dlerror.fromStringz));
    return handle;
}


private void loadImageLocked(ref DependencyImage image, in string path) {
    import core.sys.posix.dlfcn:
        dlsym, RTLD_LAZY, RTLD_NODELETE;
    import std.string: toStringz;
    import std.conv: text;
    import snakebite.host.runtimeentry: RuntimeEntry;
    import snakebite.image.linkedsymbols: LinkedSymbolTable;

    const savedHooks = TestHooks.current;
    scope(exit) savedHooks.install;
    TestHooks.init.install;

    // A plain `dlopen`, not `Runtime.loadLibrary`. Both register the
    // image with druntime on this thread (`_d_dso_registry` runs from
    // the image's own constructor): the GC scans its TLS, its module and
    // TLS constructors run, and the record lives until the loader's own
    // teardown at process exit finds and frees it. `Runtime.loadLibrary`
    // additionally marks the record as an *explicit* load this thread
    // must `dlclose` itself, and every thread this one starts inherits
    // that duty (`core.thread`'s `pinLoadedLibraries` and druntime's
    // `cleanupLoadedLibraries`). A guest thread still alive at process
    // exit then reads the record after the loader freed it - a dependency
    // image's finalizer runs before druntime's and libphobos's - and
    // segfaults inside `dlclose`. Releasing that explicit reference is no
    // answer either: druntime drops the whole record with it, so the
    // GC stops scanning the image's TLS and the loader warns at exit.
    // `RTLD_NODELETE` keeps the one loader reference taken here for the
    // whole process, so symbols stay valid after this call returns and
    // nothing ever closes the image.
    image._handle = openNativeImage(path, RTLD_LAZY | RTLD_NODELETE);
    image._linkedSymbols = LinkedSymbolTable.of(image._handle);
    image._modules = cast(DependencyImage.Modules) dlsym(image._handle,
        "snakebite_dependency_image_modules_v1");
    if (image._modules !is null) {
        foreach (i, symbol; RuntimeEntry.symbols)
            image._wrappers[i] = dlsym(
                image._handle, text("__wrap_", symbol).toStringz);
        alias Bind = extern(C) void function(
            const(void)*, const(void)*, const(void)*, const(void)*);
        const bind = cast(Bind) dlsym(image._handle,
            "snakebite_dependency_entry_bind_v1");
        const entries = RuntimeEntry.entries;
        const druntime = RuntimeEntry.druntime;
        bind(entries[0], entries[1], druntime[0], druntime[1]);
    }
    // Shared constructors run only on the first load. Retain their hooks
    // even if later preparation fails, since the loaded image stays open.
    if (auto hooks = image._handle in _imageTestHooks)
        image.testHooks = *hooks;
    else {
        image.testHooks = TestHooks.current;
        _imageTestHooks[image._handle] = image.testHooks;
    }
}


// An empty module range preserves actual image GC/TLS registration without
// starting a full-D static dependency before its C entry requests startup.
private enum deferredRegistrySource = q{
    private struct SnakebiteDeferredDSO {
        size_t version_;
        void** slot;
        const(ModuleInfo*)* begin;
        const(ModuleInfo*)* end;
    }
    private __gshared const(ModuleInfo*)[] snakebiteDeferredModules;
    extern(C) void __real__d_dso_registry(void*);
    extern(C) void __wrap__d_dso_registry(SnakebiteDeferredDSO* data) {
        auto ranges = *data;
        if (*data.slot is null) {
            snakebiteDeferredModules = data.begin[0 .. data.end - data.begin];
            ranges.begin = ranges.end = null;
        }
        __real__d_dso_registry(&ranges);
    }
    export extern(C) const(ModuleInfo*)* snakebite_dependency_image_modules_v1(size_t* count) {
        *count = snakebiteDeferredModules.length;
        return snakebiteDeferredModules.ptr;
    }
    alias SnakebiteRuntimePhase = extern(C) int function();
    private __gshared SnakebiteRuntimePhase snakebiteEntryInit;
    private __gshared SnakebiteRuntimePhase snakebiteEntryTerm;
    private __gshared void* snakebiteHostInit;
    private __gshared void* snakebiteHostTerm;
    extern(C) int __real_rt_init();
    extern(C) int __real_rt_term();
    export extern(C) void snakebite_dependency_entry_bind_v1(
        SnakebiteRuntimePhase initialize, SnakebiteRuntimePhase terminate,
        void* hostInitialize, void* hostTerminate,
    ) {
        snakebiteEntryInit = initialize;
        snakebiteEntryTerm = terminate;
        snakebiteHostInit = hostInitialize;
        snakebiteHostTerm = hostTerminate;
    }
    // A dependency that defines one of these functions keeps its definition.
    export extern(C) int __wrap_rt_init() {
        return cast(void*) &__real_rt_init == snakebiteHostInit
            ? snakebiteEntryInit() : __real_rt_init();
    }
    export extern(C) int __wrap_rt_term() {
        return cast(void*) &__real_rt_term == snakebiteHostTerm
            ? snakebiteEntryTerm() : __real_rt_term();
    }
    pragma(mangle, "__wrap_" ~ imported!"core.runtime".Runtime.initialize.mangleof)
    export bool snakebiteRuntimeInitialize() {
        return __wrap_rt_init() != 0;
    }
    pragma(mangle, "__wrap_" ~ imported!"core.runtime".Runtime.terminate.mangleof)
    export bool snakebiteRuntimeTerminate() {
        return __wrap_rt_term() != 0;
    }
};


private __gshared TestHooks[void*] _imageTestHooks;
