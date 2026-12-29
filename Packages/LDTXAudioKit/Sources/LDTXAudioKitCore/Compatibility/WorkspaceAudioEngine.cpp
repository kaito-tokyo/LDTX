// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

#include <condition_variable>
#include <deque>
#include <functional>
#include <future>
#include <iterator>
#include <map>
#include <mutex>
#include <set>
#include <thread>
#include <utility>

#include "../Compositor/AudioMixEngine.hpp"
#include "HALInput.hpp"
#include "WorkspaceAudioEngine.h"
#include <os/log.h>

namespace {
// Values refer to the connected routes in their configured order. Input IDs
// alone are not identities: several logical routes may share the same input.
bool updateMonitorRouteGains(std::vector<LDTXAudioRoute> &routes, const std::vector<LDTXAudioRoute> &values) {
  if (routes.size() != values.size())
    return false;
  for (size_t i = 0; i < routes.size(); ++i)
    if (routes[i].input != values[i].input)
      return false;
  for (size_t i = 0; i < routes.size(); ++i)
    routes[i].gain = values[i].gain;
  return true;
}

struct Bus {
  std::vector<LDTXAudioRoute> routes;
  std::unique_ptr<LDTXAudioMixEngine> gains;
  LDTXAudioMixEngine master{1};
  uint64_t start = 0, deadline = 0, rendered = 0;
  // A removed bus keeps rendering while a mixed subscription still reads it,
  // so a subscriber whose switch arrives after the removal loses no block.
  bool removed = false;
  Bus() = default;
};
struct Subscription {
  LDTXAudioID source;
  bool raw;
  LDTXAudioSampleHandler handler;
  void *context;
  bool active = true;
  bool awaitsVideo = false;
  CMTime boundary = kCMTimeInvalid, lastEnd = kCMTimeInvalid;
};
struct Notice {
  std::shared_ptr<Subscription> subscription;
  std::shared_ptr<opaqueCMSampleBuffer> sample;
  LDTXAudioID source;
  LDTXAudioID subscriptionID;
};
class DeliveryQueue {
  enum class State { accepting, stopping, stopped };
  State state = State::accepting;
  std::vector<Notice> pending;
  bool running = false;
  bool restartWhenStopped = false;

public:
  bool isRunning() const { return running; }
  bool submit(Notice notice) {
    if (state != State::accepting)
      return false;
    pending.push_back(std::move(notice));
    return true;
  }
  template <class Handler, class ControlPending> void drain(Handler handler, ControlPending controlPending) {
    if (state != State::accepting)
      return;
    auto batch = std::move(pending);
    pending.clear();
    running = true;
    for (auto it = batch.begin(); it != batch.end(); ++it) {
      if (state != State::accepting)
        break;
      // Let queued control operations close acceptance or cancel subscriptions
      // before starting another notification. Preserve work for non-stopping
      // commands; reconstruction and shutdown explicitly discard it.
      if (controlPending()) {
        pending.insert(pending.begin(), std::make_move_iterator(it), std::make_move_iterator(batch.end()));
        break;
      }
      handler(*it);
    }
    running = false;
    if (state == State::stopping) {
      state = State::stopped;
      if (restartWhenStopped) {
        restartWhenStopped = false;
        state = State::accepting;
      }
    }
  }
  bool stopDiscardingPending() {
    restartWhenStopped = false;
    if (state == State::accepting)
      state = State::stopping;
    pending.clear();
    if (!running)
      state = State::stopped;
    return state == State::stopped;
  }
  void restart() {
    if (state == State::stopping)
      restartWhenStopped = true;
    else if (state == State::stopped)
      state = State::accepting;
  }
};
struct InputRecord {
  std::string uid;
  uint32_t kind;
  double rate;
  uint32_t channels;
  uint64_t generation = 0;
  std::unique_ptr<HALInput> input;
  bool enabled = true;
  bool reconstructionPending = false;
};
struct MonitorGraph {
  // Consumer units are disposed before their source callback contexts.
  std::vector<std::unique_ptr<MonitorReader>> readers;
  std::vector<LDTXAudioID> order;
  std::vector<std::unique_ptr<LDTXAudioUnit>> converters;
  std::unique_ptr<LDTXAudioUnit> mixer, output;
  uint32_t frames = 0;
  OSStatus stop() {
    auto status = output ? output->stop() : noErr;
    if (status)
      return status;
    for (auto &reader : readers)
      reader->waitForRender();
    return noErr;
  }
  ~MonitorGraph() {
    stop();
    output.reset();
    mixer.reset();
    converters.clear();
    readers.clear();
  }
};
} // namespace
struct LDTXWorkspaceAudioEngine {
  // The worker can block inside Core Audio while coreaudiod is unresponsive.
  // Calls that change configuration therefore only enqueue work: IDs are
  // assigned by the caller, and commands run in submission order.
  static constexpr uint64_t stallReportNanos = 2000000000;
  bool hardware, stopping = false, quitting = false;
  std::thread worker, watchdog;
  std::mutex mutex;
  std::condition_variable wake, watchdogWake;
  std::deque<std::function<void()>> commands;
  std::atomic<size_t> pendingCommands{0};
  // Guarded by `mutex`. Input IDs by (UID, kind), as the caller has requested
  // them; disabled inputs keep their IDs until the engine stops.
  std::map<std::pair<std::string, uint32_t>, LDTXAudioID> inputIDs;
  std::atomic<LDTXAudioID> nextID{1};
  // Start of the worker iteration in progress, or zero while it waits.
  std::atomic<uint64_t> busySince{0};
  // Devices of open physical inputs, published by the worker for callers that
  // must not wait for it.
  std::mutex activeMutex;
  std::map<std::string, AudioObjectID> activeDevices;
  // Storage of open pushed-stream inputs, published by the worker under
  // `activeMutex` so that LDTXAudioPushPCM never waits for it.
  std::map<LDTXAudioID, std::shared_ptr<PCMStorage>> pushedStorage;
  std::map<LDTXAudioID, InputRecord> inputs;
  std::map<LDTXAudioID, Bus> buses;
  std::map<LDTXAudioID, std::shared_ptr<Subscription>> subscriptions;
  // Meter peaks published by the worker for each block. Meter reads take only
  // this lock, so a busy worker never blocks the UI thread that draws meters.
  std::mutex peakMutex;
  std::map<std::pair<LDTXAudioID, bool>, LDTXAudioPeakReading> peaks;
  std::unique_ptr<MonitorGraph> monitor;
  DeliveryQueue delivery;
  std::vector<std::pair<LDTXAudioCompletion, void *>> stopWaiters;
  std::string outputUID;
  std::vector<LDTXAudioRoute> monitorRoutes;
  float monitorMaster = 1;
  // Unsubscribe, SetErrorHandler and Destroy take these locks instead of
  // waiting for the worker, so they wait at most for one handler in progress,
  // never for Core Audio. They are separate so that a blocked subscriber does
  // not hold back the watchdog's stall report, and recursive because handlers
  // may call those functions.
  //
  // Held while a sample handler runs. Guards the subscriptions cancelled by
  // callers whose removal the worker has not applied yet, and whether Destroy
  // has closed delivery.
  std::recursive_mutex deliveryMutex;
  std::set<LDTXAudioID> cancelledSubscriptions;
  bool deliveryClosed = false;
  // Held while the error handler runs, on the worker or the watchdog.
  std::recursive_mutex errorMutex;
  LDTXAudioErrorHandler errorHandler = nullptr;
  void *errorContext = nullptr;
  uint64_t retryAt = 0, mixAnchor = 0;
  os_log_t logger = os_log_create("tokyo.kaito.ldtx", "AudioEngine");
  std::atomic<bool> hardwareChanged{false};
  struct Watch {
    AudioObjectID id;
    AudioObjectPropertyAddress address;
  };
  std::vector<Watch> watches;
  explicit LDTXWorkspaceAudioEngine(bool h) : hardware(h) {
    worker = std::thread([this] { run(); });
    watchdog = std::thread([this] { watchForStalls(); });
  }
  ~LDTXWorkspaceAudioEngine() {
    sync([this] {
      // This command runs after the current notification returns. Unit::stop
      // owns the bounded retry policy and never returns an unsafe stop.
      if (!shutdown())
        std::abort();
      completeStopWaiters();
    });
    {
      std::lock_guard<std::mutex> lock(mutex);
      quitting = true;
    }
    wake.notify_one();
    watchdogWake.notify_one();
    worker.join();
    watchdog.join();
  }
  // Requires `mutex`.
  void enqueue(std::function<void()> f) {
    commands.push_back(std::move(f));
    ++pendingCommands;
  }
  void post(std::function<void()> f) {
    {
      std::lock_guard<std::mutex> lock(mutex);
      enqueue(std::move(f));
    }
    wake.notify_one();
  }
  LDTXAudioID allocateID() { return nextID.fetch_add(1, std::memory_order_relaxed); }
  // Reports a worker iteration that has not returned for `stallReportNanos`,
  // usually a Core Audio call waiting for coreaudiod, and its recovery.
  void watchForStalls() {
    uint64_t reported = 0;
    std::unique_lock<std::mutex> lock(mutex);
    while (!watchdogWake.wait_for(lock, std::chrono::milliseconds(500), [this] { return quitting; })) {
      auto since = busySince.load(std::memory_order_acquire);
      lock.unlock();
      if (reported && since != reported) {
        os_log_with_type(logger, OS_LOG_TYPE_DEFAULT, "Audio engine worker recovered");
        notifyError("Engine", 0);
        reported = 0;
      }
      if (!reported && since && nowNanos() - since >= stallReportNanos) {
        os_log_error(logger, "Audio engine worker has not responded for %llu ms",
                     (unsigned long long)((nowNanos() - since) / 1000000));
        notifyError("Engine", kAudioHardwareNotRunningError);
        reported = since;
      }
      lock.lock();
    }
  }
  void publishActiveInputs() {
    std::map<std::string, AudioObjectID> current;
    std::map<LDTXAudioID, std::shared_ptr<PCMStorage>> pushed;
    for (auto &[id, r] : inputs) {
      if (r.kind == 0 && r.enabled && r.input && r.input->device != kAudioObjectUnknown)
        current.emplace(r.uid, r.input->device);
      if (r.kind == 4 && r.enabled && r.input)
        pushed.emplace(id, r.input->storage);
    }
    std::lock_guard<std::mutex> lock(activeMutex);
    if (current != activeDevices)
      activeDevices.swap(current);
    if (pushed != pushedStorage)
      pushedStorage.swap(pushed);
  }
  template <class F> auto sync(F f) -> decltype(f()) {
    if (std::this_thread::get_id() == worker.get_id())
      return f();
    auto task = std::make_shared<std::packaged_task<decltype(f())()>>(std::move(f));
    auto result = task->get_future();
    post([task] { (*task)(); });
    return result.get();
  }
  void run() {
    for (;;) {
      std::deque<std::function<void()>> batch;
      {
        std::unique_lock<std::mutex> lock(mutex);
        wake.wait_for(lock, std::chrono::milliseconds(2), [this] { return quitting || !commands.empty(); });
        if (quitting)
          return;
        batch.swap(commands);
      }
      busySince.store(nowNanos(), std::memory_order_release);
      bool topology = !batch.empty();
      for (auto &f : batch) {
        --pendingCommands;
        f();
      }
      if (hardware && !stopping) {
        auto now = nowNanos();
        if (hardwareChanged.exchange(false) || now >= retryAt) {
          refreshHardware();
          retryAt = now + 1000000000;
          topology = true;
        }
        tick(now);
      }
      if (topology)
        publishActiveInputs();
      busySince.store(0, std::memory_order_release);
    }
  }
  // Fixed engine phases, such as "Monitor", are diagnostics and may be logged publicly.
  void reportPhase(const char *phase, OSStatus status) {
    if (status)
      os_log_error(logger, "Audio engine %{public}s failed: Core Audio error %d", phase, int(status));
    notifyError(phase, status);
  }
  // Device UIDs can contain serial numbers, so they are logged only as a private hash.
  void reportDevice(const std::string &uid, OSStatus status) {
    if (status)
      os_log_error(logger, "Audio engine input %{private, mask.hash}s failed: Core Audio error %d", uid.c_str(),
                   int(status));
    notifyError(uid.c_str(), status);
  }
  void notifyError(const char *source, OSStatus status) {
    std::lock_guard<std::recursive_mutex> lock(errorMutex);
    if (errorHandler)
      errorHandler(errorContext, source, status);
  }
  static OSStatus changed(AudioObjectID, UInt32, const AudioObjectPropertyAddress *, void *context) {
    static_cast<LDTXWorkspaceAudioEngine *>(context)->hardwareChanged.store(true, std::memory_order_release);
    return noErr;
  }
  void clearWatches() {
    for (auto &w : watches)
      AudioObjectRemovePropertyListener(w.id, &w.address, changed, this);
    watches.clear();
  }
  void watch(AudioObjectID id, AudioObjectPropertySelector selector,
             AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal) {
    AudioObjectPropertyAddress a{selector, scope, kAudioObjectPropertyElementMain};
    if (!AudioObjectAddPropertyListener(id, &a, changed, this))
      watches.push_back({id, a});
  }
  void rebuildWatches() {
    clearWatches();
    if (!hardware)
      return;
    watch(kAudioObjectSystemObject, kAudioHardwarePropertyDevices);
    if (outputUID.empty())
      watch(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultOutputDevice);
    for (auto &[id, r] : inputs)
      if (r.input && r.input->device) {
        watch(r.input->device, kAudioDevicePropertyDeviceIsAlive);
        watch(r.input->device, kAudioDevicePropertyNominalSampleRate);
        watch(r.input->device, kAudioDevicePropertyBufferFrameSize);
        watch(r.input->device, kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput);
      }
    if (!monitorRoutes.empty())
      try {
        auto id = monitorDeviceForUID(outputUID.c_str());
        watch(id, kAudioDevicePropertyDeviceIsAlive);
        watch(id, kAudioDevicePropertyNominalSampleRate);
        watch(id, kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput);
      } catch (...) {
      }
  }
  bool stopMonitor() {
    if (!monitor)
      return true;
    auto status = monitor->stop();
    if (status) {
      reportPhase("Monitor", status);
      return false;
    }
    monitor.reset();
    return true;
  }
  bool stopInput(LDTXAudioID id, InputRecord &record) {
    if (!record.input)
      return true;
    auto status = record.input->stop();
    if (status) {
      reportDevice(record.uid, status);
      return false;
    }
    record.input.reset();
    // The next generation can reuse this ID before its first block arrives.
    clearPeak(id, true);
    return true;
  }
  void openInput(InputRecord &r) {
    try {
      r.input = std::make_unique<HALInput>(r.uid, r.kind, r.rate, r.channels, hardware, r.generation + 1);
      r.input->generation = ++r.generation;
      reportDevice(r.uid, 0);
      os_log_with_type(logger, OS_LOG_TYPE_DEFAULT, "LDTX AUHAL input started generation=%llu frames=%u", r.generation,
                       r.input->quantum);
    } catch (const LDTXAudioStatusError &e) {
      r.input.reset();
      reportDevice(r.uid, e.status);
    } catch (...) {
      r.input.reset();
      reportDevice(r.uid, memFullErr);
    }
  }
  void refreshHardware() {
    bool changedInputs = false;
    for (auto &[id, r] : inputs) {
      if (r.kind != 0 || !r.enabled)
        continue;
      if (!r.input) {
        // A still-missing device must not stop healthy Monitor readers on
        // every retry. Only a successful reconnection changes the graph.
        openInput(r);
        changedInputs |= bool(r.input);
        continue;
      }
      bool valid = false;
      if (r.input)
        try {
          auto device = deviceForUID(r.uid.c_str());
          AudioObjectPropertyAddress a{kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal,
                                       kAudioObjectPropertyElementMain};
          Float64 rate = 0;
          UInt32 size = sizeof(rate);
          check(AudioObjectGetPropertyData(device, &a, 0, nullptr, &size, &rate));
          AudioObjectPropertyAddress streams{kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput,
                                             kAudioObjectPropertyElementMain};
          UInt32 bytes = 0;
          check(AudioObjectGetPropertyDataSize(device, &streams, 0, nullptr, &bytes));
          auto memory = allocateAligned(bytes);
          auto *list = reinterpret_cast<AudioBufferList *>(memory.get());
          check(AudioObjectGetPropertyData(device, &streams, 0, nullptr, &bytes, list));
          uint32_t channels = 0;
          for (UInt32 c = 0; c < list->mNumberBuffers; ++c)
            channels += list->mBuffers[c].mNumberChannels;
          valid = device == r.input->device && rate == r.input->rate && channels == r.input->channels &&
                  deviceFrames(device) == r.input->quantum;
        } catch (...) {
        }
      if (!valid) {
        // Closing acceptance and discarding work copied from the old
        // generation precedes any callback-context reconstruction.
        delivery.stopDiscardingPending();
        // Monitor readers retain the input, so both callback domains must be
        // synchronously quiescent before the input generation is replaced.
        if (!stopMonitor() || !stopInput(id, r)) {
          changedInputs = true;
          continue;
        }
        openInput(r);
        changedInputs = true;
      }
    }
    if (changedInputs)
      delivery.restart();
    bool changedOutput = false;
    if (monitor)
      try {
        auto d = monitorDeviceForUID(outputUID.c_str());
        auto actual =
            monitor->output->get<AudioDeviceID>(kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0);
        auto f = monitor->output->get<AudioStreamBasicDescription>(kAudioUnitProperty_StreamFormat,
                                                                   kAudioUnitScope_Output, 0);
        auto client = monitor->output->get<AudioStreamBasicDescription>(kAudioUnitProperty_StreamFormat,
                                                                        kAudioUnitScope_Input, 0);
        changedOutput =
            d != actual || f.mSampleRate != client.mSampleRate || f.mChannelsPerFrame != client.mChannelsPerFrame;
      } catch (...) {
        changedOutput = true;
      }
    if (changedInputs || changedOutput || (!monitor && !monitorRoutes.empty())) {
      rebuildMonitor();
      rebuildWatches();
    }
  }
  void applyMonitorGains() {
    if (!monitor)
      return;
    for (size_t bus = 0; bus < monitor->order.size(); ++bus) {
      float gain = 0;
      for (auto &route : monitorRoutes)
        if (route.input == monitor->order[bus] && route.connected)
          gain += route.gain;
      AudioUnitSetParameter(monitor->mixer->value, kMultiChannelMixerParam_Volume, kAudioUnitScope_Input, UInt32(bus),
                            gain, 0);
    }
    AudioUnitSetParameter(monitor->mixer->value, kMultiChannelMixerParam_Volume, kAudioUnitScope_Output, 0,
                          monitorMaster, 0);
  }
  void rebuildMonitor() {
    if (!stopMonitor())
      return;
    if (!hardware || monitorRoutes.empty()) {
      reportPhase("Monitor", 0);
      return;
    }
    try {
      auto graph = std::make_unique<MonitorGraph>();
      std::set<LDTXAudioID> used;
      for (auto &route : monitorRoutes)
        if (inputs.count(route.input) && inputs.at(route.input).input)
          used.insert(route.input);
      if (used.empty()) {
        reportPhase("Monitor", 0);
        return;
      }
      auto device = monitorDeviceForUID(outputUID.c_str());
      graph->output = std::make_unique<LDTXAudioUnit>(kAudioUnitType_Output, kAudioUnitSubType_HALOutput);
      auto &out = *graph->output;
      out.set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, UInt32(0));
      out.set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, UInt32(1));
      out.set(kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, device);
      AudioObjectPropertyAddress bufferSize{kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal,
                                            kAudioObjectPropertyElementMain};
      UInt32 frames = 128;
      try {
        check(AudioObjectSetPropertyData(device, &bufferSize, 0, nullptr, sizeof(frames), &frames));
      } catch (...) {
        frames = deviceFrames(device);
      }
      UInt32 size = sizeof(frames);
      check(AudioObjectGetPropertyData(device, &bufferSize, 0, nullptr, &size, &frames));
      graph->frames = frames;
      auto hw = out.get<AudioStreamBasicDescription>(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0);
      auto format = pcmFormat(hw.mSampleRate, std::min(2u, hw.mChannelsPerFrame));
      if (format.mSampleRate <= 0 || !format.mChannelsPerFrame)
        throw LDTXAudioStatusError(kAudioUnitErr_FormatNotSupported);
      out.set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, format);
      out.set(kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, UInt32(4096));
      graph->mixer = std::make_unique<LDTXAudioUnit>(kAudioUnitType_Mixer, kAudioUnitSubType_MultiChannelMixer);
      auto &mixer = *graph->mixer;
      mixer.set(kAudioUnitProperty_ElementCount, kAudioUnitScope_Input, 0, UInt32(used.size()));
      mixer.set(kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, UInt32(4096));
      mixer.set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, format);
      for (auto id : used) {
        auto &input = *inputs.at(id).input;
        auto reader = std::make_unique<MonitorReader>(input);
        auto converter = std::make_unique<LDTXAudioUnit>(kAudioUnitType_FormatConverter, kAudioUnitSubType_AUConverter);
        converter->set(kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, UInt32(4096));
        converter->set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                       pcmFormat(input.rate, input.channels));
        converter->set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, format);
        AURenderCallbackStruct callback{MonitorReader::render, reader.get()};
        converter->set(kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, callback);
        auto bus = UInt32(graph->order.size());
        mixer.set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, bus, format);
        converter->connect(mixer, bus);
        converter->initialize();
        graph->order.push_back(id);
        graph->readers.push_back(std::move(reader));
        graph->converters.push_back(std::move(converter));
      }
      mixer.connect(out);
      mixer.initialize();
      out.initialize();
      monitor = std::move(graph);
      applyMonitorGains();
      monitor->output->start();
      reportPhase("Monitor", 0);
      os_log_with_type(logger, OS_LOG_TYPE_DEFAULT, "LDTX AUHAL monitor outputFrames=%u", monitor->frames);
    } catch (const LDTXAudioStatusError &e) {
      monitor.reset();
      reportPhase("Monitor", e.status);
    } catch (...) {
      monitor.reset();
      reportPhase("Monitor", memFullErr);
    }
  }
  bool isSubscribed(LDTXAudioID bus) const {
    for (auto &[key, s] : subscriptions)
      if (s->active && !s->raw && s->source == bus)
        return true;
    return false;
  }
  void publish(LDTXAudioID id, bool raw, CMSampleBufferRef sample) {
    if (!sample) {
      reportPhase("SampleBuffer", memFullErr);
      return;
    }
    std::shared_ptr<opaqueCMSampleBuffer> owned(sample, [](CMSampleBufferRef value) { CFRelease(value); });
    for (auto &[key, s] : subscriptions)
      if (s->source == id && s->raw == raw)
        delivery.submit({s, owned, id, key});
  }
  void deliver() {
    delivery.drain(
        [this](Notice &notice) {
          auto &s = *notice.subscription;
          // A mixed subscription keeps a block published by its previous
          // source: a switch can arrive while that block waits for delivery,
          // and the new source never queued one for the same time. lastEnd
          // drops the duplicate either way.
          if (!s.active || (s.raw && s.source != notice.source) || s.awaitsVideo)
            return;
          auto pts = CMSampleBufferGetPresentationTimeStamp(notice.sample.get());
          if (CMTIME_IS_NUMERIC(s.boundary) && CMTimeCompare(pts, s.boundary) < 0)
            return;
          if (CMTIME_IS_NUMERIC(s.lastEnd) && CMTimeCompare(pts, s.lastEnd) < 0)
            return;
          std::lock_guard<std::recursive_mutex> lock(deliveryMutex);
          if (deliveryClosed || cancelledSubscriptions.count(notice.subscriptionID))
            return;
          if (!s.raw)
            s.lastEnd = CMTimeAdd(pts, CMSampleBufferGetDuration(notice.sample.get()));
          s.handler(s.context, notice.sample.get());
        },
        [this] { return pendingCommands.load() != 0; });
    // Reentrant configuration edits close delivery immediately, but callback
    // resources remain alive until the running notification has returned.
    bool changed = false;
    for (auto &[id, record] : inputs) {
      if (!record.reconstructionPending)
        continue;
      stopMonitor();
      stopInput(id, record);
      record.reconstructionPending = false;
      if (record.enabled)
        openInput(record);
      changed = true;
    }
    if (changed) {
      rebuildMonitor();
      rebuildWatches();
      publishActiveInputs();
    }
  }
  bool hasRaw(LDTXAudioID id) const {
    for (auto &[key, s] : subscriptions)
      if (s->source == id && s->raw)
        return true;
    return false;
  }
  void drain() {
    for (auto &[id, r] : inputs)
      if (r.input) {
        auto &input = *r.input;
        Descriptor d;
        // Snapshot and cap each input's work. A live producer must not keep
        // this worker draining forever or grow the pending notice batch.
        constexpr uint64_t maximumDrainBlocks = 32;
        const auto rawBudget = std::min(maximumDrainBlocks, input.storage->rawQueue.available());
        for (uint64_t n = 0; n < rawBudget && input.storage->rawQueue.pop(d); ++n) {
          uint64_t ns = 0;
          if (hasRaw(id) && input.timestamps.map(d.time, input.rate, ns)) {
            std::vector<float> raw(size_t(d.frames) * input.channels);
            for (uint32_t c = 0; c < input.channels; ++c)
              for (uint32_t f = 0; f < d.frames; ++f)
                raw[size_t(f) * input.channels + c] = input.storage->plane(d, c)[f];
            input.storage->releaseRaw(d);
            publish(id, true, makeSample(raw.data(), d.frames, input.rate, input.channels, CMTimeMake(ns, 1000000000)));
          } else
            input.storage->releaseRaw(d);
        }
        const auto mixBudget = std::min(maximumDrainBlocks, input.storage->outputQueue.available());
        for (uint64_t n = 0; n < mixBudget && input.storage->outputQueue.pop(d); ++n) {
          uint64_t ns = 0;
          if (!input.timestamps.map(d.time, input.rate, ns)) {
            ++input.invalid;
            input.storage->releaseOutput(d);
            continue;
          }
          std::vector<float> raw(size_t(d.frames) * input.channels);
          float peak = 0;
          for (uint32_t c = 0; c < input.channels; ++c)
            for (uint32_t f = 0; f < d.frames; ++f) {
              auto v = input.storage->plane(d, c)[f];
              raw[size_t(f) * input.channels + c] = v;
              if (std::isfinite(v))
                peak = std::max(peak, std::abs(v));
            }
          input.storage->releaseOutput(d);
          publishPeak(id, true, peak, ns);
          try {
            // Device host times jitter by a few frames and drift slowly from
            // the host clock. Placing each block at its own host time left
            // one-frame holes, and a hole mutes the whole mixed block. Keep
            // contiguous source audio contiguous, follow the drift one frame
            // at a time, and re-anchor only on a real discontinuity.
            constexpr int64_t jitterFrames = 240;
            constexpr double driftSmoothing = 1.0 / 64;
            const bool sampleValid =
                (d.time.mFlags & kAudioTimeStampSampleTimeValid) && std::isfinite(d.time.mSampleTime);
            const auto anchor = Timeline::frameAt(ns);
            const auto error = anchor - input.normalizedEnd;
            const bool continuous =
                input.normalizedEnd >= 0 && std::llabs(error) <= jitterFrames &&
                (!sampleValid || !input.sourceSampleValid || d.time.mSampleTime == input.sourceSampleEnd);
            if (!continuous) {
              input.normalizer->reset();
              input.drift = 0;
            }
            auto normalized = input.normalizer->convert(raw.data(), d.frames);
            auto placement = anchor;
            if (continuous) {
              placement = input.normalizedEnd;
              input.drift += (double(error) - input.drift) * driftSmoothing;
              if (input.drift >= 1 && !normalized.empty()) {
                // Repeat one frame to cover the step forward.
                input.timeline.insert(normalized.data(), 1, placement);
                ++placement;
                input.drift -= 1;
              } else if (input.drift <= -1) {
                --placement;
                input.drift += 1;
              }
            }
            input.timeline.insert(normalized.data(), uint32_t(normalized.size() / 2), placement);
            input.normalizedEnd = placement + int64_t(normalized.size() / 2);
            input.sourceSampleValid = sampleValid;
            input.sourceSampleEnd = sampleValid ? d.time.mSampleTime + d.frames : 0;
          } catch (const LDTXAudioStatusError &e) {
            reportDevice(input.uid, e.status);
          }
        }
      }
  }
  void tick(uint64_t now) {
    if (stopping)
      return;
    if (!mixAnchor)
      mixAnchor = now;
    for (auto &[id, r] : inputs)
      if (r.input && (r.kind == 1 || r.kind == 2)) {
        auto &input = *r.input;
        if (!input.generatedStart)
          input.generatedStart = now;
        for (unsigned n = 0; n < 8; ++n) {
          auto ns = input.generatedStart + input.generatedFrames * 1000000000 / 48000;
          if (ns > now)
            break;
          LDTXAudioBufferList data(2, 1024);
          for (uint32_t f = 0; f < 1024; ++f) {
            double t = double(input.generatedFrames + f) / 48000;
            float value = r.kind == 1
                              ? float(0.25 * std::sin(2 * M_PI * (220 * t + 110 * std::fmod(t, 10) * std::fmod(t, 10))))
                              : 0;
            for (unsigned c = 0; c < 2; ++c)
              static_cast<float *>(data.get()->mBuffers[c].mData)[f] = value;
          }
          mach_timebase_info_data_t scale;
          mach_timebase_info(&scale);
          AudioTimeStamp stamp{};
          stamp.mHostTime = uint64_t(__uint128_t(ns) * scale.denom / scale.numer);
          stamp.mSampleTime = double(input.generatedFrames);
          stamp.mFlags = kAudioTimeStampHostTimeValid | kAudioTimeStampSampleTimeValid;
          input.storage->write(data.get(), stamp);
          input.generatedFrames += 1024;
        }
      }
    drain();
    for (auto it = buses.begin(); it != buses.end();) {
      if (it->second.removed && !isSubscribed(it->first)) {
        clearPeak(it->first, false);
        it = buses.erase(it);
      } else
        ++it;
    }
    for (auto &[id, b] : buses) {
      if (!b.deadline) {
        b.start = mixAnchor;
        if (now > mixAnchor + 200000000)
          b.rendered = uint64_t((__uint128_t(now - mixAnchor - 200000000) * 48000) / 1000000000) / 1024 * 1024;
        b.deadline = b.start + 200000000 + uint64_t(__uint128_t(b.rendered) * 1000000000 / 48000);
      }
      for (unsigned catchup = 0; catchup < 8 && now >= b.deadline; ++catchup) {
        constexpr uint32_t frames = 1024;
        const int64_t start = Timeline::frameAt(b.start) + int64_t(b.rendered);
        std::vector<float> mixed(frames * 2), source(frames * 2);
        for (size_t c = 0; c < b.routes.size(); ++c) {
          auto &route = b.routes[c];
          auto found = inputs.find(route.input);
          if (found == inputs.end() || !found->second.input)
            continue;
          auto &input = *found->second.input;
          bool valid = input.timeline.read(source.data(), frames, start);
          if (valid && b.gains)
            b.gains->mixInterleavedFloat32(int32_t(c), source.data(), mixed.data(), frames, 2, false);
        }
        b.master.applyGainInterleavedFloat32(0, mixed.data(), frames, 2);
        float peak = 0;
        for (float v : mixed)
          if (std::isfinite(v))
            peak = std::max(peak, std::abs(v));
        publishPeak(id, false, peak, b.start + uint64_t(__uint128_t(b.rendered) * 1000000000 / 48000));
        auto pts = CMTimeMake(start, 48000);
        b.rendered += frames;
        b.deadline = b.start + 200000000 + uint64_t(__uint128_t(b.rendered) * 1000000000 / 48000);
        publish(id, false, makeSample(mixed.data(), frames, 48000, 2, pts));
      }
    }
    deliver();
  }
  void publishPeak(LDTXAudioID id, bool raw, float level, uint64_t time) {
    std::lock_guard<std::mutex> lock(peakMutex);
    auto &reading = peaks[{id, raw}];
    if (level >= reading.level) {
      reading.level = level;
      reading.peakTime = time;
    }
    reading.latestLevel = level;
    reading.latestTime = time;
    if (level > 1)
      reading.lastOverload = time;
  }
  void clearPeak(LDTXAudioID id, bool raw) {
    std::lock_guard<std::mutex> lock(peakMutex);
    peaks.erase({id, raw});
  }
  bool shutdown() {
    stopping = true;
    if (!delivery.stopDiscardingPending())
      return false;
    clearWatches();
    if (!stopMonitor())
      return false;
    for (auto &[id, r] : inputs)
      if (!stopInput(id, r))
        return false;
    for (auto &[id, s] : subscriptions)
      s->active = false;
    subscriptions.clear();
    buses.clear();
    inputs.clear();
    {
      std::lock_guard<std::mutex> lock(peakMutex);
      peaks.clear();
    }
    // Stop completions run before the worker's batch ends.
    publishActiveInputs();
    monitorRoutes.clear();
    mixAnchor = 0;
    return true;
  }
  void completeStopWaiters() {
    auto waiters = std::move(stopWaiters);
    stopWaiters.clear();
    for (auto [handler, context] : waiters)
      if (handler)
        handler(context);
  }
};
extern "C" {
LDTXWorkspaceAudioEngine *LDTXAudioCreate(bool hardware) {
  try {
    return new LDTXWorkspaceAudioEngine(hardware);
  } catch (...) {
    return nullptr;
  }
}
void LDTXAudioDestroy(LDTXWorkspaceAudioEngine *e) {
  if (!e)
    return;
  // Each lock waits only for a handler already running on another thread. No
  // handler starts after this, so callers may free their contexts on return.
  {
    std::lock_guard<std::recursive_mutex> lock(e->deliveryMutex);
    e->deliveryClosed = true;
  }
  LDTXAudioSetErrorHandler(e, nullptr, nullptr);
  // Teardown stops Core Audio units on the worker, which can block while
  // coreaudiod is unresponsive. Join it from a separate control thread, which
  // also covers a subscriber that releases its last owner while being notified.
  std::thread([e] { delete e; }).detach();
}
void LDTXAudioSetErrorHandler(LDTXWorkspaceAudioEngine *e, LDTXAudioErrorHandler h, void *c) {
  std::lock_guard<std::recursive_mutex> lock(e->errorMutex);
  e->errorHandler = h;
  e->errorContext = c;
}
LDTXAudioID LDTXAudioAddInput(LDTXWorkspaceAudioEngine *e, const char *uid, uint32_t kind, double rate,
                              uint32_t channels) {
  std::string name = uid ? uid : "";
  LDTXAudioID id;
  {
    std::lock_guard<std::mutex> lock(e->mutex);
    auto [found, inserted] = e->inputIDs.try_emplace({name, kind}, 0);
    if (inserted)
      found->second = e->allocateID();
    id = found->second;
    e->enqueue([=] {
      e->stopping = false;
      e->delivery.restart();
      auto it = e->inputs.find(id);
      if (it != e->inputs.end()) {
        auto &r = it->second;
        if (!r.enabled) {
          r.enabled = true;
          r.rate = rate;
          r.channels = channels;
          if (r.reconstructionPending)
            return;
          e->openInput(r);
          e->rebuildWatches();
          // A pushed input accepts PCM as soon as any later call has run.
          e->publishActiveInputs();
        }
        return;
      }
      it = e->inputs.emplace(id, InputRecord{name, kind, rate, channels, 0, nullptr}).first;
      e->openInput(it->second);
      e->rebuildWatches();
      e->publishActiveInputs();
    });
  }
  e->wake.notify_one();
  return id;
}
bool LDTXAudioHasActiveInput(LDTXWorkspaceAudioEngine *e, const char *uid) {
  if (!uid || !*uid)
    return false;
  AudioObjectID device;
  {
    std::lock_guard<std::mutex> lock(e->activeMutex);
    auto found = e->activeDevices.find(uid);
    if (found == e->activeDevices.end())
      return false;
    device = found->second;
  }
  AudioObjectPropertyAddress address{kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal,
                                     kAudioObjectPropertyElementMain};
  UInt32 alive = 0;
  UInt32 size = sizeof(alive);
  return AudioObjectGetPropertyData(device, &address, 0, nullptr, &size, &alive) == noErr && alive != 0;
}
void LDTXAudioRemoveInput(LDTXWorkspaceAudioEngine *e, LDTXAudioID id) {
  e->post([=] {
    e->delivery.stopDiscardingPending();
    e->clearWatches();
    auto it = e->inputs.find(id);
    if (it != e->inputs.end()) {
      it->second.enabled = false;
      // Pushes are refused from here on, before any later call returns; the
      // worker would otherwise publish only after the rest of its batch.
      e->publishActiveInputs();
      if (e->delivery.isRunning()) {
        it->second.reconstructionPending = true;
        e->delivery.restart();
        return;
      }
      if (!e->stopMonitor() || !e->stopInput(id, it->second)) {
        e->rebuildWatches();
        e->delivery.restart();
        return;
      }
      e->reportDevice(it->second.uid, 0);
    }
    e->rebuildMonitor();
    e->rebuildWatches();
    e->delivery.restart();
  });
}
LDTXAudioID LDTXAudioCreateBus(LDTXWorkspaceAudioEngine *e) {
  auto id = e->allocateID();
  e->post([=] {
    e->stopping = false;
    e->delivery.restart();
    e->buses.try_emplace(id);
  });
  return id;
}
void LDTXAudioConfigureBus(LDTXWorkspaceAudioEngine *e, LDTXAudioID id, const LDTXAudioRoute *routes, uint32_t count,
                           float master) {
  std::vector<LDTXAudioRoute> copy;
  if (count)
    copy.assign(routes, routes + count);
  e->post([=] {
    auto it = e->buses.find(id);
    if (it == e->buses.end())
      return;
    auto &b = it->second;
    bool topology = b.routes.size() != copy.size();
    if (!topology)
      for (size_t i = 0; i < copy.size(); ++i)
        topology |= b.routes[i].input != copy[i].input;
    b.routes = copy;
    if (topology || !b.gains)
      b.gains = std::make_unique<LDTXAudioMixEngine>(std::max(1, int(count)));
    for (size_t i = 0; i < copy.size(); ++i)
      b.gains->setChannelGain(int(i), copy[i].connected ? copy[i].gain : 0);
    b.master.setChannelGain(0, std::isfinite(master) ? master : 0);
  });
}
void LDTXAudioRemoveBus(LDTXWorkspaceAudioEngine *e, LDTXAudioID id) {
  e->post([=] {
    auto it = e->buses.find(id);
    if (it == e->buses.end())
      return;
    if (e->isSubscribed(id))
      it->second.removed = true;
    else {
      e->clearPeak(id, false);
      e->buses.erase(it);
    }
  });
}
void LDTXAudioUpdateMonitorValues(LDTXWorkspaceAudioEngine *e, const LDTXAudioRoute *routes, uint32_t count,
                                  float master) {
  std::vector<LDTXAudioRoute> copy;
  for (uint32_t i = 0; i < count; ++i)
    copy.push_back(routes[i]);
  e->post([=] {
    if (!updateMonitorRouteGains(e->monitorRoutes, copy))
      return;
    e->monitorMaster = std::isfinite(master) ? master : 0;
    e->applyMonitorGains();
  });
}
void LDTXAudioConfigureMonitor(LDTXWorkspaceAudioEngine *e, const char *uid, const LDTXAudioRoute *routes,
                               uint32_t count, float master) {
  std::string name = uid ? uid : "";
  std::vector<LDTXAudioRoute> copy;
  for (uint32_t i = 0; i < count; ++i)
    if (routes[i].connected)
      copy.push_back(routes[i]);
  e->post([=] {
    bool topology = e->outputUID != name || copy.size() != e->monitorRoutes.size();
    if (!topology)
      for (size_t i = 0; i < copy.size(); ++i)
        topology |= copy[i].input != e->monitorRoutes[i].input;
    e->outputUID = name;
    e->monitorRoutes = copy;
    e->monitorMaster = std::isfinite(master) ? master : 0;
    if (topology || !e->monitor) {
      e->rebuildMonitor();
      e->rebuildWatches();
    } else
      e->applyMonitorGains();
  });
}
LDTXAudioID LDTXAudioSubscribe(LDTXWorkspaceAudioEngine *e, LDTXAudioID source, bool raw, LDTXAudioSampleHandler h,
                               void *c) {
  auto id = e->allocateID();
  e->post([=] { e->subscriptions[id] = std::make_shared<Subscription>(Subscription{source, raw, h, c, true}); });
  return id;
}
LDTXAudioID LDTXAudioSubscribeAtVideoBoundary(LDTXWorkspaceAudioEngine *e, LDTXAudioID source, LDTXAudioSampleHandler h,
                                              void *c) {
  auto id = e->allocateID();
  e->post([=] {
    auto s = std::make_shared<Subscription>(Subscription{source, false, h, c, true});
    s->awaitsVideo = true;
    e->subscriptions[id] = s;
  });
  return id;
}
void LDTXAudioSetVideoBoundary(LDTXWorkspaceAudioEngine *e, LDTXAudioID id, CMTime pts) {
  e->post([=] {
    auto it = e->subscriptions.find(id);
    if (it == e->subscriptions.end() || !CMTIME_IS_NUMERIC(pts))
      return;
    auto &s = *it->second;
    if (s.awaitsVideo) {
      s.boundary = pts;
      s.awaitsVideo = false;
    }
  });
}
void LDTXAudioSwitchSubscriptionSource(LDTXWorkspaceAudioEngine *e, LDTXAudioID id, LDTXAudioID source) {
  e->post([=] {
    auto it = e->subscriptions.find(id);
    if (it != e->subscriptions.end())
      it->second->source = source;
  });
}
void LDTXAudioUnsubscribe(LDTXWorkspaceAudioEngine *e, LDTXAudioID id) {
  {
    // Waits only for a notification already running on another thread.
    std::lock_guard<std::recursive_mutex> lock(e->deliveryMutex);
    e->cancelledSubscriptions.insert(id);
  }
  e->post([=] {
    auto it = e->subscriptions.find(id);
    if (it != e->subscriptions.end()) {
      it->second->active = false;
      e->subscriptions.erase(it);
    }
    std::lock_guard<std::recursive_mutex> lock(e->deliveryMutex);
    e->cancelledSubscriptions.erase(id);
  });
}
LDTXAudioPeakReading LDTXAudioConsumePeakReading(LDTXWorkspaceAudioEngine *e, LDTXAudioID id, bool raw) {
  std::lock_guard<std::mutex> lock(e->peakMutex);
  auto it = e->peaks.find({id, raw});
  if (it == e->peaks.end())
    return {};
  auto reading = it->second;
  it->second.level = 0;
  it->second.peakTime = 0;
  return reading;
}
float LDTXAudioConsumePeak(LDTXWorkspaceAudioEngine *e, LDTXAudioID id, bool raw) {
  return LDTXAudioConsumePeakReading(e, id, raw).level;
}
LDTXAudioStatistics LDTXAudioGetStatistics(LDTXWorkspaceAudioEngine *e, LDTXAudioID id) {
  return e->sync([=] {
    LDTXAudioStatistics s{};
    auto it = e->inputs.find(id);
    if (it != e->inputs.end() && it->second.input) {
      auto &i = *it->second.input;
      s.receivedFrames = i.storage->received;
      s.droppedFrames = i.storage->dropped;
      s.invalidTimestamps = i.invalid;
      s.renderErrors = i.errors;
      s.generation = i.generation;
      s.inputBufferFrames = i.quantum;
    }
    s.outputBufferFrames = e->monitor ? e->monitor->frames : 0;
    return s;
  });
}
void LDTXAudioStop(LDTXWorkspaceAudioEngine *e, LDTXAudioCompletion h, void *c) {
  {
    std::lock_guard<std::mutex> lock(e->mutex);
    // Inputs requested after this call are new inputs with new IDs.
    e->inputIDs.clear();
    e->enqueue([=] {
      e->stopWaiters.emplace_back(h, c);
      if (!e->shutdown())
        std::abort();
      e->completeStopWaiters();
    });
  }
  e->wake.notify_one();
}
bool LDTXAudioSubmitPCM(LDTXWorkspaceAudioEngine *e, LDTXAudioID id, const AudioBufferList *b,
                        const AudioTimeStamp *t) {
  // Only the deterministic hardware-disabled harness may inject PCM. No concurrent topology mutation.
  if (e->hardware || !t)
    return false;
  // Configuration calls only enqueue work, so wait for it before reading inputs.
  e->sync([] {});
  auto it = e->inputs.find(id);
  return it != e->inputs.end() && it->second.input && it->second.input->storage->write(b, *t);
}
static_assert(HALInput::pushedMaximumFrames == LDTX_AUDIO_PUSH_MAXIMUM_FRAMES);
bool LDTXAudioPushPCM(LDTXWorkspaceAudioEngine *e, LDTXAudioID id, const AudioBufferList *b, const AudioTimeStamp *t) {
  if (!b || !t)
    return false;
  std::shared_ptr<PCMStorage> storage;
  {
    std::lock_guard<std::mutex> lock(e->activeMutex);
    auto found = e->pushedStorage.find(id);
    if (found == e->pushedStorage.end())
      return false;
    storage = found->second;
  }
  return storage->write(b, *t);
}
void LDTXAudioAdvance(LDTXWorkspaceAudioEngine *e, uint64_t now) {
  e->sync([=] {
    if (!e->hardware)
      e->tick(now);
  });
}
}
