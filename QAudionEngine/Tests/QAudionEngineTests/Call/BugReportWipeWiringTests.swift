import XCTest

/// The bug reports that wait for the server are kept on disk (`BugReportDiskQueue`) and in the reporter's memory. A report of the
/// account that leaves must never be sent under the next one, so the wipe that every logout, remote wipe and account deletion runs
/// (`LocalCryptoWipe.wipeAll()`) deletes both. `BugReporter` and `LocalCryptoWipe` live in the app target, which these tests cannot
/// link, so they are SOURCE INVARIANTS like `AccountWipeRuntimeResetWiringTests`: comments are stripped and whitespace collapsed,
/// so only code counts, and a file or declaration that is not found fails the test.
final class BugReportWipeWiringTests: XCTestCase {

    private struct SourceProblem: Error {
        let what: String
    }

    private func repoRoot(file: StaticString = #filePath, line: UInt = #line) throws -> URL {
        var dir = URL(fileURLWithPath: "\(file)")
        for _ in 0..<10 {
            dir = dir.deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent("QAudionApp/AppState.swift").path) { return dir }
        }
        XCTFail("repository root not found from \(file)", file: file, line: line)
        throw SourceProblem(what: "repository root not found")
    }

    private func code(_ raw: String) -> String {
        let lines = raw.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline }).map { line -> Substring in
            if let r = line.range(of: "//") { return line[line.startIndex..<r.lowerBound] }
            return line
        }
        return lines.joined(separator: "\n").split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private func source(_ path: String, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let url = try repoRoot(file: file, line: line).appendingPathComponent(path)
        return code(try String(contentsOf: url, encoding: .utf8))
    }

    private func body(of declaration: String, in code: String, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let start = try XCTUnwrap(code.range(of: declaration), "declaration not found: \(declaration)", file: file, line: line)
        var depth = 1
        var index = start.upperBound
        while index < code.endIndex {
            if code[index] == "{" {
                depth += 1
            } else if code[index] == "}" {
                depth -= 1
                if depth == 0 { return String(code[start.upperBound..<index]) }
            }
            index = code.index(after: index)
        }
        XCTFail("unbalanced braces after: \(declaration)", file: file, line: line)
        throw SourceProblem(what: "unbalanced braces")
    }

    func testTheWipeOfTheAccountClearsTheBugReportQueue() throws {
        let wipe = try source("QAudionApp/Services/LocalCryptoWipe.swift")
        XCTAssertTrue(try body(of: "static func wipeAll() {", in: wipe).contains("clearBugReportQueue()"),
                      "wipeAll() must delete the queued bug reports")
        let clear = try body(of: "static func clearBugReportQueue() {", in: wipe)
        XCTAssertTrue(clear.contains("BugReportDiskQueue(directory: BugReportDiskQueue.defaultDirectory()).removeEverything()"),
                      "the files of the queue must be deleted")
        XCTAssertTrue(clear.contains("BugReporter.shared.wipeAccountQueue()"), "the queue in memory must be emptied")
    }

    func testTheReporterWipeEmptiesMemoryAndDisk() throws {
        let reporter = try source("QAudionApp/Services/BugReporter.swift")
        let wipe = try body(of: "func wipeAccountQueue() {", in: reporter)
        XCTAssertTrue(wipe.contains("queuedReports.removeAll()"))
        XCTAssertTrue(wipe.contains("store?.removeEverything()"))
        XCTAssertTrue(wipe.contains("cancelPendingWork()"))
    }

    func testEveryLocalWipeStillGoesThroughWipeAll() throws {
        // The three paths (logout, the remote-wipe handler, the account deletion) call the one function that clears the queue.
        let app = try source("QAudionApp/AppState.swift")
        XCTAssertTrue(try body(of: "func logout() {", in: app).contains("LocalCryptoWipe.wipeAll()"))
        let settings = try source("QAudionApp/Views/Settings/AccountSettingsScreen.swift")
        XCTAssertTrue(settings.contains("LocalCryptoWipe.wipeAll()"))
    }

    func testAReportIsOnlySentForTheAccountThatQueuedIt() throws {
        let reporter = try source("QAudionApp/Services/BugReporter.swift")
        let attempt = try body(of: "func attemptUpload(queued: QueuedReport) async -> UploadAttemptOutcome {", in: reporter)
        let check = try XCTUnwrap(attempt.range(of: "queued.account.isEmpty || queued.account != current"))
        let token = try XCTUnwrap(attempt.range(of: "getToken()"))
        XCTAssertLessThan(check.lowerBound, token.lowerBound, "the account is checked before the token is read")
        XCTAssertTrue(attempt.contains("dropped(\"account\", queued: queued)"))
    }
}
