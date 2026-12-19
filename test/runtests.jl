using LLVMRemarks
using Test

# no array accesses, as `Pkg.test` may force bounds checks, which changes the remarks
function mysum(n)
    s = 0.0
    for i in 1:n
        s += Float64(i)
    end
    s
end

function simdsum(n)
    s = 0.0
    @simd for i in 1:n
        s += Float64(i)
    end
    s
end

@testset "LLVMRemarks" begin
    rs = remarks(mysum, Tuple{Int}; passes="loop-vectorize")
    @test !isempty(rs)
    @test all(r -> r.remark.pass_name == "loop-vectorize", rs)

    # the floating-point reduction can't be reordered, which LLVM reports in `+`
    fp = filter(r -> occursin("reorder floating-point", r.remark.message), rs)
    @test length(fp) == 1
    r = only(fp)
    @test LLVMRemarks.isexact(r)
    stack = only(r.stacks)
    @test length(stack) >= 2
    @test stack[1].func == "+"
    @test endswith(stack[1].file, "float.jl")
    @test stack[end].func == "mysum"
    @test stack[end].file == @__FILE__
    @test stack[end].line == 8
    @test LLVMRemarks.user_frame(r, @__FILE__) == stack[end]

    # the statement index refers to the optimized Julia IR
    if LLVMRemarks.HAS_PC
        ci = only(code_typed(mysum, Tuple{Int}))[1]
        @test occursin("add_float", string(ci.code[LLVMRemarks.pc(r)]))
    else
        @test LLVMRemarks.pc(r) == 0
    end

    @test any(r -> r.remark.kind === :passed && r.remark.name == "Vectorized",
              remarks(simdsum, Tuple{Int}; passes="loop-vectorize"))
    @test isempty(remarks(mysum, Tuple{Int}; passes="loop-vectorize",
                          kinds=(:passed,)))

    # the macro, with and without options
    @test (@remarks mysum(3)) isa Vector{SourceRemark}
    @test all(r -> r.remark.pass_name == "licm", @remarks passes="licm" mysum(3))

    # printing
    str = sprint(show, MIME"text/plain"(), rs)
    @test occursin("mysum", str) && occursin("[inlined]", str)
    str = sprint(LLVMRemarks.annotate, rs, @__FILE__)
    @test occursin("s += Float64(i)", str) && occursin("loop-vectorize", str)
    str = sprint(io -> LLVMRemarks.annotate_ir(io, mysum, Tuple{Int}, rs))
    @test occursin(LLVMRemarks.HAS_PC ? "add_float" : "statement index", str)
end
