struct pair { long a; int b; };
extern int verify(int *, struct pair *, unsigned char *, unsigned char *, int);

int work(int n) {
    int errors = 0;
    for (int i = 0; i < 5; i++) {
        int x;
        struct pair p;
        unsigned char buf[49];
        unsigned char vla[n];
        errors += verify(&x, &p, buf, vla, n);
    }
    return errors;
}
