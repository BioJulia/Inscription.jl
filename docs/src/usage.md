# Reading and writing values

## Read from a byte array

Use [`decode`](@ref) to read a value at a one-based byte index. The index defaults
to 1. [`encode!`](@ref) writes into existing storage and returns the byte count.

```jldoctest
using Inscription
const LE = LittleEndian()

bytes = zeros(UInt8, 6)
n = encode!(bytes, 1, UInt16(42), LE)
encode!(bytes, 1 + n, UInt32(1000), LE)
(decode(bytes, UInt16, LE), decode(bytes, 3, UInt32, LE))

# output

(0x002a, 0x000003e8)
```

Inscription views contiguous arrays through `MemoryView`. For strings and their
code units, explicitly construct a `MemoryView` once and reuse it. This avoids
allocating a new memory header on every call.

## Walk variable-length data

[`decode_next`](@ref) returns `(value, next_index)`. Pass that index directly to
the next call. The number of bytes read is the difference between the two indices.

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

[`UTF8`](@ref) follows Julia string iteration. A malformed sequence can produce
a malformed `Char`, including at EOF. Check `isvalid(c)` if your format requires
valid Unicode characters.

## Read and write a stream

[`load`](@ref) takes a BufferIO `AbstractBufReader` and advances it by one value.
[`store`](@ref) takes an `AbstractBufWriter` and returns the number of bytes written.
Use consecutive calls to process fields in order.

```jldoctest
using Inscription, BufferIO
const BE = BigEndian()

writer = VecWriter()
store(writer, UInt16(2), BE)
store(writer, 'ø', UTF8())

reader = CursorReader(writer.vec)
n = load(reader, UInt16, BE)
load_exact(reader, n, Char, UTF8()) == 'ø'

# output

true
```

### Require exactly one value

When a field has a known width, [`load_exact`](@ref) limits the decoder to that
many bytes. In the example above, a length of two followed by two ASCII characters
would give `TrailingData`. The length prefix has already been consumed. The two
field bytes remain available after the failed load.

In memory, [`decode_exact`](@ref) checks the entire suffix from the starting index.
Pass a view of the field if more data follows it. A plain `decode` allows trailing bytes.

## Recover from an error

Use a scalar `try_` function when you want to handle a data error yourself.
For example, the following reader contains a complete integer and one leftover byte.
The failed second load leaves that byte available.

```jldoctest
using Inscription, BufferIO
const LE = LittleEndian()

reader = CursorReader([0x01, 0x00, 0x02])
first_value = load(reader, UInt16, LE)
result = try_load(reader, UInt16, LE)
@assert result isa DecodeError && result.kind === DecodeErrorKinds.Truncated
(first_value, load(reader, UInt8, LE))

# output

(0x0001, 0x02)
```

[`DecodeError`](@ref) distinguishes `EndOfInput` (no bytes left), `Truncated`
(incomplete value), `InvalidData` and `TrailingData`. [`EncodeError`](@ref)
distinguishes `InvalidValue` and `InsufficientSpace`. For invalid data or values,
`err.payload` may give a codec-specific reason such as integer overflow. It
defaults to `nothing`.

The other scalar variants are [`try_decode`](@ref), [`try_decode_next`](@ref),
[`try_decode_exact`](@ref), [`try_load_exact`](@ref), [`try_encode!`](@ref) and
[`try_store`](@ref). Check for an error before destructuring a result.
Inside a function, [`@?`](@ref) can return the error early.

## [Choose a bulk operation](@id bulk-operations)

| Goal | Memory | BufferIO | Result |
|:-----|:-------|:---------|:-------|
| Process the whole array or throw | [`decode_all!`](@ref), [`encode_all!`](@ref) | [`load_all!`](@ref), [`store_all`](@ref) | Bytes |
| Process the longest valid prefix that fits | [`decode_prefix!`](@ref), [`encode_prefix!`](@ref) | [`load_prefix!`](@ref), [`store_prefix`](@ref) | (Elements, bytes) |
| Let the buffer determine the chunk size | — | [`load_chunk!`](@ref), [`store_chunk`](@ref) | (Elements, bytes) |

### Fill or write an entire array

For memory operations, pass the destination first. For BufferIO, pass the reader
or writer first. The element array determines the number of values to process.
A successful read may leave trailing bytes.

```jldoctest
using Inscription, BufferIO
const LE = LittleEndian()

values = UInt16[1, 2, 3]
bytes = zeros(UInt8, 6)
encode_all!(bytes, values, LE)
dst = similar(values)
decode_all!(dst, bytes, LE)
@assert dst == values

writer = VecWriter()
store_all(writer, values, LE)
load_all!(CursorReader(writer.vec), dst, LE)

# output

6
```

### Read as much as possible

Always check the element count returned by a prefix operation. Only the first
`n` entries of the destination contain newly decoded values. If the array was
not filled, retry the next element to learn why processing stopped.

```jldoctest
using Inscription, BufferIO

reader = CursorReader([0x01, 0x02, 0x00])
dst = Vector{Bool}(undef, 3)
n, bytes = load_prefix!(reader, dst, LittleEndian())
@assert n < length(dst)
err = try_load(reader, Bool, LittleEndian())
(n, bytes, dst[1], err.kind === DecodeErrorKinds.InvalidData)

# output

(1, 1, true, true)
```

For `decode_prefix!`, retry with `try_decode(src, bytes + 1, eltype(dst), enc)`.
For `encode_prefix!`, use `try_encode!(dst, bytes + 1, src[n + 1], enc)`.
For `store_prefix`, use `try_store(writer, src[n + 1], enc)`.

### Process one chunk at a time

Use chunk operations when processing can start as soon as some values are
available. A short nonempty chunk can simply reflect the buffer boundary.
Process those elements and continue. For a nonempty request, zero elements
means the next value could not be processed. Use the scalar `try_` function to
distinguish EOF from a data error.

## Common pitfalls

* **Count versus index.** Add the byte count from `encode!` to the current
  index. Assign the index from `decode_next` directly.
* **Partial progress.** A failed scalar load or store commits no bytes for that
  value. Earlier successful calls and bulk elements stay committed, even when
  an `_all` operation throws.
* **Memory writes.** A failed encode can change bytes in the destination.
  Keep a separate copy if you need to restore them. Bulk source and destination
  arrays must not overlap.
* **Exceptions.** Invalid indices and I/O failures can still throw from `try_`,
  prefix and chunk operations. A bounded writer may need room for
  [`max_encoded_size`](@ref) even when a particular value is shorter. See
  [`try_store`](@ref) for buffering requirements.
* **Validation.** Check [`UTF8`](@ref) semantics before assuming that every
  decoded character is valid. For custom types, check the
  [codec implementation rules](@ref codec-pitfalls).
