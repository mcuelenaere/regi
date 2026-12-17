// SPDX-License-Identifier: AGPL-3.0-or-later

import Foundation
import OSLog
import Observation
import SwiftUI  // MutableCollection.move(fromOffsets:toOffset:)

private let log = Logger(subsystem: "app.regi.mac", category: "host-store")

/// Persistent ordered collection of saved hosts.
///
/// Backed by a single UserDefaults key holding a JSON-encoded array.
/// JSON instead of a dictionary so the list order matches what the
/// user sees in HostsView — they can later drag to reorder, and we
/// already serialize one Codable struct per row.
///
/// Pass via `.environment(...)` from RegiApp; both the root
/// HostsView scene and per-host KVMSessionWindow scenes need to read
/// and (in the editor's case) mutate it.
@MainActor
@Observable
final class HostStore {
    private static let storageKey = "RegiSavedHosts"

    private(set) var hosts: [SavedHost]

    init(defaults: UserDefaults = .standard) {
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([SavedHost].self, from: data)
        {
            hosts = decoded
        } else {
            hosts = []
        }
        self.defaults = defaults
    }

    private let defaults: UserDefaults

    func add(_ host: SavedHost) {
        hosts.append(host)
        persist()
    }

    func update(_ host: SavedHost) {
        guard let idx = hosts.firstIndex(where: { $0.id == host.id }) else {
            log.error("update: no host with id \(host.id, privacy: .public)")
            return
        }
        hosts[idx] = host
        persist()
    }

    func delete(id: SavedHost.ID) {
        hosts.removeAll(where: { $0.id == id })
        persist()
    }

    /// Reorder, with List.onMove's offset semantics.
    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        hosts.move(fromOffsets: source, toOffset: destination)
        persist()
    }

    /// Remember the hardware id a connection to `host` reported, on every
    /// saved entry for that host, so HostsView can dedupe it against mDNS.
    /// Overwrites a stale id (the entry was re-pointed at another device).
    func recordDeviceID(_ deviceID: String, forHost host: String) {
        // JetKVM's placeholder when it can't read its serial: not an identity.
        guard deviceID != "unknown_device_id" else { return }
        var changed = false
        for i in hosts.indices
        where hosts[i].host.caseInsensitiveCompare(host) == .orderedSame && hosts[i].deviceID != deviceID {
            hosts[i].deviceID = deviceID
            changed = true
        }
        if changed { persist() }
    }

    func find(id: SavedHost.ID) -> SavedHost? {
        hosts.first(where: { $0.id == id })
    }

    private func persist() {
        do {
            let data = try JSONEncoder().encode(hosts)
            defaults.set(data, forKey: Self.storageKey)
        } catch {
            log.error("failed to persist hosts: \(error.localizedDescription, privacy: .public)")
        }
    }
}
