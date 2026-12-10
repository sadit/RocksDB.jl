```@meta
CurrentModule = RocksDB.RocksFS
```

# [RocksFS tutorial: notes per user](@id rocksfs-tutorial)


This tutorial builds a tiny store of notes per user, the kind of data a web application would keep
as small files in folders: a profile per user, a directory of notes, a visit counter, a pending
invitation, and some binary blobs. Along the way it uses every operation of RocksFS.

Every block below was run, in order, as one script with Julia 1.13 and four threads
(`julia -t 4`), and the outputs are shown as comments (`# ...`). Errors are shown as
`# ERROR: ...` with the message that `showerror` prints; the REPL adds a stack trace after it.
The temporary folders (`/tmp/jl_...`) will have other names on your machine.

---

## 1. Opening a base

`openfs(dir)` opens the RocksDB database in folder `dir`, and creates it if it does not exist:

```julia
using RocksDB, RocksDB.RocksFS

dir = joinpath(mktempdir(), "notes")
fs = openfs(dir)
# RocksFS.FS("/tmp/jl_WMJ3Jp/notes")
```

`dir` is now an ordinary RocksDB folder (`CURRENT`, `MANIFEST-*`, `*.log`, `*.sst`, `LOCK`, ...).
While `fs` is open, this process holds RocksDB's lock on it: no other process can open it for
writing (section 11).

---

## 2. Writing and reading

`write(fs, path, data)` writes a whole file and returns the number of bytes written. `data` is a
string or a byte vector. The directories on the way (`/users`, `/users/ana`, ...) are not
created; they exist because the file is under them. The name of a file ends with a dot and an
extension (`profile.json`, `2026-12-01.md`, `avatar.bin`), and the name of a directory has no dot
(`users`, `ana`, `notes`), or it ends in `.dir`: section 3 has the rule.

```julia
write(fs, "/users/ana/profile.json", """{"name": "Ana", "lang": "es"}""")    # 29
write(fs, "/users/ana/notes/2026-12-01.md", "# Monday\nBuy rice.")             # 18
write(fs, "/users/ana/notes/2026-12-02.md", "# Tuesday\nCall Luis.")           # 20
write(fs, "/users/luis/profile.json", """{"name": "Luis"}""")                  # 16
write(fs, "/users/ana/avatar.bin", UInt8[0x89, 0x50, 0x4e, 0x47])              # 4
```

`read(fs, path)` returns the bytes and `read(fs, path, String)` the text:

```julia
read(fs, "/users/ana/profile.json", String)    # "{\"name\": \"Ana\", \"lang\": \"es\"}"
read(fs, "/users/ana/avatar.bin")              # UInt8[0x89, 0x50, 0x4e, 0x47]
```

RocksFS does not interpret the contents. To store a Julia value, serialize it yourself (with
JSON.jl, for instance) and parse it when you read it back.

---

## 3. Looking around

`readdir` lists the names directly under a directory, sorted; with `join=true` it gives full
paths. The root is `/` and is the default:

```julia
readdir(fs)                                    # ["users"]
readdir(fs, "/users")                          # ["ana", "luis"]
readdir(fs, "/users/ana")                      # ["avatar.bin", "notes", "profile.json"]
readdir(fs, "/users/ana/notes"; join=true)
# ["/users/ana/notes/2026-12-01.md", "/users/ana/notes/2026-12-02.md"]
```

`isdir`, `isfile` and `ispath` answer as in `Base`, and `get(fs, path, default)` reads a file
that may not be there without an exception:

```julia
isdir(fs, "/users/ana/notes")                  # true
isfile(fs, "/users/ana/notes")                 # false
isfile(fs, "/users/ana/profile.json")          # true
isdir(fs, "/users/ana/profile.json")           # false
ispath(fs, "/users/carla")                     # false
get(fs, "/users/carla/profile.json", nothing)  # nothing
String(get(fs, "/users/ana/profile.json", UInt8[]))
# "{\"name\": \"Ana\", \"lang\": \"es\"}"
```

What cannot be done throws an `FSError`, which names the operation, the path and the reason:

```julia
read(fs, "/users/carla/profile.json")
# ERROR: RocksFS.read("/users/carla/profile.json"): no such file
read(fs, "/users/ana/notes")
# ERROR: RocksFS.read("/users/ana/notes"): is the path of a directory: the name of a file ends with a dot and an extension other than 'dir'
readdir(fs, "/users/ana/profile.json")
# ERROR: RocksFS.readdir("/users/ana/profile.json"): is the path of a file (its name has an extension), not of a directory
```

**A name says what it is.** The name of a file is a stem, a dot and an extension of 1 to 16
letters or digits. The name of a directory has no dot, or it ends in `.dir` (below). So a path is
the path of a file or of a directory by its text, never both, and RocksFS reads nothing to know
which: `/users/ana/notes` can only be a directory, and nothing can be under
`/users/ana/profile.json`. A file needs an extension, also a `README`:

```julia
write(fs, "/users/ana/notes", "a file where a directory is")
# ERROR: RocksFS.write("/users/ana/notes"): is the path of a directory: the name of a file ends with a dot and an extension other than 'dir'
write(fs, "/users/ana/profile.json/extra.txt", "a file under a file")
# ERROR: RocksFS.write("/users/ana/profile.json/extra.txt"): "profile.json" is the name of a file (it has an extension), and it is used as a directory: a directory name has no dot, or it ends in '.dir'
write(fs, "/users/ana/README", "a file without an extension")
# ERROR: RocksFS.write("/users/ana/README"): is the path of a directory: the name of a file ends with a dot and an extension other than 'dir'
```

**A directory whose name has dots ends in `.dir`.** A name that comes from data often has dots:
a version, the name of a model. Such a name is the name of a directory with `.dir` after it, and
the stem keeps its dots. Without the suffix, `small-0.6b` reads as a file name, with the
extension `6b`:

```julia
write(fs, "/users/ana/models/small-0.6b.dir/config.json", """{"dim": 1024}""")   # 13
write(fs, "/users/ana/models/small-0.6b.dir/notes.md", "# Small")                 # 7
readdir(fs, "/users/ana/models")                       # ["small-0.6b.dir"]
readdir(fs, "/users/ana/models/small-0.6b.dir")        # ["config.json", "notes.md"]
isdir(fs, "/users/ana/models/small-0.6b.dir"), isfile(fs, "/users/ana/models/small-0.6b.dir")   # (true, false)

write(fs, "/users/ana/models/small-0.6b/config.json", "{}")
# ERROR: RocksFS.write("/users/ana/models/small-0.6b/config.json"): "small-0.6b" is the name of a file (it has an extension), and it is used as a directory: a directory name has no dot, or it ends in '.dir'
write(fs, "/users/ana/models/small-0.6b.dir", "a file")
# ERROR: RocksFS.write("/users/ana/models/small-0.6b.dir"): is the path of a directory: the name of a file ends with a dot and an extension other than 'dir'
```

Names are case sensitive, because the keys of the base are. Only `.dir` in lower case marks a
directory, so `small-0.6b.DIR` is the name of a file, and it can be beside the directory:

```julia
write(fs, "/users/ana/models/small-0.6b.DIR", "a file: names are case sensitive")   # 32
readdir(fs, "/users/ana/models")                       # ["small-0.6b.DIR", "small-0.6b.dir"]
isfilename("small-0.6b.DIR"), isdirname("small-0.6b.DIR"), isdirname("small-0.6b.dir")   # (true, false, true)
rm(fs, "/users/ana/models"; recursive=true)
```

Paths start with `/`, and each name uses only letters, digits, `.`, `_` and `-`:

```julia
write(fs, "users/ana/x.md", "no leading slash")
# ERROR: RocksFS.write("users/ana/x.md"): a path starts with '/' and does not end with one
write(fs, "/users/ana/my notes.md", "a space")
# ERROR: RocksFS.write("/users/ana/my notes.md"): invalid name "my notes.md": a directory name has letters, digits, '_' and '-', or a stem that can also have dots and then '.dir'; a file name is a stem, a dot and an extension of 1 to 16 letters or digits other than 'dir'
write(fs, "/users/ana/../luis/profile.json", "dot-dot")
# ERROR: RocksFS.write("/users/ana/../luis/profile.json"): invalid name "..": a directory name has letters, digits, '_' and '-', or a stem that can also have dots and then '.dir'; a file name is a stem, a dot and an extension of 1 to 16 letters or digits other than 'dir'
```

When a name comes from outside (a user name, a token in a URL), check it with `isdirname` or
`isfilename` before you build the path, and answer "not found" or "invalid" yourself instead of
letting the `FSError` reach the visitor:

```julia
isfilename("2026-12-01.md")     # true
isfilename("my notes.md")       # false
isfilename("notes")             # false
isdirname("ana")                # true
isdirname("ana.b")              # false
isdirname("..")                 # false

name = "ana"
isdirname(name) ? "/users/$name/profile.json" : nothing    # "/users/ana/profile.json"
```

---

## 4. Scanning a directory

`scan(fs, dir)` returns every file under `dir`, at any depth, as `path => bytes`, in key order.
It is the way to read something stored as several files (a conversation and its steps) in one
pass:

```julia
for (path, bytes) in scan(fs, "/users/ana/notes")
    println(path, " => ", repr(String(bytes)))
end
# /users/ana/notes/2026-12-01.md => "# Monday\nBuy rice."
# /users/ana/notes/2026-12-02.md => "# Tuesday\nCall Luis."

length(scan(fs))              # 5
scan(fs, "/users/carla")      # Pair{String, Vector{UInt8}}[]
```

A directory that does not exist scans as empty; it is not an error.

To list without reading, and to look things up by name or by path pattern, as in the shell:

```julia
filepaths(fs, "/users/ana")                 # the paths only
find(fs, "/users"; name="*.md")             # every Markdown file under /users
find(fs, "/users"; type=:dir, maxdepth=1)   # /users and its directories
glob(fs, "/users/*/notes/2026-12-*.md")     # by path pattern; ** for any number of directories
```

---

## 5. Overwriting and moving

Writing an existing file replaces its contents. There is no append: read, change and write back
(and if two tasks may do this at once, do it under the lock, section 8).

```julia
write(fs, "/users/ana/profile.json", """{"name": "Ana", "lang": "en"}""")    # 29
read(fs, "/users/ana/profile.json", String)    # "{\"name\": \"Ana\", \"lang\": \"en\"}"
```

`mv(fs, src, dst)` moves a file to another path in one atomic write. It refuses to replace a file
unless `force=true`:

```julia
mv(fs, "/users/ana/avatar.bin", "/users/ana/photo.bin")
readdir(fs, "/users/ana")                      # ["notes", "photo.bin", "profile.json"]
mv(fs, "/users/ana/photo.bin", "/users/ana/profile.json")
# ERROR: RocksFS.mv("/users/ana/profile.json"): already exists (use force=true)
```

---

## 6. Removing

`rm(fs, path)` removes a file. The path of a directory needs `recursive=true`, which removes
everything under it at once. A path that is not there is an error unless `force=true`:

```julia
rm(fs, "/users/ana/photo.bin")

rm(fs, "/users/ana/notes")
# ERROR: RocksFS.rm("/users/ana/notes"): is the path of a directory (use recursive=true)
rm(fs, "/users/ana/notes"; recursive=true)
readdir(fs, "/users/ana")                      # ["profile.json"]

rm(fs, "/users/carla"; recursive=true)
# ERROR: RocksFS.rm("/users/carla"): no such directory
rm(fs, "/users/carla"; recursive=true, force=true)    # nothing, and no error
```

Directories are implicit, so removing the last file of a directory removes the directory too:

```julia
rm(fs, "/users/luis/profile.json")
readdir(fs, "/users")          # ["ana"]
isdir(fs, "/users/luis")       # false
```

There is no `mkdir`, and no empty directory to keep a name reserved. If you need a directory to
show up before it has content, write a small file in it (a `README.md`, a `keep.txt`, a
`meta.json`).

---

## 7. Batches

`batch(fs) do b ... end` stages writes and removals on `b` and applies them all at once, in one
RocksDB write batch. The block's value is the batch's value:

```julia
r = batch(fs) do b
    write(b, "/users/luis/profile.json", """{"name": "Luis"}""")
    write(b, "/users/luis/notes/2026-12-03.md", "# Wednesday\nRepair the bike.")
    write(b, "/users/luis/notes/2026-12-04.md", "# Thursday\nNothing.")
    :created
end
r                                        # :created
readdir(fs, "/users/luis/notes")         # ["2026-12-03.md", "2026-12-04.md"]
```

A write reads nothing from the base: the text of a path says that it is the path of a file. So a
batch of writes costs what RocksDB's own batch costs. One thing can fail when the batch is
applied: a removal without `force` of a path that is not there. Then nothing of the batch is
written. Here the first write is fine, the removal is not, and Carla's profile does not appear:

```julia
batch(fs) do b
    write(b, "/users/carla/profile.json", """{"name": "Carla"}""")
    rm(b, "/users/carla/old-profile.json")
end
# ERROR: RocksFS.rm("/users/carla/old-profile.json"): no such file
ispath(fs, "/users/carla")               # false
```

A path that is not the path of a file fails earlier, when it is staged, inside the block:

```julia
batch(fs) do b
    write(b, "/users/carla/profile.json", """{"name": "Carla"}""")
    write(b, "/users/carla/notes", "the path of a directory")
end
# ERROR: RocksFS.write("/users/carla/notes"): is the path of a directory: the name of a file ends with a dot and an extension other than 'dir'
ispath(fs, "/users/carla")               # false
```

The same holds if the block throws before it ends:

```julia
batch(fs) do b
    write(b, "/users/carla/profile.json", """{"name": "Carla"}""")
    error("something went wrong before the batch was applied")
end
# ERROR: something went wrong before the batch was applied
ispath(fs, "/users/carla")               # false
```

Inside the block, `fs` still shows the base: the staged operations are applied when the block
returns.

```julia
seen_inside = batch(fs) do b
    write(b, "/users/carla/profile.json", """{"name": "Carla"}""")
    isfile(fs, "/users/carla/profile.json")       # the base, not the batch
end
seen_inside                                       # false
isfile(fs, "/users/carla/profile.json")          # true
```

The operations are applied in the order in which they were staged. A write staged after a
recursive removal survives it, which replaces the contents of a directory in one step, without a
moment in which the directory is empty:

```julia
batch(fs) do b
    rm(b, "/users/luis/notes"; recursive=true)
    write(b, "/users/luis/notes/all.md", "all of Luis's notes in one file")
end
readdir(fs, "/users/luis/notes")                 # ["all.md"]
```

A removal without `force` counts what the batch did before it. A file that the batch wrote can be
removed by it, and a file under a directory that the batch emptied is not there any more:

```julia
batch(fs) do b
    write(b, "/users/carla/drafts/1.md", "one")
    rm(b, "/users/carla/drafts/1.md")            # written by this batch
end
ispath(fs, "/users/carla/drafts")                # false

batch(fs) do b
    rm(b, "/users/luis/notes"; recursive=true)
    rm(b, "/users/luis/notes/all.md")            # removed by the line above
end
# ERROR: RocksFS.rm("/users/luis/notes/all.md"): no such file
readdir(fs, "/users/luis/notes")                 # ["all.md"]
```

Stage the operations on `b`. A `write(fs, ...)` inside the block is a separate batch of its own:
it is applied immediately, and it stays if the batch fails afterwards.

---

## 8. Read, check and write: `lock(f, fs)`

Each `write`, `rm` and `batch` is atomic, but a read followed by a write is two steps, and
another task of the same process can write in between. A visit counter shows it. Eight tasks
increase it 100 times each:

```julia
Threads.nthreads()                       # 4
write(fs, "/users/ana/visits.txt", "0")  # 1

function bump!(fs, path)
    lock(fs) do
        n = parse(Int, read(fs, path, String))
        write(fs, path, string(n + 1))
        n + 1
    end
end

@sync for t in 1:8
    Threads.@spawn for i in 1:100
        bump!(fs, "/users/ana/visits.txt")
    end
end
read(fs, "/users/ana/visits.txt", String)    # "800"
```

The same loop without `lock(fs) do ... end` ended at `"103"` in this run: most increments read a
value that another task was about to replace. (The number changes from run to run.)

`lock(f, fs)` runs `f()` holding the lock that every write of `fs` takes, so the writes inside it
(and a `batch`) do not wait for themselves: the lock is reentrant. A one-time invitation is the
other common case: check that it exists, then consume it and record its use, in one batch:

```julia
write(fs, "/invites/k7Qx2.json", """{"for": "carla"}""")

function redeem!(fs, token)
    isdirname(token) || return false
    lock(fs) do
        isfile(fs, "/invites/$token.json") || return false
        batch(fs) do b
            rm(b, "/invites/$token.json")
            write(b, "/users/carla/invited-with.txt", token)
        end
        true
    end
end

redeem!(fs, "k7Qx2")                             # true
redeem!(fs, "k7Qx2")                             # false
redeem!(fs, "../users")                          # false
read(fs, "/users/carla/invited-with.txt", String)    # "k7Qx2"
```

The lock serializes the tasks of one process. It does nothing across processes, and it does not
need to: only one process can write (section 11).

---

## 9. A mount for large blobs

Photos do not compress like JSON, and you may want them in RocksDB files of their own so that
compacting the small records does not rewrite them. `mount!` puts a directory on its own column
family; the keyword arguments are `RocksDB.Options` for that family. The directory must not
exist yet.

```julia
mount!(fs, "/blobs"; compression=:zstd)
mounts(fs)                                       # ["/blobs"]
readdir(fs)                                      # ["blobs", "users"]
(isdir(fs, "/blobs"), readdir(fs, "/blobs"))     # (true, String[])
```

A mount point is a directory even when it is empty. Paths do not change, and a batch can write
into the mount and outside it atomically:

```julia
photo = repeat(UInt8[0x00, 0x01, 0x02, 0x03], 25_000)
batch(fs) do b
    write(b, "/blobs/ana/photo-001.bin", photo)
    write(b, "/users/ana/photos.json", """["/blobs/ana/photo-001.bin"]""")
end
length(read(fs, "/blobs/ana/photo-001.bin"))     # 100000
readdir(fs, "/blobs/ana")                        # ["photo-001.bin"]
first.(scan(fs, "/"))
# ["/blobs/ana/photo-001.bin", "/users/ana/photos.json", "/users/ana/profile.json",
#  "/users/ana/visits.txt", "/users/carla/invited-with.txt", "/users/carla/profile.json",
#  "/users/luis/notes/all.md", "/users/luis/profile.json"]
```

An existing directory cannot be mounted, a mount point is the path of a directory, and removing
what is inside a mount leaves the mount point in place:

```julia
mount!(fs, "/users")
# ERROR: RocksFS.mount!("/users"): is a directory that already exists
write(fs, "/blobs", "a mount point is a directory")
# ERROR: RocksFS.write("/blobs"): is the path of a directory: the name of a file ends with a dot and an extension other than 'dir'

rm(fs, "/blobs/ana"; recursive=true)
(isdir(fs, "/blobs"), readdir(fs, "/blobs"))     # (true, String[])
fs                                               # RocksFS.FS("/tmp/jl_WMJ3Jp/notes", mounts: /blobs)
```

There is no `unmount`. Plan the mounts when you design the tree; the usual place to call
`mount!` is right after `openfs`, guarded by `"/blobs" in mounts(fs)`.

---

## 10. Closing and reopening

`close(fs)` closes the database and releases its lock. `openfs` finds the mounts again (they are
the column families of the database). The do-block form closes the base when the block ends,
also on an error:

```julia
close(fs)
isopen(fs)                                       # false

openfs(dir) do fs
    (mounts(fs), readdir(fs, "/users"), read(fs, "/users/ana/visits.txt", String))
end
# (["/blobs"], ["ana", "carla", "luis"], "800")
```

The compression given to `mount!` applied when the family was created. On reopening, every
family gets the options passed to `openfs` (see [Design](@ref rocksfs-limits-and-caveats)).

---

## 11. A read-only reader in another process

Reopen the writer, and write one more note:

```julia
fs = openfs(dir)
write(fs, "/users/ana/notes/2026-12-05.md", "# Friday\nWritten before the reader opened.")
```

Now, in a second Julia process (another terminal, with the same environment), open the same
folder read-only. A read-only open does not take RocksDB's lock, so it works while the writer
holds it:

```julia
# process 2
using RocksDB, RocksDB.RocksFS
ro = openfs(dir; readonly=true)       # dir: the same folder
# RocksFS.FS("/tmp/jl_WMJ3Jp/notes", read-only, mounts: /blobs)
readdir(ro, "/users/ana/notes")       # ["2026-12-05.md"]
```

The reader sees the Friday note, which the writer had not flushed to disk files yet: a read-only
open replays the writer's log. Back in the writer:

```julia
# process 1
write(fs, "/users/ana/notes/2026-12-06.md", "# Saturday\nWritten while the reader is open.")
```

The reader keeps the base as it was when it opened, and refuses to write. To see the new note it
opens again:

```julia
# process 2
readdir(ro, "/users/ana/notes")       # ["2026-12-05.md"]
write(ro, "/users/ana/notes/2026-12-07.md", "x")
# ERROR: RocksFS.write("/users/ana/notes/2026-12-07.md"): the file system is read-only
close(ro)

openfs(dir; readonly=true) do ro
    readdir(ro, "/users/ana/notes")
end
# ["2026-12-05.md", "2026-12-06.md"]
```

A second writer is refused by RocksDB itself while process 1 has the base open:

```julia
# process 2
openfs(dir)
# ERROR: RocksDBException: IO error: While lock file: /tmp/jl_WMJ3Jp/notes/LOCK: Resource temporarily unavailable
```

Opening a read-only handle costs a few milliseconds per open (25 ms to open, read a session and
close, in the [measurements](@ref rocksfs-measurements)), so a reader that polls should keep its
handle and reopen it when it needs fresher data. Writing from another process goes through the
writer, for example through an HTTP route it serves; see the
[use case](@ref rocksfs-a-use-case) on the first page.

---

## 12. Backup and restore

`backup(fs, backup_dir; keep=7)` takes a consistent backup of the whole base, every mount
included, with RocksDB's `BackupEngine`, and keeps the newest `keep` backups. Backups are
incremental: unchanged files are shared between them. It runs while the base is open and in use.

```julia
bkdir = joinpath(mktempdir(), "notes-backups")
backup(fs, bkdir)
write(fs, "/users/ana/notes/2026-12-07.md", "# Sunday\nAfter the first backup.")    # 32
backup(fs, bkdir; keep=7)
rm(fs, "/users/ana/notes"; recursive=true)       # an accident
```

Restoring uses Tier 2 (`RocksDB.BackupEngine`). The target folder must be new or empty; then
open it with `openfs`:

```julia
restored = joinpath(mktempdir(), "notes-restored")
RocksDB.BackupEngine(bkdir) do be
    length(RocksDB.backup_info(be))              # 2
    RocksDB.restore_latest_backup!(be, restored)
end

openfs(restored; readonly=true) do r
    (readdir(r, "/users/ana/notes"), mounts(r))
end
# (["2026-12-05.md", "2026-12-06.md", "2026-12-07.md"], ["/blobs"])
```

To put the restored base in place of the live one, stop the writer, move the folders, and start
it again on the restored folder.

---

## 13. Compaction

RocksDB does not rewrite its files on every change: a removal writes a marker, and the old data
stays on disk until a compaction merges the files. RocksDB compacts in the background as files
accumulate, but after a large removal you may want the space back now. `compact!(fs)` compacts
every column family, the root's and each mount's (it is a method of RocksDB.jl's `compact!`).

Here 2,000 random blobs of 10 KB are written into the mount and then removed:

```julia
dirbytes(d) = sum(filesize(joinpath(r, f)) for (r, _, fs) in walkdir(d) for f in fs)

for i in 1:2000
    write(fs, "/blobs/tmp/$(lpad(i, 4, '0')).bin", rand(UInt8, 10_000))
end
rm(fs, "/blobs/tmp"; recursive=true)
dirbytes(dir)                                    # 20264993

compact!(fs)
dirbytes(dir)                                    # 200351

close(fs)
```

The folder went from about 20 MB to 0.2 MB. A compaction holds the writer's lock and takes
tens of milliseconds on a small base (see the [measurements](@ref rocksfs-measurements)); run it
at a quiet moment, from the writer process.

## 14. Dump, load and import

A dump takes a tree, or a directory of it, out of RocksDB: a folder of tar.zst parts and a
`manifest.toml`, which any machine reads (`zstd -dc part-0000.tar.zst | tar -x`). `RocksFS.dump`
and `RocksFS.load` are not exported (`Base` has a `dump`):

```julia
dir = mktempdir()
fs = openfs(joinpath(dir, "base"))
for i in 1:3, k in 1:2
    write(fs, "/docs/d$i/units/$k.json", "{\"text\": \"unit $k of d$i\"}")
end

m = RocksFS.dump(fs, joinpath(dir, "dump"); depth=2)   # /docs/<d> is one unit: never split
m["files"], length(m["parts"])                          # (6, 1)
readdir(joinpath(dir, "dump"))                          # ["manifest.toml", "part-0000.tar.zst"]
```

Loading makes a new base; the files go in as SST files, without batches:

```julia
copy = RocksFS.load(joinpath(dir, "dump"), joinpath(dir, "copy"))
scan(copy) == scan(fs)                                   # true
```

`import!` replaces one directory of a running tree with a dump of it (or with the same directory
of another base). It is not atomic, so import into a directory nobody reads yet:

```julia
write(fs, "/docs/d2/units/1.json", "{\"text\": \"changed\"}")
RocksFS.dump(fs, joinpath(dir, "d2"); path="/docs/d2")
import!(copy, joinpath(dir, "d2"))                       # 2 files
read(copy, "/docs/d2/units/1.json", String)              # "{\"text\": \"changed\"}"
close(copy); close(fs)
```

The same files always give the same parts, byte for byte, and between two dumps of a tree only
the parts near what changed differ: compare the manifests to know which parts to send.

---

## 15. A base written by RocksFS 1.1 or 1.2.0

Until version 1.1 a name could be a file or a directory whatever its form, so a base written by
1.1 can hold files without an extension, or under a directory whose name has a dot. A base
written by 1.2.0 can hold a file with the extension `dir`, which since 1.2.1 is the name of a
directory. Version 1.2.1 opens such a base, and its walks (`readdir`, `filepaths`, `scan`) still
list those files, but a file with such a path cannot be read or written by it. `invalidpaths` lists them, and `mv` takes
its source as it is stored, so it gives each one a valid path. Here two files are written with
RocksDB directly, as 1.1 would have stored them:

```julia
old = openfs(joinpath(dir, "old"))
put!(old.db, "/users/ana/visits", "800")                           # no extension
put!(old.db, "/users/ana/notes.d/2026-12-01.md", "# Monday")       # under a directory with a dot
write(old, "/users/ana/profile.json", "{}")

invalidpaths(old)             # ["/users/ana/notes.d/2026-12-01.md", "/users/ana/visits"]
read(old, "/users/ana/visits", String)
# ERROR: RocksFS.read("/users/ana/visits"): is the path of a directory: the name of a file ends with a dot and an extension other than 'dir'

mv(old, "/users/ana/visits", "/users/ana/visits.txt")
mv(old, "/users/ana/notes.d/2026-12-01.md", "/users/ana/notes/2026-12-01.md")
invalidpaths(old)             # String[]
filepaths(old)
# ["/users/ana/notes/2026-12-01.md", "/users/ana/profile.json", "/users/ana/visits.txt"]
close(old)
```

`RocksFS.load` and `import!` refuse a dump or a base that holds such a path, and the error names
the first one: rename in the base first, then dump it again.

A file that 1.2.0 wrote with the extension `dir` is found and renamed the same way:

```julia
old = openfs(joinpath(dir, "old"))
put!(old.db, "/users/ana/old/thing.dir", "written by 1.2.0")         # a file name in 1.2.0
invalidpaths(old)             # ["/users/ana/old/thing.dir"]
read(old, "/users/ana/old/thing.dir", String)
# ERROR: RocksFS.read("/users/ana/old/thing.dir"): is the path of a directory: the name of a file ends with a dot and an extension other than 'dir'
mv(old, "/users/ana/old/thing.dir", "/users/ana/old/thing.bin")
invalidpaths(old)             # String[]
read(old, "/users/ana/old/thing.bin", String)                      # "written by 1.2.0"
close(old)
```
