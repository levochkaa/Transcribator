import WebKit

/// Records the microphone inside a keyboard extension. iOS gives keyboards no microphone through
/// AVAudioSession, but WebKit captures it for getUserMedia() in its own process, so a hidden web view
/// records with MediaRecorder and hands the audio back as base64.
@MainActor
final class WebRecorder: NSObject, WKUIDelegate, WKNavigationDelegate {
    enum Failure: LocalizedError {
        case pageNotLoaded(String)
        case badAudio

        var errorDescription: String? {
            switch self {
            case .pageNotLoaded(let reason): "Не загрузилась страница записи: \(reason)"
            case .badAudio: "Запись пришла пустой."
            }
        }
    }

    let webView: WKWebView
    private var loaded = false
    private var loadError: Error?
    private var waiters: [CheckedContinuation<Void, Error>] = []

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: configuration)
        super.init()
        webView.isUserInteractionEnabled = false
        webView.alpha = 0.01
        webView.uiDelegate = self
        webView.navigationDelegate = self
        // getUserMedia() needs a secure context, which an https base URL gives the page.
        webView.loadHTMLString(Self.page, baseURL: URL(string: "https://transcribator.local/"))
    }

    /// Returns the MediaRecorder MIME type.
    func start() async throws -> String {
        try await waitUntilLoaded()
        let type = try await webView.callAsyncJavaScript("return await startRecording()", contentWorld: .page)
        return type as? String ?? ""
    }

    func stop() async throws -> Data {
        let base64 = try await webView.callAsyncJavaScript("return await stopRecording()", contentWorld: .page)
        guard let base64 = base64 as? String, let data = Data(base64Encoded: base64), !data.isEmpty else { throw Failure.badAudio }
        return data
    }

    func cancel() {
        guard loaded else { return }
        webView.evaluateJavaScript("cancelRecording()")
    }

    /// Input level, 0…1.
    func level() async -> Double {
        guard loaded else { return 0 }
        return (try? await webView.evaluateJavaScript("level()") as? Double) ?? 0
    }

    private func waitUntilLoaded() async throws {
        if loaded { return }
        if let loadError { throw Failure.pageNotLoaded(loadError.localizedDescription) }
        try await withCheckedThrowingContinuation { waiters.append($0) }
    }

    private func finishLoading(_ error: Error?) {
        loaded = error == nil
        loadError = error
        let waiters = waiters
        self.waiters = []
        for waiter in waiters {
            if let error { waiter.resume(throwing: Failure.pageNotLoaded(error.localizedDescription)) } else { waiter.resume() }
        }
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finishLoading(nil)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finishLoading(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finishLoading(error)
    }

    // MARK: WKUIDelegate

    /// Skips WebKit's own prompt; the system microphone permission still applies.
    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
    ) {
        decisionHandler(type == .microphone ? .grant : .deny)
    }

    private static let page = """
    <!doctype html>
    <meta charset="utf-8">
    <script>
    let stream = null, recorder = null, chunks = [], analyser = null, context = null;

    async function startRecording() {
      cancelRecording();
      if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
        throw new Error('getUserMedia недоступен, isSecureContext=' + window.isSecureContext);
      }
      stream = await navigator.mediaDevices.getUserMedia({ audio: { echoCancellation: false, noiseSuppression: true, autoGainControl: true } });
      chunks = [];
      const options = MediaRecorder.isTypeSupported('audio/mp4') ? { mimeType: 'audio/mp4', audioBitsPerSecond: 64000 } : {};
      recorder = new MediaRecorder(stream, options);
      recorder.ondataavailable = e => { if (e.data.size) chunks.push(e.data); };
      recorder.start(1000);
      try {
        // WebKit runs only nodes that reach the destination, so the analyser feeds a muted gain node.
        context = new AudioContext();
        analyser = context.createAnalyser();
        analyser.fftSize = 1024;
        const mute = context.createGain();
        mute.gain.value = 0;
        context.createMediaStreamSource(stream).connect(analyser);
        analyser.connect(mute);
        mute.connect(context.destination);
        await context.resume();
      } catch (e) { analyser = null; }
      return recorder.mimeType;
    }

    function stopRecording() {
      return new Promise((resolve, reject) => {
        if (!recorder || recorder.state === 'inactive') return reject(new Error('Запись не идёт'));
        const type = recorder.mimeType;
        recorder.onstop = () => {
          const blob = new Blob(chunks, { type });
          release();
          const reader = new FileReader();
          reader.onload = () => resolve(String(reader.result).split(',')[1] || '');
          reader.onerror = () => reject(reader.error);
          reader.readAsDataURL(blob);
        };
        recorder.stop();
      });
    }

    function cancelRecording() {
      if (recorder && recorder.state !== 'inactive') { recorder.onstop = null; recorder.stop(); }
      release();
      chunks = [];
    }

    function release() {
      if (stream) stream.getTracks().forEach(t => t.stop());
      if (context) context.close();
      stream = null; recorder = null; analyser = null; context = null;
    }

    function level() {
      if (!analyser) return 0;
      if (context.state !== 'running') context.resume();
      const data = new Float32Array(analyser.fftSize);
      analyser.getFloatTimeDomainData(data);
      let sum = 0;
      for (const x of data) sum += x * x;
      const db = 20 * Math.log10(Math.sqrt(sum / data.length) || 1e-6);
      return Math.min(Math.max((db + 60) / 45, 0), 1);
    }
    </script>
    """
}
