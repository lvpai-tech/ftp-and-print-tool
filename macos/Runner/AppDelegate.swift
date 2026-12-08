import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  private var lifecycleChannel: FlutterMethodChannel?
  private var updateReadyToQuit: (() -> Bool)?
  private var quitPending = false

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
    if quitPending { return .terminateLater }
    // Sparkle has already drained the workstation in its prepare callback.
    if updateReadyToQuit?() == true { return .terminateNow }
    guard let channel = lifecycleChannel else { return .terminateCancel }
    quitPending = true
    channel.invokeMethod("prepareQuit", arguments: nil) { [weak self] result in
      DispatchQueue.main.async {
        self?.quitPending = false
        sender.reply(toApplicationShouldTerminate: (result as? Bool) == true)
      }
    }
    return .terminateLater
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
