import AppKit
import CryptoKit
import Foundation

// MARK: - Semantic Versioning

struct SemanticVersion: Comparable, Equatable, Sendable, CustomStringConvertible {
  let major: Int
  let minor: Int
  let patch: Int
  let prerelease: String?

  var coreString: String {
    "\(major).\(minor).\(patch)"
  }

  var description: String {
    if let prerelease {
      return "\(coreString)-\(prerelease)"
    }
    return coreString
  }

  init(major: Int, minor: Int, patch: Int, prerelease: String? = nil) {
    self.major = major
    self.minor = minor
    self.patch = patch
    self.prerelease = prerelease
  }

  init?(_ raw: String) {
    var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
      trimmed.removeFirst()
    }
    guard !trimmed.isEmpty else { return nil }

    // Strip +build metadata per SemVer 2.0.0
    if let plusIndex = trimmed.firstIndex(of: "+") {
      trimmed = String(trimmed[..<plusIndex])
    }

    let corePart: String
    let prereleasePart: String?
    if let dashIndex = trimmed.firstIndex(of: "-") {
      corePart = String(trimmed[..<dashIndex])
      let pre = String(trimmed[trimmed.index(after: dashIndex)...])
      guard !pre.isEmpty else { return nil }
      prereleasePart = pre
    } else {
      corePart = trimmed
      prereleasePart = nil
    }

    let components = corePart.split(separator: ".", omittingEmptySubsequences: false)
    guard components.count == 2 || components.count == 3 else { return nil }

    var ints: [Int] = []
    for part in components {
      guard !part.isEmpty, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber),
        let value = Int(part), value >= 0
      else {
        return nil
      }
      ints.append(value)
    }

    self.major = ints[0]
    self.minor = ints[1]
    self.patch = ints.count == 3 ? ints[2] : 0
    self.prerelease = prereleasePart
  }

  static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
    if lhs.major != rhs.major { return lhs.major < rhs.major }
    if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
    if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

    switch (lhs.prerelease, rhs.prerelease) {
    case (nil, nil):
      return false
    case (_?, nil):
      return true
    case (nil, _?):
      return false
    case let (l?, r?):
      return l.localizedStandardCompare(r) == .orderedAscending
    }
  }
}

// MARK: - Release Metadata & Errors

struct ReleaseInfo: Equatable, Sendable {
  let version: SemanticVersion
  let tagName: String
  let htmlURL: URL
  let releaseNotes: String
  let zipAssetName: String
  let zipDownloadURL: URL
  let checksumsDownloadURL: URL
}

enum UpdateError: LocalizedError, Equatable, Sendable {
  case invalidReleaseResponse
  case unsupportedTagVersion(String)
  case missingZipAsset
  case missingChecksumsAsset
  case httpError(Int)
  case checksumEntryNotFound(String)
  case checksumMismatch(expected: String, actual: String)
  case extractionFailed(String)
  case invalidBundle(String)
  case codeSignatureInvalid
  case notRunningFromAppBundle
  case appTranslocated
  case installLocationNotWritable(String)
  case helperLaunchFailed(String)

  var errorDescription: String? {
    switch self {
    case .invalidReleaseResponse:
      return "Could not parse GitHub release metadata."
    case .unsupportedTagVersion(let tag):
      return "Release tag '\(tag)' is not a valid version."
    case .missingZipAsset:
      return "Release is missing the macOS ZIP archive."
    case .missingChecksumsAsset:
      return "Release is missing checksums.txt for verification."
    case .httpError(let code):
      return "Update server returned HTTP \(code)."
    case .checksumEntryNotFound(let file):
      return "No SHA-256 entry found for \(file) in checksums.txt."
    case .checksumMismatch:
      return "Downloaded archive failed SHA-256 verification."
    case .extractionFailed(let detail):
      return "Failed to extract update archive: \(detail)"
    case .invalidBundle(let detail):
      return "Downloaded app bundle is invalid: \(detail)"
    case .codeSignatureInvalid:
      return "Downloaded app failed code signature verification."
    case .notRunningFromAppBundle:
      return "Auto-update only works when running from Network Menu Bar.app."
    case .appTranslocated:
      return "Move Network Menu Bar.app to /Applications before updating."
    case .installLocationNotWritable(let dir):
      return "Cannot write to \(dir). Update ZIP revealed in Finder."
    case .helperLaunchFailed(let detail):
      return "Could not start update installer: \(detail)"
    }
  }
}

// MARK: - Download Progress Delegate

private final class DownloadProgressDelegate: NSObject, URLSessionDownloadDelegate,
  @unchecked Sendable
{
  private let onProgress: @Sendable (Double) -> Void

  init(onProgress: @escaping @Sendable (Double) -> Void) {
    self.onProgress = onProgress
  }

  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didFinishDownloadingTo location: URL
  ) {
    // Handled by the async URLSession.download(for:delegate:) return value.
  }

  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64,
    totalBytesExpectedToWrite: Int64
  ) {
    guard totalBytesExpectedToWrite > 0 else { return }
    let fraction = min(max(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite), 0), 1)
    onProgress(fraction)
  }
}

// MARK: - Update Manager

@MainActor
final class UpdateManager: ObservableObject {
  enum State: Equatable {
    case idle
    case checking
    case upToDate
    case available(ReleaseInfo)
    case downloading(progress: Double)
    case verifying
    case installing
    case error(String)

    var isBusy: Bool {
      switch self {
      case .checking, .downloading, .verifying, .installing:
        return true
      case .idle, .upToDate, .available, .error:
        return false
      }
    }
  }

  nonisolated static let expectedBundleIdentifier = "com.ryanhoffman.network-menu-bar"
  nonisolated static let expectedAppBundleName = "Network Menu Bar.app"
  nonisolated static let defaultLatestReleaseURL = URL(
    string: "https://api.github.com/repos/ryan2445/network-menu-bar/releases/latest"
  )!
  nonisolated static let updateURLEnvKey = "NETWORK_MENU_BAR_UPDATE_URL"

  private static let autoCheckDefaultsKey = "automaticallyCheckForUpdates"
  private static let lastCheckDateDefaultsKey = "lastUpdateCheckDate"
  private static let lastETagDefaultsKey = "lastReleaseETag"
  private static let checkIntervalSeconds: TimeInterval = 24 * 60 * 60
  private static let initialCheckDelayNanoseconds: UInt64 = 10 * 1_000_000_000

  @Published private(set) var state: State = .idle
  @Published var automaticallyCheckForUpdates: Bool {
    didSet {
      UserDefaults.standard.set(automaticallyCheckForUpdates, forKey: Self.autoCheckDefaultsKey)
      if automaticallyCheckForUpdates {
        startBackgroundScheduler()
      } else {
        schedulerTask?.cancel()
        schedulerTask = nil
      }
    }
  }
  @Published private(set) var lastCheckDate: Date?

  let currentVersionString: String
  let currentVersion: SemanticVersion

  private var schedulerTask: Task<Void, Never>?
  private var activeTask: Task<Void, Never>?

  init(startScheduler: Bool = true) {
    let rawVersion =
      Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
    self.currentVersionString = rawVersion
    self.currentVersion = SemanticVersion(rawVersion) ?? SemanticVersion(major: 0, minor: 0, patch: 0)

    if UserDefaults.standard.object(forKey: Self.autoCheckDefaultsKey) == nil {
      UserDefaults.standard.set(true, forKey: Self.autoCheckDefaultsKey)
    }
    self.automaticallyCheckForUpdates = UserDefaults.standard.bool(
      forKey: Self.autoCheckDefaultsKey
    )
    self.lastCheckDate =
      UserDefaults.standard.object(forKey: Self.lastCheckDateDefaultsKey) as? Date

    if startScheduler && automaticallyCheckForUpdates {
      startBackgroundScheduler()
    }
  }

  deinit {
    schedulerTask?.cancel()
    activeTask?.cancel()
  }

  // MARK: - Scheduling

  private func startBackgroundScheduler() {
    schedulerTask?.cancel()
    schedulerTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: Self.initialCheckDelayNanoseconds)
      guard !Task.isCancelled else { return }

      while !Task.isCancelled {
        if let self, !self.state.isBusy {
          await self.performCheck(userInitiated: false)
        }
        try? await Task.sleep(nanoseconds: UInt64(Self.checkIntervalSeconds * 1_000_000_000))
      }
    }
  }

  // MARK: - Public Actions

  func checkForUpdates(userInitiated: Bool = true) {
    guard !state.isBusy else { return }
    activeTask?.cancel()
    activeTask = Task { [weak self] in
      await self?.performCheck(userInitiated: userInitiated)
    }
  }

  func installUpdate(_ release: ReleaseInfo) {
    guard !state.isBusy else { return }
    activeTask?.cancel()
    activeTask = Task { [weak self] in
      await self?.performInstall(release)
    }
  }

  // MARK: - Check Implementation

  private var releaseEndpointURL: URL {
    if let override = ProcessInfo.processInfo.environment[Self.updateURLEnvKey],
      let url = URL(string: override)
    {
      return url
    }
    return Self.defaultLatestReleaseURL
  }

  private func performCheck(userInitiated: Bool) async {
    let previousState = state
    if userInitiated {
      state = .checking
    }

    do {
      var request = URLRequest(url: releaseEndpointURL)
      request.timeoutInterval = 20
      request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
      request.setValue(
        "NetworkMenuBar/\(currentVersionString)",
        forHTTPHeaderField: "User-Agent"
      )

      // Use ETag for background checks to avoid consuming GitHub API rate limits.
      if !userInitiated,
        let cachedETag = UserDefaults.standard.string(forKey: Self.lastETagDefaultsKey)
      {
        request.setValue(cachedETag, forHTTPHeaderField: "If-None-Match")
      }

      let (data, response) = try await URLSession.shared.data(for: request)
      guard let http = response as? HTTPURLResponse else {
        throw UpdateError.invalidReleaseResponse
      }

      let now = Date()
      lastCheckDate = now
      UserDefaults.standard.set(now, forKey: Self.lastCheckDateDefaultsKey)

      if http.statusCode == 304 {
        state = previousState == .idle ? .idle : previousState
        return
      }

      guard (200...299).contains(http.statusCode) else {
        throw UpdateError.httpError(http.statusCode)
      }

      if let etag = http.value(forHTTPHeaderField: "ETag") {
        UserDefaults.standard.set(etag, forKey: Self.lastETagDefaultsKey)
      }

      let release = try Self.parseRelease(from: data)
      if release.version > currentVersion {
        state = .available(release)
      } else if userInitiated {
        state = .upToDate
      } else {
        state = .idle
      }
    } catch {
      if userInitiated {
        state = .error(error.localizedDescription)
      } else {
        NSLog("[NetMenuBar] Background update check failed: %@", error.localizedDescription)
        state = previousState
      }
    }
  }

  // MARK: - Download, Verify & Install

  private func performInstall(_ release: ReleaseInfo) async {
    let targetBundleURL = Bundle.main.bundleURL

    // Pre-flight checks before downloading
    guard targetBundleURL.pathExtension == "app" else {
      state = .error(UpdateError.notRunningFromAppBundle.localizedDescription)
      return
    }
    if targetBundleURL.path.contains("/AppTranslocation/") {
      state = .error(UpdateError.appTranslocated.localizedDescription)
      return
    }

    let stagingDir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "network-menu-bar-update-\(UUID().uuidString)",
      isDirectory: true
    )

    var shouldCleanupStaging = true
    defer {
      if shouldCleanupStaging {
        try? FileManager.default.removeItem(at: stagingDir)
      }
    }

    do {
      try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

      state = .downloading(progress: 0)

      // 1. Download checksums.txt
      let checksumsText = try await downloadText(from: release.checksumsDownloadURL)

      // 2. Download ZIP archive with progress reporting
      let zipURL = stagingDir.appendingPathComponent(release.zipAssetName)
      try await downloadFile(from: release.zipDownloadURL, to: zipURL)

      // 3. Verify SHA-256 checksum
      state = .verifying
      try await Task.detached(priority: .userInitiated) {
        try Self.verifyChecksum(
          fileURL: zipURL,
          filename: release.zipAssetName,
          checksumsText: checksumsText
        )
      }.value

      // 4. Extract & validate .app bundle
      let extractDir = stagingDir.appendingPathComponent("extracted", isDirectory: true)
      try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)

      let extractedAppURL = try await Task.detached(priority: .userInitiated) {
        try Self.extractAndValidateBundle(
          zipURL: zipURL,
          extractDir: extractDir,
          expectedVersion: release.version
        )
      }.value

      // 5. Verify target directory is writable; if not, reveal ZIP in Finder as fallback
      let targetParent = targetBundleURL.deletingLastPathComponent()
      guard FileManager.default.isWritableFile(atPath: targetParent.path) else {
        shouldCleanupStaging = false
        NSWorkspace.shared.activateFileViewerSelecting([zipURL])
        throw UpdateError.installLocationNotWritable(targetParent.path)
      }

      // 6. Spawn detached helper to atomically swap bundle and relaunch
      state = .installing
      try Self.launchInstallHelper(
        sourceAppURL: extractedAppURL,
        targetAppURL: targetBundleURL,
        stagingDir: stagingDir
      )
      shouldCleanupStaging = false

      NSApplication.shared.terminate(nil)
    } catch {
      state = .error(error.localizedDescription)
    }
  }

  private func downloadText(from url: URL) async throws -> String {
    var request = URLRequest(url: url)
    request.timeoutInterval = 30
    request.setValue("NetworkMenuBar/\(currentVersionString)", forHTTPHeaderField: "User-Agent")

    let (data, response) = try await URLSession.shared.data(for: request)
    guard let http = response as? HTTPURLResponse else {
      throw UpdateError.invalidReleaseResponse
    }
    guard (200...299).contains(http.statusCode) else {
      throw UpdateError.httpError(http.statusCode)
    }
    guard let text = String(data: data, encoding: .utf8) else {
      throw UpdateError.invalidReleaseResponse
    }
    return text
  }

  private func downloadFile(from url: URL, to destinationURL: URL) async throws {
    var request = URLRequest(url: url)
    request.timeoutInterval = 120
    request.setValue("NetworkMenuBar/\(currentVersionString)", forHTTPHeaderField: "User-Agent")

    let delegate = DownloadProgressDelegate { [weak self] progress in
      Task { @MainActor [weak self] in
        guard let self else { return }
        if case .downloading(let current) = self.state, abs(progress - current) < 0.02,
          progress < 1.0
        {
          return
        }
        self.state = .downloading(progress: progress)
      }
    }

    let (tempURL, response) = try await URLSession.shared.download(for: request, delegate: delegate)
    guard let http = response as? HTTPURLResponse else {
      throw UpdateError.invalidReleaseResponse
    }
    guard (200...299).contains(http.statusCode) else {
      throw UpdateError.httpError(http.statusCode)
    }

    if FileManager.default.fileExists(atPath: destinationURL.path) {
      try FileManager.default.removeItem(at: destinationURL)
    }
    try FileManager.default.moveItem(at: tempURL, to: destinationURL)
  }

  // MARK: - Pure Testable Helpers

  private struct GitHubReleasePayload: Decodable {
    struct Asset: Decodable {
      let name: String
      let browserDownloadURL: URL

      enum CodingKeys: String, CodingKey {
        case name
        case browserDownloadURL = "browser_download_url"
      }
    }

    let tagName: String
    let htmlURL: URL
    let body: String?
    let draft: Bool?
    let assets: [Asset]

    enum CodingKeys: String, CodingKey {
      case tagName = "tag_name"
      case htmlURL = "html_url"
      case body
      case draft
      case assets
    }
  }

  nonisolated static func parseRelease(from data: Data) throws -> ReleaseInfo {
    let payload: GitHubReleasePayload
    do {
      payload = try JSONDecoder().decode(GitHubReleasePayload.self, from: data)
    } catch {
      throw UpdateError.invalidReleaseResponse
    }

    if payload.draft == true {
      throw UpdateError.invalidReleaseResponse
    }

    guard let version = SemanticVersion(payload.tagName) else {
      throw UpdateError.unsupportedTagVersion(payload.tagName)
    }

    let preferredZipName = "NetworkMenuBar-\(version.description).zip"
    let coreZipName = "NetworkMenuBar-\(version.coreString).zip"

    let zipAsset =
      payload.assets.first { $0.name.caseInsensitiveCompare(preferredZipName) == .orderedSame }
      ?? payload.assets.first { $0.name.caseInsensitiveCompare(coreZipName) == .orderedSame }
      ?? payload.assets.first {
        $0.name.caseInsensitiveCompare("NetworkMenuBar.zip") == .orderedSame
      }

    guard let zipAsset else {
      throw UpdateError.missingZipAsset
    }

    guard
      let checksumsAsset = payload.assets.first(where: {
        $0.name.caseInsensitiveCompare("checksums.txt") == .orderedSame
      })
    else {
      throw UpdateError.missingChecksumsAsset
    }

    return ReleaseInfo(
      version: version,
      tagName: payload.tagName,
      htmlURL: payload.htmlURL,
      releaseNotes: payload.body ?? "",
      zipAssetName: zipAsset.name,
      zipDownloadURL: zipAsset.browserDownloadURL,
      checksumsDownloadURL: checksumsAsset.browserDownloadURL
    )
  }

  nonisolated static func parseChecksum(for filename: String, in checksumsText: String) -> String? {
    for rawLine in checksumsText.split(whereSeparator: \.isNewline) {
      let line = rawLine.trimmingCharacters(in: .whitespaces)
      guard !line.isEmpty else { continue }

      let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
      guard parts.count == 2 else { continue }

      let hash = String(parts[0]).lowercased()
      guard hash.count == 64, hash.allSatisfy({ $0.isHexDigit }) else { continue }

      var entryName = String(parts[1]).trimmingCharacters(in: .whitespaces)
      if entryName.hasPrefix("*") {
        entryName.removeFirst()
      }
      if entryName.hasPrefix("./") {
        entryName.removeFirst(2)
      }

      if entryName == filename {
        return hash
      }
    }
    return nil
  }

  nonisolated static func sha256Hex(of fileURL: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: fileURL)
    defer { try? handle.close() }

    var hasher = SHA256()
    while true {
      let chunk = try handle.read(upToCount: 64 * 1024) ?? Data()
      if chunk.isEmpty { break }
      hasher.update(data: chunk)
    }

    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }

  nonisolated static func verifyChecksum(
    fileURL: URL,
    filename: String,
    checksumsText: String
  ) throws {
    guard let expected = parseChecksum(for: filename, in: checksumsText) else {
      throw UpdateError.checksumEntryNotFound(filename)
    }
    let actual = try sha256Hex(of: fileURL)
    guard actual == expected else {
      throw UpdateError.checksumMismatch(expected: expected, actual: actual)
    }
  }

  // MARK: - Bundle Extraction, Validation & Atomic Swap

  nonisolated private static func extractAndValidateBundle(
    zipURL: URL,
    extractDir: URL,
    expectedVersion: SemanticVersion
  ) throws -> URL {
    let ditto = Process()
    ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    ditto.arguments = ["-x", "-k", zipURL.path, extractDir.path]
    let stderrPipe = Pipe()
    ditto.standardError = stderrPipe
    try ditto.run()
    ditto.waitUntilExit()

    guard ditto.terminationStatus == 0 else {
      let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
      let errMsg = String(data: errData, encoding: .utf8)?.trimmingCharacters(
        in: .whitespacesAndNewlines
      )
      throw UpdateError.extractionFailed(errMsg ?? "ditto exited with \(ditto.terminationStatus)")
    }

    let appURL = extractDir.appendingPathComponent(expectedAppBundleName, isDirectory: true)
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: appURL.path, isDirectory: &isDir), isDir.boolValue
    else {
      throw UpdateError.invalidBundle("Missing \(expectedAppBundleName) inside archive.")
    }

    let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
    guard let plistData = try? Data(contentsOf: plistURL),
      let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil)
        as? [String: Any]
    else {
      throw UpdateError.invalidBundle("Could not read Info.plist.")
    }

    let bundleID = plist["CFBundleIdentifier"] as? String
    guard bundleID == expectedBundleIdentifier else {
      throw UpdateError.invalidBundle("Unexpected bundle identifier '\(bundleID ?? "nil")'.")
    }

    if let rawBundleVersion = plist["CFBundleShortVersionString"] as? String,
      let parsedBundleVersion = SemanticVersion(rawBundleVersion),
      parsedBundleVersion != expectedVersion
    {
      throw UpdateError.invalidBundle(
        "Bundle version \(parsedBundleVersion) does not match release \(expectedVersion)."
      )
    }

    let codesign = Process()
    codesign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    codesign.arguments = ["--verify", "--deep", "--strict", appURL.path]
    codesign.standardOutput = FileHandle.nullDevice
    codesign.standardError = FileHandle.nullDevice
    try codesign.run()
    codesign.waitUntilExit()

    guard codesign.terminationStatus == 0 else {
      throw UpdateError.codeSignatureInvalid
    }

    return appURL
  }

  nonisolated private static func launchInstallHelper(
    sourceAppURL: URL,
    targetAppURL: URL,
    stagingDir: URL
  ) throws {
    let scriptURL = stagingDir.appendingPathComponent("apply-update.sh")
    let script = """
      #!/bin/sh
      set -eu
      PID="$1"
      SRC_APP="$2"
      DST_APP="$3"
      STAGING_DIR="$4"
      BACKUP_APP="${DST_APP}.update-backup"

      i=0
      while kill -0 "$PID" 2>/dev/null; do
        i=$((i + 1))
        if [ "$i" -ge 75 ]; then
          exit 1
        fi
        sleep 0.2
      done

      rm -rf "$BACKUP_APP"
      mv "$DST_APP" "$BACKUP_APP"
      if ! mv "$SRC_APP" "$DST_APP" 2>/dev/null; then
        if ! /usr/bin/ditto "$SRC_APP" "$DST_APP"; then
          rm -rf "$DST_APP"
          mv "$BACKUP_APP" "$DST_APP"
          exit 1
        fi
      fi

      rm -rf "$BACKUP_APP"
      /usr/bin/xattr -dr com.apple.quarantine "$DST_APP" 2>/dev/null || true
      /usr/bin/open -n "$DST_APP"
      rm -rf "$STAGING_DIR"
      """

    do {
      try script.write(to: scriptURL, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o755],
        ofItemAtPath: scriptURL.path
      )

      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/bin/sh")
      process.arguments = [
        scriptURL.path,
        String(ProcessInfo.processInfo.processIdentifier),
        sourceAppURL.path,
        targetAppURL.path,
        stagingDir.path,
      ]
      process.standardInput = FileHandle.nullDevice
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      try process.run()
    } catch {
      throw UpdateError.helperLaunchFailed(error.localizedDescription)
    }
  }
}
