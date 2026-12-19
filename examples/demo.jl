using LLVMRemarks

function mysum(x)
    s = zero(eltype(x))
    for i in eachindex(x)
        s += x[i]
    end
    s
end

function simdsum(x)
    s = zero(eltype(x))
    @inbounds @simd for i in eachindex(x)
        s += x[i]
    end
    s
end

function clamped!(y, x)
    for i in eachindex(x, y)
        y[i] = x[i] > 0 ? sqrt(x[i]) : 0.0
    end
    y
end

for (f, tt) in ((mysum, Tuple{Vector{Float64}}), (simdsum, Tuple{Vector{Float64}}),
                (clamped!, Tuple{Vector{Float64},Vector{Float64}}))
    printstyled("━━ ", f, "\n"; bold=true)
    rs = remarks(f, tt; passes="loop-vectorize|simd")
    show(stdout, MIME"text/plain"(), rs)
    println()
    annotate(rs, @__FILE__)
    println()
    annotate_ir(f, tt, rs)
    println()
end
