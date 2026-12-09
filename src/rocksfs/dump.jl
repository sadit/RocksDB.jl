# Dumps (manual/design.qmd, «Dumps and ingest»): a tree, or a directory of it, as a folder
# of independent tar.zst parts and a manifest, reproducible; `load` makes a new base from one, `import!` replaces a
# directory of a running tree with one (or with a directory of another base), both by writing SST files and ingesting
# them; `checkpoint` copies a whole base inside the machine.
#
#   <dump>/manifest.toml         format, version, the dumped path, its mount points, the cut, and per part: name, first
#                                and last path, files, bytes (of the contents), size (of the part) and SHA-256
#   <dump>/part-0000.tar.zst     a run of paths in order: a POSIX tar (ustar; a PAX header for a name over 100 bytes)
#   …                            of the files, without directories, compressed with zstd
#
# Reproducible: the same files give the same bytes (path order, time 0, owner 0, mode 644, no date in the manifest).
# Parts are cut between units (`depth`: the first `depth` components of a path; each file by default) and the cut is
# decided by the content: past a quarter of `part_bytes`, a unit starts a new part with a probability that grows with its
# size, drawn from the CRC-32C of its path; at four times `part_bytes` the part is cut anyway. Between two dumps of a
# tree, the parts away from what changed keep their bytes.

const DUMP_FORMAT = "rocksfs-dump"
const DUMP_VERSION = 1
const MANIFEST = "manifest.toml"
const TAR_BLOCK = 512
const SST_ROLL = 256 * 2^20          # bytes of contents per SST file when loading

# --- the tree in path order -------------------------------------------------------------------------------------

"""
    eachfile(f, fs, path="/")

Calls `f(path, contents)` for every file under directory `path` (or for `path` itself, if it is a file), in path order
across mount points, as the base was at one moment (a snapshot): what is written meanwhile is not seen. Nothing if the
path is not there.
"""
function eachfile(f, fs::FS, path::AbstractString="/")
    p = checkpath(path, :eachfile)
    checkopen(fs, :eachfile)
    snap = RocksDB.Snapshot(fs.db)
    ro = RocksDB.ReadOptions(; snapshot=snap)
    its = RocksDB.DBIterator[]
    try
        cf, k = locate(fs, p)
        if !(p == "/" || ismount(fs, p))
            v = get(fs.db, k; cf, options=ro)
            v === nothing || (f(p, Vector{UInt8}(v)); return nothing)
        end
        # one stream per column family that holds something under p: (mount point, iterator, key prefix)
        streams = Tuple{String,RocksDB.DBIterator,String}[]
        push!(streams, (owner(fs, p), RocksDB.DBIterator(fs.db; cf, options=ro), dirprefix(k)))
        for m in fs.mounts
            m != p && (p == "/" || startswith(m, dirprefix(p))) || continue
            push!(streams, (m, RocksDB.DBIterator(fs.db; cf=column_family(fs, m), options=ro), "/"))
        end
        append!(its, (s[2] for s in streams))
        heads = Vector{Union{Nothing,String}}(nothing, length(streams))
        function head!(i)
            m, it, pre = streams[i]
            heads[i] = nothing
            RocksDB.valid(it) || return
            key = String(RocksDB.key(it))
            startswith(key, pre) && (heads[i] = fullpath(m, key))
        end
        for i in eachindex(streams)
            RocksDB.seek!(streams[i][2], streams[i][3])
            head!(i)
        end
        while true
            i = 0
            for j in eachindex(heads)
                heads[j] === nothing && continue
                (i == 0 || heads[j] < heads[i]) && (i = j)
            end
            i == 0 && break
            it = streams[i][2]
            f(heads[i], RocksDB.value(it))
            RocksDB.advance!(it)
            head!(i)
        end
    finally
        foreach(finalize, its)
        finalize(snap)
    end
    nothing
end

# --- tar ----------------------------------------------------------------------------------------------------------

"Writes `x` in octal into the field of `len` bytes at 0-based offset `off` of header `h`, ending in a NUL."
function tar_octal!(h::Vector{UInt8}, off::Int, len::Int, x::Integer)
    s = string(x; base=8, pad=len - 1)
    ncodeunits(s) == len - 1 || error("$x does not fit a tar field of $len bytes")
    copyto!(h, off + 1, codeunits(s), 1, len - 1)
    h[off+len] = 0x00
    h
end

"A ustar header: regular file (`'0'`) or PAX extended header (`'x'`), mode 644, owner 0, time 0."
function tar_header(name::String, size::Integer, flag::Char)
    h = zeros(UInt8, TAR_BLOCK)
    n = codeunits(name)
    length(n) <= 100 || error("a tar header name is at most 100 bytes")
    copyto!(h, 1, n, 1, length(n))
    tar_octal!(h, 100, 8, 0o644)
    tar_octal!(h, 108, 8, 0)
    tar_octal!(h, 116, 8, 0)
    tar_octal!(h, 124, 12, size)
    tar_octal!(h, 136, 12, 0)
    h[157] = UInt8(flag)
    copyto!(h, 258, codeunits("ustar\0"), 1, 6)
    copyto!(h, 264, codeunits("00"), 1, 2)
    tar_octal!(h, 329, 8, 0)
    tar_octal!(h, 337, 8, 0)
    h[149:156] .= UInt8(' ')
    cs = string(sum(Int, h); base=8, pad=6)
    copyto!(h, 149, codeunits(cs), 1, 6)
    h[155] = 0x00
    h
end

"A PAX record, `<length> <key>=<value>\\n`, its length counting itself."
function pax_record(key::String, value::String)
    body = " " * key * "=" * value * "\n"
    len = ncodeunits(body) + ndigits(ncodeunits(body))
    len = ncodeunits(body) + ndigits(len)
    string(len) * body
end

tar_pad!(io::IO, n::Integer) = (r = mod(-n, TAR_BLOCK); r > 0 && write(io, zeros(UInt8, r)); nothing)

"Writes one file into a tar stream: its name without the leading `/`, in a PAX header if it is over 100 bytes."
function tar_file!(io::IO, path::String, data::AbstractVector{UInt8})
    name = path[2:end]
    if ncodeunits(name) > 100
        rec = codeunits(pax_record("path", name))
        write(io, tar_header("PaxHeader", length(rec), 'x'))
        write(io, rec)
        tar_pad!(io, length(rec))
        name = name[1:100]                     # ASCII: bytes are characters
    end
    write(io, tar_header(name, length(data), '0'))
    write(io, data)
    tar_pad!(io, length(data))
end

"The C string at bytes `r` of `h` (up to its first NUL)."
cfield(h::Vector{UInt8}, r::UnitRange{Int}) = (v = h[r]; i = findfirst(iszero, v); String(i === nothing ? v : v[1:i-1]))

function tar_number(h::Vector{UInt8}, r::UnitRange{Int})
    h[first(r)] & 0x80 != 0 && error("binary numbers in tar headers are not supported")
    s = strip(cfield(h, r), [' ', '\0'])
    isempty(s) ? 0 : parse(Int, s; base=8)
end

"""
Calls `f(path, contents)` for every regular file of the tar stream `io`, with its path as `/name`. Directories are
skipped (they are implicit); PAX headers give long names; anything else (links, devices) is an error.
"""
function each_tar_file(f, io::IO, where::String)
    long = nothing
    while true
        h = read(io, TAR_BLOCK)
        isempty(h) && return                                  # no end blocks: accepted
        length(h) == TAR_BLOCK || throw(FSError(:load, where, "the tar stream is truncated"))
        all(iszero, h) && return
        stored = tar_number(h, 149:156)
        stored == sum(Int, h) - sum(Int, h[149:156]) + 8 * Int(' ') ||
            throw(FSError(:load, where, "a tar header's checksum does not match"))
        size = tar_number(h, 125:136)
        data = read(io, size)
        length(data) == size || throw(FSError(:load, where, "the tar stream is truncated"))
        read(io, mod(-size, TAR_BLOCK))
        flag = Char(h[157])
        if flag == 'x'
            for line in split(String(data), '\n'; keepempty=false)
                kv = split(line, ' '; limit=2)[2]
                key, value = split(kv, '='; limit=2)
                key == "path" && (long = String(value))
            end
        elseif flag == 'g'
        elseif flag == '0' || flag == '\0'
            name = long !== nothing ? long : (pre = cfield(h, 346:500); n = cfield(h, 1:100); isempty(pre) ? n : pre * "/" * n)
            long = nothing
            startswith(name, "./") && (name = name[3:end])
            f("/" * name, data)
        elseif flag == '5'
            long = nothing
        else
            throw(FSError(:load, where, "a tar entry of type $(repr(flag)) (only files and directories are read)"))
        end
    end
end

# --- dump ---------------------------------------------------------------------------------------------------------

mutable struct Part
    name::String
    file::String
    io::IO
    files::Int
    bytes::Int
    first::String
    last::String
end

mutable struct Dumper
    dir::String
    level::Int
    minb::Int
    maxb::Int
    span::Int
    part::Union{Nothing,Part}
    parts::Vector{Any}
    unit::Union{Nothing,String}
    buf::Vector{Pair{String,Vector{UInt8}}}
    ubytes::Int
end

"The unit of a path: its first `depth` components (the whole path when it has fewer, or when `depth` is `nothing`)."
function unit_of(p::String, depth::Union{Nothing,Int})
    depth === nothing && return p
    i = 1
    for _ in 1:depth
        j = findnext('/', p, i + 1)
        j === nothing && return p
        i = j
    end
    p[1:prevind(p, i)]
end

"Whether a unit starts a new part, once the part is past its minimum: with probability its bytes / span, by its path."
cut_here(unit::String, ubytes::Int, span::Int) = CRC32c.crc32c(unit) < min(1.0, ubytes / span) * typemax(UInt32)

function close_part!(d::Dumper)
    p = d.part
    write(p.io, zeros(UInt8, 2 * TAR_BLOCK))
    close(p.io)
    sha = bytes2hex(open(SHA.sha256, p.file))
    push!(d.parts, Dict{String,Any}("name" => p.name, "first" => p.first, "last" => p.last, "files" => p.files,
                                    "bytes" => p.bytes, "size" => filesize(p.file), "sha256" => sha))
    d.part = nothing
end

function open_part!(d::Dumper)
    name = "part-" * lpad(length(d.parts), 4, '0') * ".tar.zst"
    file = joinpath(d.dir, name)
    io = ZstdWriter(open(file, "w"); level=d.level)
    d.part = Part(name, file, io, 0, 0, "", "")
end

"Places the unit gathered in `d.buf`: in the current part, or in a new one if the cut falls before it."
function place_unit!(d::Dumper)
    isempty(d.buf) && return
    p = d.part
    if p === nothing || p.bytes >= d.maxb || (p.bytes >= d.minb && cut_here(d.unit, d.ubytes, d.span))
        p === nothing || close_part!(d)
        open_part!(d)
        p = d.part
    end
    for (q, v) in d.buf
        tar_file!(p.io, q, v)
        p.files == 0 && (p.first = q)
        p.last = q
        p.files += 1
        p.bytes += length(v)
    end
    empty!(d.buf)
    d.ubytes = 0
end

"""
    dump(fs, dir; path="/", part_bytes=32 MiB, depth=nothing, level=3, info=nothing) -> manifest (a Dict)

Writes the files under `path` (the whole tree by default) into folder `dir` (new, or empty) as tar.zst parts of about
`part_bytes` bytes of contents and a `manifest.toml`, as the base was at one moment. A part ends between units: `depth`
makes the first `depth` components of a path one unit (`4` keeps each `/collections/<c>/docs/<doc>` whole in one
part), each file is one by default. `level` is zstd's. `info`, if given (a `Dict` that TOML can hold), goes into the
manifest as it is. The same files give the same bytes.
"""
function dump(fs::FS, dir::AbstractString; path::AbstractString="/", part_bytes::Integer=32 * 2^20,
              depth::Union{Nothing,Integer}=nothing, level::Integer=3, info=nothing)
    p = checkpath(path, :dump)
    checkopen(fs, :dump)
    part_bytes >= 4 || throw(ArgumentError("part_bytes must be at least 4"))
    depth === nothing || depth >= 1 || throw(ArgumentError("depth must be at least 1"))
    Base.isdir(dir) && !isempty(Base.readdir(dir)) && throw(FSError(:dump, String(dir), "the folder exists and is not empty"))
    Base.ispath(dir) && !Base.isdir(dir) && throw(FSError(:dump, String(dir), "is a file"))
    mkpath(dir)
    minb = Int(part_bytes) ÷ 4
    d = Dumper(String(dir), Int(level), minb, 4 * Int(part_bytes), Int(part_bytes) - minb, nothing, Any[], nothing,
               Pair{String,Vector{UInt8}}[], 0)
    dep = depth === nothing ? nothing : Int(depth)
    try
        eachfile(fs, p) do q, v
            u = unit_of(q, dep)
            if u != d.unit
                place_unit!(d)
                d.unit = u
            end
            push!(d.buf, q => v)
            d.ubytes += length(v)
        end
        place_unit!(d)
        d.part === nothing || close_part!(d)
    catch
        d.part === nothing || close(d.part.io)
        rethrow()
    end
    mts = sort([m for m in fs.mounts if m == p || p == "/" || startswith(m, dirprefix(p))])
    manifest = Dict{String,Any}("format" => DUMP_FORMAT, "version" => DUMP_VERSION, "path" => p, "mounts" => mts,
                                "part_bytes" => Int(part_bytes), "level" => Int(level),
                                "files" => sum((x["files"] for x in d.parts); init=0),
                                "bytes" => sum((x["bytes"] for x in d.parts); init=0), "parts" => d.parts)
    dep === nothing || (manifest["depth"] = dep)
    info === nothing || (manifest["info"] = info)
    open(io -> TOML.print(io, manifest; sorted=true), joinpath(dir, MANIFEST), "w")
    read_manifest(dir)
end

"The manifest of dump `dir`, checked to be one."
function read_manifest(dir::AbstractString)
    f = joinpath(dir, MANIFEST)
    Base.isfile(f) || throw(FSError(:load, String(dir), "no : not a dump"))
    m = try
        TOML.parsefile(f)
    catch e
        throw(FSError(:load, f, "not TOML: " * sprint(showerror, e)))
    end
    get(m, "format", nothing) == DUMP_FORMAT || throw(FSError(:load, String(dir), " is not of a RocksFS dump"))
    get(m, "version", nothing) == DUMP_VERSION || throw(FSError(:load, String(dir), "version $(get(m, "version", nothing)) of the dump format is not known"))
    m
end

"Checks every part of dump `dir` against the SHA-256 of its manifest; throws `FSError` on the first that differs."
function verify_dump(dir::AbstractString, m::AbstractDict=read_manifest(dir))
    for part in m["parts"]
        f = joinpath(dir, part["name"])
        Base.isfile(f) || throw(FSError(:load, f, "the part is missing"))
        bytes2hex(open(SHA.sha256, f)) == part["sha256"] || throw(FSError(:load, f, "the part's SHA-256 does not match the manifest"))
    end
    nothing
end

"Calls `f(path, contents)` for every file of dump `dir`, part by part, checking each part against its manifest entry."
function each_dump_file(f, dir::AbstractString, m::AbstractDict)
    for part in m["parts"]
        file = joinpath(dir, part["name"])
        n = 0
        first_ = last_ = ""
        open(file) do raw
            io = ZstdReader(raw)
            try
                each_tar_file(io, file) do q, v
                    n == 0 && (first_ = q)
                    last_ = q
                    n += 1
                    f(q, v)
                end
            finally
                zstd_free!(io)
            end
        end
        (n == part["files"] && first_ == part["first"] && last_ == part["last"]) ||
            throw(FSError(:load, file, "the part does not hold what the manifest says"))
    end
end

# --- writing SST files and ingesting them -------------------------------------------------------------------------

"""
Files in path order turned into SST files, one run per column family, to be ingested. It checks what a batch would:
valid paths, in strictly increasing order, none both a file and a directory (`stack`: the files that are a textual
prefix of the last path), none a mount point or above one, all under `under` when given.
"""
mutable struct Ingest
    fs::FS
    tmp::String
    under::Union{Nothing,String}
    writers::Dict{String,RocksDB.SstFileWriter}
    files::Dict{String,Vector{String}}
    last::String
    stack::Vector{String}
    n::Int
    seq::Int
    op::Symbol
end

Ingest(fs::FS, under, op::Symbol) =
    Ingest(fs, mktempdir(dirname(abspath(fs.dir)); prefix=".rocksfs-ingest-"), under, Dict{String,RocksDB.SstFileWriter}(),
           Dict{String,Vector{String}}(), "", String[], 0, 0, op)

function add!(g::Ingest, path::AbstractString, data::AbstractVector{UInt8})
    fs = g.fs
    p = checkpath(path, g.op)
    (p == "/" || ismount(fs, p) || hasmountbelow(fs, p)) && throw(FSError(g.op, p, "is a directory (a mount point, or above one)"))
    g.under === nothing || startswith(p, dirprefix(g.under)) || throw(FSError(g.op, p, "is not under $(g.under)"))
    p > g.last || throw(FSError(g.op, p, "the paths are not in increasing order (after $(repr(g.last)))"))
    while !isempty(g.stack) && !startswith(p, last(g.stack))
        pop!(g.stack)
    end
    for f in g.stack
        startswith(p, f * "/") && throw(FSError(g.op, p, "$f is a file"))
    end
    push!(g.stack, p)
    g.last = p
    m = owner(fs, p)
    _, k = locate(fs, p)
    w = get(g.writers, m, nothing)
    if w === nothing
        g.seq += 1
        w = RocksDB.SstFileWriter(joinpath(g.tmp, string(g.seq; pad=6) * ".sst"); options=fs.db.options)
        g.writers[m] = w
    end
    put!(w, k, data)
    g.n += 1
    if w.bytes >= SST_ROLL
        push!(get!(Vector{String}, g.files, m), RocksDB.finish!(w))
        delete!(g.writers, m)
    end
    nothing
end

"Finishes the SST files of `g`: for each mount point (`default` for the root family), its files in order."
function finish_ssts!(g::Ingest)
    for (m, w) in g.writers
        push!(get!(Vector{String}, g.files, m), RocksDB.finish!(w))
    end
    empty!(g.writers)
    g.files
end

"Ingests the SST files of `g` into their column families (moved, not copied)."
function ingest_ssts!(g::Ingest)
    for (m, files) in g.files
        RocksDB.ingest!(g.fs.db, files; cf=column_family(g.fs, m), move_files=true)
    end
end

function cleanup!(g::Ingest)
    foreach(close, values(g.writers))
    empty!(g.writers)
    rm(g.tmp; recursive=true, force=true)
end

"""
    load(dir, base; verify=true, kwargs...) -> FS

A new base at `base` (a folder that does not exist, or is empty) with the files of dump `dir` and its mount points,
written as SST files and ingested, without going through batches. With `verify`, every part is checked against the
SHA-256 of the manifest first. Other keyword arguments go to `openfs`. The base comes back open.
"""
function load(dir::AbstractString, base::AbstractString; verify::Bool=true, kwargs...)
    m = read_manifest(dir)
    if Base.ispath(base)
        (Base.isdir(base) && isempty(Base.readdir(base))) || throw(FSError(:load, String(base), "the base's folder exists and is not empty"))
    end
    verify && verify_dump(dir, m)
    fs = openfs(base; kwargs...)
    g = nothing
    try
        for mp in m["mounts"]
            mount!(fs, mp)
        end
        g = Ingest(fs, nothing, :load)
        each_dump_file((q, v) -> add!(g, q, v), dir, m)
        finish_ssts!(g)
        lock(() -> ingest_ssts!(g), fs.lock)
    catch
        close(fs)
        rethrow()
    finally
        g === nothing || cleanup!(g)
    end
    fs
end

"""
    import!(fs, src; path=nothing, verify=true) -> Int

Replaces directory `path` of `fs` with what `src` holds there, and returns how many files it brought: `src` is a dump
(a folder with `manifest.toml`; `path` is the dumped path by default) or another RocksFS base (`path` required), read
as it was at one moment. The files are written as SST files and ingested, without going through batches; whatever
`path` held before is removed. Not atomic: between the removal and the ingest a reader sees the directory empty, so
import into a directory nobody reads yet (a project beside the one in use) and switch to it after. `path` cannot be
the root (use `load` for a whole base), a file, or under a file.
"""
function import!(fs::FS, src::AbstractString; path::Union{Nothing,AbstractString}=nothing, verify::Bool=true)
    checkopen(fs, :import!)
    fs.readonly && throw(FSError(:import!, fs.dir, "the file system is read-only"))
    isdump = Base.isfile(joinpath(src, MANIFEST))
    m = isdump ? read_manifest(src) : nothing
    path === nothing && !isdump && throw(ArgumentError("import! from a base needs `path`"))
    p = checkpath(path === nothing ? m["path"] : path, :import!)
    p == "/" && throw(FSError(:import!, p, "the root cannot be imported over: load a dump into a new base instead"))
    abspath(src) == abspath(fs.dir) && throw(FSError(:import!, String(src), "is this base"))
    g = Ingest(fs, p, :import!)
    try
        if isdump
            verify && verify_dump(src, m)
            each_dump_file((q, v) -> add!(g, q, v), src, m)
        else
            openfs(src; readonly=true) do other
                eachfile((q, v) -> add!(g, q, v), other, p)
            end
        end
        finish_ssts!(g)
        g.n == 0 && throw(FSError(:import!, p, "nothing to import there: the directory is left as it is"))
        lock(fs.lock) do
            for a in ancestors(p)
                isfile(fs, a) && throw(FSError(:import!, p, "$a is a file"))
            end
            isfile(fs, p) && throw(FSError(:import!, p, "is a file"))
            wb = RocksDB.WriteBatch()
            cf, k = locate(fs, p)
            kp = dirprefix(k)
            delete_range!(wb, cf, kp, prefixend(kp))
            for mt in fs.mounts
                startswith(mt, dirprefix(p)) && delete_range!(wb, column_family(fs, mt), "/", "0")
            end
            RocksDB.write!(fs.db, wb)
            ingest_ssts!(g)
        end
    finally
        cleanup!(g)
    end
    g.n
end

"""
    checkpoint(fs, dir)

A copy of the whole base (every mount) at `dir`, which must not exist, made by RocksDB: its files are hard links where
it can, so it is fast and takes little space on the same disk. Open it with `openfs`. A tool inside the machine; to move
or keep a tree, `dump`.
"""
function checkpoint(fs::FS, dir::AbstractString)
    checkopen(fs, :checkpoint)
    Base.ispath(dir) && throw(FSError(:checkpoint, String(dir), "already exists"))
    RocksDB.checkpoint(fs.db, dir)
end
