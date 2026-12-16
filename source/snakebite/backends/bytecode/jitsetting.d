module snakebite.backends.bytecode.jitsetting;

// What a `Bytecode` backend does with the JIT: `enabled` makes functions
// count their events and get JIT code when hot; `eager` makes that happen at
// the first event of every function instead of at the threshold, so that tests
// run mostly on JIT code.
public struct JitSetting {
    public bool enabled = true;
    public bool eager;
    public bool perfMap;
}
