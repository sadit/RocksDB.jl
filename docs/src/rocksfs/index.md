```@meta
CurrentModule = RocksDB.RocksFS
```

# [RocksFS: a file system on RocksDB](@id rocksfs-home)


RocksFS, Tier 3 of RocksDB.jl, stores a tree of files in one RocksDB database.
A file is a key, such as `/users/ana/profile.json`, and its contents are the value: bytes, which
are JSON most of the time but can be anything (text, an image, a raw vector). Directories are not
stored; they are the prefixes of the keys.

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

**Paths.** A path is text. It starts with `/` and does not end with one, and each component is one
or more characters among letters, digits, `.`, `_` and `-`, of any length (and not `.` or `..`). There is no
escaping and no Unicode: whatever a visitor types (a name, a title) must not reach a path
unchecked, and `isvalidname` checks one component. An identifier made by the program (`u1`,
`2026-12-01.md`, a random token) fits the alphabet.

**Implicit directories.** Only files are stored. A directory exists while some file lives under
it, as in git: write `/a/b/c` and `/a` and `/a/b` are directories; remove `/a/b/c` and they are
gone. There is no `mkdir` and there are no empty directories (the root and mount points are the
exceptions: they always exist).

**A path is a file or a directory, never both.** Writing `/a/b` fails while `/a/b/c` exists, and
writing `/a/b/c` fails while `/a/b` is a file. RocksFS checks this on every write.

**Batches.** `batch(fs) do b ... end` stages writes and removals on `b` and applies them in one
RocksDB write batch. Each staged operation is checked against the base *and the operations before
it in the batch*, so "remove the directory `/x`, then write the file `/x`" is a valid batch. If a
check fails or the block throws, nothing is written. A single `write(fs, ...)` or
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
