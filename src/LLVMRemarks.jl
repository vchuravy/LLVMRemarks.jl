module LLVMRemarks

using LLVM
using InteractiveUtils: InteractiveUtils, gen_call_with_extracted_types_and_kwargs

export remarks, @remarks, annotate, annotate_ir, Frame, SourceRemark

"""
    Frame

One level of a remark's inlining stack: the function `func` at `file:line:column`.
"""
struct Frame
    func::String
    file::String
    line::Int
    column::Int
end

Base.show(io::IO, fr::Frame) = print(io, fr.func, " @ ", shortpath(fr.file), ":", fr.line)

const BASE_DIR = normpath(Sys.BINDIR, Base.DATAROOTDIR, "julia", "base")
const STDLIB_DIR = normpath(Sys.STDLIB)

# paths like those of stack traces
function shortpath(path::AbstractString)
    startswith(path, BASE_DIR) && return "." * path[length(BASE_DIR)+1:end]
    startswith(path, STDLIB_DIR) && return "@stdlib" * path[length(STDLIB_DIR)+1:end]
    return Base.contractuser(path)
end

"""
    pc(sr::SourceRemark) -> Int

The index of the statement of the optimized Julia IR (as shown by `@code_typed`) that the
remark is about, or 0 if it is unknown. Julia's code generator stores it in the column of
the innermost debug location, since Julia 1.14.
"""
pc(sr) = HAS_PC ? sr.remark.column : 0

# whether Julia's code generator stores the statement index in the column
const HAS_PC = VERSION >= v"1.14.0-"

"""
    SourceRemark

An LLVM optimization remark with the inlining stack of the code it is about.

`stacks` holds the candidate stacks, each innermost frame first. LLVM only reports the
innermost location, so the stack is recovered by matching that location against the debug
locations of the function when the remark is emitted. That match is unique most of the
time (`length(stacks) == 1`); otherwise all candidates are kept and `common` is the part
they agree on, the outermost frames.
"""
struct SourceRemark
    remark::LLVM.Remark
    stacks::Vector{Vector{Frame}}
    common::Vector{Frame}
end

isexact(r::SourceRemark) = length(r.stacks) == 1


## recovering the inlining stack

function difile_path(f)
    f === nothing && return ""
    dir, name = f.directory, f.filename
    (isempty(dir) || isabspath(name)) ? name : joinpath(dir, name)
end

function subprogram_name(scope)
    while scope !== nothing && !(scope isa LLVM.DISubprogram)
        scope = scope.scope
    end
    scope === nothing && return "?"
    # Julia ends the names of its subprograms with a `;`
    chopsuffix(something(scope.name, "?"), ";")
end

function frames(loc::LLVM.DILocation)
    stack = Frame[]
    while loc !== nothing
        scope = loc.scope
        file = scope === nothing ? "" : difile_path(scope.file)
        push!(stack, Frame(subprogram_name(scope), file, loc.line, loc.column))
        loc = loc.inlined_at
    end
    return stack
end

# LLVM reports the file of a remark either relative or joined with its directory
samefile(a, b) = a == b || basename(a) == basename(b) && (endswith(a, b) || endswith(b, a))

function matches(loc::LLVM.DILocation, remark::LLVM.Remark)
    loc.line == remark.line && loc.column == remark.column || return false
    scope = loc.scope
    scope === nothing && return false
    return samefile(difile_path(scope.file), remark.file)
end

function common_suffix(stacks::Vector{Vector{Frame}})
    isempty(stacks) && return Frame[]
    n = 0
    while all(s -> length(s) > n, stacks) &&
          all(s -> s[end-n] == stacks[1][end-n], stacks)
        n += 1
    end
    return stacks[1][end-n+1:end]
end

function recover_stacks(mod::LLVM.Module, remark::LLVM.Remark)
    stacks = Vector{Frame}[]
    isempty(remark.file) && return stacks
    fns = LLVM.functions(mod)
    haskey(fns, remark.function_name) || return stacks
    seen = Set{LLVM.DILocation}()
    for bb in LLVM.blocks(fns[remark.function_name]), inst in LLVM.instructions(bb)
        loc = inst.debug_location
        (loc === nothing || loc in seen) && continue
        push!(seen, loc)
        matches(loc, remark) || continue
        stack = frames(loc)
        stack in stacks || push!(stacks, stack)
    end
    return stacks
end


## collecting

const DEFAULT_PIPELINE = "julia<level=2>"

"""
    remarks(f, types; passes="", kinds=(:missed, :passed, :analysis), pipeline) -> Vector{SourceRemark}

Compile `f(::types...)` to unoptimized LLVM IR, run Julia's optimization pipeline on it,
and return the optimization remarks that LLVM emits, each with the inlining stack of the
code it is about. `passes` is a regular expression (as a string) that selects the passes.

The IR is optimized in a private LLVM context, so this does not print anything and does
not change how Julia compiles code.
"""
function remarks(@nospecialize(f), @nospecialize(types=Base.default_tt(f));
                 passes::AbstractString="", kinds=(:missed, :passed, :analysis),
                 pipeline::AbstractString=DEFAULT_PIPELINE)
    ir = sprint() do io
        InteractiveUtils.code_llvm(io, f, types; optimize=false, raw=true,
                                   dump_module=true, debuginfo=:source)
    end
    filter = Regex(passes)
    out = SourceRemark[]
    LLVM.@dispose ctx=LLVM.Context() begin
        mod = parse(LLVM.Module, ir)
        tm = LLVM.JITTargetMachine()
        path = tempname()
        try
            # a remark file enables remarks for this context only, unlike `-pass-remarks`
            LLVM.RemarkFile(path) do _
                LLVM.run!(pipeline, mod, tm; remarks = function (r)
                    r.kind in kinds || return
                    # with a remark file, LLVM builds the remarks of all passes
                    occursin(filter, r.pass_name) || return
                    stacks = recover_stacks(mod, r)
                    push!(out, SourceRemark(r, stacks, common_suffix(stacks)))
                end)
            end
        finally
            rm(path; force=true)
            LLVM.dispose(tm)
            LLVM.dispose(mod)
        end
    end
    return unique_remarks(out)
end

# passes often repeat a remark (e.g., once per pipeline position)
function unique_remarks(rs::Vector{SourceRemark})
    seen = Set{Any}()
    filter(rs) do r
        key = (r.remark.kind, r.remark.pass_name, r.remark.name, r.remark.message, r.stacks)
        key in seen ? false : (push!(seen, key); true)
    end
end

"""
    @remarks [passes="loop-vectorize"] f(args...)

Show the optimization remarks of the method that the call dispatches to.
"""
macro remarks(ex0...)
    gen_call_with_extracted_types_and_kwargs(__module__, :remarks, ex0)
end


## printing

const KIND_COLOR = (missed=:red, passed=:green, analysis=:blue)

function print_frame(io::IO, fr::Frame, inlined::Bool; indent="  ")
    printstyled(io, indent, "@ "; color=:light_black)
    printstyled(io, shortpath(fr.file), ":", fr.line; color=inlined ? :light_black : :normal)
    print(io, " ", fr.func)
    inlined && printstyled(io, " [inlined]"; color=:light_black)
    println(io)
end

function Base.show(io::IO, ::MIME"text/plain", sr::SourceRemark)
    r = sr.remark
    printstyled(io, r.kind; color=KIND_COLOR[r.kind], bold=true)
    printstyled(io, " [", r.pass_name, "/", r.name, "] "; color=:light_black)
    println(io, r.message)
    if isempty(sr.stacks)
        if isempty(r.file)
            printstyled(io, "  @ unknown location in ", r.function_name, "\n"; color=:light_black)
        else
            printstyled(io, "  @ ", shortpath(r.file), ":", r.line, " (inlining stack not found)\n";
                        color=:light_black)
        end
    elseif isexact(sr)
        stack = sr.stacks[1]
        for (i, fr) in enumerate(stack)
            print_frame(io, fr, i < length(stack))
        end
    else
        printstyled(io, "  @ ", shortpath(r.file), ":", r.line, " reached through ", length(sr.stacks),
                    " inlining stacks, all within\n"; color=:light_black)
        for (i, fr) in enumerate(sr.common)
            print_frame(io, fr, i < length(sr.common))
        end
    end
end

function Base.show(io::IO, mime::MIME"text/plain", rs::Vector{SourceRemark})
    println(io, length(rs), " remarks")
    for r in rs
        show(io, mime, r)
    end
end

"""
    user_frame(sr, file) -> Union{Frame,Nothing}

The innermost frame of the remark that is in `file`, i.e., the line of the user's code
that the remark should be attributed to.
"""
function user_frame(sr::SourceRemark, file::AbstractString)
    stack = isexact(sr) ? sr.stacks[1] : sr.common
    i = findfirst(fr -> samefile(fr.file, file), stack)
    i === nothing ? nothing : stack[i]
end

"""
    annotate([io], rs::Vector{SourceRemark}, file; context=1)

Print the lines of `file` that have remarks, with the remarks below the line they are
attributed to: the innermost frame of their inlining stack that is in `file`.
"""
function annotate(io::IO, rs::Vector{SourceRemark}, file::AbstractString; context::Int=1)
    isfile(file) || return println(io, "cannot read ", file)
    byline = Dict{Int,Vector{SourceRemark}}()
    for r in rs
        fr = user_frame(r, file)
        fr === nothing || push!(get!(byline, fr.line, SourceRemark[]), r)
    end
    lines = readlines(file)
    shown = Set{Int}()
    for l in keys(byline), k in l-context:l+context
        1 <= k <= length(lines) && push!(shown, k)
    end
    prev = 0
    for l in sort!(collect(shown))
        prev != 0 && l != prev + 1 && printstyled(io, "     ⋮\n"; color=:light_black)
        prev = l
        printstyled(io, lpad(l, 4), " "; color=:light_black)
        println(io, lines[l])
        for r in get(byline, l, SourceRemark[])
            rm = r.remark
            printstyled(io, "     └ ", rm.kind; color=KIND_COLOR[rm.kind], bold=true)
            printstyled(io, " [", rm.pass_name, "] "; color=:light_black)
            print(io, rm.message)
            inner = isexact(r) ? r.stacks[1][1] : nothing
            if inner !== nothing && !samefile(inner.file, file)
                printstyled(io, "  (in ", inner.func, " @ ", basename(inner.file), ":",
                            inner.line, ")"; color=:light_black)
            end
            println(io)
        end
    end
end
annotate(rs::Vector{SourceRemark}, file::AbstractString; kwargs...) =
    annotate(stdout, rs, file; kwargs...)

"""
    annotate_ir([io], f, types, rs::Vector{SourceRemark})

Print the statements of the optimized Julia IR of `f(::types...)` that have remarks, with
the remarks below the statement they are about (see [`pc`](@ref)).
"""
function annotate_ir(io::IO, @nospecialize(f), @nospecialize(types), rs::Vector{SourceRemark})
    HAS_PC || return println(io, "Remarks have no statement index before Julia 1.14")
    ci = only(InteractiveUtils.code_typed(f, types; optimize=true))[1]
    bypc = Dict{Int,Vector{SourceRemark}}()
    for r in rs
        push!(get!(bypc, pc(r), SourceRemark[]), r)
    end
    for i in sort!(collect(keys(bypc)))
        if 1 <= i <= length(ci.code)
            printstyled(io, lpad("%$i", 6), " = "; color=:light_black)
            print(io, ci.code[i])
            printstyled(io, "::", ci.ssavaluetypes[i], "\n"; color=:cyan)
        else
            printstyled(io, "       (no statement)\n"; color=:light_black)
        end
        for r in bypc[i]
            rm = r.remark
            printstyled(io, "       └ ", rm.kind; color=KIND_COLOR[rm.kind], bold=true)
            printstyled(io, " [", rm.pass_name, "] "; color=:light_black)
            println(io, rm.message)
        end
    end
end
annotate_ir(@nospecialize(f), @nospecialize(types), rs::Vector{SourceRemark}) =
    annotate_ir(stdout, f, types, rs)

end # module
