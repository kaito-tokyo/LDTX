// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

#pragma once

#include <array>
#include <string>
#include <thread>

#include "LDTXAudioReceiver.h"
#include "ReceiverPipeline.hpp"

class HALInput {
  struct ReceiverReleaser {
    void operator()(LDTXAudioReceiverRef receiver) const noexcept {
      if (receiver != nullptr) {
        LDTXAudioReceiverDestroy(receiver);
      }
    }
  };

  std::unique_ptr<LDTXAudioUnit> unit;
  std::unique_ptr<LDTXAudioBufferList> capture;
  std::unique_ptr<void, ReceiverReleaser> receiver{nullptr};
  std::atomic<uint32_t> inFlight{0};
  std::atomic<bool> accepting{true};
  static OSStatus receive(void *context, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time, UInt32,
                          UInt32 frames, AudioBufferList *) {
    auto &self = *static_cast<HALInput *>(context);
    self.inFlight.fetch_add(1, std::memory_order_acq_rel);
    OSStatus status = noErr;
    if (self.accepting.load(std::memory_order_acquire)) {
      if (frames > self.maximum)
        status = kAudioUnitErr_TooManyFramesToProcess;
      else {
        self.capture->reset(frames);
        status = AudioUnitRender(self.unit->value, flags, time, 1, frames, self.capture->get());
        if (!status)
          self.storage->write(self.capture->get(), *time);
      }
    }
    if (status)
      self.errors.fetch_add(1, std::memory_order_relaxed);
    self.inFlight.fetch_sub(1, std::memory_order_release);
    return status;
  }

  static void receiveFromReceiver(void *context, uint32_t slot, uint64_t token) {
    auto &self = *static_cast<HALInput *>(context);
    if (!LDTXAudioReceiverAcquireBuffer(self.receiver.get(), slot, token)) {
      return;
    }
    const AudioBufferList *buffer = LDTXAudioReceiverGetBufferData(self.receiver.get(), slot, token);
    const AudioTimeStamp *timestamp = LDTXAudioReceiverGetBufferTimeStamp(self.receiver.get(), slot, token);
    if (buffer != nullptr && timestamp != nullptr && !self.storage->write(buffer, *timestamp)) {
      self.errors.fetch_add(1, std::memory_order_relaxed);
    }
    LDTXAudioReceiverReleaseBuffer(self.receiver.get(), slot, token);
  }

public:
  static constexpr uint32_t pushedMaximumFrames = 4096;
  std::string uid;
  uint32_t kind, quantum = 512, maximum = 65536, channels;
  double rate;
  AudioDeviceID device = 0;
  // Shared with the producer of a pushed-stream input, which may still hold it
  // while the worker stops the input.
  std::shared_ptr<PCMStorage> storage;
  std::unique_ptr<Normalizer> normalizer;
  TimestampMapper timestamps;
  Timeline timeline;
  uint64_t generation = 1, invalid = 0;
  uint64_t generatedStart = 0, generatedFrames = 0;
  int64_t normalizedEnd = -1;
  // Source sample time expected next, and the smoothed offset in frames
  // between host-time placement and contiguous placement.
  double sourceSampleEnd = 0, drift = 0;
  bool sourceSampleValid = false;
  std::atomic<uint64_t> errors{0};
  float peak = 0;
  HALInput(std::string name, uint32_t k, double r, uint32_t c, bool hardware, uint64_t gen = 1)
      : uid(std::move(name)), kind(k), channels(c), rate(r), generation(gen) {
    if (kind == 0 && hardware) {
      device = deviceForUID(uid.c_str());
      receiver.reset(LDTXAudioReceiverCreate(device));
      if (receiver == nullptr) {
        throw LDTXAudioStatusError(kAudioHardwareBadDeviceError);
      }
      const AudioStreamBasicDescription f = LDTXAudioReceiverGetFormat(receiver.get());
      rate = f.mSampleRate;
      channels = f.mChannelsPerFrame;
      quantum = deviceFrames(device);
      maximum = deviceMaximumFrames(device);
      if (!std::isfinite(rate) || rate <= 0 || channels == 0 || channels > 64)
        throw LDTXAudioStatusError(kAudioUnitErr_FormatNotSupported);
      if (maximum < quantum || maximum > 65536)
        throw LDTXAudioStatusError(kAudioUnitErr_TooManyFramesToProcess);
    }
    if (kind == 4) {
      // Pushed streams send up to pushedMaximumFrames at a time, usually 1024.
      quantum = 2048;
      maximum = pushedMaximumFrames;
    }
    if (!std::isfinite(rate) || rate <= 0 || channels == 0 || channels > 64)
      throw LDTXAudioStatusError(kAudioUnitErr_FormatNotSupported);
    // Reserve five seconds of descriptors at the acquisition quantum, with
    // enough payload capacity for the negotiated maximum render size.
    storage = std::make_shared<PCMStorage>(maximum, channels, rate, quantum, generation);
    normalizer = std::make_unique<Normalizer>(rate, channels);
    if (receiver != nullptr) {
      if (!LDTXAudioReceiverAddAvailabilityCallback(receiver.get(), receiveFromReceiver, this)) {
        receiver.reset();
        throw LDTXAudioStatusError(kAudioUnitErr_CannotDoInCurrentContext);
      }
      if (const OSStatus status = LDTXAudioReceiverRun(receiver.get()); status != noErr) {
        receiver.reset();
        throw LDTXAudioStatusError(status);
      }
    } else if (unit) {
      capture = std::make_unique<LDTXAudioBufferList>(channels, maximum);
      AURenderCallbackStruct callback{receive, this};
      unit->set(kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, callback);
      unit->initialize();
      try {
        unit->start();
      } catch (...) {
        // Constructor unwinding otherwise destroys PCM/callback storage before
        // the Unit member. Establish quiescence while all members still live.
        stop();
        throw;
      }
    }
  }
  OSStatus stop() {
    accepting.store(false, std::memory_order_release);
    if (receiver != nullptr) {
      if (const OSStatus status = LDTXAudioReceiverDestroy(receiver.get()); status != noErr) {
        return status;
      }
      receiver.release();
      return noErr;
    }
    auto status = unit ? unit->stop() : noErr;
    if (status)
      return status;
    while (inFlight.load(std::memory_order_acquire))
      std::this_thread::yield();
    return noErr;
  }
  ~HALInput() {
    stop();
    unit.reset();
  }
};
class MonitorReader {
  HALInput &input;
  Descriptor current{};
  uint32_t offset = 0;
  bool held = false;
  LDTXAudioBufferList scratch;
  std::atomic<uint32_t> inFlight{0};
  // A pushed stream arrives in bursts, whenever its producer gets to run, so
  // the monitor holds `prefill` frames back and plays them at the output's
  // pace. It drops the oldest frames once more than `ceiling` are waiting, so
  // the delay stays bounded when the producer runs faster than the output.
  // Other inputs arrive on a device clock and play as soon as they arrive.
  static constexpr size_t pendingCapacity = 128;
  std::array<Descriptor, pendingCapacity> pending{};
  size_t pendingStart = 0, pendingCount = 0;
  uint64_t pendingFrames = 0;
  bool buffering = true;

  void dropOldestPending() {
    pendingFrames -= pending[pendingStart].frames;
    pendingStart = (pendingStart + 1) % pendingCapacity;
    --pendingCount;
  }

public:
  static constexpr double pushedPrefillSeconds = 0.08, pushedCeilingSeconds = 0.2;
  const uint32_t prefill, ceiling;
  explicit MonitorReader(HALInput &i)
      : input(i), scratch(i.channels, 65536), prefill(i.kind == 4 ? uint32_t(i.rate * pushedPrefillSeconds) : 0),
        ceiling(i.kind == 4 ? uint32_t(i.rate * pushedCeilingSeconds) : 0) {}
  ~MonitorReader() {
    if (held)
      input.storage->releaseMonitor(current);
  }
  void waitForRender() {
    while (inFlight.load(std::memory_order_acquire))
      std::this_thread::yield();
  }
  static OSStatus render(void *context, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *, UInt32,
                         UInt32 frames, AudioBufferList *output) {
    auto &self = *static_cast<MonitorReader *>(context);
    self.inFlight.fetch_add(1, std::memory_order_acq_rel);
    auto result = self.read(flags, frames, output);
    self.inFlight.fetch_sub(1, std::memory_order_release);
    return result;
  }
  OSStatus read(AudioUnitRenderActionFlags *flags, uint32_t frames, AudioBufferList *output) {
    if (frames > 65536 || output->mNumberBuffers != input.channels)
      return kAudioUnitErr_TooManyFramesToProcess;
    scratch.reset(frames);
    for (uint32_t c = 0; c < input.channels; ++c) {
      if (!output->mBuffers[c].mData)
        output->mBuffers[c].mData = scratch.get()->mBuffers[c].mData;
      else if (output->mBuffers[c].mDataByteSize < frames * sizeof(float))
        return kAudioUnitErr_TooManyFramesToProcess;
      output->mBuffers[c].mDataByteSize = frames * sizeof(float);
      memset(output->mBuffers[c].mData, 0, frames * sizeof(float));
    }
    uint32_t copied = prefill ? readPaced(frames, output) : readLatest(frames, output);
    if (!copied)
      *flags |= kAudioUnitRenderAction_OutputIsSilence;
    else
      *flags &= ~kAudioUnitRenderAction_OutputIsSilence;
    return noErr;
  }

private:
  void copy(AudioBufferList *output, uint32_t at, uint32_t count) {
    for (uint32_t c = 0; c < input.channels; ++c)
      memcpy(static_cast<float *>(output->mBuffers[c].mData) + at, input.storage->plane(current, c) + offset,
             count * sizeof(float));
    offset += count;
    if (offset == current.frames) {
      input.storage->releaseMonitor(current);
      held = false;
    }
  }

  uint32_t readPaced(uint32_t frames, AudioBufferList *output) {
    Descriptor d;
    while (input.storage->monitorQueue.pop(d)) {
      if (pendingCount == pendingCapacity)
        dropOldestPending();
      pending[(pendingStart + pendingCount) % pendingCapacity] = d;
      ++pendingCount;
      pendingFrames += d.frames;
    }
    uint64_t buffered = pendingFrames + (held ? current.frames - offset : 0);
    if (buffering) {
      if (buffered < prefill)
        return 0;
      buffering = false;
    }
    if (buffered > ceiling)
      while (pendingCount && buffered - pending[pendingStart].frames >= prefill) {
        buffered -= pending[pendingStart].frames;
        dropOldestPending();
      }
    uint32_t copied = 0;
    while (copied < frames) {
      if (!held) {
        if (!pendingCount) {
          // Ran dry: wait for a full prefill again rather than play every chunk late.
          buffering = true;
          break;
        }
        current = pending[pendingStart];
        dropOldestPending();
        if (!input.storage->acquireMonitor(current))
          continue;
        offset = 0;
        held = true;
      }
      auto count = std::min(frames - copied, current.frames - offset);
      copy(output, copied, count);
      copied += count;
    }
    return copied;
  }

  uint32_t readLatest(uint32_t frames, AudioBufferList *output) {
    uint32_t copied = 0;
    while (copied < frames) {
      if (!held) {
        Descriptor d;
        // Bound the scan even when descriptors expired; favor recent audio.
        auto available = input.storage->monitorQueue.available();
        bool got = false;
        for (uint64_t n = 0; n < available; ++n) {
          if (!input.storage->monitorQueue.pop(d))
            break;
          if (n + 2 < available)
            continue;
          if (input.storage->acquireMonitor(d)) {
            current = d;
            offset = 0;
            held = true;
            got = true;
            break;
          }
        }
        if (!got)
          break;
      }
      auto count = std::min(frames - copied, current.frames - offset);
      copy(output, copied, count);
      copied += count;
    }
    return copied;
  }
};
