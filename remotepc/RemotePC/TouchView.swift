import SwiftUI
import UIKit

struct RemoteScreenView: UIViewRepresentable {
    @EnvironmentObject var session: RemoteSession

    func makeUIView(context: Context) -> RemoteCanvasView {
        let view = RemoteCanvasView()
        view.session = session
        return view
    }

    func updateUIView(_ uiView: RemoteCanvasView, context: Context) {
        uiView.session = session
        uiView.updateImage(session.frame)
    }
}

/// Shows the PC screen and turns touches into mouse / scroll / click events.
final class RemoteCanvasView: UIView {
    weak var session: RemoteSession?
    private let imageView = UIImageView()

    private var activeTouch: UITouch?
    private var twoFinger = false
    private var mouseDown = false
    private var touchStart = CGPoint.zero
    private var lastSent = CGPoint.zero
    private var lastCentroid = CGPoint.zero
    private var scrollRemainder: CGFloat = 0
    private var lastTapAt = Date.distantPast
    private var lastTapPoint = CGPoint(x: 0.5, y: 0.5)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isMultipleTouchEnabled = true
        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = false
        imageView.backgroundColor = .black
        addSubview(imageView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.frame = bounds
    }

    func updateImage(_ image: UIImage?) {
        if imageView.image !== image {
            imageView.image = image
        }
    }

    private var imageRect: CGRect {
        let size = imageView.image?.size ?? .zero
        guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let w = size.width * scale
        let h = size.height * scale
        return CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }

    private func normalized(_ point: CGPoint) -> CGPoint {
        let rect = imageRect
        guard rect.width > 0, rect.height > 0 else { return CGPoint(x: 0.5, y: 0.5) }
        let x = min(max((point.x - rect.minX) / rect.width, 0), 1)
        let y = min(max((point.y - rect.minY) / rect.height, 0), 1)
        return CGPoint(x: x, y: y)
    }

    private func moveCursor(to point: CGPoint, force: Bool = false) {
        guard let session = session else { return }
        if !force && hypot(point.x - lastSent.x, point.y - lastSent.y) < 1.5 { return }
        lastSent = point
        let n = normalized(point)
        session.cursorX = Float(n.x)
        session.cursorY = Float(n.y)
        session.mouseMove(x: Float(n.x), y: Float(n.y))
    }

    private func click(at point: CGPoint, button: UInt8) {
        guard let session = session else { return }
        let n = normalized(point)
        session.cursorX = Float(n.x)
        session.cursorY = Float(n.y)
        session.mouseButton(button: button, down: true, x: Float(n.x), y: Float(n.y))
        session.mouseButton(button: button, down: false, x: Float(n.x), y: Float(n.y))
    }

    private func haptic() {
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.impactOccurred()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let session = session, session.connected, let touch = touches.first else { return }
        let all = event?.allTouches?.count ?? touches.count
        if all <= 1 && !twoFinger {
            let p = touch.location(in: self)
            guard imageRect.contains(p) else { return }
            activeTouch = touch
            touchStart = p
            lastSent = p
            mouseDown = false
            moveCursor(to: p, force: true)
        } else {
            if mouseDown, let active = activeTouch {
                let n = normalized(active.location(in: self))
                session.mouseButton(button: 1, down: false, x: Float(n.x), y: Float(n.y))
                mouseDown = false
            }
            activeTouch = nil
            twoFinger = true
            scrollRemainder = 0
            lastCentroid = centroid(of: allTouches(event, touches))
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let session = session else { return }
        if twoFinger {
            let current = centroid(of: allTouches(event, touches))
            let dy = current.y - lastCentroid.y
            let dx = current.x - lastCentroid.x
            lastCentroid = current
            if abs(dx) < 1 && abs(dy) < 1 { return }
            // Fingers moving up scroll the page down (wheel down on the PC).
            scrollRemainder += -dy
            let threshold: CGFloat = 14
            if abs(scrollRemainder) >= threshold {
                let notches = Int(scrollRemainder / threshold)
                if notches != 0 {
                    session.scroll(dy: Float(notches))
                    scrollRemainder -= CGFloat(notches) * threshold
                }
            }
            return
        }
        guard let active = activeTouch, let touch = touches.first(where: { $0 === active }) else { return }
        let p = touch.location(in: self)
        if !mouseDown {
            if hypot(p.x - touchStart.x, p.y - touchStart.y) > 7 {
                mouseDown = true
                let n = normalized(p)
                session.cursorX = Float(n.x)
                session.cursorY = Float(n.y)
                session.mouseButton(button: 1, down: true, x: Float(n.x), y: Float(n.y))
                lastSent = p
            }
        } else {
            moveCursor(to: p)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishTouches(touches, event: event, cancelled: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishTouches(touches, event: event, cancelled: true)
    }

    private func finishTouches(_ touches: Set<UITouch>, event: UIEvent?, cancelled: Bool) {
        guard let session = session else { return }
        let remaining = (event?.allTouches ?? []).filter { $0.phase != .ended && $0.phase != .cancelled }
        if !remaining.isEmpty { return }

        if twoFinger {
            twoFinger = false
            activeTouch = nil
            mouseDown = false
            return
        }
        guard let active = activeTouch else { return }
        let p = active.location(in: self)
        if mouseDown {
            let n = normalized(p)
            session.mouseButton(button: 1, down: false, x: Float(n.x), y: Float(n.y))
            mouseDown = false
            activeTouch = nil
            return
        }
        activeTouch = nil
        if cancelled { return }
        guard imageRect.contains(p) else { return }
        let n = normalized(p)
        let now = Date()
        let closeToLast = hypot(n.x - lastTapPoint.x, n.y - lastTapPoint.y) < 0.09
        if now.timeIntervalSince(lastTapAt) < 0.34 && closeToLast {
            click(at: p, button: 1)
            click(at: p, button: 1)
            lastTapAt = Date.distantPast
            haptic()
        } else {
            click(at: p, button: 1)
            lastTapAt = now
            lastTapPoint = n
            haptic()
        }
    }

    private func allTouches(_ event: UIEvent?, _ fallback: Set<UITouch>) -> [UITouch] {
        if let all = event?.allTouches {
            let active = all.filter { $0.phase == .began || $0.phase == .moved || $0.phase == .stationary }
            if !active.isEmpty { return Array(active) }
        }
        return Array(fallback)
    }

    private func centroid(of touches: [UITouch]) -> CGPoint {
        guard !touches.isEmpty else { return .zero }
        var x: CGFloat = 0
        var y: CGFloat = 0
        for t in touches {
            let p = t.location(in: self)
            x += p.x
            y += p.y
        }
        return CGPoint(x: x / CGFloat(touches.count), y: y / CGFloat(touches.count))
    }
}

/// Invisible UIKit text field used to bring up the system keyboard for remote typing.
struct KeyboardCapture: UIViewRepresentable {
    @Binding var isActive: Bool
    @Binding var text: String
    var onText: (String) -> Void
    var onBackspace: () -> Void
    var onReturn: () -> Void

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.delegate = context.coordinator
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.smartInsertDeleteType = .no
        field.keyboardType = .default
        field.returnKeyType = .default
        field.isHidden = true
        field.textColor = .clear
        field.tintColor = .clear
        field.backgroundColor = .clear
        return field
    }

    func updateUIView(_ uiView: UITextField, context: Context) {
        context.coordinator.parent = self
        if isActive && !uiView.isFirstResponder {
            DispatchQueue.main.async {
                uiView.becomeFirstResponder()
            }
        } else if !isActive && uiView.isFirstResponder {
            DispatchQueue.main.async {
                uiView.resignFirstResponder()
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: KeyboardCapture
        private var previous = ""

        init(_ parent: KeyboardCapture) {
            self.parent = parent
        }

        func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
            if string.isEmpty {
                if !previous.isEmpty {
                    previous.removeLast()
                    parent.onBackspace()
                }
                return false
            }
            if string == "\n" {
                parent.onReturn()
                return false
            }
            previous += string
            parent.onText(string)
            return false
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            parent.onReturn()
            return false
        }

        func textFieldDidEndEditing(_ textField: UITextField) {
            previous = ""
            if parent.isActive {
                DispatchQueue.main.async {
                    self.parent.isActive = false
                }
            }
        }
    }
}
