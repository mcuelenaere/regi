// SPDX-License-Identifier: AGPL-3.0-or-later

import Foundation

/// Wire types for the JSON-RPC methods the macOS client uses.
/// Source-of-truth is the server-side handlers in
/// `jsonrpc.go:1243` and the Go structs they return.

// MARK: - ATX power

/// Action argument for `setATXPowerAction`. Note the kebab-case wire
/// values — server-side switch is at `jsonrpc.go:793-808`.
public enum ATXPowerAction: String, Codable, Sendable, CaseIterable {
    /// 200ms power-button press. Triggers a clean shutdown / power-on
    /// from most BIOS/UEFI ATX implementations.
    case powerShort = "power-short"
    /// 5-second power-button hold. Force-power-off.
    case powerLong = "power-long"
    /// 200ms reset-button press.
    case reset = "reset"
}

/// Result of `getATXState` — the host's front-panel LED states.
public struct ATXState: Codable, Sendable, Equatable {
    public let power: Bool
    public let hdd: Bool
    /// False when the ATX extension board has sent no status recently, so the
    /// LEDs above are stale. Older firmware omits the key — treated as true.
    public let responding: Bool

    public init(power: Bool, hdd: Bool, responding: Bool = true) {
        self.power = power
        self.hdd = hdd
        self.responding = responding
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        power = try c.decode(Bool.self, forKey: .power)
        hdd = try c.decode(Bool.self, forKey: .hdd)
        responding = try c.decodeIfPresent(Bool.self, forKey: .responding) ?? true
    }
}

// MARK: - Video state

/// Streaming state of the video pipeline. Wire format is `uint8`
/// per `internal/native/native.go:47-53`. Modeled as an open enum so
/// future server-side values don't crash decode.
public enum VideoStreamingStatus: Sendable, Equatable {
    case inactive
    case active
    case stopping
    case unknown(UInt8)

    public init(rawValue: UInt8) {
        switch rawValue {
        case 0: self = .inactive
        case 1: self = .active
        case 2: self = .stopping
        default: self = .unknown(rawValue)
        }
    }

    public var rawValue: UInt8 {
        switch self {
        case .inactive: return 0
        case .active:   return 1
        case .stopping: return 2
        case .unknown(let v): return v
        }
    }
}

extension VideoStreamingStatus: Codable {
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(UInt8.self)
        self = VideoStreamingStatus(rawValue: raw)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// Result of `getVideoState`. Mirrors `internal/native/video.go`, plus the
/// OS Services members firmware with OS Services adds (`os_services.go`'s
/// `rpcVideoState`); each is absent while its service isn't offered.
public struct VideoState: Codable, Sendable, Equatable {
    public let ready: Bool
    public let streaming: VideoStreamingStatus
    public let error: String?
    public let width: Int
    public let height: Int
    public let fps: Double
    public let guestClipboard: GuestClipboard?
    public let guestFile: GuestFile?
    /// True while the host's sender offers shells on `guest-terminal`
    /// channels.
    public let guestTerminal: Bool?
    /// Where the video comes from (firmware `osservices.VideoSource`):
    /// "physical" (HDMI), "guest" (the OS Services sender's screen capture),
    /// or "switching_to_guest" / "switching_to_physical". Absent on firmware
    /// without OS Services.
    public let source: String?
    /// The OS Services link to the host; absent while the service is off.
    public let osServices: OSServicesStatus?

    public init(
        ready: Bool,
        streaming: VideoStreamingStatus,
        error: String? = nil,
        width: Int,
        height: Int,
        fps: Double,
        guestClipboard: GuestClipboard? = nil,
        guestFile: GuestFile? = nil,
        guestTerminal: Bool? = nil,
        source: String? = nil,
        osServices: OSServicesStatus? = nil
    ) {
        self.ready = ready
        self.streaming = streaming
        self.error = error
        self.width = width
        self.height = height
        self.fps = fps
        self.guestClipboard = guestClipboard
        self.guestFile = guestFile
        self.guestTerminal = guestTerminal
        self.source = source
        self.osServices = osServices
    }
}

/// The OS Services clipboard a sender on the host offers: plain text, read
/// and write each optional. `os` is "unknown", "windows", "macos" or "linux".
public struct GuestClipboard: Codable, Sendable, Equatable {
    public let read: Bool
    public let write: Bool
    public let os: String
}

/// The OS Services link (firmware `os_services.go`, `osServicesStatusJSON`).
/// Every member is optional: a firmware that leaves one out mustn't lose the
/// whole video state to a decoding error.
public struct OSServicesStatus: Codable, Sendable, Equatable {
    public struct Sender: Codable, Sendable, Equatable {
        public let version: String?
        public let displays: [String]?
    }
    /// Turned on in the KVM's settings.
    public let enabled: Bool?
    /// A sender on the host is talking to the KVM.
    public let connected: Bool?
    /// The host has yet to answer "Allow this KVM?".
    public let approvalPending: Bool?
    public let sender: Sender?

    public init(enabled: Bool? = nil, connected: Bool? = nil, approvalPending: Bool? = nil, sender: Sender? = nil) {
        self.enabled = enabled
        self.connected = connected
        self.approvalPending = approvalPending
        self.sender = sender
    }
}

/// The OS Services file service: files dropped on the KVM land in the
/// host user's Downloads folder.
public struct GuestFile: Codable, Sendable, Equatable {
    public let receive: Bool
}

// MARK: - Failsafe

/// Payload of the `failsafeMode` server-pushed notification
/// (`failsafe.go:26-29`). When `active` is true the device is in
/// failsafe mode and the user should be alerted; `reason` is a
/// human-readable string for the banner.
public struct FailsafeModeNotification: Codable, Sendable, Equatable {
    public let active: Bool
    public let reason: String

    public init(active: Bool, reason: String) {
        self.active = active
        self.reason = reason
    }
}
