# Methods that accept memory of other types than `MemoryView`, such as `Vector{UInt8}`,
# by viewing it as a `MemoryView`.

# Strings and their code units are not viewed, because their bytes are not in a `Memory`,
# so viewing them allocates a `Memory` header. Done implicitly, that would happen on every
# call, e.g. for every value decoded from a string.
const StringLike = Union{AbstractString, Base.CodeUnits}

# `x` viewed as bytes that are only read.
@inline input_bytes(x) = MemoryView(x)::MemoryView{UInt8}
# `x` viewed as bytes that are written.
@inline output_bytes(x) = MemoryView(x)::MutableMemoryView{UInt8}
# `x` viewed as elements that are only read.
@inline input_elements(x) = MemoryView(x)::MemoryView
# `x` viewed as elements that are written.
@inline output_elements(x) = MemoryView(x)::MutableMemoryView

for f in (:input_bytes, :output_bytes, :input_elements, :output_elements)
    @eval $f(x::StringLike) = throw_string_error(typeof(x))
end

@noinline function throw_string_error(T::Type)
    throw(
        ArgumentError(
            "A `$T` is not converted to a `MemoryView` implicitly, since that allocates, " *
                "which would happen on every call. Convert it once with `MemoryView`, " *
                "and use the index arguments to decode at different positions."
        )
    )
end
