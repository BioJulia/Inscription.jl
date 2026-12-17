# Codec examples

Each example defines one representation and uses the ordinary I/O functions.
See [Choosing a codec](custom.md) for the requirements of each scheme.

## [Read a binary header with RawBits](@id header-example)

The first 12 bytes of a BGZF block header contain eight integers. This struct
holds the raw fields. Every combination of field values can be represented,
including bytes that a format parser would reject as a BGZF header.

```jldoctest
using Inscription, BufferIO

struct Header
    ID   ::NTuple{2, UInt8}
    CM   ::UInt8
    FLG  ::UInt8
    MTIME::UInt32
    XFL  ::UInt8
    OS   ::UInt8
    XLEN ::UInt16
end

Inscription.codec_scheme(::Type{Header}, ::Endianness) = RawBits()

reader = CursorReader(collect(0x00:0xff))
load(reader, Header, LittleEndian())

# output

Header((0x00, 0x01), 0x02, 0x03, 0x07060504, 0x08, 0x09, 0x0b0a)
```

This loads the header in one operation. If validation must happen before
consuming any bytes, include that check in the codec. For explicit control over
consumption, see [Working directly with buffers](performance.md).

## [Enforce an invariant with ValidatedBits](@id validated-example)

The constructor rejects odd integers. Because bits codecs bypass constructors,
`validate_bits` must enforce the same rule on the native-order bytes.

```jldoctest
using Inscription, BufferIO

struct EvenInteger
    x::Int64

    EvenInteger(x::Int64) = isodd(x) ? throw(ArgumentError("expected an even integer")) : new(x)
end

function Inscription.codec_scheme(::Type{EvenInteger}, ::Inscription.Endianness)
    ValidatedBits()
end

function Inscription.validate_bits(::Type{EvenInteger}, bytes::NTuple{8, UInt8})
    u64 = Inscription.as_unsigned(bytes)
    iseven(u64) ? nothing : Inscription.Invalid()
end

bytes = zeros(UInt8, 8)
encode!(bytes, Int64(3), LittleEndian())
reader = CursorReader(bytes)
err = try_load(reader, EvenInteger, LittleEndian())
@assert err.kind === DecodeErrorKinds.InvalidData
@assert load(reader, Int64, LittleEndian()) == 3

encode!(bytes, EvenInteger(4), LittleEndian())
decode(bytes, EvenInteger, LittleEndian())

# output

EvenInteger(4)
```

## [Omit struct padding with a Proxy](@id proxy-example)

The fields of `Padded` occupy nine bytes on the wire. A tuple encodes the
fields in order and omits any padding in their Julia representation.

```jldoctest
using Inscription

struct Padded
    a::UInt64
    b::UInt8
    # N.B: 7 bytes of padding
end

function Inscription.codec_scheme(::Type{Padded}, ::Inscription.Endianness)
    Inscription.Proxy{Tuple{UInt64, UInt8}}()
end

Inscription.try_to_proxy(x::Padded, ::Inscription.Endianness) = (x.a, x.b)

function Inscription.try_from_proxy(
        ::Type{Padded},
        x::Tuple{UInt64, UInt8},
        ::Inscription.Endianness
    )
    Padded(x[1], x[2])
end

bytes = zeros(UInt8, 9)
@assert encode!(bytes, Padded(0x3837363534333231, 0x39), LittleEndian()) == 9
decode_exact(bytes, Padded, LittleEndian())

# output

Padded(0x3837363534333231, 0x39)
```

## [Encode a fixed-width hexadecimal number](@id hex-example)

This manual codec writes a `UInt32` as eight lowercase ASCII hexadecimal digits,
including leading zeros. The decoder rejects uppercase letters and other bytes
outside the two accepted ranges.

```jldoctest
using Inscription: Inscription, Encoding, decode, encode!, @?

struct LowerCaseHexadecimal <: Encoding end

function try_hex_digit(byte::UInt8)
    if in(byte, 0x30:0x39)
        return byte - 0x30
    elseif in(byte, 0x61:0x66)
        return byte - 0x57
    else
        return nothing
    end
end

function to_hex_digit(u::UInt32)
    (u < 0x0a ? u + 0x30 : u + 0x57) % UInt8
end

function Inscription.codec_max_encoded_size(::Type{UInt32}, ::LowerCaseHexadecimal)
    Val{8}() # Always 8 bytes, hence that's its max
end

function Inscription.codec_try_decode(
        # This type wraps the input memory, or the input reader
        input::Inscription.DecodeInput,
        ::Type{UInt32},
        ::LowerCaseHexadecimal
    )
    # Propagate TooShort if the eight bytes are unavailable.
    bytes = @? Inscription.require_bytes(input, 8)
    # 8 hexadecimal digits are 32 bits, so this can't overflow
    result = UInt32(0)
    # `@inbounds` is safe here because `require_bytes` guarantees exactly
    # 8 bytes.
    @inbounds for i in 1:8
        byte = bytes[i]
        digit = @something try_hex_digit(byte) return Inscription.Invalid()
        result = (result << 4) | digit
    end
    return (result, 8)
end

function Inscription.codec_try_encode!(
        output::Inscription.EncodeOutput,
        x::UInt32,
        ::LowerCaseHexadecimal
    )
    # `reserve_bytes` is the same as `require_bytes` above, but for `EncodeOutput`
    bytes = @? Inscription.reserve_bytes(output, 8)
    @inbounds for i in 8:-1:1
        (x, r) = divrem(x, UInt32(16))
        bytes[i] = to_hex_digit(r)
    end
    return 8 # return n bytes written
end

mem = zeros(UInt8, 8)
encode!(mem, 0x0123abcf, LowerCaseHexadecimal())
(String(copy(mem)), decode(mem, UInt32, LowerCaseHexadecimal()))

# output

("0123abcf", 0x0123abcf)
```

## [Parse a decimal integer with typed errors](@id decimal-example)

This decoder accepts any number of leading zeros and stops before the first
non-digit. Its input is unbounded even though the encoder emits at most ten
digits. The caller can distinguish `NoDigits` from `Overflow` and retry an
overflow with a wider type if that type has a codec.

```jldoctest
using Inscription: Inscription, Encoding, DecodeError, load, store, try_load, @?
using BufferIO: CursorReader, VecWriter

struct ASCIIDecimal <: Encoding end

@enum ParseError::UInt8 NoDigits Overflow

Inscription.codec_decode_invalid_type(::Type{UInt32}, ::ASCIIDecimal) = ParseError

function Inscription.codec_max_encoded_size(::Type{UInt32}, ::ASCIIDecimal)
    # If the encoding had disallowed leading zeros, this could have been
    # Val{10}(), the maximal length of UInt32 in decimal.
    Inscription.Unbounded()
end

function Inscription.codec_try_decode(
        input::Inscription.DecodeInput,
        ::Type{UInt32},
        ::ASCIIDecimal
    )
    value = UInt64(0)
    n_bytes_read = 0
    while true
        # `peek_byte` loads a byte, or returns `nothing` if the input ends
        # before it. When loading from a reader, it buffers more bytes if
        # needed. It can also return `TooShort()`, which the `@?` macro
        # returns early, if the bytes are only the start of the input.
        byte = @? Inscription.peek_byte(input, n_bytes_read + 1)
        # Stop at the end of the input, or the first byte that isn't a digit
        (byte !== nothing && in(byte, 0x30:0x39)) || break
        value = value * 10 + (byte - 0x30)
        value > typemax(UInt32) && return Inscription.Invalid(Overflow)
        n_bytes_read += 1
    end
    iszero(n_bytes_read) && return Inscription.Invalid(NoDigits)
    return (value % UInt32, n_bytes_read)
end

function Inscription.codec_try_encode!(
        output::Inscription.EncodeOutput,
        x::UInt32,
        ::ASCIIDecimal
    )
    nd = ndigits(x)
    mem = @? Inscription.reserve_bytes(output, nd)
    for i in nd:-1:1
        (x, r) = divrem(x, UInt32(10))
        @inbounds mem[i] = (r + 0x30) % UInt8
    end
    return nd
end

wtr = VecWriter()
store(wtr, UInt32(123), ASCIIDecimal())
rdr = CursorReader("00456 ")
err = try_load(CursorReader("4294967296"), UInt32, ASCIIDecimal())
(String(wtr.vec), load(rdr, UInt32, ASCIIDecimal()), err.payload)

# output

("123", 0x000001c8, Overflow)
```
