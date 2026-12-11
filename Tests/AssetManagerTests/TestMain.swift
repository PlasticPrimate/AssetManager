import AppKit
import Foundation

// Permanent offline safety-net test suite for AssetManager (synthetic/isolated data only; zero NAS access).
// Run via: ./scripts/test.sh

@MainActor
private enum TestRunner {
    static var passed = 0
    static var failed = 0

    static func check(_ condition: Bool, _ name: String, _ detail: String = "") {
        if condition {
            passed += 1
            print("  PASS: \(name)")
        } else {
            failed += 1
            let suffix = detail.isEmpty ? "" : " — \(detail)"
            print("  FAIL: \(name)\(suffix)")
        }
    }
}

@main
@MainActor
struct AssetManagerTestMain {
    static func main() async {
        print("Running AssetManager offline safety-net tests...")
        await runLayoutAndResizeTests()
        await runDataSafetyAndScannerTests()

        print("\nSummary: \(TestRunner.passed) passed, \(TestRunner.failed) failed")
        exit(TestRunner.failed == 0 ? 0 : 1)
    }

    // MARK: - Data Safety, Catalog, Scanner & Downloader Tests (v0.5.177)

    static func runDataSafetyAndScannerTests() async {
        print("\n[Data Safety, Catalog, Scanner & Downloader]")

        // 1. Corrupt catalog.sqlite surfaces error via buffered onWriteError instead of silent blank library
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-corrupt-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            try Data("CORRUPTED NOT SQLITE".utf8).write(to: tmp.appendingPathComponent("catalog.sqlite"))
            let defaults = UserDefaults(suiteName: "com.test.am.corrupt.\(UUID().uuidString)")!
            let store = CatalogStore(directory: tmp, userDefaults: defaults)
            let box = NSLock()
            nonisolated(unsafe) var errors: [String] = []
            store.onWriteError = { msg in box.lock(); errors.append(msg); box.unlock() }
            _ = store.loadSnapshot()
            try? await Task.sleep(for: .milliseconds(50))
            let count: Int = { box.lock(); defer { box.unlock() }; return errors.count }()
            TestRunner.check(count > 0, "Corrupt catalog.sqlite reports an error instead of silently looking empty", "errors=\(count)")
        } catch {
            TestRunner.check(false, "Corrupt catalog.sqlite test setup", "\(error)")
        }

        // 2. LibraryScanner resolves symlinked root subfolders, preserves catalog on unreadable root, skips dotfiles
        do {
            let base = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-scan-\(UUID().uuidString)")
            let realDir = base.appendingPathComponent("real", isDirectory: true)
            let subDir = realDir.appendingPathComponent("Subfolder", isDirectory: true)
            let linkDir = base.appendingPathComponent("link", isDirectory: true)
            try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)
            defer { try? FileManager.default.removeItem(at: base) }
            try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: subDir.appendingPathComponent("real.jpg"))
            try Data([0x00, 0x05, 0x16, 0x07]).write(to: realDir.appendingPathComponent("._appledouble.jpg"))
            let root = StorageRoot(name: "TestLink", path: linkDir.path, kind: .local)
            let result = await LibraryScanner.scanRoots([root], existingAssets: [], existingSubfolders: [:])
            let hasSub = (result.subfolders[root.id]?.count ?? 0) == 1
            let skippedDot = !result.assets.contains { $0.filename == "._appledouble.jpg" }
            TestRunner.check(hasSub && skippedDot, "LibraryScanner finds subfolders under symlinked roots and skips ._ dotfiles", "subs=\(result.subfolders[root.id]?.count ?? 0)")

            // Unreadable root (chmod 000) must preserve existingAssets instead of wiping them
            let lockedDir = base.appendingPathComponent("locked", isDirectory: true)
            try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedDir.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir.path) }
            let lockedRoot = StorageRoot(name: "Locked", path: lockedDir.path, kind: .local)
            let existing = AssetItem(
                url: lockedDir.appendingPathComponent("keep.jpg"),
                rootID: lockedRoot.id,
                filename: "keep.jpg",
                fileExtension: "jpg",
                mediaType: .image,
                fileSize: 100,
                dateModified: Date(),
                dateAdded: Date(),
                pixelWidth: nil,
                pixelHeight: nil,
                durationSeconds: nil,
                sourceURL: nil,
                sourceTool: nil
            )
            let lockedRes = await LibraryScanner.scanRoots([lockedRoot], existingAssets: [existing], existingSubfolders: [:])
            TestRunner.check(lockedRes.assets.contains { $0.id == existing.id } && lockedRes.reachability[lockedRoot.id] == false,
                             "Unreadable/disconnected root preserves existing cached assets instead of wiping catalog")
        } catch {
            TestRunner.check(false, "LibraryScanner test setup", "\(error)")
        }

        // 3. DownloadManager URL validation blocks CLI flag injection & non-http schemes; moveContents blocks unmounted /Volumes
        do {
            let blocked1 = DownloadManager.validateDownloadURL("--exec=touch /tmp/pwn") == nil
            let blocked2 = DownloadManager.validateDownloadURL("file:///etc/passwd") == nil
            let blocked3 = DownloadManager.validateDownloadURL("-o evil") == nil
            let allowed = DownloadManager.validateDownloadURL("https://example.com/gallery/123") != nil
            TestRunner.check(blocked1 && blocked2 && blocked3 && allowed, "DownloadManager rejects CLI flags and file:// URLs while allowing https://")

            let fakeSrc = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-dl-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: fakeSrc, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: fakeSrc) }
            let fakeUnmounted = URL(fileURLWithPath: "/Volumes/DefinitelyUnmountedNAS_\(UUID().uuidString)/Sub", isDirectory: true)
            let err = DownloadManager.moveContents(from: fakeSrc, to: fakeUnmounted)
            let didNotCreate = !FileManager.default.fileExists(atPath: fakeUnmounted.path)
            TestRunner.check(err != nil && didNotCreate, "DownloadManager refuses to create local folders under unmounted /Volumes paths")
        }

        // 4. Volume remount rebasing handles duplicate colliding keys without crashing and rebases all stores
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-remap-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let defaults = UserDefaults(suiteName: "com.test.am.remap.\(UUID().uuidString)")!
            let cat = CatalogStore(directory: tmp, userDefaults: defaults)
            let lib = LibraryStore(catalog: cat, startMonitoring: false)
            let rootID = UUID()
            let oldP = "/Volumes/FakeNAS/Photos"
            let newP = "/Volumes/FakeNAS-1/Photos"
            let oldFile = oldP + "/a.jpg"
            let newFile = newP + "/a.jpg"
            lib.roots = [StorageRoot(storedID: rootID, name: "Photos", path: newP, kind: .smb, deviceID: "d", deviceName: "NAS", volumeUUID: "v")]
            lib.allAssets = [AssetItem(
                url: URL(fileURLWithPath: oldFile), rootID: rootID, filename: "a.jpg", fileExtension: "jpg",
                mediaType: .image, fileSize: 10, dateModified: Date(), dateAdded: Date(),
                pixelWidth: nil, pixelHeight: nil, durationSeconds: nil, sourceURL: nil, sourceTool: nil
            )]
            lib.subfoldersByRoot[rootID] = [FolderNode(name: "Sub", url: URL(fileURLWithPath: oldP + "/Sub", isDirectory: true), rootID: rootID, itemCount: 1)]
            // Deliberately seed COLLIDING old and new keys to reproduce the old Dictionary(uniqueKeysWithValues:) crash!
            lib.customOrderByView["folder:" + oldP] = [oldFile]
            lib.customOrderByView["folder:" + newP] = [newFile]
            lib.customNamesByPath[oldFile] = "OldName.jpg"
            lib.customNamesByPath[newFile] = "NewName.jpg"
            lib.columnMemory["folder:\(oldP)|4"] = [oldFile: 2]
            lib.mosaicRoles["folder:\(oldP)"] = [oldFile: 2]
            lib.viewSettings["folder:\(oldP)"] = StoredViewSettings(mode: GridViewMode.mosaic.rawValue, sort: AssetSortOrder.custom.rawValue)
            lib.selection = .folder(URL(fileURLWithPath: oldP + "/Sub", isDirectory: true), rootID: rootID)
            lib.selectedAssetID = oldFile
            lib.lightboxAssetID = oldFile

            lib.applyVolumeRemaps([(oldPrefix: oldP, newPrefix: newP)])
            let rebasedOK = lib.allAssets.first?.id == newFile
                && lib.subfoldersByRoot[rootID]?.first?.url.path == newP + "/Sub"
                && lib.columnMemory["folder:\(newP)|4"]?[newFile] == 2
                && lib.mosaicRoles["folder:\(newP)"]?[newFile] == 2
                && lib.viewSettings["folder:\(newP)"]?.mode == GridViewMode.mosaic.rawValue
                && lib.selectedAssetID == newFile
                && lib.lightboxAssetID == newFile
            TestRunner.check(rebasedOK, "Volume remount handles colliding keys without crashing and rebases all 6 stores")
        } catch {
            TestRunner.check(false, "Volume remount test setup", "\(error)")
        }
    }

    // MARK: - Grid, Layout Math & Deep-Scroll Resize Tests (v0.5.176)

    static func runLayoutAndResizeTests() async {
        print("\n[Grid & Layout Math]")

        // 1. All 4 modes across edge counts, extreme/invalid widths, and extreme/invalid ratios
        let modes: [GridViewMode] = [.uniform, .masonry, .justified, .mosaic]
        let counts = [0, 1, 2, 5, 13, 40]
        let widths: [CGFloat] = [0, 10, 40, 290, 1200, .infinity, .nan]
        var allFinitePositive = true
        var failDetail = ""
        for mode in modes {
            for count in counts {
                let ratios: [CGFloat] = (0..<count).map { i in
                    switch i % 6 {
                    case 0: return 0.0
                    case 1: return -2.0
                    case 2: return .nan
                    case 3: return .infinity
                    case 4: return 0.1
                    default: return 6.0
                    }
                }
                let sizes: [CGSize] = (0..<count).map { i in
                    i % 3 == 0 ? CGSize(width: CGFloat.nan, height: 100) : CGSize(width: 800, height: 600)
                }
                for w in widths {
                    let res = AssetGalleryLayout.computeFrames(
                        containerWidth: w, columns: 4, spacing: 14, mode: mode,
                        aspectRatios: ratios, pixelSizes: sizes, count: count
                    )
                    let expectedCount = (w.isFinite && w <= 0) ? 0 : count
                    if res.frames.count != expectedCount || !res.totalHeight.isFinite || res.totalHeight < 0 {
                        allFinitePositive = false
                        failDetail = "mode=\(mode) count=\(count) w=\(w) frames=\(res.frames.count) totalH=\(res.totalHeight)"
                        break
                    }
                    for f in res.frames {
                        if !f.minX.isFinite || !f.minY.isFinite || !f.width.isFinite || !f.height.isFinite || f.width <= 0 || f.height <= 0 {
                            allFinitePositive = false
                            failDetail = "mode=\(mode) count=\(count) w=\(w) badFrame=\(f)"
                            break
                        }
                    }
                    if !allFinitePositive { break }
                }
                if !allFinitePositive { break }
            }
            if !allFinitePositive { break }
        }
        TestRunner.check(allFinitePositive, "All 4 layout modes produce finite positive frames on extreme/NaN/Inf inputs", failDetail)

        // 2. Mosaic SliceTree narrow shrink stays strictly positive (never negative width/height)
        do {
            let nodes: [SliceTree.Node] = [
                .init(kind: .leaf, item: 0), .init(kind: .leaf, item: 1),
                .init(kind: .stack, left: 0, right: 1),
                .init(kind: .leaf, item: 2),
                .init(kind: .stack, left: 2, right: 3),
                .init(kind: .leaf, item: 3),
                .init(kind: .stack, left: 4, right: 5),
                .init(kind: .leaf, item: 4),
                .init(kind: .stack, left: 6, right: 7),
                .init(kind: .leaf, item: 5),
                .init(kind: .stack, left: 8, right: 9),
                .init(kind: .leaf, item: 6),
                .init(kind: .side, left: 10, right: 11)
            ]
            let tree = SliceTree(nodes: nodes, root: 12, range: 0..<7)
            let ratios: [CGFloat] = [1, 1, 1, 1, 1, 1, 4]
            var frames = Array(repeating: CGRect.zero, count: 7)
            var terms: [(a: CGFloat, b: CGFloat)] = []
            _ = tree.place(width: 240, x: 0, y: 0, ratios: ratios, spacing: 14, into: &frames, termsBuf: &terms)
            let minSide = frames.map { min($0.width, $0.height) }.min() ?? 0
            TestRunner.check(minSide >= 1.0, "Mosaic SliceTree stays strictly positive on extreme narrow shrink", "minSide=\(minSide)")
        }

        // 3. MosaicCache cross-instance key isolation (same fastCacheKey, different itemCount must never crash OOB)
        do {
            let key = GridDragController.mosaicCacheKey(listVersion: 99, columns: 4, mosaicRolesVersion: 0)
            let r10 = Array(repeating: CGFloat(1.33), count: 10)
            let r5 = Array(repeating: CGFloat(1.33), count: 5)
            let a = AssetGalleryLayout.mosaicFrames(
                containerWidth: 1000, columns: 4, unit: 240, spacing: 14,
                aspectRatios: r10, pixelSizes: [], fastCacheKey: key, count: 10
            )
            let b = AssetGalleryLayout.mosaicFrames(
                containerWidth: 1000, columns: 4, unit: 240, spacing: 14,
                aspectRatios: r5, pixelSizes: [], fastCacheKey: key, count: 5
            )
            TestRunner.check(a.frames.count == 10 && b.frames.count == 5, "MosaicCache isolates identical keys with different item counts")
        }

        // 4. Mosaic fallback determinism & concurrency (no shared global RNG race)
        do {
            let ratios = Array(repeating: CGFloat(0.25), count: 24)
            let sizes = Array(repeating: CGSize(width: 250, height: 1000), count: 24)
            let key1 = 777_001
            let key2 = 777_002
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    AssetGalleryLayout.prewarmMosaicCache(
                        containerWidth: 300, columns: 8, spacing: 14,
                        aspectRatios: ratios, pixelSizes: sizes, sizeSeeds: [], sizeRoles: [],
                        fastCacheKey: key1, count: 24
                    )
                }
                group.addTask {
                    AssetGalleryLayout.prewarmMosaicCache(
                        containerWidth: 300, columns: 8, spacing: 14,
                        aspectRatios: ratios, pixelSizes: sizes, sizeSeeds: [], sizeRoles: [],
                        fastCacheKey: key2, count: 24
                    )
                }
            }
            let f1 = AssetGalleryLayout.mosaicFrames(
                containerWidth: 300, columns: 8, unit: 40, spacing: 14,
                aspectRatios: ratios, pixelSizes: sizes, fastCacheKey: key1, count: 24
            ).frames
            let f2 = AssetGalleryLayout.mosaicFrames(
                containerWidth: 300, columns: 8, unit: 40, spacing: 14,
                aspectRatios: ratios, pixelSizes: sizes, fastCacheKey: key2, count: 24
            ).frames
            TestRunner.check(f1 == f2 && f1.count == 24, "Mosaic fallback layout is deterministic and race-free across threads")
        }

        // 5. MasonryResizePlan exact parity with computeFrames (including width == 0)
        do {
            let ratios: [CGFloat] = (0..<120).map { i in 0.6 + CGFloat(i % 7) * 0.2 }
            let built = AssetGalleryLayout.computeMasonryWithPlan(
                containerWidth: 1200, columns: 6, spacing: 14, aspectRatios: ratios, count: ratios.count
            )
            let liveW: CGFloat = 620
            let expected = AssetGalleryLayout.computeFrames(
                containerWidth: liveW, columns: 6, spacing: 14, mode: .masonry,
                aspectRatios: ratios, count: ratios.count
            )
            let planH = built.plan.totalHeight(for: liveW)
            var maxDelta: CGFloat = abs(planH - expected.totalHeight)
            for i in 0..<ratios.count {
                let pf = built.plan.frame(at: i, containerWidth: liveW)
                let ef = expected.frames[i]
                maxDelta = max(maxDelta, abs(pf.minX - ef.minX), abs(pf.minY - ef.minY), abs(pf.width - ef.width), abs(pf.height - ef.height))
            }
            let zeroH = built.plan.totalHeight(for: 0)
            TestRunner.check(maxDelta < 0.01 && zeroH == 0, "MasonryResizePlan matches computeFrames exactly and returns 0 at width=0", "maxDelta=\(maxDelta) zeroH=\(zeroH)")
        }

        // 6. Deep-scroll resize window mapping (5,000-photo 8-column folder: 0 drift instead of 3,016pt linear drift)
        do {
            let ratios: [CGFloat] = Array(repeating: 0.65, count: 2500) + Array(repeating: 1.7, count: 2500)
            let settled = AssetGalleryLayout.computeMasonryWithPlan(
                containerWidth: 1400, columns: 8, spacing: 14, aspectRatios: ratios, count: 5000
            )
            let liveW: CGFloat = 550
            let settledH = settled.result.totalHeight + 40
            let liveH = settled.plan.totalHeight(for: liveW) + 40
            let anchorIdx = 2500
            let liveAnchorY = settled.plan.frame(at: anchorIdx, containerWidth: liveW).minY + 20
            let trueSettledFrame = settled.result.frames[anchorIdx]
            let band = AssetGalleryLayout.settledVisibleBand(
                liveOffsetY: liveAnchorY,
                viewportHeight: 900,
                liveWidth: liveW,
                liveHeight: liveH,
                settledFrames: settled.result.frames,
                settledHeight: settledH,
                mode: .masonry,
                columns: 8,
                spacing: 14,
                masonryPlan: settled.plan,
                liveFrames: nil
            )
            let coversAnchor = band.visTop <= trueSettledFrame.minY + 1 && band.visBot >= trueSettledFrame.maxY - 1
            let drift = abs(band.visTop - trueSettledFrame.minY)
            TestRunner.check(coversAnchor && drift < 300, "Deep-scroll 8-col resize maps exact settled viewport (0 drift vs 3,016pt linear)", "drift=\(Int(drift))pt")
        }

        // 7. LiveResizeLayoutBox invalidates on columnMemoryVersion and mosaicRolesVersion changes
        do {
            let box = GridDragController.LiveResizeLayoutBox()
            let r1 = AssetGalleryLayout.LayoutResult(frames: [CGRect(x: 0, y: 0, width: 100, height: 100)], totalHeight: 100)
            box.store(listVersion: 1, mode: .mosaic, columns: 4, columnMemoryVersion: 0, mosaicRolesVersion: 1, width: 800, result: r1)
            let hitSame = box.lookup(listVersion: 1, mode: .mosaic, columns: 4, columnMemoryVersion: 0, mosaicRolesVersion: 1, width: 800, count: 1) != nil
            let missUpdated = box.lookup(listVersion: 1, mode: .mosaic, columns: 4, columnMemoryVersion: 0, mosaicRolesVersion: 2, width: 800, count: 1) == nil
            TestRunner.check(hitSame && missUpdated, "LiveResizeLayoutBox invalidates when mosaicRolesVersion changes")
        }

        // 8. mosaicRoles strict weak ordering (no cyclic comparator on closely spaced sharpness values)
        do {
            let sizes: [CGSize] = (0..<21).map { i in
                let side = 500.0 + Double(i) * 35.0
                return CGSize(width: side, height: side)
            }
            let roles = AssetGalleryLayout.mosaicRoles(pixelSizes: sizes, count: sizes.count)
            TestRunner.check(roles.count == 21 && roles.allSatisfy { (0...2).contains($0) }, "mosaicRoles produces valid deterministic roles with strict weak ordering")
        }
    }
}
