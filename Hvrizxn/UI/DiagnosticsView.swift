import SwiftUI
import UIKit

/// Shows the watcher's on-device diagnostic report as selectable monospaced
/// text with a Copy button, so injection failures can be read on the phone.
struct DiagnosticsView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if model.isRunningDiagnostics {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Collecting diagnostics…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ScrollView {
                        Text(model.diagnosticsReport ?? "")
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                    }
                }
            }
            .navigationTitle("Tweak Diagnostics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        UIPasteboard.general.string = model.diagnosticsReport ?? ""
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    .disabled((model.diagnosticsReport ?? "").isEmpty)
                }
            }
        }
    }
}
