// App adapter. The manifest supplies both bounds. Never expand into an unbounded file.
#include <zlib.h>
static inline int bighelp_gunzip(const unsigned char *source, unsigned size,
                                 unsigned char *output, unsigned capacity) {
    z_stream stream = {0};
    stream.next_in = (Bytef *)source;
    stream.avail_in = size;
    stream.next_out = output;
    stream.avail_out = capacity;
    if (inflateInit2(&stream, 16 + MAX_WBITS) != Z_OK) return 0;
    int status = inflate(&stream, Z_FINISH);
    inflateEnd(&stream);
    return status == Z_STREAM_END && stream.total_out == capacity && stream.avail_in == 0;
}
