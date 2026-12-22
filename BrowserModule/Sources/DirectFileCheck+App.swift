import Foundation
import Darwin

extension AppModel {
    /// Runs the local check of one direct download's file through the common engine launcher (own process group, swept
    /// and drained like every other helper). `completion` is called exactly once on the main actor.
    @MainActor
    func startDirectFileCheck(path: String, workDirectory: String, jobId: String, expectation: DirectFileExpectation? = nil,
                              completion: @escaping @MainActor (DirectFileVerdict) -> Void) -> () -> Void {
        guard let exe = TechniqueExecutorChain.executablePath(.hantool) else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { completion(.unavailable("검사 프로그램(htd-tech-hantool)을 찾을 수 없습니다.")) }
            }
            return {}
        }
        var tools: String?
        if let t = Bundle.main.resourceURL.map({ $0.appendingPathComponent("EngineRuntime/_internal/tools").path }),
           FileManager.default.fileExists(atPath: t) { tools = t }
        let generation = 1
        let args = DirectFileCheck.arguments(path: path, workDirectory: workDirectory, jobId: jobId, generation: generation, toolsDir: tools,
                                             expectation: expectation)
        var inspected: [String: Any]?
        let handle = EngineBridge.shared.launch(
            jobId: jobId, generation: generation, executable: exe, arguments: args,
            workingDirectory: workDirectory, timeout: 3600,
            onLine: { line in
                guard let data = line.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (json["jobID"] as? String) == jobId, (json["event"] as? String) == "inspected" else { return }
                let payload = json["payload"] as? [String: Any]
                DispatchQueue.main.async { MainActor.assumeIsolated { inspected = payload } }
            },
            onExit: { result in
                MainActor.assumeIsolated {
                    let clean = !result.cancelled && result.exitCode == 0 && result.readyHandshake && result.groupClean && result.pipesDrained
                    completion(DirectFileCheck.verdict(event: inspected, cleanExit: clean, cancelled: result.cancelled && !result.timedOut))
                }
            })
        return { handle.cancel() }
    }
}
