module snakebite.language.statics.namesignature;


private:


// A BLAKE3 hash of the name of a class. This is the one of dmd (`blake3` in
// `dmd.common.blake3`, for `nameSig` in `glue/toobj.d`), written here because
// a frontend that uses no module of dmd needs it too.


private enum numPartBytes = 1024;
private enum numBlockBytes = 64;
private enum numHashWords = 8;
private enum numBlockWords = numBlockBytes / uint.sizeof;

private alias Hash = uint[numHashWords];
private alias Block = uint[numBlockWords];

private enum Flag : uint {
    start = 1,
    end = 2,
    joined = 4,
    root = 8,
}

private immutable Hash initial = [
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
];


// The signature of the class with the name `name` in its class information: the
// first words of the hash. The runtime compares it before the name.
public uint[4] signatureOfName(in char[] name) @safe @nogc nothrow pure {
    return hashOf(name, /*firstPart*/ 0, Flag.root)[0 .. 4];
}


// The hash of `text`, whose first part has the number `firstPart`. `root` is
// the flag for the whole of a hash, or zero.
private Hash hashOf(in char[] text, in ulong firstPart, in uint root)
    @safe @nogc nothrow pure
{
    if (text.length <= numPartBytes)
        return hashOfPart(text, firstPart, root);
    const numLeft = lengthOfLeft(text.length);
    Block both;
    both[0 .. numHashWords] = hashOf(text[0 .. numLeft], firstPart, 0);
    both[numHashWords .. $] = hashOf(
        text[numLeft .. $],
        firstPart + numLeft / numPartBytes,
        /*root*/ 0,
    );
    return compressed(
        initial,
        both,
        /*partNumber*/ 0,
        numBlockBytes,
        Flag.joined | root,
    );
}


// The number of the first bytes, of `numBytes` in more than one part, that are
// hashed together: the greatest power of two parts that leaves some.
private size_t lengthOfLeft(in size_t numBytes) @safe @nogc nothrow pure {
    import core.bitop: bsr;

    const numFullParts = (numBytes - 1) / numPartBytes;
    return numPartBytes * (size_t(1) << bsr(numFullParts));
}


private Hash hashOfPart(in char[] text, in ulong partNumber, in uint root)
    @safe @nogc nothrow pure
{
    import std.algorithm.comparison: min;

    enum bitsPerByte = 8;

    // Not `auto`, which is `immutable` here: each block changes it.
    Hash hash = initial;
    // Not `auto`, which is `const` here: the loop makes it shorter.
    const(char)[] rest = text;
    // Not `auto`, which is the enum here: only the first block has it.
    uint flags = Flag.start;
    while (true) {
        const numBytes = min(rest.length, numBlockBytes);
        const isLast = numBytes == rest.length;
        Block block;
        foreach (i, c; rest[0 .. numBytes])
            block[i / uint.sizeof] |=
                uint(c) << i % uint.sizeof * bitsPerByte;
        if (isLast)
            flags |= Flag.end | root;
        hash =
            compressed(hash, block, partNumber, cast(uint) numBytes, flags);
        if (isLast)
            return hash;
        flags = 0;
        rest = rest[numBytes .. $];
    }
}


private Hash compressed(
    in Hash hash,
    Block block,
    in ulong partNumber,
    in uint numBytes,
    in uint flags,
) @safe @nogc nothrow pure {
    enum numRounds = 7;
    enum bitsPerWord = 32;
    static immutable ubyte[numBlockWords] order =
        [2, 6, 3, 10, 7, 0, 4, 13, 1, 11, 12, 5, 9, 14, 15, 8];

    const uint[4] rest = [
        cast(uint) partNumber,
        cast(uint) (partNumber >> bitsPerWord),
        numBytes,
        flags,
    ];
    Block state;
    state[0 .. numHashWords] = hash;
    state[numHashWords .. $ - rest.length] = initial[0 .. rest.length];
    state[$ - rest.length .. $] = rest;
    foreach (i; 0 .. numRounds) {
        mixAll(state, block);
        const before = block;
        foreach (j, ref word; block)
            word = before[order[j]];
    }
    Hash result = state[0 .. numHashWords];
    result[] ^= state[numHashWords .. $];
    return result;
}


private void mixAll(ref Block state, in Block block)
    @safe @nogc nothrow pure
{
    enum numColumns = 4;
    // One for the columns, and one for the diagonals.
    enum numSteps = 2;
    enum wordsPerMix = 2;

    foreach (step; 0 .. numSteps)
        foreach (i; 0 .. numColumns) {
            uint* at(in uint row) {
                return &state[row * numColumns + (i + step * row) % numColumns];
            }
            const first = (step * numColumns + i) * wordsPerMix;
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
