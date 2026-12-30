import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject var session: RemoteSession
    @State private var showPanel = false
    @State private var keyboardOn = false
    @State private var typeBuffer = ""
    @State private var lastTyped = ""
    @State private var suppressTyping = false
    @FocusState private var typeFocused: Bool

    @State private var ctrlOn = false
    @State private var altOn = false
    @State private var shiftOn = false
    @State private var winOn = false
    @State private var qualityIndex = 1

    private let qualityOptions: [(Int, Int, String)] = [(1024, 45, "Fast"), (1280, 55, "Balanced"), (1600, 70, "Sharp")]

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            RemoteScreenView()
                .ignoresSafeArea()

            if session.frame == nil && !session.connected {
                offlinePanel
            }

            if session.frame != nil && !session.connected {
                reconnectPill
            }

            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)
                if keyboardOn && session.connected {
                    keyboardBar
                }
                if session.connected {
                    toolbar
                }
            }

            if showPanel {
                panelOverlay
            }
        }
        .onChange(of: keyboardOn) { on in
            if on {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    typeFocused = true
                }
            } else {
                typeFocused = false
                clearTypedBuffer()
                releaseStickyModifiers()
            }
        }
    }

    // MARK: - Top bar

    private var topBar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            Text(statusLine)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundColor(.white)
                .lineLimit(1)
            Spacer(minLength: 0)
            Button(action: { showPanel.toggle() }) {
                Image(systemName: "ellipsis.circle.fill")
                    .font(.system(size: 22))
                    .foregroundColor(.white.opacity(0.9))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 0.5))
        .padding(.horizontal, 12)
        .padding(.top, 6)
    }

    private var statusColor: Color {
        if session.connected { return .green }
        if session.statusText.hasPrefix("Connecting") { return .yellow }
        return .red
    }

    private var statusLine: String {
        if session.connected {
            let name = session.hostName.isEmpty ? "PC" : session.hostName
            return "\(name) · \(session.hostAddress)"
        }
        return session.statusText
    }

    // MARK: - Offline / reconnect

    private var offlinePanel: some View {
        VStack(spacing: 12) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 42, weight: .semibold))
                .foregroundColor(.white)
            Text("RemotePC")
                .font(.system(size: 26, weight: .bold, design: .rounded))
                .foregroundColor(.white)
            Text(session.statusText)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.white.opacity(0.9))
                .multilineTextAlignment(.center)
            Text("Start RemotePCHost on the PC and keep both devices on the same Wi-Fi. It connects by itself — no login, no code.")
                .font(.system(size: 13))
                .foregroundColor(.white.opacity(0.6))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                TextField("PC IP (optional)", text: $session.manualIP)
                    .keyboardType(.numbersAndPunctuation)
                    .autocapitalization(.none)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 14))
                Button("Connect") {
                    session.connectManually(session.manualIP)
                }
                .font(.system(size: 14, weight: .semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.accentColor)
                .foregroundColor(.white)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if !session.logs.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(session.logs.suffix(6)), id: \.self) { line in
                        Text(line)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.white.opacity(0.55))
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(20)
        .frame(maxWidth: 360)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(Color.white.opacity(0.12), lineWidth: 0.5))
        .padding(.horizontal, 20)
    }

    private var reconnectPill: some View {
        VStack(spacing: 10) {
            ProgressView()
                .progressViewStyle(CircularProgressViewStyle(tint: .white))
            Text(session.statusText)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.white)
            Text("Your PC session stays ready. Reconnecting automatically…")
                .font(.system(size: 12))
                .foregroundColor(.white.opacity(0.7))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - Keyboard & toolbar

    private var keyboardBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "keyboard")
                .foregroundColor(.white.opacity(0.7))
            TextField("Type on your PC…", text: $typeBuffer)
                .focused($typeFocused)
                .autocapitalization(.none)
                .autocorrectionDisabled()
                .keyboardType(.default)
                .returnKeyType(.default)
                .foregroundColor(.white)
                .font(.system(size: 16))
                .onSubmit {
                    session.tapKey(0x24)
                    clearTypedBuffer()
                }
                .onChange(of: typeBuffer) { newValue in
                    handleTyping(newValue)
                }
            Button("Done") {
                keyboardOn = false
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundColor(.white)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
    }

    private var toolbar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                toolButton("Right-click") { session.rightClickAtCursor() }
                toolToggle("Ctrl", isOn: $ctrlOn, vk: 0x11)
                toolToggle("Alt", isOn: $altOn, vk: 0x12)
                toolToggle("Shift", isOn: $shiftOn, vk: 0x10)
                toolToggle("Win", isOn: $winOn, vk: 0x5B)
                toolButton("Esc") { session.tapKey(0x1B) }
                toolButton("Tab") { session.tapKey(0x30) }
                toolButton("Enter") { session.tapKey(0x24) }
                toolButton("⌫") { session.tapKey(0x33) }
                toolButton(keyboardOn ? "Hide keys" : "Keys") {
                    keyboardOn.toggle()
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .background(.ultraThinMaterial)
    }

    private func toolButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundColor(.white)
                .padding(.horizontal, 12)
                .frame(height: 36)
                .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func toolToggle(_ title: String, isOn: Binding<Bool>, vk: UInt16) -> some View {
        Button(action: {
            let newValue = !isOn.wrappedValue
            isOn.wrappedValue = newValue
            session.key(vk, down: newValue)
        }) {
            Text(title)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .foregroundColor(isOn.wrappedValue ? Color.black : Color.white)
                .padding(.horizontal, 12)
                .frame(height: 36)
                .background(isOn.wrappedValue ? Color.white : Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func releaseStickyModifiers() {
        if ctrlOn { session.key(0x11, down: false); ctrlOn = false }
        if altOn { session.key(0x12, down: false); altOn = false }
        if shiftOn { session.key(0x10, down: false); shiftOn = false }
        if winOn { session.key(0x5B, down: false); winOn = false }
    }

    // MARK: - Typing

    private func handleTyping(_ newValue: String) {
        if suppressTyping {
            suppressTyping = false
            lastTyped = newValue
            return
        }
        let old = lastTyped
        if newValue.count >= old.count && newValue.hasPrefix(old) {
            let added = String(newValue.dropFirst(old.count))
            if !added.isEmpty { session.text(added) }
        } else if old.hasPrefix(newValue) {
            let removed = old.count - newValue.count
            for _ in 0..<removed { session.tapKey(0x33) }
        } else {
            // Unexpected edit (e.g. cursor moved): send what is new if it extends the old text, otherwise nothing.
            if newValue.hasPrefix(old) {
                let added = String(newValue.dropFirst(old.count))
                if !added.isEmpty { session.text(added) }
            }
        }
        lastTyped = newValue
        if newValue.count > 80 {
            clearTypedBuffer()
        }
    }

    private func clearTypedBuffer() {
        if typeBuffer.isEmpty {
            lastTyped = ""
            return
        }
        suppressTyping = true
        typeBuffer = ""
        lastTyped = ""
    }

    // MARK: - Panel

    private var panelOverlay: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture { showPanel = false }
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("RemotePC")
                        .font(.system(size: 20, weight: .bold, design: .rounded))
                        .foregroundColor(.white)
                    Spacer()
                    Button(action: { showPanel = false }) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 24))
                            .foregroundColor(.white.opacity(0.7))
                    }
                    .buttonStyle(.plain)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(session.connected ? "Connected" : session.statusText)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(session.connected ? .green : .orange)
                    Text(session.hostAddress.isEmpty ? "No PC found yet" : "\(session.hostName.isEmpty ? "PC" : session.hostName) · \(session.hostAddress)")
                        .font(.system(size: 13))
                        .foregroundColor(.white.opacity(0.8))
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Stream quality")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white.opacity(0.6))
                    Picker("Quality", selection: $qualityIndex) {
                        ForEach(0..<qualityOptions.count, id: \.self) { index in
                            Text(qualityOptions[index].2).tag(index)
                        }
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: qualityIndex) { index in
                        let option = qualityOptions[index]
                        session.requestSettings(width: option.0, quality: option.1)
                    }
                }

                Text("The session has no idle timeout and reconnects by itself. If you leave the app, RemotePC keeps a silent audio channel alive so the PC stays connected; if iOS suspends it anyway, it reconnects as soon as you are back or the PC is reachable.")
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.65))
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    Button("Reconnect now") {
                        let target = session.hostAddress.isEmpty ? session.manualIP : session.hostAddress
                        session.connectManually(target)
                        showPanel = false
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Color.accentColor)
                    .foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))

                    Button("Close") {
                        showPanel = false
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Color.white.opacity(0.12))
                    .foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                }

                if !session.logs.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(session.logs.suffix(8)), id: \.self) { line in
                            Text(line)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(.white.opacity(0.55))
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            .padding(18)
            .frame(maxWidth: 360)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color.white.opacity(0.12), lineWidth: 0.5))
            .padding(.horizontal, 20)
        }
    }
}
