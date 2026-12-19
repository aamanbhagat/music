import Foundation

extension AppModel {
    /// Change vocal isolation; heard at once and remembered.
    public func setVocalIsolation(_ vocalIsolation: VocalIsolation) {
        guard vocalIsolation != player.vocalIsolation else { return }
        if !isDemo { settings.vocalIsolation = vocalIsolation }
        player.vocalIsolation = vocalIsolation
    }

    /// Switch vocal isolation on or off, saying so.
    public func toggleVocalIsolation() {
        var next = player.vocalIsolation
        next.isOn.toggle()
        setVocalIsolation(next)
        say(
            next.isOn ? "Vocals only on, \(next.preset.name)" : "Vocals only off",
            symbol: next.isOn ? next.preset.symbol : "person.wave.2"
        )
    }
}
