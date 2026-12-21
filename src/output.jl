# The implementation of `try_encode!`. Its checks are in `@boundscheck` blocks, so an
# `@inbounds` in a caller that propagates it, such as `encode!`, skips them.
# `try_encode!` doesn't propagate it.
@inline function _try_encode!(
        mem::MutableMemoryView{UInt8}, i::Int, x::T, enc::Encoding
    )::Union{Int, EncodeError} where {T}
    if !(codec_kind(T, enc) isa BitsScheme)
        @boundscheck check_start_index(mem, i)
        # As in `try_decode_sized`, make the suffix after its length is checked. If `mem` has
        # no room, the codec must still run, since it may return `Invalid`.
        result = if holds_output(length(mem) - i + 1, T, enc)
            encode_full(nonempty_suffix(mem, i), x, enc)
        else
            encode_short(unsafe_suffix(mem, i), x, enc)
        end
        result isa TooShort && return encode_error(T, enc, InsufficientSpace)
        result isa Invalid && return encode_error(T, enc, result)
        return result
    end
    n = bits_encoded_size(T)
    @boundscheck if !has_bytes(mem, i, n)
        check_start_index(mem, i)
        return encode_error(T, enc, InsufficientSpace)
    end
    unsafe_encode_bits!(mem, i - 1, x, enc)
    return n
end

# Encode `x` at the start of `mem`, the counterpart of `decode_start`
@inline function encode_start(mem::MutableMemoryView{UInt8}, x::T, enc::Encoding)::Union{Int, TooShort, Invalid} where {T}
    if !(codec_kind(T, enc) isa BitsScheme)
        holds_output(length(mem), T, enc) && return encode_full(mem, x, enc)
        return encode_short(mem, x, enc)
    end
    n = bits_encoded_size(T)
    length(mem) < n && return TooShort(n)
    unsafe_encode_bits!(mem, 0, x, enc)
    return n
end

# The fast path: encode with a codec into `mem`, which must hold at least
# `max_output_size(T, enc)` bytes, see `decode_full`.
@inline function encode_full(mem::MutableMemoryView{UInt8}, x::T, enc::Encoding)::Union{Int, Invalid} where {T}
    L = max_output_size(T, enc)
    output = EncodeOutput{L}(@inbounds(MemoryViews.truncate(mem, L)))
    result = call_codec_try_encode!(output, x, enc)
    result isa TooShort && throw_too_short_error(codec_try_encode!, T, enc)
    return result
end

# The slow path: encode with a codec into `mem`, which may be too short
@inline function encode_short(mem::MutableMemoryView{UInt8}, x, enc::Encoding)::Union{Int, TooShort, Invalid}
    return call_codec_try_encode!(EncodeOutput{0}(mem), x, enc)
end

"""
    reserve_bytes(output::EncodeOutput, n::Integer)::Union{MutableMemoryView{UInt8}, TooShort}

Get the first `n` bytes of `output`, as a mutable memory view of length `n`, for the
codec to write, or [`TooShort`](@ref) if the output has fewer bytes. Use with
[`@?`](@ref) in [`codec_try_encode!`](@ref).
"""
@inline function reserve_bytes(output::EncodeOutput{L}, n::Integer) where {L}
    n = Int(n)::Int
    n < 0 && throw_negative_count(n)
    mem = output.mem
    (n ≤ L || n ≤ length(mem)) || return TooShort(output.offset + n)
    return @inbounds MemoryViews.truncate(mem, n)
end

"""
    encode_field(
        output::EncodeOutput, x::T, enc::Encoding
    )::Union{Tuple{Int, EncodeOutput}, TooShort, Invalid}

Attempt to encode `x` with encoding `enc` to the start of `output`. On success,
Return `(n, rest)`, where `n` is the number of bytes written, and `rest` is a new
`EncodeOutput` containing the bytes *after* the written data.

On error, return [`TooShort`](@ref), or an [`Invalid`](@ref)
as `try_encode(output, x, enc)`. Propagate them with [`@?`](@ref).

Do not add methods to this function. It is intended to be used in the implementation
of [`codec_try_encode!`](@ref) for types whose encoded values contain encoded values of
other types. For example, a struct with two fields may encode each of the fields, tab-separated.

# Examples
A pair of `Char`s, encoded one after another in UTF-8. Since encoded `Char`s vary in
size, the second one is encoded into `rest`, which starts after the first one:

```jldoctest
using Inscription: EncodeOutput, encode_field

struct CharPair
    a::Char
    b::Char
end

# Each `Char` takes at most 4 bytes in UTF-8
Inscription.codec_max_encoded_size(::Type{CharPair}, ::UTF8) = Val(8)

@inline function Inscription.codec_try_encode!(output::EncodeOutput, x::CharPair, ::UTF8)
    (n, rest) = @? encode_field(output, x.a, UTF8())
    (m, _) = @? encode_field(rest, x.b, UTF8())
    return n + m
end

mem = zeros(UInt8, 8)
n = encode!(mem, CharPair('a', 'ø'), UTF8())
String(mem[1:n])

# output

"aø"
```
"""
@inline function encode_field(output::EncodeOutput{L}, x::T, enc::Encoding) where {L, T}
    N = max_output_size(T, enc)
    mem = output.mem
    if N isa Int && (L ≥ N || length(mem) ≥ N)
        n = if codec_kind(T, enc) isa BitsScheme
            unsafe_encode_bits!(mem, 0, x, enc)
            N
        else
            @? encode_full(mem, x, enc)
        end
        return (n, EncodeOutput{max(L - N, 0)}(unsafe_suffix(mem, n + 1), output.offset + n))
    end
    result = encode_start(mem, x, enc)
    # The count of `TooShort` is from the start of `mem`
    result isa TooShort && return TooShort(output.offset + result.needed)
    result isa Invalid && return result
    return (result, EncodeOutput{0}(unsafe_suffix(mem, result + 1), output.offset + result))
end
