# Inscription.jl

Inscription reads and writes individual values in byte arrays and [BufferIO](https://github.com/BioJulia/BufferIO.jl)
streams. You choose the encoding explicitly. The same encoding works in memory and on a stream.

## Read and write a value

Here are two ways to round-trip the little-endian bytes of a `UInt32`.

```jldoctest
using Inscription, BufferIO
const LE = LittleEndian()
x = UInt32(0x01020304)

bytes = zeros(UInt8, 4)
encode!(bytes, x, LE)
@assert decode(bytes, UInt32, LE) == x

writer = VecWriter()
store(writer, x, LE)
reader = CursorReader(writer.vec)
@assert load(reader, UInt32, LE) == x

bytes == writer.vec == [0x04, 0x03, 0x02, 0x01]

# output

true
```

## Choose an operation

| Task | Byte array | BufferIO |
|:-----|:-----------|:---------|
| Read one value | [`decode`](@ref) | [`load`](@ref) |
| Write one value | [`encode!`](@ref) | [`store`](@ref) |
| Read successive variable-length values | [`decode_next`](@ref) returns the next index | [`load`](@ref) advances the reader |
| Require exactly one value in a field | [`decode_exact`](@ref) | [`load_exact`](@ref) with a byte count |
| Handle a failed read | [`try_decode`](@ref) | [`try_load`](@ref) |
| Handle a failed write | [`try_encode!`](@ref) | [`try_store`](@ref) |
| Fill an array or throw | [`decode_all!`](@ref) | [`load_all!`](@ref) |
| Write an entire array or throw | [`encode_all!`](@ref) | [`store_all`](@ref) |

* [Read and write values](usage.md) covers indices, field boundaries, error recovery and [partial bulk operations](@ref bulk-operations).
* [Choose a codec](custom.md) to support a custom type or encoding. The [examples](examples.md) include a binary header and decimal integers.
* [Work directly with buffers](performance.md) when you need explicit control over bounds checks and consumption.

## When to use Inscription

Inscription is designed for low-allocation I/O where you might otherwise reach for
pointer operations or `reinterpret`. It uses [MemoryViews](https://github.com/BioJulia/MemoryViews.jl)
to access contiguous storage and BufferIO to manage buffers. A failed scalar load
leaves the reader positioned at the start of the value.

A format parser can use Inscription to read the fields of a header. The parser
decides which fields to read, how to interpret them and how to represent nested
containers. Each custom type needs an explicit representation. Inscription does
not automatically serialize object graphs or preserve references.

Each encoding occupies a positive whole number of bytes. For fields that share
a byte, [unpack the fields together](@ref packed-fields).
