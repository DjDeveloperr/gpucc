typedef unsigned long size;
typedef unsigned char u8;
typedef struct {
    const u8 *in;
    size avail_in, total_in;
    u8 *out;
    size avail_out, total_out;
    char *msg;
    void *state, *workspace;
    int data_type;
    size adler, reserved;
} stream;
#define PAIR(name, args) extern int zlib_##name args, ref_zlib_##name args
PAIR(deflate_workspacesize,(int,int));
PAIR(inflate_workspacesize,(void));
PAIR(deflateInit2,(stream *,int,int,int,int,int));
PAIR(inflateInit2,(stream *,int));
PAIR(deflate,(stream *,int));
PAIR(inflate,(stream *,int));
PAIR(deflateEnd,(stream *));
PAIR(inflateEnd,(stream *));

void *memcpy(void *dst, const void *src, size len) {
    for (size i=0;i<len;i++) ((u8*)dst)[i]=((const u8*)src)[i];
    return dst;
}
void *memset(void *dst,int v,size len) {
    for (size i=0;i<len;i++) ((u8*)dst)[i]=v;
    return dst;
}
static size work[2][65536];
static u8 data[4100], tmp[2][8192], output[2][8192];
const char *compare(void) {
    int ds=zlib_deflate_workspacesize(15,8), is=zlib_inflate_workspacesize();
    if (ds!=ref_zlib_deflate_workspacesize(15,8) || ds<1 || ds>sizeof work[0]) return "deflate size";
    if (is!=ref_zlib_inflate_workspacesize() || is<1 || is>sizeof work[0]) return "inflate size";
    unsigned state=1;
    for (unsigned i=0;i<sizeof data;i++) {
        state=1664525*state+1013904223;
        data[i]=i<2048?(i%23):(state>>24);
    }
    const unsigned lengths[]={0,1,17,512,2048,4096};
    for (int level=0;level<=9;level+=3) for (int k=0;k<6;k++) {
        unsigned len=lengths[k];
        stream a={.workspace=work[0]},b={.workspace=work[1]};
        if (ref_zlib_deflateInit2(&a,level,8,15,8,0)) return "reference init";
        if (zlib_deflateInit2(&b,level,8,15,8,0)) return "gpu init";
        a.in=b.in=data;
        a.avail_in=b.avail_in=len;
        a.out=tmp[0];b.out=tmp[1];
        a.avail_out=b.avail_out=sizeof tmp[0];
        if (ref_zlib_deflate(&a,5)!=1) return "reference deflate";
        if (zlib_deflate(&b,5)!=1) return "gpu deflate";
        size n=a.total_out;
        if (n!=b.total_out || n>sizeof tmp[0] || a.adler!=b.adler) return "deflate counts";
        for (unsigned i=0;i<n;i++) if (tmp[0][i]!=tmp[1][i]) return "deflate bytes";
        if (ref_zlib_deflateEnd(&a) || zlib_deflateEnd(&b)) return "deflate end";
        a=(stream){.workspace=work[0]}; b=(stream){.workspace=work[1]};
        if (ref_zlib_inflateInit2(&a,15) || zlib_inflateInit2(&b,15)) return "inflate init";
        a.in=tmp[0];b.in=tmp[1];
        a.avail_in=b.avail_in=n;
        a.out=output[0];b.out=output[1];
        a.avail_out=b.avail_out=sizeof output[0];
        if (ref_zlib_inflate(&a,5)!=1) return "reference inflate";
        if (zlib_inflate(&b,5)!=1) return "gpu inflate";
        if (a.total_out!=len || b.total_out!=len || a.adler!=b.adler) return "inflate counts";
        for (unsigned i=0;i<len;i++) if (data[i]!=output[0][i] || data[i]!=output[1][i]) return "inflate bytes";
        if (ref_zlib_inflateEnd(&a) || zlib_inflateEnd(&b)) return "inflate end";
    }
    return 0;
}
