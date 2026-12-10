```@meta
CurrentModule = RocksDB.RocksFS
```

# [RocksFS: a file system on RocksDB](@id rocksfs-home)


RocksFS, Tier 3 of RocksDB.jl, stores a tree of files in one RocksDB database.
A file is a key, such as `/users/ana/profile.json`, and its contents are the value: bytes, which
are JSON most of the time but can be anything (text, an image, a raw vector). Directories are not
stored; they are the prefixes of the keys. The name of a file ends with a dot and an extension, and
the name of a directory has no dot, or it ends in `.dir`, so a path says by its text which of the
two it is.

It is a small layer over Tier 2 (`DB`, `WriteBatch`, `DBIterator`, `Snapshot`, ...). It gives a
program the operations of a file system (`write`, `read`, `readdir`, `rm`, `isdir`, ...) with
what RocksDB adds: atomic batches of several writes and removals, one database instead of
thousands of small files, fast prefix walks, compression, backups and compaction.

---

## When to use it

RocksFS fits data that a program would naturally keep as many small files in folders:

- user accounts, each with a few JSON files;
- saved sessions or conversations, one file per step;
- per-user settings, tokens, invitations, logs;
- small blobs (images, vectors) next to the records that point to them.

It is a good choice when you want those files to change **together** (create an account and its
first key in one step, or nothing), when there are too many of them for a real file system to be
comfortable, or when a backup must be consistent.

It is not a general database: there are no queries over the contents, no secondary indexes, and
one process writes (see [the mental model](@ref rocksfs-mental-model)). It is not a mountable file system
either: it is a Julia API, and other programs see a RocksDB folder.

---

## A taste

```julia
using RocksDB, RocksDB.RocksFS

fs = openfs(joinpath(mktempdir(), "accounts"))
write(fs, "/users/u1/account.json", """{"name": "Ana"}""")       # 15
read(fs, "/users/u1/account.json", String)                         # "{\"name\": \"Ana\"}"
readdir(fs, "/users")                                              # ["u1"]

batch(fs) do b                                     # all of these, or none
    write(b, "/users/u1/sessions/s1/session.json", "{}")
    write(b, "/users/u1/sessions/s1/steps/001.json", """{"q": "hello"}""")
    rm(b, "/users/u2"; recursive=true, force=true)
end

first.(scan(fs, "/users/u1"))       # every file below, in order
# ["/users/u1/account.json", "/users/u1/sessions/s1/session.json",
#  "/users/u1/sessions/s1/steps/001.json"]

mount!(fs, "/blobs"; compression=:zstd)   # a directory on its own column family
close(fs)
```

The [tutorial](@ref rocksfs-tutorial) goes through every operation with outputs from a real run.

---

## [Mental model](@id rocksfs-mental-model)

**Paths.** A path is text. It starts with `/` and does not end with one, and each name between
slashes has letters, digits, `.`, `_` and `-`, of any length. There is no escaping and no Unicode:
whatever a visitor types (a name, a title) must not reach a path unchecked. An identifier made by
the program (`u1`, `2026-12-01`, a random token) fits the alphabet.

**A name says what it is.** The name of a file is a stem, a dot and an extension of 1 to 16
letters or digits: `profile.json`, `001.json`, `2026-12-01.md`, `v.f32`. The name of a directory
has one of two forms. It has no dot: `users`, `ana`, `s1`. Or it ends in `.dir`, and then its
stem can have dots: `v1.2.dir`, `model-0.6b.dir`. In a path, every name but the last is a
directory name. So a path is the path of a file or of a directory by its text alone, never both,
and RocksFS reads nothing from the base to keep that true. `isfilename` and `isdirname` check one
name.

Three consequences follow. A file needs an extension (`README.md`, not `README`). The one
extension that a file cannot have is `dir`. An identifier with dots (`v1.2`) names a directory
with `.dir` after it (`v1.2.dir`).

**Names are case sensitive**, because the keys of the base are: `Notes.md` and `notes.md` are two
files. So only `.dir` in lower case marks a directory. `x.DIR` and `x.Dir` are names of files, as
with any other extension, and a file `x.DIR` can be beside a directory `x.dir`.

**Implicit directories.** Only files are stored. A directory exists while some file lives under
it, as in git: write `/a/b/c.txt` and `/a` and `/a/b` are directories; remove `/a/b/c.txt` and
they are gone. There is no `mkdir` and there are no empty directories (the root and mount points
are the exceptions: they always exist).

**Batches.** `batch(fs) do b ... end` stages writes and removals on `b` and applies them, in
order, in one RocksDB write batch. A write staged after a recursive removal survives it, so
"empty the directory `/x`, then write `/x/new.json`" is a valid batch. If the block throws, or a
removal without `force` finds nothing to remove, nothing is written. A single `write(fs, ...)` or
`rm(fs, ...)` is a batch of one.

**Mount points.** `mount!(fs, "/blobs")` puts the directory `/blobs` on its own RocksDB column
family, which can have its own compression and tuning. Paths do not change: `/blobs/x` is read
and written as before. Batches span mounts atomically.

**One writer.** RocksDB lets one process open a base for writing. Inside that process the writes
are serialized by a lock, and `lock(fs) do ... end` holds it while you read, check and write (a
counter, a token used once). Other processes can open the same base read-only, and they see it
as it was when they opened it.

The [design page](@ref rocksfs-design) explains how each of these maps onto RocksDB, and what it costs.

---

## [Incompatible changes in 1.2.1](@id rocksfs-incompatible-1-2-1)

RocksDB.jl 1.2.1 (2026-12-10) adds one form of directory name: a name that ends in `.dir` is the
name of a directory, and its stem can have dots (`v1.2.dir`). In 1.2.0 the name of a directory had
no dot, so a name that comes from data and has dots, such as a version or the name of a model,
had to be changed before it could name a directory. A program written for 1.2.0 changes this:

- **No file has the extension `dir`.** In 1.2.0, `thing.dir` was the name of a file. In 1.2.1 it is
  the name of a directory: `write(fs, "/a/thing.dir", …)` is an error, and
  `write(fs, "/a/thing.dir/x.txt", …)`, an error in 1.2.0, writes a file. Names are case sensitive,
  so `thing.DIR` is still the name of a file.
- **`isfilename("thing.dir")`** is `false`, and **`isdirname("thing.dir")`** is `true`.
  `isdirname("v1.2.dir")` is `true`, where it was `false`. Code that tests a name with
  `isdirname` to know that the name has no dot must test for the dot itself.
- **A base written by 1.2.0** that has a file with the extension `dir`: that file cannot be read or
  written by its path. `invalidpaths(fs)` lists it, and `mv(fs, src, dst)` gives it another
  extension. `RocksFS.load` and `import!` refuse a dump or a base that holds such a path, and the
  error names the first one.

Nothing else changes: the functions, the batches, the dumps and the format of a dump are those of
1.2.

## [Incompatible changes in 1.2.0](@id rocksfs-incompatible-1-2)

RocksDB.jl 1.2.0 (2026-12-10) changes what a name can be. In 1.1, any name could be a file or a
directory, and every write read the base to check that a path was not both. In 1.2.0, the name
says which it is, and no write reads the base. A program written for 1.1 changes this:

- **Every file has an extension.** `write(fs, "/users/ana/visits", …)` is an error: use
  `/users/ana/visits.txt`. The extension has 1 to 16 letters or digits.
- **No directory has a dot.** `/v1.2/notes.md` is an error: use `/v1_2/notes.md`. A mount point is
  a directory, so its name has no dot either. (Since 1.2.1 a directory name can also end in
  `.dir`, with dots in its stem: `/v1.2.dir/notes.md`.)
- **`isvalidname`** is `false` for a name with a dot that is not a file name (`v1.`, `.keep`,
  `a.b_c`). `isfilename` and `isdirname` are new, and they check one kind of name each.
- **A function takes a path of its kind.** `read`, `get` and `write` take the path of a file.
  `readdir`, `scan`, `mount!`, and the `path` of `RocksFS.dump` and `import!` take the path of a
  directory. `rm` of the path of a directory needs `recursive=true`, also with `force` and when
  the directory is not there. `isfile` of the path of a directory, and `isdir` of the path of a
  file, are `false`.
- **Errors that no longer exist.** A write never fails with "is a directory" or "… is a file"
  after reading the base: a path of the wrong kind fails by its text, when it is given. `get` of
  the path of a directory throws, where it returned the default.
- **`mv(fs, src, dst)`** is new: it moves a file in one atomic write.
- **A base written by 1.1.** `openfs` opens it, and does not look at its paths. A file whose path
  breaks the rules cannot be read or written by that path. `invalidpaths(fs)` lists such paths,
  and `mv` gives each one a valid path, because it takes its source as it is stored. A mount point
  whose name has a dot cannot be renamed, and `openfs` refuses a base that has one: with 1.1, write
  its files into a new base whose mount points have no dot.
- **A dump written by 1.1.** `RocksFS.load` and `import!` refuse a dump or a base that holds a
  path that breaks the rules, and the error names the first such path. Rename in the base, and
  dump it again.

The [design page](@ref rocksfs-names) has the reason and its measurement.

---

## Installation

RocksFS is Tier 3 of RocksDB.jl: installing RocksDB.jl installs it, and nothing else is needed
(it uses only Julia's standard library and libzstd, which RocksDB's binaries already bring).

```julia
using Pkg
Pkg.add("RocksDB")

using RocksDB, RocksDB.RocksFS
```

`batch`, `compact!` and `checkpoint` are methods of RocksDB.jl's functions of those names, so
`using RocksDB` and `using RocksDB.RocksFS` together bring no clash. The tests of RocksFS run with
the package's (`Pkg.test("RocksDB")`).

---

## [A use case: accounts kept by a web service](@id rocksfs-a-use-case)

A web service can keep its user accounts and saved sessions in a RocksFS tree:
`/users/<uid>/account.json`, the SHA-256 of each access key, invitations, and each saved
conversation as a directory (`/users/<uid>/sessions/<sid>/`) with one file per step. Redeeming an
invitation is one batch (the new account, its first key and the invitation marked as used), and
the read-check-write steps (a one-time invitation, the number of guests created today) run under
`lock(fs)`.

The service is the one process that writes the tree. A maintenance script therefore cannot open it
while the service runs. The service can instead offer the tree through a few HTTP routes for its
administrators (read a file, list a directory, apply a batch), and the script can wrap them in a
type with the same methods as `FS` (`read`, `get`, `isfile`, `isdir`, `readdir`, `scan`, `batch`
with `write` and `rm`, ...). The same script then works on the running service or, with the
service stopped, on the base opened directly:

```julia
"How many saved sessions each user has; `t` is an `FS`, or anything with the same methods."
sessions_per_user(t) =
    Dict(u => (d = "/users/$u/sessions"; isdir(t, d) ? length(readdir(t, d)) : 0) for u in readdir(t, "/users"))

openfs(sessions_per_user, "data/accounts"; readonly=true)      # the service is stopped
```

A batch sent to the service is still all or nothing: the service applies it with `batch`. What
does not travel is `lock(f, fs)`: a read followed by a write from the script are two requests, so a
read-check-write that must not interleave with the service's own writes belongs in the service.

---

## Contents

- **[Tutorial](@ref rocksfs-tutorial)**: a small "notes per user" store, built step by step: writing and
  reading, listing, scanning, removing, batches, the lock, a mount for blobs, reopening, a
  read-only reader in another process, backup and restore, compaction, and dumps.
- **[Reference](@ref rocksfs-reference)**: every function and type, with its errors and edge cases, and
  the rules for paths.
- **[Design](@ref rocksfs-design)**: how RocksFS is built on RocksDB, why it and not RocksDB alone or a
  directory tree, its limits, and measurements.
