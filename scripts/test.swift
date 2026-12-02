import Darwin
import Foundation

// Test 1: Scaling boundary checks
@MainActor
func testScaling() {
  let (bVal, bUnit) = NetworkRateMonitor.scaled(500)
  assert(bUnit == "B/s" && bVal == 500, "Failed 500 B/s")

  let (_, subUnit) = NetworkRateMonitor.scaled(999.9)
  assert(subUnit == "B/s", "Failed 999.9 B/s")

  let (_, kbUnit) = NetworkRateMonitor.scaled(999.999)
  assert(kbUnit == "KB/s", "Failed threshold roll to KB/s, got \(kbUnit)")

  let (mbVal, mbUnit) = NetworkRateMonitor.scaled(5_000_000)
  assert(mbUnit == "MB/s" && mbVal == 5.0, "Failed 5 MB/s")

  let (gbVal, gbUnit) = NetworkRateMonitor.scaled(2_500_000_000)
  assert(gbUnit == "GB/s" && gbVal == 2.5, "Failed 2.5 GB/s")

  print("✓ Scaling tests passed")
}

// Test 2: Interface filtering (exclude VPN tunnels and virtual interfaces)
func testInterfaceFiltering() {
  let upRunning = IFF_UP | IFF_RUNNING
  let ether = UInt8(IFT_ETHER)

  // Physical Ethernet/Wi-Fi interfaces should be counted
  assert(
    NetworkRateMonitor.shouldCountInterface(name: "en0", flags: upRunning, interfaceType: ether),
    "Expected en0 to be counted"
  )
  assert(
    NetworkRateMonitor.shouldCountInterface(name: "en12", flags: upRunning, interfaceType: ether),
    "Expected en12 to be counted"
  )

  // Down or non-running physical interfaces should be excluded
  assert(
    !NetworkRateMonitor.shouldCountInterface(name: "en0", flags: IFF_UP, interfaceType: ether),
    "Expected non-running en0 to be excluded"
  )
  assert(
    !NetworkRateMonitor.shouldCountInterface(name: "en0", flags: IFF_RUNNING, interfaceType: ether),
    "Expected down en0 to be excluded"
  )

  // Loopback should be excluded
  assert(
    !NetworkRateMonitor.shouldCountInterface(
      name: "lo0",
      flags: upRunning | IFF_LOOPBACK,
      interfaceType: UInt8(IFT_LOOP)
    ),
    "Expected lo0 to be excluded"
  )

  // VPN tunnel interfaces should be excluded
  assert(
    !NetworkRateMonitor.shouldCountInterface(
      name: "utun7",
      flags: upRunning | IFF_POINTOPOINT,
      interfaceType: UInt8(IFT_OTHER)
    ),
    "Expected utun7 to be excluded"
  )
  assert(
    !NetworkRateMonitor.shouldCountInterface(
      name: "ipsec0",
      flags: upRunning | IFF_POINTOPOINT,
      interfaceType: UInt8(IFT_OTHER)
    ),
    "Expected ipsec0 to be excluded"
  )
  assert(
    !NetworkRateMonitor.shouldCountInterface(
      name: "ppp0",
      flags: upRunning | IFF_POINTOPOINT,
      interfaceType: UInt8(IFT_PPP)
    ),
    "Expected ppp0 to be excluded"
  )
  assert(
    !NetworkRateMonitor.shouldCountInterface(
      name: "tap0",
      flags: upRunning,
      interfaceType: ether
    ),
    "Expected tap0 to be excluded"
  )

  // Virtual / bridge / P2P interfaces should be excluded
  for virtualName in ["awdl0", "llw0", "ap1", "anpi0", "bridge0", "vmenet0", "feth0", "en", "eno0"] {
    assert(
      !NetworkRateMonitor.shouldCountInterface(
        name: virtualName,
        flags: upRunning,
        interfaceType: virtualName == "bridge0" ? UInt8(IFT_BRIDGE) : ether
      ),
      "Expected \(virtualName) to be excluded"
    )
  }

  print("✓ Interface filtering tests passed")
}

// Test 3: 64-bit kernel interface statistics via NetworkRateMonitor.readTotals()
func testKernelInterfaceStats() {
  let totals = NetworkRateMonitor.readTotals()
  assert(totals.inBytes > 0, "Expected non-zero inBytes on active physical interface")

  // Cross-check against unfiltered active non-loopback sysctl totals:
  // filtered totals must never exceed unfiltered totals (and should be strictly less when VPN utun has traffic).
  var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
  var len: Int = 0
  let res = sysctl(&mib, UInt32(mib.count), nil, &len, nil, 0)
  assert(res == 0 && len > 0, "sysctl NET_RT_IFLIST2 failed")

  let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: len)
  defer { buffer.deallocate() }

  let resData = sysctl(&mib, UInt32(mib.count), buffer, &len, nil, 0)
  assert(resData == 0, "sysctl buffer populate failed")

  var unfilteredIn: UInt64 = 0
  var unfilteredOut: UInt64 = 0
  var vpnBytes: UInt64 = 0
  var cursor = buffer
  let end = buffer + len

  while cursor + MemoryLayout<if_msghdr2>.size <= end {
    let msg = cursor.withMemoryRebound(to: if_msghdr2.self, capacity: 1) { $0.pointee }
    let msgLen = Int(msg.ifm_msglen)
    guard msgLen > 0, cursor + msgLen <= end else { break }

    if msg.ifm_type == RTM_IFINFO2 {
      let flags = Int32(msg.ifm_flags)
      let isUp = (flags & IFF_UP) != 0
      let isRunning = (flags & IFF_RUNNING) != 0
      let isLoopback = (flags & IFF_LOOPBACK) != 0

      if isUp && isRunning && !isLoopback {
        unfilteredIn &+= msg.ifm_data.ifi_ibytes
        unfilteredOut &+= msg.ifm_data.ifi_obytes
        if (flags & IFF_POINTOPOINT) != 0 {
          vpnBytes &+= msg.ifm_data.ifi_ibytes
        }
      }
    }
    cursor += msgLen
  }

  assert(totals.inBytes <= unfilteredIn, "Filtered inBytes should not exceed unfiltered total")
  if vpnBytes > 0 {
    assert(totals.inBytes < unfilteredIn, "Expected VPN tunnel bytes to be excluded from totals")
  }
  print("✓ 64-bit Kernel Interface Stats query passed (In: \(totals.inBytes), Out: \(totals.outBytes))")
}

// Test 4: SemanticVersion parsing & comparison
func testSemanticVersion() {
  let v10 = SemanticVersion("1.0")
  let v100 = SemanticVersion("1.0.0")
  let v101 = SemanticVersion("v1.0.1")
  let v120 = SemanticVersion("1.2.0")
  let v1100 = SemanticVersion("1.10.0")
  let v200Beta = SemanticVersion("v2.0.0-beta.1")
  let v200 = SemanticVersion("2.0.0")
  let v200Build = SemanticVersion("2.0.0+20261201")

  assert(v10 != nil && v100 != nil && v10 == v100, "1.0 should equal 1.0.0")
  assert(v100! < v101!, "1.0.0 should be < 1.0.1")
  assert(v120! < v1100!, "1.2.0 should be < 1.10.0")
  assert(v200Beta! < v200!, "2.0.0-beta.1 should be < 2.0.0")
  assert(v200! == v200Build!, "Build metadata should be ignored in equality")
  assert(SemanticVersion("") == nil, "Empty string should fail")
  assert(SemanticVersion("abc") == nil, "Non-numeric string should fail")
  assert(SemanticVersion("1") == nil, "Single component should fail")
  assert(SemanticVersion("1.2.3.4") == nil, "Four components should fail")
  assert(SemanticVersion("1.2.3-") == nil, "Empty prerelease should fail")

  print("✓ SemanticVersion tests passed")
}

// Test 5: GitHub Release JSON parsing & asset matching
func testReleaseParsing() {
  let json = """
    {
      "tag_name": "v1.2.0",
      "html_url": "https://github.com/ryan2445/network-menu-bar/releases/tag/v1.2.0",
      "body": "Bug fixes and auto-updates.",
      "draft": false,
      "assets": [
        {
          "name": "NetworkMenuBar-1.2.0.dmg",
          "browser_download_url": "https://example.com/NetworkMenuBar-1.2.0.dmg"
        },
        {
          "name": "NetworkMenuBar-1.2.0.zip",
          "browser_download_url": "https://example.com/NetworkMenuBar-1.2.0.zip"
        },
        {
          "name": "checksums.txt",
          "browser_download_url": "https://example.com/checksums.txt"
        }
      ]
    }
    """

  let release = try! UpdateManager.parseRelease(from: Data(json.utf8))
  assert(release.version == SemanticVersion("1.2.0")!, "Expected version 1.2.0")
  assert(release.zipAssetName == "NetworkMenuBar-1.2.0.zip", "Expected versioned ZIP asset")
  assert(
    release.checksumsDownloadURL.absoluteString == "https://example.com/checksums.txt",
    "Expected checksums.txt URL"
  )

  // Missing checksums.txt should fail closed
  let missingChecksumsJSON = """
    {
      "tag_name": "v1.2.0",
      "html_url": "https://github.com/ryan2445/network-menu-bar/releases/tag/v1.2.0",
      "body": "",
      "draft": false,
      "assets": [
        {
          "name": "NetworkMenuBar-1.2.0.zip",
          "browser_download_url": "https://example.com/NetworkMenuBar-1.2.0.zip"
        }
      ]
    }
    """
  do {
    _ = try UpdateManager.parseRelease(from: Data(missingChecksumsJSON.utf8))
    assertionFailure("Expected missingChecksumsAsset error")
  } catch let err as UpdateError {
    assert(err == .missingChecksumsAsset, "Unexpected error: \(err)")
  } catch {
    assertionFailure("Unexpected non-UpdateError: \(error)")
  }

  print("✓ Release JSON parsing tests passed")
}

// Test 6: Checksum parsing & SHA-256 verification
func testChecksumVerification() {
  let tmpFile = FileManager.default.temporaryDirectory.appendingPathComponent(
    "nmb-checksum-test-\(UUID().uuidString).bin"
  )
  defer { try? FileManager.default.removeItem(at: tmpFile) }

  let sampleData = Data("network-menu-bar-update-payload".utf8)
  try! sampleData.write(to: tmpFile)

  let computedHash = try! UpdateManager.sha256Hex(of: tmpFile)
  assert(computedHash.count == 64, "SHA-256 hex should be 64 characters")

  let checksumsText = """
    0000000000000000000000000000000000000000000000000000000000000000  NetworkMenuBar-1.2.0.dmg
    \(computedHash)  NetworkMenuBar-1.2.0.zip
    """

  // Valid match
  try! UpdateManager.verifyChecksum(
    fileURL: tmpFile,
    filename: "NetworkMenuBar-1.2.0.zip",
    checksumsText: checksumsText
  )

  // Mismatch must throw
  let badChecksums =
    "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff  NetworkMenuBar-1.2.0.zip\n"
  do {
    try UpdateManager.verifyChecksum(
      fileURL: tmpFile,
      filename: "NetworkMenuBar-1.2.0.zip",
      checksumsText: badChecksums
    )
    assertionFailure("Expected checksumMismatch error")
  } catch let err as UpdateError {
    if case .checksumMismatch = err {
      // expected
    } else {
      assertionFailure("Expected checksumMismatch, got \(err)")
    }
  } catch {
    assertionFailure("Unexpected error: \(error)")
  }

  // Missing entry must throw
  do {
    try UpdateManager.verifyChecksum(
      fileURL: tmpFile,
      filename: "NetworkMenuBar-9.9.9.zip",
      checksumsText: checksumsText
    )
    assertionFailure("Expected checksumEntryNotFound error")
  } catch let err as UpdateError {
    assert(err == .checksumEntryNotFound("NetworkMenuBar-9.9.9.zip"), "Unexpected error: \(err)")
  } catch {
    assertionFailure("Unexpected error: \(error)")
  }

  print("✓ Checksum verification tests passed")
}

@main
@MainActor
struct TestRunner {
  static func main() {
    testScaling()
    testInterfaceFiltering()
    testKernelInterfaceStats()
    testSemanticVersion()
    testReleaseParsing()
    testChecksumVerification()
    print("All unit tests passed successfully!")
  }
}
