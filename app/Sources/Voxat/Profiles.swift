import AudioToolbox
import Foundation
import SwiftUI

/// One effect in a profile's chain, with its saved plugin settings.
struct EffectConfig: Codable, Identifiable, Hashable {
    var id = UUID()
    var type: UInt32
    var subtype: UInt32
    var manufacturer: UInt32
    var name: String
    var maker: String
    var bypassed = false
    /// Binary plist of the plugin's `fullState`; nil means the plugin's defaults.
    var state: Data?

    var componentKey: String { ComponentKey.make(type, subtype, manufacturer) }

    var desc: AudioComponentDescription {
        AudioComponentDescription(componentType: type, componentSubType: subtype, componentManufacturer: manufacturer,
                                  componentFlags: 0, componentFlagsMask: 0)
    }

    init(desc: AudioComponentDescription, name: String, maker: String, bypassed: Bool = false, state: Data? = nil) {
        type = desc.componentType
        subtype = desc.componentSubType
        manufacturer = desc.componentManufacturer
        self.name = name
        self.maker = maker
        self.bypassed = bypassed
        self.state = state
    }
}

enum ComponentKey {
    static func make(_ type: UInt32, _ subtype: UInt32, _ manufacturer: UInt32) -> String {
        "\(type)-\(subtype)-\(manufacturer)"
    }

    static func make(_ desc: AudioComponentDescription) -> String {
        make(desc.componentType, desc.componentSubType, desc.componentManufacturer)
    }
}

enum ProfileColor: String, Codable, CaseIterable, Identifiable {
    case teal, blue, indigo, purple, pink, orange, green, gray
    var id: String { rawValue }

    var color: Color {
        switch self {
        case .teal: return .teal
        case .blue: return .blue
        case .indigo: return .indigo
        case .purple: return .purple
        case .pink: return .pink
        case .orange: return .orange
        case .green: return .green
        case .gray: return .gray
        }
    }

    var title: String { rawValue.capitalized }
}

struct Profile: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var color: ProfileColor = .teal
    var isDefault = false
    var effects: [EffectConfig] = []
    /// SF Symbol chosen by the user; nil = star (default profile) or sliders.
    var symbol: String?

    var icon: String { symbol ?? (isDefault ? "star.fill" : "slider.horizontal.3") }

    static let symbols = [
        "star.fill", "slider.horizontal.3", "phone.fill", "video.fill", "person.2.fill", "briefcase.fill",
        "mic.fill", "headphones", "music.note", "guitars.fill", "gamecontroller.fill", "tv.fill",
        "dot.radiowaves.left.and.right", "waveform", "house.fill", "cup.and.saucer.fill", "moon.fill", "bolt.fill",
        "leaf.fill", "book.fill", "graduationcap.fill", "airplane", "car.fill", "sparkles",
    ]

    /// A copy with fresh identities, for "Duplicate".
    func duplicated() -> Profile {
        var copy = self
        copy.id = UUID()
        copy.name = "\(name) Copy"
        copy.isDefault = false
        copy.effects = effects.map { var e = $0; e.id = UUID(); return e }
        return copy
    }
}

struct ProfilesFile: Codable {
    var profiles: [Profile]
    var activeProfileID: UUID
}

enum PlistState {
    static func encode(_ dict: [String: Any]?) -> Data? {
        guard let dict else { return nil }
        return try? PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
    }

    static func decode(_ data: Data?) -> [String: Any]? {
        guard let data else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }
}
