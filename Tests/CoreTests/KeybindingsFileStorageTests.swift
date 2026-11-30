import Foundation
import Testing

@testable import Core

struct KeybindingsFileStorageTests {
  @Test func legacyPermissionsAreTightenedAndReplacementsStayPrivate() throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? manager.removeItem(at: root) }
    try manager.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
    let file = root.appendingPathComponent("keys.json")
    let original = Data("original".utf8)
    try original.write(to: file)
    try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)

    let storage = KeybindingsFileStorage(directory: root)
    #expect(try storage.read() == original)
    #expect(try manager.attributesOfItem(atPath: root.path)[.posixPermissions] as? Int == 0o700)
    #expect(try manager.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)

    let replacement = Data("replacement".utf8)
    try storage.write(replacement)
    #expect(try Data(contentsOf: file) == replacement)
    #expect(try manager.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
  }

  @Test func symbolicLinksAreRejected() throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try manager.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? manager.removeItem(at: root) }
    let destination = root.appendingPathComponent("other.json")
    let data = Data("keep".utf8)
    try data.write(to: destination)
    let file = root.appendingPathComponent("keys.json")
    try manager.createSymbolicLink(at: file, withDestinationURL: destination)

    let storage = KeybindingsFileStorage(directory: root)
    #expect(throws: (any Error).self) { try storage.read() }
    #expect(throws: (any Error).self) { try storage.write(Data()) }
    #expect(try Data(contentsOf: destination) == data)
  }

  @Test func launchTargetsMustBeAbsoluteApplicationBundles() {
    #expect(Keybindings.boundAppURL("Finder.app") == nil)
    #expect(Keybindings.boundAppURL("/System/Library/CoreServices") == nil)
    #expect(Keybindings.boundAppURL("/Applications/Nonexistent-Kbdcmd-Test.app") == nil)
    #expect(Keybindings.boundAppURL("/System/Library/CoreServices/Finder.app") != nil)
  }
}
