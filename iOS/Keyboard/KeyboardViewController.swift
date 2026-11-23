import SwiftUI
import UIKit

/// A dictation-only keyboard: a tap starts recording, the next tap stops it, the text goes into the field,
/// and the keyboard hands over to the next one. It does not record on its own, so passing through it with the globe is harmless.
final class KeyboardViewController: UIInputViewController {
    private lazy var model = DictationModel(keyboard: self)

    override func viewDidLoad() {
        super.viewDidLoad()

        // The web view must be in a window for WebKit to capture audio.
        view.addSubview(model.recorder.webView)

        let host = UIHostingController(rootView: DictationKeyboardView(model: model))
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host)
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)

        let height = view.heightAnchor.constraint(equalToConstant: 216)
        height.priority = .defaultHigh
        height.isActive = true
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        model.showsGlobe = needsInputModeSwitchKey
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        model.cancel()
    }
}

@MainActor
@Observable
final class DictationModel {
    enum State: Equatable {
        case idle
        case starting
        case recording(since: Date)
        case transcribing
        case inserted
        case failed(String)
    }

    var state: State = .idle
    /// Recent input levels, 0…1, oldest first, for the waveform.
    var levels = Array(repeating: 0.0, count: DictationModel.levelCount)
    static let levelCount = 22
    var showsGlobe = false

    @ObservationIgnored let recorder = WebRecorder()
    @ObservationIgnored private weak var keyboard: UIInputViewController?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var meter: Task<Void, Never>?
    @ObservationIgnored private let haptic = UIImpactFeedbackGenerator(style: .light)

    init(keyboard: UIInputViewController) {
        self.keyboard = keyboard
    }

    var hasFullAccess: Bool { keyboard?.hasFullAccess ?? false }

    func tap() {
        switch state {
        case .recording:
            haptic.impactOccurred()
            stopAndInsert()
        case .idle, .failed, .inserted:
            haptic.impactOccurred()
            start()
        case .starting, .transcribing: break
        }
    }

    func start() {
        guard hasFullAccess else {
            state = .failed("Включите полный доступ: Настройки → Основные → Клавиатура → Клавиатуры → Transcribator.")
            return
        }
        task?.cancel()
        state = .starting
        task = Task {
            do {
                _ = try await recorder.start()
                guard !Task.isCancelled else { return recorder.cancel() }
                state = .recording(since: .now)
                startMeter()
            } catch {
                state = .failed(Self.message(error))
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        stopMeter()
        recorder.cancel()
        if state != .transcribing { state = .idle }
    }

    /// Drops the recording without sending it.
    func discard() {
        haptic.impactOccurred()
        cancel()
    }

    func switchKeyboard() {
        cancel()
        keyboard?.advanceToNextInputMode()
    }

    func deleteBackward() {
        haptic.impactOccurred(intensity: 0.6)
        keyboard?.textDocumentProxy.deleteBackward()
    }

    private func stopAndInsert() {
        stopMeter()
        state = .transcribing
        task = Task {
            do {
                let audio = try await recorder.stop()
                let file = FileManager.default.temporaryDirectory.appending(path: "keyboard-\(UUID().uuidString).m4a")
                try audio.write(to: file)
                defer { try? FileManager.default.removeItem(at: file) }
                let text = try await AppSettings.client().transcribe(file: file)
                guard !Task.isCancelled else { return }
                guard !text.isEmpty else {
                    state = .failed("Сервер не услышал речи.")
                    return
                }
                insert(text)
                state = .inserted
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled, state == .inserted else { return }
                keyboard?.advanceToNextInputMode()
            } catch {
                state = .failed(Self.message(error))
            }
        }
    }

    /// Adds a space when the text would otherwise stick to the previous word.
    private func insert(_ text: String) {
        guard let proxy = keyboard?.textDocumentProxy else { return }
        if let last = proxy.documentContextBeforeInput?.last, !last.isWhitespace, !text.hasPrefix(" ") {
            proxy.insertText(" ")
        }
        proxy.insertText(text)
    }

    private func startMeter() {
        meter?.cancel()
        meter = Task {
            while !Task.isCancelled {
                let level = await recorder.level()
                levels.removeFirst()
                levels.append(level)
                try? await Task.sleep(for: .milliseconds(60))
            }
        }
    }

    private func stopMeter() {
        meter?.cancel()
        meter = nil
        levels = Array(repeating: 0, count: Self.levelCount)
    }

    private static func message(_ error: Error) -> String {
        let nsError = error as NSError
        // WebKit puts the JavaScript exception into the user info.
        if let js = nsError.userInfo["WKJavaScriptExceptionMessage"] as? String { return js }
        return error.localizedDescription
    }
}
