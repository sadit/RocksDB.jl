```@meta
CurrentModule = RocksDB.RocksFS
```

# [RocksFS reference](@id rocksfs-reference)


This page describes every function and type of `RocksDB.RocksFS`. The module exports `FS`,
`FSError`, `openfs`, `isvalidname`, `batch`, `scan`, `filepaths`, `find`, `glob`, `mount!`,
`mounts`, `backup`, `compact!`, `eachfile`, `import!` and `checkpoint`, and adds methods to `Base`
functions (`read`, `write`, `rm`, `readdir`, `isfile`, `isdir`, `ispath`, `get`, `close`, `isopen`,
`lock`), so those are called by their usual names. `batch`, `compact!` and `checkpoint` are methods
of RocksDB.jl's functions of those names, so `using RocksDB, RocksDB.RocksFS` brings no clash.
`RocksFS.dump`, `RocksFS.load` and `RocksFS.verify_dump` are not exported (`Base` has a `dump`, and
`load` is too common a name).

Unless a section says otherwise, a function that takes a path checks it first and throws
`FSError(op, path, msg)` if it is malformed (see [Paths](@ref rocksfs-paths)), with `op` the name of the
function.

---

## [Paths](@id rocksfs-paths)

A path is a `String` (any `AbstractString` is accepted and converted) with this form:

- It starts with `/`, and does not end with `/`. The root, `/`, is the only path that ends with
  one.
- Its components, the parts between slashes, are each one or more characters (no length cap) among `A`–`Z`,
  `a`–`z`, `0`–`9`, `.`, `_` and `-`.
- No component is `.` or `..`. Names that merely start with a dot (`.keep`) or contain dots
  (`a..b`) are valid.
- So there are no empty components (`//`), no spaces, no other punctuation, and no non-ASCII
  letters (`año` is invalid).

Malformed paths throw `FSError` with one of two messages:

```julia
write(fs, "users/x", "")
# ERROR: RocksFS.write("users/x"): a path starts with '/' and does not end with one
write(fs, "/a b", "")
# ERROR: RocksFS.write("/a b"): invalid component "a b": letters, digits, '.', '_' and '-' only, and not '.' or '..'
```

There is no normalization and no escaping: `/a/./b` is rejected, not simplified, and a name
outside the alphabet must be mapped to one inside it by the program (a numeric id, a hash, a
slug).

!!! note "A final newline is not a name"

    The component check is the regular expression `^[A-Za-z0-9._-]+\z`: `\z` and not `$`, because
    in Julia's (PCRE) regular expressions `$` also matches before a final `"\n"`. So
    `isvalidname("abc\n")` is `false`, and `"/abc\n"` or `"/a\n/b"` throw `FSError`.

### [Byte order](@id rocksfs-byte-order)

RocksDB keeps keys sorted by bytes. In ASCII, `-` (0x2d) and `.` (0x2e) come before `/` (0x2f),
so the key `/a-b/x` sorts *before* `/a/x`, between `/a` and the files under `/a/`. The functions
deal with this as follows:

- `readdir` returns names sorted as strings (`"a" < "a-b" < "a.c"`), which is not the order in
  which it meets them in the keys. Its skip to the next child does not depend on the neighbours
  being in any order (see [Design](@ref rocksfs-readdir-by-seeking)).
- `scan` returns files in key order, which is plain string order of the full paths.
- `rm(…; recursive=true)` on `/a` removes exactly the keys that start with `/a/`; `/a-b/x` and
  `/a.c` are untouched.

With files `/a/x`, `/a-b/x`, `/a.c`, `/a/y/z` and `/b`:

```julia
readdir(fs)               # ["a", "a-b", "a.c", "b"]
first.(scan(fs))          # ["/a-b/x", "/a.c", "/a/x", "/a/y/z", "/b"]
```

### `isvalidname`

```julia
isvalidname(name::AbstractString) -> Bool
```

Whether `name` can be one component of a path: one or more of letters, digits, `.`, `_` and `-`,
and not `.` or `..`. It never throws. Use it on anything that comes from outside before
interpolating it into a path.

```julia
isvalidname("account.json")       # true
isvalidname("u_01-JE.x")          # true
isvalidname("a/b")                # false
isvalidname(repeat("a", 256))     # false
```

---

## Opening and closing

### `openfs`

```julia
openfs(dir::AbstractString; readonly::Bool=false, kwargs...) -> FS
openfs(f::Function, dir::AbstractString; kwargs...) -> f's value
```

Opens the file system kept in the RocksDB database in folder `dir`, with all its mount points
(every column family other than `default` is a mount point named after its path).

- Without `readonly`, the folder is created if needed (`mkpath`), and the database is created if
  it does not exist. The process takes RocksDB's lock on the folder until `close`.
- With `readonly=true`, the database must exist. It does not take the lock: it can be opened while
  another process (or this one) writes. It sees the base as it was at the moment of opening,
  including writes still in the writer's log, and nothing written later.
- Other keyword arguments are passed to `RocksDB.Options` and apply to every column family, the
  mounts included (for instance `compression=:zstd`).
- The second form calls `f(fs)` and closes `fs` afterwards, also if `f` throws.

Errors:

- `FSError(:openfs, dir, "column family … is not a RocksFS mount point")` if the database has a
  column family whose name is not `default` and does not start with `/` (it is not a RocksFS
  base). A name that starts with `/` but is not a valid path throws the path's own `FSError`
  (`op` `:openfs`).
- `RocksDB.RocksDBException` from RocksDB itself, in particular:
  - when another process has the base open for writing:
    `IO error: While lock file: …/LOCK: Resource temporarily unavailable`;
  - when this same process already has it open for writing:
    `IO error: lock hold by current process, … No locks available`;
  - when opening read-only a folder with no database:
    `IO error: No such file or directory: While opening a file for sequentially reading: …/CURRENT`.

### [`close`, `isopen`](@id rocksfs-close-isopen)

```julia
close(fs::FS)
isopen(fs::FS) -> Bool
```

`close` closes the database (and releases the lock, for a writer). Open iterators are not an
issue: every RocksFS function closes its own before returning.

!!! note "A closed handle"

    Every operation on a closed `FS` (`read`, `get`, `isfile`, `isdir`, `readdir`, `scan`, a write, a
    batch, `mount!`, `backup`, `compact!`) throws `FSError(op, dir, "the file system is closed")`
    instead of reaching RocksDB, which would crash the process on a closed handle. The `openfs(f, dir)`
    form keeps the handle inside its block.

### `FS`

```julia
mutable struct FS
    db::RocksDB.DB           # the database, for low-level access
    dir::String              # the folder
    readonly::Bool
    mounts::Vector{String}   # the mount points, longest first (use `mounts(fs)` for a sorted copy)
    lock::ReentrantLock      # the writer's lock (use `lock(f, fs)`)
end
```

The handle that `openfs` returns. Its fields are readable; `fs.dir` is handy for the size of
the folder or a backup next to it. Writing to `fs.db` directly bypasses every check of RocksFS
(and inside a mount the keys are relative to the mount point; see
[Design](@ref rocksfs-key-layout)). `show` prints the folder, `read-only` if so, and the mounts:

```julia
fs    # RocksFS.FS("/tmp/jl_slcjGi/notes", mounts: /blobs)
```

---

## Reading

None of these take the writer's lock: they read the latest committed state, and run concurrently
with each other and with writes. A batch is seen whole or not at all by each single read, but two
consecutive reads can see different states if a write happens in between; use
[`lock`](@ref rocksfs-lock) when that matters. All work on read-only handles.

### `read`

```julia
read(fs::FS, path::AbstractString) -> Vector{UInt8}
read(fs::FS, path::AbstractString, ::Type{String}) -> String
```

The contents of a file (a fresh vector, which the caller may modify).

Errors: `FSError(:read, path, "no such file")`, or `FSError(:read, path, "is a directory")` if
`path` is a directory (the root and mount points included).

### `get`

```julia
get(fs::FS, path::AbstractString, default) -> Vector{UInt8} or default
```

The contents of a file, or `default` if there is no file at `path` (a missing path and a
directory both give `default`). It throws only for a malformed path (`op` `:get`).

### `isfile`, `isdir`, `ispath`

```julia
isfile(fs::FS, path::AbstractString) -> Bool
isdir(fs::FS, path::AbstractString) -> Bool
ispath(fs::FS, path::AbstractString) -> Bool
```

- `isfile`: whether a file is stored at `path`.
- `isdir`: whether `path` is the root, a mount point, an ancestor of a mount point, or has at
  least one file under it. It looks at one key at most (a seek), so it is cheap on any directory.
- `ispath`: `isfile || isdir`.

They throw only for a malformed path. `ispath` reports it with `op` `:isfile`, since it checks
`isfile` first.

### `readdir`

```julia
readdir(fs::FS, path::AbstractString="/"; join::Bool=false) -> Vector{String}
```

The names of the files and directories directly under the directory `path`, sorted as strings,
without duplicates. With `join=true`, full paths (`"/a/b"`, and `"/b"` for a name `b` in the
root). Mount points below `path` contribute their first component even when they are empty.

The cost grows with the number of *children*, not the number of files below: after a
subdirectory is found, `readdir` seeks past all of its contents (see
[Design](@ref rocksfs-readdir-by-seeking)).

Errors: `FSError(:readdir, path, "is a file, not a directory")`, or
`FSError(:readdir, path, "no such directory")`. An empty mount point is a directory and lists as
`String[]`.

### `scan`

```julia
scan(fs::FS, path::AbstractString="/") -> Vector{Pair{String,Vector{UInt8}}}
```

Every file under the directory `path`, at any depth, as `full path => contents`, sorted by path
(key order: see [Byte order](@ref rocksfs-byte-order)). Files in mounts below `path` are included. It reads
everything into memory, so scan the smallest directory that contains what you need.

`scan` does not throw for a path that is not a directory: a missing path and a file both give
an empty vector. It throws only for a malformed path.

### `filepaths`

```julia
filepaths(fs::FS, path::AbstractString="/") -> Vector{String}
```

The full paths of every file under the directory `path`, at any depth, sorted: what `scan` gives
without the contents (the values are not read). A file gives itself; a missing path gives an
empty vector. Files in mounts below `path` are included.

### `find`

```julia
find(fs::FS, path::AbstractString="/"; name=nothing, type=:any, mindepth=0, maxdepth=typemax(Int)) -> Vector{String}
```

Like the shell's `find`: the files and directories under `path` (and `path` itself at depth 0,
except the root), sorted, that pass every filter:

- `name`: a pattern of the shell matched against the last component (`"*.json"`, `"u?"`,
  `"[0-9]*"`, `"[!u]*"`), or a `Regex`; `nothing` lets every name through.
- `type`: `:file`, `:dir` (implicit directories and mount points, also empty ones) or `:any`.
- `mindepth`, `maxdepth`: components below `path`.

It lists every file under `path` once (`filepaths`) and derives the directories from them: start
from the smallest directory that contains what you need. A missing path gives an empty vector;
another `type` throws `ArgumentError`.

### `glob`

```julia
glob(fs::FS, pattern::AbstractString) -> Vector{String}
```

Like the shell's glob: the files and directories whose full path matches `pattern`, sorted. Each
component is a name pattern (`*`, `?`, `[…]`, `[!…]`, as in `find`), and a component `**` stands
for any number of directories, none included: `"/users/*/account.json"`,
`"/users/u?/apps/*/sessions/*"`, `"/**/*.json"`. The components before the first wildcard are a
directory that is walked (`find`), not the whole tree. A pattern without wildcards gives the path
itself if it is there.

Errors: `FSError(:glob, pattern, "a pattern starts with '/'")`, and the usual one for an invalid
literal component.

---

## Writing

Every write takes the writer's lock, checks each operation, and writes one RocksDB write batch.
All writing functions throw `FSError(op, path, "the file system is read-only")` on a read-only
handle.

### `write`

```julia
write(fs::FS, path::AbstractString, data::Union{AbstractString,AbstractVector{UInt8}}) -> Int
```

Writes `data` (the bytes of a string, or a byte vector, which is copied) as the whole contents of
the file `path`, replacing it if it exists, and returns the number of bytes. The directories on
the way need not exist and are not created as such: they exist because the file is under them.

Errors (`op` `:write`):

- `"is a directory"`: `path` is the root, a mount point, an ancestor of a mount point, or has
  files under it.
- `"<ancestor> is a file"`: some proper ancestor of `path` is a file, as in
  `/users/ana/profile.json is a file`.
- `"the file system is read-only"`.

### `rm`

```julia
rm(fs::FS, path::AbstractString; recursive::Bool=false, force::Bool=false)
```

Removes the file `path` or, with `recursive=true`, the directory `path` and everything under it,
including the contents of mounts below it. Mount points themselves are not removed: they stay as
empty directories, and so do their ancestors. A removal of the root with `recursive=true` empties
the base (mounts stay). Returns `nothing`.

Errors (`op` `:rm`):

- `"no such file or directory"`, unless `force=true`, in which case nothing happens.
- `"is a directory (use recursive=true)"`, also for an empty mount point.
- `"the file system is read-only"`.

### `batch`, `Batch`

```julia
batch(f::Function, fs::FS) -> f's value
write(b::RocksFS.Batch, path, data) -> b
rm(b::RocksFS.Batch, path; recursive=false, force=false) -> b
```

`batch` creates a `RocksFS.Batch`, calls `f(b)`, and applies what `f` staged on `b`: all of it in
one RocksDB write batch, or nothing. `write(b, …)` and `rm(b, …)` stage the same operations as
`write(fs, …)` and `rm(fs, …)`, with the same arguments, and return `b`.

- The path's form is checked when the operation is staged, so a malformed path throws inside
  `f`. The other checks run when `f` returns, under the writer's lock, in the order of staging.
- Each operation is checked against the base as modified by the operations before it in the
  batch: a recursive removal frees the name for a file, removing the last file of a directory
  frees the directory's name, and a staged write makes its ancestors directories for the rest
  of the batch.
- If `f` throws, or a check fails, nothing is written and the exception propagates (an
  `FSError` names the first operation that failed).
- While `f` runs, `fs` shows the base without the staged operations.
- An operation done on `fs` inside `f` (instead of on `b`) is applied immediately, apart from
  the batch.
- An empty batch writes nothing and does not fail, even on a read-only handle.
- On a read-only handle a non-empty batch throws `FSError` with the first staged operation's
  `op` and path.

A batch can span mounts; it is still one atomic write.

### [`lock`](@id rocksfs-lock)

```julia
lock(f::Function, fs::FS) -> f's value
```

Runs `f()` holding the writer's lock (a `ReentrantLock`), the one every write, `mount!` and
`compact!` of `fs` takes. Reads, checks and writes inside `f` see no write of another task of
this process in between: use it to read a value and write it back (a counter), or to check and
consume something once (a token). Writes, batches and further `lock` calls inside `f` work, since
the lock is reentrant.

It coordinates the tasks of one process only. It does not stop read-only handles from reading
(they never see a partial batch anyway). Keep `f` short: every write of the process waits for it.

---

## Mounts

### `mount!`

```julia
mount!(fs::FS, path::AbstractString; kwargs...)
```

Creates a column family named `path` and makes the directory `path` live in it. From then on
everything under `path` is stored there, with keys relative to `path`; the paths seen through
RocksFS do not change. The keyword arguments are `RocksDB.Options` for the new family (for
instance `compression=:zstd`); without them it gets the options the base was opened with. A
mount point is a directory even when empty, cannot be written as a file, and survives recursive
removals. Mounts can be nested (a mount below another mount). There is no unmount.

The options apply now. When the base is reopened, every family gets the options passed to
`openfs`; RocksDB.jl's `opendb` takes one `Options` for all families, so per-mount options are
not restored.

Errors (`op` `:mount!`): `"the file system is read-only"`, `"the root cannot be mounted"`,
`"is already a mount point"`, `"<ancestor> is a file"`, `"is a file"`, and
`"is a directory that already exists"` (the directory has files, or a mount below it). RocksDB
errors (an invalid option) propagate as they are.

### `mounts`

```julia
mounts(fs::FS) -> Vector{String}
```

The mount points, sorted. A copy: modifying it changes nothing.

---

## Maintenance

### `backup`

```julia
backup(fs::FS, backup_dir::AbstractString; keep::Integer=7)
```

Takes a backup of the whole base, every mount included, into `backup_dir` (created if needed)
with RocksDB's `BackupEngine`: the memtables are flushed first, so the backup has everything
written so far. Then it deletes all but the newest `keep` backups. Backups share their unchanged
files, so a new one costs only what changed. It works while the base is in use, and it does not
take the writer's lock. RocksDB errors propagate.

Backups come from the writer: on a read-only handle `backup` throws `FSError`. A read-only handle
cannot flush, so the writes the writer still holds in memory and in its log would not be in the
backup (in a test, a base whose only write had not been flushed yet was backed up from a read-only
handle and restored empty).

To restore, with Tier 2:

```julia
RocksDB.BackupEngine(backup_dir) do be
    RocksDB.backup_info(be)                         # the backups kept
    RocksDB.restore_latest_backup!(be, new_dir)     # into a new or empty folder
end
fs = openfs(new_dir)
```

### `compact!`

```julia
compact!(fs::FS)
```

Compacts every column family, the root's and each mount's, over its whole key range: the data
is rewritten into fewer files and what was removed or overwritten stops taking space. It holds
the writer's lock while it runs, so writes of the process wait. A method of RocksDB.jl's `compact!`.

Errors: `FSError(:compact!, fs.dir, "the file system is read-only")`.

---

## [Dumps](@id rocksfs-dumps)

A dump moves or keeps a tree, or a directory of it, outside RocksDB: a folder of independent
tar.zst parts and a `manifest.toml`. Loading one makes a new base; importing one replaces a
directory of a running tree. Both write SST files and ingest them, without going through batches.

```text
<dump>/manifest.toml        format "rocksfs-dump", version 1, path, mounts, part_bytes, depth, level,
                            files, bytes, info, and per part: name, first, last, files, bytes, size, sha256
<dump>/part-0000.tar.zst    a run of paths in order
```

- **Each part is a standard tar** (ustar, POSIX): the files only (directories are implicit), each
  named by its path without the leading `/`, a PAX header for a name over 100 bytes, mode 644,
  owner 0, time 0; then zstd. GNU tar, bsdtar and Julia's `Tar` read it alone
  (`zstd -dc part-0000.tar.zst | tar -x`); a name over the file system's limit (255 bytes) cannot be
  extracted as a file, and is renamed only then.
- **Reproducible.** The same files give the same bytes, parts and manifest (there is no date in
  it; put one in `info` if you want it, knowing that the manifest then changes).
- **Cut by content.** A part ends between two units: with `depth`, the first `depth` components
  of a path make one unit (`4` for `/collections/<c>/docs/<doc>`); without it, each file. Past a
  quarter of `part_bytes`, a unit starts a new part with a probability of its bytes over three
  quarters of `part_bytes`, drawn from the CRC-32C of its path; at four times `part_bytes` the part
  is cut anyway. So parts average about `part_bytes`, and between two dumps of a tree the parts
  away from what changed keep their bytes.
- `bytes` counts the contents; `size` is the part's file.

### `eachfile`

```julia
eachfile(f, fs::FS, path::AbstractString="/")
```

Calls `f(path, contents)` for every file under directory `path`, or for `path` itself if it is a
file, in path order across mount points, as the base was when it was called (a RocksDB snapshot):
what is written meanwhile, by `f` or by anyone, is not seen. One file at a time is in memory,
unlike `scan`. Nothing if `path` is not there.

### `RocksFS.dump`

```julia
RocksFS.dump(fs::FS, dir::AbstractString; path="/", part_bytes=32 * 2^20, depth=nothing,
             level=3, info=nothing) -> Dict
```

Writes the files under `path` into `dir` (a folder that does not exist or is empty), as above,
from one snapshot; it works while the base is in use and on a read-only handle. `level` is zstd's.
`info`, if given (a `Dict` that TOML can hold), is written into the manifest. The mount points under `path` are listed so
that `load` recreates them. Returns the manifest, read back.

Errors: `FSError(:dump, dir, "the folder exists and is not empty")`, or `"is a file"`.

### `RocksFS.verify_dump`

```julia
RocksFS.verify_dump(dir::AbstractString)
```

Checks every part against the SHA-256 of the manifest. Throws `FSError(:load, part, …)` for a
missing part or one that does not match.

### `RocksFS.load`

```julia
RocksFS.load(dir::AbstractString, base::AbstractString; verify=true, kwargs...) -> FS
```

A new base at `base` (a folder that does not exist, or is empty) with the files of dump `dir` and
its mount points. With `verify`, every part is checked first. Other keyword arguments go to
`openfs`. The files are written as SST files (in a temporary folder beside `base`) and ingested,
so loading costs about reading the parts. The paths are checked as a batch would: valid, in order,
none both a file and a directory, none a mount point; each part must also hold what its manifest
entry says. The base comes back open.

### `import!`

```julia
import!(fs::FS, src::AbstractString; path=nothing, verify=true) -> Int
```

Replaces directory `path` of `fs` with what `src` holds there, and returns how many files it
brought. `src` is a dump (a folder with `manifest.toml`; `path` is the dumped path by default) or
another RocksFS base (then `path` is required), read from a snapshot. Whatever `path` held is
removed, in its family and in the mounts below it; what is outside `path` is not touched. The
files are written as SST files and ingested.

**Not atomic**: between the removal and the ingest a reader sees the directory empty. Import into a
directory nobody reads yet (a rebuilt project beside the one in use) and switch to it after.

Errors: `path` is the root (load a new base instead), a file, or under a file; there is nothing
to import there (the directory is left as it is); `src` is this base; a path out of place in the
source. `ArgumentError` if `src` is a base and `path` is missing.

### `checkpoint`

```julia
checkpoint(fs::FS, dir::AbstractString)
```

A copy of the whole base, every mount included, at `dir` (which must not exist), made by RocksDB:
its files are hard links where it can, so it is fast and costs little space on the same disk. Open
it with `openfs`. A tool inside one machine (to copy a base before an experiment, for instance);
to move or keep a tree, `RocksFS.dump`.

---

## Errors

### `FSError`

```julia
struct FSError <: Exception
    op::Symbol       # the operation: :read, :write, :rm, :readdir, :mount!, …
    path::String     # the path it was given (or the folder, for :openfs and :compact!)
    msg::String      # the reason
end
```

`showerror` prints `RocksFS.<op>(<path>): <msg>`:

```julia
try
    read(fs, "/users/carla/profile.json")
catch e
    e isa FSError && e.msg == "no such file" || rethrow()
    # answer "not found"
end
```

The messages are stable within a version but are text for people; prefer `isfile`, `isdir`,
`get` and `isvalidname` before the call to branching on `msg` after it. Errors from RocksDB
itself (a locked base, a missing folder, a full disk) are `RocksDB.RocksDBException`, not
`FSError`.

### Summary of messages

| `op` | `msg` |
|:--|:--|
| any | `a path starts with '/' and does not end with one` |
| any | `invalid component "…": letters, digits, '.', '_' and '-' only, and not '.' or '..'` |
| `:read` | `no such file`, `is a directory` |
| `:readdir` | `is a file, not a directory`, `no such directory` |
| `:write` | `is a directory`, `<ancestor> is a file`, `the file system is read-only` |
| `:rm` | `no such file or directory`, `is a directory (use recursive=true)`, `the file system is read-only` |
| `:mount!` | `the file system is read-only`, `the root cannot be mounted`, `is already a mount point`, `<ancestor> is a file`, `is a file`, `is a directory that already exists` |
| `:compact!` | `the file system is read-only` |
| `:openfs` | `column family "…" is not a RocksFS mount point` |

---

## Docstrings

```@docs
RocksFS
FSError
isvalidname
openfs
read(::FS, ::AbstractString)
get(::FS, ::AbstractString, ::Any)
isfile(::FS, ::AbstractString)
isdir(::FS, ::AbstractString)
readdir(::FS, ::AbstractString)
scan
filepaths
find
glob
write(::FS, ::AbstractString, ::Union{AbstractString,AbstractVector{UInt8}})
rm(::FS, ::AbstractString)
Batch
batch(::Function, ::FS)
write(::Batch, ::AbstractString, ::Union{AbstractString,AbstractVector{UInt8}})
rm(::Batch, ::AbstractString)
lock(::Function, ::FS)
mount!
mounts
backup
compact!(::FS)
eachfile
dump
verify_dump
load
import!
checkpoint(::FS, ::AbstractString)
```
