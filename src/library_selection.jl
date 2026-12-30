
# Files in `dir` (Julia's private library or libexec directory) that the stdlib `jll` ships.
# Stdlib JLLs store the path to each of their libraries and executables in a `*_path`
# global, so load the JLL and read those instead of keeping a hardcoded mapping up to date.
function stdlib_jll_files(jll::String, dir::String)
    project_file = joinpath(Sys.STDLIB, jll, "Project.toml")
    isfile(project_file) || return String[]
    pkg = Base.PkgId(Base.UUID(TOML.parsefile(project_file)["uuid"]), jll)
    mod = try
        Base.require(pkg)
    catch err
        @warn "Could not load $jll to find its files, they will not be bundled" exception = err
        return String[]
    end
    paths = Base.invokelatest(jll_paths, mod)

    dir = realpath(dir)
    targets = Set{String}()
    for path in paths
        # libstdc++ is handled separately, see `_copy_julia_libraries`
        startswith(basename(path), "libstdc++") && continue
        isfile(path) || continue
        path = realpath(path)
        dirname(path) == dir && push!(targets, path)
    end
    isempty(targets) && return String[]
    # Some Julia binaries ship the unversioned name (`libfoo.dylib`) as a separate copy of the
    # versioned library instead of as a symlink to it. The JLL only records the one it loads
    # but the library may also be opened by its unversioned name (e.g. `libcholmod`).
    for target in collect(targets)
        name = first(split(basename(target), '.'))
        unversioned = joinpath(dir, "$name.$(Libdl.dlext)")
        isfile(unversioned) && push!(targets, realpath(unversioned))
    end
    # Include the symlinks to the library (`libfoo.so` -> `libfoo.so.1` -> `libfoo.so.1.2.3`)
    return filter(f -> ispath(f) && realpath(f) in targets, readdir(dir; join=true))
end

function jll_paths(mod::Module)
    paths = String[]
    for name in names(mod; all=true)
        endswith(string(name), "_path") && isdefined(mod, name) || continue
        path = getglobal(mod, name)
        path isa String && push!(paths, path)
    end
    return paths
end

# Stdlib JLLs whose libraries Base and the Julia runtime need, these are always bundled.
const base_jlls = [
    "CompilerSupportLibraries_jll", "GMP_jll", "MPFR_jll", "PCRE2_jll", "dSFMT_jll", "libLLVM_jll",
    "LibUnwind_jll", "LLVMLibUnwind_jll", "LibUV_jll", "OpenLibm_jll", "Zlib_jll", "Zstd_jll",
]

# Always bundled libraries that cannot be found via `base_jlls`: either no JLL ships them or
# the JLL does not record their path on all supported Julia versions / platforms.
const required_libraries = [
    "libjulia-codegen", "libjulia-internal", "libuv", "libstdc++",
    # CompilerSupportLibraries_jll
    "libatomic", "libgcc_s", "libquadmath", "libssp", "libwinpthread",
    # PCRE2_jll only records libpcre2-8, Windows also ships libpcre2-16, -32 and -posix
    "libpcre2",
    # On Julia 1.14 no stdlib JLL records the path of the unwinder that the runtime links to
    "libframehopunwind", "libunwind",
]
