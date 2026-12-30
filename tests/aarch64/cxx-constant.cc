namespace config {
template<class Number, Number N>
struct Setting {
    using scalar = Number;
    static constexpr Number stored = N;
    using self = Setting<Number, N>;
    constexpr operator scalar() const noexcept { return stored; }
    constexpr scalar operator()() const noexcept { return stored; }
};
template<bool On> using Flag = Setting<bool, On>;
using Active = Flag<true>;
using Inactive = Flag<false>;
template<bool Selected> using Switch = Flag<Selected>;
}

template<unsigned Size> using Capacity = config::Setting<unsigned int, Size>;
using Limit = Capacity<0xffffffffu>;
static_assert(config::Active::stored);
static_assert(!config::Inactive{}());
static_assert(config::Switch<true>{});
static_assert(Limit::stored == 0xffffffffu);
static_assert(config::Setting<int, 123>{}() == 123);

extern "C" bool enabled() { return config::Active{}; }
extern "C" bool disabled() { return config::Switch<false>::stored; }
extern "C" unsigned capacity() { return Limit{}(); }
extern "C" int stride() { return config::Setting<int, 37>::stored; }
