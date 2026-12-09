# zstd streams over libzstd (Zstd_jll, which RocksDB_jll already brings for RocksDB's own compression): what RocksFS's
# dumps write and read. Only what the dumps need: a writer that compresses into a file, a reader that decompresses from
# one, both as `IO`. The same input and level give the same bytes (one thread, default parameters) with one libzstd
# version.

const libzstd = Zstd_jll.libzstd
const ZSTD_C_COMPRESSION_LEVEL = Cint(100)   # ZSTD_c_compressionLevel
const ZSTD_E_CONTINUE = Cint(0)
const ZSTD_E_END = Cint(2)

struct ZBuffer                                # ZSTD_inBuffer and ZSTD_outBuffer have the same layout
    ptr::Ptr{Cvoid}
    size::Csize_t
    pos::Csize_t
end

zstd_iserror(code::Csize_t) = ccall((:ZSTD_isError, libzstd), Cuint, (Csize_t,), code) != 0
zstd_errname(code::Csize_t) = unsafe_string(ccall((:ZSTD_getErrorName, libzstd), Cstring, (Csize_t,), code))
zstd_check(code::Csize_t, what::String) = (zstd_iserror(code) && error("zstd $what: $(zstd_errname(code))"); code)

"""
An `IO` that compresses what is written to it with zstd into `io`, as one frame; `close` ends the frame and closes `io`.
"""
mutable struct ZstdWriter <: IO
    cctx::Ptr{Cvoid}
    io::IO
    out::Vector{UInt8}
end

function ZstdWriter(io::IO; level::Integer=3)
    cctx = ccall((:ZSTD_createCCtx, libzstd), Ptr{Cvoid}, ())
    cctx == C_NULL && error("zstd: cannot create a compression context")
    zstd_check(ccall((:ZSTD_CCtx_setParameter, libzstd), Csize_t, (Ptr{Cvoid}, Cint, Cint), cctx, ZSTD_C_COMPRESSION_LEVEL, level),
               "level $level")
    n = ccall((:ZSTD_CStreamOutSize, libzstd), Csize_t, ())
    z = ZstdWriter(cctx, io, Vector{UInt8}(undef, n))
    finalizer(zstd_free!, z)
    z
end

function zstd_free!(z::ZstdWriter)
    if z.cctx != C_NULL
        ccall((:ZSTD_freeCCtx, libzstd), Csize_t, (Ptr{Cvoid},), z.cctx)
        z.cctx = C_NULL
    end
end

"Feeds `n` bytes at `p` to the compressor (`mode` continue or end) and writes what comes out; for `end`, until done."
function zstd_feed!(z::ZstdWriter, p::Ptr{UInt8}, n::Integer, mode::Cint)
    z.cctx == C_NULL && error("zstd: the writer is closed")
    inb = Ref(ZBuffer(Ptr{Cvoid}(p), Csize_t(n), Csize_t(0)))
    while true
        outb = Ref(ZBuffer(Ptr{Cvoid}(pointer(z.out)), Csize_t(length(z.out)), Csize_t(0)))
        rem = GC.@preserve z ccall((:ZSTD_compressStream2, libzstd), Csize_t,
                                   (Ptr{Cvoid}, Ptr{ZBuffer}, Ptr{ZBuffer}, Cint), z.cctx, outb, inb, mode)
        zstd_check(rem, "compression")
        outb[].pos > 0 && unsafe_write(z.io, pointer(z.out), outb[].pos)
        done = mode == ZSTD_E_END ? rem == 0 : inb[].pos == inb[].size
        done && return nothing
    end
end

Base.unsafe_write(z::ZstdWriter, p::Ptr{UInt8}, n::UInt) = (zstd_feed!(z, p, n, ZSTD_E_CONTINUE); Int(n))
Base.write(z::ZstdWriter, b::UInt8) = (r = Ref(b); GC.@preserve r unsafe_write(z, Base.unsafe_convert(Ptr{UInt8}, r), UInt(1)); 1)
Base.isopen(z::ZstdWriter) = z.cctx != C_NULL

function Base.close(z::ZstdWriter)
    z.cctx == C_NULL && return nothing
    try
        zstd_feed!(z, Ptr{UInt8}(C_NULL), 0, ZSTD_E_END)
    finally
        zstd_free!(z)
        close(z.io)
    end
    nothing
end

"""
An `IO` that decompresses the zstd frames read from `io` (one or several, one after the other).
"""
mutable struct ZstdReader <: IO
    dctx::Ptr{Cvoid}
    io::IO
    inb::Vector{UInt8}
    inpos::Int                                # bytes of `inb` consumed
    inlen::Int                                # bytes of `inb` filled
    out::Vector{UInt8}
    outpos::Int                               # bytes of `out` given out
    outlen::Int                               # bytes of `out` filled
    infram::Bool                              # inside a frame that has not ended
end

function ZstdReader(io::IO)
    dctx = ccall((:ZSTD_createDCtx, libzstd), Ptr{Cvoid}, ())
    dctx == C_NULL && error("zstd: cannot create a decompression context")
    nin = ccall((:ZSTD_DStreamInSize, libzstd), Csize_t, ())
    nout = ccall((:ZSTD_DStreamOutSize, libzstd), Csize_t, ())
    z = ZstdReader(dctx, io, Vector{UInt8}(undef, nin), 0, 0, Vector{UInt8}(undef, nout), 0, 0, false)
    finalizer(zstd_free!, z)
    z
end

function zstd_free!(z::ZstdReader)
    if z.dctx != C_NULL
        ccall((:ZSTD_freeDCtx, libzstd), Csize_t, (Ptr{Cvoid},), z.dctx)
        z.dctx = C_NULL
    end
end

"Decompresses until `out` has something, or the input ends; whether there is something."
function zstd_fill!(z::ZstdReader)
    z.dctx == C_NULL && error("zstd: the reader is closed")
    while z.outpos >= z.outlen
        if z.inpos >= z.inlen
            z.inlen = readbytes!(z.io, z.inb, length(z.inb))
            z.inpos = 0
            z.inlen == 0 && !z.infram && return false       # the input ended between frames
        end
        inb = Ref(ZBuffer(Ptr{Cvoid}(pointer(z.inb)), Csize_t(z.inlen), Csize_t(z.inpos)))
        outb = Ref(ZBuffer(Ptr{Cvoid}(pointer(z.out)), Csize_t(length(z.out)), Csize_t(0)))
        rem = GC.@preserve z ccall((:ZSTD_decompressStream, libzstd), Csize_t,
                                   (Ptr{Cvoid}, Ptr{ZBuffer}, Ptr{ZBuffer}), z.dctx, outb, inb)
        zstd_check(rem, "decompression")
        z.inpos = Int(inb[].pos)
        z.outpos, z.outlen = 0, Int(outb[].pos)
        z.infram = rem != 0
        # no input left, nothing came out, and the frame has not ended: the stream is cut
        z.outlen == 0 && z.inlen == 0 && z.infram && error("zstd: the stream ends in the middle of a frame")
    end
    true
end

Base.eof(z::ZstdReader) = !zstd_fill!(z)
Base.isopen(z::ZstdReader) = z.dctx != C_NULL
Base.bytesavailable(z::ZstdReader) = z.outlen - z.outpos

function Base.read(z::ZstdReader, ::Type{UInt8})
    zstd_fill!(z) || throw(EOFError())
    z.outpos += 1
    z.out[z.outpos]
end

function Base.readbytes!(z::ZstdReader, b::AbstractVector{UInt8}, nb::Integer=length(b))
    n = 0
    while n < nb && zstd_fill!(z)
        k = min(nb - n, z.outlen - z.outpos)
        n + k > length(b) && resize!(b, n + k)
        copyto!(b, n + 1, z.out, z.outpos + 1, k)
        z.outpos += k
        n += k
    end
    n
end

function Base.unsafe_read(z::ZstdReader, p::Ptr{UInt8}, nb::UInt)
    n = 0
    while n < nb
        zstd_fill!(z) || throw(EOFError())
        k = min(Int(nb) - n, z.outlen - z.outpos)
        GC.@preserve z unsafe_copyto!(p + n, pointer(z.out, z.outpos + 1), k)
        z.outpos += k
        n += k
    end
    nothing
end

function Base.close(z::ZstdReader)
    zstd_free!(z)
    close(z.io)
    nothing
end

"Skips `n` bytes of the decompressed stream (what a tar reader does over the contents it does not want)."
function Base.skip(z::ZstdReader, n::Integer)
    left = Int(n)
    while left > 0
        zstd_fill!(z) || throw(EOFError())
        k = min(left, z.outlen - z.outpos)
        z.outpos += k
        left -= k
    end
    z
end
