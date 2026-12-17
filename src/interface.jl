"""
    try_decode(mem, [i::Integer,] ::Type{T}, enc::Encoding)::Union{T, DecodeError}

Decode a `T` from `mem`, starting at index `i` (default: 1).
Return the value, or return a [`DecodeError`](@ref) if decoding failed.
`mem` is converted to `ImmutableMemoryView{UInt8}` before decoding.

`i` must be in `1:length(mem)+1`, or a `LightBoundsError` is thrown.

To support your own type, implement a codec, see [`Encoding`](@ref).

See also: [`decode`](@ref), [`try_load`](@ref), [`try_decode_next`](@ref), [`try_decode_exact`](@ref)

# Examples
```jldoctest
julia> try_decode(MemoryView([0x01, 0x02, 0x03]), UInt16, LittleEndian())
0x0201

julia> try_decode(MemoryView([0x01, 0x02, 0x03]), 2, UInt16, LittleEndian())
0x0302

julia> try_decode(MemoryView([0x01]), UInt16, LittleEndian())
DecodeError{Union{}}(Inscription.DecodeErrorKinds.Truncated)

julia> try_decode(MemoryView([0x02]), Bool, LittleEndian())
DecodeError(Inscription.DecodeErrorKinds.InvalidData)
```
"""
@inline function try_decode(
        mem, i::Integer, ::Type{T}, enc::Encoding
    )::Union{T, DecodeError} where {T}
    mem = input_bytes(mem)
    (x, _) = @? try_decode_sized(mem, Int(i)::Int, T, enc)
    return x
end

@inline function try_decode(mem, ::Type{T}, enc::Encoding) where {T}
    return try_decode(mem, 1, T, enc)
end

"""
    decode(mem, [i::Integer,] ::Type{T}, enc::Encoding)::T

Decode a `T` from `mem`, starting at index `i` (default: 1).
Return the value, or throw a [`DecodeError`](@ref) if decoding failed.
`mem` is converted to `ImmutableMemoryView{UInt8}` before decoding.

`i` must be in `1:length(mem)+1`, or a `LightBoundsError` is thrown.

To support your own type, implement a codec, see [`Encoding`](@ref).

In `@inbounds` context, the caller must guarantee that `i ≥ 1`, and that the `MemoryView`
has at least length `length(mem) ≥ i - 1 + max_encoded_size(T, enc)`. If that is
[`Unbounded`](@ref), the caller must guarantee only that `i` is in `1:length(mem)+1`.

See also: [`try_decode`](@ref), [`load`](@ref), [`decode_next`](@ref), [`decode_exact`](@ref)

# Examples
```jldoctest
julia> decode(MemoryView([0x01, 0x02, 0x03]), UInt16, BigEndian())
0x0102

julia> decode(MemoryView([0x01, 0x02, 0x03]), 2, UInt16, BigEndian())
0x0203

julia> decode(MemoryView(UInt8[]), UInt16, BigEndian())
ERROR: DecodeError: End of input: no bytes left to decode
[...]
```
"""
Base.@propagate_inbounds function decode(
        mem, i::Integer, ::Type{T}, enc::Encoding
    )::T where {T}
    mem = input_bytes(mem)
    # Calls `try_decode_sized` directly, so that `@inbounds` reaches its checks
    result = try_decode_sized(mem, Int(i)::Int, T, enc)
    result isa DecodeError && throw_decode_error(result)
    return first(result)
end

Base.@propagate_inbounds function decode(mem, ::Type{T}, enc::Encoding) where {T}
    return decode(mem, 1, T, enc)
end

"""
    try_decode_next(mem, i::Integer, ::Type{T}, enc::Encoding)::Union{Tuple{T, Int}, DecodeError}

Like [`try_decode`](@ref), but return the value together with the index after its
encoding, which is where the next value starts.
`mem` is converted to `ImmutableMemoryView{UInt8}`.

This is meant for decoding a sequence of values, in particular of types whose encodings
vary in size, such as `Char` with [`UTF8`](@ref). Like `try_decode`, it ignores
`@inbounds`.

# Examples
```jldoctest
julia> mem = MemoryView("aé");

julia> try_decode_next(mem, 1, Char, UTF8())
('a', 2)

julia> try_decode_next(mem, 2, Char, UTF8())
('é', 4)

julia> try_decode_next(mem, 4, Char, UTF8())
DecodeError{Union{}}(Inscription.DecodeErrorKinds.EndOfInput)
```
"""
@inline function try_decode_next(
        mem, i::Integer, ::Type{T}, enc::Encoding
    )::Union{Tuple{T, Int}, DecodeError} where {T}
    mem = input_bytes(mem)
    i = Int(i)::Int
    (x, n) = @? try_decode_sized(mem, i, T, enc)
    return (x, i + n)
end

"""
    decode_next(mem, i::Integer, ::Type{T}, enc::Encoding)::Tuple{T, Int}

Like [`try_decode_next`](@ref), but throw the [`DecodeError`](@ref) instead of returning
it. `mem` is converted to `ImmutableMemoryView{UInt8}`.

Supports `@inbounds` in the same way as [`decode`](@ref).

# Examples
```jldoctest
julia> function decode_chars(mem::MemoryView{UInt8})
           chars = Char[]
           i = 1
           while i ≤ length(mem)
               (c, i) = decode_next(mem, i, Char, UTF8())
               push!(chars, c)
           end
           return chars
       end;

julia> decode_chars(MemoryView("a€!"))
3-element Vector{Char}:
 'a': ASCII/Unicode U+0061 (category Ll: Letter, lowercase)
 '€': Unicode U+20AC (category Sc: Symbol, currency)
 '!': ASCII/Unicode U+0021 (category Po: Punctuation, other)
```
"""
Base.@propagate_inbounds function decode_next(
        mem, i::Integer, ::Type{T}, enc::Encoding
    )::Tuple{T, Int} where {T}
    mem = input_bytes(mem)
    i = Int(i)::Int
    # Calls `try_decode_sized` directly, so that `@inbounds` reaches its checks
    result = try_decode_sized(mem, i, T, enc)
    result isa DecodeError && throw_decode_error(result)
    (x, n) = result
    return (x, i + n)
end

"""
    try_decode_exact(mem, [i::Integer,] ::Type{T}, enc::Encoding)::Union{T, DecodeError}

Like [`try_decode`](@ref), but the bytes from `i` (default: 1) to the end of `mem` must
be exactly one encoding of a `T`. If the encoding ends before the end of `mem`, return a
[`DecodeError`](@ref) of kind `TrailingData`.

This function is useful when you need *a priori* information to determine when the
encoding ends. For example, when decoding the decimal string `"12"` to a `UInt8`,
this could be the concatenated encodings for `0x01`, then `0x02`, or the encoding
of `UInt8(12)`.

See also [`try_load_exact`](@ref).

# Examples
```jldoctest
julia> try_decode_exact(MemoryView([0x01, 0x02]), UInt16, BigEndian())
0x0102

julia> try_decode_exact(MemoryView([0x01, 0x02, 0x03]), UInt16, BigEndian())
DecodeError{Union{}}(Inscription.DecodeErrorKinds.TrailingData)

julia> try_decode_exact(MemoryView([0x01, 0x02, 0x03]), 2, UInt16, BigEndian())
0x0203

julia> try_decode_exact(MemoryView([0x01]), UInt16, BigEndian())
DecodeError{Union{}}(Inscription.DecodeErrorKinds.Truncated)
```
"""
@inline function try_decode_exact(
        mem, i::Integer, ::Type{T}, enc::Encoding
    )::Union{T, DecodeError} where {T}
    mem = input_bytes(mem)
    i = Int(i)::Int
    (x, n) = @? try_decode_sized(mem, i, T, enc)
    # `try_decode_sized` checked that `i` is valid and that `n` bytes remain from it
    n == length(mem) - i + 1 || return decode_error(T, enc, TrailingData)
    return x
end

@inline function try_decode_exact(mem, ::Type{T}, enc::Encoding) where {T}
    return try_decode_exact(mem, 1, T, enc)
end

"""
    decode_exact(mem, [i::Integer,] ::Type{T}, enc::Encoding)::T

Like [`try_decode_exact`](@ref), but throw the [`DecodeError`](@ref) instead of returning
it. Supports `@inbounds` in the same way as [`decode`](@ref).

# Examples
```jldoctest
julia> decode_exact(MemoryView("é"), Char, UTF8())
'é': Unicode U+00E9 (category Ll: Letter, lowercase)

julia> decode_exact(MemoryView("éa"), Char, UTF8())
ERROR: DecodeError: Trailing data: the input continues after the encoded value
[...]
```
"""
Base.@propagate_inbounds function decode_exact(
        mem, i::Integer, ::Type{T}, enc::Encoding
    )::T where {T}
    mem = input_bytes(mem)
    i = Int(i)::Int
    # Calls `try_decode_sized` directly, so that `@inbounds` reaches its checks
    result = try_decode_sized(mem, i, T, enc)
    result isa DecodeError && throw_decode_error(result)
    (x, n) = result
    n == length(mem) - i + 1 || throw_decode_error(decode_error(T, enc, TrailingData))
    return x
end

Base.@propagate_inbounds function decode_exact(mem, ::Type{T}, enc::Encoding) where {T}
    return decode_exact(mem, 1, T, enc)
end

"""
    try_encode!(mem, [i::Integer,] x::T, enc::Encoding)::Union{Int, EncodeError}

Encode `x` into `mem`, starting at index `i` (default: 1).
Return the number of bytes written, or an [`EncodeError`](@ref).
`mem` is converted to a `MutableMemoryView{UInt8}`.

The error kind is:
* `InsufficientSpace` if the bytes from `i` to the end of `mem` are too few for the
  encoding of `x`;
* `InvalidValue` if `x` can't be encoded with `enc`. Then the error may have a payload
  that tells why, see [`EncodeError`](@ref).

On error, the bytes from `i` up to [`max_encoded_size(T, enc)`](@ref max_encoded_size)
bytes later, but not beyond the end of `mem`, may have been written, and their contents
are unspecified. For `InsufficientSpace`, these are the bytes that a successful encoding
would have covered.

On success, only the bytes of the encoding are written, no extra bytes.

To support your own type, implement a codec, see [`Encoding`](@ref).

See also: [`encode!`](@ref), [`store`](@ref)

# Examples
```jldoctest
julia> v = zeros(UInt8, 3);

julia> try_encode!(MemoryView(v), 0x0102, BigEndian()), v
(2, UInt8[0x01, 0x02, 0x00])

julia> try_encode!(MemoryView(v), 2, 0x0304, BigEndian()), v
(2, UInt8[0x01, 0x03, 0x04])

julia> try_encode!(MemoryView(v), 0x01020304, BigEndian()) # too short
EncodeError{Union{}}(Inscription.EncodeErrorKinds.InsufficientSpace)
```
"""
@inline function try_encode!(
        mem, i::Integer, x, enc::Encoding
    )::Union{Int, EncodeError}
    mem = output_bytes(mem)
    return _try_encode!(mem, Int(i)::Int, x, enc)
end

@inline function try_encode!(mem, x, enc::Encoding)
    return try_encode!(mem, 1, x, enc)
end

"""
    encode!(mem, [i::Integer,] x::T, enc::Encoding)::Int

Like [`try_encode!`](@ref), but throw instead of returning an [`EncodeError`](@ref):
* When the bytes from `i` to the end of `mem` are too few, throw a `LightBoundsError`.
* When `x` can't be encoded, throw the `EncodeError` of kind `InvalidValue`.

As for `try_encode!`, if both apply, either may be thrown.

`i` must be in `1:length(mem)+1`. With `@inbounds`, also guarantee that at least
[`max_encoded_size(T, enc)`](@ref max_encoded_size) bytes remain from `i` if the size is bounded.

# Examples
```jldoctest
julia> v = zeros(UInt8, 3);

julia> encode!(MemoryView(v), 2, 0x0102, BigEndian()), v
(2, UInt8[0x00, 0x01, 0x02])

julia> encode!(MemoryView(v), 2, 0x01020304, BigEndian())
ERROR: LightBoundsErrors.LightBoundsError: out-of-bounds indexing: `collection[2:5]`, where:
[...]
```
"""
Base.@propagate_inbounds function encode!(
        mem, i::Integer, x::T, enc::Encoding
    )::Int where {T}
    mem = output_bytes(mem)
    i = Int(i)::Int
    # Calls `_try_encode!` directly, so that `@inbounds` reaches its checks
    result = _try_encode!(mem, i, x, enc)
    result isa EncodeError && throw_encode_failure(mem, i, T, enc, result)
    return result
end

Base.@propagate_inbounds function encode!(mem, x, enc::Encoding)
    return encode!(mem, 1, x, enc)
end

# Throw the error of `encode!` for `err`, returned when encoding a T at the valid start
# index `i`. For lack of space, that is a `LightBoundsError`. A hand-written codec doesn't
# say how many bytes it needed, but at least one more byte than `mem` has.
# Inlined for the same reason as `check_start_index`.
@inline function throw_encode_failure(
        mem::MemoryView, i::Int, ::Type{T}, enc::Encoding, err::EncodeError
    ) where {T}
    err.kind === InsufficientSpace || throw_encode_error(err)
    stop = if codec_kind(T, enc) isa BitsScheme
        i + bits_encoded_size(T) - 1
    else
        length(mem) + 1
    end
    return @inline throw_lightboundserror(mem, i:stop)
end

# Whether `i` is a valid start index of `mem`, and at least n bytes remain from it.
# For i ≥ 1, `length(mem) - i + 1` can't overflow.
@inline has_bytes(mem::MemoryView, i::Int, n::Int) = i ≥ 1 && length(mem) - i + 1 ≥ n

# Throw a `LightBoundsError` unless `i` is in `1:length(mem)+1`, the start indices of
# `mem[i:end]`. Unlike a `BoundsError`, the error holds no reference to `mem`, so the
# error branch doesn't make `mem` escape. Otherwise, the caller would also have to set up
# a GC frame for `mem`, on the fast path too, e.g. when it created `mem` from a `Vector`.
# The `@inline` keeps `mem` from being passed to a non-inlined function.
@inline function check_start_index(mem::MemoryView, i::Int)
    ((i - 1) % UInt) > (length(mem) % UInt) && @inline throw_lightboundserror(mem, i)
    return nothing
end

# `mem[i:end]`, without checking that `i` is in `1:length(mem)`.
# Cheaper than `unsafe_suffix`, which must handle that the suffix may be empty.
@inline function nonempty_suffix(mem::ImmutableMemoryView{UInt8}, i::Int)
    ref = @inbounds memoryref(MemoryViews.unsafe_memoryref(mem), i)
    return ImmutableMemoryView(MemoryViews.unsafe_from_parts(ref, length(mem) - i + 1))
end

@inline function nonempty_suffix(mem::MutableMemoryView{UInt8}, i::Int)
    ref = @inbounds memoryref(memoryref(mem), i)
    return MemoryViews.unsafe_from_parts(ref, length(mem) - i + 1)
end

# `mem[i:end]`, without checking that `i` is in `1:length(mem)+1`.
# Unlike slicing, this returns `mem` itself for i == 1, which is constant-folded.
@inline unsafe_suffix(mem::MemoryView, i::Int) = last(@inbounds split_at(mem, i))
