import Foundation
import os
import Testing

@testable import Core

struct ModelArtifactDownloadTests {
  private let artifact = ModelArtifact(
    path: "Fixture.mlmodelc/model.mil", byteSize: 3,
    sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

  @Test func verifiesExactLengthResponseBeforePublishing() async throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = root.appendingPathComponent("model", isDirectory: true)
    let phases = OSAllocatedUnfairLock(initialState: [ModelDownloadPhase]())
    let download = ModelArtifactDownload(baseURL: Reply.exact.url, files: [artifact])
    #expect(!download.filesPresent(in: cache))

    try await download.stage(for: cache, configuration: fixtureConfiguration(), report: { phase in
      phases.withLock { $0.append(phase) }
    }) { staging in
      #expect(phases.withLock { $0.last } == .verifyingDownload)
      #expect(try Data(contentsOf: artifact.location(in: staging)) == Data("abc".utf8))
      #expect(!FileManager.default.fileExists(atPath: cache.path))
      try ParakeetModelCache.publish(staging, at: cache)
    }

    let updates = phases.withLock { $0 }
    #expect(updates.first == .preparingDownload)
    #expect(updates.contains(.downloading(99, file: artifact.path)))
    #expect(updates.last == .verifyingDownload)
    #expect(download.filesPresent(in: cache))
    #expect(try Data(contentsOf: artifact.location(in: cache)) == Data("abc".utf8))
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["model"])
  }

  @Test func artifactPathsStayUnderThePinnedRevision() async throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = ModelArtifact(path: "../other-revision/file", byteSize: artifact.byteSize, sha256: artifact.sha256)
    let download = ModelArtifactDownload(baseURL: Reply.exact.url, files: [file])
    await #expect(throws: DictationError.self) {
      try await download.stage(for: root.appendingPathComponent("model"), configuration: fixtureConfiguration()) { _ in
        Issue.record("A source folder escaped the pinned revision")
      }
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
  }

  @Test(arguments: Reply.rejected)
  func invalidResponseLeavesPreviouslyVerifiedCacheIntact(_ reply: Reply) async throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try cachedModel(in: root, bytes: "abc")
    let original = try artifact.location(in: cache)
    let download = ModelArtifactDownload(baseURL: reply.url, files: [artifact])

    do {
      try await download.stage(for: cache, reuse: false, configuration: fixtureConfiguration()) { _ in
        Issue.record("An invalid response reached the model cache publish step")
      }
      Issue.record("The download reported success for an invalid response")
    } catch DictationError.modelIntegrityFailed where reply != .partial {
    } catch DictationError.downloadFailed where reply == .partial {
    } catch {
      Issue.record("Unexpected error for \(reply): \(error)")
    }

    #expect(try Data(contentsOf: original) == Data("abc".utf8))
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["model"])
  }

  @Test(arguments: ["abc", "abd"])
  func reusesVerifiedFilesAndReplacesSameSizeCorruption(_ contents: String) async throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let cache = try cachedModel(in: root, bytes: contents)
    let reply: Reply = contents == "abc" ? .partial : .exact
    let download = ModelArtifactDownload(baseURL: reply.url, files: [artifact])
    #expect(download.filesPresent(in: cache))

    try await download.stage(for: cache, configuration: fixtureConfiguration()) { staging in
      try ParakeetModelCache.publish(staging, at: cache)
    }

    #expect(try Data(contentsOf: artifact.location(in: cache)) == Data("abc".utf8))
  }

  private func cachedModel(in root: URL, bytes: String) throws -> URL {
    let cache = root.appendingPathComponent("model", isDirectory: true)
    let location = try artifact.location(in: cache)
    try FileManager.default.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(bytes.utf8).write(to: location)
    return cache
  }

  private func fixtureConfiguration() -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FixtureModelProtocol.self]
    return configuration
  }

  private func makeTemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("kbdcmd-artifact-download-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    return directory
  }

  enum Reply: String, Sendable {
    case exact
    case short
    case oversized
    case wrongDigest = "wrong-digest"
    case partial

    static var rejected: [Self] { [.short, .oversized, .wrongDigest, .partial] }

    var url: URL { URL(string: "https://\(rawValue).invalid/models/")! }

    var body: Data {
      switch self {
      case .exact, .partial: Data("abc".utf8)
      case .short: Data("ab".utf8)
      case .oversized: Data("abcd".utf8)
      case .wrongDigest: Data("abd".utf8)
      }
    }
  }

  private final class FixtureModelProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasSuffix(".invalid") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
      guard let url = request.url, let host = url.host?.split(separator: ".").first,
        let reply = Reply(rawValue: String(host))
      else {
        client?.urlProtocol(self, didFailWithError: URLError(.badURL))
        return
      }
      let payload = reply.body
      let status = reply == .partial ? 206 : 200
      let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
        headerFields: ["Content-Length": String(payload.count)])!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: payload)
      client?.urlProtocolDidFinishLoading(self)
    }
  }
}
