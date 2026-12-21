using PackageCompiler: PackageCompiler, create_sysimage, create_app, create_distribution, create_library
using Test
using Libdl
using Pkg

# Make a new depot
const new_depot = mktempdir()
mkpath(joinpath(new_depot, "registries"))
ENV["JULIA_DEPOT_PATH"] = new_depot * (Sys.iswindows() ? ";" : ":")
Base.init_depot_path()

# A generic CI variable, not specific to any single CI provider.
# Lots of different CI providers set the `CI` environment variable,
# such as GitHub Actions, Buildkite, and Travis CI.
# If I recall correctly, Julia's PkgEval.jl also sets it.
const is_ci = tryparse(Bool, get(ENV, "CI", "")) === true

# In order to be "slow CI", we must meet all of the following:
# 1. We are running on CI.
# 2. We are running on aarch64 (arm64).
# 3. We are NOT running on Apple Silicon macOS.
#    (Because for GitHub Actions, the GitHub-hosted Apple Silicon
#    macOS runners seem to be quite fast.)
const is_slow_ci = is_ci && Sys.ARCH == :aarch64 && !Sys.isapple()

# GitHub Actions shards the expensive build configurations across its test
# matrix. Other test runners keep exercising every configuration by default.
const app_configuration = get(ENV, "PACKAGECOMPILER_TEST_APP_CONFIGURATION", "all")
const extended_tests = get(ENV, "PACKAGECOMPILER_TEST_EXTENDED", "all")

function app_configurations()
    configurations = if app_configuration == "all"
        ((true, false), (false, true), (false, false))
    elseif app_configuration == "default"
        ((false, false),)
    elseif app_configuration == "incremental"
        ((true, false),)
    elseif app_configuration == "filtered"
        ((false, true),)
    else
        error("unknown PACKAGECOMPILER_TEST_APP_CONFIGURATION=$(repr(app_configuration))")
    end

    if app_configuration == "all" && is_slow_ci
        return ((true, false), (false, true))
    end
    return configurations
end

extended_tests in ("all", "none", "sysimage", "distribution", "library") ||
    error("unknown PACKAGECOMPILER_TEST_EXTENDED=$(repr(extended_tests))")

if is_ci
    @info "This is a CI job" Sys.ARCH VERSION is_ci app_configuration extended_tests
end

if is_slow_ci
    @warn "This is \"slow CI\" (defined as any non-macOS CI running on aarch64). Some tests will be skipped or modified." Sys.ARCH
end

# Sometimes directories seem to fail to clean up on CI (for undiagnosed
# reasons), so retry them.
function rm_with_retry(path; recursive::Bool=false, force::Bool=false,
                       attempts::Int=20, max_delay::Real=5.0)
    if isdir(path)
        Base.Filesystem.prepare_for_deletion(path)
    end
    # exponentially increase delay for the first ~half of attempts
    delay = Float64(max_delay) / 2.0^(attempts ÷ 2)
    for i in 1:attempts
        try
            rm(path; recursive=recursive, force=force)
            return
        catch e
            (e isa Base.IOError && i < attempts) || rethrow()
            sleep(delay)
            delay = min(delay * 2, max_delay)
        end
    end
end

@testset "PackageCompiler.jl" begin
    @test PackageCompiler.expand_sysimage_cpu_target("native") == "native"
    if VERSION >= v"1.13-"
        # Query in a fresh process: package images loaded here overwrite `Sys.sysimage_target()`
        sysimage_target = read(`$(Base.julia_cmd()) --startup-file=no -e 'print(Sys.sysimage_target())'`, String)
        @test sysimage_target != "sysimage"
        @test PackageCompiler.expand_sysimage_cpu_target("sysimage") == sysimage_target
        @test PackageCompiler.expand_sysimage_cpu_target("sysimage;native") == sysimage_target * ";native"
    else
        @test PackageCompiler.expand_sysimage_cpu_target("sysimage") == "sysimage"
    end

    @testset "julia_libdir / julia_private_libdir" begin
        lib_dir = PackageCompiler.julia_libdir()
        private_libdir = PackageCompiler.julia_private_libdir()
        @test isdir(lib_dir)
        @test isdir(private_libdir)
        for lib in ("libjulia-codegen", "libjulia-internal")
            @test !isempty(PackageCompiler.glob(PackageCompiler.glob_pattern_lib(lib), private_libdir))
        end
        # `bundle_julia_libraries` reproduces this layout inside the bundle. Framework
        # builds are the exception: they keep the private libraries in `Frameworks/`.
        if !Base.DARWIN_FRAMEWORK
            @test private_libdir in (lib_dir, joinpath(lib_dir, "julia"))
        end
    end

    @testset "dump_preferences" begin
        mktempdir() do dir
            write(joinpath(dir, "Project.toml"), """
                [deps]
                Example = "7876af07-990d-54b4-ab0e-23690620f79a"
                """)
            write(joinpath(dir, "Manifest.toml"), """
                manifest_format = "2.0"

                [[deps.Example]]
                git-tree-sha1 = "46e44e869b4d90b96bd8ed1fdcf32244fddfb6cc"
                uuid = "7876af07-990d-54b4-ab0e-23690620f79a"
                version = "0.5.3"
                """)
            write(joinpath(dir, "LocalPreferences.toml"), """
                [Example]
                foo = 1
                """)
            load_path = copy(LOAD_PATH)
            prefs = PackageCompiler.TOML.parse(sprint(PackageCompiler.dump_preferences, dir))
            @test prefs == Dict("Example" => Dict("foo" => 1))
            @test LOAD_PATH == load_path
        end
    end

    @testset "base_sysimage_cache_path" begin
        cache_path(; kwargs...) = PackageCompiler.base_sysimage_cache_path(;
            cpu_target="native", sysimage_build_args=`-O1`, sysimage_source="src", kwargs...)
        path = cache_path()
        @test path == cache_path()
        @test path != cache_path(cpu_target="generic")
        @test path != cache_path(sysimage_build_args=`-O2`)
        @test path != cache_path(sysimage_source="different")
        @test endswith(path, "." * Libdl.dlext)
        # the cache lives in a scratch space of the (here temporary) depot
        @test startswith(path, new_depot)
        withenv("PACKAGECOMPILER_CACHE_BASE_SYSIMAGE" => "0") do
            @test cache_path() === nothing
        end

        cache_dir = mktempdir()
        keep, old = joinpath(cache_dir, "keep.so"), joinpath(cache_dir, "old.so")
        foreach(touch, (keep, old))
        stale_build_dir = mkdir(joinpath(cache_dir, "jl_stale"))
        PackageCompiler.prune_base_sysimage_cache(cache_dir, keep)
        @test isfile(keep) && isfile(old) && isdir(stale_build_dir)  # everything recent
        PackageCompiler.prune_base_sysimage_cache(cache_dir, keep; max_age=-1)
        @test readdir(cache_dir) == ["keep.so"]  # everything but the kept entry pruned
    end

    @testset "TerminalSpinners" begin
        TS = PackageCompiler.TerminalSpinners
        line_after(seconds) = TS.getline(TS.Spinner(start=time() - seconds, stream=IOBuffer()), "✔", :light_green)
        # Compile before the timed checks, so the time spent compiling doesn't round them up
        line_after(0)
        @test occursin("[02m:05s]", line_after(125))
        # Seconds that round up to a full minute carry into the minutes
        @test occursin("[01m:00s]", line_after(59.7))
        @test occursin("[05m:00s]", line_after(299.7))
        @test occursin("[01h:00m:00s]", line_after(3599.7))

        # An `IOBuffer` is not a TTY, so a spinner on it prints plain lines
        io = IOBuffer()
        spinner(; kw...) = TS.Spinner(; msg="working", stream=io, kw...)
        # The seconds vary between runs, so the checks compare output with them masked
        mask_seconds(out) = replace(out, r"00m:\d\ds" => "00m:SSs")
        printed() = mask_seconds(String(take!(io)))
        start = "- working\n"
        heartbeat = "- working (still running, 00m:SSs elapsed)\n"
        done = "- working (done in 00m:SSs)\n"
        failed = "- working (failed after 00m:SSs)\n"

        @test TS.spin(() -> 42, spinner()) == 42
        @test printed() == start * done

        @test_throws ErrorException TS.spin(() -> error("boom"), spinner())
        @test printed() == start * failed

        # On success the start line stays, as plain lines can't be erased, but no result line follows it
        TS.spin(() -> nothing, spinner(clear_on_finish=true))
        @test printed() == start
        @test_throws ErrorException TS.spin(() -> error("boom"), spinner(clear_on_finish=true))
        @test printed() == start * failed

        # While a step runs, heartbeat lines show that it is not stuck
        s = spinner(heartbeat_interval=0.1)
        TS.spin(() -> sleep(0.5), s)
        out = printed()
        @test startswith(out, start)
        @test occursin(heartbeat, out)
        @test endswith(out, done)
        @test !occursin('\e', out)
        @test s.timer === nothing

        s = spinner(heartbeat_interval=0.1)
        @test_throws ErrorException TS.spin(() -> (sleep(0.5); error("boom")), s)
        out = printed()
        @test occursin(heartbeat, out)
        @test endswith(out, failed)
        @test s.timer === nothing
        # The heartbeat stops with the step
        sleep(0.3)
        @test isempty(printed())

        # A log file shows each line while the step runs, not when the process exits
        log_path = tempname()
        logged() = mask_seconds(read(log_path, String))
        open(log_path, "w") do file
            TS.spin(spinner(stream=file, heartbeat_interval=0.1)) do
                @test logged() == start
                sleep(0.3)
                @test startswith(logged(), start * heartbeat)
            end
            @test endswith(logged(), done)
        end

        TS.spin(() -> sleep(0.3), spinner(silent=true, heartbeat_interval=0.1))
        @test isempty(printed())

        # In a terminal the spinner redraws its line and prints no plain lines
        TS.spin(() -> sleep(0.3), spinner(enabled=true, heartbeat_interval=0.1))
        out = printed()
        @test occursin("\e[", out)
        @test occursin("✔ [00m:SSs] working", out)
        @test !occursin("- working", out)
    end

    @testset "concurrent builds reuse the published base sysimage" begin
        withenv("PACKAGECOMPILER_CACHE_BASE_SYSIMAGE" => nothing) do
            cpu_target = "native"
            cache_path = PackageCompiler.base_sysimage_cache_path(; cpu_target, sysimage_build_args=``,
                sysimage_source=PackageCompiler.fresh_base_sysimage_source())
            # Hold the lock as a concurrent build would. Once the call reports that it waits,
            # publish an entry: the call must reuse it rather than build and replace it.
            lock = PackageCompiler.mkpidlock(cache_path * ".pidfile")
            logger = Test.TestLogger()
            task = @async Base.CoreLogging.with_logger(logger) do
                PackageCompiler.create_fresh_base_sysimage(; cpu_target, sysimage_build_args=``)
            end
            waiting() = any(l -> l.message isa AbstractString &&
                                 occursin("waiting for another process", l.message), logger.logs)
            try
                # A call that never waits builds its own sysimage, so give up eventually.
                timedwait(() -> waiting() || istaskdone(task), 300)
                @test waiting()
                write(cache_path, "published by another process")
            finally
                close(lock)
            end
            try
                @test fetch(task) == cache_path
                @test read(cache_path, String) == "published by another process"
            finally
                rm(cache_path; force=true)
            end
        end
    end

    @testset "distribution helpers" begin
        mktempdir() do source_dir
            destination = mktempdir()
            write(joinpath(source_dir, "LICENSE"), "license text")
            mkpath(joinpath(source_dir, "assets"))
            write(joinpath(source_dir, "assets", "data.txt"), "data")

            # Scalar regex matchers need to be wrapped as path components for Glob.glob.
            PackageCompiler.copy_package_files(
                source_dir, destination, Any[r"LICENSE", "assets/**"])
            @test read(joinpath(destination, "LICENSE"), String) == "license text"
            @test read(joinpath(destination, "assets", "data.txt"), String) == "data"
            @test_throws ArgumentError PackageCompiler.copy_package_files(
                source_dir, destination, ["../**"])
        end

        withenv("PACKAGECOMPILER_INHERITED_TEST" => "inherited",
                "JULIA_PROJECT" => "must-not-leak") do
            mktempdir() do dist_dir
                sysimage_path = joinpath(dist_dir, "lib", "julia", "sys." * Libdl.dlext)
                cmd = PackageCompiler.precompile_stdlibs_cmd(dist_dir, sysimage_path, "test-cpu")
                cmd_env = Dict(begin
                    key, value = split(entry, '='; limit=2)
                    key => value
                end for entry in cmd.env)
                @test cmd.exec[1] == joinpath(dist_dir, "bin", Base.julia_exename())
                @test cmd_env["PACKAGECOMPILER_INHERITED_TEST"] == "inherited"
                @test cmd_env["JULIA_CPU_TARGET"] == "test-cpu"
                @test !haskey(cmd_env, "JULIA_PROJECT")
            end
        end
    end

    tmp = mktempdir()

    if extended_tests in ("all", "sysimage")
        @testset "create_sysimage" begin
            new_project = mktempdir()
            old_project = Base.ACTIVE_PROJECT[]
            Base.ACTIVE_PROJECT[] = new_project
            try
                Pkg.add("Example")
            finally
                Base.ACTIVE_PROJECT[] = old_project
            end
            sysimage_path = joinpath(tmp, "sys." * Libdl.dlext)
            script = tempname()
            write(script, """
            script_func() = println(\"I am a script\")
            opt_during_sysimage = Base.JLOptions().opt_level
            print_opt() = println("opt: -O\$opt_during_sysimage")
            """)
            # Exercise sysimage compression on Julia versions that support it
            compress_sysimage = PackageCompiler.supports_sysimage_compression()
            create_sysimage(; sysimage_path,
                            project=new_project,
                            precompile_execution_file=joinpath(@__DIR__, "precompile_execution.jl"),
                            precompile_statements_file=joinpath.(@__DIR__, ["precompile_statements.jl",
                                                                          "precompile_statements2.jl"]),
                            script,
                            sysimage_build_args=`-O1`,
                            compress_sysimage,
                            show_timing=true)

            # Check we can load sysimage and that Example is available in Main
            str = read(`$(Base.julia_cmd()) -J $(sysimage_path) -e 'println(Example.hello("foo")); script_func(); print_opt()'`, String)
            @test occursin("Hello, foo", str)
            @test occursin("I am a script", str)
            @test occursin("opt: -O1", str)

            if !PackageCompiler.supports_sysimage_compression()
                @test_throws "requires Julia v1.13" create_sysimage(; sysimage_path,
                                                                    project=new_project,
                                                                    compress_sysimage=true)
            end
        end
    end

    @testset "create_app" begin
        # Test creating an app
        app_source_dir = joinpath(@__DIR__, "..", "examples/MyApp/")
        app_compiled_dir = joinpath(tmp, "MyAppCompiled")
        if app_configuration == "all" && is_slow_ci
            @warn "Skipping the (incremental=false, filter_stdlibs=false) test because this is \"slow CI\""
            @test_skip false
        end
        @testset for (incremental, filter) in app_configurations()
            @info "starting: create_app testset" incremental filter
            tmp_app_source_dir = joinpath(tmp, "MyApp")
            cp(app_source_dir, tmp_app_source_dir)
            try
            create_app(tmp_app_source_dir, app_compiled_dir; incremental=incremental, force=true, filter_stdlibs=filter, include_lazy_artifacts=true,
                       precompile_execution_file=joinpath(app_source_dir, "precompile_app.jl"),
                       executables=["MyApp" => "julia_main",
                                    "SecondApp" => "second_main",
                                    "ReturnType" => "wrong_return_type",
                                    "Error" => "erroring",
                                    "Undefined" => "undefined",
                                    ],
                       show_timing=true)
            finally
            rm_with_retry(tmp_app_source_dir; recursive=true)
            # Get rid of some local state
            rm_with_retry(joinpath(new_depot, "packages"); recursive=true, force=true)
            rm_with_retry(joinpath(new_depot, "compiled"); recursive=true, force=true)
            # The C compiler artifact takes most of a minute to download on Windows
            # and the app never uses it, so keep it for the next build.
            compiler_hash = PackageCompiler.Artifacts.artifact_hash("mingw-w64",
                joinpath(pkgdir(PackageCompiler), "Artifacts.toml"))
            artifacts_dir = joinpath(new_depot, "artifacts")
            for name in (isdir(artifacts_dir) ? readdir(artifacts_dir) : String[])
                name == string(compiler_hash) && continue
                rm_with_retry(joinpath(artifacts_dir, name); recursive=true, force=true)
            end
            end # try
            if !incremental
                # the build should have left a base sysimage in the cache
                cache_dir = dirname(PackageCompiler.base_sysimage_cache_path(
                    cpu_target="native", sysimage_build_args=``, sysimage_source=""))
                @test any(endswith("." * Libdl.dlext), readdir(cache_dir))
            end
            test_load_path = mktempdir()
            test_depot_path = mktempdir()
            app_path(app_name) = abspath(app_compiled_dir, "bin", app_name * (Sys.iswindows() ? ".exe" : ""))
            app_output = withenv("JULIA_DEPOT_PATH" => test_depot_path, "JULIA_LOAD_PATH" => test_load_path) do
                read(`$(app_path("MyApp")) I get --args áéíóú --julia-args --threads=3 --check-bounds=yes -O1`, String)
            end

            # Check stdlib filtering
            if filter == true
                @test !(occursin("LinearAlgebra", app_output))
            else
                @test occursin("LinearAlgebra", app_output)
            end
            # Check dependency run
            @test occursin("Example.domath", app_output)
            # Check PROGRAM_FILE
            @test occursin("Base.PROGRAM_FILE = $(repr(app_path("MyApp")))", app_output)
            # Check jll package runs
            @test occursin("Hello, World!", app_output)
            # Check artifact runs
            @test occursin("Artifact printed: Hello, World!", app_output)
            # Check artifact gets run from the correct place
            @test occursin("HelloWorld artifact at $(realpath(app_compiled_dir))", app_output)
            # Check ARGS
            @test occursin("""ARGS = ["I", "get", "--args", "áéíóú"]""", app_output)
            # Check julia-args
            @test occursin("(Base.JLOptions()).opt_level = 1", app_output)
            # From Julia 1.12, --threads=3 adds 1 interactive thread
            expected_threads = VERSION >= v"1.12-" ? 4 : 3
            @test occursin("(Base.JLOptions()).nthreads = $expected_threads", app_output)
            @test occursin("(Base.JLOptions()).check_bounds = 1", app_output)
            # Check transitive inclusion of dependencies
            @test occursin("is_crayons_loaded() = true", app_output)
            # Check app is precompiled in a normal process
            @test occursin("outputo: ok", app_output)
            @test occursin("myrand: ok", app_output)
            # Check env-provided depot and load paths are accepted
            @test occursin("DEPOT_PATH = [\"$(escape_string(test_depot_path))", app_output)
            @test occursin("LOAD_PATH = [\"$(escape_string(test_load_path))", app_output)
            # Check distributed
            @test occursin("n = 20000000", app_output)
            @test occursin("From worker 2:\t8", app_output)
            @test occursin("From worker 3:\t8", app_output)
            @test occursin("From worker 4:\t8", app_output)
            @test occursin("From worker 5:\t8", app_output)


            @test occursin("LLVMExtra path: ok!", app_output)
            @test occursin("micromamba_jll path: ok!", app_output)

            # Test second app
            app_output = read(`$(app_path("SecondApp"))`, String)
            @test occursin("Hello from second main", app_output)

            io = IOBuffer()
            p = run(pipeline(ignorestatus(`$(app_path("ReturnType"))`), stderr=io;))
            @test occursin("ERROR: expected a Cint return value from function MyApp.wrong_return_type", String(take!(io)))
            @test p.exitcode == 1

            io = IOBuffer()
            p = run(pipeline(ignorestatus(`$(app_path("Error"))`), stderr=io;))
            @test occursin("MethodError: no method matching +(", String(take!(io)))
            @test p.exitcode == 1

            io = IOBuffer()
            p = run(pipeline(ignorestatus(`$(app_path("Undefined"))`), stderr=io;))
            str = String(take!(io))
            @test all(occursin(str), ["UndefVarError:", "undefined", "not defined"])
            @test p.exitcode == 1
            @info "done: create_app testset" incremental filter
        end
    end # testset

    if !is_slow_ci && extended_tests in ("all", "distribution")
        @testset "create_distribution" begin
            dist_source_dir = joinpath(@__DIR__, "..", "examples/MyApp/")
            tmp_dist_source_dir = joinpath(tmp, "MyAppDistSource")
            cp(dist_source_dir, tmp_dist_source_dir)
            ctx = PackageCompiler.create_pkg_context(tmp_dist_source_dir)
            expected_names = setdiff(collect(keys(ctx.env.project.deps)), PackageCompiler._STDLIBS)
            dist_target_dir = joinpath(tmp, "CustomJulia")
            try
                create_distribution(tmp_dist_source_dir, dist_target_dir;
                                    force=true,
                                    include_lazy_artifacts=true)
            finally
                rm_with_retry(tmp_dist_source_dir; recursive=true)
                rm_with_retry(joinpath(new_depot, "packages"); recursive=true, force=true)
                rm_with_retry(joinpath(new_depot, "compiled"); recursive=true, force=true)
                rm_with_retry(joinpath(new_depot, "artifacts"); recursive=true, force=true)
            end
            julia_bin = joinpath(dist_target_dir, "bin", Base.julia_exename())
            output = withenv("JULIA_DEPOT_PATH" => nothing,
                             "JULIA_LOAD_PATH" => nothing,
                             "JULIA_PROJECT" => nothing) do
                read(`$(julia_bin) --startup-file=no -e 'using MyApp, Example; print(Example.hello("distribution"))'`, String)
            end
            @test occursin("Hello, distribution", output)
            # Precompiling a package outside the sysimage must be able to link a pkgimage
            pkg_dir = joinpath(tmp, "DistPkg")
            mkpath(joinpath(pkg_dir, "DistLinkTest", "src"))
            write(joinpath(pkg_dir, "DistLinkTest", "Project.toml"),
                  "name = \"DistLinkTest\"\nuuid = \"7f5a3a1e-1111-4b8b-9f0a-0123456789ab\"\n")
            write(joinpath(pkg_dir, "DistLinkTest", "src", "DistLinkTest.jl"), "module DistLinkTest; f() = 42; end\n")
            dist_depot = mktempdir()
            code = "push!(LOAD_PATH, $(repr(pkg_dir))); using DistLinkTest; print(DistLinkTest.f())"
            output = withenv("JULIA_DEPOT_PATH" => dist_depot,
                             "JULIA_LOAD_PATH" => nothing,
                             "JULIA_PROJECT" => nothing) do
                read(`$(julia_bin) --startup-file=no -e $code`, String)
            end
            @test output == "42"
            compiled_dir = joinpath(dist_depot, "compiled", "v$(VERSION.major).$(VERSION.minor)", "DistLinkTest")
            @test any(endswith("." * Libdl.dlext), readdir(compiled_dir))
            stdlib_version_dir = joinpath(dist_target_dir, "share", "julia", "stdlib", string('v', VERSION.major, '.', VERSION.minor))
            for name in expected_names
                project_path = joinpath(stdlib_version_dir, name, "Project.toml")
                stub_path = joinpath(stdlib_version_dir, name, "src", string(name, ".jl"))
                @test isfile(project_path)
                @test isfile(stub_path)
            end
        end
    end

    if !is_slow_ci && extended_tests in ("all", "library")
        @testset "create_library" begin
            # Test library creation
            lib_source_dir = joinpath(@__DIR__, "..", "examples/MyLib")
            lib_target_dir = joinpath(tmp, "MyLibCompiled")

            # Exercise nonincremental library creation with filtered stdlibs.
            incremental = false

            filter = true
            lib_name = "inc"

            tmp_lib_src_dir = joinpath(tmp, "MyLib")
            cp(lib_source_dir, tmp_lib_src_dir)
            create_library(tmp_lib_src_dir, lib_target_dir; incremental=incremental, force=true, filter_stdlibs=filter,
                           precompile_execution_file=joinpath(lib_source_dir, "build", "generate_precompile.jl"),
                           precompile_statements_file=joinpath(lib_source_dir, "build", "additional_precompile.jl"),
                           lib_name=lib_name, version=v"1.0.0", compat_level="patch",
                           show_timing=true)
            @test !isfile(splitext(PackageCompiler.default_julia_init())[1] * ".o")
            rm_with_retry(tmp_lib_src_dir; recursive=true)
        end
    end

    # Test creating an empty sysimage
    if !is_slow_ci && extended_tests in ("all", "sysimage")
        @testset "create_empty_sysimage" begin
            empty_tmp = mktempdir()
            sysimage_path = joinpath(empty_tmp, "empty." * Libdl.dlext)
            foreach(x -> touch(joinpath(empty_tmp, x)), ["Project.toml", "Manifest.toml"])

            # Exercise a nonincremental empty sysimage with filtered stdlibs.
            incremental = false

            create_sysimage(String[]; sysimage_path, incremental, filter_stdlibs=true, project=empty_tmp)
            hello = read(`$(Base.julia_cmd()) -J $(sysimage_path) -e 'print("hello, world")'`, String)
            @test hello == "hello, world"
        end

        # On Julia 1.11 `precompilepkgs` silently compiled nothing under the
        # base sysimage, which does not contain FileWatching (#1134)
        @testset "ensurecompiled under fresh base sysimage" begin
            downloads_tmp = mktempdir()
            write(joinpath(downloads_tmp, "Project.toml"), """
                [deps]
                Downloads = "f43a241f-c20a-4ad4-852c-f6b1247861c6"
                """)
            old_project = Base.ACTIVE_PROJECT[]
            Base.ACTIVE_PROJECT[] = downloads_tmp
            try
                Pkg.instantiate()
            finally
                Base.ACTIVE_PROJECT[] = old_project
            end
            # reuses the base sysimage cached by the nonincremental builds above
            base_sysimage = PackageCompiler.create_fresh_base_sysimage(; cpu_target="native", sysimage_build_args=``)
            # NetworkOptions is only an indirect dependency of the project
            netopts = Base.PkgId(Base.UUID("ca575930-c2e3-43a9-ace4-1e988b2c1908"), "NetworkOptions")
            PackageCompiler.ensurecompiled(downloads_tmp, [netopts], base_sysimage)
            code = """
                pkg = Base.PkgId(Base.UUID("$(netopts.uuid)"), "NetworkOptions")
                print(Base.isprecompiled(pkg))
                """
            cmd = `$(PackageCompiler.get_julia_cmd()) --sysimage=$base_sysimage -e $code`
            cmd = addenv(cmd, "JULIA_LOAD_PATH" => "$downloads_tmp$(Sys.iswindows() ? ';' : ':')@stdlib")
            @test read(cmd, String) == "true"
        end

        # Dependencies only reachable through a package in the base sysimage must be
        # precompiled too. FileWatching is in the default sysimage, so pretend it
        # depends on NetworkOptions, which (since Julia 1.11) is not.
        @testset "ensurecompiled through sysimage packages" begin
            netopts = Base.PkgId(Base.UUID("ca575930-c2e3-43a9-ace4-1e988b2c1908"), "NetworkOptions")
            if !Base.in_sysimage(netopts)
                tmp = mktempdir()
                write(joinpath(tmp, "Project.toml"), """
                    [deps]
                    FileWatching = "7b1f6079-737a-58dc-b8bc-7a2ca5c1b5ee"
                    """)
                write(joinpath(tmp, "Manifest.toml"), """
                    julia_version = "$VERSION"
                    manifest_format = "2.0"

                    [[deps.FileWatching]]
                    deps = ["NetworkOptions"]
                    uuid = "7b1f6079-737a-58dc-b8bc-7a2ca5c1b5ee"

                    [[deps.NetworkOptions]]
                    uuid = "$(netopts.uuid)"
                    """)
                ctx = PackageCompiler.create_pkg_context(tmp)
                pkgids = PackageCompiler.package_ids_for_sysimage(ctx, ["FileWatching"];
                                                                  include_transitive_dependencies=true)
                sysimage = unsafe_string(Base.JLOptions().image_file)
                code = """
                    pkg = Base.PkgId(Base.UUID("$(netopts.uuid)"), "NetworkOptions")
                    print(Base.isprecompiled(pkg))
                    """
                cmd = `$(PackageCompiler.get_julia_cmd()) --sysimage=$sysimage -e $code`
                # an empty depot, so that there is no cache from before
                depot = mktempdir()
                cmd = addenv(cmd, "JULIA_LOAD_PATH" => "$tmp$(Sys.iswindows() ? ';' : ':')@stdlib",
                             "JULIA_DEPOT_PATH" => depot)
                withenv("JULIA_DEPOT_PATH" => depot) do
                    @test read(cmd, String) == "false"
                    PackageCompiler.ensurecompiled(tmp, pkgids, sysimage)
                    @test read(cmd, String) == "true"
                end
            end
        end
    end

    @testset "Workspace bundling" begin
        ctx = PackageCompiler.create_pkg_context(joinpath(@__DIR__, "subproject"))
        pkgs = PackageCompiler.load_all_deps(ctx)
        # on >=1.12; don't load the full workspace
        # on <1.12; it doesn't know it is in a workspace
        @test length(pkgs) == 1
        @test only(pkgs).name == "Example"

        # Requested packages are included even when explicit transitive loading is disabled.
        pkgids = PackageCompiler.package_ids_for_sysimage(ctx, ["Example"];
                                                          include_transitive_dependencies=false)
        @test only(pkgids).name == "Example"
    end

    @test applicable(create_sysimage, "Example")

    header_files = String[]
    missing_project = joinpath(mktempdir(), "missing")
    @test_throws ErrorException create_library(missing_project, tempname(); header_files)
    @test isempty(header_files)
end
