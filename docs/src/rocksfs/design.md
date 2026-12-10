```@meta
CurrentModule = RocksDB.RocksFS
```

# [RocksFS design](@id rocksfs-design)


RocksFS is a thin layer over Tier 2 of RocksDB.jl (`DB`, `WriteBatch`, `DBIterator`, `Snapshot`,
`SstFileWriter`, `ingest!`).
This page explains how each idea of the [mental model](@ref rocksfs-mental-model) is mapped onto
RocksDB, what that costs, where the limits are, and what the measurements say about how to run
it.

---

## [Why RocksFS, and not RocksDB or a directory tree?](@id rocksfs-why)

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
dot or ends in `.dir`; it is not a mounted file system, so `ls` and
editors need a dump; large blobs (hundreds of MB) are better as plain files beside it; empty
directories do not exist.

The measurements were made on a two-socket Xeon server with an XFS disk, one thread, page cache
warm.

---

## [Key layout](@id rocksfs-key-layout)

Each file is one key-value pair. The key is the path's bytes and the value is the contents;
nothing else is stored: no directory entries, no sizes, no timestamps.

```
key (default column family)                  value
/users/ana/notes/2026-12-01.md               # Monday\nBuy rice.
/users/ana/profile.json                      {"name": "Ana", "lang": "en"}
/users/luis/profile.json                     {"name": "Luis"}
```

A directory is a key prefix: `/users/ana` is the set of keys that start with `/users/ana/`, and
the root is the prefix `/`, which every key has. Since RocksDB keeps keys sorted by bytes, the
files of a directory are contiguous, and every operation on a directory is a walk or a deletion
over a range of keys.

A mount point is a column family named after its path (see [below](@ref rocksfs-mounts)). Inside it the keys
are relative to the mount point, with a leading `/`: the file `/blobs/ana/photo-001.bin` is the
key `/ana/photo-001.bin` in the family `/blobs`. The mount point itself corresponds to the prefix
`/` of its family, and so is never a key.

### Why `0` ends a prefix

To delete or bound a directory, RocksFS needs the first key after all the keys with a prefix such
as `/a/`. It is `/a0`: the prefix with its final `/` (byte 0x2f) replaced by `0` (byte 0x30, the
next byte value). A key in the range `[/a/, /a0)` starts with `/a` followed by a byte at least
0x2f and less than 0x30, which can only be `/`; and every key that starts with `/a/` is less
than `/a0`. So the half-open range is exactly the directory. `0` is a valid name character, but
the bound is exclusive: a sibling named `/a0` is not in the range.

### Byte order and neighbours

`-` (0x2d) and `.` (0x2e) sort before `/`. The keys of a directory `/a` are contiguous, but the
files `/a-b/x.txt` and `/a.txt` sort *before* them:

```
/a-b/x.txt
/a.txt
/a/x.txt
/a/y/z.txt
/b.txt
```

Nothing relies on the neighbours of a prefix: every walk starts with a seek to the prefix and
stops at the first key without it, and every range deletion uses the exact bounds above. The one
visible effect is ordering: `scan` returns paths in this key order, while `readdir` sorts its
names as strings (`a`, `a-b`, `a.txt`).

---

## Reading

A file read is a point lookup (`get`) in the family that owns the path. `isdir` seeks to the
directory's prefix and looks at one key: if it starts with the prefix, the directory exists. Mount
points answer from the list of mounts without touching RocksDB. `isfile` of the path of a
directory and `isdir` of the path of a file answer `false` from the text of the path.

A seek is not free of what is beside the prefix. RocksDB positions an iterator in each of its
files, and in each one it reads the block of the next key, also when that key is past the prefix.
A value of megabytes is a block of megabytes. A directory of small files that sits beside large
values in the same column family therefore pays for them on every walk of a prefix (`isdir`,
`readdir`, `filepaths`, a removal without `force`). Keep large values in a
[mount point](@ref rocksfs-mounts).

### [`readdir` by seeking](@id rocksfs-readdir-by-seeking)

`readdir` must not read every file below a directory to list its children: a user directory can
hold thousands of session steps. It walks the prefix with an iterator and jumps:

1. Seek to the prefix `pre` (for `/users/ana`, `pre` is `/users/ana/`).
2. Take the current key and the part `rest` after `pre`.
   - If `rest` has no `/`, it is a file directly under the directory: record its name and
     advance one key.
   - Otherwise its first component `name` is a subdirectory: record `name` and seek to
     `pre * name * "0"`, the first key after everything under `pre * name * "/"`.
3. Stop at the first key that does not start with `pre`.

So the cost is one seek per child, whatever the number of files below each child. The names are
collected in the order the keys give them, which is not string order (`a-b` comes before `a`
here, by the byte order above), so the result is sorted at the end; mount points below the
directory add their first component, and duplicates are removed.

`scan` is the opposite: it iterates every key under the prefix, values included, and also
iterates each mount below it, then sorts the union by path if mounts were involved.

---

## Writing

### Recursive removal as range deletions

`rm(path; recursive=true)` does not list the files it removes. It adds one range deletion,
`[pre, prefixend(pre))`, to the write batch for the family that owns `path`, and one more for the
whole key space (`[/, 0)`) of each mount below `path`. RocksDB records a range deletion as a
single tombstone, so removing a directory of a million files costs the same as removing one of
two. The space comes back when compaction rewrites the files that hold the removed keys
(`compact!(fs)` forces it).

Mount points are not keys, so they survive: after a recursive removal they are empty
directories, and their ancestors remain directories.

### [Names that say their kind](@id rocksfs-names)

A file system must not hold a file `/a` and a file `/a/b`: the first makes `/a` a file and the
second makes it a directory, and a dump of the tree could not be unpacked into real files. There
are two ways to keep that from happening.

**Version 1.1 checked every write against the base.** Any name could be a file or a directory, so
a write of `/a/b` read whether `/a` was a file (a point lookup for each directory above it), and
whether `/a/b` was a directory (a seek to `/a/b/`). The checks also had to see the earlier
operations of the same batch, which needed a model of the batch in memory. Measured on
2026-12-09, a new small file in a batch cost about 2.3 times a raw RocksDB write.

The seek was the larger problem. Measured on 2026-12-10 on a full-text index built in blocks of
10,000 documents, where each block writes 20,000 new small files (a record and a lookup entry for
each document) in one batch:

| layout and check | time of a block |
|:--|:--|
| posting lists and document vectors, values of megabytes, in the column family of the small files; the check of 1.1 | 36 to 140 s, after the fourth block |
| the same values in mount points; the check of 1.1 | 2.6 to 3.0 s |
| the same writes without any check | 2.3 to 2.6 s |

The first four blocks took about 3 s each in every layout. A profile of a slow block had 93 % of
its samples in the seek of the check: the check of a new file seeks to its path, and the seek
reads the block of the next key in each file of the column family (see "Reading" above). With the
large values elsewhere the seek reads small blocks.

**Since version 1.2.0 a name says its kind.** A file name ends with a dot and an extension; a
directory name has no dot (1.2.1 adds a second form, below). The path of a file has directory names
and, last, a file name. Then
`/a` and `/a/b` cannot both be files: `/a` is not the path of a file, and in `/a.txt/b.txt` a
file name is used as a directory, which is not a path at all. The rule holds by the text of the
paths, for every base that only RocksFS 1.2.0 or later wrote, and a write reads nothing. Files such as
`profile.json` and `001.json` under directories such as `users` and `ana` already follow it.

The extension has at most 16 characters so that a dot inside an identifier is less often taken
for one, and the limit is not needed for the rule itself. The cost of the rule is in the names: a
file needs an extension (`README.md`, an empty marker `0001.id`), and in 1.2.0 an identifier with
dots could not name a directory until its dots were mapped to another character.

**Since version 1.2.1 a directory name can end in `.dir`.** A name that comes from data often has
dots: a version (`v1.2`), the name of a model (`small-0.6b`), an identifier made of parts. In 1.2.0
such a name could not be a directory. A program had to escape its dots, and then the name in the
tree was not the name in the data. In 1.2.1 a name that ends in `.dir` is the name of a directory,
and its stem can have dots: `v1.2.dir`, `small-0.6b.dir`. A name without `.dir` still cannot have
a dot and be a directory.

The exception breaks nothing, because the kind is still read from the text of one name, with no
read of the base:

- A name that ends in `.dir` is a directory name.
- Any other name with a dot is a file name, when what follows its last dot is an extension, or it
  is not a name.
- A name without a dot is a directory name.

No name is in two of these cases, so a path is still the path of a file or of a directory and
never both. The one thing that a file loses is the extension `dir`. Names are case sensitive,
because the keys of the base are compared byte by byte: `x.DIR` does not end in `.dir`, so it is
the name of a file, with the extension `DIR`, and it can be beside a directory `x.dir`. The
suffix is part of the name: the directory `v1.2.dir` and the directory `v1` are two directories,
and a dump extracted to a file system has a folder named `v1.2.dir`.

A directory is still a prefix of keys. The files of `/a.dir` are the keys that start with
`/a.dir/`, and the bounds of a range deletion are computed from that prefix as for any directory
(see "Why `0` ends a prefix" above).

A base written by 1.1 can break the rule, and a base written by 1.2.0 can hold a file with the
extension `dir`. `openfs` does not walk the base to find out; `invalidpaths` does, and `mv`
renames (see the [reference](@ref rocksfs-invalidpaths)).

### Batches

Every write goes through one function, `apply!`, whether it comes from `write(fs, …)`,
`rm(fs, …)` or a `batch`. It takes the writer's lock, adds the staged operations, in order, to a
RocksDB `WriteBatch`, and writes the batch once (`RocksDB.write!`), which RocksDB applies
atomically, across column families, through its log. A write is a `put`. A removal of a file is a
`delete`. A removal of a directory is range deletions. The `WriteBatch` keeps the order of its
operations, so a write staged after a range deletion survives it, which is what "empty `/x`, then
write `/x/new.json`" needs.

The text of each path was checked when the operation was staged. One thing is left to check when
the batch is applied: a removal without `force` is an error when its path is not there, and "not
there" counts the operations before it in the same batch, which are not in the base yet. Only a
batch that has such a removal keeps a record of what it did (`Staged`):

- `files`: path → whether the batch has left a file there (`true` after a write, `false` after a
  removal);
- `cleared`: the directory prefixes the batch has removed recursively.

With it, *is this file there?* is the entry of `files` if there is one, `false` if a cleared
prefix covers the path, and a lookup in the base otherwise. *Is this directory there?* is `true`
for the root, mount points and their ancestors, `true` if the batch left a file under it, `false`
if a cleared prefix covers it, and otherwise a walk of the base keys under it until one is found
that the batch has not removed.

A batch without such a removal keeps no record and reads nothing. If a removal finds nothing,
`apply!` throws before `write!` and the `WriteBatch` is dropped: nothing was written. If the
user's block throws, `apply!` is never called.

### The writer lock

Each `FS` holds a `ReentrantLock`, taken by `apply!`, `mv`, `mount!`, `compact!` and the ingest of
`load` and `import!`. It makes the read and the write of a removal without `force`, and of `mv`,
one step for the other tasks of the process. Reads do not take it: RocksDB reads are thread-safe
and see each write batch whole.

`lock(f, fs)` exposes the same lock, so that application code can make a read-check-write
sequence atomic with respect to the other writes of the process. Being reentrant, it lets the
writes inside `f` take it again.

There is a second lock, RocksDB's own `LOCK` file, which allows one process to open the database
for writing. Together they give the concurrency model: one writer process, any number of
concurrent tasks in it, serialized by the `ReentrantLock`.

---

## [Mounts as column families](@id rocksfs-mounts)

A RocksDB column family is a separate key space with its own memtables, files and options
(compression, block size, ...) inside the same database, sharing its log. That is what a mount
point needs:

- `mount!(fs, "/blobs"; options...)` creates the family `/blobs` with those options.
- `openfs` lists the families of the database (`rocksdb_list_column_families`) and opens all of
  them. Every family other than `default` must be named by the path of a directory, so a RocksDB
  base made by something else is refused.
- To find where a path lives, RocksFS checks the mounts from the longest to the shortest, so a
  mount inside another mount takes the paths under it.
- A write batch can hold operations on several families of one database and is still applied
  atomically, so batches span mounts at no extra cost.
- Compaction, backups and the lock cover all families at once.

A typical use is large or incompressible values (images, vectors, lists of megabytes) kept apart
from small JSON records. Compaction of the records then does not rewrite the blobs, each gets the
compression that suits it, and a walk of a directory of small files does not read the blocks of
the large values (see "Reading" above, and the measurement in
[Names that say their kind](@ref rocksfs-names): 36 to 140 s against 2.6 to 3.0 s for a block of
writes, when every new file was checked with a seek). Since 1.2.0 a write does not seek, and the
walks still do.

---

## [Dumps and ingest](@id rocksfs-dumps-and-ingest)

A dump is the tree outside RocksDB, in a format any machine reads: tar parts compressed with zstd
and a manifest (see the [reference](@ref rocksfs-dumps)). The format was chosen by
measuring the alternatives on a corpus of small JSON files: zip compresses each file alone and 7z
is many times slower to create and not reproducible, while independent tar.zst parts were the
fastest to unpack and to take one file from.

- **Reading.** `eachfile` merges one iterator per column family (the root's and each mount's
  under the path) by full path, all on one RocksDB snapshot, so a dump sees one moment of the base
  and holds one file in memory at a time.
- **Writing a part.** RocksFS writes the tar itself (ustar headers, a PAX header for a long name)
  into a zstd stream, with fixed mode, owner and time: the same files give the same bytes. The
  manifest has no date for the same reason.
- **The cut.** A part could end every N bytes, but then one document added early would shift
  every later cut and change every part. Instead the decision depends on the unit itself: past a
  minimum, a unit opens a new part with a probability proportional to its size, drawn from the
  CRC-32C of its path. A change moves at most the cuts near it.
- **Loading.** The paths come in order, so they go straight into SST files (one run per column
  family, a new file every 256 MB) that RocksDB ingests whole: no memtable, no log, no compaction.
  Before writing, each path is checked by its text: it is the path of a file, and it comes after
  the path before it. A dump or a base written by 1.1 can hold a path that is not the path of a
  file; the load stops at the first one and names it.
- **Importing** a directory into a running tree is the same, after one range deletion of what the
  directory held (and of the mounts below it). The deletion and the ingest are two steps, so a
  reader can see the directory empty in between: an import is meant for a directory not yet in use.

Measured on 2026-12-09 on a two-socket Xeon server with an XFS disk, one thread, on a corpus
of legal documents laid out as one folder per document: 346,712 files, 168,466 documents, 607 MB
of contents of which 365 MB are one matrix file.

| Operation | Time |
|---|---|
| writing it with batches of 10,000 files (base 379 MB) | 12.6 s |
| `RocksFS.dump` (`depth=4`, 32 MB parts: 8 parts, 335 MB) | 7.9 s |
| `verify_dump` (SHA-256 of every part) | 1.7 s |
| `RocksFS.load` (without verifying; base 378 MB) | 6.9 s |
| `RocksFS.load` with verifying | 8.0 s |
| `import!` of the whole collection into a tree with other things, from the dump | 6.5 s |
| `import!` of the same, from another base | 7.4 s |
| `checkpoint` | 0.003 s |

The seven document parts held 9 to 68 MB of contents (35 MB on average; the cut is random by
design), the matrix one part of its own. For comparison, GNU tar with zstd on the same files, with
16 threads, made the archive in 6.8 s and unpacked it into files in 36 s (10.2 s in 32 MB parts).
The dump compresses on one thread, with libzstd (Zstd_jll, which RocksDB's binaries already
bring); compressing several parts at once would bring it nearer tar.

---

## Read-only handles

`openfs(dir; readonly=true)` opens the database with RocksDB's read-only mode. It does not take
the `LOCK` file, so it can open a base that a writer has open. It reads the files and replays the
log as they are at that moment, and keeps that view: later writes of the writer are not visible
until the handle is closed and reopened. Opening has a cost (reading the manifest, opening files,
replaying the log), which the [measurements](@ref rocksfs-measurements) put at about 25 ms with a read.

RocksDB has a second mode for this case, the *secondary instance*: it opens the base with a
folder of its own for its log, and `try_catch_up_with_primary` brings it up to date with what the
writer has written since, without reopening. The C API has both functions
(`rocksdb_open_as_secondary`, `rocksdb_open_as_secondary_column_families` and
`rocksdb_try_catch_up_with_primary`), and they are reachable through `RocksDB.LibRocksDB`, but
neither RocksDB.jl's high-level API nor RocksFS wraps them yet.

---

## [Limits and caveats](@id rocksfs-limits-and-caveats)

- **One writer process.** Another process can read (read-only, with a fixed view) but cannot
  write. Maintenance from outside has to go through the writer, for example through HTTP routes
  it serves (see the [use case](@ref rocksfs-a-use-case)).
- **The lock is per process.** `lock(f, fs)` orders the tasks of the writer process. It is no
  help across processes, where there is only one writer anyway.
- **Per-mount options are not persisted on reopen.** The options given to `mount!` apply when the
  family is created. When the base is reopened, every family gets the options passed to `openfs`,
  because RocksDB.jl's `opendb` takes one `Options` for all families. Data already written keeps
  its compression (it is recorded in each file); new files follow the options of the open.
  Passing one `Options` per family to `opendb` would fix this.
- **Empty directories do not exist.** There is no `mkdir`, and removing the last file of a
  directory removes the directory. The root and mount points are the exceptions. Write a small
  marker file to keep a directory.
- **No partial writes.** A write replaces the whole value; there is no append and no seek. Large
  files that change in parts should be split into several files (one per step, one per chunk).
  `mv` renames one file (a read, and a batch with a write and a removal); a directory is renamed
  file by file.
- **No metadata.** There are no sizes, timestamps or permissions; store them in the contents if
  you need them.
- **`scan` loads everything** under its directory into memory; `eachfile` goes one file at a time.
- **No unmount.** A mount point stays a directory for the life of the base.
- **Paths are restricted** to a small ASCII alphabet, a file name has an extension, and a
  directory name has no dot or ends in `.dir` (see the [reference](@ref rocksfs-paths)).
- **Large values beside small files slow the walks.** A seek reads the block of the next key in
  each file of the column family. Mount the directories of large values.
- **A base written by 1.1 or 1.2.0** can hold paths that 1.2.1 does not accept. They are found with
  `invalidpaths` and renamed with `mv`; a mount point of 1.1 whose name has a dot and does not
  end in `.dir` cannot be renamed.
- **A closed handle** gives an `FSError` on every operation: RocksDB itself would crash the process
  (see the [reference](@ref rocksfs-close-isopen)).
- **Backups come from the writer.** A read-only handle refuses: its backup would miss what the
  writer has not flushed.

---

## [Measurements](@id rocksfs-measurements)

These measurements were made on 2026-12-04 on a server with an XFS disk. Each write stored a
conversation step of about 36 KB, the typical file of a store of saved conversations.

| Pattern | Time per operation |
|:--|:--|
| Keep the base open; write | 0.12 ms (p99 0.15 ms) |
| Open, write, close, for each write: first 100 cycles | 6 ms |
| Open, write, close, for each write: after 2,000 cycles | 53 ms |
| Open, write, close, compacting every 100 writes | 10–13 ms (each compaction 72–80 ms) |
| Open read-only, read a session, close | 25 ms |
| Read with a read-only handle that is kept open | 0.06 ms |
| Secondary instance: catch up with what another process wrote and closed | 2.3 ms (p99 4.5 ms), 300 of 300 writes seen |

Opening and closing for each write is slow, and it gets slower: each open flushes the log into a
new SST file, and after 2,000 cycles the base had 1,999 of them, which every open must read.
Compacting every 100 writes keeps the count down, at the price of the compaction itself.
A read-only open with one read costs about 400 times a read with a kept handle (25 ms against
0.06 ms). A secondary instance catches up in
a few milliseconds, and in the test it saw every write.

The conclusion for running RocksFS:

- **Keep one writer process with the base open** for its whole life; a write then costs a tenth
  of a millisecond.
- **Do maintenance from other processes through that process** (see the [use case](@ref rocksfs-a-use-case)),
  rather than by stopping it or opening the base per operation.
- **Readers in other processes keep their handle**, and reopen it (or, once wrapped, use a
  secondary instance and catch up) when they need fresher data.
- **For growth**, the base can be split into several bases (for example one per group of users),
  each with its own writer; this is a possible future, not something RocksFS does today.

---

## Internals

What the functions above are made of, for whoever works on RocksFS itself. None is exported.

```@docs
DIR_SUFFIX
pathkind
checkpath
checkfile
checkdir
parent
ancestors
dirprefix
prefixend
locate
owner
fullpath
eachkey
checkopen
hasmountbelow
dirthere
globpattern
globpart
haswild
Staged
file_staged
dir_staged
stage!
apply!
tar_octal!
tar_header
pax_record
tar_file!
cfield
each_tar_file
unit_of
cut_here
place_unit!
read_manifest
each_dump_file
Ingest
finish_ssts!
ingest_ssts!
ZstdWriter
zstd_feed!
ZstdReader
zstd_fill!
skip(::ZstdReader, ::Integer)
```
