#if os(macOS)
import Darwin
import Foundation

enum RelayWorker {
    static func forceStop(_ process: Process) {
        if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
    }

    static func run(executable: String, arguments: [String]) throws -> Int32 {
        let server = Process()
        server.executableURL = URL(fileURLWithPath: executable)
        server.arguments = arguments
        server.standardInput = FileHandle.nullDevice
        try server.run()

        // The app is the pipe’s only writer. macOS closes it even if the app crashes.
        DispatchQueue.global(qos: .utility).async {
            _ = try? FileHandle.standardInput.read(upToCount: 1)
            guard server.isRunning else { return }
            server.terminate()
            let deadline = ContinuousClock.now + .seconds(2)
            while server.isRunning && ContinuousClock.now < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            forceStop(server)
        }
        server.waitUntilExit()
        return server.terminationStatus
    }
}
#endif
