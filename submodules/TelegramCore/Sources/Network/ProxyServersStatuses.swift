import Foundation
import SwiftSignalKit
import MtProtoKit


public enum ProxyServerStatus: Equatable {
    case checking
    case notAvailable
    case timedOut
    case available(Double)
}

final class ProxyServersStatusesImpl {
    private let queue: Queue
    private let network: Network
    private var servers: [ProxyServerSettings] = []
    private var pending: [ProxyServerSettings] = []
    private var active: [ProxyServerSettings: MetaDisposable] = [:]
    private var generation = 0
    private var deadline: Double = 0
    private var serversDisposable: Disposable?
    private var currentValues: [ProxyServerSettings: ProxyServerStatus] = [:]
    let values = Promise<[ProxyServerSettings: ProxyServerStatus]>([:])

    init(queue: Queue, network: Network, servers: Signal<[ProxyServerSettings], NoError>) {
        self.queue = queue
        self.network = network
        self.serversDisposable = (servers |> deliverOn(queue)).start(next: { [weak self] servers in
            guard let self else { return }
            var seen = Set<ProxyServerSettings>()
            let supported = servers.filter { server in
                if case .web = server.connection { return false }
                return seen.insert(server).inserted
            }
            if self.servers != supported {
                self.servers = supported
                self.refresh()
            }
        })
    }

    deinit {
        self.serversDisposable?.dispose()
        for probe in self.active.values { probe.dispose() }
    }

    func refresh() {
        self.generation += 1
        for probe in self.active.values { probe.dispose() }
        self.active.removeAll()
        self.pending = self.servers
        self.currentValues = Dictionary(uniqueKeysWithValues: self.servers.map { ($0, .checking) })
        self.values.set(.single(self.currentValues))
        self.deadline = ProcessInfo.processInfo.systemUptime + 32
        self.startPending()
    }

    private func startPending() {
        let generation = self.generation
        while self.active.count < 4, !self.pending.isEmpty {
            let server = self.pending.removeFirst()
            let seconds = min(8, self.deadline - ProcessInfo.processInfo.systemUptime)
            if seconds <= 0 {
                self.currentValues[server] = .timedOut
                self.values.set(.single(self.currentValues))
                continue
            }
            let probe = MetaDisposable()
            self.active[server] = probe
            let signal = Signal<ProxyServerStatus, NoError> { [network = self.network] subscriber in
                let disposable = MTProxyConnectivity.pingProxy(with: network.context, datacenterId: network.datacenterId, settings: server.mtProxySettings).start(next: { next in
                    if let status = next as? MTProxyConnectivityStatus {
                        subscriber.putNext(status.reachable ? .available(status.roundTripTime) : .notAvailable)
                    }
                })
                return ActionDisposable { disposable?.dispose() }
            }
            probe.set((signal
            |> timeout(seconds, queue: self.queue, alternate: .single(.timedOut))
            |> take(1)
            |> deliverOn(self.queue)).start(next: { [weak self] status in
                guard let self, self.generation == generation, let finished = self.active.removeValue(forKey: server) else { return }
                finished.dispose()
                self.currentValues[server] = status
                self.values.set(.single(self.currentValues))
                self.startPending()
            }))
        }
    }
}

public final class ProxyServersStatuses {
    private let impl: QueueLocalObject<ProxyServersStatusesImpl>
    
    public init(network: Network, servers: Signal<[ProxyServerSettings], NoError>) {
        let queue = Queue()
        self.impl = QueueLocalObject(queue: queue, generate: {
            return ProxyServersStatusesImpl(queue: queue, network: network, servers: servers)
        })
    }
    
    public func refresh() {
        self.impl.with { $0.refresh() }
    }

    public func statuses() -> Signal<[ProxyServerSettings: ProxyServerStatus], NoError> {
        return Signal { subscriber in
            let disposable = MetaDisposable()
            self.impl.with { impl in
                disposable.set(impl.values.get().start(next: { value in
                    subscriber.putNext(value)
                }))
            }
            return ActionDisposable {
                self.impl.with({ _ in })
                disposable.dispose()
            }
        }
    }
}
