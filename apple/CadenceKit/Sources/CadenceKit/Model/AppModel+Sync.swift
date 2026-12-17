import CoreBindings
import Foundation

// Sharing the library between the Mac and the iPhone over the home network.
// The Mac is the hub: it shares, the iPhone pairs once with a six-digit code
// and then syncs whenever it can reach the Mac.

extension AppModel {
    /// This device's name as other devices see it.
    public static var deviceName: String {
        let host = ProcessInfo.processInfo.hostName
        let trimmed = host.hasSuffix(".local") ? String(host.dropLast(6)) : host
        return trimmed.isEmpty ? "Cadence" : trimmed
    }

    /// Reload what the sync screens show.
    public func reloadSyncState() {
        struct State: Sendable {
            var hub: HubInfo?
            var devices: [PairedDevice]
            var peer: SyncPeer?
            var scope: SyncScope
            var limit: Int64?
            var last: SyncSummary?
            var queued: Int
        }
        run({ core -> State in
            State(
                hub: core.syncHubInfo(),
                devices: (try? core.pairedDevices()) ?? [],
                peer: try? core.syncPeer(),
                scope: (try? core.syncScope()) ?? .all,
                limit: (try? core.syncStorageLimit()) ?? nil,
                last: try? core.lastSync(),
                queued: Int((try? core.queuedLinkCount()) ?? 0)
            )
        }, then: { [weak self] state in
            guard let self else { return }
            self.hubInfo = state.hub
            self.pairedDevices = state.devices
            self.syncPeer = state.peer
            self.syncScope = state.scope
            self.syncStorageLimit = state.limit
            self.lastSync = state.last
            self.queuedLinkCount = state.queued
        })
    }

    // MARK: - Mac: sharing with iPhones

    /// Start sharing this library with paired iPhones.
    public func startSharing() {
        #if os(macOS)
        let name = Self.deviceName
        run({ try $0.startSyncHub(name: name) }, then: { [weak self] info in
            guard let self else { return }
            self.hubInfo = info
            self.advertise(name: name, port: info.port)
        })
        #endif
    }

    public func stopSharing() {
        #if os(macOS)
        core.stopSyncHub()
        stopAdvertising()
        hubInfo = nil
        pairingCode = nil
        #endif
    }

    /// Show a code for pairing a new iPhone, turning sharing on if needed.
    public func beginPairing() {
        #if os(macOS)
        settings.shareWithPhone = true
        let name = Self.deviceName
        run({ core -> PairingCode in
            _ = try core.startSyncHub(name: name)
            return try core.beginPairing()
        }, then: { [weak self] code in
            guard let self else { return }
            self.pairingCode = code
            self.reloadSyncState()
            self.watchPairing()
        })
        #endif
    }

    public func cancelPairing() {
        core.cancelPairing()
        pairingCode = nil
    }

    private func watchPairing() {
        let before = pairedDevices.count
        Task { @MainActor [weak self] in
            while let self, self.pairingCode != nil {
                try? await Task.sleep(for: .seconds(1))
                let status = self.core.pairingStatus()
                if status == nil {
                    self.pairingCode = nil
                    self.run({ try $0.pairedDevices() }, then: { [weak self] devices in
                        guard let self else { return }
                        if devices.count > before, let newest = devices.max(by: { $0.pairedAt < $1.pairedAt }) {
                            self.notice = "“\(newest.name)” is paired."
                        }
                        self.pairedDevices = devices
                    })
                } else {
                    self.pairingCode = status
                }
            }
        }
    }

    public func removePairedDevice(_ device: PairedDevice) {
        let id = device.id
        run({ try $0.removePairedDevice(deviceId: id) }, then: { [weak self] _ in self?.reloadSyncState() })
    }

    // MARK: - iPhone: syncing with the Mac

    /// Pair with the Mac at `host:port` using the code on its screen.
    public func pair(host: String, port: UInt16, code: String) async -> Bool {
        let core = self.core
        let name = Self.deviceName
        do {
            syncPeer = try await Task.detached(priority: .userInitiated) {
                try core.syncPair(host: host, port: port, code: code, deviceName: name)
            }.value
            reloadSyncState()
            syncNow()
            return true
        } catch {
            notice = error.localizedDescription
            return false
        }
    }

    /// Bring this device and the Mac up to date. `quietly` is for syncs the
    /// user did not ask for: problems are kept for the sync screen, not shown.
    public func syncNow(quietly: Bool = false) {
        guard !isSyncing, syncPeer != nil else { return }
        isSyncing = true
        syncProgress = nil
        syncProblem = nil
        let core = self.core
        Task.detached(priority: .utility) {
            do {
                let report = try core.syncNow()
                await MainActor.run { [weak self] in self?.syncFinished(report, quietly: quietly) }
            } catch {
                await MainActor.run { [weak self] in self?.syncFailed(error, quietly: quietly) }
            }
        }
    }

    public func cancelSync() {
        core.cancelSync()
    }

    /// Sync without any interface, in the time iOS hands out while Cadence
    /// is closed. Shared links go to the Mac first. Returns whether it
    /// finished; an interrupted sync continues next time.
    public func syncInBackground() async -> Bool {
        guard !isSyncing else { return true }
        let core = self.core
        guard (try? core.syncPeer()) != nil else { return true }
        isSyncing = true
        syncProgress = nil
        syncProblem = nil
        let outcome = await Task.detached(priority: .utility) { () -> Result<SyncReport, Error> in
            _ = try? AppModel.importInbox(core: core)
            return Result { try core.syncNow() }
        }.value
        switch outcome {
        case .success(let report):
            syncFinished(report, quietly: true)
            return true
        case .failure(let error):
            syncFailed(error, quietly: true)
            return false
        }
    }

    private func syncFinished(_ report: SyncReport, quietly: Bool) {
        isSyncing = false
        syncProgress = nil
        syncProblem = report.problems.first
        if !quietly {
            if let problem = report.problems.first {
                notice = problem
            } else if report.added + report.updated + report.removed == 0 {
                notice = "Everything is up to date."
            }
        }
        reloadSyncState()
        reloadLibrary()
    }

    private func syncFailed(_ error: Error, quietly: Bool) {
        isSyncing = false
        syncProgress = nil
        syncProblem = error.localizedDescription
        if !quietly { notice = error.localizedDescription }
        reloadSyncState()
    }

    func syncProgressChanged(_ progress: SyncProgress) {
        guard isSyncing else { return }
        syncProgress = progress
    }

    /// Sync when the app comes to the front, at most once a minute.
    public func syncIfDue() {
        #if os(iOS)
        guard settings.syncWhenOpened, syncPeer != nil, !isSyncing else { return }
        if let last = lastAutoSync, Date().timeIntervalSince(last) < 60 { return }
        lastAutoSync = Date()
        refreshAddress { [weak self] in self?.syncNow(quietly: true) }
        #endif
    }

    /// The Mac's address changes when the router hands out a new one. If the
    /// Mac is visible on the network under a different address, follow it.
    func refreshAddress(then proceed: @escaping @MainActor () -> Void) {
        #if os(iOS)
        guard let peer = syncPeer else { return proceed() }
        let finder = ComputerFinder()
        finder.start()
        Task { @MainActor [weak self] in
            // Bonjour answers in well under a second on a home network.
            for _ in 0..<8 {
                try? await Task.sleep(for: .milliseconds(250))
                if finder.computers.contains(where: { $0.name == peer.name }) { break }
            }
            finder.stop()
            if let found = finder.computers.first(where: { $0.name == peer.name }),
               found.host != peer.host || found.port != peer.port
            {
                self?.run({ try $0.setSyncPeerAddress(host: found.host, port: found.port) }, then: { [weak self] _ in
                    self?.reloadSyncState()
                    proceed()
                })
            } else {
                proceed()
            }
        }
        #else
        proceed()
        #endif
    }

    public func setSyncScope(_ scope: SyncScope) {
        syncScope = scope
        run({ try $0.setSyncScope(scope: scope) }, then: { _ in })
    }

    /// Keep synced songs within `bytes` (nil: no limit). Favourites and
    /// songs played recently are kept first; the next sync applies it.
    public func setSyncStorageLimit(_ bytes: Int64?) {
        syncStorageLimit = bytes
        run({ try $0.setSyncStorageLimit(bytes: bytes) }, then: { _ in })
    }

    public func forgetComputer() {
        run({ try $0.forgetSyncPeer() }, then: { [weak self] _ in self?.reloadSyncState() })
    }

    public func setComputerAddress(host: String, port: UInt16) {
        run({ try $0.setSyncPeerAddress(host: host, port: port) }, then: { [weak self] _ in self?.reloadSyncState() })
    }

    /// iPhone: keep a link until the Mac can download it.
    func queueForComputer(_ link: String, wholePlaylist: Bool) {
        run({ try $0.queueLinkForComputer(link: link, wholePlaylist: wholePlaylist) }, then: { [weak self] _ in
            guard let self else { return }
            if self.syncPeer == nil {
                self.notice = "Saved. Pair with your Mac (Settings → Mac) and it will download it."
            } else {
                self.notice = "Saved. Your Mac downloads it when this iPhone next syncs."
                self.syncNow(quietly: true)
            }
            self.reloadSyncState()
        })
    }
}
