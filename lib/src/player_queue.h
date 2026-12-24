// Serial command queue per player. Independent of mdk (see test/native).
//
// This header is public in the Apple targets (umbrella header), so everything is
// hidden from C/ObjC consumers.
#pragma once
#ifdef __cplusplus
#include <condition_variable>
#include <deque>
#include <functional>
#include <memory>
#include <mutex>
#include <stdint.h>
#include <thread>
#include <unordered_map>
#include <utility>

namespace fvp {

// Commands of one key run in FIFO order on a worker thread owned by that key, so
// the caller never waits for them and different keys never block each other.
// Workers are detached and share ownership of the state: nothing is ever joined.
class PlayerQueues final {
public:
    using Task = std::function<void()>;

    // Accept commands for [key]. A closed queue of a previous owner of the same
    // key is replaced.
    void open(int64_t key) {
        const std::lock_guard<std::mutex> registryLock(registry_->mtx);
        auto& queue = registry_->queues[key];
        if (queue) {
            const std::lock_guard<std::mutex> lock(queue->mtx);
            if (!queue->closed)
                return;
        }
        queue = std::make_shared<Queue>();
    }

    // [done] is always called: after [run], or right away, without running
    // [run], if [key] is not open or already got its final command.
    void post(int64_t key, Task run, Task done) {
        submit(key, {std::move(run), std::move(done), false});
    }

    // The last command of [key]: its entry is removed just before [run], so
    // that a new owner of the same key never meets this queue.
    void postFinal(int64_t key, Task run, Task done) {
        submit(key, {std::move(run), std::move(done), true});
    }

    size_t size() const {
        const std::lock_guard<std::mutex> lock(registry_->mtx);
        return registry_->queues.size();
    }

private:
    struct Command {
        Task run;
        Task done;
        bool final;
    };

    struct Queue {
        std::mutex mtx;
        std::condition_variable cv;
        std::deque<Command> commands;
        bool closed = false;
        bool started = false;
    };

    struct Registry {
        std::mutex mtx;
        std::unordered_map<int64_t, std::shared_ptr<Queue>> queues;
    };

    void submit(int64_t key, Command command) {
        {
            const std::lock_guard<std::mutex> registryLock(registry_->mtx);
            const auto it = registry_->queues.find(key);
            if (it != registry_->queues.end()) {
                const auto queue = it->second;
                const std::lock_guard<std::mutex> lock(queue->mtx);
                if (!queue->closed) {
                    queue->closed = command.final;
                    queue->commands.push_back(std::move(command));
                    if (!queue->started) {
                        queue->started = true;
                        std::thread(&PlayerQueues::work, registry_, queue, key).detach();
                    }
                    queue->cv.notify_one();
                    return;
                }
            }
        }
        if (command.done)
            command.done();
    }

    static void work(std::shared_ptr<Registry> registry, std::shared_ptr<Queue> queue, int64_t key) {
        for (;;) {
            Command command;
            {
                std::unique_lock<std::mutex> lock(queue->mtx);
                queue->cv.wait(lock, [&] { return !queue->commands.empty(); });
                command = std::move(queue->commands.front());
                queue->commands.pop_front();
            }
            if (command.final) {
                const std::lock_guard<std::mutex> lock(registry->mtx);
                const auto it = registry->queues.find(key);
                if (it != registry->queues.end() && it->second == queue)
                    registry->queues.erase(it);
            }
            if (command.run)
                command.run();
            if (command.done)
                command.done();
            if (command.final)
                return;
        }
    }

    const std::shared_ptr<Registry> registry_ = std::make_shared<Registry>();
};

} // namespace fvp
#endif // __cplusplus
