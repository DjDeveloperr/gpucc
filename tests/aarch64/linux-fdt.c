// Freestanding differential test for the Linux flattened device tree library.
typedef unsigned long size;
typedef unsigned char u8;
#define PAIR(type,name,args) extern type fdt_##name args, ref_fdt_##name args
PAIR(int,create_empty_tree,(void *,int));
PAIR(int,check_header,(const void *));
PAIR(int,add_subnode,(void *,int,const char *));
PAIR(int,path_offset,(const void *,const char *));
PAIR(int,setprop_namelen,(void *,int,const char *,int,const void *,int));
PAIR(int,setprop_inplace,(void *,int,const char *,const void *,int));
PAIR(int,address_cells,(const void *,int));
PAIR(int,del_node,(void *,int));
PAIR(int,pack,(void *));
extern const char *fdt_strerror(int), *ref_fdt_strerror(int);
extern const void *fdt_getprop(const void *,int,const char *,int *);
extern const void *ref_fdt_getprop(const void *,int,const char *,int *);

void *memcpy(void *d,const void *s,size n) {
    for (size i=0;i<n;i++) ((u8*)d)[i]=((const u8*)s)[i];
    return d;
}
void *memmove(void *d,const void *s,size n) {
    if ((size)d<=(size)s) return memcpy(d,s,n);
    while (n) { --n; ((u8*)d)[n]=((const u8*)s)[n]; }
    return d;
}
void *memset(void *d,int c,size n) {
    for (size i=0;i<n;i++) ((u8*)d)[i]=c;
    return d;
}
int memcmp(const void *a,const void *b,size n) {
    for (size i=0;i<n;i++) {
        int d=((const u8*)a)[i]-((const u8*)b)[i];
        if (d) return d;
    }
    return 0;
}
int bcmp(const void *a,const void *b,size n) { return memcmp(a,b,n); }
void *memchr(const void *s,int c,size n) {
    for (size i=0;i<n;i++) if (((const u8*)s)[i]==(u8)c) return (u8*)s+i;
    return 0;
}
size strnlen(const char *s,size n) {
    size i=0;
    while (i<n && s[i]) ++i;
    return i;
}
size strlen(const char *s) { return strnlen(s,~0ul); }
char *strrchr(const char *s,int c) {
    char *r=0;
    do { if (*s==(char)c) r=(char*)s; } while (*s++);
    return r;
}

static u8 ref[2048] __attribute__((aligned(8)));
static u8 gpu[2048] __attribute__((aligned(8)));
#define CHECK(name,...) do { \
    int a=ref_fdt_##name(ref, ##__VA_ARGS__); \
    int b=fdt_##name(gpu, ##__VA_ARGS__); \
    if (a || b || memcmp(ref,gpu,sizeof ref)) return #name; \
} while (0)
const char *compare(void) {
    for (int len=1;len<=128;len++) {
        u8 data[128],cells[]={0,0,0,1};
        for (int i=0;i<len;i++) data[i]=i*37+len;
        memset(ref,0,sizeof ref);
        memset(gpu,0,sizeof gpu);
        CHECK(create_empty_tree,sizeof ref);
        CHECK(check_header);
        int node=ref_fdt_add_subnode(ref,0,"bus@1");
        if (node<=0 || node!=fdt_add_subnode(gpu,0,"bus@1") ||
            node!=ref_fdt_path_offset(ref,"/bus@1") || node!=fdt_path_offset(gpu,"/bus@1"))
            return "node lookup";
        CHECK(setprop_namelen,node,"#address-cells",14,cells,4);
        if (ref_fdt_address_cells(ref,node)!=1 || fdt_address_cells(gpu,node)!=1)
            return "address cells";
        CHECK(setprop_namelen,node,"test",4,data,len);
        data[len-1]^=0x55;
        CHECK(setprop_inplace,node,"test",data,len);
        int ar=-1,ag=-1;
        const void *pr=ref_fdt_getprop(ref,node,"test",&ar);
        const void *pg=fdt_getprop(gpu,node,"test",&ag);
        if (!pr || !pg || ar!=len || ag!=len || memcmp(pr,data,len) || memcmp(pg,data,len))
            return "property bytes";
        if (len&1) CHECK(del_node,node);
        CHECK(pack);
        CHECK(check_header);
        ref[0]=gpu[0]=0;
        int err=ref_fdt_check_header(ref);
        if (err>=0 || err!=fdt_check_header(gpu)) return "bad magic";
        const char *msg=ref_fdt_strerror(err), *other=fdt_strerror(err);
        if (!msg || !other || memcmp(msg,other,strlen(msg)+1)) return "error string";
    }
    return 0;
}
