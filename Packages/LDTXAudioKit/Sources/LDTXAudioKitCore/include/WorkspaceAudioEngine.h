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
// Unsubscribe, GetStatistics, Advance, SubmitPCM and Destroy wait for the
// worker. A worker that does not respond for two seconds is reported to the
// error handler with source "Engine" and kAudioHardwareNotRunningError, and
// with status 0 once it responds again. Samples are borrowed for the duration
// of the handler; retain before asynchronous use.
LDTXWorkspaceAudioEngine *LDTXAudioCreate(bool hardwareEnabled);
void LDTXAudioDestroy(LDTXWorkspaceAudioEngine *);
// Takes effect immediately. A call already in progress may finish after this
// returns; Destroy waits for it.
void LDTXAudioSetErrorHandler(LDTXWorkspaceAudioEngine *, LDTXAudioErrorHandler, void *);
// kind: 0 physical, 1 sweep sine, 2 silence, 3 externally submitted test PCM.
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
// Waits until no notification for the subscription is running or will run.
void LDTXAudioUnsubscribe(LDTXWorkspaceAudioEngine *, LDTXAudioID);
float LDTXAudioConsumePeak(LDTXWorkspaceAudioEngine *, LDTXAudioID source, bool raw);
// Diagnostics and tests only: waits for every earlier call to take effect.
LDTXAudioStatistics LDTXAudioGetStatistics(LDTXWorkspaceAudioEngine *, LDTXAudioID input);
void LDTXAudioStop(LDTXWorkspaceAudioEngine *, LDTXAudioCompletion, void *);
// Deterministic test seam. SubmitPCM has one producer per input and waits only
// for earlier configuration calls.
bool LDTXAudioSubmitPCM(LDTXWorkspaceAudioEngine *, LDTXAudioID, const AudioBufferList *, const AudioTimeStamp *);
void LDTXAudioAdvance(LDTXWorkspaceAudioEngine *, uint64_t nowNanoseconds);

#ifdef __cplusplus
}
#endif
