// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

import CoreVideo
import Foundation
import LDTXInternalProtocols
import OSLog

#if canImport(Metal)
  import Metal

  /// Per-camera input work shared by every renderer that reads the same capture frames.
  ///
  /// Validation and background removal depend only on the captured frame, not on the canvas that
  /// draws it, so the Landscape and Portrait runtimes and on-demand component renders share one
  /// result per camera frame instead of each validating it and running its own segmentation model.
  // @unchecked Sendable: `lock` guards the entry dictionaries, their `lastUse` times and
  // `lastSweep`. Each entry's other mutable state is used only while holding that entry's own
  // `lock`, so different cameras run concurrently while one camera is processed once at a time.
  // `backgroundRemovalPreprocessorFactory` is called only while holding an entry lock.
  public final class CameraInputStage: @unchecked Sendable {
    public let device: MTLDevice
    private let backgroundRemovalPreprocessorFactory: BackgroundRemovalPreprocessorFactory?
    private let uptime: @Sendable () -> TimeInterval
    private let lock = NSLock()
    private var validators: [String: ValidationEntry] = [:]
    private var backgroundRemovers: [String: BackgroundRemovalEntry] = [:]
    private var lastSweep: TimeInterval = 0
    private static let logger = Logger(
      subsystem: "tokyo.kaito.ldtx", category: "CapturedInputNormalization")

    /// A camera's validation state is dropped after no renderer reads it for this long.
    static let validationIdleLimit: TimeInterval = 10
    /// A camera's segmentation model is released after no renderer requests a mask for this long.
    static let backgroundRemovalIdleLimit: TimeInterval = 5

    private final class ValidationEntry {
      let lock = NSLock()
      var lastUse: TimeInterval
      let normalizer: CapturedInputNormalizer
      var cached: (source: CapturedVideoFrame, result: Result<CapturedVideoFrame, any Error>)?
      var reportedFailure = false
      var announcedFailure = false
      var lastFailureDiagnostic: TimeInterval?

      init(device: MTLDevice, now: TimeInterval) {
        normalizer = CapturedInputNormalizer(device: device)
        lastUse = now
      }
    }

    private final class BackgroundRemovalEntry {
      let lock = NSLock()
      var lastUse: TimeInterval
      var captureSessionID: UUID?
      var preprocessor: (any BackgroundRemovalPreprocessing)?

      init(now: TimeInterval) {
        lastUse = now
      }
    }

    public init(
      device: MTLDevice,
      backgroundRemovalPreprocessorFactory: BackgroundRemovalPreprocessorFactory? = nil
    ) {
      self.device = device
      self.backgroundRemovalPreprocessorFactory = backgroundRemovalPreprocessorFactory
      uptime = { ProcessInfo.processInfo.systemUptime }
    }

    /// Uses the system default Metal device; returns nil when there is none.
    public convenience init?(
      backgroundRemovalPreprocessorFactory: BackgroundRemovalPreprocessorFactory? = nil
    ) {
      guard let device = MTLCreateSystemDefaultDevice() else { return nil }
      self.init(
        device: device, backgroundRemovalPreprocessorFactory: backgroundRemovalPreprocessorFactory)
    }

    init(
      device: MTLDevice,
      backgroundRemovalPreprocessorFactory: BackgroundRemovalPreprocessorFactory?,
      uptime: @escaping @Sendable () -> TimeInterval
    ) {
      self.device = device
      self.backgroundRemovalPreprocessorFactory = backgroundRemovalPreprocessorFactory
      self.uptime = uptime
    }

    /// Validates `frame` once per capture frame and, for `.backgroundRemoval`, returns the
    /// camera's shared foreground mask. A failed validation is logged here once per camera
    /// until it recovers.
    func process(
      _ frame: CapturedVideoFrame,
      cameraID: String,
      mode: VideoInputPreprocessingMode
    ) -> VideoInputPreprocessingResult {
      let now = uptime()
      let (validator, backgroundRemover) = lock.withLock {
        () -> (ValidationEntry, BackgroundRemovalEntry?) in
        sweepLocked(now: now)
        let validator =
          validators[cameraID]
          ?? {
            let entry = ValidationEntry(device: device, now: now)
            validators[cameraID] = entry
            return entry
          }()
        validator.lastUse = now
        guard mode == .backgroundRemoval, backgroundRemovalPreprocessorFactory != nil else {
          return (validator, nil)
        }
        let backgroundRemover =
          backgroundRemovers[cameraID]
          ?? {
            let entry = BackgroundRemovalEntry(now: now)
            backgroundRemovers[cameraID] = entry
            return entry
          }()
        backgroundRemover.lastUse = now
        return (validator, backgroundRemover)
      }

      guard let validated = validate(frame, cameraID: cameraID, entry: validator, now: now) else {
        return .unavailable
      }
      guard let backgroundRemover else {
        return .ready(PreparedVideoInput(frame: validated))
      }
      return backgroundRemover.lock.withLock {
        if backgroundRemover.preprocessor == nil
          || backgroundRemover.captureSessionID != validated.captureSessionID
        {
          // A new capture session may deliver another size, so the model is rebuilt for it.
          backgroundRemover.captureSessionID = validated.captureSessionID
          backgroundRemover.preprocessor = backgroundRemovalPreprocessorFactory?(device)
        }
        guard let preprocessor = backgroundRemover.preprocessor else { return .unavailable }
        return BackgroundRemovalVideoInputPreprocessorAdapter(implementation: preprocessor)
          .process(validated)
      }
    }

    private func validate(
      _ frame: CapturedVideoFrame,
      cameraID: String,
      entry: ValidationEntry,
      now: TimeInterval
    ) -> CapturedVideoFrame? {
      entry.lock.withLock {
        let result: Result<CapturedVideoFrame, any Error>
        if let cached = entry.cached,
          cached.source.captureSessionID == frame.captureSessionID,
          cached.source.sequenceNumber == frame.sequenceNumber,
          cached.source.pixelBuffer === frame.pixelBuffer
        {
          result = cached.result
        } else {
          result = Result { try entry.normalizer.normalize(frame) }
          entry.cached = (frame, result)
        }
        switch result {
        case .success(let validated):
          entry.reportedFailure = false
          if entry.announcedFailure {
            entry.announcedFailure = false
            Self.logger.notice(
              "Captured input conversion recovered camera=\(cameraID, privacy: .private(mask: .hash))"
            )
          }
          return validated
        case .failure(let error):
          if !entry.reportedFailure {
            entry.reportedFailure = true
            if entry.lastFailureDiagnostic.map({ now - $0 >= 10 }) ?? true {
              entry.lastFailureDiagnostic = now
              entry.announcedFailure = true
              Self.logger.error(
                "Captured input unavailable camera=\(cameraID, privacy: .private(mask: .hash)) reason=\((error as NSError).domain, privacy: .private) code=\((error as NSError).code, privacy: .public) detail=\(error.localizedDescription, privacy: .public)"
              )
            }
          }
          return nil
        }
      }
    }

    /// Drops state for cameras nobody reads and models nobody asks a mask from.
    private func sweepLocked(now: TimeInterval) {
      guard now - lastSweep >= 1 else { return }
      lastSweep = now
      validators = validators.filter { now - $0.value.lastUse < Self.validationIdleLimit }
      backgroundRemovers = backgroundRemovers.filter {
        now - $0.value.lastUse < Self.backgroundRemovalIdleLimit
      }
    }

    var cachedCameraIDsForTesting: (validation: Set<String>, backgroundRemoval: Set<String>) {
      lock.withLock { (Set(validators.keys), Set(backgroundRemovers.keys)) }
    }
  }
#endif
