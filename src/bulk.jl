# A chunk may end at a buffer boundary without a codec error. The kernels
# return a pair then, and a BulkFailure only for a definitive failure.
# Memory prefixes treat the input or destination as complete.
@inline bulk_bytes(r::Tuple{Int, Int}) = r[2]
@inline bulk_bytes(r::BulkFailure) = r.bytes
@inline advance(n, b, r::BulkFailure) = BulkFailure(n + r.elements, b + r.bytes, r.error)
@inline advance(n, b, r::Tuple{Int, Int}) = (n + r[1], b + r[2])

"""
    decode_prefix!(dst, src, enc::Encoding)::Union{Tuple{Int, Int}, BulkFailure}

Decode elements from the start of the bytes `src` into `dst`, until `dst` is full or
the next element fails to decode.
Return `(n_elements_decoded, n_bytes_read)` on success.

A short result is a [`BulkFailure`](@ref) carrying the progress and decoding error.
Use [`decode_all!`](@ref) to throw the error instead.

The argument `dst` is converted to a `MutableMemoryView{T}`, and `src` to
`ImmutableMemoryView{UInt8}`. `dst` and `src` may not alias (overlap in memory).

The decoder treats `src` as complete input. If trailing bytes form a valid value
on their own, the decoder accepts it even if more bytes could change the value.

See also: [`encode_prefix!`](@ref), [`load_prefix!`](@ref)

# Examples
```jldoctest
julia> dst = zeros(UInt16, 3); src = [0x01, 0x00, 0x02, 0x00, 0x03];

julia> r = decode_prefix!(dst, src, LittleEndian());

julia> (r.elements, r.bytes, r.error.kind === DecodeErrorKinds.Truncated)
(2, 4, true)

julia> dst
3-element Vector{UInt16}:
 0x0001
 0x0002
 0x0000
```
"""
function decode_prefix!(dst, src, enc::Encoding)
    return _decode_prefix!(output_elements(dst), input_bytes(src), enc)
end

function _decode_prefix!(
        dst::MutableMemoryView{T}, src::MemoryView{UInt8}, enc::Encoding
    ) where {T}
    return decode_elements!(dst, ImmutableMemoryView(src), enc, true)
end

"""
    decode_all!(dst, src, enc::Encoding)::Int

Decode elements from the start of the bytes `src` until `dst` is full, and return the
number of bytes of `src` used. Bytes of `src` after those used are allowed, and are
ignored.

The argument `dst` is converted to a `MutableMemoryView{T}`, and `src` to
`ImmutableMemoryView{UInt8}`. `dst` and `src` may not alias (overlap in memory).

If an element fails to decode, throw its [`DecodeError`](@ref), as [`decode`](@ref)
throws it at the index where the element starts.
So if `src` ends between two elements, the error is `EndOfInput`.
`Truncated` means that `src` ended partway through an element.
When `decode_all!` throws, the elements before the failing one have been
written to the start of `dst`.

See also: [`encode_all!`](@ref), [`load_all!`](@ref)

# Examples
```jldoctest
julia> dst = zeros(UInt16, 2);

julia> decode_all!(dst, [0x01, 0x00, 0x02, 0x00, 0x03], LittleEndian()), dst
(4, UInt16[0x0001, 0x0002])

julia> decode_all!(dst, [0x01, 0x00, 0x02], LittleEndian())
ERROR: DecodeError: Truncated input: the input ended partway through an encoded value
[...]
```
"""
function decode_all!(dst, src, enc::Encoding)::Int
    dst = output_elements(dst)
    src = input_bytes(src)
    result = _decode_prefix!(dst, src, enc)
    result isa BulkFailure && throw_decode_error(result.error)
    return result[2]
end

# Decode elements of src into dst. If `complete` is false, src is not the complete input,
# so only decode elements that the bytes in src decide, see `codec_try_decode`.
@inline function decode_elements!(
        dst::MutableMemoryView{T},
        src::ImmutableMemoryView{UInt8},
        enc::Encoding,
        complete::Bool,
    ) where {T}
    kind = codec_kind(T, enc)
    if kind isa BitsScheme
        # Fixed size: each whole element in src is decided
        element_size = bits_encoded_size(T)
        n_max = min(length(dst), div(length(src), element_size))
        if kind isa RawBits && is_dense_bits(T)
            unsafe_bulk_load!(dst, src, n_max, enc)
        else
            for i in 1:n_max
                x = unsafe_decode_bits(kind, src, (i - 1) * element_size, T, enc)
                x isa Invalid && return BulkFailure(i - 1, (i - 1) * element_size, decode_error(T, enc, x))
                @inbounds dst[i] = x
            end
        end
        b = n_max * element_size
        if complete && n_max < length(dst)
            err = decode_error(T, enc, b == length(src) ? EndOfInput : Truncated)
            return BulkFailure(n_max, b, err)
        end
        return (n_max, b)
    end
    n_elements = 0
    n_bytes = 0
    while n_elements < length(dst)
        rest = @inbounds src[(n_bytes + 1):end]
        # With partial input, an element that is not decided yet also gives `TooShort`
        result = decode_start(rest, T, enc, complete)
        if result isa TooShort
            complete || break
            err = decode_error(T, enc, isempty(rest) ? EndOfInput : Truncated)
            return BulkFailure(n_elements, n_bytes, err)
        elseif result isa Invalid
            return BulkFailure(n_elements, n_bytes, decode_error(T, enc, result))
        end
        (x, n) = result
        n_elements += 1
        @inbounds dst[n_elements] = x
        n_bytes += n
    end
    return (n_elements, n_bytes)
end

# Decode the first n elements of src into dst. T must be RawBits and dense bits.
# The caller must check the lengths.
@inline function unsafe_bulk_load!(
        dst::MutableMemoryView{T}, src::ImmutableMemoryView{UInt8}, n::Int, e::Endianness
    ) where {T}
    if sizeof(T) == 1 || e === NATIVE_ENDIAN
        GC.@preserve dst src unsafe_copyto!(Ptr{UInt8}(pointer(dst)), pointer(src), n * sizeof(T))
    else
        for i in 0:(n - 1)
            x = unsafe_decode_bits(RawBits(), src, i * sizeof(T), T, e)::T
            unsafe_store_at!(dst, x, i * sizeof(T))
        end
    end
    return nothing
end

"""
    encode_prefix!(dst, src, enc::Encoding)::Union{Tuple{Int, Int}, BulkFailure}

Encode elements of `src` into the start of the bytes `dst`, until `src` is exhausted,
`dst` has no room for the next element, or the next element can't be encoded.
Return `(n_elements_encoded, n_bytes_written)` on success.

A short result is a [`BulkFailure`](@ref) carrying the progress and encoding error.
Use [`encode_all!`](@ref) to throw on failure.

The argument `dst` is converted to `MutableMemoryView{UInt8}`, and `src` to
`ImmutableMemoryView{T}`. These two arrays may not alias (overlap in memory).

On failure, only the first `result.bytes` bytes belong to completed elements.
The failed attempt may have changed up to [`max_output_size(T, enc)`](@ref max_output_size)
additional bytes within `dst`.

See also: [`decode_prefix!`](@ref), [`store_prefix`](@ref)

# Examples
```jldoctest
julia> dst = zeros(UInt8, 5);

julia> r = encode_prefix!(MemoryView(dst), MemoryView(UInt16[1, 2, 3]), BigEndian());

julia> (r.elements, r.bytes, r.error.kind === EncodeErrorKinds.InsufficientSpace)
(2, 4, true)

julia> dst
5-element Vector{UInt8}:
 0x00
 0x01
 0x00
 0x02
 0x00
```
"""
function encode_prefix!(dst, src, enc::Encoding)
    return encode_elements!(output_bytes(dst), input_elements(src), enc, true)
end

@inline function encode_elements!(
        dst::MutableMemoryView{UInt8}, src::MemoryView{T}, enc::Encoding, complete::Bool
    ) where {T}
    if codec_kind(T, enc) isa BitsScheme
        element_size = bits_encoded_size(T)
        n_elements = min(length(src), div(length(dst), element_size))
        if is_dense_bits(T)
            unsafe_bulk_store!(dst, src, n_elements, enc)
        else
            for i in 1:n_elements
                unsafe_encode_bits!(dst, (i - 1) * element_size, (@inbounds src[i]), enc)
            end
        end
        b = n_elements * element_size
        if complete && n_elements < length(src)
            return BulkFailure(n_elements, b, encode_error(T, enc, InsufficientSpace))
        end
        return (n_elements, b)
    end
    n_bytes = 0
    for i in eachindex(src)
        n_elements = i - 1
        x = @inbounds src[i]
        rest = @inbounds dst[(n_bytes + 1):end]
        n = encode_start(rest, x, enc)
        if n isa TooShort
            complete || return (n_elements, n_bytes)
            return BulkFailure(n_elements, n_bytes, encode_error(T, enc, InsufficientSpace))
        elseif n isa Invalid
            return BulkFailure(n_elements, n_bytes, encode_error(T, enc, n))
        end
        n_bytes += n
    end
    return (length(src), n_bytes)
end

"""
    encode_all!(dst, src, enc::Encoding)::Int

Encode every element of `src` into the start of the bytes `dst`, and return the number of
bytes written. 

The argument `dst` is converted to `MutableMemoryView{UInt8}`, and `src` to
`ImmutableMemoryView{T}`. These two arrays may not alias (overlap in memory).

If an element can't be encoded, throw an exception:
* `LightBoundsError` if `dst` has no room for the element
* [`EncodeError`](@ref) of kind `InvalidValue` if it can't be encoded at all.

If encode_all! throws, the elements before the failing one have been encoded
into the start of `dst`.
Then, the contents of up to
[`max_output_size`(T, enc)](@ref max_output_size) bytes from where the failing element
would start, but not past the end of `dst`, are unspecified.

See also: [`decode_all!`](@ref), [`store_all`](@ref)

# Examples
```jldoctest
julia> dst = zeros(UInt8, 5);

julia> encode_all!(dst, ['a', 'é'], UTF8()), dst
(3, UInt8[0x61, 0xc3, 0xa9, 0x00, 0x00])

julia> encode_all!(dst, ['a', 'é', '€'], UTF8())
ERROR: LightBoundsErrors.LightBoundsError: out-of-bounds indexing: `collection[4:6]`, where:
[...]
```
"""
function encode_all!(dst, src, enc::Encoding)::Int
    dst = output_bytes(dst)
    src = input_elements(src)
    result = encode_elements!(dst, src, enc, true)
    result isa BulkFailure && return throw_encode_failure(dst, result.bytes + 1, eltype(src), enc, result.error)
    return result[2]
end

# Encode the first n elements of src into dst. T must be a bits type with dense bits.
# The caller must check the lengths.
@inline function unsafe_bulk_store!(
        dst::MutableMemoryView{UInt8}, src::MemoryView{T}, n::Int, e::Endianness
    ) where {T}
    if sizeof(T) == 1 || e === NATIVE_ENDIAN
        GC.@preserve dst src unsafe_copyto!(pointer(dst), Ptr{UInt8}(pointer(src)), n * sizeof(T))
    else
        for i in 0:(n - 1)
            x = unsafe_load_at(src, T, i * sizeof(T))
            unsafe_encode_bits!(dst, i * sizeof(T), x, e)
        end
    end
    return nothing
end

"""
    load_chunk!(io::AbstractBufReader, dst, enc::Encoding)::Union{Tuple{Int, Int}, BulkFailure}

Load elements from `io` into the start of `dst`.
Return `(n_elements_loaded, n_bytes_consumed)` on success.

The argument `dst` is converted to a `MutableMemoryView{T}`.

Load at least one element, unless `dst` is empty, `io` is EOF, or the next element in
`io` fails to load. Other than that, the number of elements depends on the internal
buffer size of `io`. Therefore, this function may choose a buffer size more optimal
for `io` than [`load_prefix!`](@ref) or [`load_all!`](@ref).

Each element is loaded all-or-nothing, as in [`try_load`](@ref):
loading stops at the first element that fails, and nothing of that element is consumed.
Return [`BulkFailure`](@ref) if decoding fails, including EOF before the first
element. A buffer boundary alone gives a successful pair, without probing for EOF.

For its buffering behaviour, see [`try_load`](@ref).

See also: [`load_prefix!`](@ref), [`load_all!`](@ref), [`store_chunk`](@ref)

# Examples
```jldoctest
julia> io = CursorReader([0x00, 0x01, 0x00, 0x02, 0x00]);

julia> dst = zeros(UInt16, 3);

julia> load_chunk!(io, MemoryView(dst), BigEndian()), dst
((2, 4), UInt16[0x0001, 0x0002, 0x0000])

julia> load_chunk!(io, MemoryView(dst), BigEndian()).error
DecodeError{Union{}}(Inscription.DecodeErrorKinds.Truncated)
```
"""
function load_chunk!(io::AbstractBufReader, dst, enc::Encoding)
    return _load_chunk!(io, output_elements(dst), enc)
end

function _load_chunk!(
        io::AbstractBufReader, dst::MutableMemoryView{T}, enc::Encoding
    ) where {T}
    isempty(dst) && return (0, 0)
    buffer = get_buffer(io)::ImmutableMemoryView{UInt8}
    holds_any(length(buffer), T, enc) || return @noinline load_chunk_slow!(io, dst, enc)
    result = decode_elements!(dst, buffer, enc, false)
    @inbounds consume(io, bulk_bytes(result))
    return result
end

# The slow path of `load_chunk!`, where `dst` is not empty. Load the first element, filling
# the buffer as needed, then the elements that are already buffered. At most one element,
# the last, is decoded in vain, so loading elements until EOF takes linear time.
function load_chunk_slow!(
        io::AbstractBufReader, dst::MutableMemoryView{T}, enc::Encoding
    ) where {T}
    result = peek_value(io, T, enc)
    result isa DecodeError && return BulkFailure(0, 0, result)
    (x, n) = result
    @inbounds dst[1] = x
    rest = unsafe_suffix(get_buffer(io)::ImmutableMemoryView{UInt8}, n + 1)
    tail = decode_elements!((@inbounds dst[2:end]), rest, enc, false)
    result = advance(1, n, tail)
    @inbounds consume(io, bulk_bytes(result))
    return result
end

"""
    load_prefix!(io::AbstractBufReader, dst, enc::Encoding)::Union{Tuple{Int, Int}, BulkFailure}

Load elements from `io` into `dst` until `dst` is full, `io` is EOF, or the next element
fails to load.
Return `(n_elements_loaded, n_bytes_consumed)` on success.

The argument `dst` is converted to a `MutableMemoryView{T}`.

Elements are loaded all-or-nothing, as in [`load_chunk!`](@ref).
If the destination cannot be filled, return [`BulkFailure`](@ref) with the
progress and decoding error, including at EOF.

For its buffering behaviour, see [`try_load`](@ref).

See also: [`store_prefix`](@ref), [`decode_prefix!`](@ref), [`load_all!`](@ref)

# Examples
```jldoctest
julia> io = CursorReader([0x01, 0x00, 0x02, 0x00, 0x03]);

julia> dst = zeros(UInt16, 4);

julia> r = load_prefix!(io, MemoryView(dst), LittleEndian());

julia> (r.elements, r.bytes, dst)
(2, 4, UInt16[0x0001, 0x0002, 0x0000, 0x0000])
```
"""
function load_prefix!(io::AbstractBufReader, dst, enc::Encoding)
    return _load_prefix!(io, output_elements(dst), enc)
end

function _load_prefix!(io::AbstractBufReader, dst::MutableMemoryView, enc::Encoding)
    n_elements = 0
    n_bytes = 0
    while !isempty(dst)
        result = _load_chunk!(io, dst, enc)
        result isa BulkFailure && return advance(n_elements, n_bytes, result)
        (k, n) = result
        n_elements += k
        n_bytes += n
        dst = @inbounds dst[(k + 1):end]
    end
    return (n_elements, n_bytes)
end

"""
    load_all!(io::AbstractBufReader, dst, enc::Encoding)::Int

Load elements from `io` until `dst` is full, and return the number of bytes consumed.
The argument `dst` is converted to a `MutableMemoryView{T}`.

If an element fails to load, throw a [`DecodeError`](@ref).

The elements are loaded all-or-nothing.
So when `load_all!` throws, the elements before the failing one have been
consumed from `io` and written to the start of `dst`,
and nothing of the failing element has been consumed.

For the `DecodeErrorKind` of the thrown `DecodeError`, and for buffering behaviour,
see [`try_load`](@ref).
From its throwing behaviour follows that if `io` ends between two elements,
the error is `EndOfInput`, even when some elements were loaded.

See also: [`load_prefix!`](@ref), [`load`](@ref), [`decode_all!`](@ref)

# Examples
```jldoctest
julia> io = CursorReader([0x00, 0x01, 0x00, 0x02, 0x00]);

julia> dst = zeros(UInt16, 2);

julia> load_all!(io, dst, BigEndian()), dst
(4, UInt16[0x0001, 0x0002])

julia> load_all!(io, dst, BigEndian())
ERROR: DecodeError: Truncated input: the input ended partway through an encoded value
[...]
```
"""
function load_all!(io::AbstractBufReader, dst, enc::Encoding)::Int
    dst = output_elements(dst)
    result = _load_prefix!(io, dst, enc)
    result isa BulkFailure && throw_decode_error(result.error)
    return result[2]
end

"""
    store_chunk(io::AbstractBufWriter, src, enc::Encoding)::Union{Tuple{Int, Int}, BulkFailure}

Store elements of `src` into `io`.
Return `(n_elements_stored, n_bytes_written)` on success.
The argument `src` is converted to a `MemoryView{T}`.

Store at least one element, unless `src` is empty or its first element can't be
encoded.
Storing stops at the first invalid element. The writer commits no bytes of that element.
Return [`BulkFailure`](@ref) on invalid input. A buffer boundary alone gives
a successful pair.

For buffering behaviour, see [`try_store`](@ref).

See also: [`store_prefix`](@ref), [`store_all`](@ref), [`load_chunk!`](@ref)

# Examples
```jldoctest
julia> io = VecWriter();

julia> store_chunk(io, MemoryView(UInt16[1, 2]), BigEndian())
(2, 4)

julia> io.vec
4-element Vector{UInt8}:
 0x00
 0x01
 0x00
 0x02
```
"""
function store_chunk(io::AbstractBufWriter, src, enc::Encoding)
    return _store_chunk(io, input_elements(src), enc)
end

function _store_chunk(
        io::AbstractBufWriter, src::MemoryView{T}, enc::Encoding
    ) where {T}
    isempty(src) && return (0, 0)
    max_output_size(T, enc) isa Unbounded && return store_chunk_short(io, src, enc)
    buffer = get_buffer(io)::MutableMemoryView{UInt8}
    max_size = max_output_size(T, enc)
    if length(buffer) < max_size
        codec_kind(T, enc) isa BitsScheme || return store_chunk_short(io, src, enc)
        # `@noinline` also applies to calls in the arguments, so there must be none
        buffer = @noinline write_buffer(io, max_size)
    end
    # The buffer has room for any element, so encoding stops before the first
    # element only if it can't be encoded, by the contract of `codec_try_encode!`.
    result = encode_elements!(buffer, src, enc, false)
    @inbounds consume(io, bulk_bytes(result))
    return result
end

# Grow only if encoding the first element needs more space. Invalid is final.
function store_chunk_short(io::AbstractBufWriter, src::MemoryView, enc::Encoding)
    n = encode_retry(io, (@inbounds src[1]), enc)
    n isa EncodeError && return BulkFailure(0, 0, n)
    buffer = get_buffer(io)::MutableMemoryView{UInt8}
    # Check the writer's newly supplied view before using the previous count.
    rest = buffer[(n + 1):end]
    tail = encode_elements!(rest, (@inbounds src[2:end]), enc, false)
    result = advance(1, n, tail)
    @inbounds consume(io, bulk_bytes(result))
    return result
end

"""
    store_prefix(io::AbstractBufWriter, src, enc::Encoding)::Union{Tuple{Int, Int}, BulkFailure}

Store elements of `src` into `io` until `src` is exhausted or the next element can't be
encoded.
Return `(n_elements_stored, n_bytes_written)` on success.

The argument `src` is converted to a `MemoryView{T}`.

Elements are stored all-or-nothing, so either a full element is stored, or else
none of it is.

If an element cannot be encoded, return [`BulkFailure`](@ref) with the
progress and encoding error.

For buffering behaviour, see [`try_store`](@ref).

See also: [`load_prefix!`](@ref), [`encode_prefix!`](@ref)

# Examples
```jldoctest
julia> io = VecWriter();

julia> store_prefix(io, MemoryView(['a', 'é']), UTF8())
(2, 3)

julia> String(io.vec)
"aé"
```
"""
function store_prefix(io::AbstractBufWriter, src, enc::Encoding)
    return _store_prefix(io, input_elements(src), enc)
end

function _store_prefix(io::AbstractBufWriter, src::MemoryView, enc::Encoding)
    n_elements = 0
    n_bytes = 0
    while !isempty(src)
        result = _store_chunk(io, src, enc)
        result isa BulkFailure && return advance(n_elements, n_bytes, result)
        (k, n) = result
        n_elements += k
        n_bytes += n
        src = @inbounds src[(k + 1):end]
    end
    return (n_elements, n_bytes)
end

"""
    store_all(io::AbstractBufWriter, src, enc::Encoding)::Int

Store every element of `src` into `io`, and return the number of bytes written.
The argument `src` is converted to a `MemoryView{T}`.
Throw an `IOError` if `io` cannot provide enough buffering,
and an [`EncodeError`](@ref) if an element can't be encoded.

For details on the buffering behaviour, see [`try_store`](@ref).

Each element is stored all-or-nothing.

See also: [`store_prefix`](@ref), [`store`](@ref), [`encode_all!`](@ref)

# Examples
```jldoctest
julia> io = VecWriter();

julia> store_all(io, MemoryView(['a', 'é']), UTF8())
3

julia> String(io.vec)
"aé"
```
"""
function store_all(io::AbstractBufWriter, src, enc::Encoding)::Int
    src = input_elements(src)
    result = _store_prefix(io, src, enc)
    result isa BulkFailure && throw_encode_error(result.error)
    return result[2]
end
