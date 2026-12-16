// SPDX-FileCopyrightText: 2026 Kaito Udagawa <umireon@kaito.tokyo>
//
// SPDX-License-Identifier: Apache-2.0

#if canImport(Network)
  import Foundation
  import LDTXEnhancedRTMP
  import Network
  import Synchronization

  /// TLS over TCP with SNI, from Network.framework.
  public actor NetworkRTMPTransport: RTMPTransport {
    private var connection: NWConnection?

    public init() {}

    public func connect(host: String, port: UInt16) async throws {
      let tls = NWProtocolTLS.Options()
      sec_protocol_options_set_tls_server_name(
        tls.securityProtocolOptions, host)
      let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
      let connection = NWConnection(
        host: NWEndpoint.Host(host),
        port: NWEndpoint.Port(rawValue: port)!,
        using: parameters)
      self.connection = connection
      try await withCheckedThrowingContinuation { continuation in
        let gate = ContinuationGate(continuation)
        connection.stateUpdateHandler = { state in
          switch state {
          case .ready: gate.resume(returning: ())
          case .failed, .cancelled: gate.resume(throwing: RTMPPublisherError.connectionFailed)
          default: break
          }
        }
        connection.start(queue: DispatchQueue(label: "tokyo.kaito.ldtx.enhanced-rtmp"))
      }
      connection.stateUpdateHandler = nil
    }

    public func send(_ data: Data) async throws {
      guard let connection else { throw RTMPPublisherError.connectionFailed }
      try await withCheckedThrowingContinuation { continuation in
        connection.send(
          content: data,
          completion: .contentProcessed { error in
            if error == nil {
              continuation.resume()
            } else {
              continuation.resume(throwing: RTMPPublisherError.connectionFailed)
            }
          })
      }
    }

    public func receive(minimum: Int, maximum: Int) async throws -> Data {
      guard let connection else { throw RTMPPublisherError.connectionFailed }
      return try await withCheckedThrowingContinuation { continuation in
        connection.receive(minimumIncompleteLength: minimum, maximumLength: maximum) {
          data, _, complete, error in
          if let data, !data.isEmpty {
            continuation.resume(returning: data)
          } else if error != nil || complete {
            continuation.resume(throwing: RTMPPublisherError.connectionFailed)
          } else {
            continuation.resume(returning: Data())
          }
        }
      }
    }

    public func close() async {
      connection?.cancel()
      connection = nil
    }
  }

  private final class ContinuationGate: Sendable {
    private let continuation: Mutex<CheckedContinuation<Void, any Error>?>

    init(_ continuation: CheckedContinuation<Void, any Error>) {
      self.continuation = Mutex(continuation)
    }

    func resume(returning value: Void) {
      take()?.resume(returning: value)
    }

    func resume(throwing error: any Error) {
      take()?.resume(throwing: error)
    }

    /// Takes the continuation at most once; callers resume it outside the lock.
    private func take() -> CheckedContinuation<Void, any Error>? {
      continuation.withLock { $0.take() }
    }
  }
#endif
