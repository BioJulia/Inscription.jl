# Inscription.jl

Inscription.jl provides fast, zero-allocation abstractions for reading and writing values to byte arrays (via [MemoryViews.jl](https://github.com/BioJulia/MemoryViews.jl)) or to I/O (via [BufferIO.jl](https://github.com/BioJulia/BufferIO.jl)).

It can be considered a more powerful version of Base's `read(::IO, T)`, `write(::IO, ::T)`, or a safer `unsafe_load`/`unsafe_store!`.
Alternatively, it can be viewed as an extension to BufferIO.jl that allows reading or writing values of any type.

You might want to use this package if you find yourself:
* Using `unsafe_load`, `unsafe_store!` a lot,
* Care about how many bytes `write(::IO, ::Float32)` allocates or how many nanoseconds `print(::IO, ::Int32)` take,
* Find yourself writing non-`UInt8` data into `Vector{UInt8}`s for IO performance reasons.

You probably don't need this package if:
* Mostly do I/O by writing strings or raw arrays e.g. to log files,
* Read/write specific formats like JSON, in which case you should use a package specific to that format.

The major design goals of this package are:
1. High performance. The abstractions of this package should be roughly on par with manual implementations using pointer operations and `reinterpret`. Users should rarely be discouraged from using Inscription abstractions due to performance.
2. Present a hard-to-misuse API. Inscription APIs avoid making important behaviour implicit, such as platform endianness, platform-dependent struct padding, or performance traps due to slow fallback definitions. It attempts to guide users away from bugs.

Explicit **non**-goals of this package are:
1. A simple API. This package prefers semantically consistent, precise, efficient, and hard-to-misuse APIs over easy APIs.
2. Reading/writing values of any type automatically via introspection, like Serialization.jl does.
3. Reading/writing nested types like nested dicts, common in e.g. JSON, TOML and BSON formats.
4. Support for any specific format like JSON or CSV. Instead, this package is for generic I/O of individual values, and can be used to implement formats.

## Quickstart
### Roundtrip `UInt32` to/from buffer

```jldoctest
using Inscription, BufferIO
const LE = LittleEndian()
x = UInt32(0x01020304)

bytes = zeros(UInt8, 4)
encode!(bytes, x, LE)
decode(bytes, UInt32, LE) == x

# output

true
```

### Roundtrip `UInt32` to/from BufferIO type
```jldoctest
using Inscription, BufferIO
const LE = LittleEndian()
x = UInt32(0x01020304)

writer = VecWriter()
store(writer, x, LE)
reader = CursorReader(writer.vec)
load(reader, UInt32, LE) == x

# output

true
```

### Choose the appropriate operation

| Task | Byte array | BufferIO |
|:-----|:-----------|:---------|
| Read one value | [`decode`](@ref) | [`load`](@ref) |
| Write one value | [`encode!`](@ref) | [`store`](@ref) |
| Read successive variable-length values | [`decode_next`](@ref) | [`load`](@ref) |
| Require exactly one value in a field | [`decode_exact`](@ref) | [`load_exact`](@ref) |
| Handle a failed read | [`try_decode`](@ref) | [`try_load`](@ref) |
| Handle a failed write | [`try_encode!`](@ref) | [`try_store`](@ref) |
| Fill an array or throw | [`decode_all!`](@ref) | [`load_all!`](@ref) |
| Write an entire array or throw | [`encode_all!`](@ref) | [`store_all`](@ref) |

## Definitions of main concepts
When reading to and from a buffer, we use the terms *encoding* and *decoding*, as in `encode_all!`. When reading from an `IOBuffer` type or writing to one, we use the terms *loading* and *storing*, as in `load_all!`.

A value such as `0x1234 :: UInt16` can be written in multiple different ways, for example:
* `0x12 0x34`, in big endian encoding
* `0x34 0x12` in little endian encoding
* `0x34 0x36 0x36 0x30` in ASCII decimal with no leading zeros

We call these three different *encodings*, and the byte sequence the encoded value.

To read and write a custom type, users must define how a given type reads or writes its values under a given encoding.
The set of methods defining this is called an *codec*.

For convenience, some codecs can be automatically implemented, while others must be manually implemented. The different ways of implementing a codec is called a *codec scheme*.

## Where to go next
* [Reading and writing values](usage.md) to learn how to read and write individual or bulk values of types with encodings that are already supported by Inscription, such as `Char`, `UInt32` or `Float64`.

* [Implementing a codec](custom.md) to learn how to add support for a new type, or to encode an already existing type with a new encoding.