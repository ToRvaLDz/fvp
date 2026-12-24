// Standalone test of lib/src/player_queue.h (no mdk, no Flutter).
// Run from anywhere: sh test/native/run.sh
#include "../../lib/src/player_queue.h"

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <future>
#include <string>
#include <vector>

#define CHECK(cond) \
    do { \
        if (!(cond)) { \
            std::fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #cond); \
            std::exit(1); \
        } \
    } while (0)

using namespace std::chrono_literals;
using fvp::PlayerQueues;

// A command that blocks its worker until the test opens the gate.
struct Gate {
    std::promise<void> promise;
    std::shared_future<void> future = promise.get_future().share();
    PlayerQueues::Task wait() {
        return [f = future] { f.wait(); };
    }
    void open() { promise.set_value(); }
};

struct Log {
    std::mutex mtx;
    std::vector<std::string> entries;
    PlayerQueues::Task add(std::string entry) {
        return [this, entry] {
            const std::lock_guard<std::mutex> lock(mtx);
            entries.push_back(entry);
        };
    }
    std::vector<std::string> get() {
        const std::lock_guard<std::mutex> lock(mtx);
        return entries;
    }
};

static PlayerQueues::Task signal(std::promise<void>& promise) {
    return [&promise] { promise.set_value(); };
}

static bool ready(std::future<void>& future) {
    return future.wait_for(5s) == std::future_status::ready;
}

static void enqueueDoesNotWaitAndKeepsOrder() {
    PlayerQueues queues;
    Log log;
    Gate gate;
    std::promise<void> last;
    auto lastDone = last.get_future();
    queues.open(1);
    queues.post(1, gate.wait(), log.add("done1"));
    // Returns although the first command is still running.
    queues.post(1, log.add("run2"), log.add("done2"));
    queues.post(1, log.add("run3"), signal(last));
    CHECK(log.get().empty());
    gate.open();
    CHECK(ready(lastDone));
    CHECK((log.get() == std::vector<std::string>{"done1", "run2", "done2", "run3"}));
}

static void finalIsLastAndLaterCommandsAreDropped() {
    PlayerQueues queues;
    Log log;
    Gate gate;
    std::promise<void> deleted;
    auto deletedDone = deleted.get_future();
    queues.open(1);
    queues.post(1, gate.wait(), nullptr);
    queues.post(1, log.add("pause"), nullptr);
    queues.postFinal(1, log.add("delete"), signal(deleted));
    // Dropped: completed at once, never run.
    queues.post(1, log.add("late"), log.add("lateDone"));
    queues.postFinal(1, log.add("secondDelete"), log.add("secondDeleteDone"));
    CHECK((log.get() == std::vector<std::string>{"lateDone", "secondDeleteDone"}));
    gate.open();
    CHECK(ready(deletedDone));
    CHECK((log.get() == std::vector<std::string>{"lateDone", "secondDeleteDone", "pause", "delete"}));
    CHECK(queues.size() == 0);
    queues.post(1, log.add("afterRemoval"), log.add("afterRemovalDone"));
    CHECK(log.get().back() == "afterRemovalDone");
}

static void unknownKeyIsDropped() {
    PlayerQueues queues;
    Log log;
    queues.post(7, log.add("run"), log.add("done"));
    CHECK((log.get() == std::vector<std::string>{"done"}));
    CHECK(queues.size() == 0);
}

static void playersAreIndependent() {
    PlayerQueues queues;
    Gate gate;
    std::promise<void> other, first;
    auto otherDone = other.get_future();
    auto firstDone = first.get_future();
    queues.open(1);
    queues.open(2);
    queues.post(1, gate.wait(), signal(first));
    queues.post(2, nullptr, signal(other));
    CHECK(ready(otherDone));
    CHECK(firstDone.wait_for(0s) != std::future_status::ready);
    gate.open();
    CHECK(ready(firstDone));
}

// The address of a deleted player can be reused by a new one at once.
static void sameKeyCanBeReopenedWhileDeleting() {
    PlayerQueues queues;
    Gate gate;
    std::promise<void> deleted, played;
    auto deletedDone = deleted.get_future();
    auto playedDone = played.get_future();
    Log log;
    queues.open(1);
    queues.postFinal(1, gate.wait(), signal(deleted));
    queues.open(1);
    queues.post(1, log.add("play"), signal(played));
    CHECK(ready(playedDone));
    gate.open();
    CHECK(ready(deletedDone));
    CHECK((log.get() == std::vector<std::string>{"play"}));
    CHECK(queues.size() == 1);
}

static void manyPlayersStress() {
    PlayerQueues queues;
    std::atomic<int> completed{0};
    constexpr int rounds = 200;
    for (int i = 0; i < rounds; ++i) {
        const auto key = i % 4;
        queues.open(key);
        for (int c = 0; c < 5; ++c)
            queues.post(key, [] {}, [&] { ++completed; });
        queues.postFinal(key, [] {}, [&] { ++completed; });
    }
    for (int i = 0; i < 5000 && completed < rounds * 6; ++i)
        std::this_thread::sleep_for(1ms);
    CHECK(completed == rounds * 6);
}

int main() {
    enqueueDoesNotWaitAndKeepsOrder();
    finalIsLastAndLaterCommandsAreDropped();
    unknownKeyIsDropped();
    playersAreIndependent();
    sameKeyCanBeReopenedWhileDeleting();
    manyPlayersStress();
    // Let the detached workers leave before the process ends.
    std::this_thread::sleep_for(100ms);
    std::puts("player_queue: OK");
    return 0;
}
