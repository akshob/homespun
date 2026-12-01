// SPDX-License-Identifier: Apache-2.0
import XCTest

private let duoHostActionTimeout: TimeInterval = 480

@MainActor @discardableResult
func requestDuoHostAction(_ action: String, requestFile: String, timeout: TimeInterval = duoHostActionTimeout,
                          recovering: Bool = false,
                          file: StaticString = #filePath, line: UInt = #line) -> Bool {
    let token = UUID().uuidString
    let reply = requestFile + "." + token + ".result"
    let cancel = requestFile + "." + token + ".cancel"
    let files = FileManager.default
    var submitted = false
    func abandon() {
        guard submitted else { return }
        try? "".write(toFile: cancel, atomically: true, encoding: .utf8)
        if let queued = try? String(contentsOfFile: requestFile, encoding: .utf8),
           queued.hasPrefix(token + "\n") {
            let abandoned = cancel + "-request"
            try? files.moveItem(atPath: requestFile, toPath: abandoned)
            try? files.removeItem(atPath: abandoned)
        }
        try? files.removeItem(atPath: reply)
    }
    do {
        let idleDeadline = ProcessInfo.processInfo.systemUptime + timeout
        while files.fileExists(atPath: requestFile) || files.fileExists(atPath: requestFile + ".inflight") {
            guard ProcessInfo.processInfo.systemUptime < idleDeadline else {
                XCTFail("The previous simulator action didn't finish on the host.", file: file, line: line)
                return false
            }
            usleep(250_000)
        }
        try (token + "\n" + action).write(toFile: requestFile, atomically: true, encoding: .utf8)
        submitted = true
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !FileManager.default.fileExists(atPath: reply), ProcessInfo.processInfo.systemUptime < deadline {
            usleep(250_000)
        }
        guard FileManager.default.fileExists(atPath: reply) else {
            abandon()
            XCTFail("The host didn't complete simulator action \(action).", file: file, line: line)
            return false
        }
        let outcome = try String(contentsOfFile: reply, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        try FileManager.default.removeItem(atPath: reply)
        if outcome == "stuck" {
            if !recovering {
                XCUIApplication().terminate()
                let recovered = XCTContext.runActivity(named: "Duo app-off recovery: \(action)") { _ in
                    requestDuoHostAction("recover " + action, requestFile: requestFile, timeout: timeout,
                                         recovering: true, file: file, line: line)
                }
                XCTFail("Duo simulator stuck: \(action); recovered=\(recovered)", file: file, line: line)
            }
            return false
        }
        guard outcome == "ok" else {
            XCTFail("Simulator action \(action) failed on the host; see the poses log.", file: file, line: line)
            return false
        }
        return true
    } catch {
        abandon()
        XCTFail("Simulator action \(action) could not be exchanged: \(error.localizedDescription)", file: file, line: line)
        return false
    }
}
