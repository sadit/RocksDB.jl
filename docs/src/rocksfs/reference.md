```@meta
CurrentModule = RocksDB.RocksFS
```

# [RocksFS reference](@id rocksfs-reference)


This page describes every function and type of `RocksDB.RocksFS`. The module exports `FS`,
`FSError`, `openfs`, `isvalidname`, `isfilename`, `isdirname`, `batch`, `scan`, `filepaths`, `find`,
`glob`, `mount!`, `mounts`, `backup`, `compact!`, `eachfile`, `import!`, `checkpoint` and
`invalidpaths`, and adds methods to `Base` functions (`read`, `write`, `rm`, `mv`, `readdir`,
`isfile`, `isdir`, `ispath`, `get`, `close`, `isopen`, `lock`), so those are called by their usual
names. `batch`, `compact!` and `checkpoint` are methods
of RocksDB.jl's functions of those names, so `using RocksDB, RocksDB.RocksFS` brings no clash.
`RocksFS.dump`, `RocksFS.load` and `RocksFS.verify_dump` are not exported (`Base` has a `dump`, and
`load` is too common a name).

Unless a section says otherwise, a function that takes a path checks its text first and throws
`FSError(op, path, msg)` if it is malformed, or if it is the path of a file where the path of a
directory is needed, or the other way (see [Paths](@ref rocksfs-paths)), with `op` the name of the
function. The check reads nothing from the base.

---

## [Paths](@id rocksfs-paths)

A path is a `String` (any `AbstractString` is accepted and converted) with this form:

- It starts with `/`, and does not end with `/`. The root, `/`, is the only path that ends with
  one, and it is a directory.
- Its names, the parts between slashes, each have one or more characters (no length cap) among
  `A`–`Z`, `a`–`z`, `0`–`9`, `.`, `_` and `-`.
- **A file name** is a stem, a dot and an extension. The stem has one or more characters of the
  alphabet, dots included. The extension has 1 to 16 letters or digits. `profile.json`,
  `001.json`, `a.b.txt`, `u_01-JE.x` and `v.f32` are file names.
  The extension is not `dir`: `a.dir.json` is a file name, and `a.dir` is not.
- **A directory name** has one of two forms. It has no dot: `users`, `u_01-JE` and `001` are
  directory names. Or it is a stem and `.dir` (since 1.2.1): the stem has one or more characters
  of the alphabet, dots included, so `v1.2.dir`, `model-0.6b.dir` and `a.dir` are directory
  names.
- **Names are case sensitive**, as the keys of the base are. Only `.dir` in lower case marks a
  directory: `x.DIR` and `x.Dir` are file names, with the extensions `DIR` and `Dir`.
- A name with a dot that is neither is not a name: `v1.` (no extension), `.keep` and `.dir` (no
  stem), `a.b_c` (the extension has a `_`), an extension of 17 characters, `.` and `..`.
- **The path of a file** has directory names and, last, a file name: `/users/ana/profile.json`,
  `/models/v1.2.dir/config.json`. **The path of a directory** has directory names only:
  `/users/ana`, `/models/v1.2.dir`. A file name before the last place (`/a.json/b.txt`) makes the
  path invalid.
- So there are no empty names (`//`), no spaces, no other punctuation, and no non-ASCII letters
  (`año` is invalid).

A path is therefore the path of a file or of a directory by its text, never both, and nothing has
to be read to know which. A function that needs one kind refuses the other.

Malformed paths, and paths of the wrong kind, throw `FSError` with one of these messages:

```julia
write(fs, "users/x.txt", "")
# ERROR: RocksFS.write("users/x.txt"): a path starts with '/' and does not end with one
write(fs, "/a b.txt", "")
# ERROR: RocksFS.write("/a b.txt"): invalid name "a b.txt": a directory name has letters, digits, '_' and '-', or a stem that can also have dots and then '.dir'; a file name is a stem, a dot and an extension of 1 to 16 letters or digits other than 'dir'
write(fs, "/a.json/b.txt", "")
# ERROR: RocksFS.write("/a.json/b.txt"): "a.json" is the name of a file (it has an extension), and it is used as a directory: a directory name has no dot, or it ends in '.dir'
write(fs, "/users/ana", "")
# ERROR: RocksFS.write("/users/ana"): is the path of a directory: the name of a file ends with a dot and an extension other than 'dir'
readdir(fs, "/users/ana/profile.json")
# ERROR: RocksFS.readdir("/users/ana/profile.json"): is the path of a file (its name has an extension), not of a directory
```

There is no normalization and no escaping: `/a/./b.txt` is rejected, not simplified, and a name
outside the alphabet must be mapped to one inside it by the program (a numeric id, a hash, a
slug). An identifier with dots names a directory with `.dir` after it: `v1.2` as `v1.2.dir`.

!!! note "A final newline is not a name"

    The checks are the regular expressions `^[A-Za-z0-9._-]+\.[A-Za-z0-9]{1,16}\z` for a file
    name, which also must not end in `.dir`, and `^(?:[A-Za-z0-9_-]+|[A-Za-z0-9._-]+\.dir)\z` for
    a directory name: `\z` and not `$`, because in Julia's (PCRE) regular expressions `$` also
    matches before a final `"\n"`. So `isfilename("abc.txt\n")` is `false`, and `"/abc.txt\n"` or
    `"/a\n/b.txt"` throw `FSError`.

!!! note "A base written by RocksFS 1.1 or 1.2.0"

    Until 1.1 any name could be a file or a directory, and in 1.2.0 `dir` was an extension of a
    file. A base written by 1.1 or 1.2.0 can hold paths that are not the path of a file by these
    rules; see [`invalidpaths`](@ref rocksfs-invalidpaths).

### [Byte order](@id rocksfs-byte-order)

RocksDB keeps keys sorted by bytes. In ASCII, `-` (0x2d) and `.` (0x2e) come before `/` (0x2f),
so the key `/a-b/x.txt` sorts *before* `/a/x.txt`, and so does the file `/a.txt`. The functions
deal with this as follows:

- `readdir` returns names sorted as strings (`"a" < "a-b" < "a.txt"`), which is not the order in
  which it meets them in the keys. Its skip to the next child does not depend on the neighbours
  being in any order (see [Design](@ref rocksfs-readdir-by-seeking)).
- `scan` returns files in key order, which is plain string order of the full paths.
- `rm(…; recursive=true)` on `/a` removes exactly the keys that start with `/a/`; `/a-b/x.txt` and
  `/a.txt` are untouched.

With files `/a/x.txt`, `/a-b/x.txt`, `/a.txt`, `/a/y/z.txt` and `/b.txt`:

```julia
readdir(fs)               # ["a", "a-b", "a.txt", "b.txt"]
first.(scan(fs))          # ["/a-b/x.txt", "/a.txt", "/a/x.txt", "/a/y/z.txt", "/b.txt"]
```

### `isfilename`, `isdirname`, `isvalidname`

```julia
isfilename(name::AbstractString) -> Bool
isdirname(name::AbstractString) -> Bool
isvalidname(name::AbstractString) -> Bool
```

- `isfilename`: whether `name` can be the name of a file: a stem, a dot and an extension of 1 to
  16 letters or digits other than `dir`.
- `isdirname`: whether `name` can be the name of a directory: letters, digits, `_` and `-`,
  without a dot, or a stem that can also have dots and then `.dir` (since 1.2.1).
- `isvalidname`: one or the other. Until 1.1 it accepted every name of the alphabet except `.`
  and `..`.

```julia
isdirname("users"), isdirname("v1.2.dir"), isdirname("v1.2")          # (true, true, false)
isfilename("v1.2"), isfilename("a.dir.json"), isfilename("a.dir")     # (true, true, false)
isfilename("x.DIR"), isdirname("x.DIR")                               # (true, false): names are case sensitive
isvalidname(".dir"), isvalidname("v1.")                               # (false, false)
```

They never throw. Use them on anything that comes from outside before interpolating it into a
path: `isdirname` for a user name that becomes a directory, `isfilename` for a file name.

```julia
isfilename("account.json")        # true
isfilename("u_01-JE.x")           # true
isfilename("account")             # false
isfilename(".keep")               # false
isdirname("u_01-JE")              # true
isdirname("v1.2")                 # false
isdirname("v1.2.dir")             # true
isdirname("a/b")                  # false
isdirname(repeat("a", 300))       # true
isvalidname("v1.")                # false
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

- `FSError(:openfs, dir, "column family … is not a RocksFS mount point: …")` if the database has
  a column family whose name is not `default` and is not the path of a directory: it is not a
  RocksFS base, or it is a base written by 1.1 with a mount point whose name has a dot and does
  not end in `.dir`.

`openfs` does not look at the paths of the files. A base written by 1.1 opens also when some of
its paths break the rules of names (see [`invalidpaths`](@ref rocksfs-invalidpaths)).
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

    Every operation on a closed `FS` (`read`, `get`, `isfile`, `isdir`, `ispath`, `readdir`, `scan`,
    `filepaths`, a write, a removal, `mv`, a batch, `mount!`, `backup`, `compact!`, `invalidpaths`) throws `FSError(op, dir, "the file system is closed")`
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
the folder or a backup next to it. Writing to `fs.db` directly bypasses the rules of names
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

The contents of a file (a fresh vector, which the caller may modify). `path` is the path of a
file.

Errors: `FSError(:read, path, "no such file")`, or the error of a path that is the path of a
directory (the root and mount points included).

### `get`

```julia
get(fs::FS, path::AbstractString, default) -> Vector{UInt8} or default
```

The contents of a file, or `default` if there is no file at `path`. `path` is the path of a file:
a malformed path and the path of a directory throw (`op` `:get`).

### `isfile`, `isdir`, `ispath`

```julia
isfile(fs::FS, path::AbstractString) -> Bool
isdir(fs::FS, path::AbstractString) -> Bool
ispath(fs::FS, path::AbstractString) -> Bool
```

- `isfile`: whether a file is stored at `path`. `false` for the path of a directory, without a
  read.
- `isdir`: whether `path` is the root, a mount point, an ancestor of a mount point, or has at
  least one file under it. It looks at one key at most (a seek). `false` for the path of a file,
  without a read.
- `ispath`: `isfile` for the path of a file, `isdir` for the path of a directory.

They throw only for a malformed path, each with its own `op`.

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

Errors: the error of a path that is the path of a file, or
`FSError(:readdir, path, "no such directory")`. An empty mount point is a directory and lists as
`String[]`.

### `scan`

```julia
scan(fs::FS, path::AbstractString="/") -> Vector{Pair{String,Vector{UInt8}}}
```

Every file under the directory `path`, at any depth, as `full path => contents`, sorted by path
(key order: see [Byte order](@ref rocksfs-byte-order)). Files in mounts below `path` are included. It reads
everything into memory, so scan the smallest directory that contains what you need.

A directory that is not there gives an empty vector. `scan` throws for a malformed path and for
the path of a file.

### `filepaths`

```julia
filepaths(fs::FS, path::AbstractString="/") -> Vector{String}
```

The full paths of every file under the directory `path`, at any depth, sorted: what `scan` gives
without the contents (the values are not read). The path of a file gives itself if the file is
there; a path that is not there gives an empty vector. Files in mounts below `path` are included.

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
name among the ones before the first wildcard. Nothing is under a file, so a pattern that goes on
after a file name matches nothing.

---

## Writing

Every write takes the writer's lock and writes one RocksDB write batch. A write reads nothing from
the base: the text of the path says that it is the path of a file, and the rules of names make it
impossible for it to be a directory too. All writing functions throw
`FSError(op, path, "the file system is read-only")` on a read-only handle.

### `write`

```julia
write(fs::FS, path::AbstractString, data::Union{AbstractString,AbstractVector{UInt8}}) -> Int
```

Writes `data` (the bytes of a string, or a byte vector, which is copied) as the whole contents of
the file `path`, replacing it if it exists, and returns the number of bytes. The directories on
the way need not exist and are not created as such: they exist because the file is under them.

Errors (`op` `:write`): the errors of a path that is not the path of a file (malformed, the path
of a directory, a file name used as a directory), and `"the file system is read-only"`.

### `rm`

```julia
rm(fs::FS, path::AbstractString; recursive::Bool=false, force::Bool=false)
```

Removes the file `path` or, with `recursive=true`, the directory `path` and everything under it,
including the contents of mounts below it. Mount points themselves are not removed: they stay as
empty directories, and so do their ancestors. A removal of the root with `recursive=true` empties
the base (mounts stay). `recursive=true` with the path of a file removes the file. Returns
`nothing`.

With `force=true` a removal reads nothing. Without it, `rm` reads whether the path is there: a
point lookup for a file, a seek for a directory.

Errors (`op` `:rm`):

- `"is the path of a directory (use recursive=true)"`: by the text of the path, also with `force`
  and when the directory is not there.
- `"no such file"` or `"no such directory"`, unless `force=true`, in which case nothing happens. A
  mount point, also an empty one, is a directory that is there.
- `"the file system is read-only"`.

### `mv`

```julia
mv(fs::FS, src::AbstractString, dst::AbstractString; force::Bool=false)
```

Moves the file `src` to the path `dst` in one atomic write: a read of `src`, and a RocksDB batch
with the write of `dst` and the removal of `src`, under the writer's lock. `dst` is the path of a
file. `src` is taken as it is stored: it starts with `/` and does not end with one, and it need
not follow the rules of names. That is how a file that RocksFS 1.1 wrote under another kind of
name gets a valid path (see [`invalidpaths`](@ref rocksfs-invalidpaths)). Moving a file onto
itself does nothing. There is no `mv` of a directory: move its files, in a loop over `filepaths`.

Errors (`op` `:mv`): `"no such file"` (with the path `src`), `"already exists (use force=true)"`
(with the path `dst`), the errors of a `dst` that is not the path of a file, and
`"the file system is read-only"`.

### `batch`, `Batch`

```julia
batch(f::Function, fs::FS) -> f's value
write(b::RocksFS.Batch, path, data) -> b
rm(b::RocksFS.Batch, path; recursive=false, force=false) -> b
```

`batch` creates a `RocksFS.Batch`, calls `f(b)`, and applies what `f` staged on `b`: all of it in
one RocksDB write batch, in the order of staging, or nothing. `write(b, …)` and `rm(b, …)` stage
the same operations as `write(fs, …)` and `rm(fs, …)`, with the same arguments, and return `b`.

- The text of a path is checked when the operation is staged, so a malformed path, a path of the
  wrong kind, and the path of a directory given to `rm` without `recursive` throw inside `f`.
- A write and a removal with `force` read nothing when the batch is applied.
- A removal without `force` is checked when `f` returns, under the writer's lock: it is an error
  if its path is not there, counting the operations before it in the batch. A file that the batch
  wrote is there, a file that the batch removed is not, and neither is a file under a directory
  that the batch removed.
- The order is kept: a write staged after a recursive removal survives it, and the last write of
  a path wins.
- If `f` throws, or a removal finds nothing, nothing is written and the exception propagates.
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

Runs `f()` holding the writer's lock (a `ReentrantLock`), the one every write, `mv`, `mount!` and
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
instance `compression=:zstd`); without them it gets the options the base was opened with. `path`
is the path of a directory. A mount point is a directory even when empty, and survives recursive
removals. Mounts can be nested (a mount below another mount). There is no unmount.

Mount the directories that hold large values (images, vectors, lists of megabytes). A walk of a
prefix (`readdir`, `filepaths`, `isdir`, a removal without `force`) seeks, and a seek reads the
block of the next key in each file of the column family; a large value is a large block. In a
column family of their own, the large values are not beside the small files (see
[Design](@ref rocksfs-mounts)).

The options apply now. When the base is reopened, every family gets the options passed to
`openfs`; RocksDB.jl's `opendb` takes one `Options` for all families, so per-mount options are
not restored.

Errors (`op` `:mount!`): the errors of a path that is not the path of a directory,
`"the file system is read-only"`, `"the root cannot be mounted"`, `"is already a mount point"`, and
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

### [`invalidpaths`](@id rocksfs-invalidpaths)

```julia
invalidpaths(fs::FS) -> Vector{String}
```

The paths stored in the base that are not the path of a file by the rules of names, sorted. A
base written by 1.2.1 or later has none. A base written by 1.1 can have some: a file without an
extension, a file under a directory whose name has a dot and does not end in `.dir`. A base
written by 1.2.0 can have one kind: a file with the extension `dir`, which since 1.2.1 is the name of
a directory. It walks every key of the base, in
every column family, without reading the contents; it works on a read-only handle.

Such a file is listed by `readdir`, `filepaths`, `scan` and `eachfile`, which read keys as they
are, and it cannot be read, written or removed by its path, which every function refuses. `mv`
gives it a valid path:

```julia
for p in invalidpaths(fs)
    println(p)                                # decide the new name of each one
end
mv(fs, "/users/ana/visits", "/users/ana/visits.txt")
```

`RocksFS.dump` writes such paths as they are, and `RocksFS.load` and `import!` refuse them: rename
first, then dump.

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

Calls `f(path, contents)` for every file under directory `path`, or for `path` itself if it is the
path of a file, in path order across mount points, as the base was when it was called (a RocksDB snapshot):
what is written meanwhile, by `f` or by anyone, is not seen. One file at a time is in memory,
unlike `scan`. Nothing if `path` is not there.

### `RocksFS.dump`

```julia
RocksFS.dump(fs::FS, dir::AbstractString; path="/", part_bytes=32 * 2^20, depth=nothing,
             level=3, info=nothing) -> Dict
```

Writes the files under directory `path` into `dir` (a folder that does not exist or is empty), as
above, from one snapshot; it works while the base is in use and on a read-only handle. `level` is zstd's.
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
so loading costs about reading the parts. Each path is checked by its text: the path of a file,
after the one before it. Each part must also hold what its manifest entry says. A dump written by
1.1 can hold a path that is not the path of a file by the rules of names; `load` then throws
`FSError(:load, path, …)` with the first such path, and the message says that 1.1 can have
written it. The base comes back open.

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

Errors: `path` is the root (load a new base instead) or the path of a file; there is nothing to
import there (the directory is left as it is); `src` is this base; a path of the source that is
out of place, or that is not the path of a file by the rules of names (a source written by 1.1).
`ArgumentError` if `src` is a base and `path` is missing.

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
`get`, `isfilename` and `isdirname` before the call to branching on `msg` after it. Errors from RocksDB
itself (a locked base, a missing folder, a full disk) are `RocksDB.RocksDBException`, not
`FSError`.

### Summary of messages

| `op` | `msg` |
|:--|:--|
| any | `a path starts with '/' and does not end with one` |
| any | `invalid name "…": a directory name has letters, digits, '_' and '-', or a stem that can also have dots and then '.dir'; a file name is a stem, a dot and an extension of 1 to 16 letters or digits other than 'dir'` |
| any | `"…" is the name of a file (it has an extension), and it is used as a directory: a directory name has no dot, or it ends in '.dir'` |
| one that takes a file | `is the path of a directory: the name of a file ends with a dot and an extension other than 'dir'` |
| one that takes a directory | `is the path of a file (its name has an extension), not of a directory` |
| `:read` | `no such file` |
| `:readdir` | `no such directory` |
| `:write` | `the file system is read-only` |
| `:rm` | `is the path of a directory (use recursive=true)`, `no such file`, `no such directory`, `the file system is read-only` |
| `:mv` | `no such file`, `already exists (use force=true)`, `the file system is read-only` |
| `:mount!` | `the file system is read-only`, `the root cannot be mounted`, `is already a mount point`, `is a directory that already exists` |
| `:compact!` | `the file system is read-only` |
| `:openfs` | `column family "…" is not a RocksFS mount point: …` |
| `:load`, `:import!` | `the paths are not in increasing order (after "…")`, and the errors of a path that is not the path of a file |

---

## Docstrings

```@docs
RocksFS
FSError
isfilename
isdirname
isvalidname
openfs
read(::FS, ::AbstractString)
get(::FS, ::AbstractString, ::Any)
isfile(::FS, ::AbstractString)
isdir(::FS, ::AbstractString)
ispath(::FS, ::AbstractString)
readdir(::FS, ::AbstractString)
scan
filepaths
find
glob
write(::FS, ::AbstractString, ::Union{AbstractString,AbstractVector{UInt8}})
rm(::FS, ::AbstractString)
mv(::FS, ::AbstractString, ::AbstractString)
Batch
batch(::Function, ::FS)
write(::Batch, ::AbstractString, ::Union{AbstractString,AbstractVector{UInt8}})
rm(::Batch, ::AbstractString)
lock(::Function, ::FS)
mount!
mounts
backup
compact!(::FS)
invalidpaths
eachfile
dump
verify_dump
load
import!
checkpoint(::FS, ::AbstractString)
```
