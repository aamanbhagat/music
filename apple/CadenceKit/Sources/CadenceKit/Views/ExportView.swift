import SwiftUI

/// Shows songs being copied out for a backup, and how it went.
struct ExportSheet: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let progress = model.exportProgress ?? ExportProgress(total: 0, destination: "", asZip: true)
        NavigationStack {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(title(progress))
                        .font(Theme.display(.title2))
                        .contentTransition(.numericText())
                    Text(progress.isFinished ? progress.summary : "Into \(progress.destination)")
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

                if !progress.isFinished, let fraction = progress.fraction {
                    ProgressView(value: fraction).tint(Theme.accent)
                }

                if progress.isFinished, progress.written > 0, !progress.wasCancelled {
                    Text(progress.asZip
                        ? "Songs are stored as they are kept, with no conversion. Unzip it, then use Add Files and Folders to bring them back."
                        : "Songs are copied as they are kept, with no conversion. Use Add Files and Folders to bring them back.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !progress.problems.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Skipped").font(.headline)
                        List(progress.problems) { problem in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(problem.name).lineLimit(1).truncationMode(.middle)
                                Text(problem.reason).font(.footnote).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 2)
                        }
                        .listStyle(.plain)
                        .frame(minHeight: 120)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(24)
            .navigationTitle("Export Songs")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    if progress.isFinished {
                        Button("Done") { model.dismissExport() }
                            .keyboardShortcut(.defaultAction)
                    } else {
                        Button("Stop") { model.cancelExport() }
                            .keyboardShortcut(.cancelAction)
                    }
                }
                #if os(macOS)
                ToolbarItem(placement: .cancellationAction) {
                    if progress.isFinished, progress.result != nil {
                        Button("Show in Finder") { model.revealExport() }
                    }
                }
                #endif
            }
        }
        .interactiveDismissDisabled(!progress.isFinished)
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 300)
        #endif
    }

    private func title(_ progress: ExportProgress) -> String {
        if progress.isFinished {
            if progress.wasCancelled { return "Stopped" }
            return progress.written == 0 ? "Nothing exported" : "Done"
        }
        return "Exporting \(min(progress.done + 1, progress.total)) of \(progress.total)"
    }
}
