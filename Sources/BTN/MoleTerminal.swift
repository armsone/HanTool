import AppKit
import Combine
import Foundation
import SwiftUI
import WebKit

/// Mole CLI 작업을 HanTool 내부 WKWebView + xterm.js + PTY(/usr/bin/script)로 실행하는 세션 컨트롤러.
@MainActor
final class MoleTerminalSession: NSObject, ObservableObject, Identifiable {
    let id = UUID()
    @Published private(set) var isRunning = false
    @Published private(set) var exitCode: Int32?
    @Published private(set) var errorMessage: String?

    let title: String
    let commandSummary: String
    let argumentSequence: [[String]]
    let requiresCleanup: Bool
    let usesPairedCareRunner: Bool
    private let canStartStep: (@MainActor () -> Bool)?

    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private weak var webView: WKWebView?
    private var pendingOutputBase64: [String] = []
    private var isTerminalReady = false
    private var shouldStartWhenReady = false
    private var currentStepIndex = 0
    private var isTerminated = false

    init(
        title: String,
        commandSummary: String,
        fixedArguments: [String],
        requiresCleanup: Bool = false,
        canStartStep: (@MainActor () -> Bool)? = nil
    ) {
        self.title = title
        self.commandSummary = commandSummary
        self.argumentSequence = [fixedArguments]
        self.requiresCleanup = requiresCleanup
        self.usesPairedCareRunner = false
        self.canStartStep = canStartStep
        super.init()
    }

    init(
        title: String,
        commandSummary: String,
        argumentSequence: [[String]],
        requiresCleanup: Bool = false,
        usesPairedCareRunner: Bool = false,
        canStartStep: (@MainActor () -> Bool)? = nil
    ) {
        self.title = title
        self.commandSummary = commandSummary
        self.argumentSequence = argumentSequence.isEmpty ? [[]] : argumentSequence
        self.requiresCleanup = requiresCleanup
        self.usesPairedCareRunner = usesPairedCareRunner
        self.canStartStep = canStartStep
        super.init()
    }

    func attach(webView: WKWebView) {
        self.webView = webView
    }

    func setError(_ message: String) {
        errorMessage = message
    }

    func markTerminalReady() {
        isTerminalReady = true
        flushPendingOutput()
        startIfReadyAndRequested()
    }

    func requestStart() {
        shouldStartWhenReady = true
        startIfReadyAndRequested()
    }

    private func startIfReadyAndRequested() {
        guard isTerminalReady, shouldStartWhenReady else { return }
        start()
    }

    func start() {
        guard !isRunning, process == nil else { return }
        isTerminated = false
        currentStepIndex = 0
        errorMessage = nil
        exitCode = nil
        startCurrentStep()
    }

    private func startCurrentStep() {
        guard !isTerminated, process == nil else { return }
        if let canStartStep, !canStartStep() {
            isRunning = false
            errorMessage = "실행 조건이 충족되지 않아 작업을 시작하지 않았습니다."
            return
        }
        guard currentStepIndex < argumentSequence.count else {
            isRunning = false
            return
        }
        guard let moleURL = Bundle.main.resourceURL?.appendingPathComponent("Mole/mole"),
              FileManager.default.fileExists(atPath: moleURL.path) else {
            isRunning = false
            errorMessage = "번들된 Mole 실행 파일을 찾을 수 없습니다."
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        if usesPairedCareRunner {
            guard let pairURL = Bundle.main.resourceURL?.appendingPathComponent("Mole/bin/hantool-care-pair.sh"),
                  FileManager.default.fileExists(atPath: pairURL.path) else {
                isRunning = false
                errorMessage = "번들된 통합 정리 실행기를 찾을 수 없습니다."
                return
            }
            proc.arguments = ["-q", "/dev/null", "/bin/bash", pairURL.path]
        } else {
            let stepArgs = argumentSequence[currentStepIndex]
            proc.arguments = ["-q", "/dev/null", "/bin/bash", moleURL.path] + stepArgs
        }

        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        proc.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = outPipe

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            let b64 = data.base64EncodedString()
            Task { @MainActor [weak self] in
                self?.enqueueOutputBase64(b64)
            }
        }

        proc.terminationHandler = { [weak self] finishedProc in
            outPipe.fileHandleForReading.readabilityHandler = nil
            let remainingData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let remainingB64 = remainingData.isEmpty ? nil : remainingData.base64EncodedString()
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let remainingB64 {
                    self.enqueueOutputBase64(remainingB64)
                }
                self.process = nil
                self.stdinPipe = nil
                self.stdoutPipe = nil
                let statusLine = "\r\n\u{001B}[90m[종료 코드: \(finishedProc.terminationStatus)]\u{001B}[0m\r\n"
                if let data = statusLine.data(using: .utf8) {
                    self.enqueueOutputBase64(data.base64EncodedString())
                }
                let nextIndex = self.currentStepIndex + 1
                if !self.isTerminated,
                   !self.usesPairedCareRunner,
                   finishedProc.terminationStatus == 0,
                   nextIndex < self.argumentSequence.count {
                    self.currentStepIndex = nextIndex
                    let nextArgs = self.argumentSequence[nextIndex].joined(separator: " ")
                    let nextLine = "\r\n\u{001B}[90m[다음 단계 시작: \(nextArgs)]\u{001B}[0m\r\n"
                    if let data = nextLine.data(using: .utf8) {
                        self.enqueueOutputBase64(data.base64EncodedString())
                    }
                    self.startCurrentStep()
                } else {
                    self.isRunning = false
                    self.exitCode = finishedProc.terminationStatus
                }
            }
        }

        do {
            try proc.run()
            self.process = proc
            self.stdinPipe = inPipe
            self.stdoutPipe = outPipe
            self.isRunning = true
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            self.errorMessage = "작업 실행 실패: \(error.localizedDescription)"
        }
    }

    /// 실행 중인 프로그램으로만 입력을 전달한다. 종료 후에는 임의 셸 입력을 받지 않는다.
    func sendInput(_ text: String) {
        guard isRunning, let handle = stdinPipe?.fileHandleForWriting else { return }
        guard let data = text.data(using: .utf8), !data.isEmpty else { return }
        try? handle.write(contentsOf: data)
    }

    func terminate() {
        isTerminated = true
        shouldStartWhenReady = false
        stdoutPipe?.fileHandleForReading.readabilityHandler = nil
        if let proc = process, proc.isRunning {
            let pid = proc.processIdentifier
            if pid > 0 {
                _ = Darwin.kill(-pid, SIGTERM)
            }
            proc.terminate()
        }
        try? stdinPipe?.fileHandleForWriting.close()
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        isRunning = false
    }

    private func enqueueOutputBase64(_ base64: String) {
        if isTerminalReady, let webView {
            writeBase64(base64, to: webView)
        } else {
            pendingOutputBase64.append(base64)
        }
    }

    private func flushPendingOutput() {
        guard isTerminalReady, let webView, !pendingOutputBase64.isEmpty else { return }
        let items = pendingOutputBase64
        pendingOutputBase64.removeAll()
        for b64 in items {
            writeBase64(b64, to: webView)
        }
    }

    private func writeBase64(_ base64: String, to webView: WKWebView) {
        // base64 문자열은 [A-Za-z0-9+/=]만 포함하므로 문자열 결합 인젝션 위험이 없다.
        webView.evaluateJavaScript("window.hanToolWriteBase64('\(base64)');", completionHandler: nil)
    }
}

private struct MoleXtermWebView: NSViewRepresentable {
    @ObservedObject var session: MoleTerminalSession

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()

        let contentController = WKUserContentController()
        contentController.add(context.coordinator, name: "hanToolTerm")
        config.userContentController = contentController

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        context.coordinator.webView = webView
        session.attach(webView: webView)

        loadLocalXterm(into: webView, coordinator: context.coordinator)
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    private func loadLocalXterm(into webView: WKWebView, coordinator: Coordinator) {
        guard let xtermDir = Bundle.main.resourceURL?.appendingPathComponent("Xterm", isDirectory: true),
              let cssText = try? String(contentsOf: xtermDir.appendingPathComponent("xterm.css"), encoding: .utf8),
              let jsText = try? String(contentsOf: xtermDir.appendingPathComponent("xterm.js"), encoding: .utf8) else {
            session.setError("번들된 터미널 리소스(xterm)를 불러올 수 없습니다.")
            return
        }

        let html = """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; font-src data:;">
        <style>
        \(cssText)
        </style>
        <style>
          html, body, #terminal { margin: 0; padding: 0; width: 100%; height: 100%; background: #111318; overflow: hidden; }
        </style>
        </head>
        <body>
        <div id="terminal"></div>
        <script>
        \(jsText)
        </script>
        <script>
          (function() {
            const term = new Terminal({
              cursorBlink: true,
              fontSize: 13,
              fontFamily: 'Menlo, Monaco, "SF Mono", monospace',
              theme: { background: '#111318', foreground: '#e5e7eb' }
            });
            term.open(document.getElementById('terminal'));
            term.focus();

            term.onData(function(data) {
              if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.hanToolTerm) {
                window.webkit.messageHandlers.hanToolTerm.postMessage({ type: 'input', data: data });
              }
            });

            window.hanToolWriteBase64 = function(b64) {
              const bin = atob(b64);
              const bytes = new Uint8Array(bin.length);
              for (let i = 0; i < bin.length; i++) {
                bytes[i] = bin.charCodeAt(i);
              }
              term.write(bytes);
            };

            if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.hanToolTerm) {
              window.webkit.messageHandlers.hanToolTerm.postMessage({ type: 'ready' });
            }
          })();
        </script>
        </body>
        </html>
        """
        webView.loadHTMLString(html, baseURL: nil)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let session: MoleTerminalSession
        weak var webView: WKWebView?

        init(session: MoleTerminalSession) {
            self.session = session
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if let url = navigationAction.request.url,
               url.absoluteString == "about:blank",
               navigationAction.navigationType == .other {
                decisionHandler(.allow)
                return
            }
            decisionHandler(.cancel)
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.webView === webView, message.frameInfo.isMainFrame else { return }
            guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
            if type == "ready" {
                Task { @MainActor in
                    session.markTerminalReady()
                }
            } else if type == "input", let data = body["data"] as? String {
                Task { @MainActor in
                    session.sendInput(data)
                }
            }
        }
    }
}

/// HanTool 내부 통합 터미널 시트.
struct MoleTerminalSheet: View {
    @ObservedObject var session: MoleTerminalSession
    let isAllowed: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.title)
                        .font(.headline)
                    Text(session.commandSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if session.isRunning {
                    Button("중단") {
                        session.terminate()
                    }
                    .buttonStyle(.bordered)
                }
                Button("닫기") {
                    session.terminate()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(12)

            Divider()

            if let error = session.errorMessage {
                Text(error)
                    .foregroundStyle(.red)
                    .padding()
                Spacer()
            } else {
                MoleXtermWebView(session: session)
                    .frame(minWidth: 720, minHeight: 460)
            }
        }
        .onAppear {
            if isAllowed {
                session.requestStart()
            } else {
                session.terminate()
            }
        }
        .onChange(of: isAllowed) { _, allowed in
            if !allowed {
                session.terminate()
            }
        }
        .onDisappear {
            session.terminate()
        }
    }
}
