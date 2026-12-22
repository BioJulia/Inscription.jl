@testset "try_load / load" begin
    io = CursorReader([0x01, 0x02, 0x03, 0x04, 0x05, 0x02])
    @test try_load(io, UInt32, LittleEndian()) === 0x04030201
    @test is_err(try_load(io, UInt32, LittleEndian()), Truncated)
    @test is_err(try_load(io, Bool, LittleEndian()), InvalidData)
    @test length(get_buffer(io)) == 2 # nothing consumed
    @test try_load(io, UInt16, BigEndian()) === 0x0502
    @test is_err(try_load(io, UInt8, BigEndian()), EndOfInput)
    @test is_err(try_load(io, UInt64, BigEndian()), EndOfInput)
    @test_throws DecodeError load(io, UInt8, BigEndian())
    err = try
        load(io, UInt8, BigEndian())
    catch e
        e
    end
    @test err == DecodeError(EndOfInput)

    # Values straddling fills
    data = collect(UInt8, 1:64)
    for max_fill in 1:9, T in (UInt8, UInt16, UInt32, UInt64, UInt128)
        io = BoundedReader(data, 16; max_fill)
        expected = reinterpret(T, data)
        @test [load(io, T, LittleEndian()) for _ in expected] == ltoh.(expected)
        @test is_err(try_load(io, T, LittleEndian()), EndOfInput)
    end
    io = ChunkedReader([[0x01], [0x02, 0x03], [0x04, 0x05]])
    @test load(io, UInt32, BigEndian()) === 0x01020304
    @test is_err(try_load(io, UInt32, BigEndian()), Truncated)
    @test load(io, UInt8, BigEndian()) === 0x05

    # Capacity too small throws, regardless of where the value is
    io = BoundedReader(zeros(UInt8, 20), 4)
    err = try
        load(io, UInt64, LittleEndian())
    catch e
        e
    end
    @test err isa IOError
    @test err.kind === IOErrorKinds.BufferTooShort
    @test load(io, UInt32, LittleEndian()) === UInt32(0) # nothing consumed
    # ... but not if EOF comes first
    @test is_err(try_load(BoundedReader(zeros(UInt8, 3), 4), UInt64, LittleEndian()), Truncated)
    # expandable rules it out
    @test load(expandable(BoundedReader(collect(UInt8, 1:16), 4)), UInt128, BigEndian()) ===
        0x0102030405060708090a0b0c0d0e0f10

    # BufReader
    io = BufReader(IOBuffer(collect(UInt8, 1:9)), 4)
    @test load(io, UInt64, BigEndian()) === 0x0102030405060708
    @test is_err(try_load(io, UInt16, BigEndian()), Truncated)
end

@testset "store" begin
    io = VecWriter()
    @test store(io, 0x01020304, BigEndian()) == 4
    @test store(io, 0x0506, LittleEndian()) == 2
    @test store(io, Int8(-1), BigEndian()) == 1
    @test store(io, true, BigEndian()) == 1
    @test store(io, 1.0, LittleEndian()) == 8
    @test io.vec == [0x01, 0x02, 0x03, 0x04, 0x06, 0x05, 0xff, 0x01, bytes_le(1.0)...]

    # A writer whose buffer is too small throws, and stores nothing
    sink = UInt8[]
    io = BoundedWriter(sink, 4)
    @test store(io, 0x01020304, BigEndian()) == 4
    @test store(io, 0x05, BigEndian()) == 1 # flushes the first 4 bytes
    err = try
        store(io, UInt64(1), BigEndian())
    catch e
        e
    end
    @test err isa IOError
    @test err.kind === IOErrorKinds.BufferTooShort
    flush(io)
    @test sink == [0x01, 0x02, 0x03, 0x04, 0x05]

    sink = UInt8[]
    io = expandable(BoundedWriter(sink, 4))
    @test store(io, UInt64(1), BigEndian()) == 8
    flush(io)
    @test sink == bytes_be(UInt64(1))
end

@testset "@?" begin
    function load_pair(io)
        a = @? try_load(io, UInt16, BigEndian())
        b = @? try_load(io, Bool, BigEndian())
        return (a, b)
    end
    @test load_pair(CursorReader([0x00, 0x01, 0x01])) === (0x0001, true)
    @test is_err(load_pair(CursorReader([0x00, 0x01, 0x02])), InvalidData)
    @test is_err(load_pair(CursorReader([0x00])), Truncated)
    @test is_err(load_pair(CursorReader(UInt8[])), EndOfInput)

    function decode_pair(mem)
        (a, i) = @? try_decode_next(mem, 1, UInt8, LittleEndian())
        b = @? try_decode(mem, i, UInt8, LittleEndian())
        return a + b
    end
    @test decode_pair(MemoryView([0x01, 0x02])) === 0x03
    @test is_err(decode_pair(MemoryView([0x01])), EndOfInput)

    function encode_pair!(mem, a, b)
        n = @? try_encode!(mem, a, BigEndian())
        m = @? try_encode!(mem, 1 + n, b, BigEndian())
        return n + m
    end
    v = zeros(UInt8, 3)
    @test encode_pair!(MemoryView(v), 0x01, 0x0203) === 3
    @test v == [0x01, 0x02, 0x03]
    @test encode_pair!(MemoryView(zeros(UInt8, 2)), 0x01, 0x0203) == EncodeError(InsufficientSpace)
end

struct ScratchEncoding <: Encoding end
Inscription.codec_max_encoded_size(::Type{UInt8}, ::ScratchEncoding) = Val(4)
function Inscription.codec_try_encode!(out::EncodeOutput, x::UInt8, ::ScratchEncoding)
    prefix = @? reserve_bytes(out, 1)
    prefix[1] = 0xff
    @? reserve_bytes(out, 3)
    iszero(x) && return Invalid()
    prefix[1] = x
    return 1
end

@testset "Short writer buffers" begin
    for cap in 1:4, c in "aé€😀", bulk in (false, true)
        sink = UInt8[]
        io = BoundedWriter(sink, cap)
        n = ncodeunits(c)
        writechar(x) = bulk ? store_chunk(io, MemoryView([x]), UTF8()) : try_store(io, x, UTF8())
        if n <= cap
            for _ in 1:2
                @test writechar(c) == (bulk ? (1, n) : n)
            end
            flush(io)
            @test String(sink) == string(c, c)
        else
            @test_throws IOError writechar(c)
            flush(io)
            @test isempty(sink)
        end
        for _ in 1:cap
            store(io, 0x11, BigEndian())
        end
        err = writechar(reinterpret(Char, 0x41420000))
        @test (bulk ? err.error : err) == EncodeError(InvalidValue)
        flush(io)
        @test sink == fill(0x11, cap)
    end
    for bulk in (false, true)
        sink = UInt8[]
        io = BoundedWriter(sink, 3)
        store(io, 0x0102, BigEndian())
        writebyte(x) = bulk ? store_chunk(io, MemoryView([x]), ScratchEncoding()) : try_store(io, x, ScratchEncoding())
        @test writebyte(0x42) == (bulk ? (1, 1) : 1)
        err = writebyte(0x00)
        @test (bulk ? err.error : err) == EncodeError(InvalidValue)
        flush(io)
        @test sink == [0x01, 0x02, 0x42]
        io = BoundedWriter(UInt8[], 2)
        @test_throws IOError writebyte(0x00)
        @test_throws IOError writebyte(0x42)
        @test_throws ErrorException store(BoundedWriter(UInt8[], 2), 0x01, Greedy())
    end
    sink = UInt8[]
    io = BoundedWriter(sink, 6)
    store(io, 0x0102, BigEndian())
    @test store(io, (0x03, Sparse(4, 5)), BigEndian()) == 6
    flush(io)
    @test sink == [0x01, 0x02, 0x03, 0x04, 0, 0, 0, 5]
end

struct Asymmetric end
struct AsymmetricProxy end
Inscription.codec_max_encoded_size(::Type{Asymmetric}, ::BigEndian) = Unbounded()
Inscription.codec_max_output_size(::Type{Asymmetric}, ::BigEndian) = Val(2)
Inscription.codec_scheme(::Type{AsymmetricProxy}, enc::BigEndian) = Proxy{Asymmetric}(enc)
Inscription.try_to_proxy(::AsymmetricProxy, ::BigEndian) = Asymmetric()
Inscription.try_from_proxy(::Type{AsymmetricProxy}, ::Asymmetric, ::BigEndian) = AsymmetricProxy()
# Accept any number of leading zeros and leave the delimiter for the next field.
function Inscription.codec_try_decode(input::DecodeInput, ::Type{Asymmetric}, ::BigEndian)
    n = 1
    while (@? peek_byte(input, n)) === 0x00
        n += 1
    end
    (@? peek_byte(input, n)) === 0xff || return Invalid()
    (@? peek_byte(input, n + 1)) in (nothing, 0x2c) || return Invalid()
    return (Asymmetric(), n)
end
function Inscription.codec_try_encode!(out::EncodeOutput, ::Asymmetric, ::BigEndian)
    (@? reserve_bytes(out, 1))[1] = 0xff
    return 1
end
# A bad output declaration must be caught before a view is sliced.
struct BadOutput <: Encoding end
Inscription.codec_max_encoded_size(::Type{UInt8}, ::BadOutput) = Val(2)
Inscription.codec_max_output_size(::Type{UInt8}, ::BadOutput) = Val(1)
Inscription.codec_max_output_size(::Type{Int8}, ::BadOutput) = Val(0)
function Inscription.codec_try_encode!(out::EncodeOutput, ::UInt8, ::BadOutput)
    @? reserve_bytes(out, 2)
    return 2
end

@testset "Output bound" begin
    x = (0xaa, AsymmetricProxy())
    @test max_encoded_size(typeof(x), BigEndian()) isa Unbounded
    @test (@inferred max_output_size(typeof(x), BigEndian())) == 3
    @test max_output_size(Char, UTF8()) == 4
    @test max_output_size(UInt32, LittleEndian()) == 4
    @test max_output_size(UInt8, BadOutput()) == 1
    @test max_encoded_size(UInt8, BadOutput()) == 2
    @test_throws ErrorException max_output_size(Int8, BadOutput())
    @test_throws ErrorException encode!(zeros(UInt8, 2), 0x01, BadOutput())
    @test_throws ErrorException store(VecWriter(), 0x01, BadOutput())
    bytes = [0xaa, 0x00, 0x00, 0x00, 0xff]
    io = ChunkedReader([bytes[1:2], bytes[3:end], [0x2c]])
    @test load(io, typeof(x), BigEndian()) === x
    @test load(io, UInt8, BigEndian()) == 0x2c
    @test load_exact(CursorReader(bytes), length(bytes), typeof(x), BigEndian()) === x
    @test decode_exact(bytes, typeof(x), BigEndian()) === x
    @test store(BoundedWriter(UInt8[], 2), x, BigEndian()) == 2
    buf = zeros(UInt8, 3)
    @test (@inbounds encode!(buf, x, BigEndian())) == 2
    @test buf == [0xaa, 0xff, 0x00]
    @test try_encode!(zeros(UInt8, 1), x, BigEndian()) == EncodeError(InsufficientSpace)
    sink = UInt8[]
    io = BoundedWriter(sink, 2)
    @test store_prefix(io, [x, x], BigEndian()) == (2, 4)
    flush(io)
    @test sink == [0xaa, 0xff, 0xaa, 0xff]
end
