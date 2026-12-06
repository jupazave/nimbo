import Foundation

struct CommandResult {
    let status: Int32
    let stdout: String
    let stderr: String
    let timedOut: Bool

    var ok: Bool { status == 0 && !timedOut }

    /// First meaningful line of stderr (gcloud prefixes errors with "ERROR: (...)").
    var errorSummary: String {
        let lines = stderr.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let line = lines.first(where: { $0.hasPrefix("ERROR") || $0.contains("[ERROR]") || $0.hasPrefix("An error occurred") || $0.hasPrefix("Unable to") || $0.contains("Error:") }) ?? lines.first(where: { !$0.isEmpty }) ?? "Error desconocido"
        // Strip "ERROR: (gcloud.auth.print-access-token) " (gcloud) or "aws: [ERROR]: " (aws).
        if line.hasPrefix("ERROR: ("), let range = line.range(of: ") ") {
            return String(line[range.upperBound...])
        }
        if let range = line.range(of: "[ERROR]: ") ?? line.range(of: "Error: ") {
            return String(line[range.upperBound...])
        }
        return line
    }
}

/// Runs a CLI (gcloud, aws) through a login shell so it gets the same PATH you have in Terminal,
/// with the usual install locations added in case the GUI environment lacks them.
final class CLIProcess: @unchecked Sendable {
    private let process = Process()
    private let tool: String
    private let args: [String]
    private let interactive: Bool
    /// Text written to the CLI's stdin (e.g. the Enter `heroku login` waits for). nil = /dev/null.
    private let input: String?

    init(_ tool: String, _ args: [String], interactive: Bool = false, input: String? = nil) {
        self.tool = tool
        self.args = args
        self.interactive = interactive
        self.input = input
    }

    static func run(_ tool: String, _ args: [String], timeout: TimeInterval = 45) async -> CommandResult {
        await CLIProcess(tool, args).run(timeout: timeout)
    }

    func cancel() {
        if process.isRunning { process.terminate() }
    }

    func run(timeout: TimeInterval?) async -> CommandResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: self.runBlocking(timeout: timeout))
            }
        }
    }

    private func runBlocking(timeout: TimeInterval?) -> CommandResult {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let extraPaths = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/google-cloud-sdk/bin",
            "/opt/homebrew/share/google-cloud-sdk/bin",
            "/usr/local/share/google-cloud-sdk/bin",
        ].joined(separator: ":")

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = extraPaths + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        env["AWS_PAGER"] = ""
        if !interactive {
            env["CLOUDSDK_CORE_DISABLE_PROMPTS"] = "1"
        }

        let command = "exec \(tool) " + args.map(Self.shellQuote).joined(separator: " ")
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", command]
        process.environment = env
        let inPipe: Pipe? = input == nil ? nil : Pipe()
        process.standardInput = inPipe ?? FileHandle.nullDevice

        let outPipe = Pipe(), errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            return CommandResult(status: -1, stdout: "", stderr: "No se pudo ejecutar zsh: \(error.localizedDescription)", timedOut: false)
        }
        if let inPipe, let input {
            inPipe.fileHandleForWriting.write(Data(input.utf8))
            try? inPipe.fileHandleForWriting.close()
        }

        var timedOut = false
        var timer: DispatchWorkItem?
        if let timeout {
            let item = DispatchWorkItem { [process] in
                if process.isRunning {
                    timedOut = true
                    process.terminate()
                }
            }
            timer = item
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: item)
        }

        // Read both pipes concurrently so a full buffer on one never blocks the other.
        var outData = Data(), errData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.wait()
        process.waitUntilExit()
        timer?.cancel()

        return CommandResult(
            status: process.terminationStatus,
            stdout: String(decoding: outData, as: UTF8.self),
            stderr: String(decoding: errData, as: UTF8.self),
            timedOut: timedOut
        )
    }

    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
