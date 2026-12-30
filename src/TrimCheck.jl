module TrimCheck

using Compiler: Compiler, TrimVerifier
using Pkg
using Serialization
using MLStyle: @match
using Test
using ProgressMeter
using Distributed
using JuliaC: JuliaC

export @validate
public validate

const MethodDefinition = Union{Expr,Symbol}

struct TrimVerificationErrors
    errors::Any
    parents::Any
    warnings_limit::Int
    errors_limit::Int

    TrimVerificationErrors(errors, parents;) =
        new(errors, parents, typemax(Int), typemax(Int))
    TrimVerificationErrors(
        prev::TrimVerificationErrors;
        warnings_limit::Int,
        errors_limit::Int,
    ) = new(prev.errors, prev.parents, warnings_limit, errors_limit)
end

struct ValidationResult
    call::MethodDefinition
    error::Any
end

include("show.jl")

# Inference and verification are run as two explicit steps instead of relying on
# `typeinf_ext_toplevel` to call the verifier: whether it does so depends on the `Compiler`
# release, and where it does not, every call would silently pass.
#
# Only the inference entry point differs between releases. Its signature is tested rather than
# `VERSION`, because it also changed between prereleases of the same Julia version. An unknown
# signature must stay an error.
@static if hasmethod(
    Compiler.typeinf_ext_toplevel,
    Tuple{Vector{Any},Vector{UInt},Bool,Bool},
)
    infer_for_trim(entrypoints, worlds) =
        Compiler.typeinf_ext_toplevel(entrypoints, worlds, true, false)
elseif hasmethod(
    Compiler.typeinf_ext_toplevel,
    Tuple{Vector{Any},Vector{UInt},UInt8,Bool},
)
    # `TRIM_UNSAFE` infers exactly like `TRIM_SAFE`, but leaves out the verification
    infer_for_trim(entrypoints, worlds) =
        Compiler.typeinf_ext_toplevel(entrypoints, worlds, Compiler.TRIM_UNSAFE, false)
else
    infer_for_trim(entrypoints, worlds) =
        Compiler.typeinf_ext_toplevel(entrypoints, worlds, Compiler.TRIM_UNSAFE)
end

function verify_trim(ret_type, sig)
    inferred = infer_for_trim(Any[Core.svec(ret_type, sig)], [Base.get_world_counter()])
    # Some releases return the code alone, others an `svec` starting with it
    codeinfos = inferred isa Core.SimpleVector ? inferred[1] : inferred
    return TrimVerifier.get_verify_typeinf_trim(codeinfos)
end

function warn_julia_options()
    if Base.JLOptions().can_inline == 0 && Base.JLOptions().worker == 0
        printstyled(
            stderr,
            "TrimCheck validation requires inlining to be enabled. Validation results may be inaccurate.\n";
            color = :yellow,
        )
    end
end

function validate_function(
    call::MethodDefinition;
    warnings_limit::Int = typemax(Int),
    errors_limit::Int = typemax(Int),
)::ValidationResult
    warn_julia_options()
    try
        if call isa Expr && call.head == :call
            func = Main.eval(call.args[1])
            args = call.args[2:end] .|> Main.eval
        else
            func = Main.eval(call)
            @assert isa(func, Function) "`$call` does not refer to a function"
            meth = methods(func)
            @assert length(meth) == 1 "Only single method functions can derive their signature from function name"
            args = meth[1].sig.parameters[2:end]
        end

        ret_types = Base.return_types(func, args)
        @assert length(ret_types) == 1
        ret_type = ret_types[1]

        errors, parents = verify_trim(ret_type, Tuple{typeof(func),args...})
        if !isempty(errors)
            return ValidationResult(
                call,
                TrimVerificationErrors(
                    TrimVerificationErrors(errors, parents);
                    warnings_limit,
                    errors_limit,
                ),
            )
        end
        return ValidationResult(call, nothing)
    catch err
        return ValidationResult(call, err)
    end
end

struct JobRequest
    init::Expr
    skip_fixes::Bool
    signatures::Vector{MethodDefinition}
end

abstract type JobResponse end
struct JobValidated <: JobResponse
    JobValidated(res::ValidationResult) = new(
        ValidationResult(
            sprint(res.call),
            isnothing(res.error) ? nothing : sprint(res.error),
        ),
    )
    result::ValidationResult
end
struct JobStartedValidation <: JobResponse end
struct JobDone <: JobResponse end

"""
	validate(signatures...; [init], [skip_fixes], [progressbar], [color])::Vector{ValidationResult}

Validates a list of function call signatures (as expressions) for trim compatibility.
`signatures` is a vector of expressions representing function calls to validate.
`init` is an expression that initializes the environment before validation.
`skip_fixes` if set to true, skips applying fixes during validation. Default is false.
`progressbar` controls whether a progress bar is shown during validation. Default is false.
`color` controls whether error messages are colorized. Default is true.
"""
function validate(
    signatures...;
    init = :(),
    skip_fixes = false,
    progressbar = false,
    kwargs...,
)::Vector{ValidationResult}
    warn_julia_options()
    pb = Progress(length(signatures); dt = 0, desc = "Trim Check", enabled = progressbar)
    update!(pb, 0; showvalues = ["" => "initializing..."], force = true)
    results = ValidationResult[]
    wid = addprocs(1)[1]

    try
        remotecall_eval(Main, wid, :(using TrimCheck))
        fetch(remotecall(TrimCheck.init_validation, wid, init, skip_fixes))
        for (idx, signature) in enumerate(signatures)
            try
                msg = "Validating call: $signature"
                update!(pb, idx; showvalues = ["" => msg], force = true)
                if !progressbar
                    printstyled(msg, '\n'; color = :blue)
                end

                result = remotecall(TrimCheck.perform_validation, wid, signature; kwargs...)
                push!(results, fetch(result))

            catch e
                @debug "Valida= TrimCheck.vation error" e
                push!(results, ValidationResult(signature, e))
            end
        end
        return results
    finally
        if isempty(current_exceptions())
            if progressbar
                cancel(pb, "Done ✓"; color = :green)
            else
                printstyled("Done ✓\n"; color = :green)
            end
        else
            if progressbar
                cancel(pb, "Failed ✗"; color = :red)
            else
                printstyled("Failed ✗\n"; color = :red)
            end
        end
        rmprocs(wid)
    end
end

"""
	@validate(call..., [init=initialization code], [verbose=true], [color=true], [warnings_limit=1], [errors_limit=1], [progressbar=true], [skip_fixes=false])

Generates a `@testset` with tests that check whether every `call` can be fully type-inferred.
`call` is either a method name if method have single definition or a function call expression with arguments specifying types (e.g. `foo(Int, String)`).
The test is executed in a separate Julia process, which inherits the current project environment.
`init` is the code that sets up the environment for the test in that process.
`verbose` is passed as a parameter to `@testset`.
`color` controls whether error messages are colorized.
`warnings_limit` controls the maximum number of warnings reported in detail for each call. Use Inf for all.
`errors_limit` controls the maximum number of errors reported in detail for each call. Use Inf for all.
`progressbar` controls whether a progress bar is shown during validation. By default is enabled unless running in CI environment.
`skip_fixes` controls whether fixes are skipped during validation. By default is false.
"""
macro validate(exprs...)
    initialize = :()
    verbose = true
    calls = MethodDefinition[]
    color = true
    progress_bar = !haskey(ENV, "CI")
    skip_fixes = false
    warnings_limit = 1
    errors_limit = 1

    for expr in exprs
        @match expr begin
            :(verbose = $b) => begin
                @assert b isa Bool "verbose must be a Bool"
                verbose = b
            end
            :(color = $b) => begin
                @assert b isa Bool "color must be a Bool"
                color = b
            end
            :(warnings_limit = $n) => begin
                if n in (:all, :Inf)
                    warnings_limit = typemax(Int)
                    continue
                end
                @assert n isa Integer "warnings_limit must be an Integer"
                warnings_limit = n
            end
            :(errors_limit = $n) => begin
                if n in (:all, :Inf)
                    errors_limit = typemax(Int)
                    continue
                end
                @assert n isa Integer "errors_limit must be an Integer"
                errors_limit = n
            end
            :(progressbar = $b) => begin
                @assert b isa Bool "progressbar must be a Bool"
                progress_bar = b
            end
            :(skip_fixes = $b) => begin
                @assert b isa Bool "skip_fixes must be a Bool"
                skip_fixes = b
            end
            :(init = $blk) => begin
                @assert blk isa Expr "init must be an expression"
                @assert initialize == :() "Only one initialization expression allowed $initialize vs $blk"
                initialize = blk
            end
            _ => begin
                @assert expr isa MethodDefinition "Function call must be an expression or symbol"
                push!(calls, expr)
            end
        end
    end

    esc(
        quote
            $(Test).@testset "TrimCheck" verbose = $verbose begin
                results = $validate(
                    $(map(QuoteNode, calls)...);
                    init = $(QuoteNode(initialize)),
                    progressbar = $progress_bar,
                    color = $color,
                    warnings_limit = $warnings_limit,
                    errors_limit = $errors_limit,
                    skip_fixes = $skip_fixes,
                )

                $report_tests(results)
            end
        end,
    )
end

function init_validation(init::Expr, skip_fixes::Bool)
    Main.eval(init)
    if ! skip_fixes
        Main.include(joinpath(JuliaC.SCRIPTS_DIR, "juliac-trim-base.jl"))
        Main.include(joinpath(JuliaC.SCRIPTS_DIR, "juliac-trim-stdlib.jl"))
    end
    return nothing
end

function perform_validation(call::MethodDefinition; color = true, kwargs...)
    result = validate_function(call; kwargs...)
    return ValidationResult(
        result.call,
        isnothing(result.error) ? nothing :
        sprint(show, result.error; context = :color => color),
    )
end

function report_tests(results::Vector)
    for result in results
        Test.@testset "Validating call: $(result.call)" begin
            Test.do_test(
                Test.Returned(isnothing(result.error), result, LineNumberNode(0)),
                result.call,
            )
        end
    end
end

end # module TrimCheck
