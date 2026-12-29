import SwiftUI

extension TCDebPackage: Identifiable {
    public var id: String { packageID + "@" + version }
}

struct PackageManagerView: View {
    @EnvironmentObject var model: AppModel
    @State private var selectedTab = 0
    @State private var query = ""
    @State private var didLoad = false

    var filteredPackages: [TCDebPackage] {
        guard !query.isEmpty else { return model.packages }
        return model.packages.filter {
            $0.name.localizedCaseInsensitiveContains(query) ||
            $0.packageID.localizedCaseInsensitiveContains(query) ||
            $0.packageDescription.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            NavigationStack {
                List {
                    if model.packages.isEmpty && model.isLoadingRepos {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Loading repositories…").foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 8)
                    } else if filteredPackages.isEmpty {
                        ContentUnavailableView(
                            "No Packages",
                            systemImage: "shippingbox",
                            description: Text("Refresh sources or share a .deb file into regen.")
                        )
                    } else {
                        ForEach(filteredPackages) { pkg in
                            Button {
                                model.selectedPackage = pkg
                            } label: {
                                PackageRow(pkg: pkg)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .scrollContentBackground(.hidden)
                .listStyle(.insetGrouped)
                .navigationTitle("Packages")
                .searchable(text: $query, prompt: "Search tweaks")
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            model.refreshRepositories()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            model.respring()
                        } label: {
                            if model.isRespringing {
                                ProgressView()
                            } else {
                                Text("Respring").font(.footnote.weight(.semibold))
                            }
                        }
                        .disabled(model.isRespringing)
                    }
                }
            }
            .tabItem { Label("Packages", systemImage: "square.grid.2x2.fill") }
            .tag(0)

            NavigationStack {
                List {
                    Section("Preinstalled Sources") {
                        ForEach(model.repos) { repo in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(repo.name).font(.headline)
                                Text(repo.subtitle).font(.caption).foregroundStyle(.secondary)
                                Text(repo.url).font(.caption2.monospaced()).foregroundStyle(.blue.opacity(0.85))
                            }
                            .padding(.vertical, 3)
                        }
                    }
                    Section("TweakCore") {
                        LabeledContent("Root", value: TCVirtualFS.shared().rootPath)
                        LabeledContent("Rootless prefix", value: "/var/jb → rootfs/var/jb")
                        LabeledContent("Bulk session", value: TCKernel.shared().isReady ? "live" : "not running")
                    }
                    Section {
                        Button {
                            model.runDiagnostics()
                        } label: {
                            HStack {
                                Label("Run Tweak Diagnostics", systemImage: "stethoscope")
                                Spacer()
                                if model.isRunningDiagnostics {
                                    ProgressView()
                                }
                            }
                        }
                        .disabled(model.isRunningDiagnostics)
                    } header: {
                        Text("Tweak Diagnostics")
                    } footer: {
                        Text("Shows the installed tweak dylibs and their filters, which running apps match them, and the exact error if TweakCore cannot inject into Settings (Preferences).")
                    }
                }
                .scrollContentBackground(.hidden)
                .navigationTitle("Sources")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Refresh") { model.refreshRepositories() }
                    }
                }
            }
            .sheet(isPresented: $model.showDiagnostics) {
                DiagnosticsView()
                    .environmentObject(model)
            }
            .tabItem { Label("Sources", systemImage: "globe") }
            .tag(1)

            NavigationStack {
                List {
                    if model.installed.isEmpty {
                        ContentUnavailableView("Nothing Installed",
                            systemImage: "tray",
                            description: Text("Packages you install appear here."))
                    } else {
                        ForEach(model.installed) { pkg in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(pkg.name).font(.headline)
                                    Spacer()
                                    Text(pkg.version).font(.caption.monospaced()).foregroundStyle(.secondary)
                                }
                                Text(pkg.packageID).font(.caption.monospaced()).foregroundStyle(.secondary)
                                if !pkg.tweakPaths.isEmpty {
                                    Text("\(pkg.tweakPaths.count) injected dylib(s)")
                                        .font(.caption2).foregroundStyle(.blue.opacity(0.85))
                                }
                            }
                            .contextMenu {
                                Button(role: .destructive) {
                                    model.uninstall(pkg)
                                } label: {
                                    Label("Uninstall", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
                .scrollContentBackground(.hidden)
                .navigationTitle("Installed")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            model.respring()
                        } label: {
                            if model.isRespringing {
                                ProgressView()
                            } else {
                                Text("Respring").font(.footnote.weight(.semibold))
                            }
                        }
                        .disabled(model.isRespringing)
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    if let message = model.respringMessage {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(model.respringFailed ? .red : .secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial)
                    }
                }
            }
            .tabItem { Label("Installed", systemImage: "checkmark.circle.fill") }
            .tag(2)
        }
        .background(SnowfallBackground().ignoresSafeArea())
        .tint(Color(red: 0.53, green: 0.36, blue: 1.0))
        .sheet(item: $model.selectedPackage) { pkg in
            DebDetailView(package: pkg)
                .environmentObject(model)
        }
        .onAppear {
            model.refreshInstalled()
            if !model.packages.isEmpty || didLoad { return }
            didLoad = true
            model.refreshRepositories()
        }
    }
}

struct PackageRow: View {
    let pkg: TCDebPackage
    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(LinearGradient(colors: [
                        Color(red: 0.48, green: 0.30, blue: 1.0).opacity(0.9),
                        Color(red: 0.20, green: 0.68, blue: 1.0).opacity(0.9)
                    ], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 44, height: 44)
                Image(systemName: "puzzlepiece.extension.fill")
                    .foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(pkg.name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    Spacer()
                    Text(pkg.version).font(.caption2.monospaced()).foregroundStyle(.secondary)
                }
                Text(pkg.packageDescription.isEmpty ? pkg.packageID : pkg.packageDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Text(pkg.repoName.isEmpty ? "Local .deb" : pkg.repoName)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.blue.opacity(0.85))
            }
        }
        .padding(.vertical, 4)
    }
}
