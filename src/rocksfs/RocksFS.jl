"""
    RocksFS

A file system emulated on RocksDB: keys are paths, values are the files' contents. Almost everything is a file or part
of one; contents are bytes (JSON most of the time, but anything: text, raw vectors).

- **Paths** are text: `/users/u01/account.json`. They start with `/`, never end with one, and every component uses a
  fixed alphabet (letters, digits, `.`, `_`, `-`; not `.` or `..`), so nothing a visitor types reaches a path raw.
- **Directories are implicit**: a directory exists while some file lives under it (as in git), and a path is either a
  file or a directory, never both. Since RocksDB keeps keys sorted, a directory is a key prefix: `readdir` walks the
  prefix jumping from one child to the next with a `seek`, and `rm(…; recursive=true)` is one range deletion.
- **Batches**: several `write` and `rm` go together in one atomic RocksDB write batch (`batch(fs) do b … end`); all of
  them are applied or none is.
- **Mount points**: a directory can be mounted on its own column family (`mount!`), for instance to give vectors
  another compression. Inside its family the keys are relative to the mount point. Batches span mounts atomically.
- **One writer**: RocksDB lets one process write; in it, writes are serialized by a lock (the checks that a path is not
  both a file and a directory are done under it). Another process can open the same base read-only.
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

export FS, FSError, openfs, isvalidname, batch, scan, filepaths, find, glob, mount!, mounts, backup, compact!,
       eachfile, import!, checkpoint                 # `dump` and `load` are not exported: call them RocksFS.dump, RocksFS.load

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

const NAME = r"^[A-Za-z0-9._-]+\z"                  # \z, not $: `$` also matches before a final newline. No length cap: a
                                                    # name may be as long as an identifier is (2026-12-09)

"""
    isvalidname(name) -> Bool

Whether `name` can be one component of a path: one or more of letters, digits, `.`, `_` and `-`, and not `.` or `..`.
"""
isvalidname(name::AbstractString) = occursin(NAME, name) && name != "." && name != ".."

"The path as a `String`, after checking its form; throws `FSError(op, …)` otherwise."
function checkpath(path::AbstractString, op::Symbol)
    p = String(path)
    p == "/" && return p
    startswith(p, "/") && !endswith(p, "/") ||
        throw(FSError(op, p, "a path starts with '/' and does not end with one"))
    for c in eachsplit(SubString(p, 2), '/')
        isvalidname(c) || throw(FSError(op, p, "invalid component $(repr(String(c))): " *
                                                "letters, digits, '.', '_' and '-' only, and not '.' or '..'"))
    end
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
        startswith(n, "/") && n != "/" && checkpath(n, :openfs) == n ||
            throw(FSError(:openfs, String(dir), "column family $(repr(n)) is not a RocksFS mount point"))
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
"""
Base.isfile(fs::FS, path::AbstractString) = stored(fs, checkpath(path, :isfile)) !== nothing

"""
    isdir(fs, path) -> Bool

Whether `path` is the root, a mount point, or has some file under it.
"""
function Base.isdir(fs::FS, path::AbstractString)
    p = checkpath(path, :isdir)
    checkopen(fs, :isdir)
    (p == "/" || ismount(fs, p) || hasmountbelow(fs, p)) && return true
    cf, k = locate(fs, p)
    found = false
    eachkey(fs, cf, dirprefix(k)) do _, _
        found = true
        false
    end
    found
end

Base.ispath(fs::FS, path::AbstractString) = isfile(fs, path) || isdir(fs, path)

"""
    read(fs, path) -> Vector{UInt8}
    read(fs, path, String) -> String

The contents of a file; throws `FSError` if it does not exist.
"""
function Base.read(fs::FS, path::AbstractString)
    p = checkpath(path, :read)
    v = stored(fs, p)
    v === nothing && throw(FSError(:read, p, isdir(fs, p) ? "is a directory" : "no such file"))
    Vector{UInt8}(v)
end
Base.read(fs::FS, path::AbstractString, ::Type{String}) = String(read(fs, path))

"""
    get(fs, path, default)

The contents of a file (bytes), or `default` if there is no such file.
"""
function Base.get(fs::FS, path::AbstractString, default)
    v = stored(fs, checkpath(path, :get))
    v === nothing ? default : Vector{UInt8}(v)
end

"""
    readdir(fs, path="/"; join=false) -> Vector{String}

The names (or, with `join`, the full paths) of the files and directories directly under a directory, sorted.
"""
function Base.readdir(fs::FS, path::AbstractString="/"; join::Bool=false)
    p = checkpath(path, :readdir)
    if !isdir(fs, p)
        throw(FSError(:readdir, p, isfile(fs, p) ? "is a file, not a directory" : "no such directory"))
    end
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
    p = checkpath(path, :scan)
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

The full paths of every file under a directory, at any depth, sorted: `scan` without reading the contents. A file gives
itself; a path that is not there gives nothing.
"""
function filepaths(fs::FS, path::AbstractString="/")
    p = checkpath(path, :filepaths)
    checkopen(fs, :filepaths)
    isfile(fs, p) && return [p]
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
    p = checkpath(path, :find)
    checkopen(fs, :find)
    ispath(fs, p) || return String[]
    fs_ = filepaths(fs, p)
    dirs = Set{String}()
    isdir(fs, p) && p != "/" && push!(dirs, p)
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
    recursive::Bool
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

Stages writing `data` (a string or bytes) as the contents of `path`.
"""
function Base.write(b::Batch, path::AbstractString, data::Union{AbstractString,AbstractVector{UInt8}})
    push!(b.ops, Op(:write, checkpath(path, :write), bytes(data), false, false))
    b
end

"""
    rm(b::Batch, path; recursive=false, force=false)

Stages removing a file, or a directory and everything under it (`recursive`). Without `force`, a missing path is an
error when the batch is applied.
"""
function Base.rm(b::Batch, path::AbstractString; recursive::Bool=false, force::Bool=false)
    push!(b.ops, Op(:rm, checkpath(path, :rm), UInt8[], recursive, force))
    b
end

"""
    batch(f, fs) -> f's value

Runs `f(b)`, which stages writes and removals on `b`, and then applies them all at once: either all of them are
written or, if `f` or a check fails, none is.
"""
function batch(f::Function, fs::FS)
    b = Batch(fs, Op[])
    r = f(b)
    apply!(b)
    r
end

"""
    write(fs, path, data) -> number of bytes

Writes a file (creating its directories). Fails if `path` or one of its parents is a directory or a file,
respectively.
"""
function Base.write(fs::FS, path::AbstractString, data::Union{AbstractString,AbstractVector{UInt8}})
    b = write(Batch(fs, Op[]), path, data)
    apply!(b)
    length(b.ops[1].data)
end

"""
    rm(fs, path; recursive=false, force=false)

Removes a file or, with `recursive`, a directory and everything under it (mount points stay, empty).
"""
function Base.rm(fs::FS, path::AbstractString; recursive::Bool=false, force::Bool=false)
    apply!(rm(Batch(fs, Op[]), path; recursive, force))
    nothing
end

"""
What the paths look like as a batch is checked: what the batch has written and removed so far, and what was read from
the base. The base does not change while a batch is checked (the writer's lock is held), so each fact about it is read
once per batch, and the seeks reuse one iterator per column family. With this, checking a write costs about the same
whatever the size of the batch.
"""
struct Overlay
    files::Dict{String,Bool}                  # paths the batch wrote (true) or removed (false)
    below::Dict{String,Int}                   # directory → files the batch wrote under it, and did not remove
    cleared::Vector{String}                   # directory prefixes emptied (`/a/`; `/` for everything)
    base_file::Dict{String,Bool}              # whether a path is a file in the base
    base_empty::Set{String}                   # directories with nothing under them in the base
    iters::Dict{String,RocksDB.DBIterator}    # one per mount point (`default` for the root family)
end
Overlay() = Overlay(Dict{String,Bool}(), Dict{String,Int}(), String[], Dict{String,Bool}(), Set{String}(),
                    Dict{String,RocksDB.DBIterator}())

covered(o::Overlay, p::String) = any(c -> startswith(p, c), o.cleared)

"Notes that the batch wrote (`d = 1`) or took back (`d = -1`) file `p`, in the counts of its directories."
function count_below!(o::Overlay, p::String, d::Int)
    for a in ancestors(p)
        o.below[a] = get(o.below, a, 0) + d
    end
end

function file_exists(fs::FS, o::Overlay, p::String)
    haskey(o.files, p) && return o.files[p]
    covered(o, p) && return false
    get!(() -> stored(fs, p) !== nothing, o.base_file, p)
end

"Whether directory `p` has something under it, counting what the batch has done so far."
function dir_exists(fs::FS, o::Overlay, p::String)
    (p == "/" || ismount(fs, p) || hasmountbelow(fs, p)) && return true
    get(o.below, p, 0) > 0 && return true
    covered(o, dirprefix(p)) && return false
    p in o.base_empty && return false
    # a file of the base is not a directory of it: a point read (what rewriting a file asks) instead of a seek
    get!(() -> stored(fs, p) !== nothing, o.base_file, p) && return false
    cf, k = locate(fs, p)
    m = owner(fs, p)
    it = get!(() -> RocksDB.DBIterator(fs.db; cf), o.iters, m)
    pre = dirprefix(k)
    RocksDB.seek!(it, pre)
    any_key = false
    while RocksDB.valid(it)
        key = String(RocksDB.key(it))
        startswith(key, pre) || break
        any_key = true
        full = fullpath(m, key)
        get(o.files, full, true) && !covered(o, full) && return true
        RocksDB.advance!(it)
    end
    any_key || push!(o.base_empty, p)
    false
end

delete_range!(wb::RocksDB.WriteBatch, cf, from::String, upto::String) = RocksDB.delete_range!(wb, from, upto; cf)

"Checks every staged operation against the base and the operations before it, then writes them in one batch."
function apply!(b::Batch)
    fs = b.fs
    isempty(b.ops) && return nothing
    checkopen(fs, first(b.ops).kind)
    fs.readonly && throw(FSError(first(b.ops).kind, first(b.ops).path, "the file system is read-only"))
    lock(fs.lock) do
        o = Overlay()
        try
            stage!(fs, o, b.ops)
        finally
            foreach(finalize, values(o.iters))
        end
    end
    nothing
end

"Checks the operations one by one against the base and the ones before them, and writes them in one RocksDB batch."
function stage!(fs::FS, o::Overlay, ops::Vector{Op})
    wb = RocksDB.WriteBatch()
    for op in ops
        p = op.path
        if op.kind === :write
            (p == "/" || ismount(fs, p)) && throw(FSError(:write, p, "is a directory"))
            for a in ancestors(p)
                file_exists(fs, o, a) && throw(FSError(:write, p, "$a is a file"))
            end
            dir_exists(fs, o, p) && throw(FSError(:write, p, "is a directory"))
            cf, k = locate(fs, p)
            put!(wb, k, op.data; cf)
            get(o.files, p, false) || count_below!(o, p, 1)
            o.files[p] = true
        else
            isf = file_exists(fs, o, p)
            isd = dir_exists(fs, o, p)
            if !isf && !isd
                op.force || throw(FSError(:rm, p, "no such file or directory"))
                continue
            end
            isd && !op.recursive && throw(FSError(:rm, p, "is a directory (use recursive=true)"))
            if isf
                cf, k = locate(fs, p)
                delete!(wb, k; cf)
                get(o.files, p, false) && count_below!(o, p, -1)
                o.files[p] = false
            end
            if isd
                pre = dirprefix(p)
                cf, k = locate(fs, p)
                kp = dirprefix(k)
                delete_range!(wb, cf, kp, prefixend(kp))
                for m in fs.mounts
                    startswith(m, pre) && delete_range!(wb, column_family(fs, m), "/", "0")
                end
                for f in collect(keys(o.files))
                    o.files[f] && startswith(f, pre) && (o.files[f] = false; count_below!(o, f, -1))
                end
                push!(o.cleared, pre)
            end
        end
    end
    RocksDB.write!(fs.db, wb)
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
    p = checkpath(path, :mount!)
    checkopen(fs, :mount!)
    fs.readonly && throw(FSError(:mount!, p, "the file system is read-only"))
    p == "/" && throw(FSError(:mount!, p, "the root cannot be mounted"))
    lock(fs.lock) do
        ismount(fs, p) && throw(FSError(:mount!, p, "is already a mount point"))
        for a in ancestors(p)
            isfile(fs, a) && throw(FSError(:mount!, p, "$a is a file"))
        end
        isfile(fs, p) && throw(FSError(:mount!, p, "is a file"))
        isdir(fs, p) && throw(FSError(:mount!, p, "is a directory that already exists"))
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
