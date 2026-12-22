# Implementing a codec
A **codec** specifies how to read or write one type with one [`Encoding`](@ref).
For example, the same `UInt32` can be encoded as little-endian bytes
or as decimal ASCII text.

The examples below will begin with a comprehensive manual implementation of a codec, with all optional methods defined.
However, most codecs do not need all optional methods. In fact, most codecs can be implemented semi-automatically via *codec schemes*.
This page will show increasingly simple codec implementations.

## Make a custom `Encoding`
Currently, Inscription exports the following encodings:
* `LittleEndian`: Write the in-memory representation of a type without padding in little-endian byte order
* `BigEndian`: Same as above, but in big-endian byte order 
* `UTF8`: Representing the UTF8 encoding. Currently, only has a codec for `Char`.

Making a new encoding is as simple as making a new zero-sized type subtyping `Encoding`:

```julia
struct MyEncoding <: Encoding end
```

## Manual implementation
To manually implement a new codec, implement the following methods for your `Encoding` / type pair.
See the docstrings of each function for details

| Method | Needed when |
|:-------|:------------|
| [`Inscription.codec_max_encoded_size`](@ref) | Always | 
| [`Inscription.codec_try_decode`](@ref) | For reading |
| [`Inscription.codec_try_encode!`](@ref) | For writing |
| [`Inscription.codec_max_output_size`](@ref) | Optional |
| [`Inscription.codec_decode_invalid_type`](@ref) | Optional when reading |
| [`Inscription.codec_encode_invalid_type`](@ref) | Optional when writing |

### Example: Full manual implementation
This example codec reads and writes integers as ASCII decimal strings.
That is, it produces the same byte sequence as `string(x)`.

This codec implements everything except `codec_encode_invalid_type`.

Manual codecs read from `DecodeInput` and write to `EncodeInput`. For more details of their semantics, read the docstrings of [`codec_try_decode`](@ref) and [`codec_try_encode`](@ref).

```jldoctest
using Inscription: Inscription, Encoding, DecodeError, load, store, try_load, @?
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
        (value, of1) = mul_with_overflow(value, UInt8(10))
        (value, of2) = add_with_overflow(value, (byte - 0x30))
        (of1 | of2) && return return Inscription.Invalid(overflow)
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
```

### Example: Minimal manual implementation
In this example, I will invent the `PaddedHex` encoding, which writes unsigned integers in lowercase hexadecimal padded to their bitwidth. E.g.:
* `0x1234` is serialized as `"1234"`
* `0x0000007a` is serialized as `"0000007a"`

This differs from the more complex encoding above in the following respects:
* It only supports encoding, not decoding
* The encoding is fixed length

```jldoctest
using Inscription: DecodeInput, require_bytes, Invalid

struct PaddedHex <: Encoding end

Inscription.codec_max_encoded_size(::Type{T}, ::PaddedHex) where {T <: Unsigned} = 2 * sizeof(T)

function Inscription.codec_try_encode!(
        output::EncodeOutput,
        x::Type{T},
        ::PaddedHex  
) where {T <: Unsigned}
    nb = 2 * sizeof(T)
    shift = 8 * nb - 4
    bytes = @? require_bytes(input, nb)
    for i in 0:nb-1
        u = ((x >> shift) % UInt8) & 0xf
        b = u > 0x9 ? (u + 0x61 - 0x0a) : u + 0x30
        @inbounds bytes[i + 1] = b
        shift -= 4
    end
    nb
end
```

## CodecSchemes
Some codecs may be implemented more easily via opting into a *codec scheme*, which defines how a codec can be semi-automatically implemented.

To opt into a codec scheme, define `Inscription.codec_scheme(::Type{T}, ::Encoding)`.
This defaults to `Inscription.Manual()`, which means the codec requires a manual implementation of the methods in the examples above.

### CodecScheme: `Proxy`
The Proxy codec scheme allows a type to be encoded and decoded via another pair of type and encoding, which already has a codec.
This is most easily demonstrated via example.

The encoding and decoding can be fallible, and carry a payload of a type defined by `codec_encode_invalid_type` or `codec_encode_invalid_type`. Here, I don't care about the error payload, so the `Invalid` has the default payload of `nothing`.

```jldoctest
using Inscription: Inscription, Invalid

struct Person
    height_cm::UInt16
    age::UInt8
end

# Define the Proxy codec sceme
# Endianness is a const for Union{LittleEndian, BigEndian}
# The proxy is given the encoding to use for the tuple, here the same as for `Person`
function Inscription.codec_scheme(::Type{Person}, enc::Endianness)
    Proxy{Tuple{UInt16, UInt8}}(enc)
end

# Build an instance of the proxy type from a value of the given type.
# The proxy type is then encoded
function Inscription.try_to_proxy(x::Person, ::Endianness)
    (x.start, x.stop)
end

# Similarly, when decoding, the proxy type is decoded, and then Person constructed
# from the decoded tuple
function Inscription.try_from_proxy(::Type{Person}, x::Tuple{UInt16, UInt8}, ::Endianness)
    Person(x...)
end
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
If the encoded value is identical to the in-memory representation of a type, its codec may use a default implementation which uses pointer stores and loads, and `reinterpret`. This default implementation can e.g. encode with `memcpy`.

Because `ValidatedBits` represents a direct mapping from memory to encoding, this codec scheme is only valid for the encodings `LittleEndian` or `BigEndian`.

Such a type can opt into the codec scheme `ValidatedBits` - however, this trait is only valid for certain types which fullfill all the below criteria:

* The type is a bitstype
* It does not have size zero, because that would imply a length zero encoded value, which Inscription does not support.
* The type must not have padding on any platform. This check is more conservative than whether Julia's *current implementation* contains padding. This can be checked with [`Inscription.is_padding_free`](@ref) - see its docstring for the precise semantics.
* If it is a struct, all its fields must be `ValidatedBits` or `RawBits` (see below for `RawBits`)

To implement `ValidatedBits`, implement only `validate_bits` and optionally `codec_decode_invalid_type`:

```jldoctest
using Inscription

using Inscription: Inscription, Invalid, ValidatedBits

struct NonEmptyInterval{T <: Integer}
    # Invariant: Start <= stop
    start::T
    stop::T
end

Inscription.codec_scheme(::Type{<:NonEmptyInterval}, ::Endianness) = ValidatedBits()

function Inscription.validate_bits(
      ::Type{T},
      bytes::NTuple{N, UInt8}
  ) where {I <: Integer, T <: NonEmptyInterval{T}, N}
    (start, stop) = reinterpret(NTuple{2, I}, bytes)
    start > stop ? Invalid() : nothing
end
```

### CodecScheme: `RawBits`
The simplest coding scheme is `RawBits`: A direct mapping between encoded value and in-memory representation. It has all the same requirements as `ValidatedBits`, but further requires:
* All bitpatterns are valid instances of the type.
* If the type is a struct, all its fields are `RawType`

Opting into `RawBits` means the bytes may be reinterpreted directly to and from your type and encoding and decoding can be done with `memcpy`.

To implement `RawBits`, users need nothing more than to opt into the trait

```jldoctest
using Inscription: Inscription, RawBits

struct GridCoordinate
    x::Int
    y::Int
end

Inscription.codec_scheme(::Type{<:NonEmptyInterval}, ::Endianness) = RawBits()
```

## More information
### `Invalid` encoding / decoding

Return `Inscription.Invalid()` for a generic encoding or decoding failure.
To provide a reason, declare its type with [`Inscription.codec_decode_invalid_type`](@ref) or
[`Inscription.codec_encode_invalid_type`](@ref) and return `Invalid(reason)`.
The caller gets the reason in `err.payload`. See the [decimal example](@ref decimal-example).

## Which codec scheme should I choose?

![Guide to implementing a codec](assets/types.svg)
