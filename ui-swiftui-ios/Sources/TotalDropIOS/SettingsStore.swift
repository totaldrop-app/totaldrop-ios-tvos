// SPDX-FileCopyrightText: 2026 The TotalDrop Contributors
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// Persisted iOS network and transfer preferences validated through Rust FFI.
public struct PersistedIOSSettings: Codable, Equatable, Sendable {
    public static let defaultRendezvousServer = "wss://rendezvous.totaldrop.app"
    public static let defaultRelayServer = "wss://relay.totaldrop.app/v0/relay"
    public static let defaultStunServer = "stun.cloudflare.com:3478"

    public var rendezvousServer: String
    public var relayServer: String
    public var privacyMode: Bool
    public var strongerCode: Bool

    public init(
        rendezvousServer: String = PersistedIOSSettings.defaultRendezvousServer,
        relayServer: String = PersistedIOSSettings.defaultRelayServer,
        privacyMode: Bool = false,
        strongerCode: Bool = false
    ) {
        self.rendezvousServer = rendezvousServer
        self.relayServer = relayServer
        self.privacyMode = privacyMode
        self.strongerCode = strongerCode
    }
}

/// Validation result when attempting to persist updated iOS settings.
public enum SettingsSaveResult: Equatable, Sendable {
    case saved(PersistedIOSSettings)
    case invalidRendezvousURL
    case invalidRelayURL
}

/// Thread-safe persistence wrapper over `UserDefaults` for TotalDrop iOS settings.
@MainActor
public final class IOSSettingsStore {
    private static let storageKey = "app.totaldrop.ios.settings.v1"

    private let defaults: UserDefaults

    public init(suiteName: String? = nil) {
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            self.defaults = suite
        } else {
            self.defaults = .standard
        }
    }

    /// Loads persisted settings, falling back to canonical defaults for missing or
    /// invalid values.
    public func load(using bridge: any MobileBridgeProtocol) -> PersistedIOSSettings {
        guard let data = defaults.data(forKey: Self.storageKey),
              var decoded = try? JSONDecoder().decode(PersistedIOSSettings.self, from: data)
        else {
            return PersistedIOSSettings()
        }
        if let rvCheck = bridge.validateServerURL(decoded.rendezvousServer),
           rvCheck.ok, rvCheck.valid, let norm = rvCheck.normalized
        {
            decoded.rendezvousServer = norm
        } else {
            decoded.rendezvousServer = PersistedIOSSettings.defaultRendezvousServer
        }
        if let relayCheck = bridge.validateServerURL(decoded.relayServer),
           relayCheck.ok, relayCheck.valid, let norm = relayCheck.normalized
        {
            decoded.relayServer = norm
        } else {
            decoded.relayServer = PersistedIOSSettings.defaultRelayServer
        }
        return decoded
    }

    /// Validates both server URLs via Rust FFI before writing to `UserDefaults`.
    @discardableResult
    public func save(
        _ candidate: PersistedIOSSettings,
        using bridge: any MobileBridgeProtocol
    ) -> SettingsSaveResult {
        guard let rvCheck = bridge.validateServerURL(candidate.rendezvousServer),
              rvCheck.ok, rvCheck.valid, let normRendezvous = rvCheck.normalized
        else {
            return .invalidRendezvousURL
        }
        guard let relayCheck = bridge.validateServerURL(candidate.relayServer),
              relayCheck.ok, relayCheck.valid, let normRelay = relayCheck.normalized
        else {
            return .invalidRelayURL
        }
        let normalized = PersistedIOSSettings(
            rendezvousServer: normRendezvous,
            relayServer: normRelay,
            privacyMode: candidate.privacyMode,
            strongerCode: candidate.strongerCode
        )
        if let encoded = try? JSONEncoder().encode(normalized) {
            defaults.set(encoded, forKey: Self.storageKey)
        }
        return .saved(normalized)
    }

    /// Removes persisted settings (used by reset actions and isolated Simulator tests).
    public func reset() {
        defaults.removeObject(forKey: Self.storageKey)
    }
}
