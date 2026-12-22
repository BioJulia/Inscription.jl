# Decode a T from `mem[i:end]`, and return it with the number of bytes used, or a
# `DecodeError`. The public decoding functions are built on this. They convert their
# index argument to an `Int`, so the internal functions only handle `Int` indices.
# Its checks are in `@boundscheck` blocks, so an `@inbounds` in a caller that propagates
# it, such as `decode`, skips them. The `try_` functions don't propagate it.
@inline function try_decode_sized(
        mem::MemoryView{UInt8}, i::Int, ::Type{T}, enc::Encoding
    )::Union{Tuple{T, Int}, DecodeError} where {T}
    kind = codec_kind(T, enc)
    if proxies_bits_scheme(kind)
        # All encoded values have the same size, so too short input is an error, whatever its
        # bytes are. Not running the codec on it lets loops over `mem` be vectorized.
        n = max_encoded_size(T, enc)::Int
        @boundscheck if !has_bytes(mem, i, n)
            check_start_index(mem, i)
            return decode_error(T, enc, i > length(mem) ? EndOfInput : Truncated)
        end
        result = decode_full(nonempty_suffix(ImmutableMemoryView(mem), i), T, enc)
        result isa Invalid && return decode_error(T, enc, result)
        return result
    elseif !(kind isa BitsScheme)
        @boundscheck check_start_index(mem, i)
        imem = ImmutableMemoryView(mem)
        # The suffix is made after its length is checked, since it's cheaper to make when
        # it is known not to be empty. `i` is compared to the length of `mem`, like callers
        # that loop over `mem` do, so the compiler can remove the comparison.
        result = if holds_any(length(imem) - i + 1, T, enc)
            decode_full(nonempty_suffix(imem, i), T, enc)
        else
            i > length(imem) && return decode_error(T, enc, EndOfInput)
            # Since the input is not empty, the check of a codec that reads one byte is removed
            call_codec_try_decode(MemoryInput{1}(nonempty_suffix(imem, i), true), T, enc)
        end
        result isa TooShort && return decode_error(T, enc, Truncated)
        result isa Invalid && return decode_error(T, enc, result)
        return result
    end
    n = bits_encoded_size(T)
    @boundscheck if !has_bytes(mem, i, n)
        check_start_index(mem, i)
        return decode_error(T, enc, i > length(mem) ? EndOfInput : Truncated)
    end
    x = unsafe_decode_bits(kind, mem, i - 1, T, enc)
    x isa Invalid && return decode_error(T, enc, x)
    return (x, n)
end

# Decode a T from the start of `mem`. If `ends` is false, more bytes may follow `mem`,
# as when loading from a reader's buffer, and `TooShort` means that the result is not
# decided yet.
@inline function decode_start(
        mem::ImmutableMemoryView{UInt8}, ::Type{T}, enc::Encoding, ends::Bool
    )::Union{Tuple{T, Int}, TooShort, Invalid} where {T}
    kind = codec_kind(T, enc)
    if !(kind isa BitsScheme)
        holds_any(length(mem), T, enc) && return decode_full(mem, T, enc)
        # The slow path. It is inlined like the fast path. Outlining it was measured to be
        # slower: passing `mem` to a non-inlined function makes the caller set up a GC frame
        # on every call, and the union result is returned through memory, also on the fast
        # path.
        return call_codec_try_decode(MemoryInput{0}(mem, ends), T, enc)
    end
    # A bits type is decided by all of its bytes, so it's decoded the same either way
    length(mem) < bits_encoded_size(T) && return TooShort()
    return decode_bits(kind, mem, T, enc)
end

# Decode a bits type T from the start of `mem`, which must hold an encoded T
@inline function decode_bits(
        kind, mem::ImmutableMemoryView{UInt8}, ::Type{T}, enc::Endianness
    )::Union{Tuple{T, Int}, Invalid} where {T}
    x = unsafe_decode_bits(kind, mem, 0, T, enc)
    x isa Invalid && return x
    return (x, bits_encoded_size(T))
end

# The fast path: decode with a codec from `mem`, which must hold at least
# `max_encoded_size(T, enc)` bytes. Those decide the result, so the input ends after them,
# also if more bytes may follow. The codec is compiled for a `MemoryInput{L}` with `L` the
# size, so the checks of its reads within the first `L` bytes are removed.
@inline function decode_full(
        mem::ImmutableMemoryView{UInt8}, ::Type{T}, enc::Encoding
    )::Union{Tuple{T, Int}, Invalid} where {T}
    L = max_encoded_size(T, enc)
    input = MemoryInput{L}(@inbounds(MemoryViews.truncate(mem, L)), true)
    result = call_codec_try_decode(input, T, enc)
    result isa TooShort && throw_too_short_error(codec_try_decode, T, enc)
    return result
end

"""
    require_bytes(input::DecodeInput, n::Integer)::Union{ImmutableMemoryView{UInt8}, TooShort}

Get the first `n` bytes of `input`, as a memory view of length `n`, or
[`TooShort`](@ref) if the input has fewer bytes. Use with [`@?`](@ref) in
[`codec_try_decode`](@ref).

See [`codec_try_decode`](@ref) for details on how to use it.
"""
@inline function require_bytes(input::MemoryInput{L}, n::Integer) where {L}
    n = byte_count(n)
    mem = input.mem
    # `n ≤ L` is decided when the codec is compiled, if `n` is a constant
    (n ≤ L || n ≤ length(mem)) || return TooShort()
    return @inbounds MemoryViews.truncate(mem, n)
end

@inline function require_bytes(input::ReaderInput, n::Integer)
    n = byte_count(n)
    (; io, offset, stop) = input
    buffer = get_buffer(io)::ImmutableMemoryView{UInt8}
    # If the input ends before `n` bytes, buffer all of it, so that a codec that asks for
    # more bytes than its maximal size is told apart from a reader that is at EOF
    ends_before = n > stop - offset
    needed = ends_before ? stop : offset + n
    if length(buffer) < needed
        buffer = fill_at_least(io, needed)
        length(buffer) < needed && return TooShort()
    end
    ends_before && return TooShort()
    return @inbounds buffer[(offset + 1):needed]
end

# The count given to `require_bytes`, e.g. a length read from the data. No input has more
# than `typemax(Int)` bytes, so larger counts make the input too short, and don't overflow.
@inline function byte_count(n::Integer)::Int
    n < 0 && throw_negative_count(n)
    return n > typemax(Int) ? typemax(Int) : Int(n)::Int
end

# Buffer at least `n` bytes of `io`, or all bytes up to EOF, and return the buffer.
# `n` may come from corrupt data, and readers may allocate all of the requested size, so
# the buffer is filled in steps proportional to the bytes that have arrived.
# Inlined since refilling was measured to be slower with this function outlined.
# `peek_value` is not inlined, so the callers' code stays small.
@inline function fill_at_least(io::AbstractBufReader, n::Int)::ImmutableMemoryView{UInt8}
    buffer = get_buffer(io)::ImmutableMemoryView{UInt8}
    while length(buffer) < n
        step = min(n, max(2 * length(buffer), MIN_FILL_STEP))
        new_buffer = get_nonempty_buffer(io, step)
        new_buffer === nothing && return get_buffer(io)::ImmutableMemoryView{UInt8}
        length(new_buffer) < step && throw_short_buffer_error(io, step, length(new_buffer))
        buffer = new_buffer
    end
    return buffer
end

const MIN_FILL_STEP = 1 << 16

"""
    peek_byte(input::DecodeInput, i::Integer)::Union{UInt8, Nothing, TooShort}

Get the byte at index `i` of `input`.
If `input` ends before position `i`, return `nothing`.
If byte `i` is not available yet, return a `TooShort`.

Use with `@?` as in `@? peek_byte(input, 5)`

The latter two cases differ in that on `nothing`, the requested byte is known to be
after the input end.
Consider decoding decimal ASCII integers, and seeing the bytes "12" (`0x31 0x32`),
and you call `peek_byte(input, 3)`:
* If it returns `nothing`, it means the input ends after "12", so the decoder can
  emit the number `12`
* If it returns a `TooShort`, more bytes may follow, and the observed "12" could be
  the prefix of "1234", in which case the `TooShort` should be returned.

See [`codec_try_decode`](@ref) for details on how to use it.
"""
@inline function peek_byte(input::MemoryInput{L}, i::Integer) where {L}
    i = Int(i)::Int
    mem = input.mem
    @boundscheck i ≥ 1 || throw_lightboundserror(mem, i)
    (i ≤ L || i ≤ length(mem)) && return @inbounds mem[i]
    return input.ends ? nothing : TooShort()
end

@inline function peek_byte(input::ReaderInput, i::Integer)
    i = Int(i)::Int
    (; io, offset, stop) = input
    @boundscheck i ≥ 1 || throw_lightboundserror(1:(stop - offset), i)
    i > stop - offset && return nothing
    buffer = get_buffer(io)::ImmutableMemoryView{UInt8}
    needed = offset + i
    if length(buffer) < needed
        buffer = fill_at_least(io, needed)
        length(buffer) < needed && return nothing
    end
    return @inbounds buffer[needed]
end

"""
    decode_field(
        input::DecodeInput, ::Type{T}, enc::Encoding
    )::Union{Invalid, TooShort, Tuple{T, Int, DecodeInput}}

Attempt to decode a `T` with the encoding `enc` from the start of `input`. Return
`(x, n, rest)`, where `x::T` was decoded from the first `n` bytes, and `rest` is a new
`DecodeInput` that represents `input` with the first `n` bytes removed.

On error, return [`TooShort`](@ref) or [`Invalid`](@ref) as `try_decode(input, T, enc)`.
Propagate them with [`@?`](@ref).

Do not add methods to this function. It is intended to be used in the implementation
of [`codec_try_decode`](@ref) for types whose encoded values contain encoded values of
other types. For example, a struct with two fields may encode each of the fields, tab-separated.

Since this function reads `input`, it may invalidate previous views obtained from `input`,
see [`DecodeInput`](@ref) for details.

# Examples
A pair of `Char`s, encoded one after another in UTF-8. Since encoded `Char`s vary in
size, the second one is decoded from `rest`, which starts after the first one:

```jldoctest
using Inscription: DecodeInput, decode_field

struct CharPair
    a::Char
    b::Char
end

# Each `Char` takes at most 4 bytes in UTF-8
Inscription.codec_max_encoded_size(::Type{CharPair}, ::UTF8) = Val(8)

@inline function Inscription.codec_try_decode(input::DecodeInput, ::Type{CharPair}, ::UTF8)
    (a, n, rest) = @? decode_field(input, Char, UTF8())
    (b, m, _) = @? decode_field(rest, Char, UTF8())
    return (CharPair(a, b), n + m)
end

pair = decode(collect(codeunits("aø")), CharPair, UTF8())
(pair.a, pair.b)

# output

('a', 'ø')
```
"""
@inline function decode_field(input::MemoryInput{L}, ::Type{T}, enc::Encoding) where {L, T}
    N = max_encoded_size(T, enc)
    mem = input.mem
    kind = codec_kind(T, enc)
    # `L ≥ N` is decided when the codec is compiled
    if N isa Int && (L ≥ N || length(mem) ≥ N)
        result = kind isa BitsScheme ? decode_bits(kind, mem, T, enc) : decode_full(mem, T, enc)
        result isa Invalid && return result
        (x, n) = result
        # `n ≤ N`, so the rest has at least `L - N` bytes
        return (x, n, MemoryInput{max(L - N, 0)}(unsafe_suffix(mem, n + 1), input.ends))
    end
    result = decode_start(mem, T, enc, input.ends)
    result isa Union{TooShort, Invalid} && return result
    (x, n) = result
    return (x, n, MemoryInput{0}(unsafe_suffix(mem, n + 1), input.ends))
end

@inline function decode_field(input::ReaderInput, ::Type{T}, enc::Encoding) where {T}
    result = decode_reader(input, T, enc, max_encoded_size(T, enc))
    result isa Union{TooShort, Invalid} && return result
    (x, n) = result
    return (x, n, ReaderInput(input.io, input.offset + n, input.stop))
end

# Decode a T from the start of `input`, filling the buffer of its reader as needed.
@inline function decode_reader(
        input::ReaderInput, ::Type{T}, enc::Encoding, ::Unbounded
    )::Union{Tuple{T, Int}, TooShort, Invalid} where {T}
    return call_codec_try_decode(input, T, enc)
end

@inline function decode_reader(
        input::ReaderInput, ::Type{T}, enc::Encoding, N::Int
    )::Union{Tuple{T, Int}, TooShort, Invalid} where {T}
    kind = codec_kind(T, enc)
    if kind isa BitsScheme
        return decode_bits(kind, (@? require_bytes(input, N)), T, enc)
    elseif n_buffered(input) ≥ N
        # No need to fill the buffer, so use the fast path
        buffer = get_buffer(input.io)::ImmutableMemoryView{UInt8}
        return decode_full(unsafe_suffix(buffer, input.offset + 1), T, enc)
    end
    # As for memory, the input of a bounded codec ends after N bytes
    field = ReaderInput(input.io, input.offset, min(input.stop, input.offset + N))
    result = call_codec_try_decode(field, T, enc)
    result isa TooShort && n_buffered(field) ≥ N && throw_too_short_error(codec_try_decode, T, enc)
    return result
end

# The number of bytes that the codec may have read from the input
@inline n_buffered(input::MemoryInput) = length(input.mem)
@inline function n_buffered(input::ReaderInput)
    return min(input.stop, length(get_buffer(input.io)::ImmutableMemoryView{UInt8})) - input.offset
end
