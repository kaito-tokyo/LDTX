// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
// SPDX-License-Identifier: Apache-2.0
#include "AudioBufferStorage.hpp"
#include "HALInput.hpp"
#include "LDTXAudioReceiver.h"
#include "LegacyAudioPrimitives.hpp"
#include "ReceiverPipeline.hpp"
#include "WorkspaceAudioEngine.h"
#define DOCTEST_CONFIG_IMPLEMENT_WITH_MAIN
#include "doctest/doctest.h"
#include <atomic>
#include <chrono>
#include <cstdint>
#include <iostream>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace {

auto defaultInputDevice() -> AudioDeviceID {
  AudioObjectPropertyAddress address{kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal,
                                     kAudioObjectPropertyElementMain};
  AudioDeviceID deviceID = kAudioObjectUnknown;
  UInt32 size = sizeof(deviceID);
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, nullptr, &size, &deviceID) != noErr) {
    return kAudioObjectUnknown;
  }
  return deviceID;
}

struct ReceiverLeaseTestState {
  LDTXAudioReceiverRef receiver = nullptr;
  std::atomic<uint64_t> callbacks{0};
  std::atomic_bool invalidBuffer{false};
};

void receiveAvailability(void *priv, uint32_t slot, uint64_t token) {
  auto &state = *static_cast<ReceiverLeaseTestState *>(priv);
  if (LDTXAudioReceiverAcquireBuffer(state.receiver, slot, token - 1)) {
    state.invalidBuffer.store(true, std::memory_order_relaxed);
    LDTXAudioReceiverReleaseBuffer(state.receiver, slot, token - 1);
  }
  if (!LDTXAudioReceiverAcquireBuffer(state.receiver, slot, token)) {
    state.invalidBuffer.store(true, std::memory_order_relaxed);
    return;
  }
  const AudioBufferList *buffer = LDTXAudioReceiverGetBufferData(state.receiver, slot, token);
  const AudioTimeStamp *timestamp = LDTXAudioReceiverGetBufferTimeStamp(state.receiver, slot, token);
  if (buffer == nullptr || buffer->mNumberBuffers == 0 || timestamp == nullptr) {
    state.invalidBuffer.store(true, std::memory_order_relaxed);
  }
  state.callbacks.fetch_add(1, std::memory_order_relaxed);
  LDTXAudioReceiverReleaseBuffer(state.receiver, slot, token);
}

} // namespace

TEST_CASE("LUB-1007: Disconnected monitor routes do not acquire an output device") {
  auto *engine = LDTXAudioCreate(true);
  REQUIRE(engine);
  std::vector<int32_t> statuses;
  LDTXAudioSetErrorHandler(
      engine,
      [](void *context, const char *source, int32_t status) {
        if (std::string(source) == "Monitor")
          static_cast<std::vector<int32_t> *>(context)->push_back(status);
      },
      &statuses);
  const auto input = LDTXAudioAddInput(engine, "monitor-route-test", 2, 48000, 2);
  LDTXAudioRoute route{input, 1, false};
  constexpr auto uid = "ldtx-test-nonexistent-monitor-output";
  // Configuration calls return before the worker applies them; GetStatistics
  // waits for every earlier call.
  LDTXAudioConfigureMonitor(engine, uid, &route, 1, 1);
  LDTXAudioGetStatistics(engine, input);
  REQUIRE(!statuses.empty());
  CHECK(statuses.back() == 0);

  route.connected = true;
  LDTXAudioConfigureMonitor(engine, uid, &route, 1, 1);
  LDTXAudioGetStatistics(engine, input);
  CHECK(statuses.back() != 0);

  route.connected = false;
  LDTXAudioConfigureMonitor(engine, uid, &route, 1, 1);
  LDTXAudioGetStatistics(engine, input);
  CHECK(statuses.back() == 0);
  LDTXAudioDestroy(engine);
}

TEST_CASE("LUB-1007: Resolve system default monitor output only when hardware testing is enabled") {
  // Opt in on a Mac with an output device; the ordinary CI run stays hardware-free.
  if (!std::getenv("LDTX_TEST_MONITOR_HARDWARE"))
    return;
  auto *engine = LDTXAudioCreate(true);
  REQUIRE(engine);
  LDTXAudioSetErrorHandler(
      engine,
      [](void *, const char *source, int32_t status) {
        if (status)
          std::cerr << source << ": Core Audio error " << status << '\n';
      },
      nullptr);
  auto input = LDTXAudioAddInput(engine, "monitor-silence", 2, 48000, 2);
  LDTXAudioRoute route{input, 1, true};
  LDTXAudioConfigureMonitor(engine, "", &route, 1, 1);
  CHECK(LDTXAudioGetStatistics(engine, input).outputBufferFrames > 0);
  if (auto *uid = std::getenv("LDTX_TEST_MONITOR_OUTPUT_UID")) {
    LDTXAudioConfigureMonitor(engine, uid, &route, 1, 1);
    CHECK(LDTXAudioGetStatistics(engine, input).outputBufferFrames > 0);
  }
  route.connected = false;
  LDTXAudioConfigureMonitor(engine, "", &route, 1, 1);
  route.connected = true;
  LDTXAudioConfigureMonitor(engine, "", &route, 1, 1);
  LDTXAudioConfigureMonitor(engine, "", nullptr, 0, 1);
  CHECK(LDTXAudioGetStatistics(engine, input).outputBufferFrames == 0);
  LDTXAudioDestroy(engine);
}

TEST_CASE("LUB-1007: Reuse Receiver slots after subscriber release") {
  if (std::getenv("LDTX_TEST_RECEIVER_HARDWARE") == nullptr) {
    return;
  }

  const AudioDeviceID deviceID = defaultInputDevice();
  REQUIRE(deviceID != kAudioObjectUnknown);
  auto *receiver = LDTXAudioReceiverCreate(deviceID);
  REQUIRE(receiver != nullptr);

  ReceiverLeaseTestState state{.receiver = receiver};
  REQUIRE(LDTXAudioReceiverAddAvailabilityCallback(receiver, receiveAvailability, &state));
  REQUIRE(LDTXAudioReceiverAddAvailabilityCallback(receiver, receiveAvailability, &state));
  REQUIRE(LDTXAudioReceiverRun(receiver) == noErr);

  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
  while (state.callbacks.load(std::memory_order_acquire) < 8 && std::chrono::steady_clock::now() < deadline) {
    std::this_thread::sleep_for(std::chrono::milliseconds(10));
  }

  CHECK_FALSE(state.invalidBuffer.load(std::memory_order_acquire));
  CHECK(state.callbacks.load(std::memory_order_acquire) >= 8);
  CHECK(LDTXAudioReceiverDestroy(receiver) == noErr);
}

TEST_CASE("LUB-1007: Bound stop retries and report the final failure") {
  for (unsigned failures = 0; failures <= 4; ++failures) {
    unsigned attempts = 0, waits = 0;
    auto status = retryStop([&] { return ++attempts <= failures ? -50 : 0; }, [&] { ++waits; });
    CHECK(attempts == std::min(failures + 1, 4u));
    CHECK(waits == attempts - 1);
    CHECK(status == (failures == 4 ? -50 : 0));
  }
}
static AudioTimeStamp timestamp(uint64_t ns, double frame = 0) {
  mach_timebase_info_data_t scale;
  mach_timebase_info(&scale);
  AudioTimeStamp t{};
  t.mHostTime = uint64_t(__uint128_t(ns) * scale.denom / scale.numer);
  t.mSampleTime = frame;
  t.mFlags = kAudioTimeStampHostTimeValid | kAudioTimeStampSampleTimeValid;
  return t;
}
struct Samples {
  std::vector<CMTime> pts;
  std::vector<std::vector<float>> pcm;
  static void receive(void *p, CMSampleBufferRef sample) {
    auto &s = *static_cast<Samples *>(p);
    s.pts.push_back(CMSampleBufferGetPresentationTimeStamp(sample));
    auto b = CMSampleBufferGetDataBuffer(sample);
    auto bytes = CMBlockBufferGetDataLength(b);
    s.pcm.emplace_back(bytes / sizeof(float));
    CHECK(!CMBlockBufferCopyDataBytes(b, 0, bytes, s.pcm.back().data()));
  }
};
TEST_CASE("LUB-1007: Read timestamped PCM from bounded ring storage") {
  PCMStorage ring(4, 1, 1); // Three slots.
  LDTXAudioBufferList buffer(1, 4);
  CHECK(reinterpret_cast<uintptr_t>(buffer.get()) % kAudioBufferAlignment == 0);
  LDTXAudioBufferList stereo(2, 4);
  for (UInt32 c = 0; c < stereo.get()->mNumberBuffers; ++c)
    CHECK(reinterpret_cast<uintptr_t>(stereo.get()->mBuffers[c].mData) % kAudioBufferAlignment == 0);
  auto *b = buffer.get();
  std::fill_n(static_cast<float *>(b->mBuffers[0].mData), 4, 0.25f);
  auto t = timestamp(1000000000);
  CHECK(ring.write(b, t));
  Descriptor first;
  CHECK(ring.outputQueue.pop(first));
  CHECK(reinterpret_cast<uintptr_t>(ring.plane(first, 0)) % kAudioBufferAlignment == 0);
  Descriptor raw;
  CHECK(ring.rawQueue.pop(raw));
  ring.releaseRaw(raw);
  CHECK(ring.acquireMonitor(first));
  ring.releaseOutput(first);
  for (int i = 0; i < 2; ++i) {
    CHECK(ring.write(b, t));
    Descriptor d;
    CHECK(ring.outputQueue.pop(d));
    ring.releaseOutput(d);
    CHECK(ring.rawQueue.pop(d));
    ring.releaseRaw(d);
  }
  CHECK(!ring.write(b, t)); // Output released, but Monitor still reading.
  CHECK(ring.plane(first, 0)[0] == 0.25f);
  ring.releaseMonitor(first);
  for (int i = 0; i < 3; ++i) {
    CHECK(ring.write(b, t));
    Descriptor d;
    CHECK(ring.outputQueue.pop(d));
    ring.releaseOutput(d);
    CHECK(ring.rawQueue.pop(d));
    ring.releaseRaw(d);
  }
  CHECK(!ring.acquireMonitor(first)); // Reused slot rejects stale weak descriptor.
  PCMStorage full(4, 1, 1);
  for (int i = 0; i < 3; ++i)
    CHECK(full.write(b, t));
  CHECK(!full.write(b, t));
  CHECK(full.dropped == 4);
}

namespace {
// Pushes `chunks` mono chunks of 1024 frames, each filled with its chunk number.
void pushChunks(HALInput &input, int first, int chunks) {
  LDTXAudioBufferList b(1, 1024);
  for (int i = first; i < first + chunks; ++i) {
    std::fill_n(static_cast<float *>(b.get()->mBuffers[0].mData), 1024, float(i));
    CHECK(input.storage->write(b.get(), timestamp(1000000000 + uint64_t(i) * 21333333, i * 1024.0)));
  }
}

// Renders `frames` frames from the monitor and returns them.
std::vector<float> renderMonitor(MonitorReader &reader, uint32_t frames) {
  LDTXAudioBufferList b(1, frames);
  AudioUnitRenderActionFlags flags = 0;
  CHECK(reader.read(&flags, frames, b.get()) == noErr);
  auto *p = static_cast<const float *>(b.get()->mBuffers[0].mData);
  return {p, p + frames};
}
} // namespace

TEST_CASE("Monitor holds a pushed stream back until it can play evenly") {
  HALInput input("pushed-monitor", 4, 48000, 1, false);
  MonitorReader reader(input);
  REQUIRE(reader.prefill == 3840);
  pushChunks(input, 1, 3);
  CHECK(renderMonitor(reader, 512) == std::vector<float>(512, 0.0f));
  pushChunks(input, 4, 1);
  auto played = renderMonitor(reader, 512);
  CHECK(played.front() == 1.0f);
  CHECK(played.back() == 1.0f);
}

TEST_CASE("Monitor plays a pushed stream through a late burst without a gap") {
  HALInput input("pushed-monitor-burst", 4, 48000, 1, false);
  MonitorReader reader(input);
  pushChunks(input, 1, 4);
  std::vector<float> played;
  for (int i = 0; i < 4; ++i) {
    auto block = renderMonitor(reader, 512);
    played.insert(played.end(), block.begin(), block.end());
  }
  // The producer stalls for 2048 frames, then catches up at once.
  pushChunks(input, 5, 2);
  for (int i = 0; i < 8; ++i) {
    auto block = renderMonitor(reader, 512);
    played.insert(played.end(), block.begin(), block.end());
  }
  REQUIRE(played.size() == 6144);
  for (size_t f = 0; f < played.size(); ++f)
    REQUIRE(played[f] == float(1 + f / 1024));
}

TEST_CASE("Monitor drops the oldest pushed audio once too much waits") {
  HALInput input("pushed-monitor-ceiling", 4, 48000, 1, false);
  MonitorReader reader(input);
  REQUIRE(reader.ceiling == 9600);
  pushChunks(input, 1, 12);
  auto played = renderMonitor(reader, 512);
  // 12288 frames waited; the oldest chunks go until less than one chunk past the prefill remains.
  CHECK(played.front() == 9.0f);
}

TEST_CASE("Monitor waits for a full prefill again after a pushed stream runs dry") {
  HALInput input("pushed-monitor-dry", 4, 48000, 1, false);
  MonitorReader reader(input);
  pushChunks(input, 1, 4);
  for (int i = 0; i < 8; ++i)
    CHECK(renderMonitor(reader, 512).front() == float(1 + i / 2));
  CHECK(renderMonitor(reader, 512) == std::vector<float>(512, 0.0f));
  pushChunks(input, 5, 1);
  CHECK(renderMonitor(reader, 512) == std::vector<float>(512, 0.0f));
  pushChunks(input, 6, 3);
  CHECK(renderMonitor(reader, 512).front() == 5.0f);
}

TEST_CASE("LUB-1007: Fixed PCM capacity rejects oversized blocks") {
  PCMStorage storage(kAudioMaxFramesPerBlock, 1, 1);
  LDTXAudioBufferList oversized(1, kAudioMaxFramesPerBlock);
  oversized.get()->mBuffers[0].mDataByteSize = (kAudioMaxFramesPerBlock + 1) * sizeof(float);
  CHECK_FALSE(storage.write(oversized.get(), timestamp(1000000000)));
  CHECK(storage.dropped == kAudioMaxFramesPerBlock + 1);
}
TEST_CASE("LUB-1007: Preserve complete PCM frames during concurrent writes and reads") {
  PCMStorage ring(16, 1, 64);
  std::atomic<bool> done{false};
  std::thread writer([&] {
    LDTXAudioBufferList b(1, 16);
    for (int i = 0; i < 50000; ++i) {
      std::fill_n(static_cast<float *>(b.get()->mBuffers[0].mData), 16, float(i));
      ring.write(b.get(), timestamp(i));
    }
    done = true;
  });
  std::thread reader([&] {
    Descriptor d;
    while (!done || ring.outputQueue.available()) {
      if (ring.outputQueue.pop(d)) {
        auto p = ring.plane(d, 0);
        for (int f = 1; f < 16; ++f)
          CHECK(p[f] == p[0]);
        ring.releaseOutput(d);
      }
    }
  });
  std::thread monitor([&] {
    Descriptor d;
    while (!done || ring.monitorQueue.available()) {
      if (ring.monitorQueue.pop(d) && ring.acquireMonitor(d)) {
        auto p = ring.plane(d, 0);
        for (int f = 1; f < 16; ++f)
          CHECK(p[f] == p[0]);
        ring.releaseMonitor(d);
      }
    }
  });
  std::thread raw([&] {
    Descriptor d;
    while (!done || ring.rawQueue.available()) {
      if (ring.rawQueue.pop(d)) {
        auto p = ring.plane(d, 0);
        for (int f = 1; f < 16; ++f)
          CHECK(p[f] == p[0]);
        ring.releaseRaw(d);
      }
    }
  });
  writer.join();
  reader.join();
  monitor.join();
  raw.join();
}
TEST_CASE("LUB-1007: Map valid device timestamps to sample-aligned host time") {
  TimestampMapper mapper;
  uint64_t ns;
  AudioTimeStamp t{};
  t.mFlags = kAudioTimeStampSampleTimeValid;
  t.mSampleTime = 0;
  CHECK(!mapper.map(t, 48000, ns));
  t = timestamp(1000000000, 48000);
  CHECK(mapper.map(t, 48000, ns));
  CHECK(ns == 1000000000);
  t.mFlags = kAudioTimeStampSampleTimeValid;
  t.mSampleTime = 96000;
  CHECK(mapper.map(t, 48000, ns));
  CHECK(ns == 2000000000);
  CHECK(!mapper.map(t, 44100, ns));
  Timeline timeline;
  std::vector<float> samples(2048, 0.25), out(2048);
  timeline.insert(samples.data(), 1024, 48000);
  CHECK(timeline.read(out.data(), 1024, 48000));
  CHECK(!timeline.read(out.data(), 1024, 48001));
  timeline.insert(samples.data(), 1024, 48000 + 240000);
  CHECK(!timeline.read(out.data(), 1024, 48000));
}
TEST_CASE("LUB-1007: Normalize source audio into 48000 Hz PCM") {
  for (double rate : {44100., 48000.}) {
    Normalizer converter(rate, 1);
    std::vector<float> input(1024, 0.25);
    size_t total = 0;
    for (int n = 0; n < 10; ++n) {
      auto out = converter.convert(input.data(), 1024);
      total += out.size() / 2;
      CHECK(!out.empty());
      for (size_t i = 0; i < out.size(); i += 2)
        CHECK(std::abs(out[i] - out[i + 1]) < 1e-6);
    }
    CHECK(std::abs(double(total) - 10240 * 48000 / rate) < 128);
  }
}
TEST_CASE("LUB-1007: A delayed meter read retains the last overload's audio time independently of the maximum") {
  auto e = LDTXAudioCreate(false);
  auto input = LDTXAudioAddInput(e, "A", 3, 48000, 1);
  auto bus = LDTXAudioCreateBus(e);
  LDTXAudioRoute route{input, 1, true};
  LDTXAudioConfigureBus(e, bus, &route, 1, 1);
  constexpr uint64_t start = 1000000000, block = 1000000000ull * 1024 / 48000;
  LDTXAudioAdvance(e, start);
  CHECK(LDTXAudioConsumePeakReading(e, input, true).latestTime == 0);
  LDTXAudioBufferList buffer(1, 1024);
  auto submit = [&](int n, float level) {
    auto t = timestamp(start + n * block, n * 1024);
    std::fill_n(static_cast<float *>(buffer.get()->mBuffers[0].mData), 1024, level);
    CHECK(LDTXAudioSubmitPCM(e, input, buffer.get(), &t));
  };
  submit(0, 1.5f);
  submit(1, 1.25f);
  submit(2, 0);
  LDTXAudioAdvance(e, start + 250000000);
  for (bool raw : {true, false}) {
    auto id = raw ? input : bus;
    auto reading = LDTXAudioConsumePeakReading(e, id, raw);
    CHECK(reading.level == 1.5f);
    CHECK(reading.peakTime == start);
    // The input timestamp makes a round trip through integer Mach ticks.
    CHECK(std::abs(int64_t(reading.lastOverload) - int64_t(start + block)) < 100);
    CHECK(reading.latestLevel == 0);
    CHECK(std::abs(int64_t(reading.latestTime) - int64_t(start + 2 * block)) < 100);
    auto next = LDTXAudioConsumePeakReading(e, id, raw);
    CHECK(next.peakTime == 0);
    CHECK(next.lastOverload == reading.lastOverload);
    CHECK(next.latestTime == reading.latestTime);
  }
  // A reconnected source may reuse its ID but has not delivered any new samples.
  LDTXAudioRemoveInput(e, input);
  LDTXAudioRemoveBus(e, bus);
  CHECK(LDTXAudioAddInput(e, "A", 3, 48000, 1) == input);
  LDTXAudioAdvance(e, start + 300000000);
  CHECK(LDTXAudioConsumePeakReading(e, input, true).latestTime == 0);
  CHECK(LDTXAudioConsumePeakReading(e, input, true).lastOverload == 0);
  CHECK(LDTXAudioConsumePeakReading(e, bus, false).latestTime == 0);
  LDTXAudioDestroy(e);
}
TEST_CASE("LUB-1007: Mix logical routes with independent gains and publish timed samples") {
  auto e = LDTXAudioCreate(false);
  CHECK(e);
  auto a = LDTXAudioAddInput(e, "A", 3, 48000, 1), b = LDTXAudioAddInput(e, "B", 3, 48000, 1);
  CHECK(a == LDTXAudioAddInput(e, "A", 3, 48000, 1));
  auto bus = LDTXAudioCreateBus(e);
  LDTXAudioRoute routes[] = {{a, 2, true}, {b, 2, true}};
  LDTXAudioConfigureBus(e, bus, routes, 2, 2);
  Samples mixed, raw;
  auto token = LDTXAudioSubscribe(e, bus, false, Samples::receive, &mixed);
  LDTXAudioSubscribe(e, a, true, Samples::receive, &raw);
  constexpr uint64_t start = 1000000000;
  LDTXAudioAdvance(e, start);
  LDTXAudioBufferList buffer(1, 1024);
  auto *pcm = static_cast<float *>(buffer.get()->mBuffers[0].mData);
  auto t = timestamp(start);
  std::fill_n(pcm, 1024, 0.125f);
  CHECK(LDTXAudioSubmitPCM(e, a, buffer.get(), &t));
  std::fill_n(pcm, 1024, -0.125f);
  CHECK(LDTXAudioSubmitPCM(e, b, buffer.get(), &t));
  LDTXAudioAdvance(e, start + 199999999);
  CHECK(mixed.pts.empty());
  CHECK(raw.pcm.size() == 1);
  CHECK(raw.pcm[0][0] == 0.125);
  LDTXAudioAdvance(e, start + 200000000);
  CHECK(mixed.pts.size() == 1);
  for (auto v : mixed.pcm[0])
    CHECK(v == 0);
  CHECK(LDTXAudioConsumePeak(e, bus, false) == 0);
  CHECK(LDTXAudioConsumePeak(e, a, true) == 0.125);
  CHECK(LDTXAudioConsumePeak(e, a, true) == 0);
  routes[1].connected = false;
  LDTXAudioConfigureBus(e, bus, routes, 2, 2);
  t = timestamp(start + 1000000000ull * 1024 / 48000, 1024);
  std::fill_n(pcm, 1024, 0.125f);
  CHECK(LDTXAudioSubmitPCM(e, a, buffer.get(), &t));
  LDTXAudioAdvance(e, start + 200000000 + 1000000000ull * 1024 / 48000);
  CHECK(mixed.pcm.back().back() == 0.5f); // Device x2, then Master x2.
  LDTXAudioAdvance(e, start + 400000000);
  CHECK(mixed.pts.size() == 10); // At most eight catch-up blocks.
  for (size_t i = 1; i < mixed.pts.size(); ++i)
    CHECK(CMTimeCompare(mixed.pts[i - 1], mixed.pts[i]) < 0);
  for (float v : mixed.pcm.back())
    CHECK(v == 0); // Deadline loss mutes the whole missing input block.
  LDTXAudioUnsubscribe(e, token);
  auto count = mixed.pts.size();
  LDTXAudioAdvance(e, start + 500000000);
  CHECK(mixed.pts.size() == count);
  LDTXAudioDestroy(e);
  e = LDTXAudioCreate(false);
  bus = LDTXAudioCreateBus(e);
  Samples silence;
  LDTXAudioSubscribe(e, bus, false, Samples::receive, &silence);
  LDTXAudioAdvance(e, start);
  LDTXAudioAdvance(e, start + 200000000);
  CHECK(silence.pcm.size() == 1);
  for (float v : silence.pcm[0])
    CHECK(v == 0);
  LDTXAudioDestroy(e);
}
TEST_CASE("LUB-1007: Start audio delivery at the accepted video boundary") {
  auto e = LDTXAudioCreate(false);
  auto bus = LDTXAudioCreateBus(e);
  Samples output;
  auto subscription = LDTXAudioSubscribeAtVideoBoundary(e, bus, Samples::receive, &output);
  constexpr uint64_t start = 2000000000;
  LDTXAudioAdvance(e, start);
  LDTXAudioAdvance(e, start + 200000000);
  CHECK(output.pts.empty());
  LDTXAudioSetVideoBoundary(e, subscription, CMTimeMake(start + 10000000, 1000000000));
  LDTXAudioAdvance(e, start + 222000000);
  CHECK(output.pts.size() == 1);
  auto previous = output.pts.back();
  auto next = LDTXAudioCreateBus(e);
  LDTXAudioSwitchSubscriptionSource(e, subscription, next);
  LDTXAudioAdvance(e, start + 244000000);
  CHECK(output.pts.size() == 2);
  CHECK(CMTimeCompare(CMTimeSubtract(output.pts.back(), previous), CMTimeMake(1024, 48000)) == 0);
  LDTXAudioUnsubscribe(e, subscription);
  LDTXAudioAdvance(e, start + 300000000);
  CHECK(output.pts.size() == 2);
  auto input = LDTXAudioAddInput(e, "reconnect", 3, 48000, 1);
  auto before = LDTXAudioGetStatistics(e, input).generation;
  LDTXAudioRemoveInput(e, input);
  CHECK(input == LDTXAudioAddInput(e, "reconnect", 3, 48000, 1));
  CHECK(LDTXAudioGetStatistics(e, input).generation == before + 1);
  LDTXAudioDestroy(e);
}
TEST_CASE("Keep a removed bus rendering until its subscriber switches away") {
  // A shared bus can be removed before its subscriber's switch arrives when
  // a gain edit replaces it. Every block must still reach the subscriber.
  auto e = LDTXAudioCreate(false);
  auto bus = LDTXAudioCreateBus(e);
  Samples output;
  auto subscription = LDTXAudioSubscribe(e, bus, false, Samples::receive, &output);
  constexpr uint64_t start = 3000000000;
  constexpr uint64_t block = 1000000000ull * 1024 / 48000 + 1;
  LDTXAudioAdvance(e, start);
  LDTXAudioAdvance(e, start + 200000000);
  CHECK(output.pts.size() == 1);
  auto next = LDTXAudioCreateBus(e);
  LDTXAudioAdvance(e, start + 200000000 + block);
  LDTXAudioRemoveBus(e, bus);
  LDTXAudioAdvance(e, start + 200000000 + 2 * block);
  LDTXAudioSwitchSubscriptionSource(e, subscription, next);
  LDTXAudioAdvance(e, start + 200000000 + 3 * block);
  LDTXAudioAdvance(e, start + 200000000 + 4 * block);
  CHECK(output.pts.size() == 5);
  for (size_t i = 1; i < output.pts.size(); ++i)
    CHECK(CMTimeCompare(CMTimeSubtract(output.pts[i], output.pts[i - 1]), CMTimeMake(1024, 48000)) == 0);
  LDTXAudioUnsubscribe(e, subscription);
  LDTXAudioDestroy(e);
}
namespace {
struct SwitchingSamples {
  Samples samples;
  LDTXWorkspaceAudioEngine *engine = nullptr;
  LDTXAudioID subscription = 0, next = 0;
  bool switched = false;
  static void receive(void *p, CMSampleBufferRef sample) {
    auto &s = *static_cast<SwitchingSamples *>(p);
    Samples::receive(&s.samples, sample);
    if (!s.switched) {
      s.switched = true;
      LDTXAudioSwitchSubscriptionSource(s.engine, s.subscription, s.next);
    }
  }
};
} // namespace
TEST_CASE("Deliver every block when a switch arrives during delivery") {
  // A gain edit can post the switch while a tick's notices are still being
  // delivered. The rest of the batch is deferred and must not be lost.
  auto e = LDTXAudioCreate(false);
  auto bus = LDTXAudioCreateBus(e);
  auto next = LDTXAudioCreateBus(e);
  SwitchingSamples output;
  output.engine = e;
  output.next = next;
  constexpr uint64_t start = 3000000000;
  constexpr uint64_t block = 1000000000ull * 1024 / 48000 + 1;
  LDTXAudioAdvance(e, start);
  output.subscription = LDTXAudioSubscribe(e, bus, false, SwitchingSamples::receive, &output);
  LDTXAudioAdvance(e, start + 200000000 + 3 * block);
  LDTXAudioAdvance(e, start + 200000000 + 4 * block);
  LDTXAudioAdvance(e, start + 200000000 + 5 * block);
  auto &pts = output.samples.pts;
  REQUIRE(pts.size() >= 2);
  for (size_t i = 1; i < pts.size(); ++i)
    CHECK(CMTimeCompare(CMTimeSubtract(pts[i], pts[i - 1]), CMTimeMake(1024, 48000)) == 0);
  LDTXAudioUnsubscribe(e, output.subscription);
  LDTXAudioDestroy(e);
}
TEST_CASE("Mix every input block through host time jitter and clock drift") {
  // A USB microphone delivers contiguous sample times, but its host times
  // jitter by a few frames and drift slowly against the host clock. Neither
  // may leave a hole that mutes a whole mixed block.
  auto e = LDTXAudioCreate(false);
  auto input = LDTXAudioAddInput(e, "jitter", 3, 48000, 1);
  auto bus = LDTXAudioCreateBus(e);
  LDTXAudioRoute route{input, 1, true};
  LDTXAudioConfigureBus(e, bus, &route, 1, 1);
  Samples mixed;
  auto token = LDTXAudioSubscribe(e, bus, false, Samples::receive, &mixed);
  constexpr uint64_t start = 1000000000;
  constexpr uint32_t frames = 512;
  LDTXAudioAdvance(e, start);
  LDTXAudioBufferList buffer(1, frames);
  std::fill_n(static_cast<float *>(buffer.get()->mBuffers[0].mData), frames, 0.25f);
  for (uint64_t n = 0; n < 400; ++n) {
    // About 100 ppm of drift, plus a 40 us spike on every 37th buffer.
    auto ideal = start + n * frames * 1000000000 / 48000;
    auto ns = ideal + ideal / 10000 - start / 10000 + (n % 37 == 36 ? 40000 : 0);
    auto stamp = timestamp(ns, double(n * frames));
    CHECK(LDTXAudioSubmitPCM(e, input, buffer.get(), &stamp));
    LDTXAudioAdvance(e, ns + 1000000);
  }
  REQUIRE(mixed.pcm.size() > 150);
  size_t silent = 0;
  // The first blocks precede the input and the last may outrun it.
  for (size_t i = 2; i + 2 < mixed.pcm.size(); ++i)
    silent += std::count(mixed.pcm[i].begin(), mixed.pcm[i].end(), 0.0f) != 0;
  CHECK(silent == 0);
  LDTXAudioUnsubscribe(e, token);
  LDTXAudioDestroy(e);
}
TEST_CASE("Place input at its host time after a sample time discontinuity") {
  auto e = LDTXAudioCreate(false);
  auto input = LDTXAudioAddInput(e, "gap", 3, 48000, 1);
  auto bus = LDTXAudioCreateBus(e);
  LDTXAudioRoute route{input, 1, true};
  LDTXAudioConfigureBus(e, bus, &route, 1, 1);
  Samples mixed;
  auto token = LDTXAudioSubscribe(e, bus, false, Samples::receive, &mixed);
  constexpr uint64_t start = 1000000000;
  constexpr uint64_t block = 1000000000ull * 1024 / 48000;
  LDTXAudioAdvance(e, start);
  LDTXAudioBufferList buffer(1, 1024);
  std::fill_n(static_cast<float *>(buffer.get()->mBuffers[0].mData), 1024, 0.25f);
  auto stamp = timestamp(start, 0);
  CHECK(LDTXAudioSubmitPCM(e, input, buffer.get(), &stamp));
  // The device skipped two blocks: both clocks jump past them.
  stamp = timestamp(start + 3 * block, 3 * 1024);
  CHECK(LDTXAudioSubmitPCM(e, input, buffer.get(), &stamp));
  LDTXAudioAdvance(e, start + 200000000 + 4 * block + 1);
  REQUIRE(mixed.pcm.size() >= 4);
  CHECK(mixed.pcm[0].front() != 0);
  CHECK(mixed.pcm[1].front() == 0);
  CHECK(mixed.pcm[2].front() == 0);
  CHECK(mixed.pcm[3].front() != 0);
  LDTXAudioUnsubscribe(e, token);
  LDTXAudioDestroy(e);
}
TEST_CASE("LUB-1007: Keep retained raw audio samples valid after input callbacks return") {
  auto e = LDTXAudioCreate(false);
  auto input = LDTXAudioAddInput(e, "retained", 3, 48000, 1);
  CMSampleBufferRef retained = nullptr;
  auto token = LDTXAudioSubscribe(
      e, input, true,
      [](void *context, CMSampleBufferRef sample) {
        auto &saved = *static_cast<CMSampleBufferRef *>(context);
        if (!saved) {
          CFRetain(sample);
          saved = sample;
        }
      },
      &retained);
  LDTXAudioBufferList buffer(1, 1024);
  for (uint64_t n = 0; n < 500; ++n) {
    std::fill_n(static_cast<float *>(buffer.get()->mBuffers[0].mData), 1024, float(n));
    auto ns = 1000000000 + n * 1024 * 1000000000 / 48000;
    auto stamp = timestamp(ns, double(n * 1024));
    CHECK(LDTXAudioSubmitPCM(e, input, buffer.get(), &stamp));
    LDTXAudioAdvance(e, ns);
  }
  CHECK(retained);
  LDTXAudioUnsubscribe(e, token);
  LDTXAudioDestroy(e);
  float first = -1;
  CHECK(!CMBlockBufferCopyDataBytes(CMSampleBufferGetDataBuffer(retained), 0, sizeof(first), &first));
  CHECK(first == 0);
  CFRelease(retained);
}
TEST_CASE("LUB-1007: Wait for in-flight delivery before unsubscribe completes") {
  auto e = LDTXAudioCreate(false);
  auto bus = LDTXAudioCreateBus(e);
  struct State {
    std::atomic<bool> entered{false}, release{false}, cancelled{false};
    std::atomic<unsigned> calls{0};
  } state;
  auto token = LDTXAudioSubscribe(
      e, bus, false,
      [](void *context, CMSampleBufferRef) {
        auto &s = *static_cast<State *>(context);
        ++s.calls;
        s.entered = true;
        while (!s.release.load())
          std::this_thread::yield();
      },
      &state);
  LDTXAudioAdvance(e, 1000000000);
  std::thread advance([&] { LDTXAudioAdvance(e, 1200000000); });
  while (!state.entered.load())
    std::this_thread::yield();
  std::thread cancel([&] {
    LDTXAudioUnsubscribe(e, token);
    state.cancelled = true;
  });
  CHECK(!state.cancelled.load());
  state.release = true;
  advance.join();
  cancel.join();
  CHECK(state.cancelled.load());
  LDTXAudioAdvance(e, 1400000000);
  CHECK(state.calls.load() == 1);
  LDTXAudioDestroy(e);
}
TEST_CASE("Configuration calls return while the worker is blocked and the stall is reported") {
  auto e = LDTXAudioCreate(false);
  struct State {
    std::atomic<bool> entered{false}, release{false};
    std::mutex mutex;
    std::vector<int32_t> engineStatuses;
  } state;
  LDTXAudioSetErrorHandler(
      e,
      [](void *context, const char *source, int32_t status) {
        auto &s = *static_cast<State *>(context);
        if (std::string(source) != "Engine")
          return;
        std::lock_guard<std::mutex> lock(s.mutex);
        s.engineStatuses.push_back(status);
      },
      &state);
  auto bus = LDTXAudioCreateBus(e);
  LDTXAudioSubscribe(
      e, bus, false,
      [](void *context, CMSampleBufferRef) {
        auto &s = *static_cast<State *>(context);
        s.entered = true;
        while (!s.release.load())
          std::this_thread::yield();
      },
      &state);
  LDTXAudioAdvance(e, 1000000000);
  // The subscriber blocks the worker in the same way as a Core Audio call
  // waiting for coreaudiod.
  std::thread advance([&] { LDTXAudioAdvance(e, 1200000000); });
  while (!state.entered.load())
    std::this_thread::yield();

  auto started = std::chrono::steady_clock::now();
  auto input = LDTXAudioAddInput(e, "blocked", 3, 48000, 1);
  CHECK(input == LDTXAudioAddInput(e, "blocked", 3, 48000, 1));
  auto next = LDTXAudioCreateBus(e);
  CHECK(next != bus);
  CHECK(next != input);
  LDTXAudioRoute route{input, 1, true};
  LDTXAudioConfigureBus(e, next, &route, 1, 1);
  LDTXAudioConfigureMonitor(e, "", &route, 1, 1);
  LDTXAudioUpdateMonitorValues(e, &route, 1, 1);
  auto subscription = LDTXAudioSubscribe(e, next, false, Samples::receive, nullptr);
  LDTXAudioSetVideoBoundary(e, subscription, CMTimeMake(0, 1));
  LDTXAudioSwitchSubscriptionSource(e, subscription, bus);
  LDTXAudioRemoveBus(e, next);
  LDTXAudioRemoveInput(e, input);
  CHECK(!LDTXAudioHasActiveInput(e, "blocked"));
  CHECK(std::chrono::steady_clock::now() - started < std::chrono::milliseconds(500));

  auto reported = [&] {
    std::lock_guard<std::mutex> lock(state.mutex);
    return !state.engineStatuses.empty();
  };
  auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
  while (!reported() && std::chrono::steady_clock::now() < deadline)
    std::this_thread::sleep_for(std::chrono::milliseconds(50));
  {
    std::lock_guard<std::mutex> lock(state.mutex);
    REQUIRE(state.engineStatuses.size() == 1);
    CHECK(state.engineStatuses[0] == kAudioHardwareNotRunningError);
  }

  state.release = true;
  advance.join();
  LDTXAudioUnsubscribe(e, subscription);
  // The input opened and closed in call order, so reopening it is generation 2.
  CHECK(input == LDTXAudioAddInput(e, "blocked", 3, 48000, 1));
  CHECK(LDTXAudioGetStatistics(e, input).generation == 2);
  deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
  auto recovered = [&] {
    std::lock_guard<std::mutex> lock(state.mutex);
    return state.engineStatuses.size() == 2;
  };
  while (!recovered() && std::chrono::steady_clock::now() < deadline)
    std::this_thread::sleep_for(std::chrono::milliseconds(50));
  {
    std::lock_guard<std::mutex> lock(state.mutex);
    REQUIRE(state.engineStatuses.size() == 2);
    CHECK(state.engineStatuses[1] == 0);
  }
  LDTXAudioDestroy(e);
}
struct BlockedWorker {
  std::atomic<bool> entered{false}, release{false}, finished{false};
  std::atomic<unsigned> cancelledCalls{0}, liveCalls{0}, errors{0};
  // A stop completion runs on the worker outside sample and error handlers,
  // so blocking it stands in for a Core Audio call waiting for coreaudiod.
  static void block(void *context) {
    auto &s = *static_cast<BlockedWorker *>(context);
    s.entered = true;
    while (!s.release.load())
      std::this_thread::yield();
    s.finished = true;
  }
  void waitUntilBlocked() {
    while (!entered.load())
      std::this_thread::yield();
  }
  void releaseAndWait() {
    release = true;
    while (!finished.load())
      std::this_thread::yield();
  }
};
TEST_CASE("Unsubscribe returns while the worker is blocked and stops later notifications") {
  auto e = LDTXAudioCreate(false);
  BlockedWorker state;
  LDTXAudioStop(e, BlockedWorker::block, &state);
  state.waitUntilBlocked();
  auto bus = LDTXAudioCreateBus(e);
  auto cancelled = LDTXAudioSubscribe(
      e, bus, false, [](void *context, CMSampleBufferRef) { ++static_cast<BlockedWorker *>(context)->cancelledCalls; },
      &state);
  LDTXAudioSubscribe(
      e, bus, false, [](void *context, CMSampleBufferRef) { ++static_cast<BlockedWorker *>(context)->liveCalls; },
      &state);

  auto started = std::chrono::steady_clock::now();
  LDTXAudioUnsubscribe(e, cancelled);
  CHECK(std::chrono::steady_clock::now() - started < std::chrono::milliseconds(500));

  state.releaseAndWait();
  LDTXAudioAdvance(e, 1000000000);
  LDTXAudioAdvance(e, 1200000000);
  CHECK(state.liveCalls.load() > 0);
  CHECK(state.cancelledCalls.load() == 0);
  LDTXAudioDestroy(e);
}
TEST_CASE("Destroy returns while the worker is blocked and closes every handler") {
  auto e = LDTXAudioCreate(false);
  BlockedWorker state;
  LDTXAudioSetErrorHandler(
      e, [](void *context, const char *, int32_t) { ++static_cast<BlockedWorker *>(context)->errors; }, &state);
  LDTXAudioStop(e, BlockedWorker::block, &state);
  state.waitUntilBlocked();
  auto bus = LDTXAudioCreateBus(e);
  LDTXAudioSubscribe(
      e, bus, false, [](void *context, CMSampleBufferRef) { ++static_cast<BlockedWorker *>(context)->liveCalls; },
      &state);

  auto started = std::chrono::steady_clock::now();
  LDTXAudioDestroy(e);
  CHECK(std::chrono::steady_clock::now() - started < std::chrono::milliseconds(500));
  // Stay blocked past the two-second stall report, which must not reach the
  // handler that Destroy closed.
  std::this_thread::sleep_for(std::chrono::milliseconds(2500));
  CHECK(state.errors.load() == 0);
  state.releaseAndWait();
  CHECK(state.liveCalls.load() == 0);
}
TEST_CASE("LUB-1007: Keep audio consumers independent under backlog") {
  auto e = LDTXAudioCreate(false);
  auto a = LDTXAudioAddInput(e, "backlogged", 3, 48000, 1);
  auto b = LDTXAudioAddInput(e, "healthy", 3, 48000, 1);
  Samples rawA, rawB, mixed;
  LDTXAudioSubscribe(e, a, true, Samples::receive, &rawA);
  LDTXAudioSubscribe(e, b, true, Samples::receive, &rawB);
  auto bus = LDTXAudioCreateBus(e);
  LDTXAudioRoute route{b, 1, true};
  LDTXAudioConfigureBus(e, bus, &route, 1, 1);
  LDTXAudioSubscribe(e, bus, false, Samples::receive, &mixed);
  constexpr uint64_t start = 1000000000;
  LDTXAudioAdvance(e, start);
  LDTXAudioBufferList block(1, 1024);
  std::fill_n(static_cast<float *>(block.get()->mBuffers[0].mData), 1024, 0.25f);
  for (unsigned n = 0; n < 100; ++n) {
    auto t = timestamp(start + n * 1024ull * 1000000000 / 48000);
    CHECK(LDTXAudioSubmitPCM(e, a, block.get(), &t));
  }
  auto t = timestamp(start);
  CHECK(LDTXAudioSubmitPCM(e, b, block.get(), &t));
  LDTXAudioAdvance(e, start + 200000000);
  CHECK(rawA.pcm.size() == 32);
  CHECK(rawB.pcm.size() == 1);
  CHECK(mixed.pcm.size() == 1);
  CHECK(mixed.pcm[0].back() == 0.25f);
  LDTXAudioAdvance(e, start + 200000000);
  CHECK(rawA.pcm.size() == 64);
  LDTXAudioDestroy(e);
}
TEST_CASE("LUB-1007: Keep unaffected inputs running when one input fails") {
  auto e = LDTXAudioCreate(false);
  auto bad = LDTXAudioAddInput(e, "fault", 3, 48000, 1), good = LDTXAudioAddInput(e, "good", 3, 48000, 1);
  auto bus = LDTXAudioCreateBus(e);
  LDTXAudioRoute routes[] = {{bad, 1, true}, {good, 1, true}};
  LDTXAudioConfigureBus(e, bus, routes, 2, 1);
  Samples mix, raw;
  LDTXAudioSubscribe(e, bus, false, Samples::receive, &mix);
  LDTXAudioSubscribe(e, bad, true, Samples::receive, &raw);
  constexpr uint64_t start = 1000000000;
  LDTXAudioAdvance(e, start);
  LDTXAudioBufferList data(1, 1024);
  std::fill_n(static_cast<float *>(data.get()->mBuffers[0].mData), 1024, 0.25f);
  AudioTimeStamp invalid{};
  CHECK(LDTXAudioSubmitPCM(e, bad, data.get(), &invalid));
  auto t = timestamp(start);
  CHECK(LDTXAudioSubmitPCM(e, good, data.get(), &t));
  LDTXAudioAdvance(e, start + 200000000);
  CHECK(raw.pcm.empty());
  CHECK(mix.pcm[0].back() == 0.25f);
  CHECK(LDTXAudioGetStatistics(e, bad).invalidTimestamps == 1);
  auto goodGeneration = LDTXAudioGetStatistics(e, good).generation;
  LDTXAudioRemoveInput(e, bad);
  CHECK(bad == LDTXAudioAddInput(e, "fault", 3, 44100, 2));
  CHECK(LDTXAudioGetStatistics(e, bad).generation == 2);
  CHECK(LDTXAudioGetStatistics(e, good).generation == goodGeneration);
  LDTXAudioBufferList stereo(2, 512);
  for (unsigned c = 0; c < 2; ++c)
    std::fill_n(static_cast<float *>(stereo.get()->mBuffers[c].mData), 512, 0.125f);
  t = timestamp(start + 300000000);
  CHECK(LDTXAudioSubmitPCM(e, bad, stereo.get(), &t));
  LDTXAudioAdvance(e, start + 300000000);
  CHECK(raw.pcm.size() == 1);
  CHECK(raw.pcm[0].size() == 1024);
  CHECK(CMTimeCompare(raw.pts[0], CMTimeMake(start + 300000000, 1000000000)) == 0);
  LDTXAudioDestroy(e);
}
TEST_CASE("LUB-1007: Drain accepted audio work before stop completes") {
  auto e = LDTXAudioCreate(false);
  auto bus = LDTXAudioCreateBus(e);
  struct State {
    std::atomic<bool> entered{false}, release{false};
    std::atomic<unsigned> calls{0}, stops{0};
  } state;
  LDTXAudioSubscribe(
      e, bus, false,
      [](void *context, CMSampleBufferRef) {
        auto &s = *static_cast<State *>(context);
        ++s.calls;
        s.entered = true;
        while (!s.release.load())
          std::this_thread::yield();
      },
      &state);
  LDTXAudioAdvance(e, 1000000000);
  // Queue multiple catch-up notifications behind the blocked callback.
  std::thread advance([&] { LDTXAudioAdvance(e, 1400000000); });
  while (!state.entered.load())
    std::this_thread::yield();
  auto completion = [](void *context) { ++static_cast<State *>(context)->stops; };
  LDTXAudioStop(e, completion, &state);
  LDTXAudioStop(e, completion, &state);
  CHECK(state.stops.load() == 0);
  state.release = true;
  advance.join();
  // This synchronous command fences both queued stop completions.
  LDTXAudioAdvance(e, 1400000000);
  CHECK(state.stops.load() == 2);
  CHECK(state.calls.load() == 1);
  LDTXAudioDestroy(e);
}
TEST_CASE("LUB-1007: Allow safe engine reconstruction from completion callbacks") {
  auto e = LDTXAudioCreate(false);
  auto input = LDTXAudioAddInput(e, "reentrant", 3, 48000, 1);
  auto bus = LDTXAudioCreateBus(e);
  LDTXAudioRoute route{input, 1, true};
  LDTXAudioConfigureBus(e, bus, &route, 1, 1);
  struct State {
    LDTXWorkspaceAudioEngine *engine;
    LDTXAudioID input;
    unsigned first = 0, stale = 0;
  } state{e, input};
  LDTXAudioSubscribe(
      e, bus, false,
      [](void *context, CMSampleBufferRef) {
        auto &s = *static_cast<State *>(context);
        if (++s.first == 1) {
          auto generation = LDTXAudioGetStatistics(s.engine, s.input).generation;
          LDTXAudioRemoveInput(s.engine, s.input);
          CHECK(LDTXAudioAddInput(s.engine, "reentrant", 3, 48000, 1) == s.input);
          CHECK(LDTXAudioGetStatistics(s.engine, s.input).generation == generation);
        }
      },
      &state);
  LDTXAudioSubscribe(
      e, bus, false, [](void *context, CMSampleBufferRef) { ++static_cast<State *>(context)->stale; }, &state);
  constexpr uint64_t start = 1000000000;
  LDTXAudioAdvance(e, start);
  LDTXAudioAdvance(e, start + 200000000);
  CHECK(state.first == 1);
  CHECK(LDTXAudioGetStatistics(e, input).generation == 2);
  CHECK(state.stale == 0); // Pending work copied from the retired generation was discarded.
  LDTXAudioAdvance(e, start + 222000000);
  CHECK(state.first == 2);
  CHECK(state.stale == 1); // Acceptance reopened after reconstruction completed.
  LDTXAudioDestroy(e);
}
TEST_CASE("LUB-1007: Continue monitoring while an output subscriber stalls") {
  HALInput input("monitor-test", 3, 48000, 1, false);
  MonitorReader monitor(input);
  LDTXAudioBufferList source(1, 512), destination(1, 128);
  auto pcm = static_cast<float *>(source.get()->mBuffers[0].mData);
  // Deliberately leave every raw/mix hold outstanding. Monitor still renders.
  for (unsigned n = 0; n < 500; ++n) {
    std::fill_n(pcm, 512, float(n));
    input.storage->write(source.get(), timestamp(n * 10000000ull));
  }
  CHECK(input.storage->dropped.load() > 0);
  AudioUnitRenderActionFlags flags = 0;
  CHECK(monitor.read(&flags, 128, destination.get()) == noErr);
  CHECK(!(flags & kAudioUnitRenderAction_OutputIsSilence));
  CHECK(static_cast<float *>(destination.get()->mBuffers[0].mData)[0] > 0);
}
namespace {
// A pushed-stream input (kind 4) as a Web Widget feeds it: stereo chunks
// stamped with the host time and source frame of their first frame.
struct PushedStream {
  LDTXWorkspaceAudioEngine *engine;
  LDTXAudioID input;
  double rate;
  bool push(uint32_t frames, float value, uint64_t ns, double frame) {
    LDTXAudioBufferList buffer(2, frames);
    for (uint32_t c = 0; c < 2; ++c)
      std::fill_n(static_cast<float *>(buffer.get()->mBuffers[c].mData), frames, value);
    auto stamp = timestamp(ns, frame);
    return LDTXAudioPushPCM(engine, input, buffer.get(), &stamp);
  }
};
PushedStream addPushed(LDTXWorkspaceAudioEngine *e, const char *uid, double rate = 48000) {
  auto input = LDTXAudioAddInput(e, uid, 4, rate, 2);
  // Waits for the worker to open and publish the input.
  LDTXAudioGetStatistics(e, input);
  return {e, input, rate};
}
size_t silentBlocks(const Samples &mixed, size_t first, size_t last) {
  size_t silent = 0;
  for (size_t i = first; i < last && i < mixed.pcm.size(); ++i)
    silent += std::count(mixed.pcm[i].begin(), mixed.pcm[i].end(), 0.0f) != 0;
  return silent;
}
} // namespace
TEST_CASE("Pushed input: accept PCM only for open pushed-stream inputs") {
  auto e = LDTXAudioCreate(false);
  auto pushed = addPushed(e, "widget");
  CHECK(pushed.push(1024, 0.25f, 1000000000, 0));
  CHECK(pushed.push(LDTX_AUDIO_PUSH_MAXIMUM_FRAMES, 0.25f, 1100000000, 1024));
  CHECK(!pushed.push(LDTX_AUDIO_PUSH_MAXIMUM_FRAMES + 1, 0.25f, 1200000000, 5120));
  // Wrong channel count.
  LDTXAudioBufferList mono(1, 1024);
  auto stamp = timestamp(1300000000, 0);
  CHECK(!LDTXAudioPushPCM(e, pushed.input, mono.get(), &stamp));
  CHECK(!LDTXAudioPushPCM(e, pushed.input, nullptr, &stamp));
  // Other kinds and unknown inputs never take pushed PCM.
  auto test = LDTXAudioAddInput(e, "test", 3, 48000, 2);
  LDTXAudioGetStatistics(e, test);
  CHECK(!PushedStream{e, test, 48000}.push(1024, 0.25f, 1000000000, 0));
  CHECK(!PushedStream{e, 9999, 48000}.push(1024, 0.25f, 1000000000, 0));
  auto stats = LDTXAudioGetStatistics(e, pushed.input);
  CHECK(stats.receivedFrames == 1024 + LDTX_AUDIO_PUSH_MAXIMUM_FRAMES);
  CHECK(stats.inputBufferFrames == 2048);
  LDTXAudioRemoveInput(e, pushed.input);
  LDTXAudioGetStatistics(e, pushed.input);
  CHECK(!pushed.push(1024, 0.25f, 1000000000, 0));
  // Adding it again opens the same ID.
  CHECK(addPushed(e, "widget").input == pushed.input);
  CHECK(pushed.push(1024, 0.25f, 1000000000, 0));
  LDTXAudioDestroy(e);
}
TEST_CASE("Pushed input: continuous audio of varying chunk sizes mixes without gaps") {
  auto e = LDTXAudioCreate(false);
  auto pushed = addPushed(e, "widget");
  auto bus = LDTXAudioCreateBus(e);
  LDTXAudioRoute route{pushed.input, 1, true};
  LDTXAudioConfigureBus(e, bus, &route, 1, 1);
  Samples mixed;
  auto token = LDTXAudioSubscribe(e, bus, false, Samples::receive, &mixed);
  constexpr uint64_t start = 1000000000;
  LDTXAudioAdvance(e, start);
  uint64_t frame = 0;
  for (unsigned n = 0; n < 200; ++n) {
    uint32_t frames = n % 3 == 0 ? 512 : n % 3 == 1 ? 1024 : 2048;
    auto ns = start + frame * 1000000000 / 48000;
    CHECK(pushed.push(frames, 0.25f, ns, double(frame)));
    frame += frames;
    LDTXAudioAdvance(e, ns + 1000000);
  }
  REQUIRE(mixed.pcm.size() > 150);
  // The first block precedes the input; the last may outrun it.
  CHECK(silentBlocks(mixed, 1, mixed.pcm.size() - 2) == 0);
  for (size_t i = 1; i < mixed.pts.size(); ++i)
    CHECK(CMTimeCompare(CMTimeAdd(mixed.pts[i - 1], CMTimeMake(1024, 48000)), mixed.pts[i]) == 0);
  CHECK(mixed.pcm[mixed.pcm.size() / 2].front() == 0.25f);
  LDTXAudioUnsubscribe(e, token);
  LDTXAudioDestroy(e);
}
TEST_CASE("Pushed input: 44.1 kHz input is normalized onto the 48 kHz mix without gaps") {
  auto e = LDTXAudioCreate(false);
  auto pushed = addPushed(e, "widget", 44100);
  auto bus = LDTXAudioCreateBus(e);
  LDTXAudioRoute route{pushed.input, 1, true};
  LDTXAudioConfigureBus(e, bus, &route, 1, 1);
  Samples mixed;
  auto token = LDTXAudioSubscribe(e, bus, false, Samples::receive, &mixed);
  constexpr uint64_t start = 1000000000;
  LDTXAudioAdvance(e, start);
  for (uint64_t n = 0; n < 300; ++n) {
    auto ns = start + n * 1024 * 1000000000 / 44100;
    CHECK(pushed.push(1024, 0.25f, ns, double(n * 1024)));
    LDTXAudioAdvance(e, ns + 1000000);
  }
  REQUIRE(mixed.pcm.size() > 250);
  // Every mixed block is stereo 1024 frames and none falls into a gap.
  CHECK(mixed.pcm[10].size() == 2048);
  CHECK(silentBlocks(mixed, 2, mixed.pcm.size() - 2) == 0);
  LDTXAudioUnsubscribe(e, token);
  LDTXAudioDestroy(e);
}
TEST_CASE("Pushed input: a jump in the source clock re-anchors at the new host time") {
  auto e = LDTXAudioCreate(false);
  auto pushed = addPushed(e, "widget");
  auto bus = LDTXAudioCreateBus(e);
  LDTXAudioRoute route{pushed.input, 1, true};
  LDTXAudioConfigureBus(e, bus, &route, 1, 1);
  Samples mixed;
  auto token = LDTXAudioSubscribe(e, bus, false, Samples::receive, &mixed);
  constexpr uint64_t start = 1000000000;
  constexpr uint64_t block = 1000000000ull * 1024 / 48000;
  LDTXAudioAdvance(e, start);
  CHECK(pushed.push(1024, 0.25f, start, 0));
  // A suspended context resumes: its frames and host time both moved on.
  CHECK(pushed.push(1024, 0.25f, start + 3 * block, 96000));
  LDTXAudioAdvance(e, start + 200000000 + 4 * block + 1);
  REQUIRE(mixed.pcm.size() >= 4);
  CHECK(mixed.pcm[0].front() != 0);
  CHECK(mixed.pcm[1].front() == 0);
  CHECK(mixed.pcm[2].front() == 0);
  CHECK(mixed.pcm[3].front() != 0);
  for (size_t i = 1; i < mixed.pts.size(); ++i)
    CHECK(CMTimeCompare(CMTimeAdd(mixed.pts[i - 1], CMTimeMake(1024, 48000)), mixed.pts[i]) == 0);
  LDTXAudioUnsubscribe(e, token);
  LDTXAudioDestroy(e);
}
TEST_CASE("Pushed input: late audio is silence and never revises emitted blocks") {
  auto e = LDTXAudioCreate(false);
  auto pushed = addPushed(e, "widget");
  auto bus = LDTXAudioCreateBus(e);
  LDTXAudioRoute route{pushed.input, 1, true};
  LDTXAudioConfigureBus(e, bus, &route, 1, 1);
  Samples mixed;
  auto token = LDTXAudioSubscribe(e, bus, false, Samples::receive, &mixed);
  constexpr uint64_t start = 1000000000;
  constexpr uint64_t block = 1000000000ull * 1024 / 48000;
  LDTXAudioAdvance(e, start);
  // Nothing arrives within the mix latency: the output keeps its cadence in silence.
  LDTXAudioAdvance(e, start + 200000000 + 2 * block + 1);
  REQUIRE(mixed.pcm.size() == 3);
  for (auto &pcm : mixed.pcm)
    CHECK(std::count(pcm.begin(), pcm.end(), 0.0f) == long(pcm.size()));
  // The chunk for those blocks arrives afterwards, stamped with its source time.
  CHECK(pushed.push(2048, 0.25f, start, 0));
  CHECK(pushed.push(1024, 0.25f, start + 2 * block, 2048));
  CHECK(pushed.push(1024, 0.25f, start + 3 * block, 3072));
  LDTXAudioAdvance(e, start + 200000000 + 3 * block + 1);
  REQUIRE(mixed.pcm.size() == 4);
  for (size_t i = 0; i < 3; ++i)
    CHECK(mixed.pcm[i].front() == 0);
  CHECK(mixed.pcm[3].front() == 0.25f);
  LDTXAudioUnsubscribe(e, token);
  LDTXAudioDestroy(e);
}
TEST_CASE("Pushed input: chunks keep their source time when delivered in bursts") {
  // A Web Widget's chunks arrive late and in bursts, but each carries the host
  // time of its own first frame. The mix places them by that time.
  auto e = LDTXAudioCreate(false);
  auto pushed = addPushed(e, "widget");
  auto bus = LDTXAudioCreateBus(e);
  LDTXAudioRoute route{pushed.input, 1, true};
  LDTXAudioConfigureBus(e, bus, &route, 1, 1);
  Samples mixed;
  auto token = LDTXAudioSubscribe(e, bus, false, Samples::receive, &mixed);
  constexpr uint64_t start = 1000000000;
  constexpr uint64_t block = 1000000000ull * 1024 / 48000;
  LDTXAudioAdvance(e, start);
  for (uint64_t burst = 0; burst < 20; ++burst) {
    // Eight chunks at once, 150 ms after the first was rendered.
    for (uint64_t n = burst * 8; n < burst * 8 + 8; ++n)
      CHECK(pushed.push(1024, n % 2 ? 0.5f : 0.25f, start + n * block, double(n * 1024)));
    LDTXAudioAdvance(e, start + burst * 8 * block + 150000000);
  }
  LDTXAudioAdvance(e, start + 200000000 + 159 * block);
  REQUIRE(mixed.pcm.size() >= 150);
  // Each mixed block is the chunk stamped for its time, not the one that arrived then.
  for (size_t i = 0; i < 150; ++i)
    CHECK(mixed.pcm[i].front() == (i % 2 ? 0.5f : 0.25f));
  LDTXAudioUnsubscribe(e, token);
  LDTXAudioDestroy(e);
}
TEST_CASE("Pushed input: pushing returns while the worker is blocked") {
  auto e = LDTXAudioCreate(false);
  auto pushed = addPushed(e, "widget");
  auto bus = LDTXAudioCreateBus(e);
  LDTXAudioRoute route{pushed.input, 1, true};
  LDTXAudioConfigureBus(e, bus, &route, 1, 1);
  BlockedWorker state;
  auto token = LDTXAudioSubscribe(
      e, bus, false, [](void *context, CMSampleBufferRef) { BlockedWorker::block(context); }, &state);
  LDTXAudioAdvance(e, 1000000000);
  // A sample handler that never returns holds the worker inside delivery.
  std::thread advance([&] { LDTXAudioAdvance(e, 1200000000); });
  state.waitUntilBlocked();
  auto started = std::chrono::steady_clock::now();
  for (unsigned n = 0; n < 100; ++n)
    CHECK(pushed.push(1024, 0.25f, 1000000000 + n * 21333333, double(n * 1024)));
  CHECK(std::chrono::steady_clock::now() - started < std::chrono::milliseconds(500));
  state.releaseAndWait();
  advance.join();
  LDTXAudioUnsubscribe(e, token);
  CHECK(LDTXAudioGetStatistics(e, pushed.input).receivedFrames == 100 * 1024);
  LDTXAudioDestroy(e);
}
