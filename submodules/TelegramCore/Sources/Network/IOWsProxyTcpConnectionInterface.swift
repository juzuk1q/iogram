import Foundation
import Network
import Security
import MtProtoKit
import SwiftSignalKit

// Native Swift implementation of Flowseal/tg-ws-proxy transport:
// Direct Telegram WebSocket (wss://kws*.web.telegram.org/apiws + optional SNI fronting)
// on DC redirects / default DC IPs / DoH / DNS, with Cloudflare TLS (443) + plain WS (80)
// relays, Happy Eyeballs staggered racing, two-strike quarantine, and direct TCP fallback.

public struct IOWsProxyDiagnosticRouteResult: Equatable {
    public enum Status: Equatable {
        case ok
        case timeout(detail: String?)
        case httpError(code: Int)
        case tlsError(code: Int32, detail: String)
        case networkError(detail: String)
    }

    public let routeId: String
    public let label: String
    public let status: Status
    public let elapsedMs: Int

    public init(routeId: String, label: String, status: Status, elapsedMs: Int) {
        self.routeId = routeId
        self.label = label
        self.status = status
        self.elapsedMs = elapsedMs
    }
}

public struct IOWsProxyLoginStatus {
    public let datacenterId: Int
    public let route: String?
    public let detail: String
}

public enum IOWsProxyDiagnostics {
    private static let backgroundStarted = Atomic(value: false)
    private static let backgroundDisposable = MetaDisposable()
    private static let loginStatusValue = Atomic<IOWsProxyLoginStatus?>(value: nil)

    public static var loginStatus: IOWsProxyLoginStatus? {
        return loginStatusValue.with { $0 }
    }

    public static func setLoginDatacenter(_ datacenterId: Int) {
        let _ = loginStatusValue.swap(IOWsProxyLoginStatus(datacenterId: datacenterId, route: nil, detail: "waiting"))
    }

    fileprivate static func updateLoginRoute(datacenterId: Int, route: String?, detail: String) {
        IODiagnostics.shared.record(.proxy, "DC\(datacenterId) \(route ?? "–"): \(detail)")
        let _ = loginStatusValue.modify { current in
            guard let current, current.datacenterId == datacenterId else { return current }
            return IOWsProxyLoginStatus(datacenterId: datacenterId, route: route, detail: detail)
        }
    }

    public static func startBackgroundIfNeeded() {
        guard !backgroundStarted.swap(true) else { return }
        backgroundDisposable.set(runDc2Diagnostics { _, finished in
            if finished {
                backgroundDisposable.set(nil)
            }
        })
    }

    /// An HTTP upgrade confirms reachability; MTProto responses confirm working routes.
    public static func runDc2Diagnostics(
        progress: @escaping ([IOWsProxyDiagnosticRouteResult], Bool) -> Void
    ) -> Disposable {
        return runDiagnostics(datacenterId: 2, isMedia: false, progress: progress)
    }

    public static func runDiagnostics(datacenterId: Int, isMedia: Bool, progress: @escaping ([IOWsProxyDiagnosticRouteResult], Bool) -> Void) -> Disposable {
        if #available(iOS 12.0, macOS 14.0, *) {
            return IOWsProxyTcpConnectionInterface.runDiagnostics(datacenterId: datacenterId, isMedia: isMedia, progress: progress)
        } else {
            Queue.mainQueue().async {
                progress([], true)
            }
            return EmptyDisposable
        }
    }
}

private final class IOWsProxyBalancer {
    static let shared = IOWsProxyBalancer()

    private struct DiagnosticKey: Hashable {
        let routeId: String
        let dc: Int
        let isMedia: Bool
    }

    private static let defaultCfDomains: [String] = [
        "pclead.co.uk",
        "offshor.co.uk",
        "cakeisalie.co.uk",
        "noskomnadzor.co.uk",
        "lovetrue.co.uk",
        "sorokdva.co.uk",
        "pyatdesyatdva.co.uk",
        "kartoshka.co.uk",
        "sorokodin.co.uk",
        "pyatdesyatodin.co.uk",
        "notelega.co.uk",
        "ebally.co.uk",
        "nebally.co.uk",
        "havegreatday.co.uk",
        "pomogite.co.uk",
        "fixtelega.co.uk",
        "sadnews.co.uk",
        "onedaychamp.co.uk",
        "stopblocking.co.uk",
        "nothingthere.co.uk"
    ]

    private static let remoteDomainsUrl = URL(string: "https://raw.githubusercontent.com/Flowseal/tg-ws-proxy/main/.github/cfproxy-domains.txt")!

    private let lock = NSLock()
    private var fetchedDomains: [String] = []
    private var dohCache: [String: (ip: String, expiresAt: TimeInterval)] = [:]
    private var dohInFlight: Set<String> = []
    private var lastFetchAttempt: TimeInterval = 0
    private var isFetching = false

    private var bestRouteForKey: [String: String] = UserDefaults.standard.dictionary(forKey: "io.wsProxyConfirmedRoutes") as? [String: String] ?? [:]
    private var diagnosticSuccesses: [DiagnosticKey: TimeInterval] = [:]
    private var bestCfDomainForDc: [Int: String] = [:]
    private var consecutiveFailures: [String: Int] = [:]
    private var cooldownUntil: [String: TimeInterval] = [:]
    private var tryFrontingFirst = false
    private var cfTlsWins = 0
    private var cfPlainWins = 0
    private var settingsObserver: NSObjectProtocol?

    private init() {
        self.settingsObserver = NotificationCenter.default.addObserver(
            forName: IOCoreConfig.wsProxySettingsChangedNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.resetRoutingState()
        }
    }

    deinit {
        if let settingsObserver = self.settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
        }
    }

    func resetRoutingState() {
        self.lock.lock()
        self.bestCfDomainForDc.removeAll()
        self.consecutiveFailures.removeAll()
        self.cooldownUntil.removeAll()
        self.tryFrontingFirst = false
        self.cfTlsWins = 0
        self.cfPlainWins = 0
        self.lock.unlock()
    }

    func refreshRemoteDomainsIfNeeded() {
        let now = CFAbsoluteTimeGetCurrent()
        self.lock.lock()
        if self.isFetching || (now - self.lastFetchAttempt) < 900.0 {
            self.lock.unlock()
            return
        }
        self.isFetching = true
        self.lastFetchAttempt = now
        self.lock.unlock()

        var request = URLRequest(url: Self.remoteDomainsUrl)
        request.timeoutInterval = 6.0
        request.setValue("tg-ws-proxy", forHTTPHeaderField: "User-Agent")
        let task = URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            guard let self else { return }
            defer {
                self.lock.lock()
                self.isFetching = false
                self.lock.unlock()
            }
            guard let httpResponse = response as? HTTPURLResponse,
                  (200 ... 299).contains(httpResponse.statusCode),
                  let data,
                  let text = String(data: data, encoding: .utf8) else {
                return
            }
            let parsed = Self.parseDomainList(text, decodeEncryptedCf: true)
            guard parsed.count >= 3 else {
                return
            }
            self.lock.lock()
            self.fetchedDomains = parsed
            self.lock.unlock()
        }
        task.resume()
    }

    private static func decodeCfDomain(_ s: String) -> String {
        // Port of Flowseal/tg-ws-proxy Caesar shift for *.com -> *.co.uk
        guard s.hasSuffix(".com") else {
            return s
        }
        let prefix = String(s.dropLast(4))
        var letterCount = 0
        for scalar in prefix.unicodeScalars {
            if (scalar.value >= 97 && scalar.value <= 122) || (scalar.value >= 65 && scalar.value <= 90) {
                letterCount += 1
            }
        }
        let shift = letterCount % 26
        var decoded = String.UnicodeScalarView()
        for scalar in prefix.unicodeScalars {
            if scalar.value >= 97 && scalar.value <= 122 {
                let v = ((Int(scalar.value) - 97 - shift + 26) % 26) + 97
                decoded.append(Unicode.Scalar(v)!)
            } else if scalar.value >= 65 && scalar.value <= 90 {
                let v = ((Int(scalar.value) - 65 - shift + 26) % 26) + 65
                decoded.append(Unicode.Scalar(v)!)
            } else {
                decoded.append(scalar)
            }
        }
        return String(decoded) + ".co.uk"
    }

    private static func parseDomainList(_ raw: String, decodeEncryptedCf: Bool) -> [String] {
        let separators = CharacterSet(charactersIn: ",;\r\n \t")
        let tokens = raw.components(separatedBy: separators)
        var seen = Set<String>()
        var result: [String] = []
        for token in tokens {
            var domain = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if domain.isEmpty || domain.hasPrefix("#") {
                continue
            }
            if domain.hasPrefix("https://") {
                domain = String(domain.dropFirst(8))
            } else if domain.hasPrefix("http://") {
                domain = String(domain.dropFirst(7))
            }
            if let slashIdx = domain.firstIndex(of: "/") {
                domain = String(domain[..<slashIdx])
            }
            if domain.hasPrefix("*.") {
                domain = String(domain.dropFirst(2))
            }
            if decodeEncryptedCf {
                domain = Self.decodeCfDomain(domain)
            }
            while domain.hasSuffix(".") {
                domain.removeLast()
            }
            guard !domain.isEmpty, domain.contains(".") else {
                continue
            }
            if seen.insert(domain).inserted {
                result.append(domain)
            }
        }
        return result
    }

    func cachedDoHIp(for host: String) -> String? {
        let now = CFAbsoluteTimeGetCurrent()
        self.lock.lock()
        let entry = self.dohCache[host]
        let shouldResolve = (entry == nil || entry!.expiresAt <= now) && !self.dohInFlight.contains(host)
        if shouldResolve {
            self.dohInFlight.insert(host)
        }
        self.lock.unlock()

        if shouldResolve {
            self.resolveViaDoH(host: host)
        }
        if let entry, entry.expiresAt > now {
            return entry.ip
        }
        return nil
    }

    private func resolveViaDoH(host: String) {
        guard let encoded = host.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://1.1.1.1/dns-query?name=\(encoded)&type=A") else {
            self.lock.lock()
            self.dohInFlight.remove(host)
            self.lock.unlock()
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 3.5
        request.setValue("application/dns-json", forHTTPHeaderField: "Accept")
        let task = URLSession.shared.dataTask(with: request) { [weak self] data, _, _ in
            guard let self else { return }
            defer {
                self.lock.lock()
                self.dohInFlight.remove(host)
                self.lock.unlock()
            }
            guard let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let answers = json["Answer"] as? [[String: Any]] else {
                return
            }
            for ans in answers {
                if let type = ans["type"] as? Int, type == 1,
                   let ip = ans["data"] as? String, !ip.isEmpty {
                    let ttl = TimeInterval(ans["TTL"] as? Int ?? 300)
                    let clampedTtl = max(60.0, min(ttl, 600.0))
                    self.lock.lock()
                    self.dohCache[host] = (ip, CFAbsoluteTimeGetCurrent() + clampedTtl)
                    self.lock.unlock()
                    break
                }
            }
        }
        task.resume()
    }

    func customDomains() -> [String] {
        return Self.parseDomainList(IOCoreConfig.current.wsProxyCustomDomains, decodeEncryptedCf: false)
    }

    func cfDomains(forDc dc: Int, limit: Int) -> (custom: Set<String>, ordered: [String]) {
        self.lock.lock()
        let fetched = self.fetchedDomains
        let preferredCfDomain = self.bestCfDomainForDc[dc]
        let confirmedRoutes = [self.bestRouteForKey["\(dc)_0"], self.bestRouteForKey["\(dc)_1"]].compactMap { $0 }
        let now = CFAbsoluteTimeGetCurrent()
        let successfulRoutes = self.diagnosticSuccesses.compactMap { key, expiry in
            key.dc == dc && expiry > now ? key.routeId : nil
        }
        self.lock.unlock()

        let customList = self.customDomains()
        let customSet = Set(customList)
        var merged: [String] = []
        var seen = Set<String>()
        for d in customList {
            if seen.insert(d).inserted {
                merged.append(d)
            }
        }

        let pool = fetched.isEmpty ? Self.defaultCfDomains : fetched
        let hostPrefix = ":kws\(dc)."
        for route in confirmedRoutes where route.hasPrefix("cf-") {
            let parts = route.components(separatedBy: hostPrefix)
            if parts.count == 2, !parts[1].isEmpty, seen.insert(parts[1]).inserted {
                merged.append(parts[1])
            }
        }
        if let preferredCfDomain, pool.contains(preferredCfDomain), seen.insert(preferredCfDomain).inserted {
            merged.append(preferredCfDomain)
        }

        for domain in pool where successfulRoutes.contains(where: { $0.hasSuffix(".\(domain)") }) {
            if seen.insert(domain).inserted {
                merged.append(domain)
            }
        }

        var remaining = pool.filter { !seen.contains($0) }
        remaining.shuffle()
        for d in remaining {
            if seen.insert(d).inserted {
                merged.append(d)
            }
        }

        let effectiveLimit = max(limit, customList.count)
        if merged.count > effectiveLimit {
            return (customSet, Array(merged.prefix(effectiveLimit)))
        }
        return (customSet, merged)
    }

    var shouldTryFrontingFirst: Bool {
        self.lock.lock()
        let value = self.tryFrontingFirst
        self.lock.unlock()
        return value
    }

    var cfPrefersTls: Bool {
        self.lock.lock()
        let prefers = self.cfTlsWins >= self.cfPlainWins
        self.lock.unlock()
        return prefers
    }

    func preferredRouteId(dc: Int, isMedia: Bool) -> String? {
        let key = "\(dc)_\(isMedia ? 1 : 0)"
        self.lock.lock()
        let val = self.bestRouteForKey[key]
        self.lock.unlock()
        return val
    }

    func noteDiagnostic(routeId: String, dc: Int, isMedia: Bool, succeeded: Bool) {
        let key = DiagnosticKey(routeId: routeId, dc: dc, isMedia: isMedia)
        self.lock.lock()
        if succeeded {
            let now = CFAbsoluteTimeGetCurrent()
            self.diagnosticSuccesses = self.diagnosticSuccesses.filter { $0.value > now }
            self.diagnosticSuccesses[key] = now + 300.0
            self.consecutiveFailures.removeValue(forKey: routeId)
            self.cooldownUntil.removeValue(forKey: routeId)
        } else {
            self.diagnosticSuccesses.removeValue(forKey: key)
        }
        self.lock.unlock()
    }

    func diagnosticSucceeded(routeId: String, dc: Int, isMedia: Bool, isTestDc: Bool) -> Bool {
        guard !isTestDc else { return false }
        self.lock.lock()
        let key = DiagnosticKey(routeId: routeId, dc: dc, isMedia: isMedia)
        let result = (self.diagnosticSuccesses[key] ?? 0.0) > CFAbsoluteTimeGetCurrent()
        self.lock.unlock()
        return result
    }

    func markRouteSuccess(
        dc: Int,
        isMedia: Bool,
        routeId: String,
        usedFronting: Bool?,
        usedCfTls: Bool?,
        cfBaseDomain: String?
    ) {
        let key = "\(dc)_\(isMedia ? 1 : 0)"
        self.lock.lock()
        self.bestRouteForKey[key] = routeId
        UserDefaults.standard.set(self.bestRouteForKey, forKey: "io.wsProxyConfirmedRoutes")
        self.consecutiveFailures.removeValue(forKey: routeId)
        self.cooldownUntil.removeValue(forKey: routeId)
        if let usedFronting {
            self.tryFrontingFirst = usedFronting
        }
        if let usedCfTls {
            if usedCfTls {
                self.cfTlsWins += 1
            } else {
                self.cfPlainWins += 1
            }
        }
        if let cfBaseDomain {
            self.bestCfDomainForDc[dc] = cfBaseDomain
        }
        self.lock.unlock()
    }

    func markRouteFailed(routeId: String, dohHost: String? = nil, immediateCooldown: Bool = false) {
        let now = CFAbsoluteTimeGetCurrent()
        self.lock.lock()
        if self.consecutiveFailures.count > 256 {
            self.consecutiveFailures = self.consecutiveFailures.filter { key, _ in
                (self.cooldownUntil[key] ?? 0.0) > now
            }
        }
        let nextFailures = (self.consecutiveFailures[routeId] ?? 0) + 1
        self.consecutiveFailures[routeId] = nextFailures

        // Quarantine only after 2 consecutive failures
        if immediateCooldown || nextFailures >= 2 {
            if self.cooldownUntil.count > 128 {
                self.cooldownUntil = self.cooldownUntil.filter { $0.value > now }
            }
            self.cooldownUntil[routeId] = now + 180.0
            self.diagnosticSuccesses = self.diagnosticSuccesses.filter { $0.key.routeId != routeId }
            if let dohHost {
                self.dohCache.removeValue(forKey: dohHost)
            }
        }
        self.lock.unlock()
    }

    func isInCooldown(routeId: String) -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        self.lock.lock()
        let until = self.cooldownUntil[routeId] ?? 0.0
        self.lock.unlock()
        return now < until
    }

    func cooldownDeadline(routeId: String) -> TimeInterval {
        self.lock.lock()
        let result = self.cooldownUntil[routeId] ?? 0.0
        self.lock.unlock()
        return result
    }
}

@available(iOS 12.0, macOS 14.0, *)
final class IOWsProxyTcpConnectionInterface: NSObject, MTTcpConnectionInterface {
    private struct ReadRequest {
        let length: Int
        let tag: Int
    }

    private enum RouteCategory {
        case directWs(fronted: Bool, dohHost: String?)
        case cloudflare(useTLS: Bool, baseDomain: String, dohHost: String?)
        case directTcp
    }

    private enum RouteKind {
        case webSocket(connectHost: String, port: UInt16, httpHost: String, sni: String?, path: String, useTLS: Bool, trustAnyCert: Bool, timeout: Double)
        case directTcp(host: String, port: UInt16, timeout: Double)
    }

    private struct CandidateRoute {
        let id: String
        let label: String
        let category: RouteCategory
        let kind: RouteKind

        var timeout: Double {
            switch self.kind {
            case let .webSocket(_, _, _, _, _, _, _, timeout),
                 let .directTcp(_, _, timeout):
                return timeout
            }
        }
    }

    private struct SeenRouteKey: Hashable {
        let isTcp: Bool
        let connectHost: String
        let port: UInt16
        let httpHost: String
        let sni: String
        let useTLS: Bool
        let path: String
    }

    private static let dcRedirectIp = "149.154.167.220"
    private static let dcDefaultIps: [Int: String] = [
        1: "149.154.175.50",
        2: "149.154.167.51",
        3: "149.154.175.100",
        4: "149.154.167.91",
        5: "149.154.171.5",
        203: "91.105.192.100"
    ]
    private static let dcTestIps: [Int: String] = [
        1: "149.154.175.10",
        2: "149.154.167.40",
        3: "149.154.175.117"
    ]
    private static let cfConnectTimeout: Double = 4.0
    private static let frontingSni = "sprinthost.ru"
    private static let happyEyeballsStagger: Double = 0.35

    // Reserved obfuscated2 prefixes: Flowseal/tg-ws-proxy (MIT), proxy/utils.py.
    private static let reservedObfs2Prefixes: [[UInt8]] = [
        Array("HEAD".utf8), Array("POST".utf8), Array("GET ".utf8), Array("OPTI".utf8),
        [0xdd, 0xdd, 0xdd, 0xdd], [0xee, 0xee, 0xee, 0xee], [0x16, 0x03, 0x01, 0x02]
    ]

    private static func hasReservedObfs2Prefix(_ bytes: [UInt8]) -> Bool {
        return bytes[0] == 0xef || bytes[4 ..< 8].allSatisfy { $0 == 0 }
            || Self.reservedObfs2Prefixes.contains(Array(bytes[0 ..< 4]))
    }

    private static func buildCandidates(
        dc: Int,
        isMedia: Bool,
        isTestDc: Bool,
        fallbackHost: String,
        fallbackPort: UInt16,
        mode: Int32,
        applyCooldownFilter: Bool,
        logPrefix: String
    ) -> [CandidateRoute] {
        let balancer = IOWsProxyBalancer.shared
        let wsDc = (dc == 203) ? 2 : dc
        let path = isTestDc ? "/apiws_test" : "/apiws"
        let directWsHosts = isMedia
            ? ["kws\(wsDc)-1.web.telegram.org", "kws\(wsDc).web.telegram.org"]
            : ["kws\(wsDc).web.telegram.org"]

        let frontingModes: [Bool] = balancer.shouldTryFrontingFirst ? [true, false] : [false, true]
        let tlsFirst = balancer.cfPrefersTls

        var list: [CandidateRoute] = []
        var seen = Set<SeenRouteKey>()

        func appendCandidate(_ candidate: CandidateRoute) {
            let key: SeenRouteKey
            switch candidate.kind {
            case let .webSocket(connectHost, port, httpHost, sni, routePath, useTLS, _, _):
                key = SeenRouteKey(
                    isTcp: false,
                    connectHost: connectHost,
                    port: port,
                    httpHost: httpHost,
                    sni: sni ?? "",
                    useTLS: useTLS,
                    path: routePath
                )
            case let .directTcp(host, port, _):
                key = SeenRouteKey(
                    isTcp: true,
                    connectHost: host,
                    port: port,
                    httpHost: "",
                    sni: "",
                    useTLS: false,
                    path: ""
                )
            }
            if seen.insert(key).inserted {
                list.append(candidate)
            }
        }

        if mode != 2 {
            // Direct WebSocket candidates:
            // 1) Static DC redirect IPs (DC2/DC4 -> 149.154.167.220) + DC_DEFAULT_IPS / DC_TEST_IPS with fronting & plain SNI
            // 2) DoH (1.1.1.1) or system DNS fallback (if distinct IP)
            var directIps: [String] = []
            var seenIps = Set<String>()
            if isTestDc {
                if let testIp = Self.dcTestIps[wsDc], seenIps.insert(testIp).inserted {
                    directIps.append(testIp)
                }
            } else {
                if (wsDc == 2 || wsDc == 4), seenIps.insert(Self.dcRedirectIp).inserted {
                    directIps.append(Self.dcRedirectIp)
                }
                if let dcIp = Self.dcDefaultIps[dc], seenIps.insert(dcIp).inserted {
                    directIps.append(dcIp)
                }
                if dc == 203, let dc2Ip = Self.dcDefaultIps[2], seenIps.insert(dc2Ip).inserted {
                    directIps.append(dc2Ip)
                }
            }

            for host in directWsHosts {
                for ip in directIps {
                    for fronted in frontingModes {
                        let sni = fronted ? Self.frontingSni : host
                        let timeout = 4.0
                        let routeId = fronted ? "ws-ip-front:\(ip):\(host)" : "ws-ip:\(ip):\(host)"
                        let label = fronted ? "ws-ip \(ip) (\(host), front)" : "ws-ip \(ip) (\(host))"
                        appendCandidate(CandidateRoute(
                            id: routeId,
                            label: label,
                            category: .directWs(fronted: fronted, dohHost: nil),
                            kind: .webSocket(
                                connectHost: ip,
                                port: 443,
                                httpHost: host,
                                sni: sni,
                                path: path,
                                useTLS: true,
                                trustAnyCert: true,
                                timeout: timeout
                            )
                        ))
                    }
                }

                if let dohIp = balancer.cachedDoHIp(for: host) {
                    for fronted in frontingModes {
                        let sni = fronted ? Self.frontingSni : host
                        let timeout = 4.0
                        let routeId = fronted ? "ws-doh-front:\(dohIp):\(host)" : "ws-doh:\(dohIp):\(host)"
                        let label = fronted ? "ws-doh \(dohIp) (\(host), front)" : "ws-doh \(dohIp) (\(host))"
                        appendCandidate(CandidateRoute(
                            id: routeId,
                            label: label,
                            category: .directWs(fronted: fronted, dohHost: host),
                            kind: .webSocket(
                                connectHost: dohIp,
                                port: 443,
                                httpHost: host,
                                sni: sni,
                                path: path,
                                useTLS: true,
                                trustAnyCert: true,
                                timeout: timeout
                            )
                        ))
                    }
                } else {
                    for fronted in frontingModes {
                        let sni = fronted ? Self.frontingSni : host
                        let timeout = 4.0
                        let routeId = fronted ? "ws-dns-front:\(host)" : "ws-dns:\(host)"
                        let label = fronted ? "ws-dns \(host) (front)" : "ws-dns \(host)"
                        appendCandidate(CandidateRoute(
                            id: routeId,
                            label: label,
                            category: .directWs(fronted: fronted, dohHost: nil),
                            kind: .webSocket(
                                connectHost: host,
                                port: 443,
                                httpHost: host,
                                sni: sni,
                                path: path,
                                useTLS: true,
                                trustAnyCert: true,
                                timeout: timeout
                            )
                        ))
                    }
                }
            }
        }

        if !isTestDc {
            let cfLimit = 20
            // Flowseal/tg-ws-proxy (MIT), proxy/bridge.py: CF uses the logical DC.
            // Only the direct Telegram WebSocket host aliases DC203 to DC2.
            let (customSet, cfDomains) = balancer.cfDomains(forDc: dc, limit: cfLimit)

            // Order CF attempts:
            // - Custom user domains test both primary and secondary transport (443/80) back-to-back first.
            // - Pool domains alternate TLS (443) and plain ws:// (80) across domains on pass 1,
            //   then cover the opposite transport per domain on pass 2.
            var cfPlan: [(domain: String, useTLS: Bool)] = []
            var poolDomains: [String] = []
            for domain in cfDomains {
                if customSet.contains(domain) {
                    cfPlan.append((domain, tlsFirst))
                    cfPlan.append((domain, !tlsFirst))
                } else {
                    poolDomains.append(domain)
                }
            }
            for (idx, domain) in poolDomains.enumerated() {
                let useTLS = (idx % 2 == 0) ? tlsFirst : !tlsFirst
                cfPlan.append((domain, useTLS))
            }
            for (idx, domain) in poolDomains.enumerated() {
                let useTLS = (idx % 2 == 0) ? !tlsFirst : tlsFirst
                cfPlan.append((domain, useTLS))
            }

            for (domain, useTLS) in cfPlan {
                let cfHost = "kws\(dc).\(domain)"
                let dohIp = balancer.cachedDoHIp(for: cfHost)
                let connectHost = dohIp ?? cfHost
                let port: UInt16 = useTLS ? 443 : 80
                let sni: String? = useTLS ? cfHost : nil
                let timeout = Self.cfConnectTimeout

                let prefix = useTLS
                    ? (dohIp != nil ? "cf-doh-tls" : "cf-tls")
                    : (dohIp != nil ? "cf-doh-ws" : "cf-ws")
                let baseLabel = useTLS ? "cf-tls \(cfHost)" : "cf-ws \(cfHost):80"
                let routeId: String
                let label: String
                if let dohIp {
                    routeId = "\(useTLS ? "cf-tls" : "cf-ws"):\(cfHost)"
                    label = "\(baseLabel) [\(dohIp)]"
                } else {
                    routeId = "\(prefix):\(cfHost)"
                    label = baseLabel
                }

                appendCandidate(CandidateRoute(
                    id: routeId,
                    label: label,
                    category: .cloudflare(useTLS: useTLS, baseDomain: domain, dohHost: dohIp != nil ? cfHost : nil),
                    kind: .webSocket(
                        connectHost: connectHost,
                        port: port,
                        httpHost: cfHost,
                        sni: sni,
                        path: path,
                        useTLS: useTLS,
                        trustAnyCert: useTLS,
                        timeout: timeout
                    )
                ))
            }
        }

        if !fallbackHost.isEmpty {
            appendCandidate(CandidateRoute(
                id: "tcp:\(fallbackHost):\(fallbackPort)",
                label: "tcp \(fallbackHost):\(fallbackPort)",
                category: .directTcp,
                kind: .directTcp(host: fallbackHost, port: fallbackPort, timeout: 10.0)
            ))
        }

        guard applyCooldownFilter else {
            return list
        }

        let nonTcp = list.filter {
            if case .directTcp = $0.category { return false }
            return true
        }
        let tcpOnly = list.filter {
            if case .directTcp = $0.category { return true }
            return false
        }

        let preferredId = balancer.preferredRouteId(dc: dc, isMedia: isMedia)
        var healthyNonTcp = nonTcp.filter { !balancer.isInCooldown(routeId: $0.id) }
        let rankedRoutes = healthyNonTcp.enumerated().map { entry -> (index: Int, route: CandidateRoute, rank: Int) in
            let route = entry.element
            let rank: Int
            if balancer.diagnosticSucceeded(routeId: route.id, dc: dc, isMedia: isMedia, isTestDc: isTestDc) {
                rank = 0
            } else if route.id == preferredId {
                rank = 1
            } else if case .cloudflare = route.category {
                rank = 2
            } else {
                rank = 3
            }
            return (entry.offset, route, rank)
        }
        healthyNonTcp = rankedRoutes.sorted { lhs, rhs in
            return lhs.rank == rhs.rank ? lhs.index < rhs.index : lhs.rank < rhs.rank
        }.map { $0.route }

        if healthyNonTcp.isEmpty && !nonTcp.isEmpty {
            Logger.shared.log("IOWsProxy", "\(logPrefix) all WS/CF routes in cooldown for DC\(dc)\(isMedia ? "m" : "")")
            let cooledRoutes = nonTcp.enumerated().map { entry in
                return (index: entry.offset, route: entry.element, deadline: balancer.cooldownDeadline(routeId: entry.element.id))
            }
            healthyNonTcp = cooledRoutes.sorted { lhs, rhs in
                return lhs.deadline == rhs.deadline ? lhs.index < rhs.index : lhs.deadline < rhs.deadline
            }.prefix(4).map { $0.route }
        }

        return healthyNonTcp + tcpOnly
    }

    private static func makeNWParameters(for kind: RouteKind, tlsVerifyQueue: DispatchQueue) -> (host: String, port: UInt16, timeout: Double, isWebSocket: Bool, parameters: NWParameters) {
        switch kind {
        case let .webSocket(connectHost, port, _, sni, _, useTLS, trustAnyCert, attemptTimeout):
            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.noDelay = true
            tcpOptions.enableKeepalive = true
            tcpOptions.keepaliveIdle = 10
            tcpOptions.keepaliveCount = 2
            tcpOptions.keepaliveInterval = 5

            let parameters: NWParameters
            if useTLS {
                let tlsOptions = NWProtocolTLS.Options()
                let sec = tlsOptions.securityProtocolOptions
                if let sni {
                    sec_protocol_options_set_tls_server_name(sec, sni)
                }
                sec_protocol_options_add_tls_application_protocol(sec, "http/1.1")
                if trustAnyCert {
                    sec_protocol_options_set_verify_block(sec, { _, _, complete in
                        complete(true)
                    }, tlsVerifyQueue)
                }
                parameters = NWParameters(tls: tlsOptions, tcp: tcpOptions)
            } else {
                parameters = NWParameters(tls: nil, tcp: tcpOptions)
            }
            parameters.preferNoProxies = true
            return (connectHost, port, attemptTimeout, true, parameters)

        case let .directTcp(host, port, attemptTimeout):
            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.noDelay = true
            tcpOptions.enableKeepalive = true
            tcpOptions.keepaliveIdle = 5
            tcpOptions.keepaliveCount = 2
            tcpOptions.keepaliveInterval = 5
            tcpOptions.enableFastOpen = true
            let parameters = NWParameters(tls: nil, tcp: tcpOptions)
            parameters.preferNoProxies = true
            return (host, port, attemptTimeout, false, parameters)
        }
    }

    private static func buildWsUpgradeRequest(httpHost: String, path: String) -> Data {
        var keyBytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, keyBytes.count, &keyBytes)
        let secKey = Data(keyBytes).base64EncodedString()

        let req = "GET \(path) HTTP/1.1\r\n"
            + "Host: \(httpHost)\r\n"
            + "Upgrade: websocket\r\n"
            + "Connection: Upgrade\r\n"
            + "Sec-WebSocket-Key: \(secKey)\r\n"
            + "Sec-WebSocket-Version: 13\r\n"
            + "Sec-WebSocket-Protocol: binary\r\n"
            + "\r\n"
        return Data(req.utf8)
    }

    private static func describeNWError(_ error: NWError) -> (isTls: Bool, tlsCode: Int32, summary: String) {
        switch error {
        case let .posix(code):
            let desc = NSError(domain: NSPOSIXErrorDomain, code: Int(code.rawValue), userInfo: nil).localizedDescription
            return (false, 0, "POSIX \(code.rawValue) (\(desc))")
        case let .dns(type):
            return (false, 0, "DNS \(type)")
        case let .tls(status):
            let desc = (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
            return (true, Int32(status), "TLS \(status) (\(desc))")
        default:
            return (false, 0, "\(error)")
        }
    }

    private static func connectionStage(for route: RouteKind, waitingError: NWError?) -> String {
        if let waitingError {
            switch waitingError {
            case .dns: return "DNS"
            case .tls: return "TLS/SNI"
            default: break
            }
        }
        switch route {
        case let .webSocket(_, _, _, _, _, useTLS, _, _):
            return useTLS ? "connection (DNS/TCP/TLS)" : "connection (DNS/TCP)"
        case .directTcp:
            return "TCP"
        }
    }

    private final class DiagnosticsRunner {
        private let queue: Queue
        private let candidates: [CandidateRoute]
        private let progress: ([IOWsProxyDiagnosticRouteResult], Bool) -> Void

        private var index = 0
        private var results: [IOWsProxyDiagnosticRouteResult] = []
        private var activeConnection: NWConnection?
        private var probeTimer: SwiftSignalKit.Timer?
        private var activeBuffer = Data()
        private var activeStartedAt: TimeInterval = 0.0
        private var mtprotoStartedAt: TimeInterval?
        private var activeWaitingError: NWError?
        private var isUpgrading = false
        private let datacenterId: Int
        private let isMedia: Bool
        private var probeNonce = Data()
        private var probeKey = Data()
        private var probeIv = Data()
        private var probeCiphertext = Data()
        private var probeFrames = Data()
        private let deadline = ProcessInfo.processInfo.systemUptime + 32
        private var probeFinished = false
        private var cancelled = false

        init(
            queue: Queue,
            candidates: [CandidateRoute],
            datacenterId: Int,
            isMedia: Bool,
            progress: @escaping ([IOWsProxyDiagnosticRouteResult], Bool) -> Void
        ) {
            self.queue = queue
            self.candidates = candidates
            self.datacenterId = datacenterId
            self.isMedia = isMedia
            self.progress = progress
        }

        func start() {
            self.queue.async { [weak self] in
                guard let self, !self.cancelled else { return }
                Logger.shared.log("IOWsProxy", "[Diagnostics] starting DC\(self.datacenterId)\(self.isMedia ? " media" : "") probe batch (\(self.candidates.count) routes)")
                self.runNext()
            }
        }

        func cancel() {
            self.queue.async {
                guard !self.cancelled else { return }
                self.cancelled = true
                self.cleanupActiveProbe()
                Logger.shared.log("IOWsProxy", "[Diagnostics] cancelled")
            }
        }

        private func cleanupActiveProbe() {
            self.probeTimer?.invalidate()
            self.probeTimer = nil
            if let conn = self.activeConnection {
                self.activeConnection = nil
                conn.stateUpdateHandler = nil
                conn.cancel()
            }
            self.activeBuffer.removeAll(keepingCapacity: false)
            self.activeWaitingError = nil
            self.probeCiphertext.removeAll()
            self.probeFrames.removeAll()
        }

        private func runNext() {
            guard !self.cancelled else { return }
            self.cleanupActiveProbe()

            guard self.index < self.candidates.count else {
                let finalResults = self.results
                Logger.shared.log("IOWsProxy", "[Diagnostics] finished \(finalResults.count) probes")
                Queue.mainQueue().async {
                    self.progress(finalResults, true)
                }
                return
            }

            let candidate = self.candidates[self.index]
            self.index += 1
            self.probeFinished = false
            self.isUpgrading = false
            self.mtprotoStartedAt = nil
            self.activeStartedAt = ProcessInfo.processInfo.systemUptime
            self.activeWaitingError = nil
            self.activeBuffer.removeAll(keepingCapacity: true)

            let setup = IOWsProxyTcpConnectionInterface.makeNWParameters(for: candidate.kind, tlsVerifyQueue: self.queue.queue)
            let remaining = self.deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 {
                let skipped = self.candidates[(self.index - 1)...]
                self.index = self.candidates.count
                self.results.append(contentsOf: skipped.map {
                    Logger.shared.log("IOWsProxy", "[Diagnostics] \($0.id) skipped: overall deadline")
                    return IOWsProxyDiagnosticRouteResult(routeId: $0.id, label: $0.label, status: .timeout(detail: "overall deadline before probe"), elapsedMs: 0)
                })
                self.runNext()
                return
            }
            let probeTimeout = min(8, setup.timeout, remaining)

            guard let nwPort = NWEndpoint.Port(rawValue: setup.port) else {
                self.completeProbe(candidate: candidate, status: .networkError(detail: "invalid port \(setup.port)"))
                return
            }

            let connection = NWConnection(host: NWEndpoint.Host(setup.host), port: nwPort, using: setup.parameters)
            self.activeConnection = connection

            let queue = self.queue
            connection.stateUpdateHandler = { [weak self] state in
                queue.async {
                    guard let self, !self.cancelled, !self.probeFinished, self.activeConnection === connection else { return }
                    switch state {
                    case .ready:
                        if case let .webSocket(_, _, httpHost, _, path, _, _, _) = candidate.kind {
                            self.isUpgrading = true
                            self.activeWaitingError = nil
                            let reqData = IOWsProxyTcpConnectionInterface.buildWsUpgradeRequest(httpHost: httpHost, path: path)
                            connection.send(content: reqData, completion: .contentProcessed({ [weak self] error in
                                guard let self, let error else { return }
                                self.queue.async {
                                    guard !self.cancelled, !self.probeFinished, self.activeConnection === connection else { return }
                                    self.completeProbe(candidate: candidate, status: .networkError(detail: "WebSocket Upgrade send: \(error.localizedDescription)"))
                                }
                            }))
                            self.receiveWsUpgrade(connection: connection, candidate: candidate)
                        } else {
                            self.startMtprotoCheck(connection: connection, candidate: candidate, isWebSocket: false)
                        }
                    case let .waiting(error):
                        self.activeWaitingError = error
                    case let .failed(error):
                        let info = IOWsProxyTcpConnectionInterface.describeNWError(error)
                        if info.isTls {
                            self.completeProbe(candidate: candidate, status: .tlsError(code: info.tlsCode, detail: info.summary))
                        } else {
                            self.completeProbe(candidate: candidate, status: .networkError(detail: info.summary))
                        }
                    default:
                        break
                    }
                }
            }

            let timer = SwiftSignalKit.Timer(timeout: probeTimeout, repeat: false, completion: { [weak self] in
                guard let self, !self.cancelled, !self.probeFinished, self.activeConnection === connection else { return }
                let stage = self.isUpgrading ? "WebSocket Upgrade" : IOWsProxyTcpConnectionInterface.connectionStage(for: candidate.kind, waitingError: self.activeWaitingError)
                if let waitingError = self.activeWaitingError {
                    let info = IOWsProxyTcpConnectionInterface.describeNWError(waitingError)
                    if info.isTls {
                        self.completeProbe(candidate: candidate, status: .tlsError(code: info.tlsCode, detail: info.summary))
                    } else {
                        self.completeProbe(candidate: candidate, status: .timeout(detail: "\(stage): \(info.summary)"))
                    }
                } else {
                    self.completeProbe(candidate: candidate, status: .timeout(detail: stage))
                }
            }, queue: self.queue)
            self.probeTimer = timer
            timer.start()

            connection.start(queue: self.queue.queue)
        }

        private func receiveWsUpgrade(connection: NWConnection, candidate: CandidateRoute) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, context, isComplete, error in
                guard let self else { return }
                self.queue.async {
                    guard !self.cancelled, !self.probeFinished, self.activeConnection === connection else { return }

                    if let data, !data.isEmpty {
                        self.activeBuffer.append(data)
                        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A])
                        if let range = self.activeBuffer.range(of: separator) {
                            let headerData = self.activeBuffer[..<range.lowerBound]
                            let headerString = String(data: headerData, encoding: .utf8) ?? ""
                            let firstLine = headerString.components(separatedBy: "\r\n").first ?? ""
                            let parts = firstLine.split(separator: " ")
                            let statusCode = parts.count >= 2 ? (Int(parts[1]) ?? 0) : 0
                            if statusCode == 101 {
                                let remainder = Data(self.activeBuffer[range.upperBound...])
                                self.activeBuffer.removeAll()
                                self.startMtprotoCheck(connection: connection, candidate: candidate, isWebSocket: true, initialData: remainder)
                            } else {
                                self.completeProbe(candidate: candidate, status: .httpError(code: statusCode))
                            }
                            return
                        } else if self.activeBuffer.count > 16384 {
                            self.completeProbe(candidate: candidate, status: .httpError(code: 0))
                            return
                        }
                    }

                    if let error {
                        let info = IOWsProxyTcpConnectionInterface.describeNWError(error)
                        self.completeProbe(candidate: candidate, status: .networkError(detail: "WebSocket Upgrade: \(info.summary)"))
                        return
                    }

                    let isReadClosed = isComplete && (context?.isFinal ?? true)
                    if isReadClosed {
                        self.completeProbe(candidate: candidate, status: .networkError(detail: "WebSocket Upgrade: EOF"))
                        return
                    }

                    self.receiveWsUpgrade(connection: connection, candidate: candidate)
                }
            }
        }

        private func startMtprotoCheck(connection: NWConnection, candidate: CandidateRoute, isWebSocket: Bool, initialData: Data = Data()) {
            self.isUpgrading = false
            self.probeTimer?.invalidate()
            let now = ProcessInfo.processInfo.systemUptime
            self.mtprotoStartedAt = now
            let timeoutDetail = isWebSocket ? "WS ready, MTProto no resPQ" : "MTProto no resPQ"
            let remaining = self.deadline - now
            guard remaining > 0 else {
                self.completeProbe(candidate: candidate, status: .timeout(detail: timeoutDetail))
                return
            }
            let timer = SwiftSignalKit.Timer(timeout: min(8.0, remaining), repeat: false, completion: { [weak self] in
                guard let self, self.activeConnection === connection, !self.probeFinished else { return }
                self.completeProbe(candidate: candidate, status: .timeout(detail: timeoutDetail))
            }, queue: self.queue)
            self.probeTimer = timer
            timer.start()
            var header = [UInt8](repeating: 0, count: 64)
            var nonce = [UInt8](repeating: 0, count: 16)
            guard SecRandomCopyBytes(kSecRandomDefault, header.count, &header) == errSecSuccess,
                  SecRandomCopyBytes(kSecRandomDefault, nonce.count, &nonce) == errSecSuccess else {
                self.completeProbe(candidate: candidate, status: .networkError(detail: "MTProto: random generation failed"))
                return
            }
            while IOWsProxyTcpConnectionInterface.hasReservedObfs2Prefix(header) {
                guard SecRandomCopyBytes(kSecRandomDefault, header.count, &header) == errSecSuccess else {
                    self.completeProbe(candidate: candidate, status: .networkError(detail: "MTProto: random generation failed"))
                    return
                }
            }
            header.replaceSubrange(56 ..< 60, with: [0xef, 0xef, 0xef, 0xef])
            let dcTag = Int16(self.isMedia ? -self.datacenterId : self.datacenterId)
            let dcBits = UInt16(bitPattern: dcTag)
            header[60] = UInt8(dcBits & 0xff)
            header[61] = UInt8(dcBits >> 8)
            let reversed = Array(header.reversed())
            self.probeKey = Data(reversed[8 ..< 40])
            self.probeIv = Data(reversed[40 ..< 56])
            self.probeNonce = Data(nonce)

            // Abridged transport: 10 four-byte words, then an unencrypted req_pq_multi.
            var packet = [UInt8](repeating: 0, count: 40)
            let messageId = UInt64(Date().timeIntervalSince1970 * 4294967296.0) & ~UInt64(3)
            for index in 0 ..< 8 { packet[8 + index] = UInt8(truncatingIfNeeded: messageId >> (index * 8)) }
            packet[16] = 20
            packet.replaceSubrange(20 ..< 24, with: [0xf1, 0x8e, 0x7e, 0xbe])
            packet.replaceSubrange(24 ..< 40, with: nonce)
            let input = Data(header + [10] + packet)
            guard let encrypted = MTAesCtrDecrypt(input, Data(header[8 ..< 40]), Data(header[40 ..< 56])) else {
                self.completeProbe(candidate: candidate, status: .networkError(detail: "MTProto: cipher initialization failed"))
                return
            }
            let initData = Data(header[0 ..< 56]) + encrypted.subdata(in: 56 ..< 64)
            let requestData = encrypted.subdata(in: 64 ..< encrypted.count)
            let initialWire = isWebSocket ? Impl.buildWsFrame(opcode: 0x2, payload: initData) : initData
            let requestWire = isWebSocket ? Impl.buildWsFrame(opcode: 0x2, payload: requestData) : requestData
            connection.send(content: initialWire + requestWire, completion: .contentProcessed({ [weak self] error in
                guard let self, let error else { return }
                self.queue.async {
                    guard self.activeConnection === connection, !self.probeFinished else { return }
                    self.completeProbe(candidate: candidate, status: .networkError(detail: "MTProto send: \(error.localizedDescription)"))
                }
            }))
            if !initialData.isEmpty { self.consumeMtprotoProbe(initialData, connection: connection, candidate: candidate, isWebSocket: isWebSocket) }
            if self.activeConnection === connection {
                self.receiveMtprotoProbe(connection: connection, candidate: candidate, isWebSocket: isWebSocket)
            }
        }

        private func receiveMtprotoProbe(connection: NWConnection, candidate: CandidateRoute, isWebSocket: Bool) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, context, isComplete, error in
                guard let self else { return }
                self.queue.async {
                    guard !self.cancelled, !self.probeFinished, self.activeConnection === connection else { return }
                    if let data, !data.isEmpty { self.consumeMtprotoProbe(data, connection: connection, candidate: candidate, isWebSocket: isWebSocket) }
                    guard self.activeConnection === connection else { return }
                    if let error {
                        self.completeProbe(candidate: candidate, status: .networkError(detail: "MTProto: \(error.localizedDescription)"))
                    } else if isComplete && (context?.isFinal ?? true) {
                        self.completeProbe(candidate: candidate, status: .networkError(detail: "MTProto: connection closed before resPQ"))
                    } else {
                        self.receiveMtprotoProbe(connection: connection, candidate: candidate, isWebSocket: isWebSocket)
                    }
                }
            }
        }

        private func consumeMtprotoProbe(_ data: Data, connection: NWConnection, candidate: CandidateRoute, isWebSocket: Bool) {
            if isWebSocket {
                self.probeFrames.append(data)
                var peerClosed = false
                while self.probeFrames.count >= 2 {
                    let bytes = [UInt8](self.probeFrames)
                    let opcode = bytes[0] & 0x0f
                    var length = Int(bytes[1] & 0x7f)
                    var offset = 2
                    if length == 126 {
                        guard bytes.count >= 4 else { break }
                        length = Int(bytes[2]) << 8 | Int(bytes[3])
                        offset = 4
                    } else if length == 127 {
                        self.completeProbe(candidate: candidate, status: .networkError(detail: "MTProto: oversized WebSocket frame")); return
                    }
                    guard bytes[1] & 0x80 == 0, length <= 16384 else {
                        self.completeProbe(candidate: candidate, status: .networkError(detail: "MTProto: invalid WebSocket frame")); return
                    }
                    guard bytes.count >= offset + length else { break }
                    if opcode == 8 {
                        peerClosed = true
                        break
                    } else if opcode == 9, length <= 125 {
                        let payload = Data(bytes[offset ..< offset + length])
                        connection.send(content: Impl.buildWsFrame(opcode: 0xA, payload: payload), completion: .idempotent)
                    } else if opcode == 2 || opcode == 0 {
                        self.probeCiphertext.append(contentsOf: bytes[offset ..< offset + length])
                    }
                    self.probeFrames = Data(bytes[(offset + length)...])
                }
                self.validateMtprotoReply(candidate: candidate)
                if peerClosed && self.activeConnection === connection {
                    self.completeProbe(candidate: candidate, status: .networkError(detail: "WS established, MTProto closed before resPQ"))
                }
            } else {
                self.probeCiphertext.append(data)
                self.validateMtprotoReply(candidate: candidate)
            }
        }

        private func validateMtprotoReply(candidate: CandidateRoute) {
            guard self.probeCiphertext.count <= 16384 else {
                self.completeProbe(candidate: candidate, status: .networkError(detail: "MTProto: response too large")); return
            }
            guard !self.probeCiphertext.isEmpty else { return }
            guard let plain = MTAesCtrDecrypt(self.probeCiphertext, self.probeKey, self.probeIv) else {
                self.completeProbe(candidate: candidate, status: .networkError(detail: "MTProto: cannot decrypt response"))
                return
            }
            let bytes = [UInt8](plain)
            let prefix: Int
            let length: Int
            if bytes[0] == 0x7f {
                guard bytes.count >= 4 else { return }
                prefix = 4
                length = (Int(bytes[1]) | Int(bytes[2]) << 8 | Int(bytes[3]) << 16) * 4
            } else {
                prefix = 1
                length = Int(bytes[0]) * 4
            }
            guard length <= 16384 else {
                self.completeProbe(candidate: candidate, status: .networkError(detail: "MTProto: invalid response length")); return
            }
            guard bytes.count >= prefix + length else { return }
            if length == 4 {
                let codeBits = UInt32(bytes[prefix])
                    | UInt32(bytes[prefix + 1]) << 8
                    | UInt32(bytes[prefix + 2]) << 16
                    | UInt32(bytes[prefix + 3]) << 24
                let code = Int32(bitPattern: codeBits)
                self.completeProbe(candidate: candidate, status: .networkError(detail: "MTProto transport error: \(code)"))
                return
            }
            let invalidReply = IOWsProxyDiagnosticRouteResult.Status.networkError(detail: "MTProto: invalid resPQ")
            guard length >= 84 else {
                self.completeProbe(candidate: candidate, status: invalidReply)
                return
            }
            let bodyLength = Int(bytes[prefix + 16])
                | Int(bytes[prefix + 17]) << 8
                | Int(bytes[prefix + 18]) << 16
                | Int(bytes[prefix + 19]) << 24
            guard bodyLength == length - 20,
                  bytes[prefix ..< prefix + 8].allSatisfy({ $0 == 0 }),
                  Array(bytes[prefix + 20 ..< prefix + 24]) == [0x63, 0x24, 0x16, 0x05],
                  Data(bytes[prefix + 24 ..< prefix + 40]) == self.probeNonce else {
                self.completeProbe(candidate: candidate, status: invalidReply)
                return
            }
            self.completeProbe(candidate: candidate, status: .ok)
        }

        private func completeProbe(candidate: CandidateRoute, status: IOWsProxyDiagnosticRouteResult.Status) {
            guard !self.cancelled, !self.probeFinished else { return }
            self.probeFinished = true
            let elapsedMs = max(1, Int(((ProcessInfo.processInfo.systemUptime - self.activeStartedAt) * 1000.0).rounded()))
            let timings: String
            if let mtprotoStartedAt = self.mtprotoStartedAt {
                let setupMs = Int(((mtprotoStartedAt - self.activeStartedAt) * 1000.0).rounded())
                timings = "setup \(setupMs)ms, MTProto \(max(0, elapsedMs - setupMs))ms"
            } else {
                timings = "setup \(elapsedMs)ms"
            }
            self.cleanupActiveProbe()

            let entry = IOWsProxyDiagnosticRouteResult(
                routeId: candidate.id,
                label: candidate.label,
                status: status,
                elapsedMs: elapsedMs
            )
            self.results.append(entry)
            if case .ok = status {
                IOWsProxyBalancer.shared.noteDiagnostic(routeId: candidate.id, dc: self.datacenterId, isMedia: self.isMedia, succeeded: true)
            } else {
                IOWsProxyBalancer.shared.noteDiagnostic(routeId: candidate.id, dc: self.datacenterId, isMedia: self.isMedia, succeeded: false)
            }

            let logStatus: String
            switch status {
            case .ok:
                logStatus = "resPQ OK"
            case let .timeout(detail):
                logStatus = detail.map { "timeout (\($0))" } ?? "timeout"
            case let .httpError(code):
                logStatus = "HTTP \(code)"
            case let .tlsError(code, detail):
                logStatus = "TLS \(code) (\(detail))"
            case let .networkError(detail):
                logStatus = "error(\(detail))"
            }
            let media = self.isMedia ? " media" : ""
            let message = "DC\(self.datacenterId)\(media) \(candidate.label): \(logStatus) [\(timings)]"
            Logger.shared.log("IOWsProxy", "[Diagnostics] \(message)")
            IODiagnostics.shared.record(.proxy, message)

            let snapshot = self.results
            Queue.mainQueue().async {
                self.progress(snapshot, false)
            }
            self.runNext()
        }
    }

    static func runDiagnostics(
        datacenterId: Int,
        isMedia: Bool,
        progress: @escaping ([IOWsProxyDiagnosticRouteResult], Bool) -> Void
    ) -> Disposable {
        let mode = IOCoreConfig.current.wsProxyMode == 2 ? Int32(2) : Int32(1)
        let balancer = IOWsProxyBalancer.shared
        balancer.refreshRemoteDomainsIfNeeded()
        let dc = Self.dcDefaultIps[datacenterId] != nil ? datacenterId : 2
        let directWsDc = dc == 203 ? 2 : dc
        _ = balancer.cachedDoHIp(for: "kws\(directWsDc).web.telegram.org")

        let candidates = Self.buildCandidates(
            dc: dc,
            isMedia: isMedia,
            isTestDc: false,
            fallbackHost: Self.dcDefaultIps[dc] ?? "149.154.167.51",
            fallbackPort: 443,
            mode: mode,
            applyCooldownFilter: false,
            logPrefix: "[Diagnostics]"
        )

        let laneCount = 4
        var resultsByRoute: [String: IOWsProxyDiagnosticRouteResult] = [:]
        var finishedLanes = 0
        let cancelled = Atomic(value: false)
        let runners = (0 ..< laneCount).map { lane in
            let routes = stride(from: lane, to: candidates.count, by: laneCount).map { candidates[$0] }
            return DiagnosticsRunner(queue: Self.sharedQueue, candidates: routes, datacenterId: dc, isMedia: isMedia, progress: { results, finished in
                guard !cancelled.with({ $0 }) else { return }
                for result in results {
                    resultsByRoute[result.routeId] = result
                }
                if finished { finishedLanes += 1 }
                progress(candidates.compactMap { resultsByRoute[$0.id] }, finishedLanes == laneCount)
            })
        }
        for runner in runners { runner.start() }
        return ActionDisposable {
            let _ = cancelled.swap(true)
            for runner in runners { runner.cancel() }
        }
    }

    private final class ActiveAttempt {
        let candidate: CandidateRoute
        let isWebSocket: Bool
        let startedAt: CFAbsoluteTime
        var connection: NWConnection?
        var attemptTimer: SwiftSignalKit.Timer?
        var isUpgrading = false
        var wsHttpHandshakeDone = false
        var wsHttpBuffer = Data()
        var wsProbeBuffer = Data()
        var probeReady = false
        var lastWaitingError: NWError?
        var finished = false

        init(candidate: CandidateRoute, isWebSocket: Bool, startedAt: CFAbsoluteTime) {
            self.candidate = candidate
            self.isWebSocket = isWebSocket
            self.startedAt = startedAt
        }
    }

    private final class Impl {
        private let queue: Queue
        private weak var delegate: MTTcpConnectionInterfaceDelegate?
        private let delegateQueue: DispatchQueue

        private var fallbackHost: String = ""
        private var fallbackPort: UInt16 = 443
        private var connectTimeout: Double = 12.0

        private var usageCalculationInfo: MTNetworkUsageCalculationInfo?
        private var networkUsageManager: MTNetworkUsageManager?
        private var getLogPrefix: (() -> String)?
        private var instanceId: String
        private var logId: String

        private var reportedConnect = false
        private var reportedDisconnection = false
        private var parsedHandshake = false
        private var currentInterfaceIsWifi = true

        private var header64 = Data()
        private var pendingWrites: [Data] = []
        private var readRequests: [ReadRequest] = []
        private var incomingBuffer = Data()

        private var candidates: [CandidateRoute] = []
        private var nextCandidateIndex = 0
        private var routeDatacenterId = 0
        private var routeIsMedia = false
        private var wsInit = Data()
        private var activeAttempts: [ActiveAttempt] = []
        private var staggerTimer: SwiftSignalKit.Timer?
        private var winningConnection: NWConnection?
        private var confirmWinningRoute: (() -> Void)?

        private var isWebSocketMode = true
        private var upstreamReady = false
        private var sentInitFrame = false
        private var wsFrameBuffer = Data()
        private var wsFragmentBuffer = Data()
        private var wsClosed = false

        init(queue: Queue, delegate: MTTcpConnectionInterfaceDelegate, delegateQueue: DispatchQueue) {
            self.queue = queue
            self.delegate = delegate
            self.delegateQueue = delegateQueue
            self.instanceId = ""
            self.logId = ""
            self.instanceId = String(UInt(bitPattern: ObjectIdentifier(self)), radix: 16)
            self.logId = "[IOWsProxy#\(self.instanceId)]"
        }

        deinit {
            self.staggerTimer?.invalidate()
            self.staggerTimer = nil
            for attempt in self.activeAttempts {
                attempt.finished = true
                attempt.attemptTimer?.invalidate()
                attempt.attemptTimer = nil
                if let conn = attempt.connection {
                    attempt.connection = nil
                    conn.cancel()
                }
            }
            self.activeAttempts.removeAll()
            if let connection = self.winningConnection {
                self.winningConnection = nil
                connection.cancel()
            }
        }

        func setUsageCalculationInfo(_ usageCalculationInfo: MTNetworkUsageCalculationInfo?) {
            if self.usageCalculationInfo !== usageCalculationInfo {
                self.usageCalculationInfo = usageCalculationInfo
                if let usageCalculationInfo {
                    self.networkUsageManager = MTNetworkUsageManager(info: usageCalculationInfo)
                } else {
                    self.networkUsageManager = nil
                }
            }
        }

        func setGetLogPrefix(_ getLogPrefix: (() -> String)?) {
            self.getLogPrefix = getLogPrefix
        }

        func connect(host: String, port: UInt16, timeout: Double) {
            self.fallbackHost = host
            self.fallbackPort = port
            self.connectTimeout = timeout
            if let logPrefix = self.getLogPrefix?(), !logPrefix.isEmpty {
                self.logId = "[IOWsProxy#\(self.instanceId) \(logPrefix) \(host):\(port)]"
            } else {
                self.logId = "[IOWsProxy#\(self.instanceId) \(host):\(port)]"
            }

            IOWsProxyBalancer.shared.refreshRemoteDomainsIfNeeded()

            // Report connect readiness immediately so MTTcpConnection emits the 64-byte obfs2 header,
            // allowing exact DC ID, media flag, and test DC routing before dialing WS/CF upstream.
            if !self.reportedConnect {
                self.reportedConnect = true
                let delegate = self.delegate
                self.delegateQueue.async { [weak delegate] in
                    delegate?.connectionInterfaceDidConnect()
                }
            }
        }

        func write(data: Data) {
            guard !self.reportedDisconnection else { return }

            if !self.parsedHandshake {
                self.header64.append(data)
                guard self.header64.count >= 64 else {
                    return
                }
                self.parsedHandshake = true
                let initBytes = Data(self.header64.prefix(64))
                let tailBytes = self.header64.count > 64 ? Data(self.header64.dropFirst(64)) : Data()
                self.header64 = initBytes
                if !tailBytes.isEmpty {
                    self.pendingWrites.append(tailBytes)
                }
                self.startRace(initBytes: initBytes)
                return
            }

            if self.upstreamReady && self.sentInitFrame {
                self.sendPayload(data)
            } else {
                self.pendingWrites.append(data)
                for attempt in self.activeAttempts where attempt.probeReady && !attempt.finished {
                    if !data.isEmpty {
                        self.armFirstReplyTimer(attempt: attempt)
                    }
                    self.sendProbeData(data, attempt: attempt)
                }
            }
        }

        func read(length: Int, timeout: Double, tag: Int) {
            guard !self.reportedDisconnection else { return }
            self.readRequests.append(ReadRequest(length: length, tag: tag))
            self.drainReadRequests()
        }

        func disconnect() {
            self.failAll(error: nil, reason: "disconnect requested")
        }

        func resetDelegate() {
            self.delegate = nil
        }

        private func parseObfs2Header(_ initBytes: Data) -> (dc: Int, isMedia: Bool, isTestDc: Bool, rawTag: UInt16)? {
            let aesKey = initBytes.subdata(in: 8 ..< 40)
            let aesIv = initBytes.subdata(in: 40 ..< 56)
            guard let decrypted = MTAesCtrDecrypt(initBytes, aesKey, aesIv), decrypted.count == 64 else {
                return nil
            }
            let bytes = [UInt8](decrypted)
            let marker = bytes[56]
            guard [UInt8(0xef), 0xee, 0xdd].contains(marker),
                  bytes[56 ..< 60].allSatisfy({ $0 == marker }) else {
                return nil
            }
            let rawTag = UInt16(bytes[60]) | UInt16(bytes[61]) << 8
            let signedDc = Int(Int16(bitPattern: rawTag))
            let magnitude = abs(signedDc)
            let isTestDc = magnitude >= 10000
            let dc = isTestDc ? magnitude - 10000 : magnitude
            guard (1 ... 300).contains(dc) else { return nil }
            return (dc, signedDc < 0, isTestDc, rawTag)
        }

        private static func inferDcFromHost(_ host: String) -> Int {
            if host.hasPrefix("149.154.175.5") || host.contains(":f001:") { return 1 }
            if host.hasPrefix("149.154.167.5") || host.hasPrefix("149.154.167.22") || host.hasPrefix("95.161.76.") || host.contains(":f002:") { return 2 }
            if host.hasPrefix("149.154.175.1") || host.contains(":f003:") { return 3 }
            if host.hasPrefix("149.154.167.9") || host.contains(":f004:") { return 4 }
            if host.hasPrefix("149.154.171.") || host.contains(":f005:") { return 5 }
            return 2
        }

        private func startRace(initBytes: Data) {
            guard let parsed = self.parseObfs2Header(initBytes) else {
                // An address can have its own MTProxy secret even with no user proxy configured.
                // Preserve its original byte stream for TCP; it is incompatible with unkeyed WS.
                self.routeDatacenterId = Self.inferDcFromHost(self.fallbackHost)
                Logger.shared.log("IOWsProxy", "\(self.logId) no unkeyed obfuscated2 header; keeping original TCP endpoint")
                self.candidates = [CandidateRoute(
                    id: "tcp:\(self.fallbackHost):\(self.fallbackPort)",
                    label: "tcp \(self.fallbackHost):\(self.fallbackPort)",
                    category: .directTcp,
                    kind: .directTcp(host: self.fallbackHost, port: self.fallbackPort, timeout: 10.0)
                )]
                self.launchNextCandidate()
                return
            }
            self.routeDatacenterId = parsed.dc
            self.routeIsMedia = parsed.isMedia
            self.wsInit = initBytes
            var prefix = Array(initBytes.prefix(8))
            if IOWsProxyTcpConnectionInterface.hasReservedObfs2Prefix(prefix) {
                // The key and IV begin at byte 8. Replacing this prefix preserves both ciphers.
                repeat {
                    guard SecRandomCopyBytes(kSecRandomDefault, prefix.count, &prefix) == errSecSuccess else {
                        self.failAll(error: nil, reason: "could not generate WS obfuscated2 prefix")
                        return
                    }
                } while IOWsProxyTcpConnectionInterface.hasReservedObfs2Prefix(prefix)
                self.wsInit.replaceSubrange(0 ..< 8, with: prefix)
            }
            if parsed.isTestDc {
                // Flowseal/tg-ws-proxy (MIT), proxy/tg_ws_proxy.py: /apiws_test carries
                // the environment. Change only the DC bytes under the same AES-CTR stream.
                let wsTag = UInt16(bitPattern: Int16(parsed.isMedia ? -parsed.dc : parsed.dc))
                let delta = parsed.rawTag ^ wsTag
                self.wsInit[60] ^= UInt8(truncatingIfNeeded: delta)
                self.wsInit[61] ^= UInt8(truncatingIfNeeded: delta >> 8)
            }
            let mode = IOCoreConfig.current.wsProxyMode

            let ordered = IOWsProxyTcpConnectionInterface.buildCandidates(
                dc: parsed.dc,
                isMedia: parsed.isMedia,
                isTestDc: parsed.isTestDc,
                fallbackHost: self.fallbackHost,
                fallbackPort: self.fallbackPort,
                mode: mode,
                applyCooldownFilter: true,
                logPrefix: self.logId
            )

            self.candidates = ordered
            self.nextCandidateIndex = 0
            Logger.shared.log("IOWsProxy", "\(self.logId) race dc=\(parsed.dc)\(parsed.isMedia ? "m" : "")\(parsed.isTestDc ? "t" : "") mode=\(mode) candidates=[\(ordered.map { $0.id }.joined(separator: ", "))]")

            guard !self.candidates.isEmpty else {
                self.failAll(error: nil, reason: "no WS/CF/TCP candidates")
                return
            }

            self.launchNextCandidate()
        }

        private func launchNextCandidate() {
            guard !self.reportedDisconnection, !self.upstreamReady else { return }
            self.staggerTimer?.invalidate()
            self.staggerTimer = nil

            guard self.activeAttempts.count < 4 else { return }

            guard self.nextCandidateIndex < self.candidates.count else {
                return
            }

            let candidate = self.candidates[self.nextCandidateIndex]
            self.nextCandidateIndex += 1

            self.startAttempt(candidate)

            guard !self.reportedDisconnection, !self.upstreamReady else { return }

            if self.nextCandidateIndex < self.candidates.count {
                let upcoming = self.candidates[self.nextCandidateIndex]
                if case .directTcp = upcoming.category {
                    self.startTcpFallbackIfNeeded()
                } else if self.activeAttempts.count < 4 {
                    let timer = SwiftSignalKit.Timer(timeout: IOWsProxyTcpConnectionInterface.happyEyeballsStagger, repeat: false, completion: { [weak self] in
                        self?.launchNextCandidate()
                    }, queue: self.queue)
                    self.staggerTimer = timer
                    timer.start()
                }
            }
        }

        private func startTcpFallbackIfNeeded() {
            guard !self.reportedDisconnection, !self.upstreamReady else { return }

            guard self.activeAttempts.isEmpty, self.nextCandidateIndex < self.candidates.count,
                  case .directTcp = self.candidates[self.nextCandidateIndex].category else {
                return
            }

            let tcpCandidate = self.candidates[self.nextCandidateIndex]
            self.nextCandidateIndex += 1
            self.startAttempt(tcpCandidate)
        }

        private func startAttempt(_ candidate: CandidateRoute) {
            IOWsProxyDiagnostics.updateLoginRoute(datacenterId: self.routeDatacenterId, route: candidate.label, detail: "connecting")
            let setup = IOWsProxyTcpConnectionInterface.makeNWParameters(for: candidate.kind, tlsVerifyQueue: self.queue.queue)

            guard let nwPort = NWEndpoint.Port(rawValue: setup.port) else {
                Logger.shared.log("IOWsProxy", "\(self.logId) invalid port for \(candidate.id)")
                if self.activeAttempts.isEmpty {
                    self.advanceAfterAllAttemptsFailedOrAdvance()
                }
                return
            }

            let attempt = ActiveAttempt(
                candidate: candidate,
                isWebSocket: setup.isWebSocket,
                startedAt: CFAbsoluteTimeGetCurrent()
            )
            let connection = NWConnection(host: NWEndpoint.Host(setup.host), port: nwPort, using: setup.parameters)
            attempt.connection = connection
            self.activeAttempts.append(attempt)

            let queue = self.queue
            connection.pathUpdateHandler = { [weak self, weak attempt] path in
                queue.async {
                    guard let self, !self.reportedDisconnection else { return }
                    if self.upstreamReady {
                        if self.winningConnection === connection {
                            self.currentInterfaceIsWifi = !path.usesInterfaceType(.cellular)
                        }
                    } else if let attempt, !attempt.finished, attempt.connection === connection {
                        self.currentInterfaceIsWifi = !path.usesInterfaceType(.cellular)
                    }
                }
            }

            connection.stateUpdateHandler = { [weak self, weak attempt] state in
                queue.async {
                    guard let self, !self.reportedDisconnection else { return }
                    if self.upstreamReady {
                        if self.winningConnection === connection, case let .failed(error) = state {
                            self.failAll(error: error, reason: "upstream failed")
                        }
                        return
                    }
                    guard let attempt, !attempt.finished, attempt.connection === connection else { return }
                    self.handleAttemptState(attempt: attempt, connection: connection, state: state)
                }
            }

            let timer = SwiftSignalKit.Timer(timeout: setup.timeout, repeat: false, completion: { [weak self, weak attempt] in
                guard let self, let attempt, !self.reportedDisconnection, !self.upstreamReady, !attempt.finished else { return }
                let detail = attempt.lastWaitingError.map { " (\(IOWsProxyTcpConnectionInterface.describeNWError($0).summary))" } ?? ""
                let stage = attempt.isUpgrading ? "WebSocket Upgrade" : IOWsProxyTcpConnectionInterface.connectionStage(for: candidate.kind, waitingError: attempt.lastWaitingError)
                self.failAttempt(attempt, reason: "\(stage) timed out after \(setup.timeout)s\(detail)", countFailure: true)
            }, queue: self.queue)
            attempt.attemptTimer = timer
            timer.start()

            connection.start(queue: self.queue.queue)
        }

        private func handleAttemptState(attempt: ActiveAttempt, connection: NWConnection, state: NWConnection.State) {
            switch state {
            case .ready:
                if case let .webSocket(_, _, httpHost, _, path, _, _, _) = attempt.candidate.kind {
                    attempt.isUpgrading = true
                    attempt.lastWaitingError = nil
                    IOWsProxyDiagnostics.updateLoginRoute(datacenterId: self.routeDatacenterId, route: attempt.candidate.label, detail: "WebSocket Upgrade")
                    let reqData = IOWsProxyTcpConnectionInterface.buildWsUpgradeRequest(httpHost: httpHost, path: path)
                    connection.send(content: reqData, completion: .contentProcessed({ [weak self, weak attempt] error in
                        guard let self, let error else { return }
                        self.queue.async {
                            guard !self.reportedDisconnection, !self.upstreamReady, let attempt, !attempt.finished, attempt.connection === connection else { return }
                            self.failAttempt(attempt, reason: "ws upgrade send failed: \(error.localizedDescription)", countFailure: true)
                        }
                    }))
                    self.receiveLoop(connection: connection, attempt: attempt)
                } else {
                    self.startMtprotoProbe(attempt: attempt)
                    self.receiveLoop(connection: connection, attempt: attempt)
                }
            case let .waiting(error):
                attempt.lastWaitingError = error
            case let .failed(error):
                let desc = IOWsProxyTcpConnectionInterface.describeNWError(error).summary
                self.failAttempt(attempt, reason: desc, countFailure: true)
            default:
                break
            }
        }

        private func startMtprotoProbe(attempt: ActiveAttempt) {
            guard !attempt.finished, !attempt.probeReady else { return }
            let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - attempt.startedAt) * 1000.0).rounded())
            let readyStage = attempt.isWebSocket ? "HTTP 101" : "TCP ready"
            IOWsProxyDiagnostics.updateLoginRoute(datacenterId: self.routeDatacenterId, route: attempt.candidate.label, detail: "\(readyStage) (\(elapsedMs)ms); waiting for MTProto")
            attempt.probeReady = true
            attempt.isUpgrading = false
            attempt.attemptTimer?.invalidate()
            attempt.attemptTimer = nil
            self.sendProbeData(attempt.isWebSocket ? self.wsInit : self.header64, attempt: attempt)
            for data in self.pendingWrites where !data.isEmpty {
                self.armFirstReplyTimer(attempt: attempt)
                self.sendProbeData(data, attempt: attempt)
            }
        }

        private func armFirstReplyTimer(attempt: ActiveAttempt) {
            guard !attempt.finished, attempt.attemptTimer == nil else { return }
            let timer = SwiftSignalKit.Timer(timeout: 8.0, repeat: false, completion: { [weak self, weak attempt] in
                guard let self, let attempt else { return }
                self.failAttempt(attempt, reason: "MTProto first reply timed out", countFailure: true)
            }, queue: self.queue)
            attempt.attemptTimer = timer
            timer.start()
        }

        private func sendProbeData(_ data: Data, attempt: ActiveAttempt) {
            guard !data.isEmpty, !attempt.finished, let connection = attempt.connection else { return }
            let wireData = attempt.isWebSocket ? Self.buildWsFrame(opcode: 0x2, payload: data) : data
            connection.send(content: wireData, completion: .contentProcessed({ [weak self, weak attempt] error in
                guard let self, let error else { return }
                self.queue.async {
                    guard let attempt, !attempt.finished, attempt.connection === connection else { return }
                    self.failAttempt(attempt, reason: "MTProto send: \(error.localizedDescription)", countFailure: true)
                }
            }))
        }

        private func failAttempt(_ attempt: ActiveAttempt, reason: String, countFailure: Bool) {
            guard !self.reportedDisconnection, !self.upstreamReady, !attempt.finished else { return }
            attempt.finished = true
            attempt.attemptTimer?.invalidate()
            attempt.attemptTimer = nil
            if let conn = attempt.connection {
                attempt.connection = nil
                conn.stateUpdateHandler = nil
                conn.pathUpdateHandler = nil
                conn.cancel()
            }
            self.activeAttempts.removeAll { $0 === attempt }

            let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - attempt.startedAt) * 1000.0).rounded())
            let stage = attempt.probeReady ? "MTProto first reply" : (attempt.isUpgrading ? "WebSocket Upgrade" : IOWsProxyTcpConnectionInterface.connectionStage(for: attempt.candidate.kind, waitingError: attempt.lastWaitingError))
            Logger.shared.log("IOWsProxy", "\(self.logId) candidate \(attempt.candidate.id) failed (\(elapsedMs)ms, \(stage)): \(reason)")
            IOWsProxyDiagnostics.updateLoginRoute(datacenterId: self.routeDatacenterId, route: attempt.candidate.label, detail: "\(stage) (\(elapsedMs)ms): \(reason)")

            if countFailure {
                let dohHost: String?
                switch attempt.candidate.category {
                case let .directWs(_, host),
                     let .cloudflare(_, _, host):
                    dohHost = host
                case .directTcp:
                    dohHost = nil
                }
                IOWsProxyBalancer.shared.markRouteFailed(routeId: attempt.candidate.id, dohHost: dohHost)
            }

            self.advanceAfterAllAttemptsFailedOrAdvance()
        }

        private func advanceAfterAllAttemptsFailedOrAdvance() {
            guard !self.reportedDisconnection, !self.upstreamReady else { return }

            if self.nextCandidateIndex < self.candidates.count {
                let upcoming = self.candidates[self.nextCandidateIndex]
                if case .directTcp = upcoming.category {
                    if self.activeAttempts.isEmpty {
                        self.startTcpFallbackIfNeeded()
                    }
                } else if self.activeAttempts.count < 4 {
                    self.launchNextCandidate()
                }
                return
            }

            if self.activeAttempts.isEmpty {
                let reason = "all WS/CF/TCP routes failed for DC\(self.routeDatacenterId)\(self.routeIsMedia ? " media" : "")"
                let error = NSError(domain: "IOWsProxy", code: 1, userInfo: [NSLocalizedDescriptionKey: reason])
                self.failAll(error: error, reason: reason)
            }
        }

        private func promoteWinner(attempt: ActiveAttempt, connection: NWConnection, trailingWsBytes: Data) {
            guard !self.reportedDisconnection, !self.upstreamReady, !attempt.finished else { return }
            attempt.finished = true
            attempt.attemptTimer?.invalidate()
            attempt.attemptTimer = nil

            self.staggerTimer?.invalidate()
            self.staggerTimer = nil

            self.upstreamReady = true
            self.isWebSocketMode = attempt.isWebSocket
            self.winningConnection = connection
            self.wsFrameBuffer.removeAll(keepingCapacity: true)
            self.wsFragmentBuffer.removeAll(keepingCapacity: true)
            self.wsClosed = false
            self.sentInitFrame = true
            self.pendingWrites.removeAll(keepingCapacity: false)

            for other in self.activeAttempts where other !== attempt {
                other.finished = true
                other.attemptTimer?.invalidate()
                other.attemptTimer = nil
                if let conn = other.connection {
                    other.connection = nil
                    conn.stateUpdateHandler = nil
                    conn.pathUpdateHandler = nil
                    conn.cancel()
                }
            }
            self.activeAttempts.removeAll()
            attempt.connection = nil

            let dc = self.routeDatacenterId
            let isMedia = self.routeIsMedia
            let usedFronting: Bool?
            let usedCfTls: Bool?
            let cfBaseDomain: String?
            switch attempt.candidate.category {
            case let .directWs(fronted, _):
                usedFronting = fronted
                usedCfTls = nil
                cfBaseDomain = nil
            case let .cloudflare(useTLS, baseDomain, _):
                usedFronting = nil
                usedCfTls = useTLS
                cfBaseDomain = baseDomain
            case .directTcp:
                usedFronting = nil
                usedCfTls = nil
                cfBaseDomain = nil
            }

            let routeId = attempt.candidate.id
            self.confirmWinningRoute = {
                IOWsProxyBalancer.shared.markRouteSuccess(
                    dc: dc,
                    isMedia: isMedia,
                    routeId: routeId,
                    usedFronting: usedFronting,
                    usedCfTls: usedCfTls,
                    cfBaseDomain: cfBaseDomain
                )
            }
            let elapsedMs = max(1, Int(((CFAbsoluteTimeGetCurrent() - attempt.startedAt) * 1000.0).rounded()))
            Logger.shared.log("IOWsProxy", "\(self.logId) connected via \(attempt.candidate.id) (\(elapsedMs)ms)")
            IOWsProxyDiagnostics.updateLoginRoute(datacenterId: self.routeDatacenterId, route: attempt.candidate.label, detail: "first upstream bytes (\(elapsedMs)ms)")

            if !trailingWsBytes.isEmpty {
                self.wsFrameBuffer.append(trailingWsBytes)
                self.processWsFrames(connection: connection)
            }
        }

        private func sendPayload(_ data: Data) {
            guard !data.isEmpty, let connection = self.winningConnection, self.upstreamReady else { return }
            self.rawSendUpstream(connection: connection, payload: data, isWebSocket: self.isWebSocketMode)
        }

        private func rawSendUpstream(connection: NWConnection, payload: Data, isWebSocket: Bool) {
            let wireData = isWebSocket ? Self.buildWsFrame(opcode: 0x2, payload: payload) : payload
            self.networkUsageManager?.addOutgoingBytes(UInt(payload.count), interface: self.currentInterfaceIsWifi ? MTNetworkUsageManagerInterfaceOther : MTNetworkUsageManagerInterfaceWWAN)
            connection.send(content: wireData, completion: .contentProcessed({ [weak self] error in
                guard let self, let error else { return }
                self.queue.async {
                    guard self.winningConnection === connection else { return }
                    self.failAll(error: error, reason: "send failed")
                }
            }))
        }

        private func receiveLoop(connection: NWConnection, attempt: ActiveAttempt?) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self, weak attempt] data, context, isComplete, error in
                guard let self else { return }
                self.queue.async {
                    guard !self.reportedDisconnection else { return }

                    if self.upstreamReady {
                        guard self.winningConnection === connection else { return }
                        if let data, !data.isEmpty {
                            if self.isWebSocketMode {
                                self.wsFrameBuffer.append(data)
                                self.processWsFrames(connection: connection)
                            } else {
                                self.networkUsageManager?.addIncomingBytes(UInt(data.count), interface: self.currentInterfaceIsWifi ? MTNetworkUsageManagerInterfaceOther : MTNetworkUsageManagerInterfaceWWAN)
                                self.incomingBuffer.append(data)
                                self.drainReadRequests()
                            }
                        }
                        if let error {
                            self.failAll(error: error, reason: "receive failed")
                            return
                        }
                        let isReadClosed = isComplete && (context?.isFinal ?? true)
                        if isReadClosed || self.wsClosed {
                            self.failAll(error: nil, reason: "remote closed connection")
                            return
                        }
                        self.receiveLoop(connection: connection, attempt: nil)
                        return
                    }

                    guard let attempt, !attempt.finished, attempt.connection === connection else { return }

                    if let data, !data.isEmpty {
                        if attempt.isWebSocket {
                            self.handleAttemptWsBytes(data, connection: connection, attempt: attempt)
                        } else {
                            self.promoteWinner(attempt: attempt, connection: connection, trailingWsBytes: Data())
                            self.incomingBuffer.append(data)
                            self.drainReadRequests()
                        }
                        if self.upstreamReady && self.winningConnection === connection {
                            if let error {
                                self.failAll(error: error, reason: "receive failed")
                                return
                            }
                            let isReadClosed = isComplete && (context?.isFinal ?? true)
                            if isReadClosed || self.wsClosed {
                                self.failAll(error: nil, reason: "remote closed connection")
                                return
                            }
                            self.receiveLoop(connection: connection, attempt: nil)
                            return
                        }
                        if attempt.finished {
                            return
                        }
                    }

                    if let error {
                        let desc = IOWsProxyTcpConnectionInterface.describeNWError(error).summary
                        self.failAttempt(attempt, reason: "receive: \(desc)", countFailure: true)
                        return
                    }

                    let isReadClosed = isComplete && (context?.isFinal ?? true)
                    if isReadClosed {
                        let reason = attempt.probeReady ? "remote closed before first MTProto reply" : "remote closed before HTTP 101"
                        self.failAttempt(attempt, reason: reason, countFailure: true)
                        return
                    }

                    self.receiveLoop(connection: connection, attempt: attempt)
                }
            }
        }

        private func handleAttemptWsBytes(_ data: Data, connection: NWConnection, attempt: ActiveAttempt) {
            if attempt.wsHttpHandshakeDone {
                self.handleProbeFrames(data, connection: connection, attempt: attempt)
                return
            }
            attempt.wsHttpBuffer.append(data)
            let separator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
            if let range = attempt.wsHttpBuffer.range(of: separator) {
                let headerData = attempt.wsHttpBuffer[..<range.lowerBound]
                let remainder = Data(attempt.wsHttpBuffer[range.upperBound...])
                attempt.wsHttpBuffer.removeAll(keepingCapacity: false)

                let headerString = String(data: headerData, encoding: .utf8) ?? ""
                let firstLine = headerString.components(separatedBy: "\r\n").first ?? ""
                let parts = firstLine.split(separator: " ")
                let statusCode = parts.count >= 2 ? (Int(parts[1]) ?? 0) : 0
                guard statusCode == 101 else {
                    self.failAttempt(attempt, reason: "HTTP \(statusCode) != 101", countFailure: true)
                    return
                }

                attempt.wsHttpHandshakeDone = true
                self.startMtprotoProbe(attempt: attempt)
                if !remainder.isEmpty {
                    self.handleProbeFrames(remainder, connection: connection, attempt: attempt)
                }
            } else if attempt.wsHttpBuffer.count > 16384 {
                self.failAttempt(attempt, reason: "HTTP upgrade response too large", countFailure: true)
            }
        }

        private func handleProbeFrames(_ data: Data, connection: NWConnection, attempt: ActiveAttempt) {
            attempt.wsProbeBuffer.append(data)
            let bytes = attempt.wsProbeBuffer
            var offset = 0
            defer {
                if offset > 0, !attempt.finished {
                    attempt.wsProbeBuffer.removeFirst(offset)
                }
            }
            while bytes.count - offset >= 2 {
                let start = bytes.startIndex + offset
                let opcode = bytes[start] & 0x0f
                let second = bytes[start + 1]
                var length = UInt64(second & 0x7f)
                var headerLength = 2
                if length == 126 {
                    guard bytes.count - offset >= 4 else { return }
                    length = (UInt64(bytes[start + 2]) << 8) | UInt64(bytes[start + 3])
                    headerLength = 4
                } else if length == 127 {
                    guard bytes.count - offset >= 10 else { return }
                    length = 0
                    for index in 0 ..< 8 {
                        length = (length << 8) | UInt64(bytes[start + 2 + index])
                    }
                    headerLength = 10
                }
                guard length <= 16 * 1024 * 1024 else {
                    self.failAttempt(attempt, reason: "oversized WebSocket frame", countFailure: true)
                    return
                }
                let totalLength = headerLength + ((second & 0x80) != 0 ? 4 : 0) + Int(length)
                guard bytes.count - offset >= totalLength else { return }
                if opcode == 0x8 {
                    self.failAttempt(attempt, reason: "WebSocket closed before MTProto reply", countFailure: true)
                    return
                }
                if (opcode == 0x2 || opcode == 0x0) && length > 0 {
                    self.promoteWinner(attempt: attempt, connection: connection, trailingWsBytes: Data(bytes[start...]))
                    return
                }
                if opcode == 0x9 && length <= 125 && (second & 0x80) == 0 {
                    let payload = Data(bytes[(start + headerLength) ..< (start + totalLength)])
                    connection.send(content: Self.buildWsFrame(opcode: 0xA, payload: payload), completion: .idempotent)
                }
                offset += totalLength
            }
            if bytes.count > 16 * 1024 * 1024 {
                self.failAttempt(attempt, reason: "WebSocket probe buffer too large", countFailure: true)
            }
        }

        private func processWsFrames(connection: NWConnection) {
            while self.wsFrameBuffer.count >= 2 {
                let b0 = self.wsFrameBuffer[self.wsFrameBuffer.startIndex]
                let b1 = self.wsFrameBuffer[self.wsFrameBuffer.startIndex + 1]
                let fin = (b0 & 0x80) != 0
                let opcode = b0 & 0x0F
                let masked = (b1 & 0x80) != 0
                var payloadLen = UInt64(b1 & 0x7F)
                var headerLen = 2

                if payloadLen == 126 {
                    guard self.wsFrameBuffer.count >= 4 else { return }
                    let s = self.wsFrameBuffer.startIndex
                    payloadLen = (UInt64(self.wsFrameBuffer[s + 2]) << 8) | UInt64(self.wsFrameBuffer[s + 3])
                    headerLen = 4
                } else if payloadLen == 127 {
                    guard self.wsFrameBuffer.count >= 10 else { return }
                    let s = self.wsFrameBuffer.startIndex
                    var v: UInt64 = 0
                    for i in 0 ..< 8 {
                        v = (v << 8) | UInt64(self.wsFrameBuffer[s + 2 + i])
                    }
                    payloadLen = v
                    headerLen = 10
                }

                if payloadLen > 16 * 1024 * 1024 {
                    self.wsClosed = true
                    return
                }

                let maskLen = masked ? 4 : 0
                let totalLen = headerLen + maskLen + Int(payloadLen)
                guard self.wsFrameBuffer.count >= totalLen else {
                    return
                }

                let s = self.wsFrameBuffer.startIndex
                var payload = Data(self.wsFrameBuffer[(s + headerLen + maskLen) ..< (s + totalLen)])
                if masked {
                    let mask = Array(self.wsFrameBuffer[(s + headerLen) ..< (s + headerLen + 4)])
                    let payloadCount = payload.count
                    payload.withUnsafeMutableBytes { raw in
                        guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        for i in 0 ..< payloadCount {
                            ptr[i] ^= mask[i & 3]
                        }
                    }
                }
                self.wsFrameBuffer.removeFirst(totalLen)

                switch opcode {
                case 0x8: // OP_CLOSE
                    self.wsClosed = true
                    let closeFrame = Self.buildWsFrame(opcode: 0x8, payload: payload.prefix(2))
                    connection.send(content: closeFrame, completion: .idempotent)
                    return
                case 0x9: // OP_PING
                    let pongFrame = Self.buildWsFrame(opcode: 0xA, payload: payload)
                    connection.send(content: pongFrame, completion: .idempotent)
                case 0xA: // OP_PONG
                    continue
                case 0x0, 0x1, 0x2: // OP_CONT, TEXT, BINARY
                    if fin && self.wsFragmentBuffer.isEmpty {
                        self.networkUsageManager?.addIncomingBytes(UInt(payload.count), interface: self.currentInterfaceIsWifi ? MTNetworkUsageManagerInterfaceOther : MTNetworkUsageManagerInterfaceWWAN)
                        self.incomingBuffer.append(payload)
                        self.drainReadRequests()
                    } else {
                        self.wsFragmentBuffer.append(payload)
                        if fin {
                            let assembled = self.wsFragmentBuffer
                            self.wsFragmentBuffer.removeAll(keepingCapacity: true)
                            self.networkUsageManager?.addIncomingBytes(UInt(assembled.count), interface: self.currentInterfaceIsWifi ? MTNetworkUsageManagerInterfaceOther : MTNetworkUsageManagerInterfaceWWAN)
                            self.incomingBuffer.append(assembled)
                            self.drainReadRequests()
                        }
                    }
                default:
                    continue
                }
            }
        }

        private func drainReadRequests() {
            if !self.incomingBuffer.isEmpty, let confirm = self.confirmWinningRoute {
                self.confirmWinningRoute = nil
                confirm()
            }
            while !self.readRequests.isEmpty, !self.incomingBuffer.isEmpty {
                let first = self.readRequests[0]
                if self.incomingBuffer.count >= first.length {
                    self.readRequests.removeFirst()
                    let chunk = Data(self.incomingBuffer.prefix(first.length))
                    self.incomingBuffer.removeFirst(first.length)
                    let delegate = self.delegate
                    let isWifi = self.currentInterfaceIsWifi
                    self.delegateQueue.async { [weak delegate] in
                        delegate?.connectionInterfaceDidRead(chunk, withTag: first.tag, networkType: isWifi ? 0 : 1)
                    }
                } else {
                    let partialLen = self.incomingBuffer.count
                    let delegate = self.delegate
                    let tag = first.tag
                    self.delegateQueue.async { [weak delegate] in
                        delegate?.connectionInterfaceDidReadPartialData(ofLength: UInt(partialLen), tag: tag)
                    }
                    break
                }
            }
        }

        private func failAll(error: Error?, reason: String) {
            if reason != "disconnect requested" {
                IOWsProxyDiagnostics.updateLoginRoute(datacenterId: self.routeDatacenterId, route: nil, detail: reason)
            }
            self.confirmWinningRoute = nil
            self.staggerTimer?.invalidate()
            self.staggerTimer = nil
            for attempt in self.activeAttempts {
                attempt.finished = true
                attempt.attemptTimer?.invalidate()
                attempt.attemptTimer = nil
                if let conn = attempt.connection {
                    attempt.connection = nil
                    conn.stateUpdateHandler = nil
                    conn.pathUpdateHandler = nil
                    conn.cancel()
                }
            }
            self.activeAttempts.removeAll()
            if let connection = self.winningConnection {
                self.winningConnection = nil
                connection.stateUpdateHandler = nil
                connection.pathUpdateHandler = nil
                connection.cancel()
            }
            if !self.reportedDisconnection {
                self.reportedDisconnection = true
                Logger.shared.log("IOWsProxy", "\(self.logId) disconnected: \(reason)")
                let delegate = self.delegate
                self.delegateQueue.async { [weak delegate] in
                    delegate?.connectionInterfaceDidDisconnectWithError(error)
                }
            }
        }

        fileprivate static func buildWsFrame(opcode: UInt8, payload: Data) -> Data {
            var maskKey = [UInt8](repeating: 0, count: 4)
            _ = SecRandomCopyBytes(kSecRandomDefault, 4, &maskKey)

            let length = payload.count
            var frame = Data()
            frame.reserveCapacity(14 + length)
            frame.append(0x80 | opcode)
            if length < 126 {
                frame.append(0x80 | UInt8(length))
            } else if length < 65536 {
                frame.append(0x80 | 126)
                frame.append(UInt8((length >> 8) & 0xFF))
                frame.append(UInt8(length & 0xFF))
            } else {
                frame.append(0x80 | 127)
                let len64 = UInt64(length)
                for shift in stride(from: 56, through: 0, by: -8) {
                    frame.append(UInt8((len64 >> shift) & 0xFF))
                }
            }
            frame.append(contentsOf: maskKey)
            if !payload.isEmpty {
                var masked = payload
                masked.withUnsafeMutableBytes { raw in
                    guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    for i in 0 ..< length {
                        ptr[i] ^= maskKey[i & 3]
                    }
                }
                frame.append(masked)
            }
            return frame
        }
    }

    private static let sharedQueue = Queue(name: "org.iogram.IOWsProxyTcpConnectionInterface")

    private let impl: QueueLocalObject<Impl>

    init(delegate: MTTcpConnectionInterfaceDelegate, delegateQueue: DispatchQueue) {
        let queue = Self.sharedQueue
        self.impl = QueueLocalObject(queue: queue, generate: {
            return Impl(queue: queue, delegate: delegate, delegateQueue: delegateQueue)
        })
    }

    func setGetLogPrefix(_ getLogPrefix: (() -> String)?) {
        self.impl.with { $0.setGetLogPrefix(getLogPrefix) }
    }

    func setUsageCalculationInfo(_ usageCalculationInfo: MTNetworkUsageCalculationInfo?) {
        self.impl.with { $0.setUsageCalculationInfo(usageCalculationInfo) }
    }

    func connect(toHost inHost: String, onPort port: UInt16, viaInterface inInterface: String?, withTimeout timeout: TimeInterval, error errPtr: NSErrorPointer) -> Bool {
        self.impl.with { $0.connect(host: inHost, port: port, timeout: timeout) }
        return true
    }

    func write(_ data: Data) {
        self.impl.with { $0.write(data: data) }
    }

    func readData(toLength length: UInt, withTimeout timeout: TimeInterval, tag: Int) {
        self.impl.with { $0.read(length: Int(length), timeout: timeout, tag: tag) }
    }

    func disconnect() {
        self.impl.with { $0.disconnect() }
    }

    func resetDelegate() {
        self.impl.with { $0.resetDelegate() }
    }
}
