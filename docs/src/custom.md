# Choosing a codec

A **codec** specifies how to read or write one type with one [`Encoding`](@ref).
For example, the same `UInt32` can have a little-endian binary representation
and a decimal text representation. Define a zero-sized subtype of `Encoding`
when you need a new representation.

Extend Inscription through codecs. A codec works in memory, on BufferIO streams,
in bulk operations and inside other codecs. Which public I/O functions call
each other is an implementation detail.

## Pick the first applicable scheme

| Representation | Scheme | Example |
|:---------------|:-------|:--------|
| Padding-free native layout up to byte order, every bit pattern valid | [`RawBits`](@ref) | [Binary header](@ref header-example) |
| Same layout, some bit patterns need validation | [`ValidatedBits`](@ref) | [Even integer](@ref validated-example) |
| Convertible to a type with an existing codec | [`Proxy`](@ref Inscription.Proxy) | [Padded struct](@ref proxy-example) |
| Custom byte-level logic | [`Manual`](@ref Inscription.Manual) | [Hexadecimal](@ref hex-example), [decimal](@ref decimal-example) |

Choose a derived scheme by implementing [`Inscription.codec_scheme`](@ref).
It defaults to `Manual()`. You can implement just the direction you need.

## Use the native layout

The bits schemes apply only to [`Endianness`](@ref) encodings. Each primitive
field is byte-swapped when necessary. Both schemes allow bulk stores to copy
dense arrays directly in native byte order. Prefer them over a proxy when
their requirements hold.

```jldoctest
using Inscription

struct Point2D
    x::Float64
    y::Float64
end

Inscription.codec_scheme(::Type{Point2D}, ::Endianness) = RawBits()

decode(zeros(UInt8, 16), Point2D, LittleEndian())

# output

Point2D(0.0, 0.0)
```

### Check the whole type

Both bits schemes bypass constructors. Consider invariants involving multiple
fields, such as a lower bound that must be less than an upper bound.

* Use `RawBits` only if all fields recursively use `RawBits` and every combination is valid.
* For `ValidatedBits`, each field must use `RawBits` or `ValidatedBits`.
  Inscription checks the fields before calling [`Inscription.validate_bits`](@ref)
  on the native-order bytes of the whole struct. Return `nothing` for valid bytes
  and `Inscription.Invalid()` for an invalid representation.

### Check the layout

The type must be a nonempty bits type and pass [`Inscription.is_padding_free`](@ref).
Inscription checks the strictest supported alignment, so a struct can be
ineligible even if it has no padding on your machine.

Consider this struct.

```julia
struct Foo
    a::UInt32
    b::Float16
end
```
Its fields occupy six bytes. The strictest layout adds two bytes of trailing padding, ruling out both bits schemes.

`Tuple`s are special-cased structs, and allow padding. Padding is ignored when encoding and decoding, i.e. the fields are written in order, without padding.

## Reuse an existing codec

Declare `Proxy{P}()` to encode a value through the codec for `P` with the same
encoding. Implement [`Inscription.try_to_proxy`](@ref) for writing and
[`Inscription.try_from_proxy`](@ref) for reading. Either conversion may return
[`Inscription.Invalid`](@ref) if the value cannot be represented.

```jldoctest
using Inscription: Inscription, Proxy, Endianness, LittleEndian, decode

struct Record
    kind::UInt8
    id::UInt32
end

Inscription.codec_scheme(::Type{Record}, ::Endianness) = Proxy{Tuple{UInt8, UInt32}}()
Inscription.try_to_proxy(x::Record, ::Endianness) = (x.kind, x.id)
function Inscription.try_from_proxy(::Type{Record}, (kind, id)::Tuple{UInt8, UInt32}, ::Endianness)
    return Record(kind, id)
end

record = decode([0x01, 0x02, 0x00, 0x00, 0x00], Record, LittleEndian())
(record.kind, record.id)

# output

(0x01, 0x00000002)
```

The tuple gives `Record` a five-byte representation. Errors from the tuple
and the conversions propagate to the caller. A proxy converts each element
individually during bulk operations.

## Write a manual codec

Start with the [fixed-width example](@ref hex-example). Use ordinary methods
on the type and encoding pair.

| Method | When needed | Successful result |
|:-------|:------------|:------------------|
| [`Inscription.codec_max_encoded_size`](@ref) | Always | `Val(N)` for a positive constant byte bound or [`Inscription.Unbounded()`](@ref Inscription.Unbounded) |
| [`Inscription.codec_max_output_size`](@ref) | Optional for writing | `Val(N)` for a tighter output bound |
| [`Inscription.codec_try_decode`](@ref) | Reading | `(value, bytes_read)` |
| [`Inscription.codec_try_encode!`](@ref) | Writing | `bytes_written` |

For a bounded codec the decoder sees an end at byte `N` even if more bytes
follow. Include any required lookahead when choosing the bound. A reader
waits for the bytes the decoder actually requests.

The same bound applies to writing by default. If a smaller bound suffices,
include all reservations, even for temporary space or failed attempts, when
choosing it. See the [decimal example](@ref decimal-example).

* Read from [`Inscription.DecodeInput`](@ref) using [`Inscription.require_bytes`](@ref),
  [`Inscription.peek_byte`](@ref) or [`Inscription.decode_field`](@ref).
* Write to [`Inscription.EncodeOutput`](@ref) using [`Inscription.reserve_bytes`](@ref)
  or [`Inscription.encode_field`](@ref).
* Propagate `TooShort` with [`@?`](@ref). For a peek, `nothing` means the input
  ended before that byte. `TooShort` can mean more bytes may arrive.

### Report invalid data or values

Return `Inscription.Invalid()` for a generic failure. To provide a reason, declare
its type with [`Inscription.codec_decode_invalid_type`](@ref) or
[`Inscription.codec_encode_invalid_type`](@ref) and return `Invalid(reason)`.
The caller gets the reason in `err.payload`. See the [decimal example](@ref decimal-example).

For a manual codec that forwards field errors, include the child payload types
in the parent declaration or translate the errors. Include `Nothing` if you
also return `Invalid()`. Changing a child codec's declared payload type can
affect callers that propagate its errors.

## [Common codec pitfalls](@id codec-pitfalls)

* Bits schemes bypass constructors. Check the invariants of the complete value.
* A successful codec must report a **positive** number of bytes. Exclude
  lookahead from the count. Write only the reported bytes on success.
* A read that reaches farther into the input can invalidate earlier views.
  Reacquire views as needed and never return one from a decoder.
* Inscription may retry a codec on the same bytes. Avoid side effects and
  depend only on the documented input and output operations.

## Decision tree

![Guide to implementing a codec](assets/types.svg)

For representations that cross byte boundaries, see [packed fields](@ref packed-fields).
