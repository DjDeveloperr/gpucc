typedef unsigned long Ticket;
struct Options { int priority; };
extern "C" int dispatch(Ticket *__restrict result, const struct Options *options,
                        void *(*action)(void *), void *__restrict data)
    noexcept __attribute__((__nonnull__(1,3)));

inline __attribute__((always_inline)) int submit(Ticket *out, void *(*work)(void *), void *input) {
    return dispatch(out, __null, work, input);
}

extern "C" int schedule_task(Ticket *slot, void *(*task)(void *), void *payload) {
    return submit(slot, task, payload);
}
extern "C" int schedule_more(Ticket *where, void *(*run)(void *), void *state) {
    return submit(where, run, state);
}
