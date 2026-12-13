import Flutter
import UIKit
import os

/// Platform channel plugin that delivers share-sheet / "Open With" files to Dart.
///
/// Channel: `com.wavecrux/incoming_file` (MethodChannel)
///   • `getInitialFile() → String?` — path of the file that cold-started the app.
///
/// Channel: `com.wavecrux/incoming_file_stream` (EventChannel)
///   • emits `String` — absolute path of each file opened while the app is running.
///
/// ### iOS file delivery
/// A shared file arrives as a `file://` URL: a copy iOS made into the app's
/// container (Mail's "Copy to"), or, because `LSSupportsOpeningDocumentsInPlace`
/// is on, the original file in place behind a security scope (Files, iCloud
/// Drive, AirDrop). Either way it is copied into `Documents/SharedImports/`
/// and that copy's path is what Dart receives.
///
/// ### Delivery is exactly once
/// A path goes over the event stream when Dart is listening. Otherwise it is
/// held, and handed over by `getInitialFile()` (the first one) or, the moment
/// Dart starts listening, over the stream (the rest). Nothing is held past
/// both, so a share that lands between `getInitialFile()` and the listener,
/// or while no listener is attached, is still opened.
///
/// ### Logging
/// Every received, delivered, held and dropped file is logged with `os.Logger`,
/// subsystem = the bundle identifier, category `IncomingFile`. File names are
/// public in the log; full paths are private.
///
/// ### Usage
/// Call `IncomingFilePlugin.shared.register(with:)` from
/// `AppDelegate.didInitializeImplicitFlutterEngine(_:)`.
/// Call `IncomingFilePlugin.shared.handleURL(_:)` from `SceneDelegate` when
/// URL contexts arrive.
class IncomingFilePlugin: NSObject {
    /// Shared singleton — accessed by both AppDelegate and SceneDelegate.
    static let shared = IncomingFilePlugin()

    static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "wavecrux",
        category: "IncomingFile")

    private var methodChannel: FlutterMethodChannel?
    private var eventChannel: FlutterEventChannel?
    private var eventSink: FlutterEventSink?

    /// Imported paths not yet handed to Dart, oldest first.
    private(set) var pendingFilePaths: [String] = []

    private override init() {}

    // MARK: - Registration

    /// Registers method and event channels with the Flutter binary messenger.
    ///
    /// Call this from `AppDelegate.didInitializeImplicitFlutterEngine(_:)` so
    /// channels are ready before Dart's `main()` runs.
    func register(with messenger: FlutterBinaryMessenger) {
        let mc = FlutterMethodChannel(
            name: "com.wavecrux/incoming_file",
            binaryMessenger: messenger)
        mc.setMethodCallHandler(handleMethodCall)
        methodChannel = mc

        let ec = FlutterEventChannel(
            name: "com.wavecrux/incoming_file_stream",
            binaryMessenger: messenger)
        ec.setStreamHandler(self)
        eventChannel = ec
        Self.log.info("channels registered")
    }

    // MARK: - URL handling

    /// Delivers a file URL received from the system (share sheet or "Open With").
    ///
    /// [origin] names the scene callback for the log: `launch` for a file
    /// that started the scene, `running` for one opened into a live scene.
    ///
    /// ### Why we copy the file
    ///
    /// With `LSSupportsOpeningDocumentsInPlace = true`, iOS may deliver the
    /// original file URL inside a security-scoped resource boundary (Mail
    /// share sheet, Files app, AirDrop).  Reading `url.path` from Dart later
    /// then fails because:
    ///
    ///  1. The security scope is bound to this Swift call, not the Dart
    ///     isolate that runs minutes later.
    ///  2. The original location may be a temporary URL that iOS deletes
    ///     after the share sheet closes.
    ///
    /// We side-step both problems by copying the file into a stable
    /// subdirectory of the app's Documents folder while we still have access
    /// to the security-scoped URL, then handing the local copy's path to
    /// Dart.  The wellen Rust parser opens the local copy with no extra
    /// permissions required.
    func handleURL(_ url: URL, origin: String = "running") {
        let name = url.lastPathComponent
        Self.log.info(
            "received \(name, privacy: .public) (\(origin, privacy: .public)), url \(url.absoluteString, privacy: .private)")
        // If the import fails, drop rather than deliver the raw url.path: for
        // security-scoped locations (Mail attachments, Files-provider URLs,
        // AirDrop) that path is unreadable from Dart and would surface as a
        // PathAccessException ("Operation not permitted").
        guard let path = importIntoSandbox(url) else {
            Self.log.error("dropped \(name, privacy: .public): could not import it")
            return
        }
        deliver(path)
    }

    /// Sends [path] over the event stream, or holds it until Dart can take it.
    private func deliver(_ path: String) {
        let name = (path as NSString).lastPathComponent
        if let sink = eventSink {
            Self.log.info("delivered \(name, privacy: .public) over the event stream")
            sink(path)
            return
        }
        pendingFilePaths.removeAll { $0 == path }
        pendingFilePaths.append(path)
        Self.log.info(
            "held \(name, privacy: .public) until Dart listens (\(self.pendingFilePaths.count) held)")
    }

    /// Hands every held path to a listener that has just attached.
    private func flushPending() {
        guard let sink = eventSink, !pendingFilePaths.isEmpty else { return }
        let held = pendingFilePaths
        pendingFilePaths.removeAll()
        for path in held {
            let name = (path as NSString).lastPathComponent
            Self.log.info("delivered held \(name, privacy: .public) to the new listener")
            sink(path)
        }
    }

    /// Copies [url] into `Documents/SharedImports/` and returns the local path,
    /// or `nil` if the copy fails.
    ///
    /// NOT `Documents/Inbox`: iOS marks that directory read-only, so writing a
    /// copy into it fails with NSFileWriteNoPermissionError.
    /// Internal, not private, for `RunnerTests`.
    func importIntoSandbox(_ url: URL) -> String? {
        let name = url.lastPathComponent
        guard url.isFileURL else {
            Self.log.error("import of \(name, privacy: .public) refused: not a file URL")
            return nil
        }
        let needsScope = url.startAccessingSecurityScopedResource()
        defer {
            if needsScope { url.stopAccessingSecurityScopedResource() }
        }

        let fm = FileManager.default
        do {
            let docs = try fm.url(
                for: .documentDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true)
            let importsDir = docs.appendingPathComponent(
                "SharedImports", isDirectory: true)

            // A file already in our own Documents (outside the system Inbox,
            // which is read-only and owned by iOS) is opened where it is. The
            // comparison is on canonical paths: iOS hands over
            // `/private/var/...` while the Documents URL reads `/var/...`, so
            // a plain prefix test never matched. Copying such a file onto
            // itself would delete it first and then fail.
            let source = Self.canonicalPath(url)
            let docsPath = Self.canonicalPath(docs)
            let inboxPath = Self.canonicalPath(
                docs.appendingPathComponent("Inbox", isDirectory: true))
            if source.hasPrefix(docsPath + "/") && !source.hasPrefix(inboxPath + "/") {
                Self.log.info("\(name, privacy: .public) is already in Documents; opening in place")
                return url.path
            }

            // Copy into a normal Documents subdirectory — NOT `Documents/Inbox`,
            // which iOS reserves for documents it delivers to us and marks
            // READ-ONLY: writing into Inbox fails with NSFileWriteNoPermissionError
            // (513 / EPERM). This subdirectory is app-writable.
            if !fm.fileExists(atPath: importsDir.path) {
                try fm.createDirectory(
                    at: importsDir, withIntermediateDirectories: true)
            }

            // Use the original filename so the user can recognize it in
            // Recent Files and so a re-share of the same file lands on the tab
            // that already shows it. The copy goes to a temporary name first
            // and replaces the previous import only once it is complete, so a
            // failed copy never costs the file that was there.
            let dest = importsDir.appendingPathComponent(name)
            let staging = importsDir.appendingPathComponent(
                ".incoming-\(UUID().uuidString)-\(name)")
            // Copy through NSFileCoordinator so files owned by another app
            // (Mail attachments, Files-provider URLs, AirDrop) are read via the
            // provider's coordinator. A raw `copyItem(at:to:)` on these
            // security-scoped locations fails with "Operation not permitted"
            // (errno 1) even inside startAccessingSecurityScopedResource.
            var coordError: NSError?
            var innerError: Error?
            NSFileCoordinator().coordinate(
                readingItemAt: url,
                options: [.withoutChanges],
                error: &coordError
            ) { readURL in
                do {
                    try fm.copyItem(at: readURL, to: staging)
                } catch {
                    innerError = error
                }
            }
            if let err = coordError ?? innerError {
                try? fm.removeItem(at: staging)
                throw err
            }
            if fm.fileExists(atPath: dest.path) {
                _ = try fm.replaceItemAt(dest, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: dest)
            }
            Self.log.info(
                "imported \(name, privacy: .public) (scoped: \(needsScope, privacy: .public))")
            return dest.path
        } catch {
            Self.log.error(
                "import of \(name, privacy: .public) failed (scoped: \(needsScope, privacy: .public)): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// [url]'s path with symlinks resolved and any `/private` prefix removed,
    /// so `/private/var/...` and `/var/...` compare equal.
    static func canonicalPath(_ url: URL) -> String {
        var path = url.standardizedFileURL.resolvingSymlinksInPath().path
        if path.hasPrefix("/private/") {
            path.removeFirst("/private".count)
        }
        return path
    }

    /// Forgets the listener and every held path. `RunnerTests` only: the
    /// plugin is a process-wide singleton.
    func resetForTesting() {
        eventSink = nil
        pendingFilePaths.removeAll()
    }

    // MARK: - Method channel

    /// Internal, not private, for `RunnerTests`.
    func handleMethodCall(
        _ call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        switch call.method {
        case "getInitialFile":
            let first = pendingFilePaths.isEmpty ? nil : pendingFilePaths.removeFirst()
            let name = first.map { ($0 as NSString).lastPathComponent } ?? "nothing"
            Self.log.info("getInitialFile returned \(name, privacy: .public)")
            result(first)
        default:
            result(FlutterMethodNotImplemented)
        }
    }
}

// MARK: - FlutterStreamHandler

extension IncomingFilePlugin: FlutterStreamHandler {
    func onListen(
        withArguments arguments: Any?,
        eventSink events: @escaping FlutterEventSink
    ) -> FlutterError? {
        eventSink = events
        Self.log.info("Dart is listening (\(self.pendingFilePaths.count) held)")
        // After this handler returns, so the listen call has completed on the
        // Dart side before the held paths arrive.
        DispatchQueue.main.async { [weak self] in self?.flushPending() }
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        eventSink = nil
        Self.log.info("Dart stopped listening")
        return nil
    }
}
