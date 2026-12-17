import Foundation
import Network
import Observation

/// A Mac running Cadence that answered on the local network.
public struct FoundComputer: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public var name: String
    public var host: String
    public var port: UInt16
}

/// Looks for Cadence on the Mac over Bonjour, so nobody has to type an address.
/// The first time, iOS asks the user to allow Local Network access.
@MainActor
@Observable
public final class ComputerFinder {
    public private(set) var computers: [FoundComputer] = []
    public private(set) var searching = false
    /// Local Network access was refused (or the network is off).
    public private(set) var blocked = false

    private var browser: NWBrowser?
    private var resolving: [String: NWConnection] = [:]

    public init() {}

    public func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjour(type: "_cadence._tcp", domain: nil), using: .tcp)
        browser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in self?.stateChanged(state) }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in self?.resultsChanged(results) }
        }
        browser.start(queue: .main)
        self.browser = browser
        searching = true
    }

    public func stop() {
        browser?.cancel()
        browser = nil
        for connection in resolving.values { connection.cancel() }
        resolving = [:]
        searching = false
    }

    private func stateChanged(_ state: NWBrowser.State) {
        switch state {
        case .ready:
            blocked = false
        case .waiting, .failed:
            blocked = true
        default:
            break
        }
    }

    private func resultsChanged(_ results: Set<NWBrowser.Result>) {
        var names: Set<String> = []
        for result in results {
            guard case let .service(name, _, _, _) = result.endpoint else { continue }
            names.insert(name)
            if !computers.contains(where: { $0.name == name }), resolving[name] == nil {
                resolve(name: name, endpoint: result.endpoint)
            }
        }
        computers.removeAll { !names.contains($0.name) }
    }

    /// Turn a Bonjour name into an address by opening a connection to it.
    private func resolve(name: String, endpoint: NWEndpoint) {
        let parameters = NWParameters.tcp
        if let ip = parameters.defaultProtocolStack.internetProtocolStack.first as? NWProtocolIP.Options {
            ip.version = .v4
        }
        let connection = NWConnection(to: endpoint, using: parameters)
        resolving[name] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            switch state {
            case .ready:
                var found: (String, UInt16)?
                if case let .hostPort(host, port)? = connection?.currentPath?.remoteEndpoint {
                    // Drop a trailing interface name such as `%en0`.
                    let text = "\(host)".split(separator: "%").first.map(String.init) ?? "\(host)"
                    found = (text, port.rawValue)
                }
                connection?.cancel()
                Task { @MainActor in
                    self?.resolving[name] = nil
                    if let found { self?.add(FoundComputer(name: name, host: found.0, port: found.1)) }
                }
            case .failed, .cancelled:
                Task { @MainActor in self?.resolving[name] = nil }
            default:
                break
            }
        }
        connection.start(queue: .main)
    }

    private func add(_ computer: FoundComputer) {
        computers.removeAll { $0.name == computer.name }
        computers.append(computer)
        computers.sort { $0.name < $1.name }
    }
}
