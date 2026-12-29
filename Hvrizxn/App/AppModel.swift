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
    /// 0...1 progress of the install currently running (installingPackageID).
    @Published var installProgress: Double = 0
    @Published var installStage: String = ""
    @Published var isRespringing = false
    @Published var respringMessage: String?
    @Published var respringFailed = false
    @Published var diagnosticsReport: String?
    @Published var isRunningDiagnostics = false
    @Published var showDiagnostics = false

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
        installProgress = 0
        installStage = "Preparing…"
        DispatchQueue.global(qos: .userInitiated).async {
            let failure = AppModel.performInstall(pkg) { progress, stage in
                DispatchQueue.main.async {
                    guard self.installingPackageID == pkg.packageID else { return }
                    self.installProgress = min(max(progress, 0), 1)
                    self.installStage = stage
                }
            }
            DispatchQueue.main.async {
                if let failure = failure {
                    self.installingPackageID = nil
                    self.installProgress = 0
                    self.installStage = ""
                    self.installErrors[pkg.packageID] = failure
                    self.appendLog("Install failed for \(pkg.name): \(failure)")
                } else {
                    self.installProgress = 1
                    self.installStage = "Installed"
                    self.refreshInstalled()
                    self.appendLog("Installed \(pkg.name) \(pkg.version)")
                    self.installingPackageID = nil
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
    /// Returns nil on success, or a readable reason on failure. `progress`
    /// receives a 0...1 fraction and a short stage description.
    nonisolated static func performInstall(_ pkg: TCDebPackage,
                                           progress: ((Double, String) -> Void)? = nil) -> String? {
        let report = progress ?? { _, _ in }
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
            let source = pkg.repoName.isEmpty ? "repository" : pkg.repoName
            report(0.02, "Connecting to \(source)…")
            let outcome = AppModel.downloadDeb(from: remote, to: dest) { fraction in
                report(0.03 + 0.54 * fraction, "Downloading… \(Int((fraction * 100).rounded()))%")
            }
            if let failure = outcome.failure { return failure }
            guard let path = outcome.path else { return "Download failed (timed out)" }
            localPath = path
        }
        guard let path = localPath else { return "Download failed" }
        report(0.60, "Checking package signature…")
        report(0.64, "Unpacking & injecting tweaks…")
        if let failure = installLocalDeb(path) { return failure }
        report(0.98, "Finishing up…")
        report(1.0, "Installed")
        return nil
    }

    /// Downloads `remote` to `dest` while reporting progress. Uses a delegate
    /// based URLSession task because the completion-handler task gives no
    /// progress callbacks. Returns the saved path or a readable failure.
    nonisolated static func downloadDeb(from remote: URL, to dest: URL,
                                        onProgress: @escaping (Double) -> Void) -> (path: String?, failure: String?) {
        let semaphore = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var result: (path: String?, failure: String?) = (nil, "Download failed (timed out)")
        var request = URLRequest(url: remote)
        request.timeoutInterval = 60
        let downloader = TCDownloadProgress(dest: dest, onProgress: onProgress) { path, failure in
            lock.lock()
            result = (path, failure)
            lock.unlock()
            semaphore.signal()
        }
        downloader.start(request)
        if semaphore.wait(timeout: .now() + 180) == .timedOut {
            downloader.cancel()
            return (nil, "Download failed (timed out)")
        }
        lock.lock()
        defer { lock.unlock() }
        return result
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

    /// Ensures a watcher is reachable and has kernel access. A fresh watcher
    /// (for example one respawned after a restart that needed the remote-call
    /// fallback) must run the exploit again before it can inject tweaks.
    nonisolated static func ensureKernelWatcher(_ watcher: TCWatcher) -> Bool {
        guard watcher.tcEnsureRunning() else { return false }
        if let status = watcher.tcSend("STATUS"), status.contains("ready=1") {
            return true
        }
        guard let response = watcher.tcSend("EXPLOIT"), response.hasPrefix("OK") else {
            return false
        }
        return true
    }

    nonisolated static func installLocalDeb(_ path: String) -> String? {
        let watcher = TCWatcher.shared()
        var response: String?
        if AppModel.ensureKernelWatcher(watcher) {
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

    /// Asks the watcher for a full on-device diagnostic report: registered
    /// tweaks and filters, which running apps match them, and what happens on
    /// a live injection attempt into `target` (Preferences = Settings).
    func runDiagnostics(target: String = "Preferences") {
        guard !isRunningDiagnostics else { return }
        isRunningDiagnostics = true
        diagnosticsReport = nil
        showDiagnostics = true
        appendLog("Running tweak diagnostics…")
        DispatchQueue.global(qos: .userInitiated).async {
            let watcher = TCWatcher.shared()
            var report: String?
            if AppModel.ensureKernelWatcher(watcher) {
                report = watcher.tcSend("DIAG \(target)")
            }
            let text = report ?? "Could not reach the TweakCore watcher. Run Exploit from the main screen, then try again."
            DispatchQueue.main.async {
                self.isRunningDiagnostics = false
                self.diagnosticsReport = text
                self.appendLog("Tweak diagnostics ready")
            }
        }
    }

    func respring() {
        guard !isRespringing else { return }
        isRespringing = true
        respringFailed = false
        respringMessage = "Restarting SpringBoard…"
        lastError = nil
        appendLog("Respring requested")
        DispatchQueue.global(qos: .userInitiated).async {
            let watcher = TCWatcher.shared()
            var ok = false
            var detail = ""
            var watcherAnswered = false
            if AppModel.ensureKernelWatcher(watcher) {
                if let response = watcher.tcSend("RESPRING") {
                    watcherAnswered = true
                    if response.hasPrefix("OK") {
                        ok = true
                        detail = "SpringBoard restart requested"
                    } else {
                        detail = response.replacingOccurrences(of: "ERR ", with: "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                } else {
                    detail = "TweakCore watcher stopped before answering"
                }
            } else {
                detail = "Kernel access is not ready — run the exploit again from the main screen"
            }
            if !ok && !watcherAnswered {
                // In-process last resort, used only when the watcher gave no
                // verdict at all (never after an explicit ERR, which could
                // otherwise restart a SpringBoard that already came back).
                do {
                    try TCInjector.shared().respringSpringBoard()
                    ok = true
                    detail = "SpringBoard restart requested"
                } catch {
                    if detail.isEmpty {
                        detail = (error as NSError).localizedDescription
                    }
                }
            }
            DispatchQueue.main.async {
                self.isRespringing = false
                if ok {
                    self.respringFailed = false
                    self.respringMessage = detail
                    self.appendLog(detail)
                } else {
                    let message = detail.isEmpty ? "Respring failed" : detail
                    self.respringFailed = true
                    self.respringMessage = "Respring failed: \(message)"
                    self.lastError = "Respring failed: \(message)"
                    self.appendLog("Respring failed: \(message)")
                }
            }
        }
    }
}

/// URLSession download delegate used by `AppModel.downloadDeb`. Reports the
/// download fraction and moves the finished temporary file to `dest` (the
/// system deletes the temporary file as soon as the callback returns).
final class TCDownloadProgress: NSObject, URLSessionDownloadDelegate {
    private let dest: URL
    private let onProgress: (Double) -> Void
    private let completion: (String?, String?) -> Void
    private let lock = NSLock()
    private var finished = false
    private var session: URLSession?

    init(dest: URL, onProgress: @escaping (Double) -> Void,
         completion: @escaping (String?, String?) -> Void) {
        self.dest = dest
        self.onProgress = onProgress
        self.completion = completion
    }

    func start(_ request: URLRequest) {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let newSession = URLSession(configuration: .default, delegate: self, delegateQueue: queue)
        session = newSession
        newSession.downloadTask(with: request).resume()
    }

    func cancel() {
        lock.lock()
        let current = session
        session = nil
        lock.unlock()
        current?.invalidateAndCancel()
    }

    private func finish(path: String?, failure: String?) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let current = session
        session = nil
        lock.unlock()
        current?.finishTasksAndInvalidate()
        completion(path, failure)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress(min(1.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let outcome = AppModel.validateDownload(url: location, response: downloadTask.response,
                                                error: downloadTask.error, dest: dest)
        if let failure = outcome.failure {
            finish(path: nil, failure: failure)
        } else {
            finish(path: outcome.path, failure: nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if let error = error {
            finish(path: nil, failure: "Download failed: \(error.localizedDescription)")
        } else {
            finish(path: nil, failure: "Download failed: no file received")
        }
    }
}
