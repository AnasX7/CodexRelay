#if os(macOS)
import Foundation

enum RelayWorker {
    static func run(executable: String, arguments: [String]) throws -> Int32 {
        let server = Process()
        server.executableURL = URL(fileURLWithPath: executable)
        server.arguments = arguments
        server.standardInput = FileHandle.nullDevice
        try server.run()

        // The app is the pipe’s only writer. macOS closes it even if the app crashes.
        DispatchQueue.global(qos: .utility).async {
            _ = try? FileHandle.standardInput.read(upToCount: 1)
            if server.isRunning { server.terminate() }
        }
        server.waitUntilExit()
        return server.terminationStatus
    }
}
#endif
