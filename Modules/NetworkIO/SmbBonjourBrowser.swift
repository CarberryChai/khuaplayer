import Foundation
import Network
import Observation

struct DiscoveredSMBHost: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let serviceName: String
    let domain: String
}

@MainActor
@Observable
final class SmbBonjourBrowser {
    private(set) var discoveredHosts: [DiscoveredSMBHost] = []
    private(set) var isSearching = false

    @ObservationIgnored private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let newBrowser = NWBrowser(for: .bonjour(type: "_smb._tcp", domain: nil), using: params)
        newBrowser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch state {
                case .ready:
                    self.isSearching = true
                case .failed, .cancelled:
                    self.isSearching = false
                default:
                    break
                }
            }
        }
        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            let hosts: [DiscoveredSMBHost] = results.compactMap { result in
                guard case let .service(name, type, domain, _) = result.endpoint else {
                    return nil
                }
                let fqdn = "\(name).\(domain)".hasSuffix(".")
                    ? String("\(name).\(domain)".dropLast())
                    : "\(name).\(domain)"
                return DiscoveredSMBHost(
                    id: "\(name)|\(type)|\(domain)",
                    name: name,
                    serviceName: fqdn,
                    domain: domain
                )
            }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            Task { @MainActor [weak self] in
                self?.discoveredHosts = hosts
            }
        }
        browser = newBrowser
        isSearching = true
        newBrowser.start(queue: .global(qos: .utility))
    }

    func stop() {
        browser?.cancel()
        browser = nil
        isSearching = false
    }
}
