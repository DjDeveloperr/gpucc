#include <gtest/gtest.h>
#include "util/u_queue.h"

#include <atomic>
#include <vector>

namespace {
struct Counts {
    std::atomic<unsigned> completed{0}, released{0}, errors{0};
};

void execute(void *job, void *context, int worker) {
    auto &counts = *static_cast<Counts *>(context);
    if (worker < 0 || worker >= 3 || ++*static_cast<std::atomic<unsigned> *>(job) != 1)
        ++counts.errors;
    ++counts.completed;
}

void cleanup(void *job, void *context, int worker) {
    auto &counts = *static_cast<Counts *>(context);
    if (worker < 0 || worker >= 3 || ++*static_cast<std::atomic<unsigned> *>(job) != 2)
        ++counts.errors;
    ++counts.released;
}

TEST(GpuccMesaQueue, ExecuteAndReleaseExactlyOnce) {
    Counts counts;
    util_queue queue{};
    std::vector<std::atomic<unsigned>> jobs(4096);
    ASSERT_TRUE(util_queue_init(&queue, "verify", 16, 3, 0, &counts));
    for (auto &job : jobs)
        util_queue_add_job(&queue, &job, nullptr, execute, cleanup, sizeof job);
    util_queue_finish(&queue);
    util_queue_destroy(&queue);
    EXPECT_EQ(counts.completed.load(), jobs.size());
    EXPECT_EQ(counts.released.load(), jobs.size());
    EXPECT_EQ(counts.errors.load(), 0u);
    for (auto &job : jobs)
        ASSERT_EQ(job.load(), 2u);
}
} // namespace
