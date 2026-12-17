<!--
SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>

SPDX-License-Identifier: Apache-2.0
-->

# Vision execution

These rules govern how a Workspace runs OCR, Scene Detector, and Live
Transcription Visions and publishes their results as variables.

- Each Workspace runtime owns an ephemeral `[LDTXVariableKey: String]` dictionary.
  Its inventory and item defaults are projected from the saved Definition. Keys
  belong to the Workspace model and contain opaque `id` and `sel` strings.
  OCR and Scene Detector producers interpret them as Vision IDs and item names.
  Updates validate all keys before mutation; reset preserves the inventory.
- Successful persisted Workspace adoption recreates the entire Store, including
  when a save leaves the Definition unchanged. Editing or a failed save does not
  reset it. In-flight results from an earlier Store generation cannot update the
  new Store. Store access and result publication are serialized on MainActor.

- Absent ROI fields use input-pixel defaults: X/Y numerators are zero,
  Width/Height numerators are the input width/height, and denominators are
  the corresponding input dimension. UI placeholders, persistence validation,
  and inference share this interpretation. Missing fields remain absent on disk;
  explicit zero denominators remain invalid. Defaults are resolved without changing
  the editable or saved protobuf values.

- OCR and Scene Detector interval triggers use the successfully persisted
  Definition while the Workspace window is open, including while output is idle.
- Automatic requests share one execution lane per Workspace. Each 30-second
  frame is planned in 1 ms units with a fixed 3 ms budget for either request
  type. This is an initial placement budget, not a measured execution guarantee.
- Initial phases are randomized. Collisions move forward within the frame;
  requests that cannot fit are randomly thinned. Busy or overdue occurrences
  are skipped without queuing catch-up work or cancelling an active request.
- Models are prepared separately and reused. Output start waits for compilation
  and loading of referenced models. During output, manual and automatic inference
  use only loaded services and skip unavailable models; neither loads nor compilation
  are started. Corrupt caches fail without recompilation.
  Preparation failures retry after configuration or output-state changes.
- Manual inference remains independent and may overlap automatic work. Stops
  drain active automatic requests and model preparation; stale generations
  cannot publish results. Scheduling statistics are logged per frame.
- Window shutdown waits for active manual inference before stopping its runtime.
  Closed windows reject new requests and discard results without cancelling the work.
- Inspecting a selected model's information only queries an existing compiled
  asset; it does not compile or load an inference model. Information becomes
  available after normal model preparation.
  Preparation completion notifies the editing UI to retry its metadata query,
  even when the model URL and output state remain unchanged.

## Live Transcription

- Live Transcription Visions run continuously from the persisted Definition while
  the Workspace window is open, including during output. They do not use triggers
  or the automatic execution lane.
- Each Vision subscribes to the raw audio of its Audio Input Device, before gain
  and mute, and feeds an on-device SpeechAnalyzer off the main actor. The capture
  thread only copies each buffer into a bounded queue that drops the oldest audio
  when transcription falls behind.
- The published text is the finalized text followed by the latest volatile result,
  truncated from the start to the Vision's maximum length. Volatile results appear
  at once and are replaced when finalized. The built-in sound classifier rates
  0.5-second windows of 16 kHz mono audio every 0.1 seconds; when a window's speech
  confidence falls below 0.5 after speech, the analyzer is asked to finalize, which
  corrects each sentence soon after it is spoken. Unlike a level threshold, the
  classifier ignores steady microphone noise and game sound that reaches the
  microphone. If the classifier is unavailable, transcription continues and the
  module finalizes on its own schedule. Text updates reach the variable at most every 100 ms.
- A session restarts when its saved settings or device assignment change. A
  failure resets the variable and appears as a Vision issue; the session retries
  at the next synchronization, such as after device assignment. Public logs never
  contain transcript text. Transcripts are not archived in recordings.
