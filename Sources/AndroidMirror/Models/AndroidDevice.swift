import Foundation

public enum DeviceConnectionState: Equatable, Hashable, Sendable {
    case online
    case unauthorized
    case offline
    case other(String)

    public init(adbToken: String) {
        switch adbToken.lowercased() {
        case "device":
            self = .online
        case "unauthorized":
            self = .unauthorized
        case "offline":
            self = .offline
        default:
            self = .other(adbToken)
        }
    }

    public var isReady: Bool {
        self == .online
    }

    public var statusLabel: String {
        switch self {
        case .online:
            return "Ready (USB)"
        case .unauthorized:
            return "Allow USB Debugging on phone"
        case .offline:
            return "Offline"
        case .other(let raw):
            return raw.capitalized
        }
    }
}

public struct AndroidDevice: Identifiable, Equatable, Hashable, Sendable {
    public let serial: String
    public let state: DeviceConnectionState
    public let model: String
    public let product: String
    public let transportId: String?

    public var id: String { serial }

    public init(
        serial: String,
        state: DeviceConnectionState,
        model: String = "",
        product: String = "",
        transportId: String? = nil
    ) {
        self.serial = serial
        self.state = state
        self.model = model
        self.product = product
        self.transportId = transportId
    }

    public var displayName: String {
        let cleanedModel = model.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces)
        if !cleanedModel.isEmpty {
            return "\(cleanedModel) (\(serial))"
        }
        return serial
    }

    public var shortName: String {
        let cleanedModel = model.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces)
        return cleanedModel.isEmpty ? serial : cleanedModel
    }
}
