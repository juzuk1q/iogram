import Foundation
import Postbox
import SwiftSignalKit

private let arrowBadgeNumberRange: ClosedRange<Int32> = 1 ... 9_999_999

/// Lab numbers are stored per peer. The regular catalog does not consult this provider.
public final class LocalDebugBadgeProvider: IOExteraBadgeProvider {
    public static let shared = LocalDebugBadgeProvider()

    private init() {}

    public static func parseNumber(_ text: String) -> Int32? {
        guard text.utf8.count <= 7,
              text.utf8.allSatisfy({ (48 ... 57).contains($0) }),
              let number = Int32(text), arrowBadgeNumberRange.contains(number) else { return nil }
        return number
    }

    private func key(for peerId: PeerId) -> String {
        return "io.arrowBadgeLab.number.\(peerId.toInt64())"
    }

    public func setNumber(_ number: Int32?, forPeerId peerId: PeerId) {
        if let number {
            guard arrowBadgeNumberRange.contains(number) else { return }
            UserDefaults.standard.set(Int(number), forKey: self.key(for: peerId))
        } else {
            UserDefaults.standard.removeObject(forKey: self.key(for: peerId))
        }
    }

    public func resolveBadge(forPeerId peerId: PeerId) -> IOExteraBadgeResolved? {
        guard let number = Int32(exactly: UserDefaults.standard.integer(forKey: self.key(for: peerId))),
              arrowBadgeNumberRange.contains(number) else { return nil }
        return IOExteraBadgeResolved(peerId: peerId, documentId: 0, text: nil, status: .default, number: number, kind: .arrow, source: .localDebug)
    }

    public func descriptionPreview(forPeerId peerId: PeerId, official: Bool, title: String, description: String) -> IOExteraBadgeResolved {
        return IOExteraBadgeResolved(
            peerId: peerId,
            documentId: 0,
            text: nil,
            status: .default,
            number: official ? nil : (self.resolveBadge(forPeerId: peerId)?.number ?? 8811),
            kind: official ? .rosetteOfficial : .custom,
            description: description,
            source: .localDebug,
            title: title
        )
    }
}

/// Disabled without an explicitly configured HTTPS URL; lookups read the in-memory cache only.
public final class RemoteJSONBadgeProvider: IOExteraBadgeProvider, @unchecked Sendable {
    private struct Catalog: Decodable {
        let version: Int
        let badges: [Entry]
    }

    private struct Entry: Decodable {
        let peerId: String
        let kind: IOExteraBadgeKind
        let number: Int32?
        let title: String
        let description: String?
        let colorRGB: UInt32?
        let documentId: String?
    }

    private let url: URL?
    private let cache = Atomic(value: [Int64: IOExteraBadgeResolved]())
    private let refreshing = Atomic(value: false)

    public init(url: URL? = nil) {
        if let url, url.scheme?.lowercased() == "https", url.host != nil, url.user == nil, url.password == nil {
            self.url = url
        } else {
            self.url = nil
        }
    }

    public func resolveBadge(forPeerId peerId: PeerId) -> IOExteraBadgeResolved? {
        return self.cache.with { $0[peerId.toInt64()] }
    }

    public func refresh() {
        guard let url = self.url, !self.refreshing.swap(true) else { return }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8.0
        configuration.timeoutIntervalForResource = 8.0
        let session = URLSession(configuration: configuration)
        session.dataTask(with: url) { [weak self] data, response, error in
            guard let self else { return }
            defer { let _ = self.refreshing.swap(false) }
            guard error == nil, let response = response as? HTTPURLResponse,
                  (200 ..< 300).contains(response.statusCode), response.url?.scheme?.lowercased() == "https",
                  let data, data.count <= 1_048_576,
                  let catalog = try? JSONDecoder().decode(Catalog.self, from: data), catalog.version == 1 else { return }
            var resolved: [Int64: IOExteraBadgeResolved] = [:]
            for entry in catalog.badges {
                guard let rawId = Int64(entry.peerId), rawId > 0 else { continue }
                let peerId = PeerId(rawId)
                switch peerId.namespace {
                case Namespaces.Peer.CloudUser, Namespaces.Peer.CloudGroup, Namespaces.Peer.CloudChannel:
                    break
                default:
                    continue
                }
                guard peerId.id._internalGetInt64Value() > 0, resolved[rawId] == nil else { continue }
                let title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty, title.count <= 120, (entry.description?.count ?? 0) <= 512,
                      entry.number.map({ arrowBadgeNumberRange.contains($0) }) ?? true,
                      (entry.colorRGB ?? 0) <= 0xFFFFFF else { continue }
                let documentId = entry.documentId.flatMap { Int64($0) } ?? 0
                if (entry.kind == .custom || entry.kind == .standard) && documentId <= 0 { continue }
                resolved[rawId] = IOExteraBadgeResolved(peerId: peerId, documentId: documentId, text: nil, status: .default, number: entry.number, kind: entry.kind, colorRGB: entry.colorRGB, description: entry.description, source: .remoteJSON, title: title)
            }
            let _ = self.cache.swap(resolved)
        }.resume()
        session.finishTasksAndInvalidate()
    }
}
