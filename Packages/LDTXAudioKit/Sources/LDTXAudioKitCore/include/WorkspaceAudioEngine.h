// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

#pragma once

#include <stdbool.h>
#include <stdint.h>

#include <AudioToolbox/AudioToolbox.h>
#include <CoreMedia/CoreMedia.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct LDTXWorkspaceAudioEngine LDTXWorkspaceAudioEngine;
typedef uint64_t LDTXAudioID;
typedef void (*LDTXAudioSampleHandler)(void *, CMSampleBufferRef);
typedef void (*LDTXAudioCompletion)(void *);
typedef void (*LDTXAudioErrorHandler)(void *, const char *, int32_t);
typedef struct {
  LDTXAudioID input;
  float gain;
  bool connected;
} LDTXAudioRoute;
typedef struct {
  uint64_t receivedFrames, droppedFrames, invalidTimestamps, renderErrors, generation;
  uint32_t inputBufferFrames, outputBufferFrames;
} LDTXAudioStatistics;
// Operations run in call order on the engine worker, which can block inside
// Core Audio while coreaudiod is unresponsive. Calls that create or configure
// inputs, buses, the monitor and subscriptions enqueue their work and return
// without waiting; the IDs they return are valid immediately for later calls.
// GetStatistics, Advance and SubmitPCM wait for the worker. Unsubscribe,
// SetErrorHandler and Destroy wait only for a handler already running on
// another thread, and may be called from a handler. A worker that does not
// respond for two seconds is reported to the error handler with source
// "Engine" and kAudioHardwareNotRunningError, and with status 0 once it
// responds again. Samples are borrowed for the duration
// of the handler; retain before asynchronous use.
LDTXWorkspaceAudioEngine *LDTXAudioCreate(bool hardwareEnabled);
// No sample or error handler runs after this returns. Inputs, the monitor and
// the worker are torn down afterwards on a separate thread; pending Stop
// completions still run there.
void LDTXAudioDestroy(LDTXWorkspaceAudioEngine *);
// Takes effect immediately: no call with the previous handler runs after this
// returns.
void LDTXAudioSetErrorHandler(LDTXWorkspaceAudioEngine *, LDTXAudioErrorHandler, void *);
// kind: 0 physical, 1 sweep sine, 2 silence, 3 externally submitted test PCM,
// 4 pushed stream (see LDTXAudioPushPCM). Kinds 3 and 4 take the given sample
// rate and channel count; a physical input takes its device's.
// Returns the same ID for the same UID and kind until Stop.
LDTXAudioID LDTXAudioAddInput(LDTXWorkspaceAudioEngine *, const char *uid, uint32_t kind, double sampleRate,
                              uint32_t channels);
// Returns whether a physical input currently has an open, live HAL unit. Reads
// the worker's last published state, so it never waits for the worker.
bool LDTXAudioHasActiveInput(LDTXWorkspaceAudioEngine *, const char *uid);
void LDTXAudioRemoveInput(LDTXWorkspaceAudioEngine *, LDTXAudioID);
LDTXAudioID LDTXAudioCreateBus(LDTXWorkspaceAudioEngine *);
void LDTXAudioConfigureBus(LDTXWorkspaceAudioEngine *, LDTXAudioID, const LDTXAudioRoute *, uint32_t count,
                           float masterGain);
void LDTXAudioRemoveBus(LDTXWorkspaceAudioEngine *, LDTXAudioID);
// An empty or null output UID follows the system default output device.
// An empty route list or a list with no connected routes stops monitoring.
// Values must match the connected configuration's route count and input order.
// Repeated input IDs retain independent gains; membership cannot change here.
void LDTXAudioUpdateMonitorValues(LDTXWorkspaceAudioEngine *, const LDTXAudioRoute *, uint32_t count, float master);
void LDTXAudioConfigureMonitor(LDTXWorkspaceAudioEngine *, const char *outputUID, const LDTXAudioRoute *,
                               uint32_t count, float masterGain);
// A bus renders in host-clock time. Session PTS mapping is a subscription concern.
LDTXAudioID LDTXAudioSubscribe(LDTXWorkspaceAudioEngine *, LDTXAudioID source, bool raw, LDTXAudioSampleHandler,
                               void *);
// Output subscriptions wait for a video boundary, then deliver whole 1024-frame
// shared-mix blocks at/after it. Source changes preserve the delivered time fence.
LDTXAudioID LDTXAudioSubscribeAtVideoBoundary(LDTXWorkspaceAudioEngine *, LDTXAudioID source, LDTXAudioSampleHandler,
                                              void *);
void LDTXAudioSetVideoBoundary(LDTXWorkspaceAudioEngine *, LDTXAudioID subscription, CMTime);
void LDTXAudioSwitchSubscriptionSource(LDTXWorkspaceAudioEngine *, LDTXAudioID subscription, LDTXAudioID source);
// No notification for the subscription runs after this returns.
void LDTXAudioUnsubscribe(LDTXWorkspaceAudioEngine *, LDTXAudioID);
// Host times in nanoseconds, zero before the first corresponding measurement.
// Consuming clears the maximum since the previous read, but keeps the latest
// block and most recent overload so a hidden meter can resume without replaying old peaks.
typedef struct {
  float level, latestLevel;
  uint64_t peakTime, latestTime, lastOverload;
} LDTXAudioPeakReading;
LDTXAudioPeakReading LDTXAudioConsumePeakReading(LDTXWorkspaceAudioEngine *, LDTXAudioID source, bool raw);
float LDTXAudioConsumePeak(LDTXWorkspaceAudioEngine *, LDTXAudioID source, bool raw);
// Diagnostics and tests only: waits for every earlier call to take effect.
LDTXAudioStatistics LDTXAudioGetStatistics(LDTXWorkspaceAudioEngine *, LDTXAudioID input);
void LDTXAudioStop(LDTXWorkspaceAudioEngine *, LDTXAudioCompletion, void *);
// The most frames one LDTXAudioPushPCM call may carry.
#define LDTX_AUDIO_PUSH_MAXIMUM_FRAMES 4096u
// Writes PCM to a pushed-stream input (kind 4) from the caller's thread without
// waiting for the worker, so it never blocks on Core Audio. One producer per
// input. The buffer list holds one Float32 buffer per channel at the input's
// rate, at most LDTX_AUDIO_PUSH_MAXIMUM_FRAMES frames. The timestamp carries
// the host time of the first frame and its sample time on the source's own
// clock, both valid; contiguous sample times are mixed without gaps, and a
// jump in either clock starts a new run at the new host time, as for a
// physical input. About five seconds of 2048-frame pushes can wait for the
// worker. Returns false, dropping the PCM, until the input has been opened,
// after it is removed, for any other input kind, or when the input's storage
// is full or the buffer list does not match it.
bool LDTXAudioPushPCM(LDTXWorkspaceAudioEngine *, LDTXAudioID, const AudioBufferList *, const AudioTimeStamp *);
// Deterministic test seam. SubmitPCM has one producer per input and waits only
// for earlier configuration calls.
bool LDTXAudioSubmitPCM(LDTXWorkspaceAudioEngine *, LDTXAudioID, const AudioBufferList *, const AudioTimeStamp *);
void LDTXAudioAdvance(LDTXWorkspaceAudioEngine *, uint64_t nowNanoseconds);

#ifdef __cplusplus
}
#endif
