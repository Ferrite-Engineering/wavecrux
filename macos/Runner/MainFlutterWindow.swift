import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var bookmarkPlugin: SecurityBookmarkPlugin?
  private var windowAttentionPlugin: WindowAttentionPlugin?
  private var windowForegroundPlugin: WindowForegroundPlugin?

  override func awakeFromNib() {
    // Skia on Intel Macs, Impeller elsewhere. See `IntelSkiaDartProject`.
    IntelSkiaDartProject.warnIfEngineStoppedAsking()
    let flutterViewController = FlutterViewController(project: IntelSkiaDartProject())
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)
    self.minSize = NSSize(width: 800, height: 500)
    // Reopen where the user left it. AppKit saves the frame under this name
    // on every move and resize; a first launch keeps the XIB's 800x600.
    // The saved frame is applied with setFrame rather than left to AppKit's
    // restore, which fits it to the screen the window is on before it is
    // shown — always the main one — so a window left on a second monitor
    // reopened on the first.
    self.setFrameAutosaveName("MainWindow")
    if let saved = MainFlutterWindow.savedFrame(named: "MainWindow") {
      self.setFrame(saved, display: true)
    }

    // Hide the redundant window title bar text. The native macOS menu bar
    // (PlatformMenuBar) lives at the top of the screen and the in-app toolbar
    // sits below the title-bar area, so showing "wavecrux" between them is
    // chrome the user does not need.
    self.titleVisibility = .hidden
    self.titlebarAppearsTransparent = true

    RegisterGeneratedPlugins(registry: flutterViewController)
    bookmarkPlugin = SecurityBookmarkPlugin(messenger: flutterViewController.engine.binaryMessenger)
    windowAttentionPlugin = WindowAttentionPlugin(messenger: flutterViewController.engine.binaryMessenger)
    windowForegroundPlugin = WindowForegroundPlugin(messenger: flutterViewController.engine.binaryMessenger, window: self)
    // Registers the channels a Finder double-click delivers on. The singleton
    // buffers anything that arrived before now, which on a cold launch is the
    // document that caused the launch in the first place.
    IncomingFilePlugin.shared.register(with: flutterViewController.engine.binaryMessenger)
    // The same for `wavecrux://` links: a link that launched the app waits in
    // the plugin's buffer until Dart listens.
    IncomingLinkPlugin.shared.register(with: flutterViewController.engine.binaryMessenger)

    super.awakeFromNib()
  }

  /// The frame AppKit saved under [name], while it still overlaps a connected
  /// screen; nil otherwise (first launch, or that monitor is gone), which
  /// leaves AppKit's own placement.
  private static func savedFrame(named name: String) -> NSRect? {
    guard let saved = UserDefaults.standard.string(forKey: "NSWindow Frame \(name)")
    else { return nil }
    let values = saved.split(separator: " ").compactMap { Double($0) }
    guard values.count >= 4, values[2] > 0, values[3] > 0 else { return nil }
    let frame = NSRect(x: values[0], y: values[1], width: values[2], height: values[3])
    guard NSScreen.screens.contains(where: { $0.visibleFrame.intersects(frame) })
    else { return nil }
    return frame
  }
}

/// The Flutter project WaveCrux starts with: Skia on Intel Macs, Impeller
/// everywhere else.
///
/// On an Intel Iris Plus 655 MacBook Pro, WaveCrux under Impeller made the
/// whole display flash with lines and bars for about a second, the pattern of a
/// GPU restart in Apple's Intel Metal driver. The same build with Impeller off
/// stopped it (wavecrux#122). Apple Silicon is unaffected and keeps Impeller.
///
/// The `FLTEnableImpeller` Info.plist key would switch every machine, because a
/// universal app has one Info.plist for both slices. Instead this overrides the
/// getter the macOS engine reads that key through (`-[FlutterDartProject
/// enableImpeller]`), and the choice is made by which slice is running. The
/// getter is not in Flutter's public headers: if a Flutter upgrade renames it,
/// the override goes quiet and Intel Macs fall back to Impeller, so
/// [warnIfEngineStoppedAsking] says so on stderr and stops debug builds.
///
/// Remove it when WaveCrux stops supporting Intel Macs.
final class IntelSkiaDartProject: FlutterDartProject {
  @objc var enableImpeller: Bool {
    #if arch(x86_64)
      return false
    #else
      return true
    #endif
  }

  static func warnIfEngineStoppedAsking() {
    let getter = NSSelectorFromString("enableImpeller")
    guard !FlutterDartProject.instancesRespond(to: getter) else { return }
    let message =
      "WaveCrux: FlutterDartProject no longer has -enableImpeller, so Intel Macs "
      + "are rendering with Impeller again (wavecrux#122).\n"
    FileHandle.standardError.write(message.data(using: .utf8)!)
    assertionFailure(message)
  }
}
