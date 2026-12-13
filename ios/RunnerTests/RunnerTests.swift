import Flutter
import UIKit
import XCTest

@testable import Runner

/// `IncomingFilePlugin`: every shared file reaches Dart exactly once, and the
/// sandbox import neither loses nor duplicates a file.
class IncomingFilePluginTests: XCTestCase {
    private let plugin = IncomingFilePlugin.shared
    private var scratch: URL!
    private var importsDir: URL!

    override func setUpWithError() throws {
        plugin.resetForTesting()
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("incoming-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let docs = try FileManager.default.url(
            for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        importsDir = docs.appendingPathComponent("SharedImports", isDirectory: true)
    }

    override func tearDownWithError() throws {
        plugin.resetForTesting()
        try? FileManager.default.removeItem(at: scratch)
    }

    private func makeFile(_ name: String, _ contents: String) throws -> URL {
        let url = scratch.appendingPathComponent(name)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func getInitialFile() -> String? {
        var returned: Any?
        plugin.handleMethodCall(
            FlutterMethodCall(methodName: "getInitialFile", arguments: nil)
        ) { returned = $0 }
        return returned as? String
    }

    /// Attaches a listener and waits for the held paths it is flushed.
    private func listen() -> (events: () -> [String], wait: () -> Void) {
        var events: [String] = []
        _ = plugin.onListen(withArguments: nil) { event in
            if let path = event as? String { events.append(path) }
        }
        return ({ events }, {
            let drained = self.expectation(description: "main queue drained")
            DispatchQueue.main.async { drained.fulfill() }
            self.wait(for: [drained], timeout: 2)
        })
    }

    // MARK: - Delivery

    func testLaunchFileIsReturnedByGetInitialFileOnce() throws {
        plugin.handleURL(try makeFile("launch.vcd", "a"), origin: "launch")
        let first = getInitialFile()
        XCTAssertEqual(first.map { ($0 as NSString).lastPathComponent }, "launch.vcd")
        XCTAssertNil(getInitialFile())
        XCTAssertTrue(plugin.pendingFilePaths.isEmpty)
    }

    func testFileArrivingBeforeTheListenerIsFlushedToIt() throws {
        // getInitialFile has already run (nothing held then), and the share
        // lands before Dart subscribes: it used to be parked and never read.
        XCTAssertNil(getInitialFile())
        plugin.handleURL(try makeFile("between.vcd", "b"))
        XCTAssertEqual(plugin.pendingFilePaths.count, 1)

        let (events, drain) = listen()
        drain()
        XCTAssertEqual(events().map { ($0 as NSString).lastPathComponent }, ["between.vcd"])
        XCTAssertTrue(plugin.pendingFilePaths.isEmpty)
    }

    func testListenerReceivesFilesDirectly() throws {
        let (events, drain) = listen()
        drain()
        plugin.handleURL(try makeFile("warm.vcd", "c"))
        XCTAssertEqual(events().map { ($0 as NSString).lastPathComponent }, ["warm.vcd"])
        XCTAssertTrue(plugin.pendingFilePaths.isEmpty)
    }

    func testFileArrivingAfterCancelIsHeldForTheNextListener() throws {
        let (first, drainFirst) = listen()
        drainFirst()
        _ = plugin.onCancel(withArguments: nil)
        plugin.handleURL(try makeFile("cancelled.vcd", "d"))
        XCTAssertTrue(first().isEmpty)

        let (second, drainSecond) = listen()
        drainSecond()
        XCTAssertEqual(second().map { ($0 as NSString).lastPathComponent }, ["cancelled.vcd"])
    }

    func testLaunchFileAndALaterOneAreEachDeliveredOnce() throws {
        plugin.handleURL(try makeFile("one.vcd", "1"), origin: "launch")
        plugin.handleURL(try makeFile("two.vcd", "2"))
        XCTAssertEqual(getInitialFile().map { ($0 as NSString).lastPathComponent }, "one.vcd")
        let (events, drain) = listen()
        drain()
        XCTAssertEqual(events().map { ($0 as NSString).lastPathComponent }, ["two.vcd"])
    }

    func testTheSameFileHeldTwiceIsDeliveredOnce() throws {
        let url = try makeFile("twice.vcd", "t")
        plugin.handleURL(url)
        plugin.handleURL(url)
        XCTAssertEqual(plugin.pendingFilePaths.count, 1)
    }

    // MARK: - Import

    func testImportCopiesIntoSharedImports() throws {
        let path = try XCTUnwrap(plugin.importIntoSandbox(try makeFile("copy.vcd", "hello")))
        XCTAssertEqual(
            IncomingFilePlugin.canonicalPath(URL(fileURLWithPath: path)),
            IncomingFilePlugin.canonicalPath(importsDir.appendingPathComponent("copy.vcd")))
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "hello")
    }

    func testReimportReplacesTheEarlierCopyAndLeavesNoStagingFile() throws {
        _ = try XCTUnwrap(plugin.importIntoSandbox(try makeFile("same.vcd", "first")))
        let source = try makeFile("same.vcd", "second")
        let path = try XCTUnwrap(plugin.importIntoSandbox(source))
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "second")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: importsDir.path)
            .filter { $0.hasPrefix(".incoming-") }
        XCTAssertEqual(leftovers, [])
    }

    func testAFileAlreadyInDocumentsIsOpenedInPlaceNotDeleted() throws {
        let first = try XCTUnwrap(plugin.importIntoSandbox(try makeFile("inplace.vcd", "keep")))
        // Re-sharing our own import used to delete it before copying it onto
        // itself, and the copy then failed.
        let again = try XCTUnwrap(plugin.importIntoSandbox(URL(fileURLWithPath: first)))
        XCTAssertEqual(
            IncomingFilePlugin.canonicalPath(URL(fileURLWithPath: again)),
            IncomingFilePlugin.canonicalPath(URL(fileURLWithPath: first)))
        XCTAssertEqual(try String(contentsOfFile: first, encoding: .utf8), "keep")
    }

    func testAMissingFileIsDroppedNotDelivered() {
        plugin.handleURL(scratch.appendingPathComponent("absent.vcd"))
        XCTAssertTrue(plugin.pendingFilePaths.isEmpty)
    }

    func testCanonicalPathStripsThePrivatePrefix() {
        XCTAssertEqual(
            IncomingFilePlugin.canonicalPath(URL(fileURLWithPath: "/private/var/mobile/x/y.vcd")),
            IncomingFilePlugin.canonicalPath(URL(fileURLWithPath: "/var/mobile/x/y.vcd")))
    }
}
