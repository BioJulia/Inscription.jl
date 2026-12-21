# Reading and writing values

### Throwing versus nonthrowing functions
Most functions have an equivalent `try_*` version, e.g. `load` versus `try_load`.
When encountering an `EncodeError` or `DecodeError`, the former throws it whereas the latter returns it.
Below, where such a split exists, I will be showing the throwing versions.

I recommend defaulting to using the throwing version, unless you want to explicitly handle errors at the callsite. The throwing versions are faster on the happy path, and more user friendly.

For the functions reading or writing via BufferIO, errors that stem from the underlying I/O are thrown, even from the `try_*` functions. This is because it is not practically feasible to handle e.g. filesystem errors at the level of Inscription.jl.
However, end-of-file is not thrown as an error, since that constitutes normal operations of the I/O.

### Encode and decode to/from byte arrays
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

### Read and write from an I/O type

[`load`](@ref) reads from a BufferIO `AbstractBufReader`, advances the reader, and returns the value.
[`store`](@ref) writes into a `AbstractBufWriter`, advances the writer, and returns the number of bytes written.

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
For data with variable length byte sequence encodings, it may not be possible to choose the correct array index using [`decode`](@ref).
Consider a sequence of UTF8-encoded `Char`. The first one is encoded at index 1, but since a `Char` may be encoded in between 1 to 4 bytes in the UTF8 encoding, the second `Char` chould start at any index between 2 and 5.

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

### Read variable-length data with a priori known size
Consider a hypothetical encoding of integers into ASCII decimal, e.g. `123` becomes the bytes of the string "123".
The encoded value "123" could be read as:
1. The single integer `123`
2. The two integers `12` and `3`
3. The two integers `1` and `23`
4. The three integers `1`, `2` and `3`

Disambiguating these requires knowing the size of each value beforehand.
The functions [`decode_exact`](@ref) and [`load_exact`](@ref) can be used to load from exactly `n` bytes of a byte array or I/O respectively.

Below, I read the UTF8 character `"é"` as two malformed UTF8 characters of 1 byte each:

```jldoctest
using Inscription
using BufferIO: CursorReader

io = CursorReader("é") # 0xc3 0xa9, in UTF8
a = load_exact(io, 1, Char, UTF8())
b = load_exact(io, 1, Char, UTF8())

(a, b)

# output

('\xc3', '\xa9')
```

## [Bulk operations](@id bulk-operations)
When reading or writing whole arrays of values, it may be much faster to process them in bulk.

### Process whole arrays or throw
The following functions throw `EncodeError` or `DecodeError` if they are encountered. The functions below expect to process the entirety of one of their input arrays - e.g. `decode_all!` expects to fill an array of `T`s. If there is not enough data, the functions below will throw.

* [`decode_all!`](@ref): Decode elements from a byte array into an array of eltype `T`, until the destination is filled.
* [`encode_all!`](@ref): Encode elements from an array of eltype `T` into a byte array, until the source has been fully encoded.
* [`load_all!`](@ref): Load elements into an array of eltype `T` from an `AbstractBufReader` until the array is full.
* [`store_all`](@ref): Write every element from an array of eltype `T` into an `AbstractBufWriter`.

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

### Process whole arrays, returning exceptions if encountered
Just like the scalar functions have `try_*` variants which returns errors as values instead of throwing them, bulk operations has `*_prefix` functions.
These are not called `try_*`, because a bulk operation may process elements successfully before encountering an error. Hence, even on error, these functions may read/writen some elements.

The error is returned as [`BulkFailure`](@ref) - a type which stores the number of successfully read/written elements, as well as the exception encountered.
Like the `try_*` functions, underlying I/O errors are not caught, so these functions may still throw.

* [`decode_prefix!`](@ref): Read from a byte array into an array of eltype `T` 
* [`encode_prefix!`](@ref): Write from an array of eltype `T` into a byte array
* [`load_prefix!`](@ref): Load elements from `AbstractBufReader` into an array of eltype `T`.
* [`store_prefix`](@ref): Write elements from an array of eltype `T` into an `AbstractBufWriter`.

Below, [`decode_prefix!`](@ref) decodes `Bool`s until it meets the byte `0x07`, which is not a valid encoded `Bool`.
The elements before the invalid one are still decoded into the destination:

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
When reading or writing from `AbstractBufReader` or `AbstractBufWriter`, it is usually more efficient to read in chunks sized to the I/O's buffer size.
The functions [`load_chunk!`](@ref) and [`store_chunk`](@ref) reads or writes an implementation-defined chunk, though never zero. Like the `*_prefix` function, they return [`BulkFailure`](@ref) if a `DecodeError` or `EncodeError` is encountered.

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
