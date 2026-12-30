import Foundation
import Network
import SwiftUI
import UIKit
import Combine

final class RemoteSession: ObservableObject {
    @Published var statusText: String = "Looking for your PC…"
    @Published var connected: Bool = false
    @Published var hostName: String = ""
    @Published var hostAddress: String = ""
    @Published var frame: UIImage?
    @Published var logs: [String] = []
    @Published var manualIP: String = ""
    @Published var frameAspect: CGFloat = 16.0 / 9.0

    private let discovery = UDPDiscovery()
    private let netQueue = DispatchQueue(label: "remotepc.net")
    private let decodeQueue = DispatchQueue(label: "remotepc.decode", qos: .userInteractive)
    private var connection: NWConnection?
    private var generation: Int = 0
    private var recvBuffer = Data()
    private var timer: Timer?
    private var lastHostIP: String = ""
    private var lastHostPort: Int = 47900
    private var connecting: Bool = false
    private var attemptStartedAt: Date = Date()
    private var lastBeaconAt: Date = Date.distantPast

    let streamWidth: Int = 1280
    let streamQuality: Int = 55
    var cursorX: Float = 0.5
    var cursorY: Float = 0.5

    init() {
        let defaults = UserDefaults.standard
        lastHostIP = defaults.string(forKey: "lastHostIP") ?? ""
        let savedPort = defaults.integer(forKey: "lastHostPort")
        lastHostPort = savedPort == 0 ? 47900 : savedPort
        hostName = defaults.string(forKey: "lastHostName") ?? ""
        manualIP = lastHostIP
        if !lastHostIP.isEmpty {
            hostAddress = "\(lastHostIP):\(lastHostPort)"
            statusText = "Looking for \(hostName.isEmpty ? "your PC" : hostName)…"
        }
        UIApplication.shared.isIdleTimerDisabled = true

        discovery.onHost = { [weak self] ip, port, name in
            self?.hostSeen(ip: ip, port: port, name: name)
        }
        discovery.start()
        AudioKeepAlive.shared.start()

        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    deinit {
        timer?.invalidate()
        discovery.stop()
    }

    // MARK: - Discovery & connection lifecycle

    private func hostSeen(ip: String, port: Int, name: String) {
        lastBeaconAt = Date()
        let cleanName = name.replacingOccurrences(of: "_", with: " ")
        if ip != lastHostIP || port != lastHostPort || cleanName != hostName {
            let changedNetwork = ip != lastHostIP
            lastHostIP = ip
            lastHostPort = port
            hostName = cleanName
            hostAddress = "\(ip):\(port)"
            let defaults = UserDefaults.standard
            defaults.set(ip, forKey: "lastHostIP")
            defaults.set(port, forKey: "lastHostPort")
            defaults.set(cleanName, forKey: "lastHostName")
            if changedNetwork { addLog("Found \(cleanName) at \(ip):\(port)") }
        }
        if !connected && !connecting {
            connect(ip: ip, port: port)
        }
    }

    private func tick() {
        if connecting {
            if Date().timeIntervalSince(attemptStartedAt) > 6.0 {
                generation += 1
                connection?.cancel()
                connection = nil
                connecting = false
                statusText = lastHostIP.isEmpty ? "Looking for your PC…" : "PC offline — retrying…"
            }
            return
        }
        if connected { return }
        if !lastHostIP.isEmpty {
            connect(ip: lastHostIP, port: lastHostPort)
        }
    }

    func retryNow() {
        if !connected && !connecting && !lastHostIP.isEmpty {
            connect(ip: lastHostIP, port: lastHostPort)
        }
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        if phase == .active {
            AudioKeepAlive.shared.start()
            retryNow()
        }
    }

    func connectManually(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return }
        var ip = trimmed
        var port = 47900
        let parts = trimmed.split(separator: ":")
        if parts.count == 2, let p = Int(parts[1]) {
            ip = String(parts[0])
            port = p
        }
        let defaults = UserDefaults.standard
        lastHostIP = ip
        lastHostPort = port
        hostAddress = "\(ip):\(port)"
        defaults.set(ip, forKey: "lastHostIP")
        defaults.set(port, forKey: "lastHostPort")
        manualIP = ip
        addLog("Manual connect \(ip):\(port)")
        reconnectNow(ip: ip, port: port)
    }

    private func reconnectNow(ip: String, port: Int) {
        generation += 1
        connection?.cancel()
        connection = nil
        connecting = false
        connected = false
        recvBuffer.removeAll(keepingCapacity: false)
        frame = nil
        connect(ip: ip, port: port)
    }

    private func connect(ip: String, port: Int) {
        guard !connecting else { return }
        generation += 1
        let gen = generation
        connecting = true
        connected = false
        attemptStartedAt = Date()
        recvBuffer.removeAll(keepingCapacity: false)
        hostAddress = "\(ip):\(port)"
        statusText = "Connecting to \(hostName.isEmpty ? ip : hostName)…"

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 3
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 2
        tcp.keepaliveInterval = 1
        tcp.keepaliveCount = 3
        let params = NWParameters(tls: nil, tcp: tcp)
        params.serviceClass = .interactiveVideo
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            connecting = false
            return
        }
        let conn = NWConnection(host: NWEndpoint.Host(ip), port: nwPort, using: params)
        connection = conn
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self = self, let conn = conn else { return }
            self.netQueue.async {
                self.handleState(state, gen: gen, conn: conn)
            }
        }
        conn.start(queue: netQueue)
    }

    private func handleState(_ state: NWConnection.State, gen: Int, conn: NWConnection) {
        switch state {
        case .ready:
            DispatchQueue.main.async { [weak self, weak conn] in
                guard let self = self, let conn = conn, gen == self.generation else { return }
                self.connecting = false
                self.connected = true
                self.statusText = "Connected"
                self.addLog("Connected to \(self.hostAddress)")
                let hello = "HELLO \(self.streamWidth) \(self.streamQuality)\n"
                conn.send(content: hello.data(using: .utf8), completion: .contentProcessed { _ in })
                self.netQueue.async {
                    self.receiveNext(conn: conn, gen: gen)
                }
            }
        case .failed(let error), .waiting(let error):
            fail(gen: gen, conn: conn, reason: String(describing: error))
        case .cancelled:
            fail(gen: gen, conn: conn, reason: "cancelled")
        default:
            break
        }
    }

    private func fail(gen: Int, conn: NWConnection, reason: String) {
        conn.cancel()
        DispatchQueue.main.async { [weak self] in
            guard let self = self, gen == self.generation else { return }
            let wasActive = self.connected || self.connecting
            self.connected = false
            self.connecting = false
            if self.connection === conn { self.connection = nil }
            if wasActive {
                self.statusText = self.lastHostIP.isEmpty ? "Looking for your PC…" : "PC offline — retrying…"
                self.addLog("Disconnected: \(reason)")
            }
        }
    }

    // MARK: - Frame receiving

    private func receiveNext(conn: NWConnection, gen: Int) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 128 * 1024) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let data = data, !data.isEmpty {
                self.recvBuffer.append(data)
            }
            var lastJPEG: Data?
            var lastW: Int = 0
            var lastH: Int = 0
            var bad = false
            while self.recvBuffer.count >= 20 {
                let header = [UInt8](self.recvBuffer.prefix(20))
                let magic = String(bytes: header[0..<4], encoding: .ascii) ?? ""
                if magic != "RFR1" {
                    bad = true
                    break
                }
                let w = Int(Self.u32(header, 4))
                let h = Int(Self.u32(header, 8))
                let len = Int(Self.u32(header, 12))
                if len <= 0 || len > 8 * 1024 * 1024 {
                    bad = true
                    break
                }
                if self.recvBuffer.count < 20 + len { break }
                // Data slices keep their startIndex after removeFirst, so compute ranges from startIndex.
                let base = self.recvBuffer.startIndex
                let jpeg = self.recvBuffer.subdata(in: (base + 20)..<(base + 20 + len))
                self.recvBuffer.removeFirst(20 + len)
                if self.recvBuffer.isEmpty { self.recvBuffer = Data() }
                lastJPEG = jpeg
                lastW = w
                lastH = h
            }
            if bad {
                self.fail(gen: gen, conn: conn, reason: "bad stream")
                return
            }
            if let jpeg = lastJPEG, lastW > 0, lastH > 0 {
                self.decodeQueue.async { [weak self, weak conn] in
                    let image = UIImage(data: jpeg)
                    DispatchQueue.main.async {
                        guard let self = self, gen == self.generation else { return }
                        if let image = image {
                            self.frame = image
                            self.frameAspect = CGFloat(lastW) / CGFloat(lastH)
                            self.connected = true
                            self.connecting = false
                        }
                    }
                    if let conn = conn {
                        self?.netQueue.async {
                            self?.receiveNext(conn: conn, gen: gen)
                        }
                    }
                }
            } else if !isComplete && error == nil {
                self.receiveNext(conn: conn, gen: gen)
            } else {
                self.fail(gen: gen, conn: conn, reason: error.map { String(describing: $0) } ?? "connection closed")
            }
        }
    }

    private static func u32(_ b: [UInt8], _ off: Int) -> UInt32 {
        return UInt32(b[off]) | (UInt32(b[off + 1]) << 8) | (UInt32(b[off + 2]) << 16) | (UInt32(b[off + 3]) << 24)
    }

    private func addLog(_ line: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let entry = "\(formatter.string(from: Date()))  \(line)"
        logs.append(entry)
        if logs.count > 30 { logs.removeFirst(logs.count - 30) }
    }

    // MARK: - Input

    private func send(_ data: Data) {
        guard let conn = connection else { return }
        conn.send(content: data, completion: .contentProcessed { _ in })
    }

    private static func putU16(_ d: inout Data, _ v: UInt16) {
        var x = v.littleEndian
        withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
    }

    private static func putFloat(_ d: inout Data, _ v: Float) {
        var bits = v.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { d.append(contentsOf: $0) }
    }

    func mouseMove(x: Float, y: Float) {
        var d = Data([1])
        Self.putFloat(&d, x)
        Self.putFloat(&d, y)
        send(d)
    }

    func mouseButton(button: UInt8, down: Bool, x: Float, y: Float) {
        var d = Data([2, button, down ? 1 : 0])
        Self.putFloat(&d, x)
        Self.putFloat(&d, y)
        send(d)
    }

    func scroll(dy: Float) {
        var d = Data([3])
        Self.putFloat(&d, 0)
        Self.putFloat(&d, dy)
        send(d)
    }

    func key(_ vk: UInt16, down: Bool) {
        var d = Data([4, UInt8(vk & 0xFF), UInt8((vk >> 8) & 0xFF), down ? 1 : 0])
        send(d)
    }

    func tapKey(_ vk: UInt16) {
        key(vk, down: true)
        key(vk, down: false)
    }

    func text(_ s: String) {
        let utf8 = Array(s.utf8.prefix(4000))
        if utf8.isEmpty { return }
        var d = Data([5])
        Self.putU16(&d, UInt16(utf8.count))
        d.append(contentsOf: utf8)
        send(d)
    }

    func rightClick(x: Float, y: Float) {
        var d = Data([7])
        Self.putFloat(&d, x)
        Self.putFloat(&d, y)
        send(d)
    }

    func rightClickAtCursor() {
        rightClick(x: cursorX, y: cursorY)
    }

    /// dy in scroll notches: positive = content moves down (host sends wheel up).
    func requestSettings(width: Int, quality: Int) {
        var d = Data([8])
        Self.putU16(&d, UInt16(clamping: width))
        Self.putU16(&d, UInt16(clamping: quality))
        send(d)
    }
}
