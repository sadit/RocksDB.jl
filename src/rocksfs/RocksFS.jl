"""
    RocksFS

A file system emulated on RocksDB: keys are paths, values are the files' contents. Almost everything is a file or part
of one; contents are bytes (JSON most of the time, but anything: text, raw vectors).

- **Paths** are text: `/users/u01/account.json`. They start with `/`, never end with one, and every component uses a
  fixed alphabet (letters, digits, `.`, `_`, `-`), so nothing a visitor types reaches a path raw.
- **A name says what it is**: a file name is a stem, a dot and an extension of 1 to 16 letters or digits
  (`account.json`, `001.json`, `v.f32`); a directory name has no dot (`users`, `u01`), or it ends in `.dir`, and then
  its stem can have dots (`v1.2.dir`). So a path is the path of a file or of a directory by its text alone, never
  both, and no write has to read the base to keep it that way.
- **Directories are implicit**: a directory exists while some file lives under it (as in git). Since RocksDB keeps
  keys sorted, a directory is a key prefix: `readdir` walks the prefix jumping from one child to the next with a
  `seek`, and `rm(…; recursive=true)` is one range deletion.
- **Batches**: several `write` and `rm` go together in one atomic RocksDB write batch (`batch(fs) do b … end`); all of
  them are applied or none is. A write reads nothing.
- **Mount points**: a directory can be mounted on its own column family (`mount!`), for instance to give vectors
  another compression. Inside its family the keys are relative to the mount point. Batches span mounts atomically.
- **One writer**: RocksDB lets one process write; in it, writes are serialized by a lock. Another process can open
  the same base read-only.
- **Dumps**: `RocksFS.dump` writes a tree, or a directory of it, as tar.zst parts and a manifest (reproducible);
  `RocksFS.load` makes a new base from one and `import!` replaces a directory of a running tree with one, both by
  ingesting SST files; `checkpoint` copies a whole base inside the machine.

Tier 3 of RocksDB.jl, over Tier 2 (`DB`, `WriteBatch`, `DBIterator`, `Snapshot`, `SstFileWriter`, `ingest!`, ...):
`using RocksDB.RocksFS`. `batch`, `compact!` and `checkpoint` are methods of RocksDB's functions of those names, so
`using RocksDB, RocksDB.RocksFS` brings no clash.
"""
module RocksFS

import ..RocksDB
import ..RocksDB: batch, compact!, checkpoint
import SHA, CRC32c, TOML, Zstd_jll

export FS, FSError, openfs, isvalidname, isfilename, isdirname, batch, scan, filepaths, find, glob, mount!, mounts,
       backup, compact!, eachfile, import!, checkpoint, invalidpaths
                                                     # `dump` and `load` are not exported: call them RocksFS.dump, RocksFS.load

"""
    FSError(op, path, msg)

What a RocksFS operation throws when the path is invalid, missing, of the wrong kind, or the base is read-only.
"""
struct FSError <: Exception
    op::Symbol
    path::String
    msg::String
end
Base.showerror(io::IO, e::FSError) = print(io, "RocksFS.", e.op, "(", repr(e.path), "): ", e.msg)

# \z, not $: `$` also matches before a final newline. No length cap on a name: it may be as long as an identifier is
# (2026-12-09). The extension has a cap, so that a dot inside an identifier is not taken for one by accident.
const FILENAME = r"^[A-Za-z0-9._-]+\.[A-Za-z0-9]{1,16}\z"
# A directory name has no dot, or it ends in `.dir` after a stem that can have dots (1.2.1).
const DIRNAME = r"^(?:[A-Za-z0-9_-]+|[A-Za-z0-9._-]+\.dir)\z"

"""
    DIR_SUFFIX

`".dir"`, the end of the name of a directory whose stem has dots, as `v1.2.dir`. Since 1.2.1 a name that ends in it is
the name of a directory, so `dir` is not the extension of a file. Names are case sensitive, as the keys of the base
are: `x.DIR` and `x.Dir` do not end in it, and they are names of files.
"""
const DIR_SUFFIX = ".dir"

"""
    isfilename(name) -> Bool

Whether `name` can be the name of a file: a stem of one or more letters, digits, `.`, `_` and `-`, a dot, and an
extension of 1 to 16 letters or digits (`account.json`, `001.json`, `a.b.txt`, `v.f32`, `a.dir.json`). The one
extension that a file cannot have is `dir`, in lower case: `x.dir` is the name of a directory ([`isdirname`](@ref)).
Names are case sensitive, so `x.DIR` is the name of a file.
"""
isfilename(name::AbstractString) = occursin(FILENAME, name) && !endswith(name, DIR_SUFFIX)

"""
    isdirname(name) -> Bool

Whether `name` can be the name of a directory. It has one of two forms:

- one or more letters, digits, `_` and `-`, without a dot (`users`, `u_01-JE`);
- a stem of one or more letters, digits, `.`, `_` and `-`, and `.dir` (`v1.2.dir`, `model-0.6b.dir`, `a.dir`). The
  stem can have dots, so a name that comes from data, such as a version, is the name of a directory with `.dir` after
  it. Names are case sensitive: only `.dir` in lower case marks a directory, and `x.DIR` is the name of a file.
"""
isdirname(name::AbstractString) = occursin(DIRNAME, name)

"""
    isvalidname(name) -> Bool

Whether `name` can be one component of a path: the name of a file ([`isfilename`](@ref)) or of a directory
([`isdirname`](@ref)). A name with a dot that is neither (`v1.`, `.json`, `a.b_c`, `.dir`, `.`, `..`) is not valid.
"""
isvalidname(name::AbstractString) = isfilename(name) || isdirname(name)

const NAMES_HELP = "a directory name has letters, digits, '_' and '-', or a stem that can also have dots and then " *
                   "'.dir'; a file name is a stem, a dot and an extension of 1 to 16 letters or digits other than 'dir'"

"""
The path as a `String`, after checking its form, and whether it is the path of a file (`true`) or of a directory
(`false`); throws `FSError(op, …)` when it is neither. Every component but the last is a directory name; the last is
a file name or a directory name ([`isfilename`](@ref), [`isdirname`](@ref)). `/` is a directory.
"""
function pathkind(path::AbstractString, op::Symbol)
    p = String(path)
    p == "/" && return (p, false)
    startswith(p, "/") && !endswith(p, "/") ||
        throw(FSError(op, p, "a path starts with '/' and does not end with one"))
    isfile_ = false
    nbytes = ncodeunits(p)
    for c in eachsplit(SubString(p, 2), '/')
        if isdirname(c)
            continue
        elseif isfilename(c)
            c.offset + c.ncodeunits == nbytes ||
                throw(FSError(op, p, "$(repr(String(c))) is the name of a file (it has an extension), and it is used " *
                                     "as a directory: a directory name has no dot, or it ends in '.dir'"))
            isfile_ = true
        else
            throw(FSError(op, p, "invalid name $(repr(String(c))): " * NAMES_HELP))
        end
    end
    (p, isfile_)
end

"The path as a `String`, after checking that it is the path of a file or of a directory; throws `FSError(op, …)` otherwise."
checkpath(path::AbstractString, op::Symbol) = pathkind(path, op)[1]

"The path as a `String`, after checking that it is the path of a file; throws `FSError(op, …)` otherwise."
function checkfile(path::AbstractString, op::Symbol)
    p, isfile_ = pathkind(path, op)
    isfile_ || throw(FSError(op, p, "is the path of a directory: the name of a file ends with a dot and an extension " *
                                    "other than 'dir'"))
    p
end

"The path as a `String`, after checking that it is the path of a directory; throws `FSError(op, …)` otherwise."
function checkdir(path::AbstractString, op::Symbol)
    p, isfile_ = pathkind(path, op)
    isfile_ && throw(FSError(op, p, "is the path of a file (its name has an extension), not of a directory"))
    p
end

"The parent directory of a checked path other than `/`."
function parent(p::String)
    i = findlast('/', p)
    i == 1 ? "/" : p[1:prevind(p, i)]
end

"The proper ancestors of a checked path, excluding `/`, nearest last: `/a/b/c` → `/a`, `/a/b`."
function ancestors(p::String)
    out = String[]
    q = p
    while (q = parent(q)) != "/"
        pushfirst!(out, q)
    end
    out
end

"The key prefix of the directory whose key is `k`: `/` → `/`, `/a` → `/a/`."
dirprefix(k::String) = k == "/" ? "/" : k * "/"

"The first key after every key that starts with `prefix` (which ends with `/`): `/a/` → `/a0`."
prefixend(prefix::String) = prefix[1:end-1] * "0"     # '0' is the byte that follows '/'

mutable struct FS
    db::RocksDB.DB
    dir::String
    readonly::Bool
    mounts::Vector{String}                    # mount points, the longest first
    lock::ReentrantLock
end

Base.show(io::IO, fs::FS) = print(io, "RocksFS.FS(", repr(fs.dir), fs.readonly ? ", read-only" : "",
                                  isempty(fs.mounts) ? "" : ", mounts: " * join(sort(fs.mounts), " "), ")")

"""
    openfs(dir; readonly=false, kwargs...) -> FS
    openfs(f, dir; kwargs...)

Opens (creating it if needed, unless `readonly`) the file system kept in the RocksDB database at `dir`, with every
mount point it has. Other keyword arguments go to `RocksDB.Options` (they apply to every column family). Read-only, it
does not take the database's lock: it can read a base another process is writing, and it sees what was written up to
the moment it opened.
"""
function openfs(dir::AbstractString; readonly::Bool=false, kwargs...)
    names = RocksDB.list_column_families(dir)
    isempty(names) && (names = ["default"])
    for n in names
        n == "default" && continue
        startswith(n, "/") && n != "/" && !endswith(n, "/") && all(isdirname, eachsplit(SubString(n, 2), '/')) ||
            throw(FSError(:openfs, String(dir), "column family $(repr(n)) is not a RocksFS mount point: a mount point " *
                                                "is the path of a directory, and a directory name has no dot, or it " *
                                                "ends in '.dir'"))
    end
    readonly || mkpath(dir)
    db = RocksDB.opendb(String(dir); column_families=names, read_only=readonly, kwargs...)
    mts = sort!(filter(!=("default"), names); by=ncodeunits, rev=true)
    FS(db, String(dir), readonly, mts, ReentrantLock())
end

function openfs(f::Function, dir::AbstractString; kwargs...)
    fs = openfs(dir; kwargs...)
    try
        f(fs)
    finally
        close(fs)
    end
end

Base.close(fs::FS) = close(fs.db)
Base.isopen(fs::FS) = isopen(fs.db)

"""
    mounts(fs) -> Vector{String}

The mount points, sorted.
"""
mounts(fs::FS) = sort(fs.mounts)

column_family(fs::FS, name::String) = fs.db.column_families[name]

"The column family of a checked path and its key there (`/` for a mount point itself)."
function locate(fs::FS, p::String)
    for m in fs.mounts
        p == m && return (column_family(fs, m), "/")
        startswith(p, m) && codeunit(p, ncodeunits(m) + 1) == UInt8('/') &&
            return (column_family(fs, m), p[ncodeunits(m)+1:end])
    end
    (column_family(fs, "default"), p)
end

"The full path of key `k` of the family of mount point `m` (`default` for the root)."
fullpath(m::String, k::String) = m == "default" ? k : (k == "/" ? m : m * k)

"Calls `f(key, value)` for each key of `cf` from `from` on that starts with `prefix`, until `f` returns `false`."
function eachkey(f, fs::FS, cf, prefix::String; from::String=prefix, values::Bool=false)
    it = RocksDB.DBIterator(fs.db; cf)
    try
        RocksDB.seek!(it, from)
        while RocksDB.valid(it)
            k = String(RocksDB.key(it))
            startswith(k, prefix) || break
            f(k, values ? Vector{UInt8}(RocksDB.value(it)) : nothing) === false && break
            RocksDB.advance!(it)
        end
    finally
        finalize(it)
    end
    nothing
end

ismount(fs::FS, p::String) = p in fs.mounts

"Throws `FSError(op, …)` if `fs` was closed: RocksDB would crash the process on a closed handle."
checkopen(fs::FS, op::Symbol) = isopen(fs) || throw(FSError(op, fs.dir, "the file system is closed"))
"Whether some mount point lies strictly under directory `p`."
hasmountbelow(fs::FS, p::String) = any(m -> startswith(m, dirprefix(p)), fs.mounts)

stored(fs::FS, p::String) = (checkopen(fs, :read); (p == "/" || ismount(fs, p)) ? nothing : ((cf, k) = locate(fs, p); get(fs.db, k; cf)))

"""
    isfile(fs, path) -> Bool

Whether `path` is a file that exists. `false` for the path of a directory.
"""
function Base.isfile(fs::FS, path::AbstractString)
    p, isfile_ = pathkind(path, :isfile)
    isfile_ ? stored(fs, p) !== nothing : (checkopen(fs, :isfile); false)
end

"""
    isdir(fs, path) -> Bool

Whether `path` is the root, a mount point, or has some file under it. `false` for the path of a file.
"""
function Base.isdir(fs::FS, path::AbstractString)
    p, isfile_ = pathkind(path, :isdir)
    checkopen(fs, :isdir)
    isfile_ ? false : dirthere(fs, p)
end

"Whether the checked directory path `p` is the root, a mount point, above one, or has some file under it."
function dirthere(fs::FS, p::String)
    (p == "/" || ismount(fs, p) || hasmountbelow(fs, p)) && return true
    cf, k = locate(fs, p)
    found = false
    eachkey(fs, cf, dirprefix(k)) do _, _
        found = true
        false
    end
    found
end

"""
    ispath(fs, path) -> Bool

Whether `path` is a file or a directory that exists.
"""
function Base.ispath(fs::FS, path::AbstractString)
    p, isfile_ = pathkind(path, :ispath)
    checkopen(fs, :ispath)
    isfile_ ? stored(fs, p) !== nothing : dirthere(fs, p)
end

"""
    read(fs, path) -> Vector{UInt8}
    read(fs, path, String) -> String

The contents of a file; throws `FSError` if it does not exist, or if `path` is the path of a directory.
"""
function Base.read(fs::FS, path::AbstractString)
    p = checkfile(path, :read)
    v = stored(fs, p)
    v === nothing && throw(FSError(:read, p, "no such file"))
    Vector{UInt8}(v)
end
Base.read(fs::FS, path::AbstractString, ::Type{String}) = String(read(fs, path))

"""
    get(fs, path, default)

The contents of a file (bytes), or `default` if there is no such file. `path` is the path of a file.
"""
function Base.get(fs::FS, path::AbstractString, default)
    v = stored(fs, checkfile(path, :get))
    v === nothing ? default : Vector{UInt8}(v)
end

"""
    readdir(fs, path="/"; join=false) -> Vector{String}

The names (or, with `join`, the full paths) of the files and directories directly under a directory, sorted.
"""
function Base.readdir(fs::FS, path::AbstractString="/"; join::Bool=false)
    p = checkdir(path, :readdir)
    checkopen(fs, :readdir)
    dirthere(fs, p) || throw(FSError(:readdir, p, "no such directory"))
    cf, k = locate(fs, p)
    pre = dirprefix(k)
    names = String[]
    it = RocksDB.DBIterator(fs.db; cf)
    try
        RocksDB.seek!(it, pre)
        while RocksDB.valid(it)
            key = String(RocksDB.key(it))
            startswith(key, pre) || break
            rest = key[ncodeunits(pre)+1:end]
            i = findfirst('/', rest)
            if i === nothing
                push!(names, rest)
                RocksDB.advance!(it)
            else
                name = rest[1:prevind(rest, i)]
                push!(names, name)
                RocksDB.seek!(it, pre * name * "0")    # past every key under pre*name*"/"
            end
        end
    finally
        finalize(it)
    end
    dp = dirprefix(p)
    for m in fs.mounts                     # a mount point at any depth below makes its first directory here exist
        startswith(m, dp) || continue
        rest = m[ncodeunits(dp)+1:end]
        i = findfirst('/', rest)
        push!(names, i === nothing ? rest : rest[1:prevind(rest, i)])
    end
    sort!(unique!(names))
    join ? [dirprefix(p) * n for n in names] : names
end

"""
    scan(fs, path="/") -> Vector{Pair{String,Vector{UInt8}}}

Every file under a directory, at any depth, as `full path => contents`, sorted by path. Empty if there is nothing
there. This is how something stored as several files (a session and its steps) is read in one pass.
"""
function scan(fs::FS, path::AbstractString="/")
    p = checkdir(path, :scan)
    checkopen(fs, :scan)
    out = Pair{String,Vector{UInt8}}[]
    cf, k = locate(fs, p)
    m = owner(fs, p)
    eachkey(fs, cf, dirprefix(k); values=true) do key, v
        push!(out, fullpath(m, key) => v)
    end
    below = filter(x -> p == "/" || startswith(x, dirprefix(p)), fs.mounts)
    for b in below
        eachkey(fs, column_family(fs, b), "/"; values=true) do key, v
            push!(out, fullpath(b, key) => v)
        end
    end
    isempty(below) || sort!(out; by=first)
    out
end

"""
    filepaths(fs, path="/") -> Vector{String}

The full paths of every file under a directory, at any depth, sorted: `scan` without reading the contents. The path
of a file gives itself, if the file exists; a path that is not there gives nothing.
"""
function filepaths(fs::FS, path::AbstractString="/")
    p, isfile_ = pathkind(path, :filepaths)
    checkopen(fs, :filepaths)
    isfile_ && return stored(fs, p) === nothing ? String[] : [p]
    out = String[]
    cf, k = locate(fs, p)
    m = owner(fs, p)
    eachkey(fs, cf, dirprefix(k)) do key, _
        push!(out, fullpath(m, key))
    end
    for b in filter(x -> p == "/" || startswith(x, dirprefix(p)), fs.mounts)
        eachkey(fs, column_family(fs, b), "/") do key, _
            push!(out, fullpath(b, key))
        end
    end
    sort!(out)
end

"""
    globpattern(pattern) -> Regex

A name pattern of the shell as a regular expression that matches a whole name: `*` any run of characters, `?` one,
`[abc]` or `[a-z]` one of them, `[!abc]` one that is none of them; everything else stands for itself.
"""
function globpattern(pattern::AbstractString)
    Regex("^" * globpart(pattern) * "\\z")
end

"The regular expression of one name pattern (no `/` in it), without anchors."
function globpart(pattern::AbstractString)
    io = IOBuffer()
    cs = collect(pattern)
    i = 1
    while i <= length(cs)
        c = cs[i]
        if c == '*'
            print(io, "[^/]*")
        elseif c == '?'
            print(io, "[^/]")
        elseif c == '['
            j = findnext(==(']'), cs, i + 2)          # a ']' right after '[' (or '[!') belongs to the set
            if j === nothing
                print(io, "\\[")
            else
                body = String(cs[i+1:j-1])
                neg = startswith(body, "!") || startswith(body, "^")
                body = neg ? body[2:end] : body
                print(io, "[", neg ? "^" : "", replace(body, "\\" => "\\\\"), "]")
                i = j
            end
        else
            print(io, occursin(c, "\\^\$.|+(){}") ? "\\" * c : c)
        end
        i += 1
    end
    String(take!(io))
end

"Whether a name pattern has wildcards (`*`, `?`, `[`)."
haswild(s::AbstractString) = any(c -> c in ('*', '?', '['), s)

"""
    find(fs, path="/"; name=nothing, type=:any, mindepth=0, maxdepth=typemax(Int)) -> Vector{String}

What is under `path` (and `path` itself, at depth 0, but not the root), like the shell's `find`: the files and the
directories (implicit ones and mount points), sorted, whose name matches `name` (a pattern of the shell, `"*.json"`, or a
`Regex`; `nothing`, every name), of `type` `:file`, `:dir` or `:any`, between `mindepth` and `maxdepth` components below
`path`. A path that is not there gives nothing.
"""
function find(fs::FS, path::AbstractString="/"; name::Union{Nothing,AbstractString,Regex}=nothing, type::Symbol=:any,
              mindepth::Integer=0, maxdepth::Integer=typemax(Int))
    type in (:any, :file, :dir) || throw(ArgumentError("type is :any, :file or :dir, not $(repr(type))"))
    p, isfile_ = pathkind(path, :find)
    checkopen(fs, :find)
    ispath(fs, p) || return String[]
    fs_ = filepaths(fs, p)
    dirs = Set{String}()
    !isfile_ && p != "/" && push!(dirs, p)
    for f in fs_, a in ancestors(f)
        (p == "/" || startswith(a, dirprefix(p))) && push!(dirs, a)
    end
    for m in fs.mounts                                # a mount point is a directory even when empty
        (p == "/" || m == p || startswith(m, dirprefix(p))) || continue
        push!(dirs, m)
        foreach(a -> (p == "/" || startswith(a, dirprefix(p))) && push!(dirs, a), ancestors(m))
    end
    re = name === nothing ? nothing : name isa Regex ? name : globpattern(name)
    base = p == "/" ? 0 : count(==('/'), p)
    keep(x) = (d = count(==('/'), x) - base; mindepth <= d <= maxdepth) &&
              (re === nothing || occursin(re, x[findlast('/', x)+1:end]))
    out = String[]
    type in (:any, :file) && append!(out, Iterators.filter(keep, fs_))
    type in (:any, :dir) && append!(out, Iterators.filter(keep, dirs))
    sort!(unique!(out))
end

"""
    glob(fs, pattern) -> Vector{String}

The files and directories whose full path matches `pattern`, sorted, like the shell's glob: each component a name
pattern (`*`, `?`, `[…]`, see `find`), and `**` as a whole component for any number of directories, none included
(`/users/*/apps/*/sessions/*`, `/**/*.json`). Without wildcards it is the path itself, if it is there. The part before
the first wildcard is walked, not the whole tree.
"""
function glob(fs::FS, pattern::AbstractString)
    startswith(pattern, "/") || throw(FSError(:glob, String(pattern), "a pattern starts with '/'"))
    checkopen(fs, :glob)
    parts = split(pattern[2:end], '/')
    k = something(findfirst(haswild, parts), length(parts) + 1)
    base = k == 1 ? "/" : "/" * join(parts[1:k-1], "/")
    base = checkpath(base, :glob)
    k > length(parts) && return ispath(fs, base) ? [base] : String[]
    rx = "^" * (base == "/" ? "" : base)
    for (j, c) in enumerate(parts[k:end])
        c == "**" ? (rx *= "(?:/[^/]+)*") : (rx *= "/" * globpart(c))
    end
    re = Regex(rx * "\\z")
    [x for x in find(fs, base; mindepth=1) if occursin(re, x)]
end

"The mount point whose family holds a checked path (`default` for the root family)."
function owner(fs::FS, p::String)
    for m in fs.mounts
        (p == m || startswith(p, m * "/")) && return m
    end
    "default"
end

# --- writing -----------------------------------------------------------------------------------------------------

struct Op
    kind::Symbol            # :write or :rm
    path::String
    data::Vector{UInt8}
    recursive::Bool         # of a removal: the path is the path of a directory
    force::Bool
end

"""
    Batch

Writes and removals staged by `batch(fs) do b … end`, applied together.
"""
struct Batch
    fs::FS
    ops::Vector{Op}
end

bytes(data::AbstractString) = Vector{UInt8}(codeunits(String(data)))
bytes(data::AbstractVector{UInt8}) = Vector{UInt8}(data)   # a copy: a lazy view must not reach a RocksDB batch

"""
    write(b::Batch, path, data)

Stages writing `data` (a string or bytes) as the contents of the file `path`.
"""
function Base.write(b::Batch, path::AbstractString, data::Union{AbstractString,AbstractVector{UInt8}})
    push!(b.ops, Op(:write, checkfile(path, :write), bytes(data), false, false))
    b
end

"""
    rm(b::Batch, path; recursive=false, force=false)

Stages removing a file, or, with `recursive`, a directory and everything under it. The path of a directory without
`recursive` is an error at once. Without `force`, a path that is not there is an error when the batch is applied.
"""
function Base.rm(b::Batch, path::AbstractString; recursive::Bool=false, force::Bool=false)
    p, isfile_ = pathkind(path, :rm)
    isfile_ || recursive || throw(FSError(:rm, p, "is the path of a directory (use recursive=true)"))
    push!(b.ops, Op(:rm, p, UInt8[], !isfile_, force))
    b
end

"""
    batch(f, fs) -> f's value

Runs `f(b)`, which stages writes and removals on `b`, and then applies them all at once, in order: either all of them
are written or, if `f` fails or a removal without `force` finds nothing to remove, none is.
"""
function batch(f::Function, fs::FS)
    b = Batch(fs, Op[])
    r = f(b)
    apply!(b)
    r
end

"""
    write(fs, path, data) -> number of bytes

Writes a file (creating its directories). `path` is the path of a file: its name has an extension, and every name
above it is the name of a directory ([`isdirname`](@ref)). Nothing is read from the base.
"""
function Base.write(fs::FS, path::AbstractString, data::Union{AbstractString,AbstractVector{UInt8}})
    b = write(Batch(fs, Op[]), path, data)
    apply!(b)
    length(b.ops[1].data)
end

"""
    rm(fs, path; recursive=false, force=false)

Removes a file or, with `recursive`, a directory and everything under it (mount points stay, empty). Without `force`,
a path that is not there is an error.
"""
function Base.rm(fs::FS, path::AbstractString; recursive::Bool=false, force::Bool=false)
    apply!(rm(Batch(fs, Op[]), path; recursive, force))
    nothing
end

"""
    mv(fs, src, dst; force=false)

Moves the file `src` to the path `dst`, in one atomic write: a read, and a batch with a write and a removal. `dst` is
the path of a file. `src` is taken as it is stored and need not follow the rules of names, which is how a file written
by RocksFS 1.1 under another name is renamed (see [`invalidpaths`](@ref)). Fails if `src` is not a file, or if `dst`
exists and `force` is not given.
"""
function Base.mv(fs::FS, src::AbstractString, dst::AbstractString; force::Bool=false)
    d = checkfile(dst, :mv)
    s = String(src)
    startswith(s, "/") && !endswith(s, "/") || throw(FSError(:mv, s, "a path starts with '/' and does not end with one"))
    checkopen(fs, :mv)
    fs.readonly && throw(FSError(:mv, s, "the file system is read-only"))
    lock(fs.lock) do
        v = stored(fs, s)
        v === nothing && throw(FSError(:mv, s, "no such file"))
        s == d && return
        force || stored(fs, d) === nothing || throw(FSError(:mv, d, "already exists (use force=true)"))
        wb = RocksDB.WriteBatch()
        cf, k = locate(fs, d)
        put!(wb, k, Vector{UInt8}(v); cf)
        cf, k = locate(fs, s)
        delete!(wb, k; cf)
        RocksDB.write!(fs.db, wb)
    end
    nothing
end

"""
What a batch has done so far, kept only for a batch that has a removal without `force`: such a removal is an error when
there is nothing to remove, and "nothing" counts the operations before it in the same batch. `files` has the paths the
batch wrote (`true`) or removed (`false`), and `cleared` the directory prefixes it emptied (`/a/`; `/` for everything).
"""
struct Staged
    files::Dict{String,Bool}
    cleared::Vector{String}
end
Staged() = Staged(Dict{String,Bool}(), String[])

covered(st::Staged, p::String) = any(c -> startswith(p, c), st.cleared)

"Whether file `p` exists, counting what the batch has done so far."
function file_staged(fs::FS, st::Staged, p::String)
    haskey(st.files, p) && return st.files[p]
    covered(st, p) && return false
    stored(fs, p) !== nothing
end

"Whether directory `p` exists (the root, a mount point or above one, or some file under it), counting what the batch has done so far."
function dir_staged(fs::FS, st::Staged, p::String)
    (p == "/" || ismount(fs, p) || hasmountbelow(fs, p)) && return true
    pre = dirprefix(p)
    any(((f, there),) -> there && startswith(f, pre), st.files) && return true
    covered(st, pre) && return false
    cf, k = locate(fs, p)
    m = owner(fs, p)
    found = false
    eachkey(fs, cf, dirprefix(k)) do key, _
        get(st.files, fullpath(m, key), true) || return true      # removed by this batch: look further
        found = true
        false
    end
    found
end

delete_range!(wb::RocksDB.WriteBatch, cf, from::String, upto::String) = RocksDB.delete_range!(wb, from, upto; cf)

"""
Writes the staged operations, in order, in one RocksDB batch, under the writer's lock. A write and a removal with
`force` read nothing. A removal without `force` reads whether its path is there ([`Staged`](@ref)).
"""
function apply!(b::Batch)
    fs = b.fs
    isempty(b.ops) && return nothing
    checkopen(fs, first(b.ops).kind)
    fs.readonly && throw(FSError(first(b.ops).kind, first(b.ops).path, "the file system is read-only"))
    lock(fs.lock) do
        st = any(op -> op.kind === :rm && !op.force, b.ops) ? Staged() : nothing
        wb = RocksDB.WriteBatch()
        for op in b.ops
            stage!(fs, wb, st, op)
        end
        RocksDB.write!(fs.db, wb)
    end
    nothing
end

"Adds one staged operation to the RocksDB batch `wb`. `op.recursive` says that the path is the path of a directory."
function stage!(fs::FS, wb::RocksDB.WriteBatch, st::Union{Nothing,Staged}, op::Op)
    p = op.path
    if op.kind === :write
        cf, k = locate(fs, p)
        put!(wb, k, op.data; cf)
        st === nothing || (st.files[p] = true)
    elseif !op.recursive
        op.force || file_staged(fs, st, p) || throw(FSError(:rm, p, "no such file"))
        cf, k = locate(fs, p)
        delete!(wb, k; cf)
        st === nothing || (st.files[p] = false)
    else
        op.force || dir_staged(fs, st, p) || throw(FSError(:rm, p, "no such directory"))
        pre = dirprefix(p)
        cf, k = locate(fs, p)
        kp = dirprefix(k)
        delete_range!(wb, cf, kp, prefixend(kp))
        for m in fs.mounts
            startswith(m, pre) && delete_range!(wb, column_family(fs, m), "/", "0")
        end
        if st !== nothing
            for f in collect(keys(st.files))
                st.files[f] && startswith(f, pre) && (st.files[f] = false)
            end
            push!(st.cleared, pre)
        end
    end
    nothing
end

"""
    invalidpaths(fs) -> Vector{String}

The paths stored in the base that are not the path of a file by the rules of names ([`isfilename`](@ref),
[`isdirname`](@ref)), sorted. A base written by RocksFS 1.2.1 or later has none. A base written by RocksFS 1.1 can have
some: a file without an extension, or under a directory whose name has a dot and does not end in `.dir`. A base
written by RocksFS 1.2.0 can have one kind: a file with the extension `dir`, which since 1.2.1 is the name of a directory.
Such a file cannot be read or written by its path; `mv(fs, src, dst)` gives it a valid one. It walks every key of the
base, without the contents.
"""
function invalidpaths(fs::FS)
    checkopen(fs, :invalidpaths)
    out = String[]
    for m in vcat("default", fs.mounts)
        eachkey(fs, column_family(fs, m), "/") do key, _
            full = fullpath(m, key)
            valid = try
                pathkind(full, :invalidpaths)[2]
            catch e
                e isa FSError || rethrow()
                false
            end
            valid || push!(out, full)
        end
    end
    sort!(out)
end

"""
    lock(f, fs)

Runs `f()` holding the writer's lock: reads, checks and a `batch` inside it see no other write of this process in
between (to read a counter and write it back, or to use a one-time token once). The lock is reentrant.
"""
Base.lock(f::Function, fs::FS) = lock(f, fs.lock)

"""
    mount!(fs, path; kwargs...)

Mounts directory `path` on a column family of its own (named after the path). The directory must not exist yet. The
keyword arguments go to `RocksDB.Options` for that family now; when the base is reopened every family gets the
options given to `openfs`.
"""
function mount!(fs::FS, path::AbstractString; kwargs...)
    p = checkdir(path, :mount!)
    checkopen(fs, :mount!)
    fs.readonly && throw(FSError(:mount!, p, "the file system is read-only"))
    p == "/" && throw(FSError(:mount!, p, "the root cannot be mounted"))
    lock(fs.lock) do
        ismount(fs, p) && throw(FSError(:mount!, p, "is already a mount point"))
        dirthere(fs, p) && throw(FSError(:mount!, p, "is a directory that already exists"))
        options = isempty(kwargs) ? fs.db.options : RocksDB.Options(; kwargs...)
        RocksDB.create_column_family(fs.db, p; options)
        push!(fs.mounts, p)
        sort!(fs.mounts; by=ncodeunits, rev=true)
    end
    nothing
end

"""
    compact!(fs::FS)

Compacts every column family (the root's and each mount's): what was written and removed is rewritten into fewer files,
and removed data stops taking space. A method of RocksDB's `compact!`.
"""
function compact!(fs::FS)
    checkopen(fs, :compact!)
    fs.readonly && throw(FSError(:compact!, fs.dir, "the file system is read-only"))
    lock(fs.lock) do
        for cf in values(fs.db.column_families)
            RocksDB.compact!(fs.db; cf)
        end
    end
    nothing
end

"""
    backup(fs, backup_dir; keep=7)

Takes a backup of the whole base (every mount) into `backup_dir` with RocksDB's `BackupEngine`, keeping the newest
`keep` backups. Restoring is `RocksDB.restore_latest_backup!` into an empty folder, then `openfs` on it. Only from the
writer: a read-only handle cannot flush what the writer has not written to disk yet, and its backup would miss it.
"""
function backup(fs::FS, backup_dir::AbstractString; keep::Integer=7)
    checkopen(fs, :backup)
    fs.readonly && throw(FSError(:backup, fs.dir, "take backups from the writer: a read-only handle would miss its unflushed writes"))
    mkpath(backup_dir)
    RocksDB.BackupEngine(String(backup_dir)) do be
        RocksDB.create_backup!(be, fs.db; flush_before_backup=true)
        RocksDB.purge_old_backups!(be, keep)
    end
    nothing
end

include("zstd.jl")
include("dump.jl")

end
