module PackageCompiler

using Base: active_project
using FileWatching: mkpidlock, trymkpidlock
using Libdl: Libdl
using Pkg: Pkg
using Printf
using SHA: sha256
using Scratch: get_scratch!, delete_scratch!
using Artifacts
using LazyArtifacts
using UUIDs: UUID, uuid1
using RelocatableFolders
using TOML
using Glob
using TimerOutputs: TimerOutput, @timeit, reset_timer!

export create_sysimage, create_app, create_distribution, create_library

include("juliaconfig.jl")
include("../ext/TerminalSpinners.jl")
include("library_selection.jl")

const TO = TimerOutput()
const TIMING_ACTIVE = Ref(false)
const TIMING_ATEXIT = Ref(false)
# The step log of the running `--output-o` process and its start time.
const OUTPUT_O_STEPS = Ref{Union{Nothing, Tuple{String, Float64}}}(nothing)

function print_timing()
    show(stdout, TO; sortby=:firstexec)
    println()
end

# A non-interactive julia exits on SIGINT and SIGTERM without running `finally` blocks,
# but it does run atexit hooks. So a build killed by a CI timeout still prints its report.
function print_timing_atexit()
    TIMING_ACTIVE[] || return
    println("PackageCompiler: build was killed. Sections with 0 calls were still running.")
    steps = OUTPUT_O_STEPS[]
    steps === nothing || print_output_o_steps(steps..., nothing)
    print_timing()
    flush(stdout)
end

function with_timing(f, show_timing::Bool)
    reset_timer!(TO)
    show_timing || return f()
    if !TIMING_ATEXIT[]
        atexit(print_timing_atexit)
        TIMING_ATEXIT[] = true
    end
    TIMING_ACTIVE[] = true
    try
        return f()
    finally
        TIMING_ACTIVE[] = false
        print_timing()
    end
end


##############
# Arch utils #
##############

const NATIVE_CPU_TARGET = "native"
const TLS_SYNTAX = `-DNEW_DEFINE_FAST_TLS_SYNTAX`

# Resolve the `sysimage` cpu target keyword (Julia 1.13+) to the concrete target of
# `sysimage`. Child processes started without a sysimage (non-incremental builds) would
# otherwise expand it to `native`, and Julia 1.13.0 stores the keyword itself in the image
# it builds, which breaks loading that image with `--cpu-target=sysimage`
# (JuliaLang/julia#63220). The target is queried in a fresh process because
# `Sys.sysimage_target()` reports the most recently loaded image, so its value is
# overwritten as soon as any package image is loaded.
function expand_sysimage_cpu_target(cpu_target::String,
                                    sysimage::String=unsafe_string(Base.JLOptions().image_file))
    (cpu_target == "sysimage" || startswith(cpu_target, "sysimage;")) || return cpu_target
    isdefined(Sys, :sysimage_target) || return cpu_target
    target = read(`$(get_julia_cmd()) --sysimage=$sysimage -e 'print(Sys.sysimage_target())'`, String)
    return target * cpu_target[9:end]
end

const DEFAULT_EMBEDDING_WRAPPER = @path joinpath(@__DIR__, "embedding_wrapper.c")
const DEFAULT_JULIA_INIT        = @path joinpath(@__DIR__, "julia_init.c")
const DEFAULT_JULIA_INIT_HEADER = @path joinpath(@__DIR__, "julia_init.h")
default_julia_init() = String(DEFAULT_JULIA_INIT)
default_julia_init_header() = String(DEFAULT_JULIA_INIT_HEADER)

# x86_64 matches the official binaries, see `JULIA_CPU_TARGETS` in
# https://github.com/JuliaCI/julia-buildkite/blob/main/utilities/build_envs.sh
function default_app_cpu_target()
    Sys.ARCH === :i686        ?  "pentium4;sandybridge,-xsaveopt,clone_all"                                                  :
    Sys.ARCH === :x86_64      ?  "generic;sandybridge,-xsaveopt,clone_all;haswell,-rdrnd,base(1);x86-64-v4,-rdrnd,base(1)"  :
    Sys.ARCH === :arm         ?  "armv7-a;armv7-a,neon;armv7-a,neon,vfp4"                                                    :
    Sys.ARCH === :aarch64     ?  "generic;cortex-a57;thunderx2t99;armv8.2-a,crypto,fullfp16,lse,rdm"                         :
    Sys.ARCH === :powerpc64le ?  "pwr8"                                                                                      :
        "generic"
end

function bitflag()
    Sys.ARCH === :i686   ? `-m32` :
    Sys.ARCH === :x86_64 ? `-m64` :
        ``
end

function march()
    Sys.ARCH === :i686        ? `-march=pentium4`            :
    Sys.ARCH === :x86_64      ? `-march=x86-64`              :
    Sys.ARCH === :arm         ? `-march=armv7-a+simd`        :
    Sys.ARCH === :aarch64     ? `-march=armv8-a+crypto+simd` :
    Sys.ARCH === :powerpc64le ? ``                           :
        ``
end


#############
# Pkg utils #
#############

@timeit TO "pkg context" function create_pkg_context(project)
    if isfile(project)
        error("`project` should be a path to a directory containing a Project/Manifest, not a file")
    end
    project_toml_path = Pkg.Types.projectfile_path(project; strict=true)
    if project_toml_path === nothing
        error("could not find project at $(repr(project))")
    end
    ctx = Pkg.Types.Context(env=Pkg.Types.EnvCache(project_toml_path))
    if !isfile(ctx.env.manifest_file)
        @warn "it is not recommended to create an app/library without a preexisting manifest"
    end
    return ctx
end

function load_all_deps(ctx)
    env = ctx.env
    pkgs = if isdefined(Pkg.Operations, :load_all_deps_loadable)
        # 1.12+, avoids loading full workspace
        Pkg.Operations.load_all_deps_loadable(env)
    else
        Pkg.Operations.load_all_deps(env)
    end
    return pkgs
end

function source_path(ctx, pkg)
    Pkg.Operations.source_path(ctx.env.project_file, pkg)
end

const _STDLIBS = readdir(Sys.STDLIB)

# Hardcoded list of stdlibs in the default sysimage for each Julia version
function default_sysimage_stdlibs()
    if VERSION < v"1.11"
        # Julia 1.10
        return [
            Base.PkgId(Base.UUID("29816b5a-b9ab-546f-933c-edad1886dfa8"), "LibSSH2_jll"),
            Base.PkgId(Base.UUID("4536629a-c528-5b80-bd46-f80d51c5b363"), "OpenBLAS_jll"),
            Base.PkgId(Base.UUID("8e850ede-7688-5339-a07c-302acd2aaf8d"), "nghttp2_jll"),
            Base.PkgId(Base.UUID("9e88b42a-f829-5b0c-bbe9-9e923198166b"), "Serialization"),
            Base.PkgId(Base.UUID("e37daf67-58a4-590a-8e99-b0245dd2ffc5"), "LibGit2_jll"),
            Base.PkgId(Base.UUID("8f399da3-3557-5675-b5ff-fb832c97cbdb"), "Libdl"),
            Base.PkgId(Base.UUID("ea8e919c-243c-51af-8825-aaa63cd721ce"), "SHA"),
            Base.PkgId(Base.UUID("f43a241f-c20a-4ad4-852c-f6b1247861c6"), "Downloads"),
            Base.PkgId(Base.UUID("44cfe95a-1eb2-52ea-b672-e2afdf69b78f"), "Pkg"),
            Base.PkgId(Base.UUID("7b1f6079-737a-58dc-b8bc-7a2ca5c1b5ee"), "FileWatching"),
            Base.PkgId(Base.UUID("56f22d72-fd6d-98f1-02f0-08ddc0907c33"), "Artifacts"),
            Base.PkgId(Base.UUID("2a0f44e3-6c83-55bd-87e4-b1978d98bd5f"), "Base64"),
            Base.PkgId(Base.UUID("ade2ca70-3891-5945-98fb-dc099432e06a"), "Dates"),
            Base.PkgId(Base.UUID("b77e0a4c-d291-57a0-90e8-8db25a27a240"), "InteractiveUtils"),
            Base.PkgId(Base.UUID("8e850b90-86db-534c-a0d3-1478176c7d93"), "libblastrampoline_jll"),
            Base.PkgId(Base.UUID("d6f4376e-aef5-505a-96c1-9c027394607a"), "Markdown"),
            Base.PkgId(Base.UUID("3f19e933-33d8-53b3-aaab-bd5110c3b7a0"), "p7zip_jll"),
            Base.PkgId(Base.UUID("4ec0a83e-493e-50e2-b9ac-8f72acf5a8f5"), "Unicode"),
            Base.PkgId(Base.UUID("cf7118a7-6976-5b1a-9a39-7adc72f591a4"), "UUIDs"),
            Base.PkgId(Base.UUID("14a3606d-f60d-562e-9121-12d972cd8159"), "MozillaCACerts_jll"),
            Base.PkgId(Base.UUID("deac9b47-8bc7-5906-a0fe-35ac56dc84c0"), "LibCURL_jll"),
            Base.PkgId(Base.UUID("fa267f1f-6049-4f14-aa54-33bafae1ed76"), "TOML"),
            Base.PkgId(Base.UUID("8bf52ea8-c179-5cab-976a-9e18b702a9bc"), "CRC32c"),
            Base.PkgId(Base.UUID("56ddb016-857b-54e1-b83d-db4d58db5568"), "Logging"),
            Base.PkgId(Base.UUID("3fa0cd96-eef1-5676-8a61-b3b8758bbffb"), "REPL"),
            Base.PkgId(Base.UUID("c8ffd9c3-330d-5841-b78e-0817d7145fa1"), "MbedTLS_jll"),
            Base.PkgId(Base.UUID("b27032c2-a3e7-50c8-80cd-2d36dbcbfd21"), "LibCURL"),
            Base.PkgId(Base.UUID("ca575930-c2e3-43a9-ace4-1e988b2c1908"), "NetworkOptions"),
            Base.PkgId(Base.UUID("a4e569a6-e804-4fa4-b0f3-eef7a1d5b13e"), "Tar"),
            Base.PkgId(Base.UUID("76f85450-5226-5b5a-8eaa-529ad045b433"), "LibGit2"),
            Base.PkgId(Base.UUID("a63ad114-7e13-5084-954f-fe012c677804"), "Mmap"),
            Base.PkgId(Base.UUID("37e2e46d-f89d-539d-b4ee-838fcccc9c8e"), "LinearAlgebra"),
            Base.PkgId(Base.UUID("9a3f8284-a2c9-5f02-9a11-845980a1fd5c"), "Random"),
            Base.PkgId(Base.UUID("6462fe0b-24de-5631-8697-dd941f90decc"), "Sockets"),
            Base.PkgId(Base.UUID("9fa8497b-333b-5362-9e8d-4d0656e87820"), "Future"),
            Base.PkgId(Base.UUID("de0858da-6303-5e67-8744-51eddeeeb8d7"), "Printf"),
            Base.PkgId(Base.UUID("0dad84c5-d112-42e6-8d28-ef12dabb789f"), "ArgTools"),
        ]
    else
        # Julia 1.11, 1.12, 1.13+
        stdlibs = [
            Base.PkgId(Base.UUID("4536629a-c528-5b80-bd46-f80d51c5b363"), "OpenBLAS_jll"),
            Base.PkgId(Base.UUID("8f399da3-3557-5675-b5ff-fb832c97cbdb"), "Libdl"),
            Base.PkgId(Base.UUID("ea8e919c-243c-51af-8825-aaa63cd721ce"), "SHA"),
            Base.PkgId(Base.UUID("7b1f6079-737a-58dc-b8bc-7a2ca5c1b5ee"), "FileWatching"),
            Base.PkgId(Base.UUID("56f22d72-fd6d-98f1-02f0-08ddc0907c33"), "Artifacts"),
            Base.PkgId(Base.UUID("8e850b90-86db-534c-a0d3-1478176c7d93"), "libblastrampoline_jll"),
            Base.PkgId(Base.UUID("37e2e46d-f89d-539d-b4ee-838fcccc9c8e"), "LinearAlgebra"),
            Base.PkgId(Base.UUID("9a3f8284-a2c9-5f02-9a11-845980a1fd5c"), "Random"),
            Base.PkgId(Base.UUID("6462fe0b-24de-5631-8697-dd941f90decc"), "Sockets"),
        ]
        # In Julia 1.12 MbedTLS_jll is replaced by OpenSSL_jll, and JuliaSyntaxHighlighting is added
        if VERSION >= v"1.12-"
            push!(stdlibs, Base.PkgId(Base.UUID("ac6e5ff7-fb65-4e79-a425-ec3bc9c03011"), "JuliaSyntaxHighlighting"))
            push!(stdlibs, Base.PkgId(Base.UUID("458c3c95-2e84-50aa-8efc-19380b2a3a95"), "OpenSSL_jll"))
        else
            push!(stdlibs, Base.PkgId(Base.UUID("c8ffd9c3-330d-5841-b78e-0817d7145fa1"), "MbedTLS_jll"))
        end
        # Julia 1.13+ adds CompilerSupportLibraries_jll as a transitive dependency of OpenBLAS_jll
        if VERSION >= v"1.13-"
            push!(stdlibs, Base.PkgId(Base.UUID("e66e0078-7015-5450-92f7-15fbd957f2ae"), "CompilerSupportLibraries_jll"))
        end
        return stdlibs
    end
end

stdlibs_in_default_sysimage() = default_sysimage_stdlibs()

# TODO: Also check UUIDs for stdlibs, not only names<
function gather_stdlibs_project(ctx)
    @assert ctx.env.manifest !== nothing
    stdlib_names = String[pkg.name for (_, pkg) in ctx.env.manifest]
    filter!(pkg -> pkg in _STDLIBS, stdlib_names)
    return stdlib_names
end

function gather_dependency_entries(ctx; include_stdlibs::Bool=false)
    manifest = ctx.env.manifest
    manifest === nothing && return Pkg.Types.PackageEntry[]
    entries = Pkg.Types.PackageEntry[]
    for entry in values(manifest)
        include_stdlibs || entry.name in _STDLIBS && continue
        push!(entries, entry)
    end
    sort!(entries, by = entry -> something(entry.name, entry.uuid === nothing ? "" : string(entry.uuid)))
    return entries
end

function check_packages_in_project(ctx, packages)
    packages_in_project = collect(keys(ctx.env.project.deps))
    if ctx.env.pkg !== nothing
        push!(packages_in_project, ctx.env.pkg.name)
    end
    packages_not_in_project = setdiff(string.(packages), packages_in_project)
    if !isempty(packages_not_in_project)
        error("package(s) $(join(packages_not_in_project, ", ")) not in project")
    end
end

function package_ids_for_sysimage(ctx, packages; include_transitive_dependencies::Bool)
    frontier = Set{Base.PkgId}()
    for pkg in packages
        pkgid = if ctx.env.pkg !== nothing && pkg == ctx.env.pkg.name
            Base.PkgId(ctx.env.pkg.uuid, pkg)
        else
            Base.PkgId(ctx.env.project.deps[pkg], pkg)
        end
        push!(frontier, pkgid)
    end

    packages_sysimg = copy(frontier)
    include_transitive_dependencies || return packages_sysimg

    new_frontier = Set{Base.PkgId}()
    while !isempty(frontier)
        for pkgid in frontier
            deps = if ctx.env.pkg !== nothing && pkgid.uuid == ctx.env.pkg.uuid
                ctx.env.project.deps
            else
                ctx.env.manifest[pkgid.uuid].deps
            end
            for (name, uuid) in deps
                pkgid_dep = Base.PkgId(uuid, name)
                if !(pkgid_dep in packages_sysimg)
                    push!(packages_sysimg, pkgid_dep)
                    push!(new_frontier, pkgid_dep)
                end
            end
        end
        copy!(frontier, new_frontier)
        empty!(new_frontier)
    end
    return packages_sysimg
end


##############
# Misc utils #
##############

macro monitor_oom(ex)
    quote
        lowest_free_mem = Sys.free_memory()
        low_mem_seconds = 0
        mem_monitor = Timer(0, interval = 1) do t
            free_mem = Sys.free_memory()
            lowest_free_mem = min(lowest_free_mem, free_mem)
            # A build that runs short of memory slows down instead of failing, and a CI
            # timeout can kill it before the catch below runs, so warn while it runs.
            # On macOS free memory leaves out reclaimable caches, so it is always low there.
            low_mem = (Sys.islinux() || Sys.iswindows()) && free_mem < Sys.total_memory() ÷ 20
            low_mem_seconds = low_mem ? low_mem_seconds + 1 : 0
            if low_mem_seconds == 60
                @warn """
                Available system memory has stayed below 5% of the total for a minute during sysimage compilation.
                The build may be swapping, which can make it many times slower.
                Compiling for fewer CPU targets, or leaving large packages out of the sysimage, needs less memory.
                """
            end
        end
        try
            $(esc(ex))
        catch
            if lowest_free_mem < 512 * 1024 * 1024 # Less than 512 MB
                @warn """
                Free system memory dropped to $(Base.format_bytes(lowest_free_mem)) during sysimage compilation.
                If the reason the subprocess errored isn't clear, it may have been OOM-killed.
                """
            end
            rethrow()
        finally
            close(mem_monitor)
        end
    end
end

const WARNED_CPP_COMPILER = Ref{Bool}(false)

function get_compiler_cmd(; cplusplus::Bool=false)
    cc = get(ENV, "JULIA_CC", nothing)
    path = nothing
    if cc !== nothing
        compiler_cmd = Cmd(Base.shell_split(cc))
        path = nothing
    else
        @static if Sys.iswindows()
            path = joinpath(LazyArtifacts.artifact"mingw-w64", "extracted_files", (Int==Int64 ? "mingw64" : "mingw32"), "bin", cplusplus ? "g++.exe" : "gcc.exe")
            compiler_cmd = `$path`
        else
            compilers_cpp = ("g++", "clang++")
            compilers_c = ("gcc", "clang")
            found_compiler = false
            if cplusplus
                for compiler in compilers_cpp
                    if Sys.which(compiler) !== nothing
                        compiler_cmd = `$compiler`
                        found_compiler = true
                        break
                    end
                end
            end
            if !found_compiler
                for compiler in compilers_c
                    if Sys.which(compiler) !== nothing
                        compiler_cmd = `$compiler`
                        found_compiler = true
                        if cplusplus && !WARNED_CPP_COMPILER[]
                            @warn "could not find a c++ compiler (g++ or clang++), falling back to $compiler, this might cause link errors"
                            WARNED_CPP_COMPILER[] = true
                        end
                        break
                    end
                end
            end
            found_compiler || error("could not find a compiler, looked for ",
                join(((cplusplus ? compilers_cpp : ())..., compilers_c...), ", ", " and "))
        end
    end
    if path !== nothing
        compiler_cmd = addenv(compiler_cmd, "PATH" => string(ENV["PATH"], ";", dirname(path)))
    end
    return compiler_cmd
end

function run_compiler(cmd::Cmd; cplusplus::Bool=false)
    compiler_cmd = get_compiler_cmd(; cplusplus)
    full_cmd = `$compiler_cmd $cmd`
    @debug "running $full_cmd"
    run(full_cmd)
end

function get_julia_cmd()
    julia_path = joinpath(Sys.BINDIR, Base.julia_exename())
    color = Base.have_color === nothing ? "auto" : Base.have_color ? "yes" : "no"
    `$julia_path --color=$color --startup-file=no --pkgimages=no`
end

supports_sysimage_compression() = hasfield(typeof(Base.JLOptions()), :compress_sysimage)

# Windows fails to load DLLs of 2 GiB or more with the cryptic error
# "%1 is not a valid Win32 application".
const WINDOWS_DLL_SIZE_LIMIT = 2^31
function warn_if_sysimage_too_big(sysimage_path::String)
    Sys.iswindows() || return
    sysimage_size = filesize(sysimage_path)
    sysimage_size < WINDOWS_DLL_SIZE_LIMIT && return
    size_gib = round(sysimage_size / 2^30; digits=2)
    compress_hint = supports_sysimage_compression() ? " passing `compress_sysimage=true`," : ""
    @warn "The generated sysimage is $size_gib GiB, which is over the 2 GiB limit for " *
          "loading DLLs on Windows, so it will likely fail to load. Consider$compress_hint " *
          "including fewer packages in the sysimage, or using `filter_stdlibs=true`."
    return
end


function rewrite_sysimg_jl_only_needed_stdlibs()
    sysimg_source_path = Base.find_source_file("sysimg.jl")
    sysimg_content = read(sysimg_source_path, String)
    # replaces the hardcoded list of stdlibs in sysimg.jl with an empty list
    # TODO: Use the mechanism in https://github.com/JuliaLang/PackageCompiler.jl/pull/997
    return replace(sysimg_content, r"stdlibs = \[(.*?)\]"s => "stdlibs = []")
end

# Julia normally drops the inferred code of compiled methods from a sysimage. The final
# sysimage build then has to infer all of Base again, so keep that code in the base sysimage.
function keep_inferred_code_source()
    try
        cglobal(:jl_set_type_infer_preserve_ir)
    catch
        return ""
    end
    return "ccall(:jl_set_type_infer_preserve_ir, Cvoid, (Int8,), 1)\n"
end

fresh_base_sysimage_source() = keep_inferred_code_source() *
    rewrite_sysimg_jl_only_needed_stdlibs() * "\nempty!(Base.atexit_hooks)\n"

# bump when the base sysimage build changes in ways the cache key does not capture
const BASE_SYSIMAGE_CACHE_VERSION = 1

# edits to the Julia sources in a checkout are not reflected in the default sysimage
# until the next `make`, so its hash alone would let them reuse a stale cache entry
function julia_base_sources_mtime()
    base_dir = dirname(Base.find_source_file("sysimg.jl"))
    newest = 0.0
    for (root, _, files) in walkdir(base_dir), file in files
        newest = max(newest, mtime(joinpath(root, file)))
    end
    return newest
end

# hashing the default sysimage takes over a second, so remember the hash for a given
# path, size and modification time
function file_sha256(path::String)
    st = stat(path)
    key = bytes2hex(sha256(join([path, string(st.size), string(st.mtime)], '\0')))[1:16]
    hash_file = joinpath(get_scratch!(@__MODULE__, "file_hashes"), key)
    # another process may be replacing the file, and a cache miss is only slower
    hash = try
        isfile(hash_file) ? read(hash_file, String) : ""
    catch e
        e isa Base.IOError || rethrow()
        ""
    end
    occursin(r"^[0-9a-f]{64}$", hash) && return hash
    hash = bytes2hex(open(sha256, path))
    tmp = tempname(dirname(hash_file))
    write(tmp, hash)
    try
        mv(tmp, hash_file; force=true)
    catch e
        e isa Base.IOError || rethrow()
        rm(tmp; force=true)
    end
    return hash
end

function base_sysimage_cache_path(; cpu_target::String, sysimage_build_args::Cmd,
                                  sysimage_source::String)
    get(ENV, "PACKAGECOMPILER_CACHE_BASE_SYSIMAGE", "") in ("0", "false") && return nothing
    # hash the content of the default sysimage (rather than e.g. the Julia version and
    # commit, which cannot distinguish different builds of the same Julia)
    default_sysimage = joinpath(julia_private_libdir(), "sys." * Libdl.dlext)
    isfile(default_sysimage) || (default_sysimage = unsafe_string(Base.JLOptions().image_file))
    key = bytes2hex(sha256(join([string(BASE_SYSIMAGE_CACHE_VERSION),
                                 file_sha256(default_sysimage),
                                 bytes2hex(sha256(sysimage_source)),
                                 string(julia_base_sources_mtime()),
                                 cpu_target, sysimage_build_args.exec...], '\0')))[1:16]
    return joinpath(get_scratch!(@__MODULE__, "base_sysimages"), key * "." * Libdl.dlext)
end

function prune_base_sysimage_cache(cache_dir::String, keep::String; max_age::Real=7*24*60*60 #= 1 week =#)
    cutoff = time() - max_age
    for name in readdir(cache_dir)
        path = joinpath(cache_dir, name)
        try
            path != keep && mtime(path) < cutoff && rm(path; recursive=true, force=true)
        catch e
            e isa Base.IOError || rethrow()
        end
    end
end

@timeit TO "base sysimage" function create_fresh_base_sysimage(; cpu_target::String, sysimage_build_args::Cmd)
    sysimg_source_path = Base.find_source_file("sysimg.jl")
    base_dir = dirname(sysimg_source_path)

    # we can't strip the IR from the base sysimg, so we filter out this flag
    # also presumably `--compile=all` and maybe a few others we missed here...
    sysimage_build_args_strs = map(p -> "$(p...)", values(sysimage_build_args))
    filter!(p -> !contains(p, "--compile") && p ∉ ("--strip-ir", "--strip-metadata"), sysimage_build_args_strs)
    sysimage_build_args = Cmd(sysimage_build_args_strs)

    new_sysimage_content = fresh_base_sysimage_source()
    cache_path = base_sysimage_cache_path(; cpu_target, sysimage_build_args,
                                          sysimage_source=new_sysimage_content)

    cache_path === nothing && return build_or_reuse_base_sysimage(nothing, base_dir,
        new_sysimage_content; cpu_target, sysimage_build_args)
    # A published cache entry must never change: other processes keep starting children
    # with `--sysimage=cache_path`, and a child that loads a different build rejects the
    # package caches compiled against the first one. So one process builds the entry and
    # concurrent callers wait for it.
    build() = build_or_reuse_base_sysimage(cache_path, base_dir, new_sysimage_content;
                                           cpu_target, sysimage_build_args)
    pidfile = cache_path * ".pidfile"
    result = trymkpidlock(build, pidfile; stale_age=60)
    result === false || return result
    @info "PackageCompiler: waiting for another process to build the base sysimage at $cache_path"
    return mkpidlock(build, pidfile; stale_age=60)
end

function build_or_reuse_base_sysimage(cache_path::Union{Nothing, String}, base_dir::String,
                                      new_sysimage_content::String;
                                      cpu_target::String, sysimage_build_args::Cmd)
    if cache_path !== nothing && filesize(cache_path) > 0
        # mark as recently used for pruning
        try
            touch(cache_path)
        catch e
            (e isa Base.IOError && e.code == Base.UV_EBUSY) || rethrow()
        end
        @debug "reusing cached base sysimage at $cache_path"
        return cache_path
    end

    # when caching, build in a directory next to the cached file so publishing it is a rename
    tmp = cache_path === nothing ? mktempdir() : mktempdir(dirname(cache_path))
    tmp_corecompiler_o = joinpath(tmp, "corecompiler-o.a")
    tmp_corecompiler_sl = joinpath(tmp, "corecompiler." * Libdl.dlext)
    tmp_sys_o = joinpath(tmp, "sys-o.a")
    # This naming convention (`sys-o.a`) is necessary to make the sysimage
    # work on macOS.
    # Bug report: https://github.com/JuliaLang/PackageCompiler.jl/issues/738
    # PR: https://github.com/JuliaLang/PackageCompiler.jl/pull/930
    tmp_sys_sl = joinpath(tmp, "sys." * Libdl.dlext)

    @static if VERSION >= v"1.12.0-DEV.1617"
        compiler_source_path = joinpath(base_dir, "Base_compiler.jl")
        buildroot = ""
        # Use realpath to handle symlinked directories (common in local Julia builds)
        dataroot = relpath(realpath(joinpath(Sys.BINDIR, Base.DATAROOTDIR)), realpath(base_dir)) * "/"
        compiler_args = `--buildroot $buildroot --dataroot $dataroot` # build path
    else
        compiler_source_path = joinpath(base_dir, "compiler", "compiler.jl")
        compiler_args = ``
    end

    try
        cd(base_dir) do
            spinner = TerminalSpinners.Spinner(msg = "PackageCompiler: creating compiler sysimage (incremental=false)")
            TerminalSpinners.@spin spinner begin
                # Create corecompiler object file
                cmd = `$(get_julia_cmd()) --cpu-target $cpu_target
                    --output-o $tmp_corecompiler_o $sysimage_build_args --threads=1
                    $compiler_source_path $compiler_args`
                @debug "running $cmd"

                @timeit TO "corecompiler --output-o" @monitor_oom read(cmd)

                # Create shared library from object file
                create_sysimg_from_object_file(String[tmp_corecompiler_o],
                                        tmp_corecompiler_sl;
                                        version=nothing,
                                        soname=nothing,
                                        compat_level="major")
            end

            spinner = TerminalSpinners.Spinner(msg = "PackageCompiler: compiling fresh sysimage (incremental=false)")
            TerminalSpinners.@spin spinner begin
                # Use the compiler sysimage to create sys.ji
                new_sysimage_source_path = joinpath(tmp, "sysimage_packagecompiler_$(uuid1()).jl")
                write(new_sysimage_source_path, new_sysimage_content)
                try
                    cmd = `$(get_julia_cmd()) --cpu-target $cpu_target
                        --sysimage=$tmp_corecompiler_sl
                        $sysimage_build_args --threads=1 --output-o=$tmp_sys_o
                        $new_sysimage_source_path $compiler_args`
                    @debug "running $cmd"

                    @timeit TO "base sysimage --output-o" @monitor_oom read(cmd)

                    create_sysimg_from_object_file(String[tmp_sys_o],
                                            tmp_sys_sl;
                                            version=nothing,
                                            soname=nothing,
                                            compat_level="major")

                finally
                    rm(new_sysimage_source_path; force=true)
                    rm(tmp_corecompiler_o; force=true)
                    rm(tmp_corecompiler_sl; force=true)
                    rm(tmp_sys_o; force=true)
                end
            end
        end
    catch
        # Don't leave a failed build behind in the cache.
        cache_path === nothing || rm(tmp; recursive=true, force=true)
        rethrow()
    end

    cache_path === nothing && return tmp_sys_sl

    try
        mv(tmp_sys_sl, cache_path; force=true)
    catch e
        (e isa Base.IOError && e.code == Base.UV_EBUSY) || rethrow()
        return tmp_sys_sl
    end
    rm(tmp; recursive=true, force=true)
    prune_base_sysimage_cache(dirname(cache_path), cache_path)
    return cache_path
end

@timeit TO "precompile packages" function ensurecompiled(project, packages, sysimage)
    length(packages) == 0 && return
    # Since Julia 1.11 Pkg is not in the sysimage, so under `--pkgimages=no`
    # `Pkg.precompile()` has to JIT-compile all of Pkg (tens of seconds).
    # Base.Precompilation is in the sysimage and does the actual work anyway.
    # On Julia 1.11 `precompilepkgs` requires FileWatching to be loaded (for the
    # pidlock), otherwise it silently compiles nothing (#1134).
    # Both functions throw when none of the listed packages is outside the sysimage.
    using_mod, precompile = isdefined(Base, :Precompilation) ?
        ("FileWatching", "Base.Precompilation.precompilepkgs") : ("Pkg", "Pkg.precompile")
    code = """
        using $using_mod
        pkgs = filter(p -> (id = Base.identify_package(p)) === nothing || !Base.in_sysimage(id),
                      $(repr(String.(packages))))
        isempty(pkgs) || $precompile(pkgs)
        """
    cmd = `$(get_julia_cmd()) --sysimage=$sysimage -e $code`
    splitter = Sys.iswindows() ? ';' : ':'
    @debug "ensurecompiled: running $cmd" JULIA_LOAD_PATH = "$project$(splitter)@stdlib"
    cmd = addenv(cmd, "JULIA_LOAD_PATH" => "$project$(splitter)@stdlib", "JULIA_PROJECT" => nothing)
    run(cmd)
    return
end

@timeit TO "run precompile script" function run_precompilation_script(project::String, sysimg::String, precompile_file::Union{String, Nothing}, precompile_dir::String)
    tracefile, io = mktemp(precompile_dir; cleanup=false)
    close(io)
    arg = precompile_file === nothing ? `-e ''` : `$precompile_file`
    cmd = `$(get_julia_cmd()) --sysimage=$(sysimg) --trace-compile=$tracefile $arg`
    # --project is not propagated well with Distributed, so use environment
    splitter = Sys.iswindows() ? ';' : ':'
    @debug "run_precompilation_script: running $cmd" JULIA_LOAD_PATH = "$project$(splitter)@stdlib"
    cmd = addenv(cmd, "JULIA_LOAD_PATH" => "$project$(splitter)@stdlib", "JULIA_PROJECT" => nothing)
    precompile_file === nothing || @info "PackageCompiler: Executing $(abspath(precompile_file)) => $(tracefile)"
    run(cmd)  # `Run` this command so that we'll display stdout from the user's script.
    precompile_file === nothing || @info "PackageCompiler: Done"
    return tracefile
end

# `t_end === nothing` means the process is still running. `peak` is the peak memory of the
# whole process, when known.
function print_output_o_steps(steps_file::String, t_start::Float64, t_end::Union{Nothing, Float64},
                              peak::Union{Nothing, UInt64}=nothing)
    names = ["startup"]
    times = [t_start]
    last_rss = nothing
    if isfile(steps_file)
        for line in eachline(steps_file)
            name, t, rss = split(line, '\t')
            push!(names, name)
            push!(times, parse(Float64, t))
            last_rss = parse(UInt64, rss)
        end
    end
    push!(times, something(t_end, time()))
    steps = [@sprintf("%s %.1fs", names[i], times[i+1] - times[i]) for i in eachindex(names)]
    t_end === nothing && (steps[end] *= " (still running)")
    println("PackageCompiler: --output-o process steps: ", join(steps, ", "))
    if last_rss !== nothing
        mem = "$(Base.format_bytes(last_rss)) before $(names[end])"
        peak === nothing || (mem *= ", $(Base.format_bytes(peak)) in total")
        println("PackageCompiler: --output-o process peak memory: ", mem)
    end
end

# The largest peak memory of any child process this process has waited for, or `nothing`
# where that is not available.
function children_maxrss()
    (Sys.iswindows() || Sys.WORD_SIZE != 64) && return nothing
    # `struct rusage` is 144 bytes on 64-bit Linux and macOS, with `ru_maxrss` at byte 32.
    usage = zeros(Int64, 18)
    ccall(:getrusage, Cint, (Cint, Ptr{Int64}), -1 #= RUSAGE_CHILDREN =#, usage) == 0 || return nothing
    # Linux reports kilobytes and macOS bytes.
    return UInt64(usage[5]) * (Sys.isapple() ? 1 : 1024)
end

# Julia 1.13 writes a sysimage by inferring code for every method in it, but then throws
# that code away and infers it all again to emit it. Doing that inference in the build
# script instead, while the compiler keeps inferred code, means it happens once.
# Julia 1.14 keeps the code itself.
function infer_once_code()
    VERSION.major == 1 && VERSION.minor == 13 || return "", ""
    try
        cglobal(:jl_set_type_infer_preserve_ir)
    catch
        return "", ""
    end
    isdefined(Base.Compiler, :infer_all_method_defs!) &&
        isdefined(Base.Compiler, :collect_all_method_defs) || return "", ""
    start = "ccall(:jl_set_type_infer_preserve_ir, Cvoid, (Int8,), 1)\n"
    stop = """
        let C = Base.Compiler
            C.infer_all_method_defs!(false, C.collect_all_method_defs(nothing, nothing),
                                     Base.get_world_counter(), Any[])
        end
        ccall(:jl_set_type_infer_preserve_ir, Cvoid, (Int8,), 0)
        """
    return start, stop
end

@timeit TO "create object file" function create_sysimg_object_file(object_file::String,
                            packages::Vector{String},
                            packages_sysimg::Set{Base.PkgId};
                            project::String,
                            base_sysimage::String,
                            precompile_execution_file::Vector{String},
                            precompile_statements_file::Vector{String},
                            cpu_target::String,
                            script::Union{Nothing, String},
                            sysimage_build_args::Cmd,
                            extra_precompiles::String,
                            incremental::Bool,
                            import_into_main::Bool,
                            show_timing::Bool=false)
    julia_code_buffer = IOBuffer()
    # The build process prints each step as it starts and logs its time to a file,
    # so a build that is killed still shows how far it got.
    steps_file = show_timing ? tempname() : nothing
    mark_step(name) = steps_file === nothing ? "" : """
        let io = open($(repr(steps_file)), "a"); println(io, $(repr(name)), '\t', time(), '\t', Sys.maxrss()); close(io); end
        println(stderr, "PackageCompiler: ", $(repr(name)))
        """
    infer_once_start, infer_once_stop = infer_once_code()
    print(julia_code_buffer, infer_once_start)
    # include all packages into the sysimg
    print(julia_code_buffer, """
        Base.reinit_stdio()
        """, mark_step("loading packages"), """
        @eval Sys BINDIR = ccall(:jl_get_julia_bindir, Any, ())::String
        @eval Sys STDLIB = $(repr(abspath(Sys.BINDIR, "../share/julia/stdlib", string('v', VERSION.major, '.', VERSION.minor))))
        # Only allow loading packages from the current project and stdlibs.
        # `@stdlib` is required to resolve extensions of stdlib packages
        # (which exist e.g. in julia distributions with vendored stdlibs).
        copy!(LOAD_PATH, [$(repr(project)), "@stdlib"])
        Base.init_depot_path()
        """)

    for pkg in packages_sysimg
        print(julia_code_buffer, """
            Base.require(Base.PkgId(Base.UUID("$(string(pkg.uuid))"), $(repr(pkg.name))))
            """)
    end

    # Handle precompilation
    precompile_files = String[]
    @debug "running precompilation execution script..."
    precompile_dir = mktempdir(; prefix="jl_packagecompiler_", cleanup=false)
    for file in (isempty(precompile_execution_file) ? (nothing,) : precompile_execution_file)
        tracefile = run_precompilation_script(project, base_sysimage, file, precompile_dir)
        push!(precompile_files, tracefile)
    end
    append!(precompile_files, abspath.(precompile_statements_file))
    precompile_code = """
        # This @eval prevents symbols from being put into Main
        @eval Module() begin
            using Base.Meta
            PrecompileStagingArea = Module()

            precompile_files = String[
                $(join(map(repr, precompile_files), "\n" * " " ^ 8))
            ]
            for file in precompile_files, statement in eachline(file)
                # println(statement)
                # This is taken from https://github.com/JuliaLang/julia/blob/2c9e051c460dd9700e6814c8e49cc1f119ed8b41/contrib/generate_precompile.jl#L375-L393
                ps = try
                    Meta.parse(statement)
                catch
                    # guard against precompile statements that are not valid Julia syntax
                    continue
                end
                isexpr(ps, :call) || continue
                popfirst!(ps.args) # precompile(...)
                ps.head = :tuple
                # println(ps)
                local ps
                while true
                    try
                        ps = Core.eval(PrecompileStagingArea, ps)
                        break
                    catch e
                        if e isa UndefVarError
                            dep = string(e.var)
                            mods = filter(p -> p.first.name == dep, Base.loaded_modules)
                            if length(mods) != 1
                                @debug "zero or multiple modules loaded with name \$dep"
                                @goto skip_precompile
                            else
                                _, mod = only(mods)
                                @debug "importing \$dep into PrecompileStagingArea"
                                Base.eval(PrecompileStagingArea, :(\$(Symbol(dep)) = \$(mod)))
                            end
                        else
                            # See julia issue #28808
                            @debug "failed to execute \$statement: \$e"
                            @goto skip_precompile
                        end
                    end
                end
                precompile(ps...)
                @label skip_precompile
            end

            @eval PrecompileStagingArea begin
                $extra_precompiles
            end
        end # module
        """

    # Make packages available in Main. It is unclear if this is the right thing to do.
    if import_into_main
        for pkg in packages
            print(julia_code_buffer, """
                if isdefined(Main, Symbol("$pkg"))
                    @warn(
                        "Skipping the import of $pkg into Main. A package with this name has " *
                        "already been imported. You can disable importing packages into Main " *
                        "by setting the `import_into_main` flag to `false`. " *
                        "Ref: https://github.com/JuliaLang/PackageCompiler.jl/issues/768"
                    )
                else
                    import $pkg
                end
            """)
        end
    end

    print(julia_code_buffer, mark_step("running precompile statements"), precompile_code)

    if script !== nothing
        print(julia_code_buffer, mark_step("running script"), """
        include($(repr(abspath(script))))
        """)
    end

    print(julia_code_buffer, """
        empty!(Core.ARGS)
        empty!(Base.ARGS)
        empty!(LOAD_PATH)
        empty!(DEPOT_PATH)
        empty!(Base.TOML_CACHE.d)
        Base.TOML.reinit!(Base.TOML_CACHE.p, "")
        @eval Sys begin
            BINDIR = ""
            STDLIB = ""
        end
        """)
    if "--strip-metadata" in sysimage_build_args
        print(julia_code_buffer, """
            empty!(Base._included_files)
            empty!(Base.pkgorigins)
            empty!(Base.Docs.keywords)
            """)
    end
    isempty(infer_once_stop) || print(julia_code_buffer, mark_step("inferring all methods"), infer_once_stop)
    print(julia_code_buffer, mark_step("generating code and writing the sysimage"))

    julia_code = String(take!(julia_code_buffer))
    outputo_file = tempname()
    @debug "writing precompile staging code to $outputo_file"
    write(outputo_file, julia_code)
    # Read the input via stdin to avoid hitting the maximum command line limit

    # Make sure, that the final system image is built single-threaded and
    # override any values set by "-t", "--threads" in `sysimage_build_args`
    # or provided via JULIA_NUM_THREADS.
    # This is needed until the underlying bug is fixed (see https://github.com/JuliaLang/PackageCompiler.jl/issues/963 and especially
    # https://github.com/JuliaLang/PackageCompiler.jl/issues/990 containing a `git bisect` to the commit introducing the problem)
    cmd = `$(get_julia_cmd()) --cpu-target=$cpu_target $sysimage_build_args
        --sysimage=$base_sysimage --project=$project --output-o=$(object_file)
        --threads=1 $outputo_file`
    @debug "running $cmd"

    non = incremental ? "" : "non"
    spinner = TerminalSpinners.Spinner(msg = "PackageCompiler: compiling $(non)incremental system image")
    if steps_file === nothing
        @timeit TO "compile --output-o" @monitor_oom TerminalSpinners.@spin spinner run(cmd)
    else
        t_start = time()
        maxrss_before = children_maxrss()
        OUTPUT_O_STEPS[] = (steps_file, t_start)
        try
            @timeit TO "compile --output-o" @monitor_oom TerminalSpinners.@spin spinner run(cmd)
        finally
            OUTPUT_O_STEPS[] = nothing
            # Only a new maximum can be attributed to this process.
            maxrss_after = children_maxrss()
            peak = something(maxrss_after, 0) > something(maxrss_before, typemax(UInt64)) ? maxrss_after : nothing
            print_output_o_steps(steps_file, t_start, time(), peak)
            rm(steps_file; force=true)
        end
    end
    # Kept when the build fails, so the staging code can be inspected.
    rm(outputo_file; force=true)
    return
end

"""
    create_sysimage(packages::Vector{String}; kwargs...)

Create a system image that includes the package(s) in `packages` (given as a
string or vector). If the `packages` argument is not passed, all packages in the
project will be put into the sysimage.

An attempt to automatically find a compiler will be done but can also be given
explicitly by setting the environment variable `JULIA_CC` to a path to a
compiler (can also include extra arguments to the compiler, like `-g`).

### Keyword arguments:

- `sysimage_path::String`: The path to where the resulting sysimage should be saved.

- `project::String`: The project directory that should be active when the sysimage is created,
  defaults to the currently active project.

- `precompile_execution_file::Union{String, Vector{String}}`: A file or list of
  files that contain code from which precompilation statements should be recorded.

- `precompile_statements_file::Union{String, Vector{String}}`: A file or list of
  files that contain precompilation statements that should be included in the sysimage.

- `incremental::Bool`: If `true`, build the new sysimage on top of the sysimage
  of the current process otherwise build a new sysimage from scratch. Defaults to `true`.

- `filter_stdlibs::Bool`: If `true`, only include stdlibs that are in the project file.
  Defaults to `false`, only set to `true` if you know the potential pitfalls.

- `include_transitive_dependencies::Bool`: If `true`, explicitly put all
   transitive dependencies into the sysimage. This only makes a difference if some
   packages do not load all their dependencies when themselves are loaded. Defaults to `true`.

- `import_into_main::Bool`: If `true`, import all packages from `packages` into `Main`.
  This allows calling `using .Package` without the Project.toml the sysimage was built with.

### Advanced keyword arguments

- `base_sysimage::Union{Nothing, String}`: If a `String`, names an existing sysimage upon which to build
   the new sysimage incrementally, instead of the sysimage of the current process. Defaults to `nothing`.
   Keyword argument `incremental` must be `true` if `base_sysimage` is not `nothing`.

- `cpu_target::String`: The value to use for `JULIA_CPU_TARGET` when building the system image. Defaults
  to `native`, which gives a sysimage that only runs on CPUs with the same features as the machine that
  built it. On Julia 1.13+, pass `"sysimage"` to compile for the same targets as the base sysimage, so the
  new sysimage runs wherever the base one does. This compiles code once per target, so the build can take
  several times as long and more than twice the memory.

- `script::String`: Path to a file that gets executed in the `--output-o` process.

- `sysimage_build_args::Cmd`: A set of command line options that is used in the Julia process building the sysimage,
  for example `-O1 --check-bounds=yes`.

- `compress_sysimage::Bool`: If `true`, compress the sysimage data at the expense
  of slightly increased load time. This is particularly useful on Windows where sysimages of
  2 GiB or more fail to load. Requires Julia v1.13 or later. Defaults to `false`.

- `show_timing::Bool`: If `true`, print a report of the time spent in each build step. Defaults to `false`.
"""
function create_sysimage(packages::Union{Nothing, String, Symbol, Vector{String}, Vector{Symbol}}=nothing;
                         show_timing::Bool=false, kwargs...)
    with_timing(show_timing) do
        _create_sysimage(packages; show_timing, kwargs...)
    end
end

function _create_sysimage(packages::Union{Nothing, String, Symbol, Vector{String}, Vector{Symbol}}=nothing;
                         sysimage_path::String,
                         project::String=dirname(active_project()),
                         precompile_execution_file::Union{String, Vector{String}}=String[],
                         precompile_statements_file::Union{String, Vector{String}}=String[],
                         incremental::Bool=true,
                         filter_stdlibs::Bool=false,
                         cpu_target::String=NATIVE_CPU_TARGET,
                         script::Union{Nothing, String}=nothing,
                         sysimage_build_args::Cmd=``,
                         compress_sysimage::Bool=false,
                         include_transitive_dependencies::Bool=true,
                         show_timing::Bool=false,
                         # Internal args
                         base_sysimage::Union{Nothing, String}=nothing,
                         julia_init_c_file=nothing,
                         julia_init_h_file=nothing,
                         version=nothing,
                         soname=nothing,
                         compat_level::String="major",
                         extra_precompiles::String = "",
                         import_into_main::Bool=true,
                         instantiate::Bool=true,
                         )
    # We call this at the very beginning to make sure that the user has a compiler available. Therefore, if no compiler
    # is found, we throw an error immediately, instead of making the user wait a while before the error is thrown.
    @timeit TO "find C compiler" get_compiler_cmd()

    if isdir(sysimage_path)
        error("The provided sysimage_path is a directory: $(sysimage_path). Please specify a full path including the sysimage filename.")
    end

    if filter_stdlibs && incremental
        error("must use `incremental=false` to use `filter_stdlibs=true`")
    end

    if compress_sysimage
        if !supports_sysimage_compression()
            error("`compress_sysimage=true` requires Julia v1.13 or later")
        end
        sysimage_build_args = `$sysimage_build_args --compress-sysimage=yes`
    end

    ctx = create_pkg_context(project)

    if packages === nothing
        packages = collect(keys(ctx.env.project.deps))
        if ctx.env.pkg !== nothing
            push!(packages, ctx.env.pkg.name)
        end
    end

    packages = string.(vcat(packages))
    precompile_execution_file  = vcat(precompile_execution_file)
    precompile_statements_file = vcat(precompile_statements_file)

    check_packages_in_project(ctx, packages)

    # Instantiate the project

    if instantiate
        @debug "instantiating project at $(repr(project))"
        @timeit TO "pkg instantiate" Pkg.instantiate(ctx, verbose=true, allow_autoprecomp = false)
    end

    cpu_target = expand_sysimage_cpu_target(cpu_target,
        something(base_sysimage, unsafe_string(Base.JLOptions().image_file)))

    if !incremental
        if base_sysimage !== nothing
            error("cannot specify `base_sysimage` when `incremental=false`")
        end
        base_sysimage = create_fresh_base_sysimage(; cpu_target, sysimage_build_args)
    else
        base_sysimage = something(base_sysimage, unsafe_string(Base.JLOptions().image_file))
    end

    ensurecompiled(project, packages, base_sysimage)

    # Requested packages must always be loaded into the sysimage. The option only
    # controls whether their dependency graph is loaded explicitly as well.
    packages_sysimg = package_ids_for_sysimage(ctx, packages; include_transitive_dependencies)

    # Add stdlibs to packages_sysimg when building from fresh base sysimage
    if !incremental && !filter_stdlibs
        union!(packages_sysimg, stdlibs_in_default_sysimage())
    end

    # Create the sysimage
    object_file = tempname() * "-o.a"
    # This naming convention (`-o.a`) is necessary to make the sysimage
    # work on macOS.
    # Bug report: https://github.com/JuliaLang/PackageCompiler.jl/issues/738
    # PR: https://github.com/JuliaLang/PackageCompiler.jl/pull/930
    object_files = [object_file]
    try
        create_sysimg_object_file(object_file, packages, packages_sysimg;
                                project,
                                base_sysimage,
                                precompile_execution_file,
                                precompile_statements_file,
                                cpu_target,
                                script,
                                sysimage_build_args,
                                extra_precompiles,
                                incremental,
                                import_into_main,
                                show_timing)
        if julia_init_c_file !== nothing
            if julia_init_c_file isa String
                julia_init_c_file = [julia_init_c_file]
            end
            mktempdir() do include_dir
                if julia_init_h_file !== nothing
                    if julia_init_h_file isa String
                        julia_init_h_file = [julia_init_h_file]
                    end
                    for f in julia_init_h_file
                        cp(f, joinpath(include_dir, basename(f)))
                    end
                end
                for f in julia_init_c_file
                    filename = compile_c_init_julia(f, basename(sysimage_path), include_dir)
                    push!(object_files, filename)
                end
            end
        end
        # Plain lines, because a redrawn spinner line would garble the linker's warnings
        spinner = TerminalSpinners.Spinner(msg = "PackageCompiler: linking system image", enabled = false)
        TerminalSpinners.@spin spinner create_sysimg_from_object_file(object_files,
                                    sysimage_path;
                                    compat_level,
                                    version,
                                    soname)
    finally
        foreach(object_files) do file
            rm(file; force=true)
        end
    end

    @timeit TO "install_name_tool" if Sys.isapple()
        cd(dirname(abspath(sysimage_path))) do
            sysimage_file = basename(sysimage_path)
            cmd = `install_name_tool -id @rpath/$(sysimage_file) $sysimage_file`
            @debug "running $cmd"
            run(cmd)
        end
    end

    warn_if_sysimage_too_big(sysimage_path)

    return nothing
end

@timeit TO "link sysimage" function create_sysimg_from_object_file(object_files::Vector{String},
                                        sysimage_path::String;
                                        version,
                                        compat_level::String,
                                        soname::Union{Nothing, String})

    if soname === nothing && (Sys.isunix() && !Sys.isapple())
        soname = basename(sysimage_path)
    end
    mkpath(dirname(sysimage_path))
    # Prevent compiler from stripping all symbols from the shared lib.
    o_file_flags = Sys.isapple() ? `-Wl,-all_load $object_files` : `-Wl,--whole-archive $object_files -Wl,--no-whole-archive`
    extra = get_extra_linker_flags(version, compat_level, soname)
    cmd = `$(bitflag()) $(march()) -shared -L$(julia_libdir()) -L$(julia_private_libdir()) -o $sysimage_path $o_file_flags $(Base.shell_split(ldlibs())) $extra`
    run_compiler(cmd; cplusplus=true)
    return nothing
end

function get_extra_linker_flags(version, compat_level, soname)
    current_ver_arg = ``
    compat_ver_arg = ``

    if version !== nothing
        compat_version = get_compat_version(version, compat_level)
        current_ver_arg = `-current_version $version`
        compat_ver_arg = `-compatibility_version $compat_version`
    end

    soname_arg = soname === nothing ? `` : `-Wl,-soname,$soname`
    rpath_args = rpath_sysimage()

    extra = Sys.iswindows() ? (VERSION >= v"1.11" ? `-Wl,--export-all-symbols` : ``) :
            Sys.isapple() ? `-fPIC $compat_ver_arg $current_ver_arg $rpath_args` :
            Sys.isunix() ? `-fPIC $soname_arg $rpath_args` :
                error("unknown machine type, not windows, macOS not UNIX")

    return extra
end

function compile_c_init_julia(julia_init_c_file::String, sysimage_name::String, include_dir::String)
    @debug "Compiling $julia_init_c_file"
    flags = Base.shell_split(cflags())

    o_init_file = tempname() * ".o"
    cmd = `-c -I$include_dir -DJULIAC_PROGRAM_LIBNAME=$(repr(sysimage_name)) $TLS_SYNTAX $(bitflag()) $flags $(march()) -o $o_init_file $julia_init_c_file`
    try
        run_compiler(cmd)
    catch
        rm(o_init_file; force=true)
        rethrow()
    end
    return o_init_file
end


function try_rm_dir(dest_dir; force)
    if isdir(dest_dir)
        if !force
            error("directory $(repr(dest_dir)) already exists, use `force=true` to overwrite (will completely",
                " remove the directory)")
        end
        rm(dest_dir; force=true, recursive=true)
    end
end


#######
# App #
#######


"""
    create_app(package_dir::String, compiled_app::String; kwargs...)

Compile an app with the source in `package_dir` to the folder `compiled_app`.
The folder `package_dir` needs to contain a package where the package includes a
function with the signature

```julia
julia_main()::Cint
    # Perhaps do something based on ARGS
    ...
end
```

The executable will be placed in a folder called `bin` in `compiled_app` and
when the executable run the `julia_main` function is called.
Note that since an app-specific `Project.toml` is placed in the `share/julia` folder in
`compiled_app`, it is generally *not* possible to install multiple unrelated apps to the
same location.

Standard Julia arguments are set by passing them after a `--julia-args`
argument, for example:
```
\$ ./MyApp input.csv --julia-args -O3 -t8
```

An attempt to automatically find a compiler will be done but can also be given
explicitly by setting the environment variable `JULIA_CC` to a path to a
compiler (can also include extra arguments to the compiler, like `-g`).

### Keyword arguments:

- `executables::Vector{Pair{String, String}}`: A list of executables to
  produce, given as pairs of `executable_name => julia_main` where
  `executable_name` is the name of the produced executable with the
  julia function `julia_main`. If not provided, the name
  of the package (as specified in `Project.toml`) is used and the main function
  in julia is taken as `julia_main`.

- `precompile_execution_file::Union{String, Vector{String}}`: A file or list of
  files that contain code from which precompilation statements should be recorded.

- `precompile_statements_file::Union{String, Vector{String}}`: A file or list of
  files that contain precompilation statements that should be included in the sysimage
  for the app.

- `incremental::Bool`: If `true`, build the new sysimage on top of the sysimage
  of the current process otherwise build a new sysimage from scratch. Defaults to `false`.

- `filter_stdlibs::Bool`: If `true`, only include stdlibs that are in the project file.
  Defaults to `false`, only set to `true` if you know the potential pitfalls.

- `force::Bool`: Remove the folder `compiled_app` if it exists before creating the app.

- `include_lazy_artifacts::Bool`: if lazy artifacts should be included in the bundled artifacts,
  defaults to `false`.

- `include_transitive_dependencies::Bool`: If `true`, explicitly put all
  transitive dependencies into the sysimage. This only makes a difference if some
  packages do not load all their dependencies when themselves are loaded. Defaults to `true`.

- `include_preferences::Bool`: If `true`, store all preferences visible by the project in
  `package_dir` in the app bundle. Defaults to `true`.

### Advanced keyword arguments

- `cpu_target::String`: The value to use for `JULIA_CPU_TARGET` when building the system image.

- `sysimage_build_args::Cmd`: A set of command line options that is used in the Julia process building the sysimage,
  for example `-O1 --check-bounds=yes`.

- `compress_sysimage::Bool`: If `true`, compress the sysimage data at the expense
  of slightly increased load time. This is particularly useful on Windows where sysimages of
  2 GiB or more fail to load. Requires Julia v1.13 or later. Defaults to `false`.

- `script::String`: Path to a file that gets executed in the `--output-o` process.

- `show_timing::Bool`: If `true`, print a report of the time spent in each build step. Defaults to `false`.
"""
function create_app(package_dir::String, app_dir::String; show_timing::Bool=false, kwargs...)
    with_timing(show_timing) do
        _create_app(package_dir, app_dir; show_timing, kwargs...)
    end
end

function _create_app(package_dir::String,
                    app_dir::String;
                    executables::Union{Nothing, Vector{Pair{String, String}}}=nothing,
                    precompile_execution_file::Union{String, Vector{String}}=String[],
                    precompile_statements_file::Union{String, Vector{String}}=String[],
                    incremental::Bool=false,
                    filter_stdlibs::Bool=false,
                    force::Bool=false,
                    c_driver_program::String=String(DEFAULT_EMBEDDING_WRAPPER),
                    cpu_target::String=default_app_cpu_target(),
                    include_lazy_artifacts::Bool=false,
                    sysimage_build_args::Cmd=``,
                    compress_sysimage::Bool=false,
                    include_transitive_dependencies::Bool=true,
                    include_preferences::Bool=true,
                    script::Union{Nothing, String}=nothing,
                    quiet::Bool=false,
                    show_timing::Bool=false)
    if filter_stdlibs && incremental
        error("must use `incremental=false` to use `filter_stdlibs=true`")
    end
    # We call this at the very beginning to make sure that the user has a compiler available. Therefore, if no compiler
    # is found, we throw an error immediately, instead of making the user wait a while before the error is thrown.
    @timeit TO "find C compiler" get_compiler_cmd()

    ctx = create_pkg_context(package_dir)
    ctx.env.pkg === nothing && error("expected package to have a `name` and `uuid`")
    @timeit TO "pkg instantiate" Pkg.instantiate(ctx, verbose=true, allow_autoprecomp = false)

    if executables === nothing
        executables = [ctx.env.pkg.name => "julia_main"]
    end
    try_rm_dir(app_dir; force)
    stdlibs = gather_stdlibs_project(ctx)
    if !filter_stdlibs
        stdlibs = unique(vcat(stdlibs, map(pkg -> pkg.name, stdlibs_in_default_sysimage())))
    end
    library_info = bundle_julia_libraries(app_dir, stdlibs; quiet)
    artifact_info = bundle_artifacts(ctx, app_dir; include_lazy_artifacts, quiet)
    bundle_windows_import_libraries(app_dir)
    bundle_julia_libexec(ctx, app_dir)
    bundle_julia_executable(app_dir)
    bundle_project(ctx, app_dir)
    include_preferences && bundle_preferences(ctx, app_dir)
    bundle_cert(app_dir)
    quiet || print_bundle_info(library_info, artifact_info)

    # Sysimage always goes in lib/julia/ (this is hardcoded in the Julia binary)
    sysimage_path = joinpath(app_dir, "lib", "julia", "sys." * Libdl.dlext)

    package_name = ctx.env.pkg.name
    project = dirname(ctx.env.project_file)

    # add precompile statements for functions that will be called from the C main() wrapper
    precompiles = String[]
    for (_, julia_main) in executables
        push!(precompiles, "@isdefined($package_name) || (import $package_name)")
        push!(precompiles, "isdefined($package_name, :$julia_main) && precompile(Tuple{typeof($package_name.$julia_main)})")
    end
    push!(precompiles, "precompile(Tuple{typeof(append!), Vector{String}, Vector{Any}})")
    push!(precompiles, "precompile(Tuple{typeof(empty!), Vector{String}})")
    push!(precompiles, "precompile(Tuple{typeof(popfirst!), Vector{String}})")

    @timeit TO "create sysimage" _create_sysimage([package_name]; sysimage_path, project,
                    incremental,
                    filter_stdlibs,
                    precompile_execution_file,
                    precompile_statements_file,
                    cpu_target,
                    sysimage_build_args,
                    compress_sysimage,
                    include_transitive_dependencies,
                    extra_precompiles = join(precompiles, "\n"),
                    script,
                    show_timing,
                    instantiate = false)

    for (app_name, julia_main) in executables
        create_executable_from_sysimg(joinpath(app_dir, "bin", app_name), c_driver_program, string(package_name, ".", julia_main))
    end
    return nothing
end

"""
    create_distribution(project_dir::String, dist_dir::String; kwargs...)

Create a relocatable Julia tree rooted at `dist_dir` that behaves like the official
Julia downloads but with the dependencies of `project_dir` baked into the sysimage.
The baked packages are also exposed as stdlibs so that Pkg treats them as part of
the distribution. Packages are not imported into `Main`, keeping the default Julia
runtime behavior.

# Keyword arguments

- `precompile_execution_file`: Same as [`create_app`](@ref), these scripts are executed when generating
  the sysimage.
- `precompile_statements_file`: Extra precompile statements appended to the sysimage build.
- `incremental::Bool=true`: Whether to extend the current Julia sysimage instead of creating a fresh one.
- `force::Bool=false`: Overwrite `dist_dir` if it exists.
- `cpu_target::String=default_app_cpu_target()`: CPU target used when compiling the sysimage.
- `include_lazy_artifacts::Bool=false`: If `true`, lazy artifacts referenced by dependencies are bundled.
- `sysimage_build_args::Cmd=```: Additional flags for the Julia process building the sysimage.
- `compress_sysimage::Bool=false`: Compress the sysimage data. Requires Julia v1.13 or later.
- `include_transitive_dependencies::Bool=true`: If `true`, include transitive dependencies in the sysimage.
- `include_preferences::Bool=true`: Bundle package preferences into `share/julia/LocalPreferences.toml`.
- `script::Union{Nothing,String}=nothing`: Optional script executed while generating the sysimage.
- `copy_globs::Vector=String[]`: Glob patterns for copying package files to the stdlib directory.
  Patterns are relative to each package root and apply to all packages in the distribution.
  Accepts anything that `Glob.glob` accepts as a pattern: strings, `GlobMatch` objects,
  `Regex`, or any object implementing `occursin`. Use `Glob.FilenameMatch` (e.g. `fn"license*"i`)
  for case-insensitive matching.
  Example: `["assets/**", "data/**"]` copies assets and data directories for all packages.
"""
function create_distribution(project_dir::String,
                             dist_dir::String;
                             precompile_execution_file::Union{String, Vector{String}}=String[],
                             precompile_statements_file::Union{String, Vector{String}}=String[],
                             incremental::Bool=true,
                             force::Bool=false,
                             cpu_target::String=default_app_cpu_target(),
                             include_lazy_artifacts::Bool=false,
                             sysimage_build_args::Cmd=``,
                             compress_sysimage::Bool=false,
                             include_transitive_dependencies::Bool=true,
                             include_preferences::Bool=true,
                             script::Union{Nothing, String}=nothing,
                             copy_globs::Vector=String[])
    ctx = create_pkg_context(project_dir)
    Pkg.instantiate(ctx, verbose=true, allow_autoprecomp=false)

    try_rm_dir(dist_dir; force)
    ensure_default_depot_paths(dist_dir)

    # For distributions, we need to bundle libraries for ALL stdlibs from the running Julia
    all_stdlibs = readdir(Sys.STDLIB)
    bundle_julia_libraries(dist_dir, all_stdlibs)
    bundle_windows_import_libraries(dist_dir)

    requested_packages = collect(keys(ctx.env.project.deps))
    ctx.env.pkg === nothing || push!(requested_packages, ctx.env.pkg.name)
    distribution_pkgids = package_ids_for_sysimage(
        ctx, requested_packages; include_transitive_dependencies)

    # Only advertise packages that are deliberately included in the sysimage.
    # In particular, a manifest can contain inactive weak dependencies whose source
    # is not usable after it has been replaced by a distribution stub.
    manifest_pkg_entries = filter(gather_dependency_entries(ctx)) do entry
        entry.name !== nothing && entry.uuid !== nothing &&
            Base.PkgId(entry.uuid, entry.name) in distribution_pkgids
    end
    bundle_default_stdlibs(dist_dir)
    bundle_custom_stdlibs(ctx, dist_dir, manifest_pkg_entries, copy_globs)
    bundle_julia_test_files(dist_dir)
    bundle_julia_base_files(dist_dir)
    bundle_julia_compiler_files(dist_dir)
    bundle_julia_support_files(dist_dir)
    bundle_julia_include(dist_dir)
    bundle_julia_etc(dist_dir)

    # Get stdlibs that will be in the sysimage (as deps of custom packages)
    stdlib_deps_names = [pkg.name for pkg in distribution_pkgids if pkg.name in _STDLIBS]
    bundle_stdlib_project(dist_dir, stdlib_deps_names)

    bundle_julia_libexec(ctx, dist_dir)
    bundle_julia_executable(dist_dir)
    bundle_artifacts(ctx, dist_dir; include_lazy_artifacts)
    include_preferences && bundle_preferences(ctx, dist_dir)
    bundle_cert(dist_dir)

    sysimage_path = joinpath(dist_dir, "lib", "julia", "sys." * Libdl.dlext)
    project = dirname(ctx.env.project_file)
    create_sysimage(; sysimage_path, project,
                    incremental,
                    filter_stdlibs=false,
                    precompile_execution_file,
                    precompile_statements_file,
                    cpu_target,
                    sysimage_build_args,
                    compress_sysimage,
                    include_transitive_dependencies,
                    script,
                    import_into_main=false)

    precompile_stdlibs(dist_dir, sysimage_path, cpu_target)

    return nothing
end


@timeit TO "link executable" function create_executable_from_sysimg(exe_path::String,
                                       c_driver_program::String,
                                       julia_main::String)
    c_driver_program = abspath(c_driver_program)
    mkpath(dirname(exe_path))
    flags = Base.shell_split(join((cflags(), ldflags(), ldlibs()), " "))
    cmd = `-DJULIA_MAIN=\"$julia_main\" $TLS_SYNTAX $(bitflag()) $(march()) -o $(exe_path) $(c_driver_program) $(rpath_executable()) $flags`
    run_compiler(cmd)
    return nothing
end


###########
# Library #
###########

"""
    create_library(package_or_project::String, dest_dir::String; kwargs...)

Compile a library with the source in `package_or_project` to the folder `dest_dir`.
The folder `package_or_project` should contain a package with C-callable functions,
e.g.

```
Base.@ccallable function julia_cg(fptr::Ptr{Cvoid}, cx::Ptr{Cdouble}, cb::Ptr{Cdouble}, len::Csize_t)::Cint
    try
        x = unsafe_wrap(Array, cx, (len,))
        b = unsafe_wrap(Array, cb, (len,))
        A = COp(fptr,len)
        cg!(x, A, b)
    catch
        Base.invokelatest(Base.display_error, Base.catch_stack())
        return 1
    end
    return 0
end
```
Alternatively, it can contain a project with dependencies that have C-callable functions.

The library will be placed in the `lib` folder in `dest_dir` (or `bin` on Windows),
and can be linked to and called into from C/C++ or other languages that can use C libraries.
Note that since a library-specific `Project.toml` is placed in the `share/julia` folder in
`dest_dir`, it is generally *not* possible to install multiple libraries to the same
location.

Note that any applications/programs linking to this library may need help finding
it at run time. Options include

* Installing all libraries somewhere in the library search path.
* Adding `/path/to/libname` to an appropriate library search path environment
  variable (`DYLD_LIBRARY_PATH` on OSX, `PATH` on Windows, or `LD_LIBRARY_PATH`
  on Linux/BSD/Unix).
* Running `install_name_tool -change libname /path/to/libname` (OSX)

To use any Julia exported functions, you *must* first call `init_julia(argc, argv)`,
where `argc` and `argv` are parameters that would normally be passed to `julia` on the
command line (e.g., to set up the number of threads or processes).

When your program is exiting, it is also suggested to call `shutdown_julia(retcode)`,
to allow Julia to cleanly clean up resources and call any finalizers. (This function
simply calls `jl_atexit_hook(retcode)`.)

An attempt to automatically find a compiler will be done but can also be given
explicitly by setting the environment variable `JULIA_CC` to a path to a
compiler (can also include extra arguments to the compiler, like `-g`).

### Keyword arguments:

- `lib_name::String`: an alternative name for the compiled library. If not provided,
  the name of the package (as specified in Project.toml) is used. `lib` will be
  prepended to the name if it is not already present.

- `precompile_execution_file::Union{String, Vector{String}}`: A file or list of
  files that contain code from which precompilation statements should be recorded.

- `precompile_statements_file::Union{String, Vector{String}}`: A file or list of
  files that contain precompilation statements that should be included in the sysimage
  for the library.

- `incremental::Bool`: If `true`, build the new sysimage on top of the sysimage
  of the current process otherwise build a new sysimage from scratch. Defaults to `false`.

- `filter_stdlibs::Bool`: If `true`, only include stdlibs that are in the project file.
  Defaults to `false`, only set to `true` if you know the potential pitfalls.

- `force::Bool`: Remove the folder `dest_dir` if it exists before creating the library.

- `header_files::Vector{String}`: A list of header files to include in the library bundle.

- `julia_init_c_file::Union{String, Vector{String}}`: A file or list of files to include
  in the system image with functions for initializing Julia from external code
  (default: `PackageCompiler.default_julia_init()`).

- `julia_init_h_file::Union{String, Vector{String}}`: A file or list of files to include
  in the library bundle, with declarations for the functions defined in the file(s) provided
  via `julia_init_c_file` (default: `PackageCompiler.default_julia_init_header()`).

- `version::VersionNumber`: Library version number. Added to the sysimg `.so` name
  on Linux, and the `.dylib` name on Apple platforms, and with `compat_level`, used to
  determine and set the `current_version`, `compatibility_version` (on Apple) and
  `soname` (on Linux/UNIX)

- `compat_level::String`: compatibility level for library. One of "major", "minor".
  Used to determine and set the `compatibility_version` (on Apple) and `soname` (on
  Linux/UNIX).

- `include_lazy_artifacts::Bool`: if lazy artifacts should be included in the bundled artifacts,
  defaults to `false`.

- `include_transitive_dependencies::Bool`: If `true`, explicitly put all
  transitive dependencies into the sysimage. This only makes a difference if some
  packages do not load all their dependencies when themselves are loaded. Defaults to `true`.

- `include_preferences::Bool`: If `true`, store all preferences visible by the project in
  `package_or_project` in the library bundle. Defaults to `true`.

- `script::String`: Path to a file that gets executed in the `--output-o` process.

### Advanced keyword arguments

- `cpu_target::String`: The value to use for `JULIA_CPU_TARGET` when building the system image.

- `sysimage_build_args::Cmd`: A set of command line options that is used in the Julia process building the sysimage,
  for example `-O1 --check-bounds=yes`.

- `compress_sysimage::Bool`: If `true`, compress the sysimage data at the expense
  of slightly increased load time. This is particularly useful on Windows where sysimages of
  2 GiB or more fail to load. Requires Julia v1.13 or later. Defaults to `false`.

- `show_timing::Bool`: If `true`, print a report of the time spent in each build step. Defaults to `false`.
"""
function create_library(package_or_project::String, dest_dir::String; show_timing::Bool=false, kwargs...)
    with_timing(show_timing) do
        _create_library(package_or_project, dest_dir; show_timing, kwargs...)
    end
end

function _create_library(package_or_project::String,
                        dest_dir::String;
                        lib_name=nothing,
                        precompile_execution_file::Union{String, Vector{String}}=String[],
                        precompile_statements_file::Union{String, Vector{String}}=String[],
                        incremental::Bool=false,
                        filter_stdlibs::Bool=false,
                        force::Bool=false,
                        header_files::Vector{String} = String[],
                        julia_init_c_file::Union{String, Vector{String}}=default_julia_init(),
                        julia_init_h_file::Union{String, Vector{String}}=default_julia_init_header(),
                        version::Union{String,VersionNumber,Nothing}=nothing,
                        compat_level::String="major",
                        cpu_target::String=default_app_cpu_target(),
                        include_lazy_artifacts::Bool=false,
                        sysimage_build_args::Cmd=``,
                        compress_sysimage::Bool=false,
                        include_transitive_dependencies::Bool=true,
                        include_preferences::Bool=true,
                        script::Union{Nothing,String}=nothing,
                        base_sysimage::Union{Nothing, String}=nothing,
                        quiet::Bool=false,
                        show_timing::Bool=false
                        )

    # Avoid adding the default init header to a vector owned by the caller.
    header_files = copy(header_files)

    # Add init header files to list of bundled header files if not already present
    if julia_init_h_file isa String
        julia_init_h_file = [julia_init_h_file]
    end
    for f in julia_init_h_file
        if !(f in header_files)
            push!(header_files, f)
        end
    end

    if version isa String
        version = parse(VersionNumber, version)
    end

    ctx = create_pkg_context(package_or_project)
    if ctx.env.pkg === nothing && lib_name === nothing
        error("expected either package with a `name` and `uuid`, or non-empty `lib_name`")
    end
    @timeit TO "pkg instantiate" Pkg.instantiate(ctx, verbose=true, allow_autoprecomp = false)

    if lib_name === nothing
        lib_name = ctx.env.pkg.name
    end
    try_rm_dir(dest_dir; force)
    mkpath(dest_dir)
    stdlibs = gather_stdlibs_project(ctx)
    if !filter_stdlibs
        stdlibs = unique(vcat(stdlibs, map(pkg -> pkg.name, stdlibs_in_default_sysimage())))
    end
    library_info = bundle_julia_libraries(dest_dir, stdlibs; quiet)
    artifact_info = bundle_artifacts(ctx, dest_dir; include_lazy_artifacts, quiet)
    bundle_windows_import_libraries(dest_dir)
    bundle_julia_libexec(ctx, dest_dir)
    bundle_headers(dest_dir, header_files)
    bundle_project(ctx, dest_dir)
    include_preferences && bundle_preferences(ctx, dest_dir)
    bundle_cert(dest_dir)
    quiet || print_bundle_info(library_info, artifact_info)

    lib_dir = Sys.iswindows() ? joinpath(dest_dir, "bin") : joinpath(dest_dir, "lib")

    sysimg_file = get_library_filename(lib_name; version)
    sysimg_path = joinpath(lib_dir, sysimg_file)
    compat_file = get_library_filename(lib_name; version, compat_level)
    soname = (Sys.isunix() && !Sys.isapple()) ? compat_file : nothing

    if ctx.env.pkg === nothing
        # If environment is not a package, create sysimage with all packages in project
        packages = nothing
    else
        # Otherwise, only include package in sysimage
        packages = [ctx.env.pkg.name]
    end

    @timeit TO "create sysimage" _create_sysimage(packages;
                    sysimage_path=sysimg_path,
                    project=dirname(ctx.env.project_file),
                    precompile_execution_file,
                    precompile_statements_file,
                    incremental,
                    filter_stdlibs,
                    cpu_target,
                    script,
                    sysimage_build_args,
                    compress_sysimage,
                    include_transitive_dependencies,
                    base_sysimage,
                    julia_init_c_file,
                    julia_init_h_file,
                    version,
                    soname,
                    show_timing,
                    instantiate = false)

    if version !== nothing && Sys.isunix()
        cd(dirname(sysimg_path)) do
            base_file = get_library_filename(lib_name)
            @debug "creating symlinks for $compat_file and $base_file"
            compat_file == sysimg_file || symlink(sysimg_file, compat_file)
            base_file == sysimg_file || symlink(sysimg_file, base_file)
        end
    end
    return nothing
end

get_compat_version(version::VersionNumber, level::String) = VersionNumber(get_compat_version_str(version, level))
function get_compat_version_str(version::VersionNumber, level::String)
    level == "full"  ? "$(version)" :
    level == "patch" ? "$(version.major).$(version.minor).$(version.patch)" :
    level == "minor" ? "$(version.major).$(version.minor)" :
    level == "major" ? "$(version.major)" :
        error("Unknown level: $level")
end

function get_library_filename(name::String;
                              version::Union{VersionNumber, Nothing}=nothing,
                              compat_level::String="patch")

    dlext = Libdl.dlext
    Sys.iswindows() && return "$name.$dlext"

    # For libraries on Unix/Apple, make sure the name starts with "lib"
    if !startswith(name, "lib")
        name = "lib" * name
    end

    version === nothing && return "$name.$dlext"

    version = get_compat_version_str(version, compat_level)

    sysimg_file = (
        Sys.isapple() ? "$name.$version.$dlext" :  # libname.1.2.3.dylib
        Sys.isunix() ? "$name.$dlext.$version" :   # libname.so.1.2.3
        error("unable to determine sysimage_file; system is not Windows, macOS, or UNIX")
    )

    return sysimg_file
end

############
# Bundling #
############

# One of the main reason for bundling the project file is
# for Distributed to work. When using Distributed we need to
# load packages on other workers and that requires the Project file.
# See https://github.com/JuliaLang/julia/issues/42296 for some discussion.
@timeit TO "bundle project" function bundle_project(ctx, dir)
    julia_share =  joinpath(dir, "share", "julia")
    mkpath(julia_share)
    # We do not want to bundle some potentially sensitive data, only data that
    # is already trivially retrievable from the sysimage.
    d = Dict{String, Any}()
    # Only include name/uuid if it is a package and not just a project
    if !isnothing(ctx.env.project.name) && !isnothing(ctx.env.project.uuid)
        d["name"] = ctx.env.project.name
        d["uuid"] = ctx.env.project.uuid
    end
    d["deps"] = ctx.env.project.deps

    Pkg.Types.write_project(d, joinpath(julia_share, "Project.toml"))
end

function ensure_default_depot_paths(dest_dir)
    mkpath(joinpath(dest_dir, "share", "julia"))
    mkpath(joinpath(dest_dir, "local", "share", "julia"))
end

function julia_sharedir()
    return joinpath(abspath(Sys.BINDIR, Base.DATAROOTDIR), "julia")
end

function bundle_julia_test_files(dest_dir)
    src_test = joinpath(julia_sharedir(), "test")
    if isdir(src_test)
        dest_test = joinpath(dest_dir, "share", "julia", "test")
        if isdir(dest_test)
            rm(dest_test; recursive=true, force=true)
        end
        cp(src_test, dest_test; force=true)
    end
end

function bundle_julia_base_files(dest_dir)
    src_base = joinpath(julia_sharedir(), "base")
    if isdir(src_base)
        dest_base = joinpath(dest_dir, "share", "julia", "base")
        if isdir(dest_base)
            rm(dest_base; recursive=true, force=true)
        end
        cp(src_base, dest_base; force=true)
    end
end

function bundle_julia_compiler_files(dest_dir)
    src_compiler = joinpath(julia_sharedir(), "Compiler")
    if isdir(src_compiler)
        dest_compiler = joinpath(dest_dir, "share", "julia", "Compiler")
        if isdir(dest_compiler)
            rm(dest_compiler; recursive=true, force=true)
        end
        cp(src_compiler, dest_compiler; force=true)
    end
end

function bundle_julia_include(dest_dir)
    src_include = abspath(Sys.BINDIR, Base.INCLUDEDIR)
    if isdir(src_include)
        dest_include = joinpath(dest_dir, "include")
        cp(src_include, dest_include; force=true)
    end
end

function bundle_julia_etc(dest_dir)
    src_etc = abspath(Sys.BINDIR, Base.SYSCONFDIR)
    if isdir(src_etc)
        dest_etc = joinpath(dest_dir, "etc")
        cp(src_etc, dest_etc; force=true)
    end
end

function bundle_julia_support_files(dest_dir)
    src_share = julia_sharedir()
    dest_share = joinpath(dest_dir, "share", "julia")

    # Bundle individual files and directories
    for item in ["julia-config.jl", "juliac", "terminfo"]
        src_item = joinpath(src_share, item)
        dest_item = joinpath(dest_share, item)
        if isfile(src_item)
            cp(src_item, dest_item; force=true)
        elseif isdir(src_item)
            if isdir(dest_item)
                rm(dest_item; recursive=true, force=true)
            end
            cp(src_item, dest_item; force=true)
        end
    end
end

function bundle_stdlib_project(dest_dir, packages_in_sysimage::Vector{String})
    # Dynamically generate stdlib Project.toml and Manifest.toml from running Julia's stdlibs
    # Include all stdlibs in manifest for dependency resolution, but only list non-sysimage ones in Project.toml
    dest_stdlib = joinpath(dest_dir, "share", "julia", "stdlib")
    mkpath(dest_stdlib)

    # Get list of packages in the sysimage
    sysimage_pkgs = Set(map(pkg -> pkg.name, stdlibs_in_default_sysimage()))
    union!(sysimage_pkgs, packages_in_sysimage)

    # Collect stdlib packages for Project.toml (only non-sysimage)
    stdlib_deps = Dict{String, String}()
    # Collect ALL stdlib packages for Manifest.toml (needed for dependency resolution)
    all_stdlib_deps = Dict{String, String}()
    for pkg_name in readdir(Sys.STDLIB)
        pkg_project = joinpath(Sys.STDLIB, pkg_name, "Project.toml")
        if isfile(pkg_project)
            proj = TOML.parsefile(pkg_project)
            if haskey(proj, "uuid")
                all_stdlib_deps[pkg_name] = proj["uuid"]
                # Only add to Project.toml if not in sysimage
                if !(pkg_name in sysimage_pkgs)
                    stdlib_deps[pkg_name] = proj["uuid"]
                end
            end
        end
    end

    # Generate Project.toml
    project = Dict("deps" => stdlib_deps)
    open(joinpath(dest_stdlib, "Project.toml"), "w") do io
        TOML.print(io, project)
    end

    # Generate Manifest.toml
    manifest = Dict{String, Any}()
    manifest["julia_version"] = string(VERSION)
    manifest["manifest_format"] = "2.0"
    manifest["deps"] = Dict{String, Any}()

    # Add each stdlib as a manifest entry (use all_stdlib_deps for complete dependency resolution)
    for (name, uuid) in all_stdlib_deps
        pkg_proj = TOML.parsefile(joinpath(Sys.STDLIB, name, "Project.toml"))
        entry = Dict{String, Any}("uuid" => uuid)
        if haskey(pkg_proj, "version")
            entry["version"] = pkg_proj["version"]
        end
        if haskey(pkg_proj, "deps")
            entry["deps"] = collect(keys(pkg_proj["deps"]))
        end
        if haskey(pkg_proj, "weakdeps")
            entry["weakdeps"] = collect(keys(pkg_proj["weakdeps"]))
        end
        if haskey(pkg_proj, "extensions")
            entry["extensions"] = pkg_proj["extensions"]
        end
        manifest["deps"][name] = [entry]
    end

    open(joinpath(dest_stdlib, "Manifest.toml"), "w") do io
        TOML.print(io, manifest)
    end
end

function precompile_stdlibs_cmd(dist_dir, sysimage_path, cpu_target)
    julia_exe = joinpath(dist_dir, "bin", Base.julia_exename())
    depot_path = joinpath(dist_dir, "share", "julia")
    stdlib_dir = joinpath(depot_path, "stdlib")

    # Precompile all packages in the stdlib that aren't in the sysimage
    precompile_code = """
        Base.Precompilation.precompilepkgs(configs=[
            `` => Base.CacheFlags(debug_level=2, opt_level=3),
            `` => Base.CacheFlags(check_bounds=1, debug_level=2, opt_level=3)
        ]; io=stdout)
        """

    # Match Julia's pkgimage.mk approach:
    # - JULIA_LOAD_PATH has @stdlib AND the stdlib dir (which contains Project.toml/Manifest.toml)
    # - JULIA_PROJECT is NOT set (important for correct extension handling)
    pathsep = Sys.iswindows() ? ";" : ":"
    env = Dict{String, Union{String, Nothing}}(
        "JULIA_DEPOT_PATH" => depot_path,
        "JULIA_LOAD_PATH" => "@stdlib$(pathsep)$(stdlib_dir)",
        "JULIA_CPU_TARGET" => cpu_target,
        "JULIA_PROJECT" => nothing,
    )

    cmd = `$julia_exe --sysimage=$sysimage_path --startup-file=no -e $precompile_code`
    return addenv(cmd, env)
end

function precompile_stdlibs(dist_dir, sysimage_path, cpu_target)
    mkpath(joinpath(dist_dir, "share", "julia", "compiled"))
    cmd = precompile_stdlibs_cmd(dist_dir, sysimage_path, cpu_target)

    @info "Precompiling stdlibs for the distribution..."
    run(cmd)
end

function bundle_default_stdlibs(dest_dir)
    src_stdlib = dirname(Sys.STDLIB)
    dest_stdlib = joinpath(dest_dir, "share", "julia", "stdlib")
    mkpath(dirname(dest_stdlib))
    if isdir(dest_stdlib)
        rm(dest_stdlib; recursive=true, force=true)
    end
    cp(src_stdlib, dest_stdlib; force=true)
end

function package_relative_path(path, package_root)
    relative_path = relpath(normpath(path), normpath(package_root))
    if isabspath(relative_path) || first(splitpath(relative_path)) == ".."
        throw(ArgumentError("copy_globs matched a path outside the package root: $(repr(path))"))
    end
    return relative_path
end

function copy_package_files(package_root, destination, copy_globs)
    for pattern in copy_globs
        # For string patterns ending with ** or **/*, copy entire directory tree recursively
        if pattern isa AbstractString && (endswith(pattern, "**") || endswith(pattern, "**/*"))
            base_dir = replace(replace(pattern, "**/*" => ""), "**" => "")
            base_dir = rstrip(base_dir, ['/', '\\'])
            source_dir = joinpath(package_root, base_dir)
            package_relative_path(source_dir, package_root)
            isdir(source_dir) || continue

            for (root, _, files) in walkdir(source_dir)
                for file in files
                    src_file = joinpath(root, file)
                    relative_path = package_relative_path(src_file, package_root)
                    dest_file = joinpath(destination, relative_path)
                    mkpath(dirname(dest_file))
                    cp(src_file, dest_file; force=true)
                end
            end
        else
            # Glob accepts strings or vectors of path-component matchers. Make a
            # scalar Regex/FilenameMatch into a one-component pattern.
            glob_pattern = pattern isa Union{AbstractString, AbstractVector} ? pattern : [pattern]
            for src_file in glob(glob_pattern, package_root)
                isfile(src_file) || continue
                relative_path = package_relative_path(src_file, package_root)
                dest_file = joinpath(destination, relative_path)
                mkpath(dirname(dest_file))
                cp(src_file, dest_file; force=true)
            end
        end
    end
    return nothing
end

function bundle_custom_stdlibs(ctx, dest_dir, packages::Vector{Pkg.Types.PackageEntry},
                               copy_globs::Vector=String[])
    isempty(packages) && return
    version_dir = joinpath(dest_dir, "share", "julia", "stdlib", string('v', VERSION.major, '.', VERSION.minor))
    mkpath(version_dir)
    for pkg in packages
        pkg_source_path = source_path(ctx, pkg)
        pkg_source_path === nothing && error("Unable to locate source for $(pkg.name) [$(pkg.uuid)]; ensure the package exists in the current project.")
        project_toml = joinpath(pkg_source_path, "Project.toml")
        isfile(project_toml) || error("Project.toml for package $(pkg.name) not found at $(project_toml)")
        pkg_name = something(pkg.name, string(pkg.uuid))
        pkg_stdlib_dir = joinpath(version_dir, pkg_name)
        if isdir(pkg_stdlib_dir)
            @debug "Stdlib directory $(pkg_stdlib_dir) already exists; not overwriting"
            continue
        end
        mkpath(pkg_stdlib_dir)
        cp(project_toml, joinpath(pkg_stdlib_dir, "Project.toml"); force=true)

        copy_package_files(pkg_source_path, pkg_stdlib_dir, copy_globs)

        # Keep the package discoverable even when only data files were selected.
        stub_path = joinpath(pkg_stdlib_dir, "src", string(pkg_name, ".jl"))
        if !isfile(stub_path)
            mkpath(dirname(stub_path))
            open(stub_path, "w") do io
                println(io, "# Autogenerated placeholder for $(pkg_name).")
                println(io, "# The module implementation currently ships inside the sysimage.")
            end
        end
    end
end

@timeit TO "bundle executable" function bundle_julia_executable(dir::String)
    bindir = joinpath(dir, "bin")
    name = Base.julia_exename()
    mkpath(bindir)
    cp(joinpath(Sys.BINDIR::String, name), joinpath(bindir, name); force=true)
end

function glob_pattern_lib(lib)
    Sys.iswindows() ? lib * "*.dll" :
    Sys.isapple() ? lib * "*.dylib" :
    Sys.isunix() ? lib * "*.so*" :
    error("unknown os")
end

# Take `path` to a libstdc++ library and return aliases for shared library symlinks:
# - Unix:
#   `path/to/libstdc++.so.6.0.30` will yield aliases
#   `libstdc++.so.6.0.30`, `libstdc++.so.6`, `libstdc++.so`
# - Apple:
#   `path/to/libstdc++.6.0.30.dylib` will yield aliases
#   `libstdc++.6.0.30.dylib`, `libstdc++.6.dylib`, `libstdc++.dylib`
# - Windows:
#   `path/to/libstdc++-6.0.30.dll` will yield aliases
#   `libstdc++-6.0.30.dll`, `libstdc++-6.dll`, `libstdc++.dll`
# If the major version cannot be inferred from the filename, return only full name and the
# alias without any version information.
function get_libstdcxx_aliases(path)
    # Extract library name and version from path
    os = if Sys.iswindows()
        "windows"
    elseif Sys.isapple()
        "macos"
    elseif Sys.isunix()
        "unix"
    else
        error("unable to determine aliases; system is not Windows, macOS, or UNIX")
    end
    libname, version = Base.BinaryPlatforms.parse_dl_name_version(path, os)

    # Always add full filename and base library name to list of aliases
    ext = Libdl.dlext
    aliases = String[basename(path), "$libname.$ext"]

    # If version exists, also add alias for major version
    if !isnothing(version)
        major = version.major
        if Sys.iswindows()
            # libname-major.dll
            push!(aliases, "$libname-$major.$ext")
        elseif Sys.isapple()
            # libname.major.dylib
            push!(aliases, "$libname.$major.$ext")
        else
            # libname.so.major
            push!(aliases, "$libname.$ext.$major")
        end
    end

    # Return unique list in case, e.g., filename is identical to base library name
    return unique(aliases)
end

# Summary structs, for reporting libraries / artifacts after bundling

struct BundledLibraries
    base::Vector{String}                          # destination paths of Base/runtime libraries
    stdlibs::Vector{Pair{String, Vector{String}}} # stdlib name => destination paths
end

struct BundledArtifact
    name::String
    path::String   # destination path in the bundle
    shared::Bool   # included by some other package; not re-counted in the total
end

struct BundledArtifactGroup
    package::String
    single_jll::Bool   # a *_jll with exactly one artifact (printed inline)
    artifacts::Vector{BundledArtifact}
end

struct BundledArtifacts
    groups::Vector{BundledArtifactGroup}
end

@timeit TO "bundle julia libraries" function bundle_julia_libraries(dest_dir, stdlibs; quiet::Bool=false)
    app_lib_dir = joinpath(dest_dir, Sys.isunix() ? "lib" : "bin")
    lib_dir = julia_libdir()
    libjulia_dir = julia_private_libdir()
    # The file structure is different on locally built julias: private libraries are in lib/
    # directly instead of lib/julia/, and the DEP_LIBS embedded in libjulia.so reflect this.
    # We must copy libraries to the same relative location to match the binary's expectations.
    app_libjulia_dir = libjulia_dir == lib_dir ? app_lib_dir : joinpath(app_lib_dir, "julia")

    mkpath(app_lib_dir)
    # Always create lib/julia/ for the sysimage (even for local builds where libraries go to lib/)
    Sys.isunix() && mkpath(joinpath(app_lib_dir, "julia"))

    # Returns bundled destination paths for reporting later
    spinner = TerminalSpinners.Spinner(msg = "PackageCompiler: bundling libraries", silent = quiet, clear_on_finish = true)
    return TerminalSpinners.@spin spinner _copy_julia_libraries(
        stdlibs, lib_dir, libjulia_dir, app_lib_dir, app_libjulia_dir)
end

function _copy_julia_libraries(stdlibs, lib_dir, libjulia_dir, app_lib_dir, app_libjulia_dir)
    base_dests = String[]
    stdlib_dests = Pair{String, Vector{String}}[]

    # Bundle the libstdc++ that is actually loaded by Julia
    # xref: https://discourse.julialang.org/t/precedence-of-local-and-julia-shipped-shared-libraries/104258?u=sloede
    # Note: Like Julia, we only do this dynamic selection on Linux systems
    if Sys.islinux()
        libstdcxx = filter(contains("libstdc++"), Libdl.dllist())
        # Load libstdc++ if not yet loaded to figure out which one Julia would load
        if isempty(libstdcxx)
            Libdl.dlopen("libstdc++")
            libstdcxx = filter(contains("libstdc++"), Libdl.dllist())
        end
        # Resolve symbolic links
        libstdcxx = map(realpath ∘ abspath, libstdcxx)
    end

    # Required libraries
    for lib in required_libraries
        if Sys.islinux() && lib == "libstdc++"
            matches = libstdcxx
        else
            matches = glob(glob_pattern_lib(lib), libjulia_dir)
        end
        for match in matches
            dest = joinpath(app_libjulia_dir, basename(match))
            isfile(dest) && continue
            cp(match, dest; force=true)
            push!(base_dests, dest)
            yield() # give the spinner a chance to render
        end
    end

    for jll in base_jlls, match in stdlib_jll_files(jll, libjulia_dir)
        dest = joinpath(app_libjulia_dir, basename(match))
        isfile(dest) && continue
        cp(match, dest)
        push!(base_dests, dest)
        yield() # give the spinner a chance to render
    end

    # For libstdc++, add additional symlinks since above only the library itself was copied
    if Sys.islinux()
        libstdcxx_path = first(libstdcxx)
        for alias in get_libstdcxx_aliases(libstdcxx_path)
            link = joinpath(app_libjulia_dir, alias)
            if isfile(link) || islink(link)
                continue
            end
            symlink(basename(libstdcxx_path), link)
        end
    end

    major, minor, patch = VERSION.major, VERSION.minor, VERSION.patch
    r = if  Sys.isapple()
        Regex("^libjulia(\\.$major(\\.$minor(\\.$patch)?)?)?\\.dylib\$")
    elseif Sys.iswindows()
        Regex("^libjulia\\.dll\$")
    else
        Regex("^libjulia\\.so(\\.$major(\\.$minor(\\.$patch)?)?)?\$")
    end

    matches = filter(!isnothing, match.(r, readdir(lib_dir)))
    for match in matches
        match = joinpath(lib_dir, match.match)
        dest = joinpath(app_lib_dir, basename(match))
        isfile(dest) && continue
        cp(match, dest)
        push!(base_dests, dest)
        yield() # give the spinner a chance to render
    end

    for stdlib in stdlibs
        dests = String[]
        endswith(stdlib, "_jll") || continue
        for match in stdlib_jll_files(stdlib, libjulia_dir)
            destpath = joinpath(app_libjulia_dir, basename(match))
            isfile(destpath) && continue
            cp(match, destpath)
            push!(dests, destpath)
            yield() # give the spinner a chance to render
        end
        isempty(dests) || push!(stdlib_dests, stdlib => dests)
    end

    return BundledLibraries(base_dests, stdlib_dests)
end

# On Windows, bundle import libraries (.a files) and CRT objects (.o files) needed for
# linking during package precompilation
function bundle_windows_import_libraries(dest_dir)
    Sys.iswindows() || return

    # Import libraries are in lib/ and lib/julia/
    # Note: julia_libdir() returns bin/ on Windows (where DLLs are), but import libraries are in lib/
    src_lib_dir = abspath(Sys.BINDIR, Base.LIBDIR)
    src_libjulia_dir = joinpath(src_lib_dir, "julia")

    # Destination mirrors the source structure
    dest_lib_dir = joinpath(dest_dir, "lib")
    dest_libjulia_dir = joinpath(dest_lib_dir, "julia")
    mkpath(dest_lib_dir)
    mkpath(dest_libjulia_dir)

    # Import libraries in lib/ (libjulia.dll.a, libjulia-internal.dll.a, libopenlibm.dll.a, libssp.dll.a)
    # and any CRT objects (Base.Linking looks for these both in lib/julia and lib/)
    for file in readdir(src_lib_dir)
        endswith(file, ".dll.a") || endswith(file, ".o") || continue
        src = joinpath(src_lib_dir, file)
        dest = joinpath(dest_lib_dir, file)
        isfile(dest) && continue
        cp(src, dest; force=true)
    end

    # Import/static libraries in lib/julia/ (libgcc_s.a, libgcc.a, libmsvcrt.a, libssp.dll.a) and
    # the MinGW CRT objects (dllcrt2.o, crtbegin.o, crtend.o, crt2.o, crt2u.o). Since Julia 1.12.7,
    # `Base.Linking` links the CRT objects by default when linking pkgimages, so a distribution
    # without them cannot precompile packages at runtime.
    for file in readdir(src_libjulia_dir)
        endswith(file, ".a") || endswith(file, ".o") || continue
        src = joinpath(src_libjulia_dir, file)
        dest = joinpath(dest_libjulia_dir, file)
        isfile(dest) && continue
        cp(src, dest; force=true)
    end
end

@timeit TO "bundle libexec" function bundle_julia_libexec(ctx, dest_dir)
    source_libexec_dir = joinpath(Sys.BINDIR::String, Base.PRIVATE_LIBEXECDIR)
    if !isdir(source_libexec_dir)
        return
    end

    # (normpath is required in case `bin` does not exist in `dest_dir`)
    bundle_libexec_dir = normpath(joinpath(dest_dir, "bin", Base.PRIVATE_LIBEXECDIR))
    mkpath(bundle_libexec_dir)

    # Copy all files from the libexec directory (7z, dsymutil, lld, etc.)
    for file in readdir(source_libexec_dir)
        src_path = joinpath(source_libexec_dir, file)
        if isfile(src_path)
            cp(src_path, joinpath(bundle_libexec_dir, file); force=true)
        end
    end

    return
end

function recursive_dir_size(path)
    size = 0
    try
        for (root, dirs, files) in walkdir(path)
            for file in files
                file_path = joinpath(root, file)
                try
                    size += lstat(file_path).size
                catch ex
                    @error("Failed to calculate size of $file_path", exception=ex)
                end
            end
        end
    catch ex
        @error("Failed to calculate size of $path", exception=ex)
    end
    return size
end

function pretty_byte_str(size)
    bytes, mb = Base.prettyprint_getunits(size, length(Base._mem_units), Int64(1024))
    return @sprintf("%.3f %s", bytes, Base._mem_units[mb])
end

# Copy pasted from Pkg since `collect_artifacts` doesn't allow lazy artifacts to get installed
function _collect_artifacts(pkg_root::String; platform::Base.BinaryPlatforms.AbstractPlatform=Base.BinaryPlatforms.HostPlatform(), include_lazy::Bool)
    # Check to see if this package has an (Julia)Artifacts.toml
    artifacts_tomls = Tuple{String,Base.TOML.TOMLDict}[]

    for f in Artifacts.artifact_names
        artifacts_toml = joinpath(pkg_root, f)
        if isfile(artifacts_toml)
            selector_path = joinpath(pkg_root, ".pkg", "select_artifacts.jl")

            # If there is a dynamic artifact selector, run that in an appropriate sandbox to select artifacts
            if isfile(selector_path)
                # Despite the fact that we inherit the project, since the in-memory manifest
                # has not been updated yet, if we try to load any dependencies, it may fail.
                # Therefore, this project inheritance is really only for Preferences, not dependencies.
                code = try Pkg.Operations.gen_build_code(selector_path; inherit_project=true)
                catch e
                    e isa MethodError || rethrow()
                    Pkg.Operations.gen_build_code(selector_path)
                end
                select_cmd = Cmd(`$code $(Base.BinaryPlatforms.triplet(platform))`)
                meta_toml = String(read(select_cmd))
                push!(artifacts_tomls, (artifacts_toml, TOML.parse(meta_toml)))
            else
                # Otherwise, use the standard selector from `Artifacts`
                artifacts = Pkg.Artifacts.select_downloadable_artifacts(artifacts_toml; platform, include_lazy)
                push!(artifacts_tomls, (artifacts_toml, artifacts))
            end
            break
        end
    end
    return artifacts_tomls
end

@timeit TO "bundle artifacts" function bundle_artifacts(ctx, dest_dir; include_lazy_artifacts::Bool, quiet::Bool=false)
    pkgs = load_all_deps(ctx)

    # TODO: Allow override platform?
    platform = Base.BinaryPlatforms.HostPlatform()
    depot_path = joinpath(dest_dir, "share", "julia")
    artifact_app_path = joinpath(depot_path, "artifacts")

    source_paths_names = Tuple{String, String}[]
    for pkg in pkgs
        pkg_source_path = source_path(ctx, pkg)
        pkg_source_path === nothing && continue
        push!(source_paths_names, (pkg_source_path, pkg.name))
    end
    # Also want artifacts for the project itself
    project_name = ctx.env.pkg === nothing ? basename(dirname(ctx.env.project_file)) : ctx.env.pkg.name
    push!(source_paths_names, (dirname(ctx.env.project_file), project_name))

    bundled_artifacts = Pair{String, Vector{Pair{String, String}}}[]

    for (pkg_source_path, pkg_name) in source_paths_names
        bundled_artifacts_pkg = Pair{String, String}[]
        if isdefined(Pkg.Operations, :collect_artifacts)
            for (artifacts_toml, artifacts) in _collect_artifacts(pkg_source_path; platform, include_lazy=include_lazy_artifacts)
                for (name, data) in artifacts
                    Pkg.ensure_artifact_installed(name, artifacts[name], artifacts_toml; platform)
                    hash = Base.SHA1(data["git-tree-sha1"])
                    push!(bundled_artifacts_pkg, name => artifact_path(hash))
                end
            end
        else
            for f in Pkg.Artifacts.artifact_names
                artifacts_toml_path = joinpath(pkg_source_path, f)
                if isfile(artifacts_toml_path)
                    artifacts = Artifacts.select_downloadable_artifacts(artifacts_toml_path; platform, include_lazy=include_lazy_artifacts)
                    for name in keys(artifacts)
                        artifact_path = Pkg.ensure_artifact_installed(name, artifacts[name], artifacts_toml_path; platform)
                        push!(bundled_artifacts_pkg, name => artifact_path)
                    end
                    break
                end
            end
        end
        if !isempty(bundled_artifacts_pkg)
            push!(bundled_artifacts, pkg_name => bundled_artifacts_pkg)
        end
    end

    if !isempty(bundled_artifacts)
        mkpath(artifact_app_path)
    end

    sort!(bundled_artifacts)
    isempty(bundled_artifacts) && return BundledArtifacts(BundledArtifactGroup[])

    n_artifacts = sum(length(a) for (_, a) in bundled_artifacts; init=0)
    progress = Ref(0)
    current_pkg = Ref("")
    spinner = TerminalSpinners.Spinner(msg = () ->
        "PackageCompiler: bundling artifacts ($(progress[])/$(n_artifacts)): $(current_pkg[])",
        silent = quiet, clear_on_finish = true)
    # Returns summary / destination paths for reporting later
    return TerminalSpinners.@spin spinner _copy_artifacts(
        bundled_artifacts, artifact_app_path, progress, current_pkg)
end

function _copy_artifacts(bundled_artifacts, artifact_app_path,
                         progress::Ref{Int}, current_pkg::Ref{String})
    groups = BundledArtifactGroup[]
    bundled_shas = Set{String}()
    for (pkg, artifacts) in bundled_artifacts
        current_pkg[] = pkg
        # jlls often only have a single artifact with the same name as the package itself
        std_jll = endswith(pkg, "_jll") && length(artifacts) == 1
        entries = BundledArtifact[]
        for (artifact, artifact_path) in artifacts
            progress[] += 1
            git_tree_sha_artifact = basename(artifact_path)
            already_bundled = git_tree_sha_artifact in bundled_shas
            dest = joinpath(artifact_app_path, git_tree_sha_artifact)
            push!(entries, BundledArtifact(artifact, dest, already_bundled))
            if !already_bundled
                cp(artifact_path, dest)
                push!(bundled_shas, git_tree_sha_artifact)
            end
            yield() # give the progress spinner a chance to render
        end
        push!(groups, BundledArtifactGroup(pkg, std_jll, entries))
    end
    return BundledArtifacts(groups)
end

print_bundle_info(library_info::BundledLibraries, artifact_info::BundledArtifacts) =
    print_bundle_info(stdout, library_info, artifact_info)
function print_bundle_info(io::IO, library_info::BundledLibraries, artifact_info::BundledArtifacts)
    _print_bundled_libraries(io, library_info)
    _print_bundled_artifacts(io, artifact_info)
end

function _print_bundled_artifacts(io::IO, info::BundledArtifacts)
    # Render only the artifacts that are still present
    groups = [
        BundledArtifactGroup(g.package, g.single_jll, filter((a)->ispath(a.path), g.artifacts))
        for g in info.groups
    ]
    filter!(g -> !isempty(g.artifacts), groups)
    isempty(groups) && return
    println(io, "PackageCompiler: bundled artifacts:")
    total_size = 0
    n = length(groups)
    for (i, group) in enumerate(groups)
        last_pkg = i == n
        mark_pkg = last_pkg ? "└──" : "├──"
        show_inline = group.single_jll && length(group.artifacts) == 1 && !group.artifacts[1].shared
        print(io, "  $mark_pkg $(group.package)")
        if !show_inline
            println(io)
        end
        for (j, a) in enumerate(group.artifacts)
            if a.shared
                size_str = "[shared]"
            else
                sz = recursive_dir_size(a.path)
                total_size += sz
                size_str = pretty_byte_str(sz)
            end
            if show_inline
                println(io, " - ", size_str)
            else
                mark_artifact = j == length(group.artifacts) ? "└──" : "├──"
                mark_init = last_pkg ? " " : "│"
                println(io, "  $mark_init   ", mark_artifact, " ", a.name, " - ", size_str, "")
            end
        end
    end
    if total_size > 0
        println(io, "  Total artifact file size: ", pretty_byte_str(total_size))
    end
    return
end

function _print_bundled_libraries(io::IO, libs::BundledLibraries)
    println(io, "PackageCompiler: bundled libraries:")
    tot_libsize = 0
    println(io, "  ├── Base:")
    for dest in libs.base
        isfile(dest) || continue
        libsize = lstat(dest).size
        tot_libsize += libsize
        if libsize > 1024
            println(io, "  │    ├── ", basename(dest), " - ", pretty_byte_str(libsize))
        end
    end
    println(io, "  ├── Stdlibs:")
    for (stdlib, dests) in libs.stdlibs
        printed_stdlib = false
        for dest in dests
            isfile(dest) || continue
            if !printed_stdlib
                println(io, "  │   ├── ", stdlib)
                printed_stdlib = true
            end
            libsize = lstat(dest).size
            tot_libsize += libsize
            if libsize > 1024
                println(io, "  │   │   ├── ", basename(dest), " - ", pretty_byte_str(libsize))
            end
        end
    end
    println(io, "  Total library file size: ", pretty_byte_str(tot_libsize))
    return
end

@timeit TO "bundle headers" function bundle_headers(dest_dir, header_files)
    isempty(header_files) && return
    include_dir = joinpath(dest_dir, "include")
    mkpath(include_dir)

    for header_file in header_files
        new_file = joinpath(include_dir, basename(header_file))
        cp(header_file, new_file; force=true)
    end
    return
end

@timeit TO "bundle cert" function bundle_cert(dest_dir)
    cert_path = joinpath(Sys.BINDIR, "..", "share", "julia", "cert.pem")
    share_path = joinpath(dest_dir, "share", "julia")
    mkpath(share_path)
    cp(cert_path, joinpath(share_path, "cert.pem"), force=true)
end

# Write preferences for packages in project `project_dir` to `io`
function dump_preferences(io::IO, project_dir)
    project_file = Pkg.Types.projectfile_path(project_dir; strict=true)
    manifest = Pkg.Types.EnvCache(project_file).manifest
    # Reading preferences in this process avoids a second julia that has to load Pkg,
    # which costs minutes when the stdlib caches are not on the depot path.
    old_load_path = copy(LOAD_PATH)
    prefs = try
        copy!(LOAD_PATH, [p == "@" ? project_file : p for p in old_load_path])
        Dict{String,Any}(pkg.name => Base.get_preferences(uuid) for (uuid, pkg) in manifest)
    finally
        copy!(LOAD_PATH, old_load_path)
    end
    filter!(p -> !isempty(last(p)), prefs)
    TOML.print(io, prefs; sorted=true)

    nothing
end
dump_preferences(project_dir) = dump_preferences(stdout, project_dir)

# Collect all preferences of the active project and store them in the `LOAD_PATH`
# Note: for apps/libraries, the `LOAD_PATH` defaults to `<dest_dir>/share/julia`
@timeit TO "bundle preferences" function bundle_preferences(ctx, dest_dir)
    share_path = joinpath(dest_dir, "share", "julia")
    mkpath(share_path)
    preferences_path = joinpath(share_path, "LocalPreferences.toml")
    project_dir = dirname(ctx.env.project_file)

    open(preferences_path, "w") do io
        dump_preferences(io, project_dir)
    end

    return
end

end # module
