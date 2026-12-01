using Git
using Test

import JLLWrappers

get_env(name) = get(ENV, name, nothing)
const orig_libpath     = deepcopy(get_env(JLLWrappers.LIBPATH_env))
const orig_execpath    = deepcopy(get_env("GIT_EXEC_PATH"))
const orig_cainfo      = deepcopy(get_env("GIT_SSL_CAINFO"))
const orig_templatedir = deepcopy(get_env("GIT_TEMPLATE_DIR"))

function withtempdir(f::Function)
    mktempdir() do tmp_dir
        cd(tmp_dir) do
            f(tmp_dir)
        end
    end
    return nothing
end

@testset "Git.jl" begin
    withtempdir() do tmp_dir
        @test !isdir("Git.jl")
        @test !isfile(joinpath("Git.jl", "Project.toml"))
        run(`$(git()) clone --quiet https://github.com/JuliaVersionControl/Git.jl`)
        @test isdir("Git.jl")
        @test isfile(joinpath("Git.jl", "Project.toml"))
    end

    withtempdir() do tmp_dir
        @test !isdir("Git.jl")
        @test !isfile(joinpath("Git.jl", "Project.toml"))
        run(git(["clone", "--quiet", "https://github.com/JuliaVersionControl/Git.jl"]))
        @test isdir("Git.jl")
        @test isfile(joinpath("Git.jl", "Project.toml"))
    end

    # git-lfs tests
    withtempdir() do tmp_dir
        rname = "repo-with-large-file-storage"
        @test !isdir(rname)
        @test !isfile(joinpath(rname, "LargeFile.zip"))
        run(`$(git()) clone --quiet https://github.com/Apress/repo-with-large-file-storage`)
        run(pipeline(`$(git()) -C $rname lfs install --local`; stdout=devnull))
        run(pipeline(`$(git()) -C $rname lfs pull`; stdout=devnull))
        @test isdir(rname)
        @test isfile(joinpath(rname, "LargeFile.zip"))
        # Test filesize to make sure we got real file and not small LFS pointer file
        @test filesize(joinpath(rname, "LargeFile.zip")) > 10^6
    end
end

@testset "Safety" begin
    # Make sure `git` commands don't leak environment variables
    @test orig_libpath == get_env(JLLWrappers.LIBPATH_env)
    @test orig_execpath == get_env("GIT_EXEC_PATH")
    @test orig_cainfo == get_env("GIT_SSL_CAINFO")
    @test orig_templatedir == get_env("GIT_TEMPLATE_DIR")
end

# https://github.com/JuliaVersionControl/Git.jl/issues/41
@testset "CA roots" begin
    cainfo(cmd) = only(e[length("GIT_SSL_CAINFO=")+1:end] for e in cmd.env
                       if startswith(e, "GIT_SSL_CAINFO="))
    if Sys.iswindows()
        @test_skip false
    else
        withenv("GIT_SSL_CAINFO" => nothing, "JULIA_SSL_CA_ROOTS_PATH" => "/my/ca.pem") do
            @test cainfo(git()) == "/my/ca.pem"
        end
        withenv("GIT_SSL_CAINFO" => "/user/ca.pem", "JULIA_SSL_CA_ROOTS_PATH" => "/my/ca.pem") do
            @test cainfo(git()) == "/user/ca.pem"
        end
    end
end

@testset "env keyword" begin
    envdict(cmd) = Dict(String(k) => String(v) for (k, v) in (split(e, '='; limit = 2) for e in cmd.env))
    sep = JLLWrappers.pathsep
    LIBPATH_env = JLLWrappers.LIBPATH_env
    # Directories Git.jl prepends to PATH and the library path
    bin_dirs = unique(vcat(Git.git_bin_dirs(), Sys.iswindows() ? Git.git_lib_dirs() : String[]))
    lib_dirs = unique(Git.git_lib_dirs())

    # Default: `ENV` is the base and the environment is always set
    cmd = git()
    @test cmd.env !== nothing
    @test get(envdict(cmd), "HOME", nothing) == get(ENV, "HOME", nothing)

    withenv("CANARY_SECRET" => "x") do
        @test envdict(git())["CANARY_SECRET"] == "x"

        home = mktempdir()
        cmd = git(["version"]; env = Dict("HOME" => home))
        e = envdict(cmd)
        # Nothing from `ENV` leaks through
        @test !haskey(e, "CANARY_SECRET")
        @test e["HOME"] == home
        allowed = ["HOME", "PATH", LIBPATH_env, "GIT_EXEC_PATH", "GIT_TEMPLATE_DIR",
                   "GIT_SSL_CAINFO", "GIT_SSL_CAPATH", "JLL_DYLD_FALLBACK_LIBRARY_PATH"]
        @test issubset(keys(e), allowed)
        # PATH and the library path have only the JLL (and system) directories since `env`
        # has neither
        @test split(e["PATH"], sep) == (Sys.iswindows() ? bin_dirs : vcat(bin_dirs, "/usr/bin", "/bin"))
        Sys.iswindows() || @test split(e[LIBPATH_env], sep) == lib_dirs
        # The command works (no dyld/ld.so errors)
        @test startswith(readchomp(cmd), "git version")
        exec_path = readchomp(git(["--exec-path"]; env = Dict("HOME" => home)))
        if !Sys.iswindows()
            @test startswith(exec_path, Git.Git_jll.artifact_dir)
            @test isfile(joinpath(exec_path, "git-remote-https"))
        end

        # PATH and the library path from `env` come after the JLL directories
        e = envdict(git(; env = Dict("PATH" => "/my/bin", LIBPATH_env => "/my/lib")))
        if Sys.iswindows()
            @test split(e["PATH"], sep) == vcat(bin_dirs, "/my/lib")
        else
            @test split(e["PATH"], sep) == vcat(bin_dirs, "/my/bin")
            @test split(e[LIBPATH_env], sep) == vcat(lib_dirs, "/my/lib")
        end

        # adjust_PATH/adjust_LIBPATH = false leave the variables from `env` alone
        # (On Windows LIBPATH_env is PATH, so there is only one variable to check.)
        e = envdict(git(; env = Dict("PATH" => "/my/bin", LIBPATH_env => "/my/lib"),
                          adjust_PATH = false, adjust_LIBPATH = false))
        if Sys.iswindows()
            @test e["PATH"] == "/my/lib"
        else
            @test e["PATH"] == "/my/bin"
            @test e[LIBPATH_env] == "/my/lib"
        end
        # Only one of them; on Windows both kinds of directories go into PATH
        e = envdict(git(; env = Dict("PATH" => "/my/bin"), adjust_LIBPATH = false))
        @test split(e["PATH"], sep) == vcat(unique(Git.git_bin_dirs()), "/my/bin")
        Sys.iswindows() || @test !haskey(e, LIBPATH_env)
        e = envdict(git(; env = Dict("PATH" => "/my/bin"), adjust_PATH = false))
        if Sys.iswindows()
            @test split(e["PATH"], sep) == vcat(lib_dirs, "/my/bin")
        else
            @test e["PATH"] == "/my/bin"
            @test split(e[LIBPATH_env], sep) == lib_dirs
        end
        e = envdict(git(; env = Dict{String,String}(), adjust_PATH = false, adjust_LIBPATH = false))
        @test !haskey(e, "PATH")
        @test !haskey(e, LIBPATH_env)

        # The cmd can still be extended with addenv
        @test envdict(addenv(git(; env = Dict{String,String}()), "FOO" => "bar"))["FOO"] == "bar"

        if !Sys.iswindows()
            # GIT_SSL_CAINFO/GIT_SSL_CAPATH are read from `env`, not `ENV`
            withenv("GIT_SSL_CAINFO" => "/env/ca.pem") do
                e = envdict(git(; env = Dict("GIT_SSL_CAINFO" => "/x")))
                @test e["GIT_SSL_CAINFO"] == "/x"
                @test !haskey(e, "GIT_SSL_CAPATH")
                e = envdict(git(; env = Dict{String,String}()))
                @test get(e, "GIT_SSL_CAINFO", nothing) != "/env/ca.pem"
            end
        end

        # HTTPS with a minimal environment (Windows networking needs SYSTEMROOT)
        min_env = Dict("HOME" => home, "GIT_TERMINAL_PROMPT" => "0")
        Sys.iswindows() && (min_env["SYSTEMROOT"] = ENV["SYSTEMROOT"])
        @test success(git(["ls-remote", "--heads", "https://github.com/JuliaVersionControl/Git.jl"];
                          env = min_env))
    end
end

# This makes sure the work around for the SIP restrictions on macOS
# (<https://github.com/JuliaVersionControl/Git.jl/issues/40>) works correctly.  While SIP is
# a macOS-specific issue, it's good to exercise this code path everywhere.
@testset "SIP workaround" begin
    gitd(dir, cmd; stdout=Base.stdout, stderr=Base.stderr) =
        success(pipeline(`$(git()) -C $(dir) -c "user.name=a" -c "user.email=b@c" $(cmd)`;
                         stdout, stderr))
    branch = "dev"
    mktempdir() do dir1; mktempdir() do dir2;
        @test gitd(dir1, `init --bare --quiet --initial-branch $(branch)`)
        @test gitd(dir2, `init --quiet --initial-branch $(branch)`)
        open(joinpath(dir2, "README"); write=true) do io
            println(io, "test")
        end
        @test gitd(dir2, `add --all`)
        @test gitd(dir2, `commit --quiet -m test`)
        @test gitd(dir2, `remote add origin file://$(dir1)`)
        @test gitd(dir2, `push --quiet --set-upstream origin $(branch)`)
        dir1_io, dir2_io = IOBuffer(), IOBuffer()
        @test gitd(dir1, `log`; stdout=dir1_io)
        @test gitd(dir2, `log`; stdout=dir2_io)
        # Make sure the logs are the same for the two repositories
        dir1_log, dir2_log = String.(take!.((dir1_io, dir2_io)))
        @test !isempty(dir1_log) === !isempty(dir2_log) === true
        @test dir1_log == dir2_log
    end; end
end

# https://github.com/JuliaVersionControl/Git.jl/issues/51
@testset "OpenSSH integration" begin
    ssh_privkey = get(ENV, "CI_READONLY_DEPLOYKEY_FOR_CI_TESTSUITE_PRIVATEKEY", "")
    if !isempty(ssh_privkey)
        @info "CI private key available, so running the OpenSSH test..."
        mktempdir() do sshprivkeydir
            privkey_filepath = joinpath(sshprivkeydir, "my_private_key")
            open(privkey_filepath, "w") do io
                println(io, ssh_privkey)
            end # open
            # We need to chmod our private key to 600, or SSH will ignore it.
            chmod(privkey_filepath, 0o600)

            # ssh_verbose = "-vvv" # comment this line back out when you are finished debugging
            ssh_verbose = "" # uncomment this line when you are finished debugging

            withenv("GIT_SSH_COMMAND" => "ssh $(ssh_verbose) -i \"$(privkey_filepath)\"") do
                withtempdir() do workdir
                    @test !isdir("Git.jl")
                    @test !isfile(joinpath("Git.jl", "Project.toml"))
                    # We use `run()` so that we can see the stdout and stderr in the CI logs:
                    proc = run(`$(git()) clone --depth=1 git@github.com:JuliaVersionControl/Git.jl.git`)
                    @test success(proc)
                    @test isdir("Git.jl")
                    @test isfile(joinpath("Git.jl", "Project.toml"))
                end # withtempdir/workdir
            end # withenv
        end # withtempdir/sshprivkeydir
    else
        # Mark this test as skipped if we are not running in CI
        @test_skip false
    end # if
end # testset
