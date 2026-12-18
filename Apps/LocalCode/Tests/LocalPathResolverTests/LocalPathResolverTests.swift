import Foundation
import Testing

@Suite("Local path resolver")
struct LocalPathResolverTests {
  @Test func emptyProjectPathStillResolvesRelativePaths() {
    let localPathResolver = LocalPathResolver(projectPath: nil, workspacePath: nil)

    #expect(localPathResolver.resolve("abc.png")?.url.lastPathComponent == "abc.png")
  }

  @Test func resolvesProjectHomeAndTemporaryPaths() throws {
    let fixture = try Fixture()

    #expect(
      fixture.localPathResolver.resolve("abc.png")?.url.path
        == fixture.projectURL.path + "/abc.png")
    #expect(fixture.localPathResolver.resolve("/home/abc.png") == nil)
    #expect(
      fixture.localPathResolver.resolve("~/abc.png")?.url.path
        == fixture.workspaceURL.path + "/abc.png")
    #expect(
      fixture.localPathResolver.resolve("~/abc.png")?.reference(for: "abc.png") == "~/abc.png")
    #expect(
      fixture.localPathResolver.resolve("$HOME/abc.png")?.url.path
        == fixture.workspaceURL.path + "/abc.png")
    #expect(fixture.localPathResolver.resolve("/tmp/abc.png") == nil)
    #expect(
      fixture.localPathResolver.resolve("$TMPDIR/abc.png")?.url.path
        == fixture.temporaryURL.path + "/abc.png")
    #expect(
      fixture.localPathResolver.resolve("/app_bundle/Skills/review/SKILL.md")?.url.path
        == fixture.appBundleURL.path + "/Skills/review/SKILL.md")
  }

  @Test func aliasMatchingUsesPathComponentBoundaries() throws {
    let fixture = try Fixture()

    #expect(fixture.localPathResolver.resolve("/tmpfile") == nil)
    #expect(
      fixture.localPathResolver.resolve("$TMPDIRfile")?.url.path
        == fixture.projectURL.path + "/$TMPDIRfile")
    #expect(
      fixture.localPathResolver.resolve("~someone/file")?.url.path
        == fixture.projectURL.path + "/~someone/file")
    #expect(fixture.localPathResolver.resolve("/app_bundleish/file") == nil)
  }

  @Test func projectRelativePathsResolveAsWritten() throws {
    let fixture = try Fixture()

    #expect(
      fixture.localPathResolver.resolve(projectRelativePath: " report.txt")?.url.path
        == fixture.projectURL.path + "/ report.txt")
    #expect(
      fixture.localPathResolver.resolve(projectRelativePath: "~/notes.md")?.url.path
        == fixture.projectURL.path + "/~/notes.md")
    #expect(fixture.localPathResolver.resolve(projectRelativePath: "../outside") == nil)
  }

  @Test func explicitRootsCannotBeEscaped() throws {
    let fixture = try Fixture()

    #expect(fixture.localPathResolver.resolve("../sibling") == nil)
    #expect(fixture.localPathResolver.resolve("~/../outside") == nil)
    #expect(fixture.localPathResolver.resolve("$HOME/../outside") == nil)
    #expect(fixture.localPathResolver.resolve("$TMPDIR/../outside") == nil)
    #expect(fixture.localPathResolver.resolve("/app_bundle/../outside") == nil)
  }

  @Test func acceptsRealPathsInsideKnownRoots() throws {
    let fixture = try Fixture()
    let siblingURL = fixture.workspaceURL.appendingPathComponent("sibling/file.swift")
    let temporaryFileURL = fixture.temporaryURL.appendingPathComponent("result.txt")

    let sibling = fixture.localPathResolver.resolve(siblingURL.path)
    #expect(sibling?.url.path == siblingURL.path)
    #expect(sibling?.namespace == .home)
    #expect(sibling?.reference(for: "sibling/file.swift") == "~/sibling/file.swift")

    let temporary = fixture.localPathResolver.resolve(temporaryFileURL.absoluteString)
    #expect(temporary?.url.path == temporaryFileURL.path)
    #expect(temporary?.namespace == .temporary)
    #expect(temporary?.reference(for: "result.txt") == "$TMPDIR/result.txt")
  }

  @Test func resolvesAppBundleResourcesThroughVirtualPath() throws {
    let fixture = try Fixture()
    let skillURL = fixture.appBundleURL.appendingPathComponent("Skills/review/SKILL.md")

    let resolution = fixture.localPathResolver.resolve("/app_bundle/Skills/review/SKILL.md")

    #expect(resolution?.url.path == skillURL.path)
    #expect(resolution?.namespace == .appBundle)
    #expect(
      resolution?.reference(for: "Skills/review/SKILL.md")
        == "/app_bundle/Skills/review/SKILL.md")
    #expect(fixture.localPathResolver.resolve(skillURL.path)?.namespace == .appBundle)
  }

  @Test func writableNamespacesTakePrecedenceOverOverlappingAppBundleRoot() throws {
    let fixture = try Fixture()
    let appBundleURL = fixture.workspaceURL.appendingPathComponent("Bundled", isDirectory: true)
    let localPathResolver = LocalPathResolver(
      projectURL: fixture.projectURL, workspaceURL: fixture.workspaceURL,
      temporaryURL: fixture.temporaryURL, appBundleURL: appBundleURL)

    #expect(
      localPathResolver.resolve(appBundleURL.appendingPathComponent("file").path)?.namespace
        == .home
    )
  }

  @Test func permittedPathsRespectBoundariesSymlinksAndRevocation() throws {
    let fixture = try Fixture()
    let external = fixture.rootURL.appendingPathComponent("External", isDirectory: true)
    let outside = fixture.rootURL.appendingPathComponent("ExternalSibling", isDirectory: true)
    try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
      at: external.appendingPathComponent("escape"), withDestinationURL: outside)
    try FileManager.default.createSymbolicLink(
      at: external.appendingPathComponent("dangling"),
      withDestinationURL: outside.appendingPathComponent("missing"))
    let resolver = LocalPathResolver(
      projectURL: fixture.projectURL, workspaceURL: fixture.workspaceURL,
      temporaryURL: fixture.temporaryURL, appBundleURL: fixture.appBundleURL,
      permittedDirectoryURLs: [external])
    let file = external.appendingPathComponent("file.txt")

    #expect(resolver.resolve(external.path)?.namespace == .permitted)
    #expect(resolver.resolve(file.path)?.url == file)
    #expect(resolver.resolve(file.path)?.reference(for: "file.txt") == file.path)
    #expect(resolver.resolve(outside.appendingPathComponent("file.txt").path) == nil)
    #expect(resolver.resolve(external.appendingPathComponent("escape/file.txt").path) == nil)
    #expect(resolver.resolve(external.appendingPathComponent("dangling/file.txt").path) == nil)
    #expect(resolver.resolve(external.appendingPathComponent("new/nested/file.txt").path) != nil)
    #expect(fixture.localPathResolver.resolve(file.path) == nil)
    #expect(resolver.fingerprint != fixture.localPathResolver.fingerprint)
  }

  @Test func fileURLsDecodePercentEscapesExactlyOnce() throws {
    let fixture = try Fixture()
    let file = fixture.projectURL.appendingPathComponent("literal%20name.txt")
    #expect(fixture.localPathResolver.resolve(file.absoluteString)?.url == file)
  }

  @Test func fileLinksRequireAnExistingLocalFileOrDirectory() throws {
    let fixture = try Fixture()
    let resolver = fixture.localPathResolver
    let folder = try #require(resolver.resolveFileLink(fixture.projectURL))
    #expect(folder.isDirectory)
    let url = fixture.projectURL.appendingPathComponent("a %20 file.txt")
    #expect(resolver.resolveFileLink(url) == nil)
    try Data("test".utf8).write(to: url)
    let file = try #require(resolver.resolveFileLink(url))
    #expect(!file.isDirectory)
    #expect(file.url == url)
    let webURL = try #require(URL(string: "https://example.org" + url.path(percentEncoded: true)))
    #expect(resolver.resolveFileLink(webURL) == nil)
  }

  @Test func fileLinksRecheckTheDestinationAfterRendering() throws {
    let fixture = try Fixture()
    let resolver = fixture.localPathResolver
    let file = fixture.projectURL.appendingPathComponent("report.txt")
    let outside = fixture.rootURL.appendingPathComponent("outside.txt")
    try Data().write(to: file)
    try Data().write(to: outside)
    let link = try #require(resolver.resolve("report.txt")?.url)
    try FileManager.default.removeItem(at: file)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
    #expect(resolver.resolveFileLink(link) == nil)
  }

  @Test func fileLinksPreserveTrailingSpacesAndRejectNonlocalURLs() throws {
    let fixture = try Fixture()
    let resolver = fixture.localPathResolver
    let file = fixture.projectURL.appendingPathComponent("notes ")
    try Data().write(to: file)
    try Data().write(to: fixture.projectURL.appendingPathComponent("notes"))
    let path = file.path(percentEncoded: true)
    for host in ["", "localhost", "LOCALHOST"] {
      let url = try #require(URL(string: "file://\(host)\(path)"))
      let link = try #require(resolver.resolve(fileURL: url))
      #expect(link.url == file)
      #expect(resolver.resolveFileLink(link.url)?.url == file)
    }
    for string in [
      "file:notes", "file://other-host\(path)", "file://user@localhost\(path)",
      "file:///app_bundle/notes", "file://\(path)%00",
    ] {
      let url = try #require(URL(string: string))
      #expect(resolver.resolve(fileURL: url) == nil)
      #expect(resolver.resolveFileLink(url) == nil)
    }
  }

  @Test func fileLinksOpenPackagesAsDocuments() throws {
    let fixture = try Fixture()
    let package = fixture.projectURL.appendingPathComponent("Example.app", isDirectory: true)
    try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
    let item = try #require(fixture.localPathResolver.resolveFileLink(package))
    #expect(!item.isDirectory)
  }

  @Test func fileLinksAllowPrivateFilesButCannotRevealTheirFolders() throws {
    let fixture = try Fixture()
    for root in [fixture.temporaryURL, fixture.appBundleURL] {
      let folder = root.appendingPathComponent("private", isDirectory: true)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let file = folder.appendingPathComponent("notes.txt")
      try Data().write(to: file)
      #expect(fixture.localPathResolver.resolveFileLink(folder) == nil)
      #expect(fixture.localPathResolver.resolveFileLink(file)?.url == file)
    }
  }

  private final class Fixture {
    let rootURL: URL
    let workspaceURL: URL
    let projectURL: URL
    let temporaryURL: URL
    let appBundleURL: URL
    let localPathResolver: LocalPathResolver

    init() throws {
      rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
        "LocalPathResolverTests-\(UUID().uuidString)", isDirectory: true)
      workspaceURL = rootURL.appendingPathComponent("Workspace", isDirectory: true)
      projectURL = workspaceURL.appendingPathComponent("Project", isDirectory: true)
      temporaryURL = rootURL.appendingPathComponent("Caches/tmp", isDirectory: true)
      appBundleURL = rootURL.appendingPathComponent("AppBundle", isDirectory: true)
      try FileManager.default.createDirectory(at: projectURL, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: temporaryURL, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(
        at: appBundleURL, withIntermediateDirectories: true)
      localPathResolver = LocalPathResolver(
        projectURL: projectURL, workspaceURL: workspaceURL, temporaryURL: temporaryURL,
        appBundleURL: appBundleURL)
    }

    deinit { try? FileManager.default.removeItem(at: rootURL) }
  }
}
