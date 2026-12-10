# RocksDB

[![Stable](https://img.shields.io/badge/docs-stable-blue.svg)](https://sadit.github.io/RocksDB.jl/stable/)
[![Dev](https://img.shields.io/badge/docs-dev-blue.svg)](https://sadit.github.io/RocksDB.jl/dev/)
[![Build Status](https://github.com/sadit/RocksDB.jl/actions/workflows/CI.yml/badge.svg?branch=main)](https://github.com/sadit/RocksDB.jl/actions/workflows/CI.yml?query=branch%3Amain)
[![Coverage](https://codecov.io/gh/sadit/RocksDB.jl/branch/main/graph/badge.svg)](https://codecov.io/gh/sadit/RocksDB.jl)

Julia bindings for [RocksDB](https://rocksdb.org/), Facebook's embedded
persistent key-value store, built on a from-scratch
[BinaryBuilder.jl](https://github.com/JuliaPackaging/BinaryBuilder.jl) recipe
(see [`bindings/`](bindings/)) with support for all five compression
backends RocksDB offers (Snappy, zlib, bzip2, LZ4, Zstd), plus io_uring on
Linux (jemalloc was tried and reverted -- see
[`bindings/README.md`](bindings/README.md) for why).

The package exposes RocksDB at three levels:

1. **`RocksDB.LibRocksDB`** -- near-direct, auto-generated `ccall` wrappers
   over RocksDB's entire C API. Anything the C API can do, this can do.
2. **Mid-level API** (`RocksDB.opendb`, `RocksDB.DB`, `put!`, `get`,
   `delete!`, `RocksDB.WriteBatch`, `RocksDB.DBIterator`, ...) -- idiomatic
   Julia wrappers with sensible defaults, for everyday use.
3. **`RocksDBDict`**, **`RocksDB.ColumnFamilies`**, and
   **`RocksDB.RocksDBSnapshotView`** -- an `AbstractDict`-like facade with
   compression and cache/environment knobs surfaced directly in its
   constructor, atomic batch writes, column families as dict-like
   sub-namespaces, and read-only point-in-time snapshot views; and
   **`RocksDB.RocksFS`**, a file system of paths over one database (implicit
   directories, names that say whether they are a file or a directory,
   atomic batches, column families as mounted directories, reproducible
   dumps).

## Installation

The package can be installed with the Julia package manager.
From the Julia REPL, type `]` to enter the Pkg REPL mode and run:

```julia
pkg> add RocksDB
```

## Quick start

### Tier 2: mid-level API

```julia
using RocksDB

RocksDB.opendb("mydb"; compression = :zstd) do db
    put!(db, "hello", "world")
    get(db, "hello")            # UInt8[...] ("world")
    delete!(db, "hello")

    wb = RocksDB.WriteBatch()
    put!(wb, "a", "1")
    put!(wb, "b", "2")
    write!(db, wb)

    for (k, v) in RocksDB.DBIterator(db)   # sorted key order
        println(String(k), " => ", String(v))
    end
end
```

### Tier 3: `RocksDBDict`

```julia
using RocksDB

d = RocksDBDict{String,String}("mydb2"; compression = :lz4, block_cache_size = 64 * 1024^2)
d["a"] = "1"
d["b"] = "2"
collect(keys(d))   # sorted, unlike Base.Dict

RocksDB.batch(d) do b
    b["c"] = "3"
    b["d"] = "4"
end   # committed atomically

close(d)
```

### Tier 3: column families as sub-namespaces

```julia
using RocksDB

store = RocksDB.ColumnFamilies{String,String}("mydb3"; column_families = ["default", "users", "sessions"])

store["users"]["alice"] = "admin"      # each column family is its own RocksDBDict,
store[:sessions]["tok-1"] = "active"   # sharing one underlying DB connection
store["default"]["site_name"] = "example.org"

haskey(store["sessions"], "alice")     # false -- column families are separate keyspaces
new_cf = create_column_family(store, "logs")
new_cf["l1"] = "started"

close(store)   # closes the shared DB and every RocksDBDict handed out
```

### Tier 3: point-in-time snapshot views

```julia
using RocksDB

d = RocksDBDict{String,String}("mydb4")
d["k1"] = "before"

view = RocksDB.snapshot(d)   # or: RocksDB.snapshot(d) do view ... end
d["k1"] = "after"
d["k2"] = "added after the snapshot"

view["k1"]            # "before" -- unaffected by writes made after the snapshot
haskey(view, "k2")     # false
collect(view)          # only ["k1" => "before"]

view["k1"] = "nope"    # errors: RocksDBSnapshotView is read-only

close(view)            # releases only the snapshot -- `d` (and its underlying
                        # connection) keeps working normally afterward
d["k3"] = "still fine"
```

Note: `length(view)` is **not** point-in-time consistent (RocksDB's
key-count estimate has no snapshot parameter in the C API) -- only
indexing and iteration are.

### Tier 3: `RocksDB.RocksFS`, a file system of paths

Keys are paths, values are the files' contents; directories are implicit, and several writes and
removals go together in one atomic batch. A file name ends with a dot and an extension
(`account.json`), and a directory name has no dot (`users`) or ends in `.dir` (`v1.2.dir`), so a
path is the path of a file or of a directory by its text, never both, and a write reads nothing
from the base. Column families
become directories mounted on the root.

```julia
using RocksDB, RocksDB.RocksFS

fs = openfs("data/accounts")
write(fs, "/users/u1/account.json", """{"name": "Ana"}""")
read(fs, "/users/u1/account.json", String)
readdir(fs, "/users")                     # ["u1"]
batch(fs) do b                            # atomic: all or nothing
    write(b, "/users/u1/sessions/s1/session.json", "{}")
    rm(b, "/users/u2"; recursive=true, force=true)
end
scan(fs, "/users/u1")                     # every file below, path => bytes, in order
find(fs, "/users"; name="*.json")         # by name, like the shell's find
glob(fs, "/users/*/sessions/**/*.json")   # by path pattern, like the shell's glob
mount!(fs, "/vectors")                    # a directory on its own column family
RocksFS.dump(fs, "dump"; depth=2)         # reproducible tar.zst parts and a manifest
close(fs)
```

#### Why RocksFS, and not RocksDB or a directory tree?

**Over RocksDB directly.** RocksDB gives sorted byte keys and leaves the layout to you; every
application then invents its own key encoding, prefixes and indexes, and gets the same things
wrong (a prefix scan for `doc:1` that also matches `doc:10`). RocksFS fixes one layout: paths in a
small alphabet with `/` as the separator, so a directory is an unambiguous key range; directories
are implicit, and a name says whether it is a file or a directory, so a path is never both;
`readdir` jumps between children instead of scanning; a recursive removal is one range deletion; a directory
can live in its own column family with its own options (`mount!`); and a tree can be listed
(`find`, `glob`) and dumped as plain tar files. Measured on two indexes stored both ways, with
binary keys in column families and as paths (a full-text index of about 340,000 documents, and the
records of a vector index of about 80,000): reads cost about the same (0.1 % more on a full-text
query that reads its posting lists from the base; 0.71 against 0.58 ms for 100 records by id), and
so does disk (2 % more). Those two indexes were measured on 2026-12-09, with version 1.1. A write
reads nothing since 1.2.0, so a batch costs what the same keys cost in a RocksDB batch: measured on
2026-12-10, 1,000 new records with a lookup entry each (2,000 new files) took 4.9 ms in a RocksFS
batch and 5.6 ms as a raw `WriteBatch` of the same keys (median of 20 batches, on a base of 80,000
such records; the difference is within the noise of the run).

**Over a directory tree.** Hundreds of thousands of small files are what file systems do worst. On
a corpus of 346,712 JSON files (607 MB of contents), the tree took 1.8 GB on XFS and a RocksFS base
361 MB (blocks and inodes, against zstd); unpacking it into files took 36 s, loading it into
RocksFS 6.9 s. A file system has no transaction across files (a document and its parts can be left
half written), no consistent view of a tree while it changes, and a 255-byte limit per name;
RocksFS has atomic batches, snapshot reads and dumps, and no limit. A base is one folder: a
checkpoint copies it in milliseconds, backups are incremental, and a dump is reproducible.

**When not to use it.** One process writes (others open the base read-only, and see it as it was
when they opened it); a write replaces a whole file (no append, no seek, no metadata); names are
ASCII letters, digits, `.`, `_` and `-`, a file name has an extension, and a directory name has no
dot or ends in `.dir`; it is not a mounted file system, so `ls` and editors need a dump; large blobs (hundreds of
MB) are better as plain files beside it, and values of megabytes in a directory mounted on its own
column family (`mount!`), because a walk of a directory reads the blocks next to it; empty
directories do not exist.

The measurements were made on a two-socket Xeon server with an XFS disk, one thread, page cache
warm. The manual has a tutorial, the reference and the design of RocksFS.

#### Incompatible changes in 1.2.1

Version 1.2.1 (2026-12-10) adds one form of directory name in RocksFS: a name that ends in `.dir`
is the name of a directory, and its stem can have dots (`v1.2.dir`, `model-0.6b.dir`). A name
that comes from data, such as a version, then names a directory without a change of its dots. A
name without `.dir` still cannot have a dot and be a directory. The kind of a path is still read
from its text, so a write still reads nothing. A program written for 1.2.0 changes this:

- No file has the extension `dir`: `thing.dir` is the name of a directory. Names are case
  sensitive, as the keys of the base are, so `thing.DIR` is the name of a file.
- `isfilename("thing.dir")` is `false`, and `isdirname("v1.2.dir")` is `true`.
- A file that 1.2.0 wrote with the extension `dir` cannot be read by its path. `invalidpaths(fs)`
  lists it, and `mv` gives it another extension.

#### Incompatible changes in 1.2.0

Version 1.2.0 (2026-12-10) changes what a name can be in RocksFS. In 1.1 any name could be a file
or a directory, and every write read the base to check that a path was not both. Measured on
2026-12-10 on an index built in blocks that write 20,000 new small files each: with values of
megabytes in the same column family, a block took 36 to 140 s instead of 3 s, because the check of
a new file is a seek, and a seek reads the block of the next key in each file. In 1.2.0 the name
says its kind, and no write reads the base. A program written for 1.1 changes this:

- Every file has an extension of 1 to 16 letters or digits: `/users/ana/visits.txt`, not
  `/users/ana/visits`.
- No directory, and no mount point, has a dot in its name: `/v1_2/notes.md`, not `/v1.2/notes.md`.
  (Since 1.2.1 a directory name can also end in `.dir`: `/v1.2.dir/notes.md`.)
- `read`, `get` and `write` take the path of a file. `readdir`, `scan`, `mount!`, and the `path`
  of `RocksFS.dump` and `import!` take the path of a directory. `rm` of the path of a directory
  needs `recursive=true`.
- `isfilename` and `isdirname` check one kind of name each. `isvalidname` is `false` for a name
  with a dot that is not a file name.
- `mv(fs, src, dst)` moves a file in one atomic write.
- A base written by 1.1 opens, and `invalidpaths(fs)` lists its paths that break the rules. `mv`
  takes its source as it is stored, so it gives each one a valid path. `RocksFS.load` and
  `import!` refuse a dump or a base that holds such a path.

The manual has the whole list in the first page of RocksFS, and the reason in its design page.

### Tier 1: escape hatch

```julia
using RocksDB

opts = RocksDB.LibRocksDB.rocksdb_options_create()
RocksDB.LibRocksDB.rocksdb_options_set_create_if_missing(opts, true)
# ... anything in rocksdb/c.h is available under RocksDB.LibRocksDB
```

## Development

See [`CLAUDE.md`](CLAUDE.md) for the project's internal architecture notes
(version pins, why things are built the way they are, what's deferred).

## License

MIT. See [`LICENSE`](LICENSE).
