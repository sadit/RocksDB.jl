# RocksDB.RocksFS (Tier 3): a file system of paths over one database.
using RocksDB.RocksFS
import Tar


tmp() = joinpath(mktempdir(), "fs")

@testset "RocksFS (tier 3)" begin
    @testset "paths" begin
        @test isvalidname("account.json") && isvalidname("u_01-JE.x")
        @test !isvalidname("") && !isvalidname(".") && !isvalidname("..") && !isvalidname("a/b")
        @test !isvalidname("año") && !isvalidname("a b") && isvalidname(repeat("a", 300))      # no length cap
        @test !isvalidname("abc\n") && !isvalidname("a\nb")                     # a final newline is not a name
        openfs(tmp()) do fs
            for bad in ("", "a", "/a/", "//a", "/a//b", "/a/../b", "/a/./b", "/a b", "/ñ", "/abc\n", "/a\n/b")
                @test_throws FSError write(fs, bad, "x")
            end
        end
    end

    @testset "files and directories" begin
        openfs(tmp()) do fs
            @test readdir(fs) == String[]
            @test isdir(fs, "/") && !isfile(fs, "/")
            @test write(fs, "/users/u1/account.json", "{\"a\":1}") == 7
            write(fs, "/users/u1/sessions/s1/session.json", "S")
            write(fs, "/users/u1/sessions/s1/steps/001", "one")
            write(fs, "/users/u1/sessions/s1/steps/002", UInt8[0x00, 0xff])
            write(fs, "/users/u2/account.json", "{}")
            write(fs, "/users-x", "sorts between /users and /users/")    # '-' < '/'
            write(fs, "/users.y", "so does this")
            write(fs, "/zz", "last")
            @test read(fs, "/users/u1/account.json", String) == "{\"a\":1}"
            @test read(fs, "/users/u1/sessions/s1/steps/002") == UInt8[0x00, 0xff]
            @test get(fs, "/nope", nothing) === nothing
            @test get(fs, "/zz", nothing) == Vector{UInt8}("last")
            @test_throws FSError read(fs, "/nope")
            @test_throws FSError read(fs, "/users")
            @test isfile(fs, "/zz") && !isdir(fs, "/zz")
            @test isdir(fs, "/users") && !isfile(fs, "/users") && ispath(fs, "/users")
            @test isdir(fs, "/users/u1/sessions") && !ispath(fs, "/users/u3")
            @test readdir(fs) == ["users", "users-x", "users.y", "zz"]
            @test readdir(fs, "/users") == ["u1", "u2"]
            @test readdir(fs, "/users/u1") == ["account.json", "sessions"]
            @test readdir(fs, "/users/u1/sessions/s1/steps"; join=true) ==
                  ["/users/u1/sessions/s1/steps/001", "/users/u1/sessions/s1/steps/002"]
            @test_throws FSError readdir(fs, "/zz")
            @test_throws FSError readdir(fs, "/nope")
            s = scan(fs, "/users/u1/sessions/s1")
            @test first.(s) == ["/users/u1/sessions/s1/session.json", "/users/u1/sessions/s1/steps/001",
                                "/users/u1/sessions/s1/steps/002"]
            @test String(s[2].second) == "one"
            @test scan(fs, "/nothing/here") == Pair{String,Vector{UInt8}}[]
            @test length(scan(fs)) == 8

            # a path is a file or a directory, never both
            @test_throws FSError write(fs, "/users/u1", "x")
            @test_throws FSError write(fs, "/zz/child", "x")
            @test_throws FSError write(fs, "/", "x")

            # overwrite
            write(fs, "/zz", "new")
            @test read(fs, "/zz", String) == "new"

            # removal
            @test_throws FSError rm(fs, "/users/u1")                     # a directory needs recursive
            @test_throws FSError rm(fs, "/nope")
            rm(fs, "/nope"; force=true)
            rm(fs, "/users/u1/sessions/s1/steps/001")
            @test readdir(fs, "/users/u1/sessions/s1/steps") == ["002"]
            rm(fs, "/users/u1"; recursive=true)
            @test readdir(fs, "/users") == ["u2"]
            @test readdir(fs) == ["users", "users-x", "users.y", "zz"]   # the neighbours of the prefix stay
            rm(fs, "/users/u2/account.json")
            @test !isdir(fs, "/users")                                 # empty directories do not exist
            @test readdir(fs) == ["users-x", "users.y", "zz"]
            write(fs, "/users", "now a file")                          # so the name is free
            @test isfile(fs, "/users")
        end
    end

    @testset "batches" begin
        openfs(tmp()) do fs
            r = batch(fs) do b
                write(b, "/a/1", "x")
                write(b, "/a/2", "y")
                write(b, "/b", "z")
                :done
            end
            @test r === :done && readdir(fs, "/a") == ["1", "2"]

            # a failing check writes nothing
            @test_throws FSError batch(fs) do b
                write(b, "/c", "fine")
                write(b, "/a", "but /a is a directory")
            end
            @test !ispath(fs, "/c")
            # an exception inside f writes nothing
            @test_throws ErrorException batch(fs) do b
                write(b, "/c", "fine")
                error("boom")
            end
            @test !ispath(fs, "/c")

            # the checks see what the batch did before
            batch(fs) do b
                rm(b, "/a"; recursive=true)
                write(b, "/a", "a file now")
            end
            @test isfile(fs, "/a") && read(fs, "/a", String) == "a file now"
            batch(fs) do b
                rm(b, "/a")
                write(b, "/a/again", "a directory again")
            end
            @test readdir(fs, "/a") == ["again"]
            @test_throws FSError batch(fs) do b
                write(b, "/d/x", "1")
                write(b, "/d", "2")
            end
            @test_throws FSError batch(fs) do b
                write(b, "/e", "1")
                write(b, "/e/x", "2")
            end
            # removing each file of a directory frees its name in the same batch
            write(fs, "/f/1", "x")
            batch(fs) do b
                rm(b, "/f/1")
                write(b, "/f", "file")
            end
            @test isfile(fs, "/f")
            # writes after a recursive removal survive it
            write(fs, "/g/old", "x")
            batch(fs) do b
                rm(b, "/g"; recursive=true)
                write(b, "/g/new", "y")
            end
            @test readdir(fs, "/g") == ["new"]
            # what the batch writes and takes back counts per directory
            batch(fs) do b
                write(b, "/h/1", "x")
                rm(b, "/h/1")
                write(b, "/h", "file")                      # /h has nothing under it any more
            end
            @test isfile(fs, "/h")
            batch(fs) do b
                write(b, "/i/a/1", "x")
                write(b, "/i/a/2", "y")
                write(b, "/i/a/2", "z")                     # written twice, counted once
                rm(b, "/i/a"; recursive=true)
                write(b, "/i/a", "file")
            end
            @test isfile(fs, "/i/a") && readdir(fs, "/i") == ["a"]
            @test_throws FSError batch(fs) do b
                write(b, "/k/a/1", "x")
                write(b, "/k/a/2", "y")
                rm(b, "/k/a/1")
                write(b, "/k/a", "still a directory: /k/a/2")
            end
            # a fact about the base read once is not reused after the batch changes it
            write(fs, "/l/1", "x")
            @test_throws FSError batch(fs) do b
                write(b, "/l/2", "y")                       # /l: not a file in the base
                rm(b, "/l"; recursive=true)
                write(b, "/l", "a file now")
                write(b, "/l/3", "z")                       # /l is a file of this batch
            end
            @test readdir(fs, "/l") == ["1"]
            # a large batch: every write checked, in about linear time
            t = @elapsed batch(fs) do b
                for i in 1:20_000
                    write(b, "/big/rows/" * lpad(i, 9, '0'), "r")
                    write(b, "/big/docid/d" * string(i ÷ 3) * "/" * lpad(i, 9, '0'), "")
                end
            end
            @test length(readdir(fs, "/big/rows")) == 20_000 && length(readdir(fs, "/big/docid")) == 6_667
            @test t < 10
        end
    end

    @testset "mounts and reopening" begin
        dir = tmp()
        openfs(dir) do fs
            write(fs, "/users/u1/account.json", "{}")
            @test_throws FSError mount!(fs, "/users")                 # already exists
            @test_throws FSError mount!(fs, "/users/u1/account.json/v")
            mount!(fs, "/vectors")
            mount!(fs, "/users/u1/apps/rma/collections"; compression=:zstd)
            @test mounts(fs) == ["/users/u1/apps/rma/collections", "/vectors"]
            @test isdir(fs, "/vectors") && readdir(fs, "/vectors") == String[]
            @test "vectors" in readdir(fs)
            @test readdir(fs, "/users/u1") == ["account.json", "apps"]
            write(fs, "/vectors/a/1", UInt8[1, 2, 3])
            write(fs, "/users/u1/apps/rma/collections/notes/doc.md", "# Hi")
            @test read(fs, "/vectors/a/1") == UInt8[1, 2, 3]
            @test readdir(fs, "/users/u1/apps/rma/collections") == ["notes"]
            @test first.(scan(fs, "/users/u1")) ==
                  ["/users/u1/account.json", "/users/u1/apps/rma/collections/notes/doc.md"]
            @test_throws FSError write(fs, "/vectors", "x")
            # inside its family the keys are relative to the mount point
            cf = fs.db.column_families["/vectors"]
            @test String(get(fs.db, "/a/1"; cf)) == "\x01\x02\x03"
            @test get(fs.db, "/vectors/a/1") === nothing
            # a batch across mounts is atomic
            batch(fs) do b
                write(b, "/vectors/a/2", "v")
                write(b, "/users/u1/meta/x.json", "m")
            end
            @test isfile(fs, "/vectors/a/2") && isfile(fs, "/users/u1/meta/x.json")
            # removing a tree removes what its mounts hold; the mount stays
            rm(fs, "/users/u1"; recursive=true)
            @test !isfile(fs, "/users/u1/apps/rma/collections/notes/doc.md")
            @test isdir(fs, "/users/u1/apps/rma/collections")
            write(fs, "/users/u1/apps/rma/collections/notes/doc.md", "# Back")
        end
        openfs(dir) do fs
            @test mounts(fs) == ["/users/u1/apps/rma/collections", "/vectors"]
            @test read(fs, "/vectors/a/1") == UInt8[1, 2, 3]
            @test read(fs, "/users/u1/apps/rma/collections/notes/doc.md", String) == "# Back"
        end
        # read-only, while another handle writes
        fs = openfs(dir)
        ro = openfs(dir; readonly=true)
        @test read(ro, "/vectors/a/2", String) == "v"
        @test_throws FSError write(ro, "/x", "y")
        @test_throws FSError rm(ro, "/vectors/a/2")
        @test_throws FSError mount!(ro, "/m")
        @test_throws FSError backup(ro, joinpath(mktempdir(), "b"))           # backups come from the writer
        close(ro)
        # a closed handle: an error, not a crash
        for f in (() -> read(ro, "/vectors/a/1"), () -> get(ro, "/x", nothing), () -> isfile(ro, "/x"), () -> isdir(ro, "/vectors"),
                  () -> readdir(ro, "/"), () -> scan(ro, "/"), () -> write(ro, "/x", "y"))
            @test_throws FSError f()
        end
        # compaction keeps what is there
        compact!(fs)
        @test read(fs, "/vectors/a/1") == UInt8[1, 2, 3] && read(fs, "/vectors/a/2", String) == "v"
        # backup and restore
        bk = joinpath(mktempdir(), "backups")
        backup(fs, bk)
        write(fs, "/after", "not in the backup")
        backup(fs, bk; keep=1)
        rm(fs, "/after")
        close(fs)
        back = joinpath(mktempdir(), "restored")
        RocksDB.BackupEngine(bk) do be
            @test length(RocksDB.backup_info(be)) == 1
            RocksDB.restore_latest_backup!(be, back)
        end
        openfs(back; readonly=true) do r
            @test read(r, "/after", String) == "not in the backup"
            @test read(r, "/vectors/a/1") == UInt8[1, 2, 3]
        end
    end

    @testset "listing and matching names" begin
        openfs(tmp()) do fs
            write(fs, "/users/u1/account.json", "{}")
            write(fs, "/users/u1/apps/a/sessions/s1/session.json", "{}")
            write(fs, "/users/u1/apps/a/sessions/s1/steps/001.json", "{}")
            write(fs, "/users/u2/account.json", "{}")
            write(fs, "/users/x9/notes.txt", "n")
            write(fs, "/system/limits.json", "{}")
            mount!(fs, "/vectors"); write(fs, "/vectors/u1/v.bin", UInt8[1, 2])
            mount!(fs, "/empty")
            # every file, without the contents; a file gives itself; nothing there, nothing
            @test filepaths(fs) == ["/system/limits.json", "/users/u1/account.json", "/users/u1/apps/a/sessions/s1/session.json",
                                    "/users/u1/apps/a/sessions/s1/steps/001.json", "/users/u2/account.json", "/users/x9/notes.txt", "/vectors/u1/v.bin"]
            @test filepaths(fs, "/users/u1/apps") == ["/users/u1/apps/a/sessions/s1/session.json", "/users/u1/apps/a/sessions/s1/steps/001.json"]
            @test filepaths(fs, "/users/u2/account.json") == ["/users/u2/account.json"] && filepaths(fs, "/nope") == String[]
            @test filepaths(fs, "/vectors") == ["/vectors/u1/v.bin"] && filepaths(fs, "/empty") == String[]
            # find: by name (a pattern of the shell or a Regex), by type, by depth; the start itself at depth 0
            @test find(fs, "/users"; name="*.json") == ["/users/u1/account.json", "/users/u1/apps/a/sessions/s1/session.json",
                                                        "/users/u1/apps/a/sessions/s1/steps/001.json", "/users/u2/account.json"]
            @test find(fs, "/users"; type=:dir, maxdepth=1) == ["/users", "/users/u1", "/users/u2", "/users/x9"]
            @test find(fs, "/users"; type=:dir, mindepth=1, maxdepth=1) == ["/users/u1", "/users/u2", "/users/x9"]
            @test find(fs, "/users"; name="u[0-9]", type=:dir) == ["/users/u1", "/users/u2"]
            @test find(fs, "/users"; name="[!u]*", mindepth=1, maxdepth=1) == ["/users/x9"]
            @test find(fs, "/"; name=r"^s[0-9]+$") == ["/users/u1/apps/a/sessions/s1"]
            @test find(fs, "/"; name="?????", type=:dir) == ["/empty", "/users", "/users/u1/apps/a/sessions/s1/steps"]
            @test find(fs, "/"; name="empty") == ["/empty"] && find(fs, "/vectors"; type=:file) == ["/vectors/u1/v.bin"]
            @test find(fs, "/users/u2/account.json") == ["/users/u2/account.json"] && find(fs, "/nope") == String[]
            @test_throws ArgumentError find(fs, "/"; type=:link)
            # glob: a pattern per component, ** for any number of directories, the literal part walked only
            @test glob(fs, "/users/*/account.json") == ["/users/u1/account.json", "/users/u2/account.json"]
            @test glob(fs, "/users/u?/apps/*/sessions/*") == ["/users/u1/apps/a/sessions/s1"]
            @test glob(fs, "/**/*.json") == ["/system/limits.json", "/users/u1/account.json", "/users/u1/apps/a/sessions/s1/session.json",
                                            "/users/u1/apps/a/sessions/s1/steps/001.json", "/users/u2/account.json"]
            @test glob(fs, "/users/**/steps/*") == ["/users/u1/apps/a/sessions/s1/steps/001.json"]
            @test glob(fs, "/users/[!u]*") == ["/users/x9"] && glob(fs, "/users/u1/account.json") == ["/users/u1/account.json"]
            @test glob(fs, "/users/u3/*") == String[] && glob(fs, "/nope/*") == String[] && glob(fs, "/*") == ["/empty", "/system", "/users", "/vectors"]
            @test_throws FSError glob(fs, "users/*")
            @test_throws FSError glob(fs, "/a b/*")
        end
    end

    @testset "concurrent writers in one process" begin
        openfs(tmp()) do fs
            @sync for t in 1:8
                Threads.@spawn for i in 1:50
                    write(fs, "/t$t/$i", string(i))
                end
            end
            @test length(scan(fs)) == 400
            @test readdir(fs, "/t3") == sort(string.(1:50))
        end
    end

    @testset "dumps, load, import and checkpoint" begin
        root = mktempdir()
        at(x) = joinpath(root, x)
        doc(i) = "/docs/d" * lpad(i, 4, '0')
        long = "/docs/" * repeat("n", 280) * "/units/0001.json"          # over 255 bytes: kept whole
        fs = openfs(at("a"))
        mount!(fs, "/vec")
        batch(fs) do b
            for i in 1:600
                write(b, doc(i) * "/doc.json", "{\"i\":$i}" * repeat("x", 2000 + 7i))
                write(b, doc(i) * "/units/0001.json", "u$i")
            end
            write(b, long, "long")
            write(b, "/vec/m1/v.bin", collect(UInt8, 0:255))
            write(b, "/empty", "")
        end

        # every file, in path order across the mount, as of one moment
        seen = String[]
        eachfile(fs) do p, v
            push!(seen, p)
            length(seen) == 1 && write(fs, "/docs/zz-written-meanwhile", "x")   # after the snapshot: not seen
        end
        @test seen == filter(!=("/docs/zz-written-meanwhile"), filepaths(fs)) && issorted(seen) && "/vec/m1/v.bin" in seen
        rm(fs, "/docs/zz-written-meanwhile")
        @test (ps = String[]; eachfile((p, _) -> push!(ps, p), fs, doc(3) * "/doc.json"); ps) == [doc(3) * "/doc.json"]
        @test (ps = String[]; eachfile((p, _) -> push!(ps, p), fs, "/nothing"); isempty(ps))

        # a dump: parts cut between documents, a manifest, the same bytes twice
        m = RocksFS.dump(fs, at("d1"); part_bytes=200_000, depth=2, info=Dict("what" => "test"))
        @test m["format"] == "rocksfs-dump" && m["path"] == "/" && m["mounts"] == ["/vec"] && m["info"]["what"] == "test"
        @test m["files"] == length(filepaths(fs)) && length(m["parts"]) > 3
        @test all(i -> dirname(dirname(m["parts"][i]["last"])) != dirname(dirname(m["parts"][i+1]["first"])) ||
                       !startswith(m["parts"][i]["last"], "/docs/d"), 1:length(m["parts"])-1)   # a document is never split
        RocksFS.dump(fs, at("d2"); part_bytes=200_000, depth=2, info=Dict("what" => "test"))
        @test sort(readdir(at("d1"))) == sort(readdir(at("d2"))) &&
              all(f -> read(joinpath(at("d1"), f)) == read(joinpath(at("d2"), f)), readdir(at("d1")))
        @test_throws FSError RocksFS.dump(fs, at("d1"))                       # not an empty folder

        # each part is a standard tar (Tar, the standard library, reads it), with the long name in a PAX header
        names = String[]
        for p in m["parts"]
            open(joinpath(at("d1"), p["name"])) do io
                append!(names, [h.path for h in Tar.list(RocksFS.ZstdReader(io))])
            end
        end
        @test "/" .* names == filepaths(fs) && long[2:end] in names

        # changing one document changes only the part that holds it
        write(fs, doc(300) * "/doc.json", "changed")
        m3 = RocksFS.dump(fs, at("d3"); part_bytes=200_000, depth=2)
        a = Dict(p["first"] => p["sha256"] for p in m["parts"])
        b = Dict(p["first"] => p["sha256"] for p in m3["parts"])
        @test count(k -> get(a, k, "") != b[k], keys(b)) <= 2 && length(m3["parts"]) >= length(m["parts"]) - 1
        write(fs, doc(300) * "/doc.json", "{\"i\":300}" * repeat("x", 2000 + 7 * 300))

        # load: a new base with the same files and mount points
        fs2 = RocksFS.load(at("d1"), at("b"))
        @test mounts(fs2) == ["/vec"] && scan(fs2) == scan(fs) && read(fs2, long, String) == "long" && read(fs2, "/empty") == UInt8[]
        @test RocksDB.get(fs2.db, "/m1/v.bin"; cf=fs2.db.column_families["/vec"]) == collect(UInt8, 0:255)   # in its family
        write(fs2, "/after-load", "writable")
        @test_throws FSError RocksFS.load(at("d1"), at("b"))                   # not an empty folder
        bad = at("bad"); cp(at("d1"), bad)
        f = joinpath(bad, m["parts"][2]["name"]); x = read(f); x[end÷2] ⊻= 0xff; write(f, x)
        @test_throws FSError RocksFS.load(bad, at("c-bad"))                    # a part that does not match its SHA-256
        @test_throws FSError RocksFS.load(at("a"), at("c-bad2"))               # not a dump

        # import!: a directory replaced by a dump of it, or by the same directory of another base
        batch(fs) do b
            write(b, doc(1) * "/doc.json", "changed")
            write(b, "/docs/new/doc.json", "new")
            rm(b, doc(2); recursive=true)
        end
        RocksFS.dump(fs, at("e"); path="/docs", depth=2)
        @test import!(fs2, at("e")) == length(filepaths(fs, "/docs"))
        @test read(fs2, doc(1) * "/doc.json", String) == "changed" && isfile(fs2, "/docs/new/doc.json") && !isdir(fs2, doc(2))
        @test isfile(fs2, "/after-load") && isfile(fs2, "/vec/m1/v.bin")      # what is outside the directory stays
        write(fs, "/docs/only-in-a", "1")
        @test import!(fs2, at("a"); path="/docs") == length(filepaths(fs, "/docs"))
        @test isfile(fs2, "/docs/only-in-a") && filepaths(fs2, "/docs") == filepaths(fs, "/docs")
        @test_throws FSError import!(fs2, at("a"); path="/")                  # not the root
        @test_throws FSError import!(fs2, at("a"); path="/nothing-there")     # nothing to import: nothing removed
        @test_throws FSError import!(fs2, at("b"); path="/docs")              # this base
        write(fs, "/f/x", "1"); write(fs2, "/f", "a file here")
        @test_throws FSError import!(fs2, at("a"); path="/f")                 # over a file
        @test read(fs2, "/f", String) == "a file here"
        @test_throws ArgumentError import!(fs2, at("a"))                      # from a base, the path is needed

        # what an import or a load checks of the paths it brings
        g = RocksFS.Ingest(fs2, nothing, :load)
        try
            RocksFS.add!(g, "/p", UInt8[1])
            RocksFS.add!(g, "/p-q", UInt8[2])
            @test_throws FSError RocksFS.add!(g, "/p/r", UInt8[3])            # /p is a file, two paths before
            @test_throws FSError RocksFS.add!(g, "/o", UInt8[4])              # out of order
            @test_throws FSError RocksFS.add!(g, "/vec", UInt8[5])            # a mount point
        finally
            RocksFS.cleanup!(g)
        end

        # checkpoint: a copy of the whole base
        checkpoint(fs2, at("c"))
        @test_throws FSError checkpoint(fs2, at("c"))
        openfs(at("c"); readonly=true) do c
            @test scan(c) == scan(fs2) && mounts(c) == ["/vec"]
        end
        close(fs); close(fs2)
        @test isempty(filter(startswith(".rocksfs-ingest-"), readdir(root)))   # no SST files left behind
    end
end
