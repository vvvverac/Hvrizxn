import Foundation
import SwiftUI

struct RepoSource: Identifiable, Hashable {
    let id = UUID()
    let name: String
    let url: String
    let subtitle: String
}

enum AppPhase {
    case exploit
    case packages
}

@MainActor
final class AppModel: ObservableObject {
    @Published var phase: AppPhase = .exploit
    @Published var isExploiting = false
    @Published var showCongratulations = false
    @Published var logLines: [String] = []
    @Published var packages: [TCDebPackage] = []
    @Published var installed: [TCDebPackage] = []
    @Published var repos: [RepoSource] = AppModel.defaultRepos
    @Published var selectedPackage: TCDebPackage?
    @Published var pendingDebURL: URL?
    @Published var statusText = "Ready"
    @Published var lastError: String?
    @Published var isLoadingRepos = false
    @Published var installingPackageID: String?
    @Published var installErrors: [String: String] = [:]

    static let defaultRepos: [RepoSource] = [
        RepoSource(name: "Havoc", url: "https://havoc.app/",
                   subtitle: "Rootless tweaks and themes"),
        RepoSource(name: "Chariz", url: "https://repo.chariz.com/",
                   subtitle: "Popular rootless repository"),
        RepoSource(name: "BigBoss", url: "https://apt.thebigboss.org/repofiles/cydia/",
                   subtitle: "Classic Cydia repository"),
        RepoSource(name: "Bingner", url: "https://apt.bingner.com/",
                   subtitle: "Procursus / rootless packages"),
    ]

    init() {
        _ = try? TCVirtualFS.shared().prepareDirectories()
        refreshInstalled()
        if let args = ProcessInfo.processInfo.environment["TWEAKCORE_SHARED_DEB"],
           !args.isEmpty {
            pendingDebURL = URL(fileURLWithPath: args)
        }
    }

    var isExploited: Bool {
        TCKernel.shared().isReady
    }

    func appendLog(_ line: String) {
        let clean = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        logLines.append(clean)
        if logLines.count > 500 {
            logLines.removeFirst(logLines.count - 500)
        }
    }

    func runExploit() {
        guard !isExploiting else { return }
        isExploiting = true
        lastError = nil
        statusText = "Running Terminus exploit…"
        appendLog("Starting TweakCore watcher…")
        DispatchQueue.global(qos: .userInitiated).async {
            let watcher = TCWatcher.shared()
            var watcherError: NSError?
            let started = watcher.tcEnsureRunning()
            if !started {
                DispatchQueue.main.async {
                    self.isExploiting = false
                    self.lastError = watcherError?.localizedDescription
                        ?? "Watcher failed to start"
                    self.statusText = "Exploit failed"
                    self.appendLog("Watcher error: \(self.lastError ?? "unknown")")
                }
                return
            }
            DispatchQueue.main.async {
                self.appendLog("Watcher ready; starting Terminus KRW…")
            }
            var exploitError: NSError?
            let response = watcher.tcSend("EXPLOIT")
            DispatchQueue.main.async {
                if let response = response, response.hasPrefix("OK") {
                    self.isExploiting = false
                    self.statusText = "Kernel access ready"
                    self.appendLog("[TweakCore] \(response)")
                    self.appendLog("TweakCore hooks and path shim installed into SpringBoard.")
                    self.showCongratulations = true
                    self.refreshAll()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                        withAnimation(.easeInOut(duration: 0.35)) {
                            self.phase = .packages
                            self.showCongratulations = false
                        }
                        self.refreshRepositories()
                        if let pending = self.pendingDebURL {
                            self.pendingDebURL = nil
                            self.openDeb(pending)
                        }
                    }
                } else {
                    self.isExploiting = false
                    let message = response ?? exploitError?.localizedDescription
                        ?? "Exploit failed"
                    self.lastError = message.replacingOccurrences(of: "ERR ", with: "")
                    self.statusText = "Exploit failed"
                    self.appendLog(message)
                }
            }
        }
    }

    func refreshInstalled() {
        installed = TCDeb.shared().installedPackages()
    }

    func refreshAll() {
        refreshInstalled()
    }

    func refreshRepositories() {
        guard !isLoadingRepos else { return }
        isLoadingRepos = true
        let repoSnapshot = repos
        DispatchQueue.global(qos: .userInitiated).async {
            var fetched: [TCDebPackage] = []
            let semaphore = DispatchSemaphore(value: 0)
            let group = DispatchGroup()
            let lock = NSLock()
            for repo in repoSnapshot {
                group.enter()
                AppModel.fetchPackages(for: repo) { list in
                    lock.lock()
                    fetched.append(contentsOf: list)
                    lock.unlock()
                    group.leave()
                }
            }
            group.notify(queue: .global()) {
                semaphore.signal()
            }
            _ = semaphore.wait(timeout: .now() + 30)
            lock.lock()
            let all = fetched
            lock.unlock()
            let sorted = AppModel.preferredPackages(from: all).sorted {
                ($0.name.lowercased(), $0.packageID) <
                ($1.name.lowercased(), $1.packageID)
            }
            DispatchQueue.main.async {
                if !sorted.isEmpty { self.packages = sorted }
                self.isLoadingRepos = false
            }
        }
    }

    nonisolated static func fetchPackages(for repo: RepoSource,
                                          completion: @escaping ([TCDebPackage]) -> Void) {
        guard let base = URL(string: repo.url) else {
            completion([]); return
        }
        let candidates = [base.appendingPathComponent("Packages.gz"),
                          base.appendingPathComponent("Packages")]
        func attempt(_ index: Int) {
            guard index < candidates.count else {
                completion([]); return
            }
            var request = URLRequest(url: candidates[index])
            request.timeoutInterval = 12
            request.setValue("TweakCore/1.0", forHTTPHeaderField: "User-Agent")
            URLSession.shared.dataTask(with: request) { data, response, _ in
                guard let data = data, !data.isEmpty,
                      let http = response as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode) else {
                    attempt(index + 1)
                    return
                }
                var plain: Data? = data
                if data.count >= 2, data[0] == 0x1f, data[1] == 0x8b {
                    var error: NSError?
                    plain = TCGunzipData(data, &error)
                }
                guard let plain = plain else {
                    attempt(index + 1)
                    return
                }
                let parsed = TCParsePackagesIndex(plain, repo.url, repo.name)
                completion(parsed)
            }.resume()
        }
        attempt(0)
    }

    func copyToInbox(_ source: URL) -> URL? {
        let fm = FileManager.default
        let inbox = TCVirtualFS.shared().inboxPath
        try? fm.createDirectory(atPath: inbox, withIntermediateDirectories: true)
        let dest = URL(fileURLWithPath: inbox)
            .appendingPathComponent(source.lastPathComponent)
        try? fm.removeItem(at: dest)
        do {
            try fm.copyItem(at: source, to: dest)
            return dest
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    func openDeb(_ url: URL) {
        guard let local = copyToInbox(url) else { return }
        var error: NSError?
        guard let pkg = TCDeb.shared().tcInspect(local.path) else {
            lastError = error?.localizedDescription ?? "Could not read .deb"
            return
        }
        pkg.localPath = local.path
        selectedPackage = pkg
        phase = .packages
    }

    func handleIncomingURL(_ url: URL) {
        if url.scheme == "file" || url.pathExtension.lowercased() == "deb" {
            if isExploited {
                openDeb(url)
            } else {
                pendingDebURL = url
                statusText = "Install the shared .deb after running Exploit"
            }
        }
    }

    // MARK: - Installs

    func install(_ pkg: TCDebPackage) {
        guard installingPackageID == nil else { return }
        installingPackageID = pkg.packageID
        installErrors[pkg.packageID] = nil
        lastError = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let failure = AppModel.performInstall(pkg)
            DispatchQueue.main.async {
                self.installingPackageID = nil
                if let failure = failure {
                    self.installErrors[pkg.packageID] = failure
                    self.appendLog("Install failed for \(pkg.name): \(failure)")
                } else {
                    self.refreshInstalled()
                    self.appendLog("Installed \(pkg.name) \(pkg.version)")
                    self.selectedPackage = nil
                }
            }
        }
    }

    func installError(for pkg: TCDebPackage) -> String? {
        installErrors[pkg.packageID]
    }

    func clearInstallError(for pkg: TCDebPackage) {
        installErrors.removeValue(forKey: pkg.packageID)
    }

    /// Package details for the one package currently being installed (or nil).
    var installingPackage: String? { installingPackageID }

    /// Downloads (when needed), validates and installs one package.
    /// Returns nil on success, or a readable reason on failure.
    nonisolated static func performInstall(_ pkg: TCDebPackage) -> String? {
        var localPath = pkg.localPath
        if localPath == nil {
            guard let base = URL(string: pkg.repoURL),
                  let remote = URL(string: pkg.filename, relativeTo: base)?.absoluteURL else {
                return "Package has no download URL"
            }
            let debs = URL(fileURLWithPath: TCVirtualFS.shared().rootPath)
                .appendingPathComponent("Debs")
            try? FileManager.default.createDirectory(at: debs, withIntermediateDirectories: true)
            let dest = debs.appendingPathComponent(
                (pkg.packageID + "_" + pkg.version + ".deb")
                    .replacingOccurrences(of: "/", with: "_"))
            let semaphore = DispatchSemaphore(value: 0)
            var downloadedPath: String?
            var downloadFailure: String?
            URLSession.shared.downloadTask(with: remote) { url, response, error in
                let outcome = AppModel.validateDownload(url: url, response: response,
                                                        error: error, dest: dest)
                downloadedPath = outcome.path
                downloadFailure = outcome.failure
                semaphore.signal()
            }.resume()
            _ = semaphore.wait(timeout: .now() + 180)
            if let failure = downloadFailure { return failure }
            guard let path = downloadedPath else { return "Download failed (timed out)" }
            localPath = path
        }
        guard let path = localPath else { return "Download failed" }
        return installLocalDeb(path)
    }

    /// Checks the HTTP response and the first bytes of the download before
    /// saving it as a .deb. Repos answer requests for paid or login-only
    /// packages with an HTTP error and a plain-text sentence; saving that
    /// text as a .deb is what produced the old "not an ar archive" message.
    nonisolated static func validateDownload(url: URL?, response: URLResponse?,
                                             error: Error?,
                                             dest: URL) -> (path: String?, failure: String?) {
        if let error = error {
            return (nil, "Download failed: \(error.localizedDescription)")
        }
        guard let url = url else { return (nil, "Download failed: no file received") }
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        let mime = http?.mimeType ?? "unknown type"
        let body = (try? Data(contentsOf: url, options: .mappedIfSafe)) ?? Data()
        if !(200..<300).contains(status) {
            var detail = ""
            if body.count > 0 && body.count <= 512,
               let text = String(data: body, encoding: .utf8) {
                let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    detail = " Repo said: “" + String(cleaned.prefix(160)) + "”"
                }
            }
            if status == 418 {
                return (nil, "Paid package — this repo only serves paid .debs to Sileo/Zebra (HTTP 418).\(detail)")
            }
            if status == 401 || status == 402 || status == 403 {
                return (nil, "Login or purchase required — the repo refused the download (HTTP \(status)).\(detail)")
            }
            if status == 404 {
                return (nil, "The repo no longer has this file (HTTP 404).\(detail)")
            }
            return (nil, "Repo returned HTTP \(status) instead of a .deb.\(detail)")
        }
        let magic = Data("!<arch>\n".utf8)
        guard body.count >= 8, body.prefix(8) == magic else {
            return (nil, "Download was not a .deb (HTTP \(status), \(mime), \(body.count) bytes).")
        }
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.moveItem(at: url, to: dest)
        } catch {
            return (nil, "Could not save the download: \(error.localizedDescription)")
        }
        return (dest.path, nil)
    }

    nonisolated static func installLocalDeb(_ path: String) -> String? {
        let watcher = TCWatcher.shared()
        var response: String?
        if watcher.tcEnsureRunning() {
            response = watcher.tcSend("INSTALL \(path)")
        }
        if let response = response, response.hasPrefix("OK") { return nil }
        let deb = TCDeb.shared()
        if deb.tcInstall(path) { return nil }
        var message = (response ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if message.hasPrefix("ERR ") { message.removeFirst(4) }
        if message.isEmpty || message == "ERR" {
            message = deb.lastSimpleError.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return message.isEmpty ? "Install failed" : message
    }

    // MARK: - Package list de-duplication

    /// Repos publish one stanza per version and architecture (Havoc lists 10+
    /// versions of the same tweak), and two repos can carry the same package.
    /// Keep one row per package: the newest version built for arm64 (or
    /// architecture-independent).
    nonisolated static func preferredPackages(from all: [TCDebPackage]) -> [TCDebPackage] {
        var best: [String: TCDebPackage] = [:]
        for pkg in all {
            let id = pkg.packageID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { continue }
            let arch = pkg.architecture.lowercased()
            guard arch == "iphoneos-arm64" || arch == "all" || arch == "tweakcore-arm64" else { continue }
            let key = id.lowercased()
            if let current = best[key] {
                let order = debianVersionOrder(pkg.version, current.version)
                if order > 0 || (order == 0 && archRank(arch) < archRank(current.architecture.lowercased())) {
                    best[key] = pkg
                }
            } else {
                best[key] = pkg
            }
        }
        return Array(best.values)
    }

    nonisolated static func archRank(_ arch: String) -> Int {
        switch arch {
        case "iphoneos-arm64": return 0
        case "tweakcore-arm64": return 1
        case "all": return 2
        default: return 3
        }
    }

    /// dpkg version comparison ("1:2.0~beta1-3" style). Returns >0 if a is newer.
    nonisolated static func debianVersionOrder(_ a: String, _ b: String) -> Int {
        func splitEpoch(_ v: String) -> (Int, String) {
            if let colon = v.firstIndex(of: ":") {
                return (Int(v[v.startIndex..<colon]) ?? 0, String(v[v.index(after: colon)...]))
            }
            return (0, v)
        }
        let (epochA, restA) = splitEpoch(a)
        let (epochB, restB) = splitEpoch(b)
        if epochA != epochB { return epochA < epochB ? -1 : 1 }
        func splitRevision(_ v: String) -> (String, String) {
            if let dash = v.lastIndex(of: "-") {
                return (String(v[v.startIndex..<dash]), String(v[v.index(after: dash)...]))
            }
            return (v, "")
        }
        let (upA, revA) = splitRevision(restA)
        let (upB, revB) = splitRevision(restB)
        let upstream = compareDebianPart(upA, upB)
        if upstream != 0 { return upstream }
        if revA.isEmpty && revB.isEmpty { return 0 }
        if revA.isEmpty { return -1 }
        if revB.isEmpty { return 1 }
        return compareDebianPart(revA, revB)
    }

    nonisolated static func compareDebianPart(_ a: String, _ b: String) -> Int {
        let x = Array(a.unicodeScalars), y = Array(b.unicodeScalars)
        var i = 0, j = 0
        while i < x.count || j < y.count {
            while (i < x.count && !isDigit(x[i])) || (j < y.count && !isDigit(y[j])) {
                let ca = i < x.count ? debianOrder(x[i]) : 0
                let cb = j < y.count ? debianOrder(y[j]) : 0
                if ca != cb { return ca < cb ? -1 : 1 }
                if i < x.count { i += 1 }
                if j < y.count { j += 1 }
            }
            var ai = i
            while ai < x.count && x[ai].value == 48 { ai += 1 }
            var bi = j
            while bi < y.count && y[bi].value == 48 { bi += 1 }
            var ae = ai
            while ae < x.count && isDigit(x[ae]) { ae += 1 }
            var be = bi
            while be < y.count && isDigit(y[be]) { be += 1 }
            if (ae - ai) != (be - bi) { return (ae - ai) < (be - bi) ? -1 : 1 }
            while ai < ae {
                if x[ai].value != y[bi].value { return x[ai].value < y[bi].value ? -1 : 1 }
                ai += 1
                bi += 1
            }
            i = ae
            j = be
        }
        return 0
    }

    nonisolated static func isDigit(_ c: Unicode.Scalar) -> Bool {
        c.value >= 48 && c.value <= 57
    }

    nonisolated static func debianOrder(_ c: Unicode.Scalar) -> Int {
        let v = Int(c.value)
        if v >= 48 && v <= 57 { return 0 }
        if (v >= 65 && v <= 90) || (v >= 97 && v <= 122) { return v }
        if v == 126 { return -1 }
        return v + 256
    }

    func uninstall(_ pkg: TCDebPackage) {
        var error: NSError?
        if TCDeb.shared().tcUninstall(pkg.packageID) {
            refreshInstalled()
            appendLog("Uninstalled \(pkg.name)")
        } else {
            lastError = error?.localizedDescription
        }
    }

    func respring() {
        DispatchQueue.global(qos: .userInitiated).async {
            var error: NSError?
            let watcher = TCWatcher.shared()
            var response: String? = nil
            if watcher.tcEnsureRunning() {
                response = watcher.tcSend("RESPRING")
            }
            if response?.hasPrefix("OK") != true {
                _ = TCInjector.shared().tcRespring()
            }
            DispatchQueue.main.async {
                self.appendLog("SpringBoard restart requested (KRW watcher stays alive)")
            }
        }
    }
}
