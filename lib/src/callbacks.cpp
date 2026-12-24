// Copyright 2022-2026 Wang Bin. All rights reserved.
// AI participated
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

#include "mdk/Player.h"
#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <memory>
#include <mutex>
#include <unordered_map>
#include <vector>
#include <iostream>
#include <thread>
#include "dart_api_types.h"
#include "callbacks.h"
#include "player_queue.h"
#if __has_include("version.h")
#include "version.h"
#endif

using namespace std;

class Player final: public mdk::Player
{
public:
    struct CallbackState {
        mutex mtx;
        condition_variable cv;
        bool closing = false;
        int active = 0;
    };

    class CallbackGuard final {
    public:
        CallbackGuard(const weak_ptr<Player>& wp, const shared_ptr<CallbackState>& state)
            : state_(state)
        {
            {
                const scoped_lock lock(state_->mtx);
                if (state_->closing)
                    return;
                ++state_->active;
                active_ = true;
            }
            player_ = wp.lock();
            if (!player_)
                finish();
        }

        CallbackGuard(const CallbackGuard&) = delete;
        CallbackGuard& operator=(const CallbackGuard&) = delete;

        ~CallbackGuard() { finish(); }

        explicit operator bool() const { return bool(player_); }
        Player* get() const { return player_.get(); }

    private:
        void finish() {
            if (!active_)
                return;
            player_.reset(); // release the wrapper before shutdown observes zero active callbacks
            const scoped_lock lock(state_->mtx);
            if (--state_->active == 0)
                state_->cv.notify_all();
            active_ = false;
        }

        shared_ptr<CallbackState> state_;
        shared_ptr<Player> player_;
        bool active_ = false;
    };

    Player(int64_t handle)
        : mdk::Player(reinterpret_cast<mdkPlayerAPI*>(handle))
    {
    }

    void stopCallbacks() {
        const auto state = callbackState;
        // Close admission before draining so no new callback can retain this non-owning Player wrapper.
        {
            const scoped_lock lock(state->mtx);
            state->closing = true;
        }
        for (auto& value : reply)
            value.store(false, memory_order::release);
        callbackTypes.store(0, memory_order::release);
        for (int i = 0; i < (int)CallbackType::Count; ++i) {
            const scoped_lock lock(mtx[i]);
            data[i] = {};
            dataReady[i] = true;
            cv[i].notify_all();
        }
        unique_lock lock(state->mtx);
        state->cv.wait(lock, [&]{ return state->active == 0; });
    }

    shared_ptr<CallbackState> callbackState = make_shared<CallbackState>();
    atomic<int> callbackTypes = 0;
    atomic<bool> reply[int(CallbackType::Count)]{};
    bool dataReady[int(CallbackType::Count)] = {};
    CallbackReply data[int(CallbackType::Count)];
    mutex mtx[int(CallbackType::Count)];
    condition_variable cv[int(CallbackType::Count)];

    mdk::State oldState = mdk::State::Stopped;
};

static unordered_map<int64_t, shared_ptr<Player>> players;

// global callbacks
static atomic<int> gCallbackTypes = 0;

#ifdef _WIN32
// The Windows plugin is destroyed before FlutterEngineShutdown. Close
// admission and drain posts from MDK threads before the last engine stops.
static mutex dartPostMutex;
static condition_variable dartPostCv;
static mutex pluginLifecycleMutex;
static bool dartPostEnabled = false;
static uint64_t dartPostGeneration = 0;
static int activeDartPosts = 0;
static int activeWindowsPlugins = 0;

static uint64_t currentDartPostGeneration()
{
    const scoped_lock lock(dartPostMutex);
    return dartPostGeneration;
}

static bool postToDart(Dart_PostCObject post, Dart_Port port,
                       Dart_CObject* message, uint64_t generation)
{
    {
        const scoped_lock lock(dartPostMutex);
        if (!dartPostEnabled || generation != dartPostGeneration)
            return false;
        ++activeDartPosts;
    }
    const bool posted = post(port, message);
    {
        const scoped_lock lock(dartPostMutex);
        if (--activeDartPosts == 0)
            dartPostCv.notify_all();
    }
    return posted;
}
#else
static uint64_t currentDartPostGeneration() { return 0; }

static bool postToDart(Dart_PostCObject post, Dart_Port port,
                       Dart_CObject* message, uint64_t)
{
    return post(port, message);
}
#endif

FVP_EXPORT
#if (__clang__ + 0)
__attribute__((disable_tail_calls))
//[[clang::disable_tail_calls]] // msvc: C5030 + C2220. clang 15: can not mix gnu and c++ attributes
#endif
void MdkSetKey(const char* key)
{
    if (!key)
        return;
    mdk::SetGlobalOption("MDK_KEY", key);
}

FVP_EXPORT void MdkCallbacksRegisterPort(int64_t handle, void* post_c_object, int64_t send_port)
{
    const auto postCObject = reinterpret_cast<bool(*)(Dart_Port, Dart_CObject*)>(post_c_object);
    const auto postGeneration = currentDartPostGeneration();
    if (!handle) { // global callbacks
        mdk::setLogHandler([=](mdk::LogLevel level, const char* logMsg){
            const auto type = int(CallbackType::Log);
            if (!(gCallbackTypes & (1 << type)))
                return;
            Dart_CObject t{
                .type = Dart_CObject_kInt64,
                .value = {
                    .as_int64 = type,
                }
            };
            Dart_CObject lv{
                .type = Dart_CObject_kInt64,
                .value = {
                    .as_int64 = (int64_t)level,
                }
            };
            Dart_CObject txt{
                .type = Dart_CObject_kString,
                .value = {
                    .as_string = logMsg,
                }
            };
            Dart_CObject* arr[] = { &t, &lv, &txt };
            Dart_CObject msg {
                .type = Dart_CObject_kArray,
                .value = {
                    .as_array = {
                        .length = std::size(arr),
                        .values = arr,
                    },
                },
            };
            if (!postToDart(postCObject, send_port, &msg, postGeneration)) {
                cout << __func__ << "postCObject error" << endl; // clog: dead log. why post error?
                return;
            }
        });
#ifdef FVP_VERSION
        clog << "fvp plugin version: " FVP_VERSION << endl;
#endif
        return;
    }
    auto player = make_shared<Player>(handle);
    players[handle] = player;
    const auto tid = this_thread::get_id();

    auto wp = weak_ptr<Player>(player);
    const auto callbackState = player->callbackState;
    player->onEvent([=](const mdk::MediaEvent& e){
        Player::CallbackGuard callback(wp, callbackState);
        if (!callback)
            return false;
        auto p = callback.get();
        const auto type = int(CallbackType::Event);
        if (!(p->callbackTypes.load(memory_order::acquire) & (1 << type)))
            return false;
        Dart_CObject t{
            .type = Dart_CObject_kInt64,
            .value = {
                .as_int64 = type,
            }
        };
        Dart_CObject err{
            .type = Dart_CObject_kInt64,
            .value = {
                .as_int64 = (int64_t)e.error,
            }
        };
        Dart_CObject cat{
            .type = Dart_CObject_kString,
            .value = {
                .as_string = e.category.data(),
            }
        };
        Dart_CObject detail{
            .type = Dart_CObject_kString,
            .value = {
                .as_string = e.detail.data(),
            }
        };
        Dart_CObject* arr[] = { &t, &err, &cat, &detail };
        Dart_CObject msg {
            .type = Dart_CObject_kArray,
            .value = {
                .as_array = {
                    .length = std::size(arr),
                    .values = arr,
                },
            },
        };
        if (!postToDart(postCObject, send_port, &msg, postGeneration)) {
            clog << __func__ << __LINE__ << " postCObject error" << endl;
            return false;
        }
        return false;
    });

    player->onStateChanged([=](mdk::State s){
        Player::CallbackGuard callback(wp, callbackState);
        if (!callback)
            return;
        auto p = callback.get();
        const auto type = int(CallbackType::State);
        const auto oldValue = p->oldState;
        p->oldState = s;
        if (!(p->callbackTypes.load(memory_order::acquire) & (1 << type)))
            return;

        unique_lock lock(p->mtx[type]);
        p->dataReady[type] = false;

        Dart_CObject t{
            .type = Dart_CObject_kInt64,
            .value = {
                .as_int64 = type,
            }
        };
        Dart_CObject v0{
            .type = Dart_CObject_kInt64,
            .value = {
                .as_int64 = (int64_t)oldValue,
            }
        };
        Dart_CObject v1{
            .type = Dart_CObject_kInt64,
            .value = {
                .as_int64 = (int64_t)s,
            }
        };
        Dart_CObject* arr[] = { &t, &v0, &v1 };
        Dart_CObject msg {
            .type = Dart_CObject_kArray,
            .value = {
                .as_array = {
                    .length = std::size(arr),
                    .values = arr,
                },
            }
        };
        if (!postToDart(postCObject, send_port, &msg, postGeneration)) {
            clog << __func__ << __LINE__ << " postCObject error" << endl;
            return;
        }
        if (!p->reply[type].load(memory_order::acquire))
            return;
        if (tid == this_thread::get_id()) {// FIXME: can not convert dart non-static function to native function, and dart object has no address, so func(context, args) is impossible too
            clog << "main thread. won't wait callback" << endl;
            return;
        }
        p->cv[type].wait(lock, [=]{
            return p->dataReady[type] || !(p->callbackTypes.load(memory_order::acquire) & (1 << type));
        });
    });

    player->onMediaStatus([=](mdk::MediaStatus oldValue, mdk::MediaStatus newValue){
        Player::CallbackGuard callback(wp, callbackState);
        if (!callback)
            return false;
        auto p = callback.get();
        const auto type = int(CallbackType::MediaStatus);
        if (!(p->callbackTypes.load(memory_order::acquire) & (1 << type)))
            return true;

        unique_lock lock(p->mtx[type]);
        p->dataReady[type] = false;

        Dart_CObject t{
            .type = Dart_CObject_kInt64,
            .value = {
                .as_int64 = type,
            }
        };
        Dart_CObject v0{
            .type = Dart_CObject_kInt64,
            .value = {
                .as_int64 = (int64_t)oldValue,
            }
        };
        Dart_CObject v1{
            .type = Dart_CObject_kInt64,
            .value = {
                .as_int64 = (int64_t)newValue,
            }
        };
        Dart_CObject* arr[] = { &t, &v0, &v1 };
        Dart_CObject msg {
            .type = Dart_CObject_kArray,
            .value = {
                .as_array = {
                    .length = std::size(arr),
                    .values = arr,
                },
            }
        };
        if (!postToDart(postCObject, send_port, &msg, postGeneration)) {
            clog << __func__ << __LINE__ << "postCObject error" << endl;
            return true;
        }
        if (!p->reply[type].load(memory_order::acquire))
            return true;
        if (tid == this_thread::get_id()) {// FIXME: can not convert dart non-static function to native function, and dart object has no address, so func(context, args) is impossible too
            clog << "main thread. won't wait callback" << endl;
            return true;
        }
        p->cv[type].wait(lock, [=]{
            return p->dataReady[type] || !(p->callbackTypes.load(memory_order::acquire) & (1 << type));
        });
        return p->data[type].mediaStatus.ret;
    });

    player->onSubtitleText([=](double start, double end, const std::vector<std::string>& texts){
        Player::CallbackGuard callback(wp, callbackState);
        if (!callback)
            return;
        auto p = callback.get();
        const auto type = int(CallbackType::SubtitleText);
        if (!(p->callbackTypes.load(memory_order::acquire) & (1 << type)))
            return;

        Dart_CObject t{
            .type = Dart_CObject_kInt64,
            .value = {
                .as_int64 = type,
            }
        };
        Dart_CObject v0{
            .type = Dart_CObject_kDouble,
            .value = {
                .as_double = start,
            }
        };
        Dart_CObject v1{
            .type = Dart_CObject_kDouble,
            .value = {
                .as_double = end,
            }
        };
        std::vector<Dart_CObject> textObjs;
        std::vector<Dart_CObject*> textObjPtrs;
        textObjs.reserve(texts.size());
        textObjPtrs.reserve(texts.size());
        for (const auto& s : texts) {
            Dart_CObject txt{
                .type = Dart_CObject_kString,
                .value = {
                    .as_string = s.data(),
                }
            };
            textObjs.push_back(txt);
            textObjPtrs.push_back(&textObjs.back());
        }
        Dart_CObject textArray{
            .type = Dart_CObject_kArray,
            .value = {
                .as_array = {
                    .length = (int)textObjPtrs.size(),
                    .values = textObjPtrs.data(),
                },
            }
        };
        Dart_CObject* arr[] = { &t, &v0, &v1, &textArray };
        Dart_CObject msg {
            .type = Dart_CObject_kArray,
            .value = {
                .as_array = {
                    .length = std::size(arr),
                    .values = arr,
                },
            }
        };
        if (!postToDart(postCObject, send_port, &msg, postGeneration)) {
            clog << __func__ << __LINE__ << "postCObject error" << endl;
            return;
        }
    });

}

FVP_EXPORT void MdkCallbacksUnregisterPort(int64_t handle)
{
    if (!handle) {
        mdk::setLogHandler(nullptr);
        return;
    }

    const auto it = players.find(handle);
    if (it == players.cend()) {
        return;
    }

    auto sp = it->second;
    sp->stopCallbacks();
    players.erase(it);
}

#ifdef _WIN32
FVP_EXPORT void MdkCallbacksShutdown()
{
    const scoped_lock lifecycleLock(pluginLifecycleMutex);
    bool finalPlugin = false;
    {
        unique_lock lock(dartPostMutex);
        if (--activeWindowsPlugins == 0) {
            finalPlugin = true;
            dartPostEnabled = false;
            ++dartPostGeneration;
            dartPostCv.wait(lock, [] { return activeDartPosts == 0; });
        }
    }
    if (finalPlugin) {
        // MDK may continue logging after the Flutter engine is gone.
        mdk::setLogHandler(nullptr);
        gCallbackTypes = 0;
    }
}

FVP_EXPORT void MdkCallbacksStartup()
{
    const scoped_lock lifecycleLock(pluginLifecycleMutex);
    const scoped_lock lock(dartPostMutex);
    if (activeWindowsPlugins++ == 0)
        ++dartPostGeneration;
    dartPostEnabled = true;
}
#endif

FVP_EXPORT void MdkCallbacksRegisterType(int64_t handle, int type, bool reply)
{
    if (!handle) {
        gCallbackTypes |= (1 << type);
        return;
    }

    const auto it = players.find(handle);
    if (it == players.cend()) {
        return;
    }

    auto sp = it->second;
    sp->reply[type].store(reply, memory_order::release);
    sp->callbackTypes.fetch_or(1 << type, memory_order::release);
}

FVP_EXPORT void MdkCallbacksUnregisterType(int64_t handle, int type)
{
    if (!handle) {
        gCallbackTypes &= ~(1 << type);
        return;
    }

    const auto it = players.find(handle);
    if (it == players.cend()) {
        return;
    }

    auto sp = it->second;
    sp->reply[type].store(false, memory_order::release);
    sp->callbackTypes.fetch_and(~(1 << type), memory_order::release);
    unique_lock lock(sp->mtx[type]);
    sp->data[type] = {};
    sp->dataReady[type] = true;
    sp->cv[type].notify_all();
}

FVP_EXPORT void MdkCallbacksReplyType(int64_t handle, int type, const void* data)
{
    const auto it = players.find(handle);
    if (it == players.cend()) {
        return;
    }

    auto sp = it->second;
    unique_lock lock(sp->mtx[type]);
    if (data) { // has return value or out parameters
        memcpy(&sp->data[type], data, sizeof(CallbackReply));
    }
    sp->dataReady[type] = true;
    sp->cv[type].notify_one();
}

FVP_EXPORT bool MdkPrepare(int64_t handle, int64_t pos, int64_t seekFlags, void* post_c_object, int64_t send_port)
{
    const auto it = players.find(handle);
    if (it == players.cend()) {
        return false;
    }
    const auto postCObject = reinterpret_cast<bool(*)(Dart_Port, Dart_CObject*)>(post_c_object);
    const auto postGeneration = currentDartPostGeneration();
    auto sp = it->second;
    auto wp = weak_ptr<Player>(sp);
    const auto callbackState = sp->callbackState;
    const auto tid = this_thread::get_id();
    sp->set(mdk::State::Stopped);
    sp->waitFor(mdk::State::Stopped); // ensure correct state
    sp->prepare(pos, [send_port, postCObject, postGeneration, wp, callbackState, tid](int64_t position, bool* boost){
        Player::CallbackGuard callback(wp, callbackState);
        if (!callback)
            return false;
        auto p = callback.get();
        const auto info = p->mediaInfo();
        const auto type = int(CallbackType::Prepared);
        unique_lock lock(p->mtx[type]);
        p->dataReady[type] = false;
        Dart_CObject t{
            .type = Dart_CObject_kInt64,
            .value = {
                .as_int64 = type,
            }
        };
        Dart_CObject v{
            .type = Dart_CObject_kInt64,
            .value = {
                .as_int64 = position,
            }
        };
// live video duration is 0 when prepared, and then increases to max read time
        Dart_CObject live{
            .type = Dart_CObject_kBool,
            .value = {
                .as_bool = info.duration <= 0,
            }
        };
        Dart_CObject* arr[] = { &t, &v, &live };
        Dart_CObject msg {
            .type = Dart_CObject_kArray,
            .value = {
                .as_array = {
                    .length = std::size(arr),
                    .values = arr,
                },
            },
        };
        if (!postToDart(postCObject, send_port, &msg, postGeneration)) {
            clog << __func__ << __LINE__ << " postCObject error" << endl; // when?
            return false;
        }
        if (!p->reply[type].load(memory_order::acquire))
            return true;
        if (tid == this_thread::get_id()) {// FIXME: can not convert dart non-static function to native function, and dart object has no address, so func(context, args) is impossible too
            clog << __func__ << "callback in main thread. won't wait callback" << endl;
            return true;
        }
        p->cv[type].wait(lock, [=]{
            return p->dataReady[type] || !(p->callbackTypes.load(memory_order::acquire) & (1 << type));
        });
        *boost = p->data[type].prepared.boost;
        return p->data[type].prepared.ret;
    }, mdk::SeekFlag(seekFlags));
    return true;
}

FVP_EXPORT bool MdkSeek(int64_t handle, int64_t pos, int64_t seekFlags, void* post_c_object, int64_t send_port)
{
    const auto it = players.find(handle);
    if (it == players.cend()) {
        return false;
    }
    const auto postCObject = reinterpret_cast<bool(*)(Dart_Port, Dart_CObject*)>(post_c_object);
    const auto postGeneration = currentDartPostGeneration();
    auto sp = it->second;
    return sp->seek(pos, mdk::SeekFlag(seekFlags), [=](int64_t position){
        Dart_CObject t{
            .type = Dart_CObject_kInt64,
            .value = {
                .as_int64 = CallbackType::Seek,
            }
        };
        Dart_CObject v{
            .type = Dart_CObject_kInt64,
            .value = {
                .as_int64 = position,
            }
        };
        Dart_CObject* arr[] = { &t, &v };
        Dart_CObject msg {
            .type = Dart_CObject_kArray,
            .value = {
                .as_array = {
                    .length = std::size(arr),
                    .values = arr,
                },
            },
        };
        if (!postToDart(postCObject, send_port, &msg, postGeneration)) {
            clog << __func__ << __LINE__ << " postCObject error" << endl; // when?
            return false;
        }
        return true;
    });
}

extern "C" void* MdkGetPlayerVid(int64_t texId);

FVP_EXPORT bool MdkSnapshot(int64_t handle, int64_t texId, int w, int h, void* post_c_object, int64_t send_port)
{
    const auto it = players.find(handle);
    if (it == players.cend()) {
        return false;
    }
    const auto postCObject = reinterpret_cast<bool(*)(Dart_Port, Dart_CObject*)>(post_c_object);
    const auto postGeneration = currentDartPostGeneration();
    auto sp = it->second;
    Player::SnapshotRequest req{
        .width = w,
        .height = h,
    };
    sp->snapshot(&req, [=](const Player::SnapshotRequest* ret, double frameTime)->string {
        Dart_CObject t{
            .type = Dart_CObject_kInt64,
            .value = {
                .as_int64 = CallbackType::Snapshot,
            }
        };
        Dart_CObject v{
            .type = Dart_CObject_kTypedData, // copy to dart. External: no copy
            .value = {
                .as_typed_data = {
                    .type = Dart_TypedData_kUint8,
                    .length = ret->stride * ret->height,
                    .values = ret->data,
                },
            }
        };
        Dart_CObject* arr[] = { &t, &v };
        Dart_CObject msg {
            .type = Dart_CObject_kArray,
            .value = {
                .as_array = {
                    .length = std::size(arr),
                    .values = arr,
                },
            },
        };
        if (!postToDart(postCObject, send_port, &msg, postGeneration)) {
            clog << __func__ << __LINE__ << " postCObject error" << endl; // when?
            return {};
        }
        return {};
    }
#ifdef __ANDROID__
        , MdkGetPlayerVid(texId)
#endif
    );
    return true;
}

// Asynchronous state/volume/delete. setState() waits for the audio output, so on
// some platforms (iOS) it must not run on the calling thread. The commands act on
// the raw handle: the wrapper in `players` is erased by the calling thread.

static fvp::PlayerQueues& playerQueues()
{
    static auto* queues = new fvp::PlayerQueues(); // leaked: no destructor at exit
    return *queues;
}

// Completion is a port message, not a function pointer: posting to the port of a
// dead isolate (hot restart) just fails.
static fvp::PlayerQueues::Task completion(void* post_c_object, int64_t send_port)
{
    const auto postCObject = reinterpret_cast<bool(*)(Dart_Port, Dart_CObject*)>(post_c_object);
    const auto postGeneration = currentDartPostGeneration();
    return [=]{
        Dart_CObject msg{
            .type = Dart_CObject_kInt64,
            .value = {
                .as_int64 = 0,
            }
        };
        postToDart(postCObject, send_port, &msg, postGeneration);
    };
}

static const mdkPlayerAPI* rawPlayer(int64_t handle)
{
    return reinterpret_cast<const mdkPlayerAPI*>(handle);
}

FVP_EXPORT void MdkAsyncOpen(int64_t handle)
{
    playerQueues().open(handle);
}

FVP_EXPORT void MdkAsyncSetState(int64_t handle, int state, void* post_c_object, int64_t send_port)
{
    playerQueues().post(handle, [=]{
        const auto p = rawPlayer(handle);
        p->setState(p->object, MDK_State(state));
    }, completion(post_c_object, send_port));
}

FVP_EXPORT void MdkAsyncSetVolume(int64_t handle, float volume, void* post_c_object, int64_t send_port)
{
    playerQueues().post(handle, [=]{
        const auto p = rawPlayer(handle);
        p->setVolume(p->object, volume);
    }, completion(post_c_object, send_port));
}

FVP_EXPORT void MdkAsyncSetPlaybackRate(int64_t handle, float rate, void* post_c_object, int64_t send_port)
{
    playerQueues().post(handle, [=]{
        const auto p = rawPlayer(handle);
        p->setPlaybackRate(p->object, rate);
    }, completion(post_c_object, send_port));
}

FVP_EXPORT void MdkAsyncSample(int64_t handle, void* post_c_object, int64_t send_port)
{
    constexpr int kMaxRanges = 16;
    const auto postCObject = reinterpret_cast<bool(*)(Dart_Port, Dart_CObject*)>(post_c_object);
    const auto postGeneration = currentDartPostGeneration();
    // filled by the command, posted by the completion. empty: the command was dropped
    const auto sample = make_shared<vector<int64_t>>();
    playerQueues().post(handle, [=]{
        const auto p = rawPlayer(handle);
        sample->resize(3 + 2 * kMaxRanges);
        auto& values = *sample;
        values[0] = p->position(p->object);
        values[1] = p->buffered(p->object, nullptr);
        const int count = std::clamp(p->bufferedTimeRanges(p->object, values.data() + 3, kMaxRanges), 0, kMaxRanges);
        values[2] = count;
        sample->resize(3 + 2 * count);
    }, [=]{
        std::vector<Dart_CObject> objs;
        std::vector<Dart_CObject*> ptrs;
        objs.reserve(sample->size());
        ptrs.reserve(sample->size());
        for (const auto value : *sample) {
            Dart_CObject v{
                .type = Dart_CObject_kInt64,
                .value = {
                    .as_int64 = value,
                }
            };
            objs.push_back(v);
            ptrs.push_back(&objs.back());
        }
        Dart_CObject msg{
            .type = Dart_CObject_kArray,
            .value = {
                .as_array = {
                    .length = (int)ptrs.size(),
                    .values = ptrs.data(),
                },
            },
        };
        postToDart(postCObject, send_port, &msg, postGeneration);
    });
}

FVP_EXPORT void MdkAsyncDelete(int64_t handle, void* post_c_object, int64_t send_port)
{
    playerQueues().postFinal(handle, [=]{
        auto p = rawPlayer(handle);
        p->setState(p->object, MDK_State_Stopped);
        mdkPlayerAPI_delete(&p);
    }, completion(post_c_object, send_port));
}
