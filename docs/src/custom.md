# Implementing a codec
A **codec** specifies how to read or write one type with one [`Encoding`](@ref).
For example, the same `UInt32` can be encoded as little-endian bytes
or as decimal ASCII text.

The examples below begin with a comprehensive manual implementation of a codec, including most of the optional methods.
However, most codecs do not need the optional methods. In fact, most codecs can be implemented semi-automatically via *codec schemes*.
The codec implementations on this page therefore get simpler and simpler.

## Make a custom `Encoding`
Currently, Inscription exports the following encodings:
* [`LittleEndian`](@ref): The in-memory representation of a value, without padding, in little-endian byte order.
* [`BigEndian`](@ref): Same as above, but in big-endian byte order.
* [`UTF8`](@ref): The UTF-8 encoding of text, e.g. of `Char`.

Making a new encoding is as simple as defining a new zero-sized subtype of `Encoding`:

```julia
struct MyEncoding <: Encoding end
```

## Manual implementation
To manually implement a new codec, implement the following methods for your pair of type and `Encoding`.
See the docstring of each function for details.

| Method | Needed when |
|:-------|:------------|
| [`Inscription.codec_max_encoded_size`](@ref) | Always |
| [`Inscription.codec_try_decode`](@ref) | For reading |
| [`Inscription.codec_try_encode!`](@ref) | For writing |
| [`Inscription.codec_max_output_size`](@ref) | Optional |
| [`Inscription.codec_decode_invalid_type`](@ref) | Optional when reading |
| [`Inscription.codec_encode_invalid_type`](@ref) | Optional when writing |

### [Example: Full manual implementation](@id decimal-example)
This example codec reads and writes unsigned integers as ASCII decimal strings.
That is, the encoded value of `x` is the same bytes as those of `string(x)`.

The codec implements every method in the table above except `codec_encode_invalid_type`, since encoding an unsigned integer can't fail.

Manual codecs read from a [`DecodeInput`](@ref Inscription.DecodeInput) and write to an [`EncodeOutput`](@ref Inscription.EncodeOutput). For more details on their semantics, read the docstrings of [`Inscription.codec_try_decode`](@ref) and [`Inscription.codec_try_encode!`](@ref).

```jldoctest
using Inscription: Inscription, Encoding, load, store, try_load, @?
using BufferIO: CursorReader, VecWriter
using Base.Checked: add_with_overflow, mul_with_overflow

struct ASCIIDecimal <: Encoding end

# Define a custom error type for decoding, and set that type as the payload
# type for DecodeError
@enum ParseError::UInt8 nodigits overflow

Inscription.codec_decode_invalid_type(::Type{<:Unsigned}, ::ASCIIDecimal) = ParseError

# When decoding, a number may have any number of decimal digits
function Inscription.codec_max_encoded_size(::Type{<:Unsigned}, ::ASCIIDecimal)
    Inscription.Unbounded()
end

function Inscription.codec_max_output_size(
        ::Type{T},
        ::ASCIIDecimal
    ) where {T <: Unsigned}
    # Same as ndigits(typemax(T)), but constant folds.
    Val{ceil(Int, log10(typemax(T)))}()
end

function Inscription.codec_try_decode(
        input::Inscription.DecodeInput,
        ::Type{T},
        ::ASCIIDecimal
    ) where {T <: Unsigned}
    value = zero(T)
    n_bytes_read = 0
    while true
        # `peek_byte` loads a byte, or returns `nothing` if the input ends
        # before it. When loading from a reader, it buffers more bytes if
        # needed. It can also return `TooShort()`, which the `@?` macro
        # returns early, if the bytes are only the start of the input.
        byte = @? Inscription.peek_byte(input, n_bytes_read + 1)
        # Stop at the end of the input, or the first byte that isn't a digit
        (byte !== nothing && in(byte, 0x30:0x39)) || break
        (value, of1) = mul_with_overflow(value, T(10))
        (value, of2) = add_with_overflow(value, T(byte - 0x30))
        (of1 | of2) && return Inscription.Invalid(overflow)
        n_bytes_read += 1
    end
    iszero(n_bytes_read) && return Inscription.Invalid(nodigits)
    return (value, n_bytes_read)
end

function Inscription.codec_try_encode!(
        output::Inscription.EncodeOutput,
        x::T,
        ::ASCIIDecimal
    ) where {T <: Unsigned}
    nd = ndigits(x)
    mem = @? Inscription.reserve_bytes(output, nd)
    for i in nd:-1:1
        (x, r) = divrem(x, UInt8(10))
        @inbounds mem[i] = (r + 0x30) % UInt8
    end
    return nd
end

writer = VecWriter()
store(writer, UInt16(1234), ASCIIDecimal())
reader = CursorReader("0042 ")
err = try_load(CursorReader("256"), UInt8, ASCIIDecimal())
(String(writer.vec), load(reader, UInt16, ASCIIDecimal()), err.payload)

# output

("1234", 0x002a, overflow)
```

### Example: Minimal manual implementation
In this example, I will invent the `PaddedHex` encoding, which writes unsigned integers in lowercase hexadecimal, zero-padded to their full bit width. E.g.:
* `0x1234` is encoded as `"1234"`
* `0x0000007a` is encoded as `"0000007a"`

This differs from the more complex codec above in the following respects:
* It only supports encoding, not decoding.
* All encoded values of a given type have the same size.

```jldoctest
using Inscription
using Inscription: EncodeOutput, reserve_bytes

struct PaddedHex <: Encoding end

# The size must be returned as a `Val`
function Inscription.codec_max_encoded_size(::Type{T}, ::PaddedHex) where {T <: Unsigned}
    Val{2 * sizeof(T)}()
end

function Inscription.codec_try_encode!(
        output::EncodeOutput,
        x::T,
        ::PaddedHex
    ) where {T <: Unsigned}
    nb = 2 * sizeof(T)
    shift = 4 * nb - 4
    bytes = @? reserve_bytes(output, nb)
    for i in 1:nb
        u = ((x >> shift) % UInt8) & 0xf
        b = u > 0x9 ? (u - 0x0a + 0x61) : (u + 0x30)
        @inbounds bytes[i] = b
        shift -= 4
    end
    return nb
end

bytes = zeros(UInt8, 8)
encode!(bytes, 0x0000007a, PaddedHex())
String(bytes)

# output

"0000007a"
```

## Codec schemes
Some codecs may be implemented more easily by opting into a *codec scheme*, which defines how a codec can be semi-automatically implemented.

To opt into a codec scheme, add a method to [`Inscription.codec_scheme`](@ref) for your pair of type and `Encoding`.
It defaults to `Inscription.Manual()`, which means the codec requires a manual implementation of the methods in the examples above.

### CodecScheme: `Proxy`
The [`Proxy`](@ref Inscription.Proxy) codec scheme allows a type to be encoded and decoded via an existing codec.

The conversions to and from the proxy type may fail, in which case they return an `Invalid`, whose payload type is given by `codec_encode_invalid_type` or `codec_decode_invalid_type`, respectively. In the example below, neither conversion can fail.

This is most easily demonstrated by example:

```jldoctest
using Inscription
using Inscription: Proxy

struct Person
    height_cm::UInt16
    age::UInt8
end

# Define the Proxy codec scheme
# `Endianness` is an alias for Union{LittleEndian, BigEndian}
# The proxy is given the encoding to use for the tuple, here the same as for `Person`
function Inscription.codec_scheme(::Type{Person}, enc::Endianness)
    Proxy{Tuple{UInt16, UInt8}}(enc)
end

# Build an instance of the proxy type from a value of the given type.
# The proxy is then encoded.
function Inscription.try_to_proxy(x::Person, ::Endianness)
    (x.height_cm, x.age)
end

# Similarly, when decoding, the proxy is decoded, and then a `Person` is constructed
# from the decoded tuple.
function Inscription.try_from_proxy(::Type{Person}, x::Tuple{UInt16, UInt8}, ::Endianness)
    Person(x...)
end

bytes = zeros(UInt8, 3)
encode!(bytes, Person(180, 35), LittleEndian())
person = decode(bytes, Person, LittleEndian())
(bytes, person.height_cm, person.age)

# output

(UInt8[0xb4, 0x00, 0x23], 0x00b4, 0x23)
```

The proxy may use a different encoding than the type itself. This is useful for custom encodings, whose codecs can then reuse the existing ones.
If the encoding differs, the proxy type may even be the type itself. The conversions must still be defined:

```jldoctest
using Inscription
using Inscription: Proxy

# A format where integers are big-endian
struct MyFormat <: Encoding end

Inscription.codec_scheme(::Type{UInt32}, ::MyFormat) = Proxy{UInt32}(BigEndian())
Inscription.try_to_proxy(x::UInt32, ::MyFormat) = x
Inscription.try_from_proxy(::Type{UInt32}, x::UInt32, ::MyFormat) = x

bytes = zeros(UInt8, 4)
encode!(bytes, 0x01020304, MyFormat())
(bytes, decode(bytes, UInt32, MyFormat()))

# output

(UInt8[0x01, 0x02, 0x03, 0x04], 0x01020304)
```

Note that values with a `Proxy` are converted one by one, so arrays of them are not read or written with a single `memcpy`, even when the proxy type is a bits type.

### CodecScheme: `ValidatedBits`
If the encoded values of a type are identical to its in-memory representation, up to byte order, its codec may use a default implementation based on pointer loads and stores, and `reinterpret`. When the encoding matches the platform's byte order, this implementation can e.g. encode whole arrays with `memcpy`.

Such a type can opt into the codec scheme [`ValidatedBits`](@ref). Because `ValidatedBits` signifies a direct mapping between memory and encoded values, it can only be used with the encodings `LittleEndian` and `BigEndian`.
Furthermore, the type must fulfill all the criteria below:

* It must be a bits type, i.e. `isbitstype(T)` is `true`.
* It must not have size zero, because its encoded values would then be empty, which Inscription does not support.
* It must not have padding on any platform. This is stricter than having no padding on the *current* platform. It can be checked with [`Inscription.is_padding_free`](@ref) - see its docstring for the precise semantics.
* If it is a struct, all its fields must be `ValidatedBits` or `RawBits` (see below for `RawBits`).

Besides opting into the codec scheme, you only need to implement [`Inscription.validate_bits`](@ref), and optionally `codec_decode_invalid_type`. Both are only used when decoding:

```jldoctest
using Inscription
using Inscription: Invalid

struct NonEmptyInterval{T <: Integer}
    # Invariant: start <= stop
    start::T
    stop::T
end

Inscription.codec_scheme(::Type{<:NonEmptyInterval}, ::Endianness) = ValidatedBits()

function Inscription.validate_bits(
        ::Type{NonEmptyInterval{T}},
        bytes::NTuple{N, UInt8}
    ) where {T <: Integer, N}
    # The bytes are in native byte order
    (start, stop) = reinterpret(NTuple{2, T}, bytes)
    start > stop ? Invalid() : nothing
end

valid = decode([0x01, 0x05], NonEmptyInterval{UInt8}, LittleEndian())
err = try_decode([0x05, 0x01], NonEmptyInterval{UInt8}, LittleEndian())
(valid.start, valid.stop, err)

# output

(0x01, 0x05, DecodeError(Inscription.DecodeErrorKinds.InvalidData))
```

### CodecScheme: `RawBits`
The simplest codec scheme is [`RawBits`](@ref): a direct mapping between encoded values and the in-memory representation, with no validation. It has the same requirements as `ValidatedBits`, and additionally requires that:
* All bit patterns are valid instances of the type.
* If the type is a struct, all its fields are `RawBits`.

Opting into `RawBits` means that bytes may be reinterpreted directly to and from your type, bypassing its constructors. When the encoding matches the platform's byte order, both encoding and decoding can be done with `memcpy`.

To implement `RawBits`, you only need to opt into the codec scheme:

```jldoctest
using Inscription

struct GridCoordinate
    x::Int32
    y::Int32
end

Inscription.codec_scheme(::Type{GridCoordinate}, ::Endianness) = RawBits()

bytes = zeros(UInt8, 8)
encode!(bytes, GridCoordinate(1, -1), BigEndian())
decode(bytes, GridCoordinate, BigEndian())

# output

GridCoordinate(1, -1)
```

## More information
### Reporting why encoding or decoding failed

Return `Inscription.Invalid()` for a generic encoding or decoding failure.
To provide a reason, declare its type with [`Inscription.codec_decode_invalid_type`](@ref) or
[`Inscription.codec_encode_invalid_type`](@ref) and return `Invalid(reason)`.
The caller gets the reason in `err.payload`. See also the [decimal example](@ref decimal-example).

## Which codec scheme should I choose?

![Guide to implementing a codec](assets/types.svg)
