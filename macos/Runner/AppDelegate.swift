import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  private var lifecycleChannel: FlutterMethodChannel?
  private var updateReadyToQuit: (() -> Bool)?
  private enum QuitState { case idle, preparing, ready }
  private var quitState = QuitState.idle

  func connectLifecycle(messenger: FlutterBinaryMessenger, updateReadyToQuit: @escaping () -> Bool) {
    let channel = FlutterMethodChannel(name: "ai.lvpai.ftp/desktop-lifecycle", binaryMessenger: messenger)
    lifecycleChannel = channel
    self.updateReadyToQuit = updateReadyToQuit
    channel.setMethodCallHandler { call, result in
      guard call.method == "requestQuit" else {
        result(FlutterMethodNotImplemented)
        return
      }
      result(nil)
      DispatchQueue.main.async { NSApp.terminate(nil) }
    }
  }

  override func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    // terminateLater runs a modal loop that can block Flutter's main-queue reply.
    // Cancel this attempt and retry only after Dart has drained the workstation.
    if quitState == .ready || updateReadyToQuit?() == true { return .terminateNow }
    guard quitState == .idle, let channel = lifecycleChannel else { return .terminateCancel }
    quitState = .preparing
    channel.invokeMethod("prepareQuit", arguments: nil) { [weak self] result in
      DispatchQueue.main.async {
        guard let self else { return }
        guard (result as? Bool) == true else {
          self.quitState = .idle
          return
        }
        self.quitState = .ready
        sender.terminate(nil)
      }
    }
    return .terminateCancel
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
