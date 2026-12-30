using Base: StackTraces
using .StackTraces: StackFrame
using Core: CodeInfo, MethodInstance, CodeInstance, Method

# The trick is to define a special IO with custom type coloring behavior
struct ColorfullTypes{T<:IO} <: IO
    io::T
end
Base.pipe_writer(m::ColorfullTypes) = Base.pipe_writer(m.io)
Base.pipe_reader(m::ColorfullTypes) = Base.pipe_reader(m.io)
Base.getindex(m::ColorfullTypes, i) = Base.getindex(m.io, i)
Base.haskey(m::ColorfullTypes, k) = Base.haskey(m.io, k)
Base.get(m::ColorfullTypes, k, d) = Base.get(m.io, k, d)
Base.keys(m::ColorfullTypes) = Base.keys(m.io)
Base.setindex!(m::ColorfullTypes, v, k) = Base.setindex!(m.io, v, k)

Base.read(s::ColorfullTypes, t::Type{UInt8}) = Base.read(s.io, t)
Base.write(s::ColorfullTypes, x::UInt8) = Base.write(s.io, x)

const ColorfullTypesIO = Union{<:ColorfullTypes,<:IOContext{<:ColorfullTypes}};

function paint_type(io::IO, str, type::Type)
    if type isa Union
        if length(Base.uniontypes(type)) > 4
            return printstyled(io, str; color = :yellow)
        else
            return printstyled(io, str; color = :light_green)
        end
    elseif isconcretetype(type)
        return printstyled(io, str; color = :light_green)
    else
        return printstyled(io, str; color = :red)
    end
end

function Base.show(io::ColorfullTypesIO, x::Type)
    buffer = IOBuffer()
    ctx = IOContext(ColorfullTypes(buffer), io)
    invoke(Base.show, Tuple{IO,Type}, ctx, x)
    paint_type(io, String(take!(buffer)), x)
end
function show_painted_typealias(
    print_alias,
    io::IO,
    name::GlobalRef,
    env::Base.SimpleVector,
    wheres::Vector,
)
    alias = getglobal(name.mod, name.name)
    # Has to precede printing, which removes the elided variables from `wheres`
    type = isempty(env) ? alias : foldr(UnionAll, wheres; init = alias{env...})
    buffer = IOBuffer()
    print_alias(IOContext(ColorfullTypes(buffer), io))
    paint_type(io, String(take!(buffer)), type)
end

# Julia 1.14 dropped the type argument. An override of a signature that `Base` does not call is
# silently ignored, so the one in use is overridden.
@static if hasmethod(
    Base.show_typealias,
    Tuple{IO,GlobalRef,Type,Base.SimpleVector,Vector},
)
    Base.show_typealias(
        io::ColorfullTypesIO,
        name::GlobalRef,
        x::Type,
        env::Base.SimpleVector,
        wheres::Vector,
    ) = show_painted_typealias(io, name, env, wheres) do ctx
        signature = Tuple{IO,GlobalRef,Type,Base.SimpleVector,Vector}
        invoke(Base.show_typealias, signature, ctx, name, x, env, wheres)
    end
else
    Base.show_typealias(
        io::ColorfullTypesIO,
        name::GlobalRef,
        env::Base.SimpleVector,
        wheres::Vector,
    ) = show_painted_typealias(io, name, env, wheres) do ctx
        signature = Tuple{IO,GlobalRef,Base.SimpleVector,Vector}
        invoke(Base.show_typealias, signature, ctx, name, env, wheres)
    end
end

# Copy-pasted code to override type coloring behavior in method signature printing
function Base.show_tuple_as_call(
    out::IOContext{<:ColorfullTypes},
    name::Symbol,
    sig::Type;
    demangle = false,
    kwargs = nothing,
    argnames = nothing,
    qualified = false,
    hasfirst = true,
)
    # print a method signature tuple for a lambda definition
    if sig === Tuple
        print(out, demangle ? demangle_function_name(name) : name, "(...)")
        return
    end
    tv = Any[]
    buf = IOBuffer()
    io = IOContext(ColorfullTypes(buf), out)
    env_io = io
    while isa(sig, UnionAll)
        push!(tv, sig.var)
        env_io = IOContext(env_io, :unionall_env => sig.var)
        sig = sig.body
    end
    n = 1
    sig = (sig::DataType).parameters
    if hasfirst
        Base.show_signature_function(env_io, sig[1], demangle, "", false, qualified)
        n += 1
    end
    first = true
    Base.print_within_stacktrace(io, "("; bold = true)
    show_argnames = argnames !== nothing && length(argnames) == length(sig)
    for i in n:length(sig)  # fixme (iter): `eachindex` with offset?
        first || print(io, ", ")
        first = false
        if show_argnames
            Base.print_within_stacktrace(io, argnames[i]; color = :light_black)
        end
        print(io, "::")
        show(env_io, sig[i])
    end
    if kwargs !== nothing
        print(io, "; ")
        first = true
        for (k, t) in kwargs
            first || print(io, ", ")
            first = false
            Base.print_within_stacktrace(io, k; color = :light_black)
            if t == pairs(NamedTuple)
                # omit type annotation for splat keyword argument
                print(io, "...")
            else
                print(io, "::")
                show(io, t)
            end
        end
    end
    Base.print_within_stacktrace(io, ")"; bold = true)
    Base.show_method_params(io, tv)
    str = String(take!(buf))
    str = Base.type_limited_string_from_context(out, str)
    print(out, str)
    nothing
end

# `verify_print_error` renders one verifier entry to a `ColorfullTypes` wrapper, which is an
# ordinary `IO`. Whether `TrimVerifier`'s own printer accepts that differs between releases of the
# `Compiler` package, so this is where the two are reconciled. `warn` selects the severity color.
#
# The test is for the binding itself rather than for `VERSION`: `TrimVerifier` comes from the
# `Compiler` package, which can resolve to a different release than the running Julia's own
# compiler, so the Julia version does not decide which printer is in scope.
@static if isdefined(TrimVerifier, :mapssavaluetypes)
    # Here the printers demand an `IOContext{IO}`, which a wrapper IO is not, so the two that would
    # reject it are reproduced.
    function verify_print_stmt(
        io::IO,
        codeinfo::CodeInfo,
        sptypes::Vector{TrimVerifier.VarState},
        stmtidx::Int,
    )
        if !isnothing(codeinfo.slotnames)
            io = IOContext(io, :SOURCE_SLOTNAMES => TrimVerifier.sourceinfo_slotnames(codeinfo))
        end
        print(
            io,
            TrimVerifier.mapssavaluetypes(codeinfo, sptypes, TrimVerifier.SSAValue(stmtidx)),
        )
    end

    function verify_print_error(
        io::IO,
        desc::TrimVerifier.CallMissing,
        parents::TrimVerifier.ParentMap,
        warn::Bool,
    )
        (; codeinst, codeinfo, sptypes, stmtidx, desc) = desc
        frames = TrimVerifier.verify_create_stackframes(codeinst, stmtidx, parents)
        print(io, desc, " from statement ")
        verify_print_stmt(io, codeinfo, sptypes, stmtidx)
        Base.show_backtrace(io, frames)
        print(io, "\n\n")
        nothing
    end

    function verify_print_error(
        io::IO,
        desc::TrimVerifier.CCallableMissing,
        parents::TrimVerifier.ParentMap,
        warn::Bool,
    )
        print(io, desc.desc, " for ", desc.sig, " => ", desc.rt, "\n\n")
        nothing
    end
else
    # Here it takes any `IO` and colors by severity itself, so it is called directly. Reproducing it
    # would reach for `mapssavaluetypes`, which this `Compiler` does not define.
    verify_print_error(
        io::IO,
        desc::Union{TrimVerifier.CallMissing, TrimVerifier.CCallableMissing},
        parents::TrimVerifier.ParentMap,
        warn::Bool,
    ) = TrimVerifier.verify_print_error(io, desc, parents, warn)
end

function Base.show(io::IO, tve::TrimVerificationErrors)
    mio = ColorfullTypes(io)
    counts = [0, 0] # errors, warnings

    for err in tve.errors
        warn, desc = err
        severity = warn ? 2 : 1
        no = (counts[severity] += 1)
        if (!warn && counts[1] > tve.errors_limit) ||
           (warn && counts[2] > tve.warnings_limit)
            continue
        end
        print(mio, warn ? "Verifier warning #" : "Verifier error #", no, ": ")
        verify_print_error(mio, desc, tve.parents, warn)
    end

    println(mio, "Verifier errors: ", counts[1], ", warnings: ", counts[2])

    return nothing
end

function Base.show(io::IO, vr::ValidationResult)
    if isnothing(vr.error)
        print(io, "Call `$(vr.call)` is trim compatible.")
    else
        print(io, "Call `$(vr.call)` failed trim checking with:\n")
        print(io, vr.error)
    end
end

function Base.show(io::IO, ::MIME"text/plain", tve::Vector{ValidationResult})
    for (idx, res) in enumerate(tve)
        println(io, "Validation result #", idx)
        show(io, res)
        println(io)
    end
    return nothing
end
