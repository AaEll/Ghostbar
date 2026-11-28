import WebKit

// Which page functions receive a stream: the chat log, or the listen-mode answer card.
enum StreamSink {
    case chat, listen
    var appendFn: String { self == .chat ? "appendToken" : "listenToken" }
    var endFn: String    { self == .chat ? "endStream"   : "listenEnd" }
}

class StreamDelegate: NSObject, URLSessionDataDelegate {
    let webView: WKWebView
    let parser:  StreamParser
    let sink:    StreamSink
    var buffer = Data()
    var httpError: String? = nil

    init(webView: WKWebView, parser: StreamParser, sink: StreamSink = .chat) {
        self.webView = webView; self.parser = parser; self.sink = sink
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 {
            httpError = "HTTP \(http.statusCode)"
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        buffer.append(data)
        if httpError != nil { return }
        // Split on newline bytes before decoding, so a multi-byte UTF-8 character
        // split across chunks stays in the buffer instead of failing the decode.
        guard let lastNewline = buffer.lastIndex(of: 0x0A) else { return }
        let complete = buffer[buffer.startIndex..<lastNewline]
        let lines = (String(data: complete, encoding: .utf8) ?? "").components(separatedBy: "\n")
        buffer = Data(buffer[buffer.index(after: lastNewline)...])
        for line in lines {
            guard !line.isEmpty else { continue }
            if let token = parser.token(from: line) {
                DispatchQueue.main.async {
                    self.webView.evaluateJavaScript("\(self.sink.appendFn)(\(jsLiteral(token)))", completionHandler: nil)
                }
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        var isError = error != nil
        var msg: String? = nil
        if let e = httpError {
            isError = true
            let body = String(data: buffer, encoding: .utf8) ?? ""
            let detail = body.prefix(200).trimmingCharacters(in: .whitespacesAndNewlines)
            msg = detail.isEmpty ? e : "\(e): \(detail)"
        }
        DispatchQueue.main.async {
            if let m = msg {
                self.webView.evaluateJavaScript("\(self.sink.appendFn)(\(jsLiteral(m)))", completionHandler: nil)
            }
            self.webView.evaluateJavaScript("\(self.sink.endFn)(\(isError))", completionHandler: nil)
        }
    }
}
