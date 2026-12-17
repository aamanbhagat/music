import CoreBindings
import SwiftUI

/// The compact player that sits above the tab bar (iPhone) or along the
/// bottom of the window (Mac).
struct MiniPlayerView: View {
    @Environment(AppModel.self) private var model
    @Binding var showingNowPlaying: Bool

    var body: some View {
        let player = model.player
        HStack(spacing: 12) {
            if let track = player.current {
                Button {
                    showingNowPlaying = true
                } label: {
                    HStack(spacing: 10) {
                        ArtworkView(track: track, model: model, cornerRadius: 6)
                            .frame(width: 34, height: 34)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(track.title)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                            Text(track.artist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Now playing: \(track.title) by \(track.artist)")
                .accessibilityHint("Opens the player")
            } else {
                Label("Nothing playing", systemImage: "music.note")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }

            Button {
                player.togglePlayPause()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3)
                    .frame(width: 32, height: 32)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .disabled(player.current == nil)
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")

            Button {
                player.next()
            } label: {
                Image(systemName: "forward.fill")
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            .disabled(player.current == nil)
            .accessibilityLabel("Next")
        }
        .padding(.horizontal, 12)
    }
}

/// The full-screen player.
struct NowPlayingView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var scrubbing: Double?
    @State private var showingQueue = false

    var body: some View {
        let player = model.player
        ZStack {
            backdrop
            if let track = player.current {
                VStack(spacing: 22) {
                    grabber
                    if showingQueue {
                        QueueView()
                            .transition(.opacity)
                    } else {
                        ArtworkView(track: track, model: model, cornerRadius: 22)
                            .frame(maxWidth: 380)
                            .scaleEffect(player.isPlaying ? 1 : 0.9)
                            .shadow(color: .black.opacity(0.3), radius: 24, y: 12)
                            .animation(.spring(duration: 0.45, bounce: 0.25), value: player.isPlaying)
                            .transition(.opacity)
                    }
                    titleRow(track)
                    scrubber
                    transport
                    secondaryControls
                }
                .padding(.horizontal, 26)
                .padding(.bottom, 22)
                .frame(maxWidth: 520)
            } else {
                ContentUnavailableView("Nothing Playing", systemImage: "music.note")
            }
        }
        .animation(.easeInOut(duration: 0.25), value: showingQueue)
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 640)
        #endif
    }

    /// Soft wash of the artwork's own colours behind the controls.
    private var backdrop: some View {
        let (first, second) = Theme.colors(for: model.player.current?.artSeed ?? "cadence")
        return LinearGradient(colors: [first.opacity(0.55), second.opacity(0.75)], startPoint: .top, endPoint: .bottom)
            .overlay(.ultraThinMaterial)
            .ignoresSafeArea()
            .animation(.easeInOut(duration: 0.6), value: model.player.current?.id)
    }

    private var grabber: some View {
        HStack {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.down")
                    .font(.headline)
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.glass)
            .accessibilityLabel("Close player")
            Spacer()
        }
        .padding(.top, 14)
    }

    private func titleRow(_ track: Track) -> some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 3) {
                Text(track.title)
                    .font(.title3.bold())
                    .lineLimit(1)
                Text(track.artist)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                model.toggleFavourite(track)
            } label: {
                Image(systemName: track.favourite ? "heart.fill" : "heart")
                    .font(.title3)
                    .foregroundStyle(track.favourite ? Theme.accent : .primary)
                    .frame(width: 40, height: 40)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(track.favourite ? "Remove favourite" : "Favourite")
        }
    }

    private var scrubber: some View {
        let player = model.player
        let shown = scrubbing ?? player.position
        return VStack(spacing: 4) {
            Slider(
                value: Binding(get: { shown }, set: { scrubbing = $0 }),
                in: 0...max(player.duration, 0.1),
                onEditingChanged: { editing in
                    if !editing, let target = scrubbing {
                        player.seek(to: target)
                        scrubbing = nil
                    }
                }
            )
            .tint(.primary)
            .accessibilityLabel("Position")
            .accessibilityValue(Format.duration(seconds: shown))
            HStack {
                Text(Format.duration(seconds: shown))
                Spacer()
                if let track = player.current {
                    Text(Format.quality(of: track))
                }
                Spacer()
                Text("-" + Format.duration(seconds: max(0, player.duration - shown)))
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    private var transport: some View {
        let player = model.player
        return HStack(spacing: 44) {
            Button {
                player.previous()
            } label: {
                Image(systemName: "backward.fill").font(.title)
            }
            .accessibilityLabel("Previous")

            Button {
                player.togglePlayPause()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 44))
                    .frame(width: 56, height: 56)
                    .contentTransition(.symbolEffect(.replace))
            }
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            .keyboardShortcut(.space, modifiers: [])

            Button {
                player.next()
            } label: {
                Image(systemName: "forward.fill").font(.title)
            }
            .accessibilityLabel("Next")
        }
        .buttonStyle(.plain)
        .padding(.vertical, 4)
    }

    private var secondaryControls: some View {
        @Bindable var player = model.player
        return GlassEffectContainer(spacing: 14) {
            HStack(spacing: 14) {
                Toggle(isOn: $player.shuffle) {
                    Image(systemName: "shuffle")
                }
                .accessibilityLabel("Shuffle")

                Button {
                    player.repeatMode = player.repeatMode.next
                } label: {
                    Image(systemName: player.repeatMode == .one ? "repeat.1" : "repeat")
                        .foregroundStyle(player.repeatMode == .off ? Color.secondary : Theme.accent)
                }
                .accessibilityLabel("Repeat")
                .accessibilityValue(player.repeatMode.rawValue)

                Menu {
                    Button("15 Minutes") { player.sleep(after: 15 * 60) }
                    Button("30 Minutes") { player.sleep(after: 30 * 60) }
                    Button("1 Hour") { player.sleep(after: 60 * 60) }
                    if player.sleepDeadline != nil {
                        Divider()
                        Button("Turn Off Timer", role: .destructive) { player.sleep(after: nil) }
                    }
                } label: {
                    Image(systemName: player.sleepDeadline == nil ? "moon" : "moon.fill")
                }
                .accessibilityLabel("Sleep timer")

                Toggle(isOn: $showingQueue) {
                    Image(systemName: "list.bullet")
                }
                .accessibilityLabel("Queue")
            }
            .toggleStyle(.button)
            .buttonStyle(.glass)
            .controlSize(.large)
        }
    }
}

/// What plays next, inside the full-screen player.
private struct QueueView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let upNext = model.player.upNext
        VStack(alignment: .leading, spacing: 8) {
            Text("Up Next")
                .font(.headline)
            if upNext.isEmpty {
                ContentUnavailableView(
                    "End of the Queue", systemImage: "text.line.last.and.arrowtriangle.forward",
                    description: Text("Add songs with Play Next or Play Later.")
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(Array(upNext.enumerated()), id: \.offset) { _, track in
                            Button {
                                model.player.jump(to: track)
                            } label: {
                                HStack(spacing: 10) {
                                    ArtworkView(track: track, model: model, cornerRadius: 6)
                                        .frame(width: 40, height: 40)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(track.title).lineLimit(1)
                                        Text(track.artist)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Text(Format.duration(ms: track.durationMs))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .frame(maxWidth: 380, maxHeight: 380, alignment: .topLeading)
    }
}
