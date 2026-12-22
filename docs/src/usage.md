# Reading and writing values

### Throwing versus nonthrowing functions
Most functions have an equivalent `try_*` version, e.g. [`load`](@ref) versus [`try_load`](@ref).
When encountering an [`EncodeError`](@ref) or [`DecodeError`](@ref), the former throws it, whereas the latter returns it.
Below, where such a split exists, I will show the throwing versions.

I recommend defaulting to the throwing versions, unless you want to explicitly handle errors at the call site. The throwing versions are faster on the happy path, and more user-friendly.

For the functions that read or write via BufferIO, errors that stem from the underlying I/O are thrown, even from the `try_*` functions. This is because it is not feasible to handle e.g. filesystem errors at the level of Inscription.jl.
However, reaching the end of the file is not an I/O error, since that is part of normal operation. It is instead reported as a `DecodeError`.

### Encode to and decode from byte arrays
Read a value from a byte array with [`decode`](@ref),
and store a value into a byte array with [`encode!`](@ref).

```jldoctest
using Inscription
const LE = LittleEndian()

bytes = zeros(UInt8, 6)

# Encode two numbers
n = encode!(bytes, 1, UInt16(42), LE)
encode!(bytes, 1 + n, UInt32(1000), LE)

# Decode them again
(decode(bytes, UInt16, LE), decode(bytes, 3, UInt32, LE))

# output

(0x002a, 0x000003e8)
```

### Read from and write to an I/O type

[`load`](@ref) reads from a BufferIO `AbstractBufReader`, advances the reader, and returns the value.
[`store`](@ref) writes into a BufferIO `AbstractBufWriter`, advances the writer, and returns the number of bytes written.

```jldoctest
using Inscription, BufferIO
const BE = BigEndian()

writer = VecWriter()
store(writer, UInt16(2), BE)
store(writer, 'ø', UTF8())

reader = CursorReader(writer.vec)
@assert load(reader, UInt16, BE) == 2
load(reader, Char, UTF8()) == 'ø'

# output

true
```

### Read variable-length data
When encoded values vary in size, you may not know which index to pass to [`decode`](@ref) to get the next value.
Consider a sequence of UTF-8 encoded `Char`s. The first one starts at index 1, but since an encoded `Char` takes up between 1 and 4 bytes in UTF-8, the second `Char` could start at any index from 2 to 5.

To solve this, use [`decode_next`](@ref), which returns `(value, next_index)`, where `next_index` is the index immediately after the end of the encoded value:

```jldoctest
using Inscription
using MemoryViews: MemoryView

bytes = MemoryView("aø!")
a, i = decode_next(bytes, 1, Char, UTF8())
b, j = decode_next(bytes, i, Char, UTF8())
(a, i, b, j)

# output

('a', 2, 'ø', 4)
```

### Read variable-length data of a known size
Consider a hypothetical encoding of integers into ASCII decimal, e.g. `123` is encoded as the bytes of the string `"123"`.
The bytes `"123"` could be read as:
1. The single integer `123`
2. The two integers `12` and `3`
3. The two integers `1` and `23`
4. The three integers `1`, `2` and `3`

Disambiguating these requires knowing the size of each encoded value beforehand.
The functions [`decode_exact`](@ref) and [`load_exact`](@ref) read a value which must take up an exact number of bytes: `decode_exact` uses all bytes from the given index to the end of the array, and `load_exact` uses the next `n` bytes of the I/O.

Below, I read the two bytes of the UTF-8 encoded `'é'` as two malformed `Char`s of 1 byte each:

```jldoctest
using Inscription
using BufferIO: CursorReader

io = CursorReader("é") # 0xc3 0xa9 in UTF-8
a = load_exact(io, 1, Char, UTF8())
b = load_exact(io, 1, Char, UTF8())

(a, b)

# output

('\xc3', '\xa9')
```

## [Bulk operations](@id bulk-operations)
When reading or writing whole arrays of values, it may be much faster to process them in bulk.

### Process whole arrays or throw
The following functions always process one of their arrays in its entirety - e.g. `decode_all!` fills its whole destination array. If they can't, because there is not enough data or because a value is invalid, they throw a `DecodeError` or `EncodeError`. The exception is when the destination of `encode_all!` is too short: like [`encode!`](@ref), it then throws a `LightBoundsError`.

* [`decode_all!`](@ref): Decode elements from a byte array into an array of eltype `T`, until the destination is filled.
* [`encode_all!`](@ref): Encode elements from an array of eltype `T` into a byte array, until the source is exhausted.
* [`load_all!`](@ref): Load elements into an array of eltype `T` from an `AbstractBufReader`, until the array is full.
* [`store_all`](@ref): Store every element from an array of eltype `T` into an `AbstractBufWriter`.

Below, an array is round-tripped through a byte array, and through BufferIO:

```jldoctest
using Inscription, BufferIO
const LE = LittleEndian()

values = UInt16[1, 2, 3]

# Through a byte array
bytes = zeros(UInt8, 6)
encode_all!(bytes, values, LE)
decoded = zeros(UInt16, 3)
decode_all!(decoded, bytes, LE)
@assert decoded == values

# Through BufferIO
writer = VecWriter()
store_all(writer, values, LE)
loaded = zeros(UInt16, 3)
load_all!(CursorReader(writer.vec), loaded, LE)
loaded == values

# output

true
```

### Process whole arrays, returning errors
Just like the scalar functions have `try_*` variants, which return errors as values instead of throwing them, the bulk operations have `*_prefix` variants.
These are not called `try_*`, because a bulk operation may process some elements successfully before encountering an error. Hence, even on error, these functions may have read or written some elements.

The error is returned as [`BulkFailure`](@ref) - a type which stores the number of elements and bytes successfully read or written, as well as the error encountered.
Like for the `try_*` functions, underlying I/O errors are not caught, so these functions may still throw.

* [`decode_prefix!`](@ref): Decode elements from a byte array into an array of eltype `T`.
* [`encode_prefix!`](@ref): Encode elements from an array of eltype `T` into a byte array.
* [`load_prefix!`](@ref): Load elements from an `AbstractBufReader` into an array of eltype `T`.
* [`store_prefix`](@ref): Store elements from an array of eltype `T` into an `AbstractBufWriter`.

Below, [`decode_prefix!`](@ref) decodes `Bool`s until it meets the byte `0x07`, which is not a valid encoded `Bool`.
The elements before the invalid one are still written to the destination:

```jldoctest
using Inscription

bytes = [0x01, 0x00, 0x07, 0x01]
dst = zeros(Bool, 4)
result = decode_prefix!(dst, bytes, LittleEndian())
if result isa BulkFailure
    println("Decoded ", result.elements, " elements before error:")
    showerror(stdout, result.error)
    println()
end
dst[1:2]

# output

Decoded 2 elements before error:
DecodeError: Invalid data: the bytes are not a valid encoded value of the requested type
2-element Vector{Bool}:
 1
 0
```

### Process in chunks
When reading from an `AbstractBufReader` or writing to an `AbstractBufWriter`, it is usually more efficient to process chunks that match the I/O's buffer size.
The functions [`load_chunk!`](@ref) and [`store_chunk`](@ref) read or write an implementation-defined number of elements. On success, this is at least one, unless the array passed is empty. Like the `*_prefix` functions, they return [`BulkFailure`](@ref) if a `DecodeError` or `EncodeError` is encountered.

Below, [`load_chunk!`](@ref) is used to load an unknown number of values until the reader reaches EOF.
Each chunk is loaded into a reusable buffer and then copied out:

```jldoctest
using Inscription, BufferIO
const BE = BigEndian()

reader = CursorReader(UInt8[0x00, 0x01, 0x00, 0x02, 0x00, 0x03])
buffer = zeros(UInt16, 2)
values = UInt16[]
while true
    result = load_chunk!(reader, buffer, BE)
    if result isa BulkFailure
        append!(values, view(buffer, 1:result.elements))
        result.error.kind === DecodeErrorKinds.EndOfInput && break
        throw(result.error)
    end
    (n_elements, _) = result
    append!(values, view(buffer, 1:n_elements))
end
values

# output

3-element Vector{UInt16}:
 0x0001
 0x0002
 0x0003
```
