import WebKit
import AVFoundation

// The panel is non-activating, so a click while another app is frontmost should act
// on the first click instead of being spent on focusing the window.
private class FirstMouseWebView: WKWebView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

class WKWebViewWrapper: NSObject, WKScriptMessageHandler {
    let view: WKWebView
    let recorder = AudioRecorder()
    var isRecording = false
    var currentStreamSession: URLSession?
    var listenStreamSession: URLSession?
    private var listenSession: AnyObject?   // ListenSession (macOS 26+)
    var isListening: Bool { listenSession != nil }
    private var pageReady = false
    private var pendingJS: [String] = []
    var storedScreenshot: String? = nil

    init(frame: NSRect = .zero) {
        let config = WKWebViewConfiguration()
        let cc = WKUserContentController()
        config.userContentController = cc
        view = FirstMouseWebView(frame: frame, configuration: config)
        view.setValue(false, forKey: "drawsBackground")
        super.init()
        for name in ["sendMessage","loadModels","startRecording","stopRecording","stopStream","checkWhisper","closeWindow","captureScreen","clearScreenshot","initModel","openSettings","log","toggleListen"] {
            cc.add(self, name: name)
        }
        loadHTML()
        sendSavedModel()
    }

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "log" {
            Log.js.notice("\(String(describing: message.body), privacy: .public)")
            return
        }
        Log.bridge.notice("message \(message.name, privacy: .public) isRecording=\(self.isRecording)")
        switch message.name {
        case "sendMessage":
            guard let body = message.body as? [String: Any],
                  let messages = body["messages"] as? [[String: Any]],
                  let model = body["model"] as? String else { return }
            if body["sink"] as? String == "listen" {
                streamResponse(messages: messages, model: model, sink: .listen)
                return
            }
            let useScreenshot = (body["screenshot"] as? NSNumber)?.boolValue == true
            let img = useScreenshot ? storedScreenshot : nil
            streamResponse(messages: messages, model: model, image: img)
        case "captureScreen":
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self = self else { return }
                if let b64 = captureScreenBase64() {
                    DispatchQueue.main.async {
                        self.storedScreenshot = b64
                        self.view.evaluateJavaScript("onScreenshotCaptured()", completionHandler: nil)
                    }
                } else {
                    DispatchQueue.main.async { self.view.evaluateJavaScript("onScreenshotError()", completionHandler: nil) }
                }
            }
        case "clearScreenshot":
            storedScreenshot = nil
        case "initModel":
            pageReady = true
            pendingJS.forEach { view.evaluateJavaScript($0, completionHandler: nil) }
            pendingJS.removeAll()
            sendSavedModel()
            sendShortcut()
            sendCaptureShortcut()
            sendScreenshotPrompt()
        case "toggleListen": toggleListen()
        case "loadModels":   fetchModels()
        case "checkWhisper": checkWhisperInstall()
        case "startRecording":
            guard !isRecording else { Log.bridge.notice("startRecording ignored: already recording"); return }
            requestMicAndRecord()
        case "closeWindow":
            DispatchQueue.main.async { self.view.window?.orderOut(nil) }
        case "openSettings":
            DispatchQueue.main.async {
                (NSApp.delegate as? AppDelegate)?.configureBackend()
            }
        case "stopStream":
            currentStreamSession?.invalidateAndCancel()
            currentStreamSession = nil
            DispatchQueue.main.async { self.view.evaluateJavaScript("endStream()", completionHandler: nil) }
        case "stopRecording":
            guard isRecording else { Log.bridge.notice("stopRecording ignored: not recording"); return }
            isRecording = false
            recorder.onDone = { [weak self] url in
                Log.audio.notice("recorder done url=\(url?.path ?? "nil", privacy: .public)")
                guard let self = self, let url = url else {
                    DispatchQueue.main.async { self?.view.evaluateJavaScript("onTranscription(null)", completionHandler: nil) }
                    return
                }
                DispatchQueue.main.async { self.view.evaluateJavaScript("onTranscribing()", completionHandler: nil) }
                transcribe(audioURL: url) { [weak self] text in
                    Log.whisper.notice("transcription finished, \(text?.count ?? -1) chars")
                    DispatchQueue.main.async {
                        if let t = text {
                            self?.view.evaluateJavaScript("onTranscription(\(jsLiteral(t)))", completionHandler: nil)
                        } else {
                            self?.view.evaluateJavaScript("onTranscription(null)", completionHandler: nil)
                        }
                    }
                }
            }
            recorder.stop()
        default: break
        }
    }

    // MARK: - Listen mode

    private static let listenPrompt = """
    You are a live meeting assistant. You receive speech-recognized text of what other \
    participants just said (expect small recognition errors), plus earlier conversation for context.
    Decide whether the latest remark asks the listener a question or invites their input on a topic.
    If it does not, reply with exactly NONE and nothing else.
    If it does, reply with no preamble:
    - first line: the question or topic, in at most 8 words
    - then 2 or 3 bullet points starting with "- ", each under 12 words
    The listener glances at this mid-conversation, so make it clear and concise:
    - Lead with the direct answer; the first bullet alone should be usable.
    - Each bullet is one complete point the listener can say aloud, in plain spoken words.
    - Prefer concrete specifics (numbers, names, examples) over generalities.
    - No filler, hedging, caveats, or repeating the question.
    - No headings, bold, or other formatting beyond the bullets.
    - If the answer depends on facts you don't have, say what to clarify instead of guessing.
    """

    // Runs page JS now, or once the page has loaded (listen can start from the menu bar first).
    private func runJS(_ js: String) {
        if pageReady { view.evaluateJavaScript(js, completionHandler: nil) } else { pendingJS.append(js) }
    }

    func sendOverlayState(overlay: Bool, opacity: CGFloat) {
        runJS("setOverlayState(\(overlay),\(Int((opacity * 100).rounded())))")
    }

    func toggleListen() {
        guard #available(macOS 26.0, *) else {
            runJS("listenState('error', \(jsLiteral("Listen mode requires macOS 26 or later.")))")
            return
        }
        if let session = listenSession as? ListenSession {
            listenSession = nil
            listenStreamSession?.invalidateAndCancel()
            listenStreamSession = nil
            runJS("listenState('off')")
            Task { await session.stop() }
            return
        }
        let session = ListenSession()
        listenSession = session
        session.detector.onEvent = { [weak self] event in self?.handleListenEvent(event) }
        session.onError = { [weak self] msg in self?.failListen(msg) }
        runJS("listenState('starting')")
        Task { @MainActor in
            do {
                try await session.start()
                guard self.listenSession === session else { await session.stop(); return }
                self.runJS("listenState('listening')")
            } catch {
                self.failListen(error.localizedDescription)
            }
        }
    }

    private func failListen(_ msg: String) {
        guard listenSession != nil else { return }
        Log.listen.error("listen failed: \(msg, privacy: .public)")
        if #available(macOS 26.0, *), let session = listenSession as? ListenSession {
            Task { await session.stop() }
        }
        listenSession = nil
        runJS("listenState('error', \(jsLiteral(msg)))")
    }

    private func handleListenEvent(_ event: QuestionDetector.Event) {
        guard listenSession != nil else { return }   // late timer events after stopping
        switch event {
        case .cue, .cleared:
            break   // the overlay shows only answers, not live transcript or detection state
        case .ask(let ask):
            var system = Self.listenPrompt
            if let about = UserDefaults.standard.string(forKey: "systemPrompt"), !about.isEmpty {
                system += "\n\nAbout the listener:\n" + about
            }
            let user = "Earlier conversation:\n" + (ask.context.isEmpty ? "(none)" : ask.context)
                + "\n\nLatest remark:\n" + ask.question
            let payload: [String: Any] = [
                "messages": [["role": "system", "content": system], ["role": "user", "content": user]],
            ]
            let json = (try? JSONSerialization.data(withJSONObject: payload)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            runJS("listenAsk(\(json))")
        }
    }

    func requestMicAndRecord() {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        Log.audio.notice("mic authorization status=\(status.rawValue)")
        switch status {
        case .authorized: startRecording()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Log.audio.notice("mic access granted=\(granted)")
                if granted { DispatchQueue.main.async { self?.startRecording() } }
                else { DispatchQueue.main.async {
                    self?.view.evaluateJavaScript("onMicError('Microphone permission denied.')", completionHandler: nil)
                }}
            }
        default:
            view.evaluateJavaScript("onMicError('Microphone denied. Enable in System Settings > Privacy > Microphone.')", completionHandler: nil)
        }
    }

    func startRecording() {
        isRecording = true
        recorder.start()
        view.evaluateJavaScript("onRecordingStarted()", completionHandler: nil)
    }

    func checkWhisperInstall() {
        let hasBin   = findWhisperBin() != nil
        let hasModel = findWhisperModel() != nil
        view.evaluateJavaScript("onWhisperStatus(\(hasBin),\(hasModel))", completionHandler: nil)
    }

    func sendSavedModel() {
        if let saved = UserDefaults.standard.string(forKey: "selectedModel") {
            view.evaluateJavaScript("setSavedModel(\(jsLiteral(saved)))", completionHandler: nil)
        }
    }

    func sendShortcut() {
        view.evaluateJavaScript("setShortcut(\(RecordingShortcut.current.jsJSON))", completionHandler: nil)
    }

    func sendCaptureShortcut() {
        view.evaluateJavaScript("setCaptureShortcut(\(RecordingShortcut.capture.jsJSON))", completionHandler: nil)
    }

    func sendScreenshotPrompt() {
        let prompt = UserDefaults.standard.string(forKey: "screenshotPrompt") ?? ""
        if prompt.isEmpty {
            view.evaluateJavaScript("setScreenshotPrompt(null)", completionHandler: nil)
        } else {
            view.evaluateJavaScript("setScreenshotPrompt(\(jsLiteral(prompt)))", completionHandler: nil)
        }
    }

    func fetchModels() {
        let cfg = BackendConfig.current
        switch cfg.type {
        case .ollama:      fetchOllamaModels(cfg: cfg)
        case .openai:      fetchOpenAIModels(cfg: cfg)
        case .anthropic:   fetchAnthropicModels(cfg: cfg)
        case .openrouter:  fetchOpenAIModels(cfg: cfg)
        }
    }

    func fetchOllamaModels(cfg: BackendConfig) {
        guard let url = URL(string: "\(cfg.url)/api/tags") else { return }
        URLSession.shared.dataTask(with: url) { data, _, _ in
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let models = json["models"] as? [[String: Any]] else { return }
            let names = models.compactMap { $0["name"] as? String }
            DispatchQueue.main.async {
                self.view.evaluateJavaScript("receiveModels(\(jsonString(names)),'ollama')", completionHandler: nil)
            }
        }.resume()
    }

    func fetchAnthropicModels(cfg: BackendConfig) {
        let base = cfg.url.isEmpty ? "https://api.anthropic.com/v1" : cfg.url
        guard let url = URL(string: "\(base)/models") else { return }
        var req = URLRequest(url: url)
        req.setValue(cfg.apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        URLSession.shared.dataTask(with: req) { data, _, _ in
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let models = json["data"] as? [[String: Any]] else { return }
            let names = models.compactMap { $0["id"] as? String }.sorted()
            DispatchQueue.main.async {
                self.view.evaluateJavaScript("receiveModels(\(jsonString(names)),'openai')", completionHandler: nil)
            }
        }.resume()
    }

    func fetchOpenAIModels(cfg: BackendConfig) {
        guard let url = URL(string: "\(cfg.url)/models") else { return }
        var req = URLRequest(url: url)
        if !cfg.apiKey.isEmpty { req.setValue("Bearer \(cfg.apiKey)", forHTTPHeaderField: "Authorization") }
        URLSession.shared.dataTask(with: req) { data, _, _ in
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let models = json["data"] as? [[String: Any]] else { return }
            let names = models.compactMap { $0["id"] as? String }.sorted()
            DispatchQueue.main.async {
                self.view.evaluateJavaScript("receiveModels(\(jsonString(names)),'openai')", completionHandler: nil)
            }
        }.resume()
    }

    func streamResponse(messages: [[String: Any]], model: String, image: String? = nil, sink: StreamSink = .chat) {
        let cfg = BackendConfig.current
        var msgs = messages
        if sink == .chat, let sp = UserDefaults.standard.string(forKey: "systemPrompt"), !sp.isEmpty {
            msgs.insert(["role": "system", "content": sp], at: 0)
        }
        switch cfg.type {
        case .ollama:     streamOllama(messages: msgs, model: model, cfg: cfg, image: image, sink: sink)
        case .openai:     streamOpenAI(messages: msgs, model: model, cfg: cfg, image: image, sink: sink)
        case .anthropic:  streamAnthropic(messages: msgs, model: model, cfg: cfg, image: image, sink: sink)
        case .openrouter: streamOpenAI(messages: msgs, model: model, cfg: cfg, image: image, sink: sink)
        }
    }

    func streamOllama(messages: [[String: Any]], model: String, cfg: BackendConfig, image: String? = nil, sink: StreamSink = .chat) {
        guard let url = URL(string: "\(cfg.url)/api/chat") else { return }
        var msgs = messages
        if let img = image, !msgs.isEmpty {
            var last = msgs[msgs.count - 1]
            last["images"] = [img]
            msgs[msgs.count - 1] = last
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["model": model, "messages": msgs, "stream": true])
        startStream(req: req, parser: OllamaStreamParser(), sink: sink)
    }

    func streamOpenAI(messages: [[String: Any]], model: String, cfg: BackendConfig, image: String? = nil, sink: StreamSink = .chat) {
        guard let url = URL(string: "\(cfg.url)/chat/completions") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !cfg.apiKey.isEmpty { req.setValue("Bearer \(cfg.apiKey)", forHTTPHeaderField: "Authorization") }
        var msgs = messages
        if let img = image, !msgs.isEmpty {
            var last = msgs[msgs.count - 1]
            if let text = last["content"] as? String {
                last["content"] = [
                    ["type": "text", "text": text],
                    ["type": "image_url", "image_url": ["url": "data:image/png;base64,\(img)"]]
                ]
                msgs[msgs.count - 1] = last
            }
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["model": model, "stream": true, "messages": msgs])
        startStream(req: req, parser: OpenAIStreamParser(), sink: sink)
    }

    func streamAnthropic(messages: [[String: Any]], model: String, cfg: BackendConfig, image: String? = nil, sink: StreamSink = .chat) {
        let base = cfg.url.isEmpty ? "https://api.anthropic.com/v1" : cfg.url
        guard let url = URL(string: "\(base)/messages") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(cfg.apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

        var userMsgs = messages.filter { ($0["role"] as? String) != "system" }
        let systemText = messages.first(where: { ($0["role"] as? String) == "system" })?["content"] as? String

        if let img = image, !userMsgs.isEmpty {
            var last = userMsgs[userMsgs.count - 1]
            if let text = last["content"] as? String {
                last["content"] = [
                    ["type": "text", "text": text],
                    ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": img]]
                ]
                userMsgs[userMsgs.count - 1] = last
            }
        }

        var body: [String: Any] = ["model": model, "max_tokens": 8096, "stream": true, "messages": userMsgs]
        if let sys = systemText, !sys.isEmpty { body["system"] = sys }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        startStream(req: req, parser: AnthropicStreamParser(), sink: sink)
    }

    func startStream(req: URLRequest, parser: StreamParser, sink: StreamSink = .chat) {
        if sink == .listen {
            listenStreamSession?.invalidateAndCancel()
            let session = URLSession(configuration: .default,
                                     delegate: StreamDelegate(webView: view, parser: parser, sink: .listen),
                                     delegateQueue: nil)
            listenStreamSession = session
            session.dataTask(with: req).resume()
            return
        }
        currentStreamSession?.invalidateAndCancel()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30  // 30s of silence = hang, abort
        let delegate = StreamDelegate(webView: view, parser: parser)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        currentStreamSession = session
        session.dataTask(with: req).resume()
    }

    func loadHTML() { view.loadHTMLString(chatHTML(), baseURL: nil) }
}
