import AppKit
import Foundation

/// Audible feedback with system sounds (Tink on start and resume, Pop on pause, Glass on completion).
@MainActor
public enum Sounds {
    public enum Cue: String, Sendable {
        case start = "Tink"
        case pause = "Pop"
        case done = "Glass"
        case cancel = "Basso"
        case error = "Sosumi"
    }

    public static func play(_ cue: Cue) {
        guard let sound = NSSound(named: NSSound.Name(cue.rawValue)) else { return }
        sound.volume = 0.6
        sound.play()
    }
}
