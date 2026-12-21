// Three captures on one frame. A shift belongs to its photograph even
// after exchanging channels. Coordinates are full-resolution pixels.
import Foundation

struct Trichrome: Codable, Equatable, Sendable {
    enum Channel: String, CaseIterable, Sendable {
        case red, green, blue

        var exportMessage: String {
            switch self {
            case .red: L("The red channel photograph is unavailable. Restore it before exporting.")
            case .green: L("The green channel photograph is unavailable. Restore it before exporting.")
            case .blue: L("The blue channel photograph is unavailable. Restore it before exporting.")
            }
        }
    }

    struct Capture: Codable, Equatable, Sendable {
        let frame: UUID
        var x = 0
        var y = 0
    }

    private var red: Capture
    private var green: Capture
    private var blue: Capture

    init(red: UUID, green: UUID, blue: UUID) {
        self.red = Capture(frame: red)
        self.green = Capture(frame: green)
        self.blue = Capture(frame: blue)
    }

    subscript(channel: Channel) -> Capture {
        get {
            switch channel {
            case .red: red
            case .green: green
            case .blue: blue
            }
        }
        set {
            switch channel {
            case .red: red = newValue
            case .green: green = newValue
            case .blue: blue = newValue
            }
        }
    }

    var captures: [Capture] { [red, green, blue] }

    mutating func exchange(_ a: Channel, _ b: Channel) {
        let first = self[a]
        self[a] = self[b]
        self[b] = first
    }
}
