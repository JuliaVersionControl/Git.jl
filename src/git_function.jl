using OpenSSH_jll: OpenSSH_jll
using Git_LFS_jll: Git_LFS_jll
using JLLWrappers: pathsep, LIBPATH_env

"""
    git(; env = ENV, adjust_PATH::Bool = true, adjust_LIBPATH::Bool = true) -> Cmd

Return a `Cmd` for running Git.

## Example

```julia
julia> run(`\$(git()) clone https://github.com/JuliaRegistries/General`)
```

This can equivalently be written with explicitly split arguments as

```
julia> run(git(["clone", "https://github.com/JuliaRegistries/General"]))
```

to bypass the parsing of the command string.

## Keyword arguments

- `env`: the environment the returned command is built from. The environment of the
  returned `Cmd` (`cmd.env`) is exactly `env` plus the variables the bundled Git needs to
  run (`GIT_EXEC_PATH`, `GIT_TEMPLATE_DIR`, certificate authority roots, and `PATH` and
  the library search path with the JLL directories prepended to the values in `env`).
  Nothing else is inherited from the parent process. If `env` has no `PATH`, the JLL
  directories are followed by the system directories `/usr/bin:/bin` (not on Windows).
  Every input Git.jl consults is read from `env` rather than from `ENV`, in particular
  `PATH`, the library search path variable, and `GIT_SSL_CAINFO`/`GIT_SSL_CAPATH`. Use
  this to run Git without handing it the whole environment of the Julia process, e.g.
  ```julia
  git(["fetch", "origin"]; env = Dict("HOME" => home, "GIT_TERMINAL_PROMPT" => "0"))
  ```
  More variables can be added to the returned command with `addenv`.
- `adjust_PATH`: whether to prepend the directories of the bundled executables to `PATH`.
  If `false`, `PATH` is passed on from `env` unchanged.
- `adjust_LIBPATH`: whether to prepend the directories of the bundled libraries to the
  library search path (`$(LIBPATH_env)` on this platform). If `false`, it is passed on
  from `env` unchanged.
"""
function git(; env::AbstractDict = ENV, adjust_PATH::Bool = true, adjust_LIBPATH::Bool = true)
    base = Dict{String,String}(String(k) => String(v) for (k, v) in env)

    @static if !Sys.iswindows()
        root = Git_jll.artifact_dir

        libexec = joinpath(root, "libexec")
        libexec_git_core = joinpath(libexec, "git-core")

        share = joinpath(root, "share")
        share_git_core = joinpath(share, "git-core")
        share_git_core_templates = joinpath(share_git_core, "templates")

        base["GIT_EXEC_PATH"]    = libexec_git_core
        base["GIT_TEMPLATE_DIR"] = share_git_core_templates
        merge!(base, ssl_ca_env(env))

        @static if Sys.isapple()
            # This is needed to work around System Integrity Protection (SIP) restrictions
            # on macOS.  See <https://github.com/JuliaVersionControl/Git.jl/issues/40> for
            # more details.
            base["JLL_DYLD_FALLBACK_LIBRARY_PATH"] = Git_jll.LIBPATH[]
        end
    end

    path = adjust_PATH ? git_bin_dirs() : String[]
    libpath = adjust_LIBPATH ? git_lib_dirs() : String[]
    @static if Sys.iswindows() # LIBPATH_env == "PATH"
        prepend_path!(base, "PATH", vcat(path, libpath))
    else
        if adjust_PATH && isempty(get(base, "PATH", ""))
            # With no `PATH` in `env`, keep the system directories after the JLL ones,
            # like the default search path used when `PATH` is unset. They are needed by
            # e.g. the `git` wrapper script on macOS (`dirname`, `readlink`, ...).
            base["PATH"] = DEFAULT_PATH
        end
        prepend_path!(base, "PATH", path)
        prepend_path!(base, LIBPATH_env, libpath)
    end

    # Not `Git_jll.git()`: its environment is a copy of `ENV`, which is replaced anyway.
    return setenv(Cmd([Git_jll.git_path]), base)
end

# Search path used when `env` has no `PATH` (cf. `_PATH_DEFPATH` in `<paths.h>`).
const DEFAULT_PATH = "/usr/bin:/bin"

# Prepend `dirs` to the search path variable `var` in `env`. Nothing is changed if `dirs`
# is empty.
function prepend_path!(env::Dict{String,String}, var::String, dirs::Vector{String})
    isempty(dirs) && return env
    value = get(env, var, "")
    @static if Sys.iswindows()
        # Environment variable names are case-insensitive on Windows, so `env` may have
        # e.g. `Path` instead of `PATH`. Replace all spellings by a single `var`.
        isvar(k) = uppercase(k) == uppercase(var)
        for (k, v) in env
            isempty(value) && isvar(k) && (value = v)
        end
        filter!(((k, _),) -> !isvar(k), env)
    end
    entries = vcat(dirs, split(value, pathsep))
    env[var] = join(unique!(filter!(!isempty, entries)), pathsep)
    return env
end

# Directories of the bundled executables, in order of precedence.
function git_bin_dirs()
    dirs = String[]
    # Add git-lfs
    if Git_LFS_jll.is_available()
        push!(dirs, dirname(Git_LFS_jll.git_lfs_path))
    end
    push!(dirs, dirname(Git_jll.git_path))
    # Use OpenSSH from the JLL: <https://github.com/JuliaVersionControl/Git.jl/issues/51>.
    if !Sys.iswindows() && OpenSSH_jll.is_available()
        push!(dirs, dirname(OpenSSH_jll.ssh_path))
    end
    return dirs
end

# Directories of the bundled libraries, in order of precedence.
function git_lib_dirs()
    dirs = copy(Git_jll.LIBPATH_list)
    if !Sys.iswindows() && OpenSSH_jll.is_available()
        append!(dirs, OpenSSH_jll.LIBPATH_list)
    end
    return dirs
end

"""
    ssl_ca_env(env = ENV) -> Dict{String,String}

Environment variables pointing Git at the certificate authority roots to use.

An explicit `GIT_SSL_CAINFO` or `GIT_SSL_CAPATH` in `env` is respected (nothing is
returned and Git's own handling applies). Otherwise the location is taken from
`NetworkOptions.ca_roots_path()`, which honours `JULIA_SSL_CA_ROOTS_PATH`, `SSL_CERT_FILE`
and `SSL_CERT_DIR` (read from the environment of the Julia process, not from `env`), then
the system certificate bundle, and finally falls back to the bundle shipped with Julia. A
directory is passed as `GIT_SSL_CAPATH`, a file as `GIT_SSL_CAINFO`.
"""
function ssl_ca_env(env::AbstractDict = ENV)
    ca_env = Dict{String,String}()
    if !isempty(get(env, "GIT_SSL_CAINFO", "")) || !isempty(get(env, "GIT_SSL_CAPATH", ""))
        return ca_env
    end
    ca_roots = NetworkOptions.ca_roots_path()
    # Defensive: `ca_roots_path()` is documented to always return a path, but leave Git's
    # defaults alone if no path is available.
    (ca_roots === nothing || isempty(ca_roots)) && return ca_env
    if isdir(ca_roots)
        ca_env["GIT_SSL_CAPATH"] = ca_roots
    else
        ca_env["GIT_SSL_CAINFO"] = ca_roots
    end
    return ca_env
end

"""
    git(args::AbstractVector{<:AbstractString}; kwargs...) -> Cmd

Return a `Cmd` for running Git with the arguments `args`. See [`git()`](@ref) for the
keyword arguments.
"""
function git(args::AbstractVector{<:AbstractString}; kwargs...)
    cmd = git(; kwargs...)
    append!(cmd.exec, args)
    return cmd
end
