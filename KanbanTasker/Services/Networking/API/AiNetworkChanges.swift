import Foundation
import Network

/// A view-owned signal only. It never classifies the network or transmits location.
nonisolated enum AiNetworkChanges {
    static func events() -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { _ in continuation.yield(()) }
            continuation.onTermination = { @Sendable _ in monitor.cancel() }
            monitor.start(queue: DispatchQueue(label: "Kora availability network changes"))
        }
    }
}
