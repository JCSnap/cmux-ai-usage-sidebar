import Foundation

/// Runs a command and returns its standard output.
public enum CommandOutput {
    /// The output of `argv`, or nil when it cannot start, exits non-zero, or
    /// runs past `timeout`. Standard input and standard error are discarded.
    public static func run(_ argv: [String], timeout: TimeInterval = 30) async -> String? {
        guard let executable = argv.first else { return nil }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = Array(argv.dropFirst())
                let output = Pipe()
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                process.standardInput = FileHandle.nullDevice
                do { try process.run() } catch {
                    continuation.resume(returning: nil)
                    return
                }
                let stop = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: stop)
                // Read to the end before waiting, so a large output cannot fill the pipe and stall.
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                stop.cancel()
                let ok = process.terminationStatus == 0 && process.terminationReason == .exit
                continuation.resume(returning: ok ? String(decoding: data, as: UTF8.self) : nil)
            }
        }
    }
}

/// What a finished command reported.
struct CommandResult: Sendable {
    var status: Int32
    var stdout: Data
    var stderr: String
    /// The command ran past its timeout and was stopped.
    var timedOut = false
}

extension CommandOutput {
    /// Runs `argv` with `input` on standard input and keeps both outputs and
    /// the exit status, so a caller can tell why it failed.
    static func result(_ argv: [String], input: Data, timeout: TimeInterval) async -> CommandResult {
        guard let executable = argv.first else {
            return CommandResult(status: -1, stdout: Data(), stderr: "no command")
        }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = Array(argv.dropFirst())
                let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
                process.standardInput = stdin
                process.standardOutput = stdout
                process.standardError = stderr
                do { try process.run() } catch {
                    continuation.resume(returning: CommandResult(
                        status: -1, stdout: Data(), stderr: "cannot start \(executable)"))
                    return
                }
                let timedOut = TimeoutFlag()
                let stop = DispatchWorkItem {
                    if process.isRunning { timedOut.set(); process.terminate() }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: stop)
                // Drain standard error in parallel, so neither pipe can fill and stall.
                let errorData = DataBox()
                let errorRead = DispatchGroup()
                errorRead.enter()
                DispatchQueue.global().async {
                    errorData.data = stderr.fileHandleForReading.readDataToEndOfFile()
                    errorRead.leave()
                }
                try? stdin.fileHandleForWriting.write(contentsOf: input)
                try? stdin.fileHandleForWriting.close()
                let outputData = stdout.fileHandleForReading.readDataToEndOfFile()
                errorRead.wait()
                process.waitUntilExit()
                stop.cancel()
                continuation.resume(returning: CommandResult(
                    status: process.terminationStatus, stdout: outputData,
                    stderr: String(decoding: errorData.data, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                    timedOut: timedOut.isSet))
            }
        }
    }
}

/// Written by one reader thread before `DispatchGroup.leave`, read after `wait`.
private final class DataBox: @unchecked Sendable {
    var data = Data()
}

private final class TimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}
