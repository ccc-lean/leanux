/* leanux_web_shim.c — web 層 C shim（v0.9）：zlib gzip 壓縮。
   符號前綴 leanux_web_，連結需 -lz。 */
#include <lean/lean.h>
#include <zlib.h>
#include <stdlib.h>
#include <string.h>

/* gzip 壓縮（windowBits 31 = gzip 格式）。失敗回空 ByteArray。 */
lean_obj_res leanux_web_gzip(lean_obj_arg data, lean_obj_arg io_) {
    (void)io_;
    size_t in_len = lean_sarray_size(data);
    const unsigned char *in = lean_sarray_cptr(data);
    uLong bound = compressBound((uLong)in_len) + 64;
    unsigned char *out = (unsigned char *)malloc(bound);
    if (!out) {
        lean_dec(data);
        return lean_io_result_mk_ok(lean_alloc_sarray(1, 0, 0));
    }
    z_stream zs;
    memset(&zs, 0, sizeof(zs));
    zs.next_in = (Bytef *)in;
    zs.avail_in = (uInt)in_len;
    zs.next_out = out;
    zs.avail_out = (uInt)bound;
    size_t out_len = 0;
    if (deflateInit2(&zs, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 31, 8,
                     Z_DEFAULT_STRATEGY) == Z_OK) {
        if (deflate(&zs, Z_FINISH) == Z_STREAM_END)
            out_len = zs.total_out;
        deflateEnd(&zs);
    }
    lean_obj_res res = lean_alloc_sarray(1, out_len, out_len);
    if (out_len) memcpy(lean_sarray_cptr(res), out, out_len);
    free(out);
    lean_dec(data);
    return lean_io_result_mk_ok(res);
}
