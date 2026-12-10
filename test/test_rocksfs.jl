# RocksDB.RocksFS (Tier 3): a file system of paths over one database.
using RocksDB.RocksFS
import Tar


tmp() = joinpath(mktempdir(), "fs")

@testset "RocksFS (tier 3)" begin
    @testset "names and paths" begin
        # a file name: a stem, a dot and an extension of 1 to 16 letters or digits
        @test isfilename("account.json") && isfilename("001.json") && isfilename("a.b.txt") && isfilename("u_01-JE.x")
        @test isfilename("v.f32") && isfilename("a." * repeat("x", 16)) && isfilename(repeat("a", 300) * ".md")   # no cap on the stem
        @test !isfilename("account") && !isfilename(".json") && !isfilename("v1.") && !isfilename("a.b_c")
        @test !isfilename("a." * repeat("x", 17)) && !isfilename(".") && !isfilename("..") && !isfilename("")
        @test !isfilename("a.json\n") && !isfilename("año.json") && !isfilename("a b.json") && !isfilename("a/b.json")
        # a directory name: no dot
        @test isdirname("users") && isdirname("u_01-JE") && isdirname("001") && isdirname(repeat("a", 300))
        @test !isdirname("users.d") && !isdirname("") && !isdirname(".") && !isdirname("..") && !isdirname("a/b")
        @test !isdirname("año") && !isdirname("a b") && !isdirname("abc\n") && !isdirname("a\nb")
        # or a stem, which can have dots, and `.dir` (1.2.1): then it is not the name of a file
        @test isdirname("a.dir") && isdirname("v1.2.dir") && isdirname("model-0.6b.dir") && isdirname("u_01-JE.dir")
        @test isdirname("a.json.dir") && isdirname("a.dir.dir") && isdirname(repeat("a.", 150) * "dir")
        @test !isfilename("a.dir") && !isfilename("v1.2.dir") && !isfilename("a.json.dir")
        @test !isdirname(".dir") && !isfilename(".dir") && !isvalidname(".dir")          # the stem is not empty
        @test !isdirname("a.dir\n") && !isdirname("año.dir") && !isdirname("a b.dir") && !isdirname("a/b.dir")
        @test isdirname("dir") && !isdirname("a.dirs") && isfilename("a.dirs") && isfilename("a.di")
        # `.dir` before another extension is inside the stem of a file name
        @test isfilename("a.dir.json") && !isdirname("a.dir.json") && isfilename("v1.2.dir.txt")
        # names are case sensitive, as the keys of the base are: only `.dir` in lower case marks a directory
        @test isfilename("x.DIR") && isfilename("x.Dir") && isfilename("x.dIR") && isfilename("v1.2.DIR")
        @test !isdirname("x.DIR") && !isdirname("x.Dir") && !isdirname("v1.2.DIR")
        # a name is one or the other, and a name with a dot that is not a file name is nothing
        @test isvalidname("account.json") && isvalidname("users")
        @test !isvalidname("v1.") && !isvalidname(".json") && !isvalidname("a.b_c") && !isvalidname(".") && !isvalidname("..")
        @test all(n -> isvalidname(n) == (isfilename(n) || isdirname(n)) && !(isfilename(n) && isdirname(n)),
                  ("a", "a.b", "a.", ".a", "a.b.c", "a-b", "a_b.c-d", "", "a.dir", "a.DIR", "a.dir.b", "a.b.dir", ".dir",
                   "dir", "a.dir.dir"))
        openfs(tmp()) do fs
            for bad in ("", "a.txt", "/a.txt/", "//a.txt", "/a//b.txt", "/a/../b.txt", "/a/./b.txt", "/a b.txt", "/ñ.txt",
                        "/abc.txt\n", "/a\n/b.txt", "/a/v1.", "/a/.json", "/a/b." * repeat("x", 17))
                @test_throws FSError write(fs, bad, "x")
                @test_throws FSError isfile(fs, bad)
                @test_throws FSError isdir(fs, bad)
            end
            # the path of a file: every name but the last is a directory name, and the last is a file name
            @test_throws FSError write(fs, "/a", "x")                    # the path of a directory
            @test_throws FSError write(fs, "/a/b", "x")
            @test_throws FSError write(fs, "/", "x")
            @test_throws FSError write(fs, "/a.d/b.txt", "x")            # a file name used as a directory
            @test_throws FSError isdir(fs, "/a.d/b")
            @test readdir(fs) == String[]                                # nothing was written
            # each function with a path of the other kind
            write(fs, "/d/f.txt", "x")
            @test !isfile(fs, "/d") && !isdir(fs, "/d/f.txt") && ispath(fs, "/d") && ispath(fs, "/d/f.txt")
            @test_throws FSError read(fs, "/d")
            @test_throws FSError get(fs, "/d", nothing)
            @test_throws FSError readdir(fs, "/d/f.txt")
            @test_throws FSError scan(fs, "/d/f.txt")
            @test_throws FSError mount!(fs, "/m.txt")
            @test_throws FSError rm(fs, "/d")                            # a directory needs recursive
            @test_throws FSError rm(fs, "/nothing"; force=true)          # also one that is not there, and with force
            @test_throws FSError RocksFS.dump(fs, joinpath(mktempdir(), "d"); path="/d/f.txt")
            @test filepaths(fs, "/d/f.txt") == ["/d/f.txt"] && filepaths(fs, "/d/g.txt") == String[]
            rm(fs, "/d/f.txt"; recursive=true)                           # recursive on a file is the file
            @test !ispath(fs, "/d")
        end
    end

    @testset "a directory whose name has dots ends in .dir (1.2.1)" begin
        root = mktempdir()
        at(n) = joinpath(root, n)
        fs = openfs(at("fs"))
        # a name that comes from data, such as a version or the name of a model, is a directory with `.dir` after it
        write(fs, "/models/m-0.6b.dir/config.json", "{}")
        write(fs, "/models/m-0.6b.dir/weights/000.f32", UInt8[1, 2, 3])
        write(fs, "/models/v1.2.dir/notes.txt", "one")
        write(fs, "/models/plain/notes.txt", "two")
        @test isdir(fs, "/models/m-0.6b.dir") && !isfile(fs, "/models/m-0.6b.dir") && ispath(fs, "/models/v1.2.dir")
        @test !isdir(fs, "/models/absent-1.0.dir") && !ispath(fs, "/models/absent-1.0.dir")
        @test readdir(fs, "/models") == ["m-0.6b.dir", "plain", "v1.2.dir"]
        @test readdir(fs, "/models/m-0.6b.dir") == ["config.json", "weights"]
        @test read(fs, "/models/v1.2.dir/notes.txt", String) == "one"
        @test get(fs, "/models/v1.2.dir/absent.txt", nothing) === nothing
        @test filepaths(fs, "/models/m-0.6b.dir") == ["/models/m-0.6b.dir/config.json", "/models/m-0.6b.dir/weights/000.f32"]
        @test length(scan(fs, "/models/v1.2.dir")) == 1
        @test glob(fs, "/models/*.dir") == ["/models/m-0.6b.dir", "/models/v1.2.dir"]
        @test glob(fs, "/models/*.dir/*.json") == ["/models/m-0.6b.dir/config.json"]
        @test glob(fs, "/models/v1.2.dir") == ["/models/v1.2.dir"]
        @test find(fs, "/models"; type=:dir, name="*.dir") == ["/models/m-0.6b.dir", "/models/v1.2.dir"]
        @test find(fs, "/models/m-0.6b.dir"; type=:file) ==
              ["/models/m-0.6b.dir/config.json", "/models/m-0.6b.dir/weights/000.f32"]
        # it is a directory for every function, and never a file
        @test_throws FSError write(fs, "/models/v1.2.dir", "x")
        @test_throws FSError read(fs, "/models/v1.2.dir")
        @test_throws FSError get(fs, "/models/v1.2.dir", nothing)
        @test_throws FSError rm(fs, "/models/v1.2.dir")                       # a directory needs recursive
        @test_throws FSError mv(fs, "/models/plain/notes.txt", "/models/v1.2.dir")
        # `.dir` inside the stem of a file name, and a name with a dot that is neither a file nor a directory
        write(fs, "/models/a.dir.json", "a file")
        @test isfile(fs, "/models/a.dir.json") && !isdir(fs, "/models/a.dir.json")
        @test_throws FSError write(fs, "/models/a.dir.json/x.txt", "x")       # a file name used as a directory
        @test_throws FSError write(fs, "/models/v1.2/notes.txt", "x")         # a dot, and no `.dir`: `v1.2` is a file name
        @test_throws FSError write(fs, "/models/.dir/notes.txt", "x")         # no stem
        @test_throws FSError isdir(fs, "/models/v1.")
        # names are case sensitive: `x.DIR` and `x.Dir` are files, beside the directory `x.dir`
        write(fs, "/case/x.DIR", "a file")
        write(fs, "/case/x.Dir", "another file")
        write(fs, "/case/x.dir/inside.txt", "under the directory")
        @test isfile(fs, "/case/x.DIR") && isfile(fs, "/case/x.Dir") && isdir(fs, "/case/x.dir")
        @test !isdir(fs, "/case/x.DIR") && !isfile(fs, "/case/x.dir")
        @test readdir(fs, "/case") == ["x.DIR", "x.Dir", "x.dir"]
        @test read(fs, "/case/x.DIR", String) == "a file"
        @test read(fs, "/case/x.dir/inside.txt", String) == "under the directory"
        @test_throws FSError write(fs, "/case/x.DIR/inside.txt", "x")         # a file name used as a directory
        @test find(fs, "/case"; type=:file) == ["/case/x.DIR", "/case/x.Dir", "/case/x.dir/inside.txt"]
        @test find(fs, "/case"; type=:dir, mindepth=1) == ["/case/x.dir"]
        rm(fs, "/case/x.dir"; recursive=true)
        @test readdir(fs, "/case") == ["x.DIR", "x.Dir"] && read(fs, "/case/x.DIR", String) == "a file"
        rm(fs, "/case/x.DIR")
        @test readdir(fs, "/case") == ["x.Dir"]
        # mv into such a directory, and a batch that writes under two of them and removes another
        mv(fs, "/models/plain/notes.txt", "/models/v1.2.dir/moved.txt")
        @test readdir(fs, "/models/v1.2.dir") == ["moved.txt", "notes.txt"] && !ispath(fs, "/models/plain")
        batch(fs) do b
            write(b, "/models/v2.0.dir/a.txt", "a")
            write(b, "/models/v2.0.dir/sub.1.dir/b.txt", "b")
            rm(b, "/models/v1.2.dir"; recursive=true)
        end
        @test readdir(fs, "/models") == ["a.dir.json", "m-0.6b.dir", "v2.0.dir"]
        @test readdir(fs, "/models/v2.0.dir") == ["a.txt", "sub.1.dir"]
        @test read(fs, "/models/v2.0.dir/sub.1.dir/b.txt", String) == "b"
        # a recursive removal takes the directory and leaves its neighbours, also one whose name starts the same
        write(fs, "/models/v2.0.dir.txt", "a file whose stem ends in .dir")
        write(fs, "/models/v2.dir/c.txt", "c")
        rm(fs, "/models/v2.0.dir"; recursive=true)
        @test readdir(fs, "/models") == ["a.dir.json", "m-0.6b.dir", "v2.0.dir.txt", "v2.dir"]
        @test_throws FSError rm(fs, "/models/v2.0.dir"; recursive=true)       # it is not there any more
        rm(fs, "/models/v2.0.dir"; recursive=true, force=true)
        # a mount point with such a name, which is the name of its column family, and reopening
        mount!(fs, "/vec/e-1.5.dir")
        @test_throws FSError mount!(fs, "/vec/e-1.5.DIR")                     # the path of a file
        write(fs, "/vec/e-1.5.dir/000.f32", UInt8[9, 9])
        @test mounts(fs) == ["/vec/e-1.5.dir"] && readdir(fs, "/vec") == ["e-1.5.dir"]
        @test RocksDB.get(fs.db, "/000.f32"; cf=fs.db.column_families["/vec/e-1.5.dir"]) == UInt8[9, 9]
        before = scan(fs)
        close(fs)
        fs = openfs(at("fs"))
        @test mounts(fs) == ["/vec/e-1.5.dir"] && scan(fs) == before
        @test read(fs, "/vec/e-1.5.dir/000.f32") == UInt8[9, 9]
        # a dump and a load keep the names and the mount point
        RocksFS.dump(fs, at("dump"))
        loaded = RocksFS.load(at("dump"), at("loaded"))
        @test scan(loaded) == before && mounts(loaded) == ["/vec/e-1.5.dir"]
        close(loaded)
        RocksFS.dump(fs, at("dump-dir"); path="/models/m-0.6b.dir")
        other = openfs(at("other"))
        @test import!(other, at("dump-dir")) == 2
        @test filepaths(other) == ["/models/m-0.6b.dir/config.json", "/models/m-0.6b.dir/weights/000.f32"]
        close(other)
        # a file that RocksFS 1.2.0 wrote with the extension `dir` has, since 1.2.1, the path of a directory
        put!(fs.db, "/old/thing.dir", "a file of 1.2.0")
        @test invalidpaths(fs) == ["/old/thing.dir"]
        @test "thing.dir" in readdir(fs, "/old")                              # the walks still list what is there
        @test_throws FSError read(fs, "/old/thing.dir")                       # not reachable by its path
        @test !isfile(fs, "/old/thing.dir")
        RocksFS.dump(fs, at("dump-old"))
        err = try RocksFS.load(at("dump-old"), at("loaded-old")); nothing catch e; e end
        @test err isa FSError && err.path == "/old/thing.dir" && occursin("1.2.0", err.msg)
        mv(fs, "/old/thing.dir", "/old/thing.bin")
        @test invalidpaths(fs) == String[] && read(fs, "/old/thing.bin", String) == "a file of 1.2.0"
        close(fs)
        @test isempty(filter(startswith(".rocksfs-ingest-"), readdir(root)))   # no SST files left behind
    end

    @testset "files and directories" begin
        openfs(tmp()) do fs
            @test readdir(fs) == String[]
            @test isdir(fs, "/") && !isfile(fs, "/")
            @test write(fs, "/users/u1/account.json", "{\"a\":1}") == 7
            write(fs, "/users/u1/sessions/s1/session.json", "S")
            write(fs, "/users/u1/sessions/s1/steps/001.txt", "one")
            write(fs, "/users/u1/sessions/s1/steps/002.bin", UInt8[0x00, 0xff])
            write(fs, "/users/u2/account.json", "{}")
            write(fs, "/users-x/a.txt", "sorts between /users and /users/")    # '-' < '/'
            write(fs, "/users.txt", "so does this")                            # '.' < '/'
            write(fs, "/zz.txt", "last")
            @test read(fs, "/users/u1/account.json", String) == "{\"a\":1}"
            @test read(fs, "/users/u1/sessions/s1/steps/002.bin") == UInt8[0x00, 0xff]
            @test get(fs, "/nope.txt", nothing) === nothing
            @test get(fs, "/zz.txt", nothing) == Vector{UInt8}("last")
            @test_throws FSError read(fs, "/nope.txt")
            @test_throws FSError read(fs, "/users")
            @test isfile(fs, "/zz.txt") && !isdir(fs, "/zz.txt")
            @test isdir(fs, "/users") && !isfile(fs, "/users") && ispath(fs, "/users")
            @test isdir(fs, "/users/u1/sessions") && !ispath(fs, "/users/u3") && !ispath(fs, "/users/u3/account.json")
            @test readdir(fs) == ["users", "users-x", "users.txt", "zz.txt"]
            @test readdir(fs, "/users") == ["u1", "u2"]
            @test readdir(fs, "/users/u1") == ["account.json", "sessions"]
            @test readdir(fs, "/users/u1/sessions/s1/steps"; join=true) ==
                  ["/users/u1/sessions/s1/steps/001.txt", "/users/u1/sessions/s1/steps/002.bin"]
            @test_throws FSError readdir(fs, "/zz.txt")
            @test_throws FSError readdir(fs, "/nope")
            s = scan(fs, "/users/u1/sessions/s1")
            @test first.(s) == ["/users/u1/sessions/s1/session.json", "/users/u1/sessions/s1/steps/001.txt",
                                "/users/u1/sessions/s1/steps/002.bin"]
            @test String(s[2].second) == "one"
            @test scan(fs, "/nothing/here") == Pair{String,Vector{UInt8}}[]
            @test length(scan(fs)) == 8

            # a file and a directory can have the same stem: their names differ, so they are two paths
            write(fs, "/users/u1.json", "beside the directory /users/u1")
            @test isfile(fs, "/users/u1.json") && isdir(fs, "/users/u1") && readdir(fs, "/users") == ["u1", "u1.json", "u2"]
            rm(fs, "/users/u1.json")

            # overwrite
            write(fs, "/zz.txt", "new")
            @test read(fs, "/zz.txt", String) == "new"

            # removal
            @test_throws FSError rm(fs, "/users/u1")                     # a directory needs recursive
            @test_throws FSError rm(fs, "/nope.txt")
            @test_throws FSError rm(fs, "/nope"; recursive=true)
            rm(fs, "/nope.txt"; force=true)
            rm(fs, "/nope"; recursive=true, force=true)
            rm(fs, "/users/u1/sessions/s1/steps/001.txt")
            @test readdir(fs, "/users/u1/sessions/s1/steps") == ["002.bin"]
            rm(fs, "/users/u1"; recursive=true)
            @test readdir(fs, "/users") == ["u2"]
            @test readdir(fs) == ["users", "users-x", "users.txt", "zz.txt"]   # the neighbours of the prefix stay
            rm(fs, "/users/u2/account.json")
            @test !isdir(fs, "/users")                                 # empty directories do not exist
            @test readdir(fs) == ["users-x", "users.txt", "zz.txt"]

            # mv: one atomic write
            mv(fs, "/zz.txt", "/moved/zz.txt")
            @test !isfile(fs, "/zz.txt") && read(fs, "/moved/zz.txt", String) == "new"
            @test_throws FSError mv(fs, "/zz.txt", "/again.txt")        # no such file
            @test_throws FSError mv(fs, "/users.txt", "/moved/zz.txt")  # the destination exists
            @test_throws FSError mv(fs, "/users.txt", "/moved")         # the destination is the path of a file
            mv(fs, "/users.txt", "/moved/zz.txt"; force=true)
            @test read(fs, "/moved/zz.txt", String) == "so does this" && !isfile(fs, "/users.txt")
            mv(fs, "/moved/zz.txt", "/moved/zz.txt")                    # onto itself: nothing
            @test read(fs, "/moved/zz.txt", String) == "so does this"
        end
    end

    @testset "batches" begin
        openfs(tmp()) do fs
            r = batch(fs) do b
                write(b, "/a/1.txt", "x")
                write(b, "/a/2.txt", "y")
                write(b, "/b.txt", "z")
                :done
            end
            @test r === :done && readdir(fs, "/a") == ["1.txt", "2.txt"]

            # a path that is not the path of a file fails when it is staged, and the batch writes nothing
            @test_throws FSError batch(fs) do b
                write(b, "/c.txt", "fine")
                write(b, "/a", "but /a is the path of a directory")
            end
            @test !ispath(fs, "/c.txt")
            @test_throws FSError batch(fs) do b
                write(b, "/c.txt", "fine")
                rm(b, "/a")                                 # the path of a directory, without recursive
            end
            @test !ispath(fs, "/c.txt")
            # an exception inside f writes nothing
            @test_throws ErrorException batch(fs) do b
                write(b, "/c.txt", "fine")
                error("boom")
            end
            @test !ispath(fs, "/c.txt")

            # a removal without force of what is not there fails when the batch is applied, and nothing is written
            @test_throws FSError batch(fs) do b
                write(b, "/c.txt", "fine")
                rm(b, "/nope.txt")
            end
            @test_throws FSError batch(fs) do b
                write(b, "/c.txt", "fine")
                rm(b, "/nope"; recursive=true)
            end
            @test !ispath(fs, "/c.txt")
            # it sees what the batch did before
            batch(fs) do b
                write(b, "/c.txt", "written and removed in one batch")
                rm(b, "/c.txt")
                write(b, "/d/1.txt", "x")
                rm(b, "/d"; recursive=true)
            end
            @test !ispath(fs, "/c.txt") && !ispath(fs, "/d")
            @test_throws FSError batch(fs) do b
                rm(b, "/a/1.txt")
                rm(b, "/a/1.txt")                           # removed by this batch
            end
            @test_throws FSError batch(fs) do b
                rm(b, "/a"; recursive=true)
                rm(b, "/a/2.txt")                           # under a directory this batch emptied
            end
            @test_throws FSError batch(fs) do b
                rm(b, "/a/1.txt")
                rm(b, "/a/2.txt")
                rm(b, "/a"; recursive=true)                 # every file of it removed by this batch
            end
            @test_throws FSError batch(fs) do b
                rm(b, "/a"; recursive=true)
                rm(b, "/a"; recursive=true)
            end
            @test readdir(fs, "/a") == ["1.txt", "2.txt"]   # none of those batches wrote
            batch(fs) do b
                rm(b, "/a"; recursive=true)
                write(b, "/a/3.txt", "after the removal")
                rm(b, "/a/3.txt")                           # written by this batch after the directory was emptied
                write(b, "/a/4.txt", "stays")
                rm(b, "/a"; recursive=true)                 # there again: /a/4.txt
                write(b, "/a/5.txt", "stays")
            end
            @test readdir(fs, "/a") == ["5.txt"]
            # with force, what is not there is not an error
            batch(fs) do b
                rm(b, "/nope.txt"; force=true)
                rm(b, "/nope"; recursive=true, force=true)
            end
            # writes after a recursive removal survive it
            write(fs, "/g/old.txt", "x")
            batch(fs) do b
                rm(b, "/g"; recursive=true)
                write(b, "/g/new.txt", "y")
            end
            @test readdir(fs, "/g") == ["new.txt"]
            # the operations are applied in order: the last write of a path wins
            batch(fs) do b
                write(b, "/i/a/1.txt", "x")
                write(b, "/i/a/2.txt", "y")
                write(b, "/i/a/2.txt", "z")
                rm(b, "/i/a/1.txt"; force=true)
            end
            @test readdir(fs, "/i/a") == ["2.txt"] && read(fs, "/i/a/2.txt", String) == "z"
            # a large batch of new files beside large values
            write(fs, "/big/blobs/0001.bin", rand(UInt8, 4 * 2^20))
            write(fs, "/big/docid.bin", rand(UInt8, 4 * 2^20))
            t = @elapsed batch(fs) do b
                for i in 1:20_000
                    write(b, "/big/rows/" * lpad(i, 9, '0') * ".json", "r")
                    write(b, "/big/docid/d" * string(i ÷ 3) * "/" * lpad(i, 9, '0') * ".id", "")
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
            @test_throws FSError mount!(fs, "/users/u1/account.json/v")   # a file name used as a directory
            @test_throws FSError mount!(fs, "/vectors.d")                 # a mount point is a directory
            mount!(fs, "/vectors")
            mount!(fs, "/users/u1/apps/rma/collections"; compression=:zstd)
            @test mounts(fs) == ["/users/u1/apps/rma/collections", "/vectors"]
            @test isdir(fs, "/vectors") && readdir(fs, "/vectors") == String[]
            @test "vectors" in readdir(fs)
            @test readdir(fs, "/users/u1") == ["account.json", "apps"]
            write(fs, "/vectors/a/1.bin", UInt8[1, 2, 3])
            write(fs, "/users/u1/apps/rma/collections/notes/doc.md", "# Hi")
            @test read(fs, "/vectors/a/1.bin") == UInt8[1, 2, 3]
            @test readdir(fs, "/users/u1/apps/rma/collections") == ["notes"]
            @test first.(scan(fs, "/users/u1")) ==
                  ["/users/u1/account.json", "/users/u1/apps/rma/collections/notes/doc.md"]
            @test_throws FSError write(fs, "/vectors", "x")
            # inside its family the keys are relative to the mount point
            cf = fs.db.column_families["/vectors"]
            @test String(get(fs.db, "/a/1.bin"; cf)) == "\x01\x02\x03"
            @test get(fs.db, "/vectors/a/1.bin") === nothing
            # a batch across mounts is atomic
            batch(fs) do b
                write(b, "/vectors/a/2.bin", "v")
                write(b, "/users/u1/meta/x.json", "m")
            end
            @test isfile(fs, "/vectors/a/2.bin") && isfile(fs, "/users/u1/meta/x.json")
            # removing a tree removes what its mounts hold; the mount stays
            rm(fs, "/users/u1"; recursive=true)
            @test !isfile(fs, "/users/u1/apps/rma/collections/notes/doc.md")
            @test isdir(fs, "/users/u1/apps/rma/collections")
            # a removal without force sees a mount point as a directory that is there, also when it is empty
            rm(fs, "/users/u1/apps/rma/collections"; recursive=true)
            write(fs, "/users/u1/apps/rma/collections/notes/doc.md", "# Back")
        end
        openfs(dir) do fs
            @test mounts(fs) == ["/users/u1/apps/rma/collections", "/vectors"]
            @test read(fs, "/vectors/a/1.bin") == UInt8[1, 2, 3]
            @test read(fs, "/users/u1/apps/rma/collections/notes/doc.md", String) == "# Back"
        end
        # read-only, while another handle writes
        fs = openfs(dir)
        ro = openfs(dir; readonly=true)
        @test read(ro, "/vectors/a/2.bin", String) == "v"
        @test_throws FSError write(ro, "/x.txt", "y")
        @test_throws FSError rm(ro, "/vectors/a/2.bin")
        @test_throws FSError rm(ro, "/vectors/a/2.bin"; force=true)
        @test_throws FSError mv(ro, "/vectors/a/2.bin", "/vectors/a/3.bin")
        @test_throws FSError mount!(ro, "/m")
        @test_throws FSError backup(ro, joinpath(mktempdir(), "b"))           # backups come from the writer
        close(ro)
        # a closed handle: an error, not a crash
        for f in (() -> read(ro, "/vectors/a/1.bin"), () -> get(ro, "/x.txt", nothing), () -> isfile(ro, "/x.txt"),
                  () -> isfile(ro, "/vectors"), () -> isdir(ro, "/vectors"), () -> isdir(ro, "/x.txt"), () -> ispath(ro, "/x.txt"),
                  () -> readdir(ro, "/"), () -> scan(ro, "/"), () -> filepaths(ro, "/"), () -> write(ro, "/x.txt", "y"),
                  () -> rm(ro, "/x.txt"; force=true), () -> mv(ro, "/x.txt", "/y.txt"), () -> invalidpaths(ro))
            @test_throws FSError f()
        end
        # compaction keeps what is there
        compact!(fs)
        @test read(fs, "/vectors/a/1.bin") == UInt8[1, 2, 3] && read(fs, "/vectors/a/2.bin", String) == "v"
        # backup and restore
        bk = joinpath(mktempdir(), "backups")
        backup(fs, bk)
        write(fs, "/after.txt", "not in the backup")
        backup(fs, bk; keep=1)
        rm(fs, "/after.txt")
        close(fs)
        back = joinpath(mktempdir(), "restored")
        RocksDB.BackupEngine(bk) do be
            @test length(RocksDB.backup_info(be)) == 1
            RocksDB.restore_latest_backup!(be, back)
        end
        openfs(back; readonly=true) do r
            @test read(r, "/after.txt", String) == "not in the backup"
            @test read(r, "/vectors/a/1.bin") == UInt8[1, 2, 3]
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
            @test glob(fs, "/users/u1/account.json/*") == String[]         # nothing is under a file
            @test find(fs, "/users/u1/account.json"; type=:dir) == String[] && find(fs, "/users/u9/account.json") == String[]
            @test_throws FSError glob(fs, "users/*")
            @test_throws FSError glob(fs, "/a b/*")
        end
    end

    @testset "concurrent writers in one process" begin
        openfs(tmp()) do fs
            @sync for t in 1:8
                Threads.@spawn for i in 1:50
                    write(fs, "/t$t/$i.txt", string(i))
                end
            end
            @test length(scan(fs)) == 400
            @test readdir(fs, "/t3") == sort(string.(1:50) .* ".txt")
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
            write(b, "/empty.txt", "")
        end

        # every file, in path order across the mount, as of one moment
        seen = String[]
        eachfile(fs) do p, v
            push!(seen, p)
            length(seen) == 1 && write(fs, "/docs/zz-written-meanwhile.txt", "x")   # after the snapshot: not seen
        end
        @test seen == filter(!=("/docs/zz-written-meanwhile.txt"), filepaths(fs)) && issorted(seen) && "/vec/m1/v.bin" in seen
        rm(fs, "/docs/zz-written-meanwhile.txt")
        @test (ps = String[]; eachfile((p, _) -> push!(ps, p), fs, doc(3) * "/doc.json"); ps) == [doc(3) * "/doc.json"]
        @test (ps = String[]; eachfile((p, _) -> push!(ps, p), fs, "/nothing"); isempty(ps))
        @test (ps = String[]; eachfile((p, _) -> push!(ps, p), fs, "/nothing.json"); isempty(ps))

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
        @test mounts(fs2) == ["/vec"] && scan(fs2) == scan(fs) && read(fs2, long, String) == "long" && read(fs2, "/empty.txt") == UInt8[]
        @test RocksDB.get(fs2.db, "/m1/v.bin"; cf=fs2.db.column_families["/vec"]) == collect(UInt8, 0:255)   # in its family
        write(fs2, "/after-load.txt", "writable")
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
        @test isfile(fs2, "/after-load.txt") && isfile(fs2, "/vec/m1/v.bin")  # what is outside the directory stays
        write(fs, "/docs/only-in-a.txt", "1")
        @test import!(fs2, at("a"); path="/docs") == length(filepaths(fs, "/docs"))
        @test isfile(fs2, "/docs/only-in-a.txt") && filepaths(fs2, "/docs") == filepaths(fs, "/docs")
        @test_throws FSError import!(fs2, at("a"); path="/")                  # not the root
        @test_throws FSError import!(fs2, at("a"); path="/nothing-there")     # nothing to import: nothing removed
        @test_throws FSError import!(fs2, at("b"); path="/docs")              # this base
        @test_throws FSError import!(fs2, at("a"); path=doc(1) * "/doc.json")  # the path of a file
        @test read(fs2, doc(1) * "/doc.json", String) == "changed"
        @test_throws ArgumentError import!(fs2, at("a"))                      # from a base, the path is needed

        # what an import or a load checks of the paths it brings: the text of each path, and their order
        g = RocksFS.Ingest(fs2, nothing, :load)
        try
            RocksFS.add!(g, "/p/r.txt", UInt8[1])
            RocksFS.add!(g, "/q.txt", UInt8[2])
            @test_throws FSError RocksFS.add!(g, "/o.txt", UInt8[3])          # out of order
            @test_throws FSError RocksFS.add!(g, "/r", UInt8[4])              # the path of a directory
            @test_throws FSError RocksFS.add!(g, "/r.d/x.txt", UInt8[5])      # a file name used as a directory
            @test_throws FSError RocksFS.add!(g, "/vec", UInt8[6])            # a mount point is a directory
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

        # a base written by RocksFS 1.1 can hold paths that are not the path of a file by the rules of names
        old = openfs(at("old"))
        mount!(old, "/vec")
        write(old, "/users/u1/account.json", "{}")
        put!(old.db, "/users/u1/steps/001", "a file without an extension")
        put!(old.db, "/v1.0/notes.txt", "under a directory with a dot")
        put!(old.db, "/m1/v", "in a mount point"; cf=old.db.column_families["/vec"])
        @test invalidpaths(old) == ["/users/u1/steps/001", "/v1.0/notes.txt", "/vec/m1/v"]
        @test_throws FSError read(old, "/users/u1/steps/001")                 # not reachable by its path
        @test "users" in readdir(old)                                         # the walks still list what is there
        # a dump of it is refused by load and by import!, with the first such path in the message
        RocksFS.dump(old, at("old-dump"))
        err = try RocksFS.load(at("old-dump"), at("old-loaded")); nothing catch e; e end
        @test err isa FSError && err.path == "/users/u1/steps/001" && occursin("RocksFS 1.1", err.msg)
        fresh = openfs(at("fresh"))
        @test_throws FSError import!(fresh, at("old"); path="/users")
        @test filepaths(fresh) == String[]
        # mv gives each one a valid path, in its own column family
        mv(old, "/users/u1/steps/001", "/users/u1/steps/001.txt")
        mv(old, "/v1.0/notes.txt", "/v1/notes.txt")
        mv(old, "/vec/m1/v", "/vec/m1/v.bin")
        @test invalidpaths(old) == String[]
        @test read(old, "/users/u1/steps/001.txt", String) == "a file without an extension"
        @test RocksDB.get(old.db, "/m1/v.bin"; cf=old.db.column_families["/vec"]) == Vector{UInt8}("in a mount point")
        RocksFS.dump(old, at("old-dump2"))
        loaded = RocksFS.load(at("old-dump2"), at("old-loaded2"))
        @test scan(loaded) == scan(old)
        @test import!(fresh, at("old"); path="/users") == 2
        close(old); close(loaded); close(fresh)
        # a column family that is not the path of a directory is not a mount point
        RocksDB.opendb(at("cf"); column_families=["default", "/a.b"], create_if_missing=true,
                       create_missing_column_families=true) do db
        end
        @test_throws FSError openfs(at("cf"))
        @test isempty(filter(startswith(".rocksfs-ingest-"), readdir(root)))   # no SST files left behind
    end
end
