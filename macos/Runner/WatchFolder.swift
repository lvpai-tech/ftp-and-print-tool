import Foundation

/// Retain the access grant for exactly as long as its station owns this folder.
final class WatchFolder {
  static let localPrefix = "local:"
  enum AccessError: Error { case needsSelection }

  let url: URL
  private let scoped: Bool
  private let identity: NSObject

  init(path: String, bookmark: String?, legacy: Data?, sandboxed: Bool) throws {
    let data: Data
    if let token = bookmark {
      let local = token.hasPrefix(Self.localPrefix)
      guard !(sandboxed && local),
            let decoded = Data(base64Encoded: local ? String(token.dropFirst(Self.localPrefix.count)) : token),
            !decoded.isEmpty else { throw AccessError.needsSelection }
      data = decoded
    } else {
      guard let saved = legacy, !saved.isEmpty else { throw AccessError.needsSelection }
      data = saved
    }

    // An old bookmark can resolve to a different folder recreated at the same path.
    var stale = false
    var options: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting]
    if sandboxed { options.insert(.withSecurityScope) }
    let resolved = try URL(resolvingBookmarkData: data, options: options,
                           relativeTo: nil, bookmarkDataIsStale: &stale)
    guard !stale, resolved.isFileURL, path.hasPrefix("/") else {
      throw AccessError.needsSelection
    }
    if sandboxed && !resolved.startAccessingSecurityScopedResource() {
      throw AccessError.needsSelection
    }
    do {
      let expected = URL(fileURLWithPath: path, isDirectory: true)
      guard resolved.resolvingSymlinksInPath().path == expected.resolvingSymlinksInPath().path else {
        throw AccessError.needsSelection
      }
      identity = try Self.identifier(expected)
      url = expected
      scoped = sandboxed
      self.grant = resolved
    } catch {
      if sandboxed { resolved.stopAccessingSecurityScopedResource() }
      throw error
    }
  }

  private let grant: URL
  deinit {
    if scoped { grant.stopAccessingSecurityScopedResource() }
  }

  private static func identifier(_ url: URL) throws -> NSObject {
    // Read fresh resource values, not the values cached on the original URL.
    let current = URL(fileURLWithPath: url.path, isDirectory: true)
    let values = try current.resourceValues(forKeys: [.isDirectoryKey, .fileResourceIdentifierKey])
    guard values.isDirectory == true, let id = values.fileResourceIdentifier as? NSObject else {
      throw AccessError.needsSelection
    }
    return id
  }

  // Security-scoped bookmarks can expire independently of the directory.
  func persistentID() throws -> String? {
    let target = url.resolvingSymlinksInPath()
    let values = try target.resourceValues(forKeys: [.volumeUUIDStringKey])
    let attributes = try FileManager.default.attributesOfItem(atPath: target.path)
    guard matchesCurrentFolder() else { throw AccessError.needsSelection }
    // Some shares have no volume UUID. Keep checking the live bookmark there.
    guard let volume = values.volumeUUIDString, !volume.isEmpty,
          let number = attributes[.systemFileNumber] as? NSNumber else { return nil }
    return "\(volume):\(number.uint64Value)"
  }

  func matchesCurrentFolder() -> Bool {
    guard let current = try? Self.identifier(url) else { return false }
    return identity.isEqual(current)
  }
}
