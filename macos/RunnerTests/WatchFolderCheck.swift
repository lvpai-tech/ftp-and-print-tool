// Run with swiftc macos/Runner/WatchFolder.swift macos/RunnerTests/WatchFolderCheck.swift -o <test>
import Foundation

@main
struct WatchFolderCheck {
  static func main() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    let camera = root.appendingPathComponent("camera")
    let moved = root.appendingPathComponent("moved")
    try fm.createDirectory(at: camera, withIntermediateDirectories: false)
    let data = try camera.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    let raw = data.base64EncodedString()
    let token = "local:" + raw
    func reject(_ bookmark: String?, path: String = camera.path, sandboxed: Bool = false,
                legacy: Data? = nil) {
      let folder = try? WatchFolder(path: path, bookmark: bookmark, legacy: legacy, sandboxed: sandboxed)
      precondition(folder == nil, "Unexpected folder access")
    }
    let active = try WatchFolder(path: camera.path, bookmark: token, legacy: nil, sandboxed: false)
    precondition(active.matchesCurrentFolder())
    let saved = try active.persistentID()
    let renewed = try WatchFolder(path: camera.path, bookmark: raw, legacy: nil, sandboxed: false)
    let renewedID = try renewed.persistentID()
    precondition(saved == renewedID)
    _ = try WatchFolder(path: camera.path, bookmark: nil, legacy: data, sandboxed: false)
    for invalid in ["", "???", "YWJj", "local:???", "local:"] {
      reject(invalid, legacy: data)
    }
    reject(nil)
    reject(nil, path: root.path, legacy: data)
    reject(raw, path: root.path)
    reject(token, sandboxed: true)
    try fm.moveItem(at: camera, to: moved)
    precondition(!active.matchesCurrentFolder())
    try fm.createDirectory(at: camera, withIntermediateDirectories: false)
    precondition(!active.matchesCurrentFolder())
    let replacement = try camera.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    let other = try WatchFolder(path: camera.path, bookmark: nil, legacy: replacement, sandboxed: false)
    let otherID = try other.persistentID()
    precondition(saved != otherID)
    reject(token)
    reject(raw)
    try fm.removeItem(at: camera)
    try fm.moveItem(at: moved, to: camera)
    precondition(active.matchesCurrentFolder())
    print("WatchFolder checks passed")
  }
}
