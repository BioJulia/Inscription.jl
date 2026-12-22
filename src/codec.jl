"""
    max_encoded_size(::Type{T}, enc::Encoding)::Union{Int, Unbounded}

Upper bound on the size in bytes of any encoded `T` with `enc`,
or [`Unbounded()`](@ref Unbounded) if there is none.

This bound includes decoder lookahead and is also sufficient for encoding.
For a potentially smaller bound when writing, see [`max_output_size`](@ref).

This function calls [`codec_max_encoded_size`](@ref) internally.
Do not add methods to this function. Implement a codec instead, see [`Encoding`](@ref).

# Examples
```jldoctest
julia> max_encoded_size(UInt32, LittleEndian())
4

julia> max_encoded_size(Char, UTF8())
4
```
"""
@inline function max_encoded_size(::Type{T}, enc::Encoding)::Union{Int, Unbounded} where {T}
    return codec_size(codec_max_encoded_size, T, enc)
end

"""
    max_output_size(::Type{T}, enc::Encoding)::Union{Int, Unbounded}

Number of bytes sufficient to encode any `T` with `enc`, including temporary space,
or [`Unbounded()`](@ref Unbounded) if there is no bound. A particular value may need
less space. Use this bound for [`encode!`](@ref) with `@inbounds`.

Defaults to [`max_encoded_size`](@ref). A codec can specify a smaller bound with
[`codec_max_output_size`](@ref). Proxies inherit their proxy type's bound and
tuples sum their elements' bounds. Do not add methods to this function.
"""
@inline function max_output_size(::Type{T}, enc::Encoding)::Union{Int, Unbounded} where {T}
    return codec_size(codec_max_output_size, T, enc)
end

# Dispatches on the scheme, see `decode_invalid_type_of`
@inline function codec_size(f::F, ::Type{T}, enc::Encoding) where {F, T}
    return codec_size_of(f, codec_kind(T, enc), T, enc)
end

@inline codec_size_of(f, ::BitsScheme, ::Type{T}, ::Encoding) where {T} = bits_encoded_size(T)
@inline codec_size_of(f, ::Manual, ::Type{T}, enc::Encoding) where {T} = val_size(f, f(T, enc), T, enc)
@inline function codec_size_of(f::F, scheme::Proxy{P}, ::Type, ::Encoding) where {F, P}
    return codec_size_of(f, codec_kind(P, scheme.enc), P, scheme.enc)
end

@inline function holds_output(len::Int, ::Type{T}, enc::Encoding) where {T}
    N = max_output_size(T, enc)
    return N isa Int && len ≥ N
end

# Validate either size trait before using it as a static bound. The check constant-folds.
@inline function val_size(f, ::Val{N}, ::Type{T}, enc::Encoding)::Int where {N, T}
    N isa Int && N ≥ 1 || throw_max_size_error(f, T, enc, N)
    return N
end

@inline val_size(f, x::Unbounded, ::Type, ::Encoding) = x
val_size(f, ::NoCodec, ::Type{T}, enc::Encoding) where {T} = throw_no_codec_error(T, enc)
val_size(f, x, ::Type{T}, enc::Encoding) where {T} = throw_max_size_error(f, T, enc, x)

@noinline function throw_no_codec_error(::Type{T}, enc::Encoding) where {T}
    throw(
        ArgumentError(
            "There is no codec for `$T` with `$enc`. To add one, see `Inscription.codec_scheme` " *
                "and `Inscription.Encoding`. Methods added to the functions of Inscription are only " *
                "used for types that have a codec."
        )
    )
end

# Whether `len` bytes are known to hold any encoded T. Never so for unbounded types.
@inline function holds_any(len::Int, ::Type{T}, enc::Encoding)::Bool where {T}
    N = max_encoded_size(T, enc)
    return N isa Int && len ≥ N
end

@noinline function throw_max_size_error(f, ::Type{T}, enc::Encoding, x) where {T}
    return error(
        "`$(nameof(f))` for `$T` with `$enc` broke its contract: it must return " *
            "`Val(n)` for a positive `n::Int`, or `Unbounded()`, but returned the size `$(repr(x))`"
    )
end

"""
    codec_max_encoded_size(::Type{T}, ::E)::Union{Val{N}, Unbounded}

Extension point of a hand-written codec for the value type `T` and the concrete encoding
type `E`, see [`Encoding`](@ref). Never call it directly; call
[`max_encoded_size`](@ref).

Return `Val(N)`, where `N` is a positive constant `Int` sufficient for both decoding
and encoding any `T`. Include all lookahead, writes and reservations. The input of
[`codec_try_decode`](@ref) ends after `N` bytes even if more bytes follow.
Return [`Unbounded()`](@ref Unbounded) if there is no such bound.

If encoding needs less space, also implement [`codec_max_output_size`](@ref).
"""
codec_max_encoded_size(::Type, ::Encoding) = NoCodec()

"""
    codec_max_output_size(::Type{T}, ::E)::Union{Val{N}, Unbounded}

Optional extension point for a manual codec. Defaults to [`codec_max_encoded_size`](@ref).
Return `Val(N)` for a positive constant `N::Int` no larger than the common bound.
Include every write and reservation, including temporary space and failed attempts.
The encoder must never return [`TooShort`](@ref) when given `N` bytes.

For example, a decimal `UInt32` codec can return `Val(10)` here while accepting
arbitrarily many leading zeros on input. This bound does not limit decoding.
Call [`max_output_size`](@ref) to query it.
"""
codec_max_output_size(T::Type, enc::Encoding) = codec_max_encoded_size(T, enc)


"""
    codec_try_decode(
        input::DecodeInput, ::Type{T}, ::E
    )::Union{Tuple{T, Int}, TooShort, Invalid}

Attempt to decode a `T` from the start of `input` and return it with the number of bytes it was
decoded from, or else return [`TooShort`](@ref) or [`Invalid`](@ref) on error.

This function should not be called directly. Add a method to this function under a [`Manual`](@ref)
codec scheme to implement decoding for a codec.

For more details, see the extended help below.

# Examples
```jldoctest
using Inscription: DecodeInput, require_bytes

struct U24
    x::UInt32
end

Inscription.codec_max_encoded_size(::Type{U24}, ::BigEndian) = Val(3)

@inline function Inscription.codec_try_decode(input::DecodeInput, ::Type{U24}, ::BigEndian)
    b = @? require_bytes(input, 3)
    # `b` has length 3, so these are in bounds, and their checks are removed
    return (U24((UInt32(b[1]) << 16) | (UInt32(b[2]) << 8) | UInt32(b[3])), 3)
end

decode([0x01, 0x02, 0x03], U24, BigEndian()).x

# output

0x00010203
```

# Extended help
## Contract
Codecs must be pure, in that the result should depend only on the bytes read from `input`,
which must be at most `codec_max_encoded_size(T, ::E)`.
On success, the number of used bytes must be at least 1. You may read bytes beyond the
number of returned bytes (e.g. a tab-separated field may read the two bytes "a\\t",
but only consume the first byte).

## Reading `input`
Read the input only via [`require_bytes`](@ref), [`peek_byte`](@ref) and
[`decode_field`](@ref). These functions may return `TooShort` if the requested bytes
are not available. If these bytes are needed to decode the `T`, return the `TooShort`.
It may be automatically propagated with [`@?`](@ref), as in `@? peek_byte(input, 1)`.

Calling [`require_bytes`](@ref) gets a view of `input`. Since `require_bytes`,
`peek_byte` or `decode_field` may request more bytes, this may invalidate existing views.
The rule is that if a previous call (in the current `codec_try_decode` call)
requested a byte at position N, future calls requesting any bytes at positions 1:N
will not invalidate the view.
## Errors
`TooShort` should generally not be manually constructed. Instead, propagate it when
it's returned from the functions reading `input`.

Return `Invalid{P}` when the data is known to not begin with a valid encoded `T`.
`P` is given by [`codec_decode_invalid_type`](@ref). You can also return an `Invalid{Q}`
with `Q <: P`.
For example, if a codec has `String <: P` defined via
`codec_decode_invalid_type(::Type{T}, ::E) = String`, you can return `Invalid("Bad magic byte")`.

`P` defaults to `Nothing`, allowing use of the shortcut `Invalid() === Invalid(nothing)`.
"""
function codec_try_decode end

"""
    codec_try_encode!(output::EncodeOutput, x::T, ::E)::Union{Int, TooShort, Invalid}

Attempt to encode `x` into the start of `output`, returning the number of bytes encoded if it succeeded,
or else `TooShort` or `Invalid` on error.

This function should not be called directly. Add a method to this function under a [`Manual`](@ref)
codec scheme to implement encoding for a codec.

For more details, see the extended help below.

# Examples
A hypothetical 24-bit unsigned integer `U24`, encoded in 3 bytes:

```jldoctest
using Inscription: EncodeOutput, reserve_bytes

struct U24
    x::UInt32
end

Inscription.codec_max_encoded_size(::Type{U24}, ::BigEndian) = Val(3)

@inline function Inscription.codec_try_encode!(output::EncodeOutput, v::U24, ::BigEndian)
    mem = @? reserve_bytes(output, 3)
    mem[1] = (v.x >> 16) % UInt8
    mem[2] = (v.x >> 8) % UInt8
    mem[3] = v.x % UInt8
    return 3
end

mem = zeros(UInt8, 3)
encode!(mem, U24(0x010203), BigEndian())
mem

# output

3-element Vector{UInt8}:
 0x01
 0x02
 0x03
```

# Extended help
## Contract
On success, the returned byte count `n` must be positive, and the codec must not
write to any bytes of `output` after the first `n` bytes.

On failure, this function must write to at most the first `max_output_size(T, enc)` bytes
of `output`. If that is `Unbounded()`, this function may write to any byte of the output.

A writer may call the codec again with a larger buffer after `TooShort`.
Each attempt must start from scratch and may encounter bytes written by earlier attempts.

## Writing to `output`
To write to `output`, use [`reserve_bytes`](@ref) or [`encode_field`](@ref). These may return
`TooShort`, if not enough bytes are available, which then should be returned from this function,
if these bytes are needed. Avoid returning `TooShort` in other situations. You may use the
[`@?`](@ref) macro.

## Error handling
`TooShort` should generally not be manually constructed. Instead, propagate it when
it's returned from the functions writing to `output`.

`Invalid` works like for [`codec_try_decode`](@ref): return `Invalid` if `x` can't be encoded.
This must be of type `Invalid{Q}`, where `Q <: P`, where `P` is
[`codec_encode_invalid_type(T, E())`](@ref codec_encode_invalid_type)`.
Thus, the returned `Invalid` contains a payload of type `Q`, which can be used to signal
why `x` could not be encoded. The type `P` defaults to `Nothing`, so invalid can be returned
with `Invalid()`. This payload is what ends up in the `EncodeError` returned to, or thrown to
the user.
"""
function codec_try_encode! end

# The package calls hand-written codecs only through these two functions, which check the
# byte count a codec returns. They also call the codec of proxied types, which is part of
# the package, so its byte count is not checked. Callers trust it with `@inbounds`, e.g. to consume it from a
# reader or writer, or to slice the rest of a memory view.

@inline function call_codec_try_decode(
        input::DecodeInput, ::Type{T}, enc::Encoding
    )::Union{Tuple{T, Int}, TooShort, Invalid} where {T}
    scheme = codec_kind(T, enc)
    scheme isa Proxy && return proxy_try_decode(input, T, scheme, enc)
    result = codec_try_decode(input, T, enc)
    result isa TooShort && return result
    result isa Invalid && return as_decode_invalid(result, codec_try_decode, T, enc)
    (x, n) = result
    # Check only what keeps a broken codec from causing undefined behaviour or endless
    # loops, see `valid_count`. LLVM often removes this check, when the codec has checked
    # the length itself. Its other contract violations are its own bugs, and are not
    # caught here.
    len = n_buffered(input)
    valid_count(n, len) || throw_count_error(codec_try_decode, T, enc, n, len)
    return (x, n)
end

@inline function call_codec_try_encode!(
        output::EncodeOutput, x::T, enc::Encoding
    )::Union{Int, TooShort, Invalid} where {T}
    scheme = codec_kind(T, enc)
    scheme isa Proxy && return proxy_try_encode!(output, x, scheme, enc)
    n = codec_try_encode!(output, x, enc)
    n isa TooShort && return n
    n isa Invalid && return as_encode_invalid(n, codec_try_encode!, T, enc)
    # Check only what keeps a broken codec from causing undefined behaviour or endless
    # loops, see `call_codec_try_decode`.
    len = length(output.mem)
    valid_count(n, len) || throw_count_error(codec_try_encode!, T, enc, n, len)
    return n
end

# Whether the byte count `n` returned by a codec for memory of length `len` is in
# `1:len`. A count above `len` would make callers read or consume bytes beyond the
# memory. Since each view ends at its respective bound, this also checks
# that `n` is at most that bound. A count of zero would make loops that decode or encode until
# the end of the data never end. One comparison checks both bounds.
@inline valid_count(n::Int, len::Int) = ((n - 1) % UInt) < (len % UInt)

# Outlined, and given the length rather than `mem`, so the error path doesn't make `mem`
# escape, see `check_start_index`.
@noinline function throw_count_error(f, ::Type{T}, enc::Encoding, n, mem_length::Int) where {T}
    return error(
        "`$(nameof(f))` for `$T` with `$enc` broke its contract: it returned a byte count " *
            "of $n, which is not in 1:length(mem), where length(mem) == $mem_length"
    )
end

@noinline function throw_too_short_error(f, ::Type{T}, enc::Encoding) where {T}
    bound = f === codec_try_encode! ? max_output_size : max_encoded_size
    return error(
        "`$(nameof(f))` for `$T` with `$enc` broke its contract: it returned `TooShort` " *
            "although it was given `$(nameof(bound))` bytes"
    )
end

@noinline throw_negative_count(n::Integer) = throw(ArgumentError("expected a non-negative count, got $n"))
