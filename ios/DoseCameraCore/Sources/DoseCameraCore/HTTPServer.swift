import Foundation
import Network

/// A very small HTTP/1.1 server on Apple's Network framework. A connection is
/// kept open for further requests: opening a new one for each of 30 frames a
/// second made a real phone stall for seconds at a time.
public final class HTTPServer: @unchecked Sendable {
    public typealias Handler = (HTTPRequest, @escaping (HTTPResponse) -> Void) -> Void

    public enum State: Equatable, Sendable {
        case starting
        case ready(port: UInt16)
        case failed(String)
        case stopped
    }

    private let requestedPort: UInt16
    private let bonjourType: String?
    private let handler: Handler
    private let queue = DispatchQueue(label: "senxe.dosecamera.http")
    private var listener: NWListener?
    private var onState: ((State) -> Void)?
    /// How long a client may take to send a whole request.
    private let requestTimeoutS: Double
    /// How long a connection may sit between requests. Puffs can be many seconds apart.
    private let idleTimeoutS: Double

    /// - Parameters:
    ///   - port: TCP port to listen on; 0 lets the system pick one (used by tests).
    ///   - bonjourType: if set, advertise the server on the local network under this
    ///     service type. On iOS this is also what makes the system ask the user for
    ///     local-network permission.
    public init(port: UInt16, bonjourType: String? = nil, requestTimeoutS: Double = 10.0, idleTimeoutS: Double = 120.0,
        handler: @escaping Handler) {
        self.requestedPort = port
        self.bonjourType = bonjourType
        self.requestTimeoutS = requestTimeoutS
        self.idleTimeoutS = idleTimeoutS
        self.handler = handler
    }

    /// Start listening. `onState` is called on a private queue.
    public func start(onState: @escaping (State) -> Void) {
        queue.async {
            self.onState = onState
            onState(.starting)
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            let listener: NWListener
            do {
                if self.requestedPort == 0 {
                    listener = try NWListener(using: parameters)
                } else if let port = NWEndpoint.Port(rawValue: self.requestedPort) {
                    listener = try NWListener(using: parameters, on: port)
                } else {
                    onState(.failed("invalid port \(self.requestedPort)"))
                    return
                }
            } catch {
                onState(.failed("could not listen on port \(self.requestedPort): \(error.localizedDescription)"))
                return
            }
            if let bonjourType = self.bonjourType {
                listener.service = NWListener.Service(type: bonjourType)
            }
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.onState?(.ready(port: listener?.port?.rawValue ?? self.requestedPort))
                case .failed(let error):
                    self.onState?(.failed(error.localizedDescription))
                case .cancelled:
                    self.onState?(.stopped)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            self.listener = listener
            listener.start(queue: self.queue)
        }
    }

    public func stop() {
        queue.async {
            self.listener?.cancel()
            self.listener = nil
        }
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(on: connection, buffer: Data(), deadline: armDeadline(for: connection, after: requestTimeoutS))
    }

    /// Close the connection unless the returned item is cancelled in time.
    private func armDeadline(for connection: NWConnection, after seconds: Double) -> DispatchWorkItem {
        let deadline = DispatchWorkItem { [weak connection] in
            connection?.cancel()
        }
        queue.asyncAfter(deadline: .now() + seconds, execute: deadline)
        return deadline
    }

    private func receive(on connection: NWConnection, buffer: Data, deadline: DispatchWorkItem) {
        switch HTTPParser.parse(buffer) {
        case .complete(let request, let consumed):
            // The request is in; a long wait for the next frame is now allowed.
            deadline.cancel()
            let rest = Data(buffer.dropFirst(consumed))
            handler(request) { [weak self] response in
                self?.send(response, on: connection, keepAlive: request.wantsKeepAlive, rest: rest)
            }
            return
        case .invalid(let reason):
            deadline.cancel()
            send(.error(reason, status: 400), on: connection, keepAlive: false, rest: Data())
            return
        case .incomplete:
            break
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] chunk, _, isComplete, error in
            guard let self, let chunk, !chunk.isEmpty, error == nil else {
                deadline.cancel()
                connection.cancel()
                return
            }
            _ = isComplete  // the peer may half-close after its last request; that request still gets its answer
            self.receive(on: connection, buffer: buffer + chunk, deadline: deadline)
        }
    }

    private func send(_ response: HTTPResponse, on connection: NWConnection, keepAlive: Bool, rest: Data) {
        let bytes = response.serialized(keepAlive: keepAlive)
        guard keepAlive else {
            connection.send(
                content: bytes, contentContext: .finalMessage, isComplete: true,
                completion: .contentProcessed { _ in connection.cancel() }
            )
            return
        }
        connection.send(content: bytes, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else {
                connection.cancel()
                return
            }
            self.receive(on: connection, buffer: rest, deadline: self.armDeadline(for: connection, after: self.idleTimeoutS))
        })
    }
}
