# LLVMRemarks.jl

LLVM optimization remarks for Julia code, with the inlining stack of the code each remark
is about.

LLVM reports only the innermost source location of a remark. In Julia that location is
nearly always in Base, so the stock output of `JULIA_LLVM_ARGS=-pass-remarks-analysis=loop-vectorize`
does not say which of your loops it is about:

```
remark: float.jl:487:33: loop not vectorized: cannot prove it is safe to reorder floating-point operations
```

This package compiles a method, runs Julia's optimization pipeline on it, and returns the
remarks with their full inlining stack:

```julia
julia> using LLVMRemarks

julia> function mysum(x)
           s = zero(eltype(x))
           for i in eachindex(x)
               s += x[i]
           end
           s
       end;

julia> rs = @remarks passes="loop-vectorize" mysum(rand(10))
2 remarks
analysis [loop-vectorize/CantReorderFPOps] loop not vectorized: cannot prove it is safe to reorder floating-point operations
  @ ./float.jl:487 + [inlined]
  @ demo.jl:6 mysum
missed [loop-vectorize/MissedDetails] loop not vectorized
  @ demo.jl:7 mysum
```

## Views

`annotate(rs, file)` prints the lines of `file` that have remarks. Each remark is shown
below the line of the innermost frame of its stack that is in `file`:

```
   5     for i in eachindex(x)
   6         s += x[i]
     └ analysis [loop-vectorize] loop not vectorized: cannot prove it is safe to reorder floating-point operations  (in + @ float.jl:487)
   7     end
     └ missed [loop-vectorize] loop not vectorized
```

`annotate_ir(f, types, rs)` prints the statements of the optimized Julia IR (as shown by
`@code_typed`) that have remarks. This requires Julia 1.14 or later:

```
   %33 = Base.add_float(%15, %31)::Float64
       └ analysis [loop-vectorize] loop not vectorized: cannot prove it is safe to reorder floating-point operations
```

## API

- `remarks(f, types; passes="", kinds=(:missed, :passed, :analysis), pipeline="julia<level=2>")`
  returns a `Vector{SourceRemark}`. `passes` is a regular expression that selects the
  passes by name.
- `@remarks [passes=...] f(args...)` is the macro form.
- A `SourceRemark` has the `LLVM.Remark` in `remark`, and the candidate inlining stacks in
  `stacks`, each a `Vector{Frame}` with the innermost frame first.
- `LLVMRemarks.pc(r)` is the index of the statement of the optimized Julia IR that the
  remark is about (0 if unknown, and always 0 before Julia 1.14).

## How it works

The method is compiled to unoptimized LLVM IR with `code_llvm`, and optimized in a private
LLVM context with [LLVM.jl](https://github.com/JuliaLLVM/LLVM.jl). Remarks are enabled for
that context only, so nothing is printed and the way Julia compiles code does not change.

An LLVM remark does not carry the inlining stack. When a remark is emitted, the package
finds the debug locations of its function that match the reported location, and reads the
stack from their `inlinedAt` chain. Since Julia 1.14, the code generator stores the
statement index in the column of a debug location, so the match was unique for every
remark in the cases tried so far. If
several stacks match, all of them are kept, and the printed stack is the part they share.

## Limitations

- Only the method that is compiled is optimized. Remarks about callees that are not
  inlined are not included; call `remarks` on the callee.
- The IR is compiled again for this purpose. It can differ from the code that Julia runs,
  e.g., if Julia was started with other optimization or bounds-checking options than the
  pipeline uses.
- Remarks that LLVM emits without a debug location have no stack.
