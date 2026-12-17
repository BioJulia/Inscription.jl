# Working directly with buffers

Use [`load`](@ref) or [`store`](@ref) for ordinary I/O. For example,
`load(reader, NTuple{3, UInt64}, LittleEndian())` reads three integers as
a single value. For large arrays, try [bulk operations](@ref bulk-operations)
before managing the buffer yourself.

## Check a buffer once

If profiling shows that individual bounds checks matter, request a buffer
large enough for the entire record. Check its length, decode the fields,
then call `consume` once. The reader stays at the start of the record until
that call.

Here is the [binary header](@ref header-example) with explicit field offsets.
This version returns `nothing` for both clean EOF and a partial header.

```jldoctest
using BufferIO: AbstractBufReader, get_nonempty_buffer, consume, CursorReader
using Inscription
using MemoryViews: ImmutableMemoryView
const LE = LittleEndian()

struct Header
    ID   ::NTuple{2, UInt8}
    CM   ::UInt8
    FLG  ::UInt8
    MTIME::UInt32
    XFL  ::UInt8
    OS   ::UInt8
    XLEN ::UInt16
end

function try_load_bgzip_header(io::AbstractBufReader)::Union{Header, Nothing}
    # Check the result even for a reader supplied by another package.
    buffer = get_nonempty_buffer(io, 12)::Union{Nothing, ImmutableMemoryView{UInt8}}
    buffer === nothing && return nothing # EOF before 12 bytes
    checkbounds(buffer, 12)
    # Call `decode` in an inbounds context, since we know we have 12 bytes now.
    header = @inbounds begin
        Header(
            decode(buffer, 1, NTuple{2, UInt8}, LE),
            buffer[3], buffer[4],
            decode(buffer, 5, UInt32, LE),
            buffer[9], buffer[10],
            decode(buffer, 11, UInt16, LE),
        )
    end
    consume(io, 12)
    return header
end

rdr = CursorReader(collect(0x00:0xff))
header = try_load_bgzip_header(rdr)

# output

Header((0x00, 0x01), 0x02, 0x03, 0x07060504, 0x08, 0x09, 0x0b0a)
```

### Bounds checks

Only use `@inbounds` on throwing scalar memory operations after proving that
the starting index is valid and enough bytes remain for
[`max_encoded_size`](@ref) when decoding or [`max_output_size`](@ref) when encoding.
If the relevant bound is unbounded, the caller must still
guarantee a valid starting index. Scalar `try_` functions and BufferIO
operations retain their checks.

## [Unpack fields that share a byte](@id packed-fields)

Inscription processes whole bytes. On Julia 1.14 or later, a primitive with a
width of 20 bits cannot use either bits scheme. Two such fields fit in five
bytes. Decode two overlapping little-endian words, then extract the low and
high 20 bits respectively.

```julia
using Core.Intrinsics: trunc_int
using BufferIO: AbstractBufReader, CursorReader, get_nonempty_buffer, consume
using Inscription: decode, LittleEndian

primitive type U20 20 end

function load_two_u20(io::AbstractBufReader)
    buffer = @something get_nonempty_buffer(io, 5) return nothing
    a = decode(buffer, 1, UInt32, LittleEndian())
    b = decode(buffer, 2, UInt32, LittleEndian())
    consume(io, 5)
    return (trunc_int(U20, a), trunc_int(U20, b >> 12))
end

load_two_u20(CursorReader([0x01, 0x02, 0x03, 0x04, 0x05]))
# (U20(0x30201), U20(0x05040))
```
