import Foundation

/// tinyasr streaming API 사건(JSON 한 줄)을 누적해 지금까지의 미리보기 문장을 만든다.
/// commit 은 뒤에 붙이고, partial 은 직전 partial 을 바꾼다. 최종 입력에는 쓰지 않는다.
struct TinyASRLiveTranscript {
    private var committed = ""
    private var partial = ""

    var text: String { committed + (committed.isEmpty || partial.isEmpty ? "" : " ") + partial }

    private static func join(_ words: Any?, onto start: String) -> String {
        var result = start
        for case let word as [String: Any] in words as? [Any] ?? [] {
            guard let piece = word["text"] as? String, !piece.isEmpty else { continue }
            if !result.isEmpty, word["join"] as? Bool != true { result += " " }
            result += piece
        }
        return result
    }

    /// 완성된 한 줄(UTF-8 전체)만 받는다. 읽을 수 없는 줄은 무시한다.
    mutating func apply(line: Data) {
        guard let events = try? JSONSerialization.jsonObject(with: line) as? [[String: Any]] else { return }
        for event in events {
            switch event["type"] as? String {
            case "commit":
                committed = Self.join(event["words"], onto: committed)
                partial = ""
            case "replace":
                committed = Self.join(event["words"], onto: "")
                partial = ""
            case "partial":
                partial = Self.join(event["tail"], onto: Self.join(event["open"], onto: ""))
            default: break
            }
        }
    }
}

/// 녹음기가 쓰고 있는 16kHz mono 16-bit WAV를 따라 읽어 tinyasr-cli --stream 에 공급한다.
/// 녹음 경로(AVAudioRecorder)와 마이크 콜백은 건드리지 않고, 파일 읽기·파이프 쓰기·결과 해석은 모두 별도 큐에서 한다.
/// 녹음 한 건마다 하나씩 만들며 stop() 뒤에는 어떤 결과도 전달하지 않는다. 실패해도 최종 변환에는 영향이 없다.
final class TinyASRLivePreview: @unchecked Sendable {
    private let wav: URL
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let feedQueue = DispatchQueue(label: "com.hantool.tinyasr.feed", qos: .userInitiated)
    private let lock = NSLock()
    private var stopped = false
    // feedQueue 전용
    private var timer: DispatchSourceTimer?
    private var reader: FileHandle?
    private var headerDone = false

    var processIsRunning: Bool { process.isRunning }

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    init(helper: URL, model: URL, vad: URL, wav: URL, threads: Int) {
        self.wav = wav
        process.executableURL = helper
        process.arguments = ["--stream", "-m", model.path, "-v", vad.path, "-l", "ko", "-t", String(threads)]
        process.environment = ["PATH": "/usr/bin:/bin", "LANG": "ko_KR.UTF-8"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
    }

    /// onText 는 백그라운드 스레드에서 불린다. 도우미를 실행하지 못하면 false.
    func start(onText: @escaping @Sendable (String) -> Void) -> Bool {
        do { try process.run() } catch { return false }
        // 도우미가 먼저 끝나도 SIGPIPE 로 앱이 죽지 않게 한다.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        let handle = output.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var buffer = Data()
            var transcript = TinyASRLiveTranscript()
            var last = ""
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                // 글자 중간에서 끊길 수 있으므로 줄이 완성된 뒤에만 해석한다.
                while let newline = buffer.firstIndex(of: 0x0A) {
                    transcript.apply(line: buffer.subdata(in: buffer.startIndex..<newline))
                    buffer.removeSubrange(buffer.startIndex...newline)
                }
                if buffer.count > 4_000_000 { break }
                let text = transcript.text
                if text != last, !isStopped { last = text; onText(text) }
            }
            process.waitUntilExit()
        }

        feedQueue.async { [self] in
            guard !isStopped else { return }
            let t = DispatchSource.makeTimerSource(queue: feedQueue)
            t.schedule(deadline: .now(), repeating: .milliseconds(100))
            t.setEventHandler { [weak self] in self?.feed() }
            timer = t
            t.resume()
        }
        return true
    }

    /// data 조각의 시작을 찾는다. 녹음 중에는 조각 크기가 아직 비어 있으므로 크기를 믿지 않는다.
    private func seekToSamples(_ file: FileHandle) -> Bool {
        guard (try? file.seek(toOffset: 0)) != nil, let head = try? file.read(upToCount: 65_536), head.count >= 12 else { return false }
        let b = [UInt8](head)
        var at = 12
        while at + 8 <= b.count {
            let size = Int(b[at + 4]) | Int(b[at + 5]) << 8 | Int(b[at + 6]) << 16 | Int(b[at + 7]) << 24
            if b[at] == 0x64, b[at + 1] == 0x61, b[at + 2] == 0x74, b[at + 3] == 0x61 { // "data"
                return (try? file.seek(toOffset: UInt64(at + 8))) != nil
            }
            at += 8 + size + (size & 1)
        }
        return false
    }

    private func feed() {
        if isStopped { return }
        if reader == nil { reader = try? FileHandle(forReadingFrom: wav) }
        guard let reader else { return }
        if !headerDone {
            headerDone = seekToSamples(reader)
            if !headerDone { return }
        }
        // 밀려 있으면 있는 만큼 이어서 보낸다. 쓰기가 막혀도 이 큐만 기다리며, stop() 이 도우미를 끝내면 풀린다.
        while !isStopped, let data = try? reader.read(upToCount: 32_768), !data.isEmpty {
            let fd = input.fileHandleForWriting.fileDescriptor
            let sent = data.withUnsafeBytes { raw -> Bool in
                var offset = 0
                while offset < raw.count {
                    let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                    if n > 0 { offset += n } else if n < 0 && errno == EINTR { continue } else { return false }
                }
                return true
            }
            if !sent { finishFeeding(); return }
        }
    }

    private func finishFeeding() {
        timer?.cancel(); timer = nil
        try? reader?.close(); reader = nil
        try? input.fileHandleForWriting.close()
    }

    func stop() {
        lock.lock()
        let already = stopped
        stopped = true
        lock.unlock()
        if already { return }
        if process.isRunning { process.terminate() }
        feedQueue.async { [self] in finishFeeding() }
    }
}
