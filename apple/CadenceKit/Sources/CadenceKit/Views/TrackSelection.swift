import CoreBindings
import SwiftUI

/// Tracks which songs are picked for a batch action such as exporting.
public struct TrackSelection: Equatable, Sendable {
    public var isActive = false
    public private(set) var ids: Set<String> = []
    public var anchorID: String?

    public init() {}

    /// Enters selection mode, optionally starting with one song already picked.
    public mutating func begin(selecting trackID: String? = nil) {
        isActive = true
        if let trackID {
            ids = [trackID]
            anchorID = trackID
        } else {
            ids.removeAll()
            anchorID = nil
        }
    }

    /// Leaves selection mode and forgets what was picked.
    public mutating func end() {
        isActive = false
        ids.removeAll()
        anchorID = nil
    }

    public func contains(_ trackID: String) -> Bool {
        ids.contains(trackID)
    }

    public mutating func toggle(_ trackID: String) {
        if ids.contains(trackID) {
            ids.remove(trackID)
        } else {
            ids.insert(trackID)
        }
        anchorID = trackID
    }

    /// Adds every song between the last clicked song and `trackID`, inclusive.
    public mutating func selectRange(to trackID: String, in order: [String]) {
        guard let anchorID,
              let start = order.firstIndex(of: anchorID),
              let end = order.firstIndex(of: trackID)
        else {
            toggle(trackID)
            return
        }
        for id in order[min(start, end)...max(start, end)] {
            ids.insert(id)
        }
        self.anchorID = trackID
    }

    public mutating func selectAll(in order: [String]) {
        ids = Set(order)
        anchorID = order.last
    }

    public mutating func clear() {
        ids.removeAll()
        anchorID = nil
    }

    public func selectedCount(in order: [String]) -> Int {
        order.reduce(0) { $0 + (ids.contains($1) ? 1 : 0) }
    }

    public func allSelected(in order: [String]) -> Bool {
        !order.isEmpty && selectedCount(in: order) == order.count
    }
}

extension TrackSelection {
    public func selectedTracks(in tracks: [Track]) -> [Track] {
        tracks.filter { ids.contains($0.id) }
    }
}

extension View {
    /// Adds macOS multi-select toolbar controls and a floating export bar.
    @ViewBuilder
    func trackSelectionControls(
        tracks: [Track],
        selection: Binding<TrackSelection>,
        exportName: String = "Cadence Music",
        allowSelectAllShortcut: Bool = true
    ) -> some View {
        #if os(macOS)
        modifier(TrackSelectionModifier(
            tracks: tracks,
            selection: selection,
            exportName: exportName,
            allowSelectAllShortcut: allowSelectAllShortcut
        ))
        #else
        self
        #endif
    }
}

#if os(macOS)
private struct TrackSelectionModifier: ViewModifier {
    @Environment(AppModel.self) private var model
    let tracks: [Track]
    @Binding var selection: TrackSelection
    let exportName: String
    let allowSelectAllShortcut: Bool

    private var trackIDs: [String] { tracks.map(\.id) }
    private var selectedTracks: [Track] { selection.selectedTracks(in: tracks) }
    private var allSelected: Bool { selection.allSelected(in: trackIDs) }

    func body(content: Content) -> some View {
        content
            .toolbar {
                if selection.isActive {
                    ToolbarItem {
                        selectAllButton
                            .disabled(tracks.isEmpty)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { selection.end() }
                    }
                } else if !tracks.isEmpty {
                    ToolbarItem {
                        Button("Select", systemImage: "checkmark.circle") {
                            selection.begin()
                        }
                        .help("Select songs to export")
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if selection.isActive {
                    SelectionExportBar(
                        selectedCount: selectedTracks.count,
                        allSelected: allSelected,
                        hasTracks: !tracks.isEmpty,
                        onToggleAll: toggleAll,
                        onExportZip: { export(.zip) },
                        onExportFiles: { export(.files) }
                    )
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.spring(duration: 0.28, bounce: 0.12), value: selection.isActive)
            .onChange(of: tracks.isEmpty) { _, isEmpty in
                if isEmpty && selection.isActive { selection.end() }
            }
    }

    @ViewBuilder
    private var selectAllButton: some View {
        let button = Button(allSelected ? "Deselect All" : "Select All", action: toggleAll)
        if allowSelectAllShortcut {
            button.keyboardShortcut("a", modifiers: .command)
        } else {
            button
        }
    }

    private func toggleAll() {
        if allSelected {
            selection.clear()
        } else {
            selection.selectAll(in: trackIDs)
        }
    }

    private func export(_ kind: AppModel.ExportKind) {
        let picked = selectedTracks
        guard !picked.isEmpty else { return }
        let selectionBinding = $selection
        model.chooseExport(of: picked, kind: kind, name: exportName) {
            selectionBinding.wrappedValue.end()
        }
    }
}

private struct SelectionExportBar: View {
    let selectedCount: Int
    let allSelected: Bool
    let hasTracks: Bool
    let onToggleAll: () -> Void
    let onExportZip: () -> Void
    let onExportFiles: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text(selectedCount == 0 ? "Select songs to export" : "\(Format.songCount(Int64(selectedCount))) selected")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(selectedCount == 0 ? .secondary : .primary)
                .contentTransition(.numericText())
            Spacer(minLength: 8)
            Button(allSelected ? "Clear" : "Select All", action: onToggleAll)
                .buttonStyle(.glass)
                .disabled(!hasTracks)
            Button("Export Files…", systemImage: "folder", action: onExportFiles)
                .buttonStyle(.glass)
                .disabled(selectedCount == 0)
            Button("Export as Zip…", systemImage: "doc.zipper", action: onExportZip)
                .buttonStyle(.glassProminent)
                .disabled(selectedCount == 0)
        }
        .controlSize(.regular)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: 860)
        .glassEffect(.regular, in: .capsule)
        .animation(.smooth, value: selectedCount)
    }
}
#endif
