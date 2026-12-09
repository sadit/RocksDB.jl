# Tier 1 Escape Hatch

Tier 2 wraps the parts of RocksDB's C API that come up often, but it
doesn't wrap everything -- and it never will, on purpose (see the "escape
hatch" note in [Where to start](@ref)). When you need something Tier 2
doesn't expose, drop down to `RocksDB.LibRocksDB`, Tier 1's near-direct,
auto-generated `ccall` wrappers over the full C API.

## Pattern: drop down from Tier 2 to Tier 1

Every Tier 2 struct that wraps a C pointer stores it in a `.ptr` field --
`db.ptr`, `options.ptr`, `env.ptr`, and so on. That's the same pointer
Tier 1's functions expect, so you can call them directly:

```julia
using RocksDB

db = RocksDB.opendb(mktempdir() * "/mydb")
put!(db, "a", "1")

RocksDB.property(db, "rocksdb.num-files-at-level0")   # "0": the write is still in the memtable

# rocksdb.jl has no flush wrapper -- but the C API does. Call it directly
# on db.ptr:
fo = RocksDB.LibRocksDB.rocksdb_flushoptions_create()
RocksDB.LibRocksDB.rocksdb_flushoptions_set_wait(fo, Cuchar(1))   # return once it is on disk
errptr = Ref{Ptr{Cchar}}(C_NULL)
RocksDB.LibRocksDB.rocksdb_flush(db.ptr, fo, errptr)
RocksDB.LibRocksDB.rocksdb_flushoptions_destroy(fo)   # your responsibility -- no finalizer down here
errptr[] != C_NULL && error(unsafe_string(errptr[]))

RocksDB.property(db, "rocksdb.num-files-at-level0")   # "1": a new SST file
String(get(db, "a"))                                  # "1"
close(db)
```

A flush writes the memtable (the writes held in memory, also in the
write-ahead log) into a new SST file now, instead of when RocksDB decides
to. Useful before copying a database's folder by hand, or to measure what
the files of a workload look like.

## What you give up

Tier 1 has none of Tier 2's conveniences:

- **No finalizers.** Every `rocksdb_*_create`/`_open` you call has a
  matching `_destroy`/`_close` you must call yourself, in a `try`/`finally`
  if there's any chance of an exception in between -- as in the flush
  example above.
- **No exceptions.** Every fallible Tier 1 function takes a `char **errptr`
  out-parameter instead of throwing. You check it yourself:

  ```julia
  errptr = Ref{Ptr{Cchar}}(C_NULL)
  result = RocksDB.LibRocksDB.rocksdb_some_function(..., errptr)
  if errptr[] != C_NULL
      msg = unsafe_string(errptr[])
      RocksDB.LibRocksDB.rocksdb_free(errptr[])
      error(msg)   # or throw(RocksDB.RocksDBException(msg)) to match Tier 2's own exception type
  end
  ```

  This is exactly what Tier 2's internal `checked` helper automates for
  every Tier 2 function -- it isn't exported, but it's four lines you can
  replicate by hand, or call as `RocksDB.checked` if you're comfortable
  reaching into an internal.
- **No defaults.** Tier 2's `Options` sets zstd compression, a bloom
  filter, a block cache, and `create_if_missing=true` for you; Tier 1's
  `rocksdb_options_create()` starts from RocksDB's own bare defaults.

## When this was exactly backups (and checkpoints)

Until [`BackupEngine`](@ref) was added to Tier 2, backups were the
textbook case for this tutorial (and checkpoints were its example, until
[`checkpoint`](@ref checkpoint(::DB, ::AbstractString)) joined Tier 2 with
SST files and ingestion, for Tier 3's RocksFS): the only way to call
`rocksdb_backup_engine_open_opts` was through `RocksDB.LibRocksDB`
directly on `db.ptr`, managing the backup engine options object, the
`errptr`, and the close call all by hand. See the [Backups](@ref) tutorial
for what moving that into Tier 2 bought: a `BackupEngine` struct with a
finalizer, keyword arguments with sensible defaults, `RocksDBException` on
failure, and a `do`-block form. That's the trade this tutorial is
about -- Tier 1 access whenever you need it, Tier 2 wrappers for whatever
comes up often enough to be worth writing one.
