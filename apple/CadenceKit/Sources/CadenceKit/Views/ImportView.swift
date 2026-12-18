import SwiftUI

/// Shows music being copied in from files and folders, and how it went.
struct ImportSheet: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let progress = model.importProgress ?? ImportProgress()
        NavigationStack {
            VStack(alignment: .leading, spacing: 20) {
                header(progress)

                if let fraction = progress.fraction, !progress.isFinished {
                    ProgressView(value: fraction)
                        .tint(Theme.accent)
                } else if !progress.isFinished {
                    ProgressView().controlSize(.small)
                }

                if !progress.problems.isEmpty {
                    problems(progress)
                } else if progress.isFinished, progress.total == 0 {
                    Text("Choose music files, or a folder of them. Cadence reads MP3, AAC, M4A, FLAC, ALAC, WAV, AIFF and Opus.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(24)
            .navigationTitle("Add Music from Files")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    if progress.isFinished {
                        Button("Done") { model.dismissImport() }
                            .keyboardShortcut(.defaultAction)
                    } else {
                        Button("Stop") { model.cancelImport() }
                            .keyboardShortcut(.cancelAction)
                    }
                }
            }
        }
        .interactiveDismissDisabled(!progress.isFinished)
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 360)
        #endif
    }

    private func header(_ progress: ImportProgress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title(progress))
                .font(Theme.display(.title2))
                .contentTransition(.numericText())
            Text(progress.summary)
                .foregroundStyle(.secondary)
            if !progress.isFinished, !progress.current.isEmpty {
                Text(progress.current)
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .animation(.smooth, value: progress.done)
    }

    private func title(_ progress: ImportProgress) -> String {
        if progress.isFinished {
            if progress.wasCancelled { return "Stopped" }
            return progress.total == 0 ? "No music found" : "Done"
        }
        if progress.isLooking && progress.total == 0 { return "Looking for music" }
        return "Adding \(progress.done + 1) of \(progress.total)"
    }

    private func problems(_ progress: ImportProgress) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Skipped")
                .font(.headline)
            List(progress.problems) { problem in
                VStack(alignment: .leading, spacing: 2) {
                    Text(problem.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(problem.reason)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
            .listStyle(.plain)
            .frame(minHeight: 120)
        }
    }
}
