typedef struct { int a; int b; int c; } State;
namespace cursors {
    typedef long Delta;
    template<class S> class Cursor {
        Delta at;
        S mark;
    public:
        Cursor(Delta origin) : at(origin), mark() {}
        Cursor() : at(0), mark() {}
        Cursor(const Cursor&) = default;
        ~Cursor() = default;
        Cursor& operator=(const Cursor&) = default;
        S stamp() const { return mark; }
        void stamp(S value) { mark = value; }
        operator Delta() const { return at; }
        Delta operator-(const Cursor& other) const { return at - other.at; }
        Cursor operator+(Delta step) const { Cursor copy(*this); copy += step; return copy; }
        Cursor operator-(Delta step) const { Cursor copy(*this); copy -= step; return copy; }
        Cursor& operator-=(Delta amount) { at -= amount; return *this; }
        Cursor& operator+=(Delta amount) { at += amount; return *this; }
    };
    template<class K> inline bool operator==(const Cursor<K>& left, const Cursor<K>& right) {
        return Delta(left) == Delta(right);
    }
    template<class K> inline bool operator!=(const Cursor<K>& left, const Cursor<K>& right) {
        return Delta(left) != Delta(right);
    }
    typedef Cursor<int> Position;
    typedef Cursor<int> Same;
    typedef Cursor<unsigned> Foreign;
    typedef Cursor<State> Saved;
}

extern "C" unsigned long width() { return sizeof(cursors::Saved); }
extern "C" unsigned long alignment() { return alignof(cursors::Same); }
extern "C" long origin() { cursors::Position p{}; return cursors::Delta(p); }
extern "C" int initial(long x) { cursors::Position p(x); return p.stamp(); }
extern "C" int retain(long x, int n) {
    cursors::Position p{};
    p.stamp(n);
    p += x;
    return p.stamp();
}
extern "C" long advance(long x, long y) { cursors::Saved p(x); p += y; return cursors::Delta(p); }
extern "C" long retreat(long x, long y) { cursors::Saved p(x); p -= y; return cursors::Delta(p); }
extern "C" long add(long x, long y) { cursors::Position p(x); return cursors::Delta(p + y); }
extern "C" long sub(long x, long y) { cursors::Position p(x); return cursors::Delta(p - y); }
extern "C" long gap(long x, long y) { cursors::Position p(x); cursors::Same q(y); return p - q; }
extern "C" bool equal(long x, long y) { cursors::Position p(x); cursors::Same q(y); return p == q; }
extern "C" bool different(long x, long y) { cursors::Position p(x); cursors::Same q(y); return p != q; }
