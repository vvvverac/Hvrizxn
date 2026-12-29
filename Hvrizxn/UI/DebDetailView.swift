import SwiftUI

struct DebDetailView: View {
    @EnvironmentObject var model: AppModel
    let package: TCDebPackage

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 14) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 18, style: .continuous)
                                .fill(LinearGradient(colors: [
                                    Color(red: 0.48, green: 0.30, blue: 1.0),
                                    Color(red: 0.20, green: 0.68, blue: 1.0)
                                ], startPoint: .topLeading, endPoint: .bottomTrailing))
                                .frame(width: 70, height: 70)
                            Image(systemName: "shippingbox.fill")
                                .font(.system(size: 30, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                        VStack(alignment: .leading, spacing: 5) {
                            Text(package.name)
                                .font(.title2.weight(.bold))
                            Text("\(package.packageID) · \(package.version)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            if package.nativeTweakCore {
                                Text("Native TweakCore")
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 8).padding(.vertical, 3)
                                    .background(Color.blue.opacity(0.22))
                                    .clipShape(Capsule())
                            } else {
                                Text("Rootless deb · translated")
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 8).padding(.vertical, 3)
                                    .background(Color.purple.opacity(0.22))
                                    .clipShape(Capsule())
                            }
                        }
                    }

                    if !package.packageDescription.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Description").font(.headline)
                            Text(package.packageDescription)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.white.opacity(0.05))
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                    }

                    VStack(spacing: 10) {
                        MetadataRow(label: "Architecture", value: package.architecture.isEmpty ? "all" : package.architecture)
                        MetadataRow(label: "Section", value: package.section.isEmpty ? "Tweaks" : package.section)
                        if !package.repoName.isEmpty {
                            MetadataRow(label: "Source", value: package.repoName)
                        }
                        MetadataRow(label: "Storage", value: "/var/mobile/TweakCore/rootfs/var/jb")
                    }
                    .padding(14)
                    .background(Color.white.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 16))

                    if model.installingPackageID == package.packageID {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text(model.installStage.isEmpty ? "Installing through TweakCore…" : model.installStage)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("\(Int((model.installProgress * 100).rounded()))%")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            ProgressView(value: min(max(model.installProgress, 0), 1))
                                .progressViewStyle(.linear)
                                .tint(Color(red: 0.48, green: 0.30, blue: 1.0))
                                .animation(.easeInOut(duration: 0.2), value: model.installProgress)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(14)
                        .background(Color.white.opacity(0.05))
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                    } else if let installedPkg = model.installed.first(where: { $0.packageID == package.packageID }) {
                        VStack(spacing: 10) {
                            Label("Installed \(installedPkg.version)", systemImage: "checkmark.circle.fill")
                                .font(.headline)
                                .foregroundStyle(.green)
                            Button {
                                model.respring()
                            } label: {
                                HStack(spacing: 8) {
                                    if model.isRespringing {
                                        ProgressView()
                                            .tint(.white)
                                    } else {
                                        Image(systemName: "arrow.clockwise")
                                    }
                                    Text(model.isRespringing ? "Respiring…" : "Respring SpringBoard")
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(model.isRespringing)
                            if let message = model.respringMessage {
                                Text(message)
                                    .font(.caption)
                                    .foregroundStyle(model.respringFailed ? .red : .secondary)
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .onAppear { model.respringMessage = nil }
                    } else {
                        Button {
                            model.install(package)
                        } label: {
                            Label("Install Package", systemImage: "arrow.down.circle.fill")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Color(red: 0.48, green: 0.30, blue: 1.0))
                        .disabled(model.installingPackageID != nil)
                    }

                    // Only this package's own install result is shown here.
                    if let error = model.installError(for: package) {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(18)
            }
            .navigationTitle("Package Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { model.selectedPackage = nil }
                }
            }
            .onAppear {
                // Opening a detail sheet never shows an error from an earlier attempt.
                model.clearInstallError(for: package)
            }
        }
    }
}

struct MetadataRow: View {
    let label: String
    let value: String
    var body: some View {
        HStack {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.caption.monospaced()).multilineTextAlignment(.trailing)
        }
    }
}
