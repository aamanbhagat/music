import Foundation

extension AppModel {
    /// Change concert mode; heard at once and remembered.
    public func setConcert(_ concert: Concert) {
        guard concert != player.concert else { return }
        if !isDemo { settings.concert = concert }
        player.concert = concert
    }

    /// Switch concert mode on or off, saying so.
    public func toggleConcert() {
        var next = player.concert
        next.isOn.toggle()
        setConcert(next)
        say(next.isOn ? "Concert mode on, \(next.venue.name)" : "Concert mode off", symbol: "music.mic")
    }
}
