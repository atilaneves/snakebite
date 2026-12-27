module snakebite.frontends.rules.blake3;


private:


// The number of bytes that `signatureOf` can take: the hash of more bytes has
// more than one part.
package enum numSignedBytes = 1024;

private enum numBlockBytes = 64;

private alias Words = uint[16];

private enum Flag : uint {
    start = 1,
    end = 2,
    root = 8,
}

private immutable uint[8] initial = [
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
];


// The first four words of the BLAKE3 hash of `text`. dmd puts them in the class
// information as the signature of the name of the class.
package uint[4] signatureOf(in char[] text) @safe @nogc nothrow pure
in (text.length <= numSignedBytes)
{
    import std.algorithm.comparison: min;

    // Not `auto`, which is `immutable` here: each block changes it.
    uint[8] chained = initial;
    // Not `auto`, which is `const` here: the loop makes it shorter.
    const(char)[] rest = text;
    // `auto`: only the first block has it.
    auto flags = Flag.start + 0;
    while (true) {
        const numBytes = min(rest.length, numBlockBytes);
        const isLast = numBytes == rest.length;
        Words block;
        foreach (i, c; rest[0 .. numBytes])
            block[i / uint.sizeof] |= uint(c) << i % uint.sizeof * 8;
        if (isLast)
            flags |= Flag.end | Flag.root;
        chained = compressed(chained, block, cast(uint) numBytes, flags);
        if (isLast)
            return chained[0 .. 4];
        flags = 0;
        rest = rest[numBytes .. $];
    }
}


private uint[8] compressed(
    in uint[8] chained,
    Words block,
    in uint numBytes,
    in uint flags,
) @safe @nogc nothrow pure {
    enum numRounds = 7;
    static immutable ubyte[16] order =
        [2, 6, 3, 10, 7, 0, 4, 13, 1, 11, 12, 5, 9, 14, 15, 8];

    Words state;
    state[0 .. 8] = chained;
    state[8 .. 12] = initial[0 .. 4];
    // Two words before these have the number of the part, which is zero.
    state[14] = numBytes;
    state[15] = flags;
    foreach (i; 0 .. numRounds) {
        mixAll(state, block);
        const before = block;
        foreach (j, ref word; block)
            word = before[order[j]];
    }
    uint[8] result = state[0 .. 8];
    result[] ^= state[8 .. 16];
    return result;
}


private void mixAll(ref Words state, in Words block)
    @safe @nogc nothrow pure
{
    enum numColumns = 4;

    // The four words of a step are in one column, and then in one diagonal.
    foreach (step; 0 .. 2)
        foreach (i; 0 .. numColumns) {
            uint* at(in uint row) {
                return &state[row * numColumns + (i + step * row) % numColumns];
            }
            const first = (step * numColumns + i) * 2;
            mix(*at(0), *at(1), *at(2), *at(3), block[first], block[first + 1]);
        }
}


private void mix(
    ref uint a,
    ref uint b,
    ref uint c,
    ref uint d,
    in uint first,
    in uint second,
) @safe @nogc nothrow pure {
    import core.bitop: ror;

    a += b + first;
    d = ror(d ^ a, 16);
    c += d;
    b = ror(b ^ c, 12);
    a += b + second;
    d = ror(d ^ a, 8);
    c += d;
    b = ror(b ^ c, 7);
}
