@testset "Proxies" begin
    @test codec_scheme(Span, LittleEndian()) === Proxy{NTuple{2, UInt16}}(LittleEndian())
    @test codec_scheme(Glyph, Latin1()) === Manual()
    @test max_encoded_size(Span, BigEndian()) == 4
    @test max_encoded_size(Sparse, LittleEndian()) == 5
    @test max_encoded_size(Glyph, UTF8()) == 4
    @test max_encoded_size(Nest, LittleEndian()) == 4

    # Encoded as the proxy
    for e in (LittleEndian(), BigEndian())
        @test encoded_bytes(Span(0x0102, 0x0304), e) == encoded_bytes((0x0102, 0x0304), e)
        @test encoded_bytes(Sparse(0x01, 0x02030405), e) == encoded_bytes((0x01, 0x02030405), e)
        @test encoded_bytes(Nest(Span(0x0102, 0x0304)), e) == encoded_bytes((0x0102, 0x0304), e)
    end
    @test encoded_bytes(Glyph('€'), UTF8()) == codeunits("€")
    @test encoded_bytes(Wrapped('é'), UTF8()) == codeunits("é")
    @test encoded_bytes(Wrapped('é'), Latin1()) == [0xe9]
    @test decode(MemoryView([0x00, 0x01, 0x00, 0x02]), Span, BigEndian()) === Span(0x0001, 0x0002)
    @test try_decode_next(MemoryView("é!"), 1, Glyph, UTF8()) === (Glyph('é'), 3)

    # `try_from_proxy` rejects values with `Invalid()`, also nested and in bulk
    invalid = [0x00, 0x02, 0x00, 0x01]
    @test is_err(try_decode(MemoryView(invalid), Span, BigEndian()), InvalidData)
    @test is_err(try_decode(MemoryView(invalid), Nest, BigEndian()), InvalidData)
    @test is_err(try_load(CursorReader(invalid), Span, BigEndian()), InvalidData)
    valid = [0x00, 0x01, 0x00, 0x02]
    @test is_failure(decode_prefix!(MemoryView(Vector{Span}(undef, 3)), MemoryView([valid; valid; invalid]), BigEndian()), 2, 8, InvalidData)
    # The proxy decides the error kinds
    @test is_err(try_decode(MemoryView(valid[1:3]), Span, BigEndian()), Truncated)
    @test is_err(try_decode(MemoryView(UInt8[]), Span, BigEndian()), EndOfInput)
    @test is_err(try_decode(MemoryView(UInt8[]), Glyph, UTF8()), EndOfInput)
    for bytes in ([0xe2, 0x82], [0xff], [0xe2, 0x82, 0xac, 0x21])
        @test try_decode_next(MemoryView(bytes), 1, Glyph, UTF8()) ===
            ((c, i) -> (Glyph(c), i))(try_decode_next(MemoryView(bytes), 1, Char, UTF8())...)
    end

    # Bulk and IO
    spans = [Span(0x0001, 0x0002), Span(0x0003, 0x0004), Span(0x0005, 0x0005)]
    io = VecWriter()
    store_all(io, MemoryView(spans), LittleEndian())
    @test io.vec == reduce(vcat, [encoded_bytes(s, LittleEndian()) for s in spans])
    dst = Vector{Span}(undef, 3)
    load_all!(CursorReader(io.vec), MemoryView(dst), LittleEndian())
    @test dst == spans
    glyphs = Glyph.(collect("a€é"))
    buf = zeros(UInt8, 16)
    @test encode_prefix!(MemoryView(buf), MemoryView(glyphs), UTF8()) == (3, 6)
    @test String(buf[1:6]) == "a€é"
    @test decode_prefix!(MemoryView(Vector{Glyph}(undef, 3)), MemoryView(buf[1:6]), UTF8()) == (3, 6)

    # `try_to_proxy` rejects values with `Invalid()`, also nested, in bulk and with IO
    e = BigEndian()
    @test encoded_bytes(Narrow(0x0102), e) == [0x01, 0x02]
    @test decode(MemoryView([0x01, 0x02]), Narrow, e) === Narrow(0x0102)
    @test encoded_bytes(NestNarrow(Narrow(0x0102)), e) == [0x01, 0x02]
    for bad in (Narrow(-1), NestNarrow(Narrow(65536)), (0x01, Narrow(-1)))
        @test try_encode!(MemoryView(zeros(UInt8, 8)), bad, e) == EncodeError(InvalidValue)
        @test try_encode!(MemoryView(zeros(UInt8, 3)), bad, e) == EncodeError(InvalidValue)
        @test_error EncodeError(InvalidValue) encode!(MemoryView(zeros(UInt8, 8)), bad, e)
        io = VecWriter()
        @test try_store(io, bad, e) == EncodeError(InvalidValue)
        @test_error EncodeError(InvalidValue) store(io, bad, e)
        @test isempty(io.vec)
    end
    narrows = [Narrow(1), Narrow(2), Narrow(-1), Narrow(3)]
    buf = zeros(UInt8, 16)
    @test is_failure(encode_prefix!(MemoryView(buf), MemoryView(narrows), e), 2, 4, InvalidValue)
    @test buf[1:4] == [0x00, 0x01, 0x00, 0x02]
    io = VecWriter()
    @test is_failure(store_prefix(io, narrows, e), 2, 4, InvalidValue)
    @test io.vec == [0x00, 0x01, 0x00, 0x02]

    # Proxies with another encoding
    r = Rerouted()
    @test_throws MethodError Proxy{UInt32}()
    @test encoded_bytes(0x01020304, r) == [0x01, 0x02, 0x03, 0x04]
    @test decode(MemoryView([0x01, 0x02, 0x03, 0x04]), UInt32, r) === 0x01020304
    @test max_encoded_size(Sparse, r) == 5
    @test encoded_bytes(Sparse(0x01, 0x02030405), r) == [0x01, 0x05, 0x04, 0x03, 0x02]
    @test encoded_bytes('é', r) == codeunits("é")
    @test max_encoded_size(Glyph, LittleEndian()) == 4
    @test encoded_bytes(Glyph('é'), LittleEndian()) == codeunits("é")
    @test Inscription.decode_invalid_type(UInt8, r) == Inscription.decode_invalid_type(UInt8, Digits())
    @test Inscription.encode_invalid_type(UInt8, r) == Inscription.encode_invalid_type(UInt8, Digits())
    @test try_decode(MemoryView(b"x"), UInt8, r) === try_decode(MemoryView(b"x"), UInt8, Digits())
    @test try_decode(MemoryView(b"x"), UInt8, r) isa DecodeError
    io = VecWriter()
    store_all(io, MemoryView(UInt32[1, 2]), r)
    @test io.vec == [0, 0, 0, 1, 0, 0, 0, 2]
    ints = zeros(UInt32, 2)
    load_all!(CursorReader(io.vec), MemoryView(ints), r)
    @test ints == [1, 2]
    @test (@inferred decode(MemoryView(io.vec), UInt32, r)) === 0x00000001

    # Proxies of a bits scheme have a fixed size, so short input is always an error
    fixed(T, e) = Inscription.proxies_bits_scheme(codec_scheme(T, e))
    for (T, e) in (
            (Span, LittleEndian()), (Nest, BigEndian()), (Narrow, BigEndian()),
            (Bounded, LittleEndian()), (UInt32, r),
        )
        @test fixed(T, e)
        N = max_encoded_size(T, e)
        mem = MemoryView(fill(0x01, N + 2)) # valid for all the types
        for len in 0:(N + 2), i in 1:(len + 1)
            result = try_decode_next(mem[1:len], i, T, e)
            left = len - i + 1
            if left ≥ N
                @test result === (decode(mem, T, e), i + N)
            else
                @test is_err(result, iszero(left) ? EndOfInput : Truncated)
            end
        end
        for i in (typemin(Int), -1, 0, N + 4, typemax(Int))
            @test_throws LightBoundsError try_decode(mem, i, T, e)
        end
    end
    # Not when the proxy is a bits type whose encoded values vary in size
    @test isbitstype(Char)
    @test !fixed(Glyph, UTF8())
    @test !fixed(Glyph, LittleEndian())
    @test !fixed(Char, r)
    # Nor for a tuple encoded element by element, or a type without a proxy
    @test !fixed(Sparse, LittleEndian())
    @test !fixed(UInt32, LittleEndian())
    @test try_decode_next(MemoryView(b"a"), 1, Glyph, UTF8()) === (Glyph('a'), 2)

    # Proxies that can't be used
    message(T) =
    try
        max_encoded_size(T, LittleEndian())
    catch e
        sprint(showerror, e)
    end
    @test occursin("The proxy `Integer` of `AbstractProxied` is not a concrete type", message(AbstractProxied))
    @test occursin("`SelfProxied` with `LittleEndian()` can't be its own proxy", message(SelfProxied))
    @test occursin("The proxy `1` of `NotTypeProxied` is not a concrete type", message(NotTypeProxied))
    for T in (AbstractProxied, SelfProxied, NotTypeProxied)
        @test_throws ArgumentError try_decode(MemoryView(zeros(UInt8, 8)), T, LittleEndian())
    end
    @test_throws ArgumentError encode!(SCRATCH, SelfProxied(0x01), BigEndian())
    @test_throws TypeError try_encode!(SCRATCH, WrongProxy(0x01), LittleEndian())
    @test_throws TypeError try_encode!(SCRATCH, NothingProxy(0x01), LittleEndian())
    @test_throws TypeError try_decode(MemoryView(zeros(UInt8, 8)), NothingProxy, LittleEndian())

    # A struct with a proxied field can't be a bits type, but a tuple can hold it
    @test_throws ArgumentError max_encoded_size(WithProxied, LittleEndian())
    @test occursin(
        "field `s` of `WithProxied` has the type `Span`, whose `codec_scheme` with `LittleEndian()` is `Proxy`",
        message(WithProxied),
    )
    @test codec_scheme(Tuple{Span, UInt8}, LittleEndian()) === Manual()

    # Bits schemes are only for the byte orders
    @test decode([0x05], BitsEverywhere, LittleEndian()) === BitsEverywhere(0x05)
    @test_throws ArgumentError max_encoded_size(BitsEverywhere, UTF8())
    err = try
        try_decode(MemoryView([0x05]), BitsEverywhere, UTF8())
    catch e
        sprint(showerror, e)
    end
    @test occursin("`codec_scheme(BitsEverywhere, UTF8())` is `RawBits`, but only the `Endianness` encodings", err)
end
