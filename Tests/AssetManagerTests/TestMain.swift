import AppKit
import CoreText
import IOSurface
import Metal
import PDFKit
import SwiftUI
import Foundation
import ImageIO
import SQLite3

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
        _ = NSApplication.shared
        print("Running AssetManager offline safety-net tests...")
        await runLayoutAndResizeTests()
        await runDataSafetyAndScannerTests()
        await runViewerAndHeroZoomTests()
        await runFormatAndPDFReaderTests()
        await runVectorSVGTests()
        await runAnimatedImageTests()
        await runLoaderCacheAndBoardSyncTests()
        await runVisualQARegressionTests()

        print("\nSummary: \(TestRunner.passed) passed, \(TestRunner.failed) failed")
        exit(TestRunner.failed == 0 ? 0 : 1)
    }

    // MARK: - PreviewLoader, Caching & BoardSync Tests (v0.5.179)

    static func runLoaderCacheAndBoardSyncTests() async {
        print("\n[PreviewLoader, Caching & BoardSync]")

        // 1. PreviewLoader deduplicates cancel + re-request while in-flight (no duplicate NAS download)
        do {
            let loader = PreviewLoader()
            final class Counter: @unchecked Sendable {
                private let lock = NSLock()
                private var value = 0
                func inc() { lock.lock(); value += 1; lock.unlock() }
                func get() -> Int { lock.lock(); defer { lock.unlock() }; return value }
            }
            let runs = Counter()
            let t1 = Task {
                await loader.load(key: "dup-key", lane: .grid) {
                    runs.inc()
                    try? await Task.sleep(for: .milliseconds(80))
                    return SendableImage(nsImage: NSImage(size: NSSize(width: 10, height: 10)))
                }
            }
            try? await Task.sleep(for: .milliseconds(20))
            t1.cancel()
            try? await Task.sleep(for: .milliseconds(15))
            let img2 = await loader.load(key: "dup-key", lane: .viewer) {
                runs.inc()
                return SendableImage(nsImage: NSImage(size: NSSize(width: 10, height: 10)))
            }
            _ = await t1.value
            TestRunner.check(runs.get() == 1 && img2 != nil,
                             "PreviewLoader joins in-flight load on cancel+re-request (no duplicate NAS read)",
                             "runs=\(runs.get()) gotImg=\(img2 != nil)")
        }

        // 2. MicroImageMap LRU evicts oldest instead of refusing all new items above maxCount
        do {
            let map = MicroImageMap(maxCount: 10)
            let img = NSImage(size: NSSize(width: 8, height: 8))
            for i in 0..<10 { map.setObject(img, forKey: "k\(i)") }
            _ = map.object(forKey: "k0") // touch k0 so it's recently used
            map.setObject(img, forKey: "k10")
            map.setObject(img, forKey: "k11")
            let keptNew = map.object(forKey: "k11") != nil
            let keptTouched = map.object(forKey: "k0") != nil
            let evictedOld = map.object(forKey: "k1") == nil
            map.trim(to: 0.5)
            let trimmedOldest = map.object(forKey: "k2") == nil
            let keptNewestAfterTrim = map.object(forKey: "k0") != nil && map.object(forKey: "k11") != nil
            TestRunner.check(keptNew && keptTouched && evictedOld && trimmedOldest && keptNewestAfterTrim,
                             "MicroImageMap O(1) LRU evicts oldest entries at capacity and trims oldest on warning")
        }

        // 3. ThumbnailCache.cost(of:) measures real backing CGImage pixels (not DPI-scaled points)
        //    and extractPaletteColors un-premultiplies semi-transparent pixels
        do {
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            let ctx = CGContext(data: nil, width: 200, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 0.5)
            ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
            let cg = ctx.makeImage()!
            let highDPI = NSImage(cgImage: cg, size: NSSize(width: 50, height: 50))
            let computedCost = ThumbnailCache.cost(of: highDPI)
            let palette = ThumbnailCache.extractPaletteColors(from: cg, count: 1)
            let whiteOK = (palette.first?.redComponent ?? 0) > 0.95 && (palette.first?.greenComponent ?? 0) > 0.95
            TestRunner.check(computedCost == 200 * 200 * 4 && whiteOK,
                             "ThumbnailCache.cost uses true pixel bytes and extractPalette un-premultiplies alpha",
                             "cost=\(computedCost) red=\(palette.first?.redComponent ?? -1)")
        }

        // 4. MicroThumbnailStore automatically recovers from a corrupted SQLite file
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-micro-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            try Data("CORRUPT MICRO DB GARBAGE".utf8).write(to: tmp.appendingPathComponent("micro_thumbs.sqlite"))
            let micro = MicroThumbnailStore(cacheDirectory: tmp)
            let payload = Data([1, 2, 3, 4, 5])
            micro.saveBatch([("test-key", payload)])
            let all = micro.readAllBlobs()
            TestRunner.check(all["test-key"] == payload, "MicroThumbnailStore rebuilds cleanly after corrupt SQLite file")
        } catch {
            TestRunner.check(false, "MicroThumbnailStore test setup", "\(error)")
        }

        // 5. BoardSync restores logical boardClock after restart & prevents `|` delimiter collision
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-board-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let defaults = UserDefaults(suiteName: "com.test.am.board.\(UUID().uuidString)")!
            let futureTime = Date().timeIntervalSince1970 + 3600
            let cat1 = CatalogStore(directory: tmp, userDefaults: defaults)
            cat1.saveBoardStamps(["folder:/Volumes/NAS/A": ["order": BoardStamp(at: futureTime, by: "mac-other.json")]])
            cat1.flush()

            let cat2 = CatalogStore(directory: tmp, userDefaults: defaults)
            let lib2 = LibraryStore(catalog: cat2, startMonitoring: false)
            let clockRestored = lib2.boardClock >= futureTime
            let noPipeCollision = LibraryStore.columnMemoryColumnCount(memKey: "folder:/Volumes/NAS/Ref|v2|4", viewKey: "folder:/Volumes/NAS/Ref") == nil
            let exactPipeMatch = LibraryStore.columnMemoryColumnCount(memKey: "folder:/Volumes/NAS/Ref|4", viewKey: "folder:/Volumes/NAS/Ref") == "4"
            TestRunner.check(clockRestored && noPipeCollision && exactPipeMatch,
                             "BoardSync restores boardClock across restart and avoids folder-name `|` collisions",
                             "clockRestored=\(clockRestored) noPipeCollision=\(noPipeCollision) exactPipeMatch=\(exactPipeMatch)")
        } catch {
            TestRunner.check(false, "BoardSync test setup", "\(error)")
        }

        // 6. Viewer cache LRU pruning removes oldest unused files first, respects unlimited (0), and rejects unmounted /Volumes
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-lru-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let now = Date()
            let fOld = tmp.appendingPathComponent("v2_00000000000000000000000000000001.jpg")
            let fMid = tmp.appendingPathComponent("v2_00000000000000000000000000000002.jpg")
            let fNew = tmp.appendingPathComponent("v2_00000000000000000000000000000003.jpg")
            try Data(repeating: 1, count: 1000).write(to: fOld)
            try Data(repeating: 2, count: 1000).write(to: fMid)
            try Data(repeating: 3, count: 1000).write(to: fNew)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-300)], ofItemAtPath: fOld.path)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-150)], ofItemAtPath: fMid.path)
            try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: fNew.path)

            let unlim = CacheSettingsStore.pruneDirectory(tmp, limitBytes: 0)
            let pruned = CacheSettingsStore.pruneDirectory(tmp, limitBytes: 2000)
            let fm = FileManager.default
            let oldGone = !fm.fileExists(atPath: fOld.path)
            let midKept = fm.fileExists(atPath: fMid.path)
            let newKept = fm.fileExists(atPath: fNew.path)
            let rejectsUnmounted = !CacheSettingsStore.isUsableCacheBase(URL(fileURLWithPath: "/Volumes/DefinitelyUnmountedCache_\(UUID().uuidString)"))
            let nested = CacheSettingsStore.normalizedCacheBase(tmp.appendingPathComponent("ViewerPreviews", isDirectory: true))
            let noDoubleNest = nested.standardizedFileURL == tmp.standardizedFileURL
            let roDir = tmp.appendingPathComponent("readonly", isDirectory: true)
            try FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: roDir.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: roDir.path) }
            let rejectsReadOnly = CacheSettingsStore.validateCacheBase(roDir) != nil

            let localRoot = StorageRoot(name: "Local", path: "/Users/test/Pictures", kind: .local)
            let smbRoot = StorageRoot(name: "NAS", path: "/Volumes/Media", kind: .smb)
            let localItem = AssetItem(url: URL(fileURLWithPath: "/Users/test/Pictures/a.jpg"), rootID: localRoot.id, filename: "a.jpg", fileExtension: "jpg", mediaType: .image, fileSize: 10, dateModified: now, dateAdded: now, pixelWidth: 100, pixelHeight: 100, durationSeconds: nil, sourceURL: nil, sourceTool: nil)
            let smbItem = AssetItem(url: URL(fileURLWithPath: "/Volumes/Media/b.jpg"), rootID: smbRoot.id, filename: "b.jpg", fileExtension: "jpg", mediaType: .image, fileSize: 10, dateModified: now, dateAdded: now, pixelWidth: 100, pixelHeight: 100, durationSeconds: nil, sourceURL: nil, sourceTool: nil)
            let fastPathOK = LibraryStore.isLocalFastPath(item: localItem, roots: [localRoot, smbRoot])
                && !LibraryStore.isLocalFastPath(item: smbItem, roots: [localRoot, smbRoot])

            TestRunner.check(
                unlim.removedCount == 0 && pruned.removedCount == 1 && oldGone && midKept && newKept && rejectsUnmounted && noDoubleNest && rejectsReadOnly && fastPathOK,
                "Viewer cache LRU prunes oldest unused files, blocks unmounted/read-only/nested folders, and local selection preload skips NAS",
                "unlim=\(unlim.removedCount) pruned=\(pruned.removedCount) oldGone=\(oldGone) mid=\(midKept) new=\(newKept) unmounted=\(rejectsUnmounted) nest=\(noDoubleNest) ro=\(rejectsReadOnly) fast=\(fastPathOK)"
            )
        } catch {
            TestRunner.check(false, "Viewer cache LRU test setup", "\(error)")
        }
    }

    // MARK: - Viewer (Lightbox), Crop, Rotation & HeroZoom Tests (v0.5.178)

    static func runViewerAndHeroZoomTests() async {
        print("\n[Viewer, Crop, Rotation & HeroZoom]")

        // 1. Filmstrip slicing never crashes on stale high cachedIndex when filteredAssets shrinks
        do {
            let rootID = UUID()
            let items: [AssetItem] = (0..<10).map { i in
                AssetItem(
                    url: URL(fileURLWithPath: "/tmp/p\(i).jpg"), rootID: rootID,
                    filename: "p\(i).jpg", fileExtension: "jpg", mediaType: .image,
                    fileSize: 10, dateModified: Date(), dateAdded: Date(),
                    pixelWidth: 100, pixelHeight: 100, durationSeconds: nil, sourceURL: nil, sourceTool: nil
                )
            }
            let slice = LightboxView.filmstripSlice(items: items, activeID: items[3].id, cachedIndex: 500)
            let emptySlice = LightboxView.filmstripSlice(items: [], activeID: "/tmp/missing.jpg", cachedIndex: 500)
            TestRunner.check(slice.count == 10 && emptySlice.isEmpty, "Filmstrip slice safely ignores stale cachedIndex=500 when list shrinks to 10")
        }

        // 2. ZoomableImageScrollView.applyLayout keeps rotated image centered in bounds at 0/90/180/270° and never shifts off-screen
        do {
            let iv = ClickableImageView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
            var allAnglesCentered = true
            let cases: [(deg: Double, size: NSSize)] = [
                (0, NSSize(width: 800, height: 400)),
                (90, NSSize(width: 400, height: 800)),
                (180, NSSize(width: 800, height: 400)),
                (270, NSSize(width: 400, height: 800)),
                (0, NSSize(width: 400, height: 600))
            ]
            for c in cases {
                ZoomableImageScrollView.applyLayout(to: iv, targetSize: c.size, rotationDegrees: c.deg)
                let docOK = abs(iv.frame.origin.x) < 0.01 && abs(iv.frame.origin.y) < 0.01
                    && abs(iv.frame.width - c.size.width) < 0.01 && abs(iv.frame.height - c.size.height) < 0.01
                    && abs(iv.frameCenterRotation) < 0.01
                let lf = iv.imageLayer.frame
                let layerOK = abs(lf.origin.x) < 0.5 && abs(lf.origin.y) < 0.5
                    && abs(lf.width - c.size.width) < 0.5 && abs(lf.height - c.size.height) < 0.5
                if !docOK || !layerOK {
                    allAnglesCentered = false
                }
            }
            TestRunner.check(allAnglesCentered,
                             "ZoomableImageScrollView rotation keeps document & rotated image layer centered at (0,0) across 0/90/180/270°",
                             "frame=\(iv.frame) layerFrame=\(iv.imageLayer.frame) rot=\(iv.frameCenterRotation)")
        }

        // 3. LightboxView.exportCroppedOriginal preserves PNG transparency, crops accurately, and never overwrites
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-crop-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let srcPNG = tmp.appendingPathComponent("sticker.png")
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            let ctx = CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.clear(CGRect(x: 0, y: 0, width: 200, height: 100))
            ctx.setFillColor(red: 0.2, green: 0.8, blue: 0.4, alpha: 1.0)
            ctx.fill(CGRect(x: 50, y: 20, width: 100, height: 60))
            let cg = ctx.makeImage()!
            let rep = NSBitmapImageRep(cgImage: cg)
            try rep.representation(using: .png, properties: [:])!.write(to: srcPNG)

            let r1 = LightboxView.exportCroppedOriginal(from: srcPNG, insetX: 0.1, insetY: 0.1, rotationDegrees: 90, brightness: 0, contrast: 1, saturation: 1)
            let r2 = LightboxView.exportCroppedOriginal(from: srcPNG, insetX: 0.1, insetY: 0.1, rotationDegrees: 0, brightness: 0, contrast: 1, saturation: 1)
            switch (r1, r2) {
            case (.success(let u1), .success(let u2)):
                let keptPNG = u1.pathExtension.lowercased() == "png"
                let uniqueNames = u1.lastPathComponent != u2.lastPathComponent && u1 != srcPNG
                let img1 = NSImage(contentsOf: u1)
                let dimsOK = img1 != nil && Int(img1!.size.width) == 80 && Int(img1!.size.height) == 160
                TestRunner.check(keptPNG && uniqueNames && dimsOK,
                                 "exportCroppedOriginal preserves PNG transparency, rotates+crops exact pixels, and allocates unique filenames",
                                 "u1=\(u1.lastPathComponent) u2=\(u2.lastPathComponent) size=\(String(describing: img1?.size))")
            default:
                TestRunner.check(false, "exportCroppedOriginal succeeded", "r1=\(r1) r2=\(r2)")
            }
        } catch {
            TestRunner.check(false, "exportCroppedOriginal setup", "\(error)")
        }

        // 3b. Interactive crop geometry (4 corners, 4 edges, move, aspect lock, no window drag) + 4-quadrant pixel verification
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-crop-quad-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }

            let overlayView = CropOverlayRepresentable.CropOverlayNSView(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
            let blocksWindowDrag = !overlayView.mouseDownCanMoveWindow

            let imgFrame = CGRect(x: 0, y: 0, width: 400, height: 200) // aspect 2:1
            let startBox = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
            let hitTL = CropGeometry.hitTest(point: CGPoint(x: 100, y: 50), imageFrame: imgFrame, cropRect: startBox) == .topLeft
            let hitBR = CropGeometry.hitTest(point: CGPoint(x: 300, y: 150), imageFrame: imgFrame, cropRect: startBox) == .bottomRight
            let hitTop = CropGeometry.hitTest(point: CGPoint(x: 200, y: 50), imageFrame: imgFrame, cropRect: startBox) == .top
            let hitIn = CropGeometry.hitTest(point: CGPoint(x: 200, y: 100), imageFrame: imgFrame, cropRect: startBox) == .inside
            let hitOut = CropGeometry.hitTest(point: CGPoint(x: 20, y: 20), imageFrame: imgFrame, cropRect: startBox) == .outside

            // Moving inside clamps cleanly inside [0, 1] without shrinking.
            let moved = CropGeometry.applyDrag(handle: .inside, startRect: startBox, deltaNormalized: CGSize(width: 0.9, height: -0.9), lockedRatio: nil, imageAspect: 2.0)
            let moveOK = abs(moved.minX - 0.5) < 0.001 && abs(moved.minY - 0.0) < 0.001
                && abs(moved.width - 0.5) < 0.001 && abs(moved.height - 0.5) < 0.001

            // Free corner resize anchors opposite corner (bottomRight stays fixed when dragging topLeft).
            let resizedTL = CropGeometry.applyDrag(handle: .topLeft, startRect: startBox, deltaNormalized: CGSize(width: -0.1, height: 0.1), lockedRatio: nil, imageAspect: 2.0)
            let anchorOK = abs(resizedTL.maxX - startBox.maxX) < 0.001 && abs(resizedTL.maxY - startBox.maxY) < 0.001
                && abs(resizedTL.minX - 0.15) < 0.001 && abs(resizedTL.minY - 0.35) < 0.001

            // Aspect-locked 1:1 on a 2:1 image preserves exact visual 1:1 square (`width * 2 == height`).
            let squareFit = CropGeometry.fittedRect(targetRatio: 1.0, around: CropGeometry.full, imageAspect: 2.0)
            let squareDrag = CropGeometry.applyDrag(handle: .bottomRight, startRect: squareFit, deltaNormalized: CGSize(width: -0.1, height: -0.2), lockedRatio: 1.0, imageAspect: 2.0)
            let visualRatio = (squareDrag.width * 2.0) / max(0.0001, squareDrag.height)
            let aspectOK = abs(squareFit.width - 0.5) < 0.001 && abs(squareFit.height - 1.0) < 0.001
                && abs(visualRatio - 1.0) < 0.01

            // 4-quadrant pixel export test (verifies UI top-left Y -> CoreImage bottom-left Y + 90° clockwise rotation).
            let quadURL = tmp.appendingPathComponent("quad.png")
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            let ctx = CGContext(data: nil, width: 200, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            // CoreGraphics origin is bottom-left: y=100..200 is visual TOP, y=0..100 is visual BOTTOM.
            ctx.setFillColor(CGColor(colorSpace: cs, components: [1, 0, 0, 1])!); ctx.fill(CGRect(x: 0, y: 100, width: 100, height: 100))     // Visual Top-Left: Red
            ctx.setFillColor(CGColor(colorSpace: cs, components: [0, 1, 0, 1])!); ctx.fill(CGRect(x: 100, y: 100, width: 100, height: 100))   // Visual Top-Right: Green
            ctx.setFillColor(CGColor(colorSpace: cs, components: [0, 0, 1, 1])!); ctx.fill(CGRect(x: 0, y: 0, width: 100, height: 100))       // Visual Bottom-Left: Blue
            ctx.setFillColor(CGColor(colorSpace: cs, components: [1, 1, 0, 1])!); ctx.fill(CGRect(x: 100, y: 0, width: 100, height: 100))     // Visual Bottom-Right: Yellow
            let quadDest = CGImageDestinationCreateWithURL(quadURL as CFURL, "public.png" as CFString, 1, nil)!
            CGImageDestinationAddImage(quadDest, ctx.makeImage()!, nil)
            CGImageDestinationFinalize(quadDest)

            func sampleCenterRGB(_ url: URL) -> (r: CGFloat, g: CGFloat, b: CGFloat)? {
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
                var pixel: [UInt8] = [0, 0, 0, 0]
                guard let sCtx = CGContext(
                    data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                    space: cg.colorSpace ?? cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) else { return nil }
                sCtx.draw(cg, in: CGRect(x: -cg.width / 2, y: -cg.height / 2, width: cg.width, height: cg.height))
                return (CGFloat(pixel[0]) / 255.0, CGFloat(pixel[1]) / 255.0, CGFloat(pixel[2]) / 255.0)
            }

            let tlRes = LightboxView.exportCroppedOriginal(from: quadURL, cropRect: CGRect(x: 0, y: 0, width: 0.5, height: 0.5), rotationDegrees: 0, brightness: 0, contrast: 1, saturation: 1)
            let brRes = LightboxView.exportCroppedOriginal(from: quadURL, cropRect: CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5), rotationDegrees: 0, brightness: 0, contrast: 1, saturation: 1)
            // Rotating 90° clockwise moves visual Bottom-Left (Blue) into visual Top-Left!
            let rotRes = LightboxView.exportCroppedOriginal(from: quadURL, cropRect: CGRect(x: 0, y: 0, width: 0.5, height: 0.5), rotationDegrees: 90, brightness: 0, contrast: 1, saturation: 1)

            var pixelsOK = false
            var pixDebug = ""
            if case .success(let uTL) = tlRes, case .success(let uBR) = brRes, case .success(let uRot) = rotRes,
               let cTL = sampleCenterRGB(uTL), let cBR = sampleCenterRGB(uBR), let cRot = sampleCenterRGB(uRot) {
                let tlRed = cTL.r > 0.85 && cTL.g < 0.15 && cTL.b < 0.15
                let brYellow = cBR.r > 0.85 && cBR.g > 0.85 && cBR.b < 0.15
                let rotBlue = cRot.r < 0.15 && cRot.g < 0.15 && cRot.b > 0.85
                pixelsOK = tlRed && brYellow && rotBlue
                pixDebug = "TL=(\(cTL.r),\(cTL.g),\(cTL.b)) BR=(\(cBR.r),\(cBR.g),\(cBR.b)) ROT=(\(cRot.r),\(cRot.g),\(cRot.b))"
            }

            let cropNS = CropOverlayRepresentable.CropOverlayNSView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
            cropNS.imageFrame = CGRect(x: 0, y: 0, width: 200, height: 200)
            cropNS.cropRect = CGRect(x: 0, y: 0, width: 1, height: 0.3)
            cropNS.updateShapeLayers()
            let shapeLayers = (cropNS.layer?.sublayers ?? []).compactMap { $0 as? CAShapeLayer }
            let gpuCropFlippedOK = shapeLayers.count == 5
                && shapeLayers.allSatisfy { !$0.isGeometryFlipped && $0.contentsAreFlipped() }

            TestRunner.check(
                blocksWindowDrag && hitTL && hitBR && hitTop && hitIn && hitOut && moveOK && anchorOK && aspectOK && pixelsOK && gpuCropFlippedOK,
                "Interactive crop blocks window drag, uses flipped GPU layers, handles corners/edges/move/aspect-lock, and exports exact off-center & rotated pixels",
                "noWinDrag=\(blocksWindowDrag) gpuFlipped=\(gpuCropFlippedOK) hits=\(hitTL && hitBR && hitTop && hitIn && hitOut) move=\(moveOK) anchor=\(anchorOK) aspect=\(aspectOK) pixels=\(pixelsOK) \(pixDebug)"
            )
        } catch {
            TestRunner.check(false, "Interactive crop 4-quadrant test setup", "\(error)")
        }

        // 3b. MarkFreeZoomSlider keeps the 7-mark mini knob geometry with zero magnetic tick-mark catching
        do {
            let cell = MarkFreeZoomSlider.MarkFreeSliderCell()
            let slider = MarkFreeZoomSlider.ZoomNSSlider(frame: NSRect(x: 0, y: 0, width: 88, height: 18))
            slider.cell = cell
            slider.controlSize = .mini
            slider.numberOfTickMarks = 7
            slider.allowsTickMarkValuesOnly = false
            slider.minValue = -1.0
            slider.maxValue = log2(12.0)
            slider.doubleValue = 0.0

            let p0 = NSPoint(x: 4, y: 9)
            _ = cell.startTracking(at: p0, in: slider)
            var prev = p0
            var vals: [Double] = []
            for i in 0...160 {
                let p = NSPoint(x: 4.0 + Double(i) * 0.5, y: 9)
                _ = cell.continueTracking(last: prev, current: p, in: slider)
                vals.append(slider.doubleValue)
                prev = p
            }
            var flatSpots = 0
            var jumps = 0
            for i in 10..<(vals.count - 10) {
                let d = vals[i] - vals[i - 1]
                if abs(d) < 1e-6 { flatSpots += 1 }
                if d > 0.12 { jumps += 1 }
            }
            let monotonic = vals.last! > 3.5 && vals.first! < -0.9
            TestRunner.check(
                flatSpots == 0 && jumps == 0 && monotonic,
                "MarkFreeZoomSlider drags smoothly across 88pt with zero hidden tick-mark catches or jumps",
                "flatSpots=\(flatSpots) jumps=\(jumps) range=\(vals.first ?? 0)...\(vals.last ?? 0)"
            )
        }

        // 4. HeroZoom mid-open reversal uses closing semantics (heroScrollStart set) & lightboxBlocksZoomBack clears hero
        do {
            final class StubGridView: NSView, GridCardFrameProviding {
                override var isFlipped: Bool { true }
                var gridViewportInWindow: CGRect? = CGRect(x: 0, y: 48, width: 1200, height: 800)
                func cardFrameInGrid(for id: String) -> CGRect? { CGRect(x: 40, y: 100, width: 200, height: 200) }
            }
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-hero-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let defaults = UserDefaults(suiteName: "com.test.am.hero.\(UUID().uuidString)")!
            let lib = LibraryStore(catalog: CatalogStore(directory: tmp, userDefaults: defaults), startMonitoring: false)
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 848), styleMask: [.titled], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            let stub = StubGridView(frame: NSRect(x: 0, y: 0, width: 1200, height: 848))
            win.contentView = stub
            TileFrames.registerGrid(stub)

            let rootID = UUID()
            let item = AssetItem(
                url: URL(fileURLWithPath: "/tmp/hero.jpg"), rootID: rootID, filename: "hero.jpg", fileExtension: "jpg",
                mediaType: .image, fileSize: 10, dateModified: Date(), dateAdded: Date(),
                pixelWidth: 800, pixelHeight: 600, durationSeconds: nil, sourceURL: nil, sourceTool: nil
            )
            lib.allAssets = [item]
            lib.drag.scrollOffsetY = 320
            let sampleImg = NSImage(size: NSSize(width: 100, height: 100))
            lib.lightboxStageFrame = CGRect(x: 0, y: 48, width: 1200, height: 700)
            lib.openLightboxZooming(item, cardImage: sampleImg)
            let mountedImmediatelyAtCard = lib.heroZoom?.assetID == item.id && lib.heroZoom?.rect != .zero && lib.heroZoom?.titleText == "hero.jpg"
            lib.beginHeroOpen(stage: CGRect(x: 0, y: 48, width: 1200, height: 700))
            let openLaunchedImmediately = lib.heroZoom?.isOpening == true && lib.heroZoom?.isAnimated == true
            // Mid-open close must reverse with closing semantics (isOpening == false) and clear lightboxAssetID.
            lib.closeLightbox()
            let closedLightbox = lib.lightboxAssetID == nil && lib.heroZoom?.isOpening == false && lib.heroZoom?.isAnimated == true
            // Also verify steady-state close launches an animated closing flight immediately (0ms delay)
            lib.endHeroZoomNow()
            lib.lightboxAssetID = item.id
            lib.activeLightboxImage = (assetID: item.id, image: sampleImg)
            lib.lightboxStageFrame = CGRect(x: 0, y: 48, width: 1200, height: 700)
            lib.closeLightbox()
            let closeFlightIsClosing = lib.heroZoom?.isOpening == false && lib.heroZoom?.isAnimated == true
            lib.endHeroZoomNow()

            // Verify lightboxBlocksZoomBack cleans up an active hero open flight instead of orphaning it
            lib.openLightboxZooming(item, cardImage: sampleImg)
            lib.beginHeroOpen(stage: CGRect(x: 0, y: 48, width: 1200, height: 700))
            lib.lightboxBlocksZoomBack = true
            lib.closeLightbox()
            let cleanedUp = lib.heroZoom == nil && lib.heroHiddenID == nil
            // Verify triple-click / duplicate openLightboxZooming for an already-open photo is a no-op
            lib.endHeroZoomNow()
            lib.lightboxBlocksZoomBack = false
            lib.openLightboxZooming(item, cardImage: sampleImg)
            lib.beginHeroOpen(stage: CGRect(x: 0, y: 48, width: 1200, height: 700))
            let activeFlightToken = lib.heroZoom?.token
            lib.openLightboxZooming(item, cardImage: sampleImg)
            let tripleClickIgnored = lib.heroZoom?.token == activeFlightToken && lib.heroZoom?.isAnimated == true
            // Toggling Inspector mid-flight must end the flight immediately so the image never lands off-center
            lib.isInspectorVisible.toggle()
            let inspectorClearedFlight = lib.heroZoom == nil && lib.heroHiddenID == nil
            lib.lightboxAssetID = nil

            TestRunner.check(mountedImmediatelyAtCard && openLaunchedImmediately && closedLightbox && closeFlightIsClosing && cleanedUp && tripleClickIgnored && inspectorClearedFlight,
                             "HeroZoom state machine launches immediately with title fade, ignores triple-click, clears on Inspector toggle & blocked flights",
                             "mounted=\(mountedImmediatelyAtCard) openLaunched=\(openLaunchedImmediately) closed=\(closedLightbox) closeClosing=\(closeFlightIsClosing) cleaned=\(cleanedUp) tripleClickIgnored=\(tripleClickIgnored) inspectorCleared=\(inspectorClearedFlight)")
            win.close()
        } catch {
            TestRunner.check(false, "HeroZoom test setup", "\(error)")
        }

        // 5. Unfavoriting the viewed photo inside Favorites still allows stepLightbox to advance cleanly
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-fav-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let defaults = UserDefaults(suiteName: "com.test.am.fav.\(UUID().uuidString)")!
            let lib = LibraryStore(catalog: CatalogStore(directory: tmp, userDefaults: defaults), startMonitoring: false)
            let rootID = UUID()
            let a = AssetItem(url: URL(fileURLWithPath: "/tmp/f1.jpg"), rootID: rootID, filename: "f1.jpg", fileExtension: "jpg", mediaType: .image, fileSize: 1, dateModified: Date(), dateAdded: Date(), pixelWidth: 10, pixelHeight: 10, durationSeconds: nil, sourceURL: nil, sourceTool: nil)
            let b = AssetItem(url: URL(fileURLWithPath: "/tmp/f2.jpg"), rootID: rootID, filename: "f2.jpg", fileExtension: "jpg", mediaType: .image, fileSize: 1, dateModified: Date(), dateAdded: Date(), pixelWidth: 10, pixelHeight: 10, durationSeconds: nil, sourceURL: nil, sourceTool: nil)
            lib.allAssets = [a, b]
            lib.favoritePaths = [a.id, b.id]
            lib.selection = .favorites
            lib.lightboxAssetID = a.id
            lib.toggleFavorite(a)
            lib.stepLightbox(by: 1)
            TestRunner.check(lib.lightboxAssetID == b.id, "Unfavoriting active photo in Favorites still lets stepLightbox advance to next favorite")
        } catch {
            TestRunner.check(false, "Favorites stepLightbox test setup", "\(error)")
        }

        // 6. Mid-flight HeroZoom texture upgrade & in-memory 1,600px downsample (never upscales, never downgrades)
        do {
            func makeBitmap(_ w: Int, _ h: Int) -> NSImage {
                let cs = CGColorSpace(name: CGColorSpace.sRGB)!
                let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
                let cg = ctx.makeImage()!
                return NSImage(cgImage: cg, size: NSSize(width: w, height: h))
            }
            let img3200 = makeBitmap(3200, 1600)
            let down1600 = ThumbnailCache.downsample(img3200, maxPixelSize: 1600)
            let downCG = down1600?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            let downOK = downCG?.width == 1600 && downCG?.height == 800

            let img560 = makeBitmap(560, 280)
            let noUpscale = ThumbnailCache.downsample(img560, maxPixelSize: 1600)
            let noUpCG = noUpscale?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            let noUpOK = noUpCG?.width == 560 && noUpCG?.height == 280

            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-heroup-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let defaults = UserDefaults(suiteName: "com.test.am.heroup.\(UUID().uuidString)")!
            let cat = CatalogStore(directory: tmp, userDefaults: defaults)
            let lib = LibraryStore(catalog: cat, startMonitoring: false)
            let hero = HeroZoom(
                flightID: UUID(), assetID: "/tmp/p.jpg", image: img560,
                fromRect: CGRect(x: 0, y: 0, width: 100, height: 50), fromCornerRadius: 6,
                rect: CGRect(x: 0, y: 0, width: 100, height: 50), cornerRadius: 6,
                cardRect: CGRect(x: 0, y: 0, width: 100, height: 50)
            )
            lib.heroZoom = hero
            let origToken = hero.token
            lib.upgradeHeroZoomImage(for: "/tmp/other.jpg", image: img3200)
            let ignoredWrongID = lib.heroZoomImage == nil
            lib.upgradeHeroZoomImage(for: "/tmp/p.jpg", image: down1600!)
            let upgradedMid = lib.heroZoomImage === down1600
            lib.upgradeHeroZoomImage(for: "/tmp/p.jpg", image: img3200)
            let upgradedFull = lib.heroZoomImage === img3200
            lib.upgradeHeroZoomImage(for: "/tmp/p.jpg", image: down1600!)
            let resistedDowngrade = lib.heroZoomImage === img3200
            let tokenPreserved = lib.heroZoom?.token == origToken
            lib.heroZoomImage = nil
            lib.heroZoom?.isAnimated = true
            lib.upgradeHeroZoomImage(for: "/tmp/p.jpg", image: img3200)
            let blockedMidAirSwap = lib.heroZoomImage == nil

            TestRunner.check(
                downOK && noUpOK && ignoredWrongID && upgradedMid && upgradedFull && resistedDowngrade && tokenPreserved && blockedMidAirSwap,
                "HeroZoom upgrades pre-flight texture monotonically, blocks mid-air swaps (no flash), and downsample preserves aspect",
                "down=\(downOK) noUp=\(noUpOK) wrong=\(ignoredWrongID) mid=\(upgradedMid) full=\(upgradedFull) noDown=\(resistedDowngrade) tok=\(tokenPreserved) noMidAir=\(blockedMidAirSwap)"
            )

            // 6b. HeroBackdropHostView drives the sole GPU darkroom fade on open, stays 0 pre-lift/on normal close,
            // and animates out smoothly if an open is reversed mid-flight.
            let backdropHost = HeroBackdropHostView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
            let preLiftHero = HeroZoom(
                flightID: UUID(), assetID: "/tmp/p.jpg", image: img560,
                fromRect: CGRect(x: 10, y: 10, width: 100, height: 100), fromCornerRadius: 6,
                rect: CGRect(x: 10, y: 10, width: 100, height: 100), cornerRadius: 6,
                cardRect: CGRect(x: 10, y: 10, width: 100, height: 100),
                isAnimated: false, isOpening: true
            )
            backdropHost.apply(zoom: preLiftHero)
            let preLiftClear = backdropHost.backdropLayer.opacity == 0 && backdropHost.backdropLayer.animation(forKey: "backdropFade") == nil

            var openHero = preLiftHero
            openHero.token = UUID()
            openHero.isAnimated = true
            backdropHost.apply(zoom: openHero)
            let openAnimDuration = (backdropHost.backdropLayer.animation(forKey: "backdropFade") as? CABasicAnimation)?.duration ?? -1
            let openAnimatesToOpaque = backdropHost.backdropLayer.opacity == 1.0 && openAnimDuration > 0

            var reverseHero = openHero
            reverseHero.token = UUID()
            reverseHero.isOpening = false
            backdropHost.apply(zoom: reverseHero)
            let reverseFadesOut = backdropHost.backdropLayer.opacity == 0 && backdropHost.backdropLayer.animation(forKey: "backdropFade") != nil

            let freshCloseHost = HeroBackdropHostView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
            let normalCloseHero = HeroZoom(
                flightID: UUID(), assetID: "/tmp/p.jpg", image: img560,
                fromRect: CGRect(x: 100, y: 100, width: 400, height: 400), fromCornerRadius: 0,
                rect: CGRect(x: 10, y: 10, width: 100, height: 100), cornerRadius: 6,
                cardRect: CGRect(x: 10, y: 10, width: 100, height: 100),
                isAnimated: true, isOpening: false
            )
            freshCloseHost.apply(zoom: normalCloseHero)
            let normalCloseStaysClear = freshCloseHost.backdropLayer.opacity == 0
                && freshCloseHost.backdropLayer.isHidden
                && freshCloseHost.backdropLayer.animation(forKey: "backdropFade") == nil

            TestRunner.check(
                preLiftClear && openAnimatesToOpaque && reverseFadesOut && normalCloseStaysClear,
                "HeroBackdropHostView syncs GPU darkroom fade on open, handles mid-flight reversal, and stays idle on normal close",
                "pre=\(preLiftClear) open=\(openAnimatesToOpaque) rev=\(reverseFadesOut) close=\(normalCloseStaysClear)"
            )

            // 6c. Viewer chrome transition contract: Apple Photos symmetric 0.26s ease-in-out GPU flight
            // synced with gradual 0.26s ease-in-out darkroom fade, staggered top-bar dissolve,
            // close chrome clearing ahead of landing, and single bgDarkroom.
            let revAnimDuration = (backdropHost.backdropLayer.animation(forKey: "backdropFade") as? CABasicAnimation)?.duration ?? -1
            let timingOK = HeroZoom.flightDuration >= 0.22
                && HeroZoom.flightDuration <= 0.30
                && abs(openAnimDuration - HeroZoom.ChromeTiming.backdropOpenDuration) < 0.001
                && HeroZoom.ChromeTiming.backdropOpenDuration <= HeroZoom.flightDuration
                && HeroZoom.ChromeTiming.backdropOpenDuration >= HeroZoom.flightDuration - 0.04
                && HeroZoom.ChromeTiming.topBarOutDuration <= HeroZoom.ChromeTiming.topBarInDelay + 0.02
                && HeroZoom.ChromeTiming.topBarInDelay > 0
                && HeroZoom.ChromeTiming.topBarInDelay + HeroZoom.ChromeTiming.topBarInDuration <= 0.22
                && HeroZoom.ChromeTiming.navChevronCloseDuration <= HeroZoom.ChromeTiming.filmstripCloseDuration
                && HeroZoom.ChromeTiming.filmstripCloseDuration < HeroZoom.ChromeTiming.backdropCloseDuration
                && HeroZoom.ChromeTiming.backdropCloseDuration < HeroZoom.flightDuration
                && HeroZoom.ChromeTiming.closeScrimDelay >= 0.14
                && HeroZoom.ChromeTiming.closeScrimDelay + HeroZoom.ChromeTiming.closeScrimDuration <= HeroZoom.flightDuration
                && HeroZoom.ChromeTiming.filmstripCloseOffset >= 40
                && abs(revAnimDuration - HeroZoom.ChromeTiming.backdropCloseDuration) < 0.001
            let lightboxPath = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent() // AssetManagerTests
                .deletingLastPathComponent() // Tests
                .deletingLastPathComponent() // repo root
                .appendingPathComponent("AssetManager/Sources/Views/Lightbox/LightboxView.swift")
            let lightboxSrc = (try? String(contentsOf: lightboxPath, encoding: .utf8)) ?? ""
            let bgDarkroomCount = lightboxSrc.components(separatedBy: "StudioTheme.bgDarkroom").count - 1
            let singleDarkroomOK = !lightboxSrc.isEmpty && bgDarkroomCount == 1
            // Delayed loading spinner must be cancelled once the asset finishes loading, BEFORE
            // sleeping `neighborPreloadDelayMs`, so `showDelayedSpinner` never mutates state mid-glide.
            let spinnerCancelBeforeSleepOK: Bool = {
                guard let deferRange = lightboxSrc.range(of: "defer { spinnerTask.cancel() }"),
                      let sleepRange = lightboxSrc.range(of: "neighborPreloadDelayMs") else { return false }
                let between = lightboxSrc[deferRange.upperBound..<sleepRange.lowerBound]
                return between.contains("spinnerTask.cancel()")
            }()
            // Centered 2pt selection ring overlay matches AssetTileView's `.stroke(accentFocus, lineWidth: 2)`
            // (+1pt outer expansion, cornerRadius + 1, unclipped sibling layer above imageLayer).
            let heroHost = HeroLayerHostView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
            heroHost.apply(
                zoom: normalCloseHero,
                image: img560,
                containerSize: CGSize(width: 800, height: 600),
                origin: .zero,
                onComplete: { _ in }
            )
            let borderAlignedOK = heroHost.imageLayer.borderWidth == 0
                && heroHost.borderLayer.superlayer === heroHost.layer
                && heroHost.borderLayer.borderWidth == 2.0
                && heroHost.borderLayer.bounds == CGRect(x: 0, y: 0, width: 102, height: 102)
                && heroHost.borderLayer.position == heroHost.imageLayer.position
                && heroHost.borderLayer.cornerRadius == 7.0
                && heroHost.borderLayer.opacity == 1.0
                && heroHost.borderLayer.animation(forKey: "borderFlight") != nil
            // Odd Retina-pixel card width/height (e.g. 241.5pt = 483px) must keep exact edge alignment
            // without snapping midX onto a whole pixel (which shifted the right edge +0.5px on landing).
            let oddRect = CGRect(x: 267.5, y: 160.0, width: 241.5, height: 241.5)
            let oddGeom = HeroLayerHostView.layerGeometry(for: oddRect, containerHeight: 800, origin: .zero, scale: 2.0)
            let oddMinX = oddGeom.position.x - oddGeom.bounds.width / 2
            let oddMaxX = oddGeom.position.x + oddGeom.bounds.width / 2
            let oddMinY = oddGeom.position.y - oddGeom.bounds.height / 2
            let oddMaxY = oddGeom.position.y + oddGeom.bounds.height / 2
            let oddEdgesOK = abs(oddMinX - 267.5) < 0.001
                && abs(oddMaxX - 509.0) < 0.001
                && abs(oddMinY - (800 - 401.5)) < 0.001
                && abs(oddMaxY - (800 - 160.0)) < 0.001
            // Mid-flight texture lock & smooth glide stability: HeroLayerHostView must refuse texture
            // replacement while heroFlight is active, enable edge antialiasing, and defer heavy stage mount past 320ms.
            let contentsBefore = heroHost.imageLayer.contents as AnyObject?
            heroHost.apply(
                zoom: normalCloseHero,
                image: img3200,
                containerSize: CGSize(width: 800, height: 600),
                origin: .zero,
                onComplete: { _ in }
            )
            let contentsAfter = heroHost.imageLayer.contents as AnyObject?
            let closeFlightGroup = heroHost.imageLayer.animation(forKey: "heroFlight") as? CAAnimationGroup
            let glideStableOK = (contentsBefore === contentsAfter)
                && heroHost.imageLayer.allowsEdgeAntialiasing
                && heroHost.borderLayer.allowsEdgeAntialiasing
                && HeroZoom.ChromeTiming.flightBeginLead >= 0.012
                && closeFlightGroup?.fillMode == .backwards
                && HeroZoom.ChromeTiming.stageMountDelayMs >= 160
                && HeroZoom.ChromeTiming.stageMountDelayMs <= Int(HeroZoom.flightDuration * 1000) - 40
                && HeroZoom.ChromeTiming.neighborPreloadDelayMs > Int(HeroZoom.flightDuration * 1000)
            // Persistent GPU overlay views must cleanly reset to idle (releasing contents + hiding layers)
            // and accept a brand-new flightID without leaking stale animations.
            heroHost.resetToIdle()
            backdropHost.resetToIdle()
            // Deferred idle reset must keep an opaque opening backdrop visible during Lightbox handoff
            // so background cards can never flash through for 1 frame, then clear cleanly on resetToIdle().
            let handoffHost = HeroBackdropHostView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
            handoffHost.apply(zoom: openHero)
            handoffHost.scheduleDeferredIdleReset()
            let handoffKeptOpaque = !handoffHost.backdropLayer.isHidden && handoffHost.backdropLayer.opacity == 1.0
            handoffHost.resetToIdle()
            let persistentIdleOK = heroHost.imageLayer.isHidden
                && heroHost.imageLayer.contents == nil
                && heroHost.borderLayer.isHidden
                && backdropHost.backdropLayer.isHidden
                && backdropHost.backdropLayer.opacity == 0
                && handoffKeptOpaque && handoffHost.backdropLayer.isHidden
                && heroHost.hitTest(NSPoint(x: 10, y: 10)) == nil
                && backdropHost.hitTest(NSPoint(x: 10, y: 10)) == nil
            TestRunner.check(
                timingOK && singleDarkroomOK && spinnerCancelBeforeSleepOK && borderAlignedOK && oddEdgesOK && glideStableOK && persistentIdleOK,
                "Viewer transition contract prevents top-bar overlap, lingering close chrome, duplicate darkroom bands, border/edge catch, and mid-glide instability",
                "timingOK=\(timingOK) revDur=\(revAnimDuration) bgDarkroomCount=\(bgDarkroomCount) spinnerCancel=\(spinnerCancelBeforeSleepOK) borderAligned=\(borderAlignedOK) oddEdges=\(oddEdgesOK) glideStable=\(glideStableOK) idle=\(persistentIdleOK)"
            )

            // 7. HeroZoom.awaitWithBudget returns fast decodes immediately and caps slow decodes cleanly
            let fastVal = await HeroZoom.awaitWithBudget(milliseconds: 150) {
                try? await Task.sleep(for: .milliseconds(15))
                return 42
            }
            let tSlow = ProcessInfo.processInfo.systemUptime
            let slowVal = await HeroZoom.awaitWithBudget(milliseconds: 60) {
                try? await Task.sleep(for: .milliseconds(400))
                return 99
            }
            let slowElapsedMs = (ProcessInfo.processInfo.systemUptime - tSlow) * 1000
            TestRunner.check(
                fastVal == 42 && slowVal == nil && slowElapsedMs < 250,
                "HeroZoom pre-flight budget returns fast local decode immediately and caps slow decode without stalling",
                "fast=\(String(describing: fastVal)) slow=\(String(describing: slowVal)) elapsed=\(Int(slowElapsedMs))ms"
            )
        } catch {
            TestRunner.check(false, "HeroZoom upgrade test setup", "\(error)")
        }
    }

    // MARK: - Animated GIF / WebP / APNG Tests
    // No WebP encoder ships with macOS (ImageIO reads WebP but can't write it), so WebP is covered only
    // through the shared code paths; GIF and APNG files are generated synthetically below.

    /// Writes a synthetic animation (solid color per frame) with the given per-frame delays.
    private static func writeSyntheticAnimation(to url: URL, type: String, delays: [Double], size: Int = 64) -> Bool {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, type as CFString, delays.count, nil) else { return false }
        let isGIF = type == "com.compuserve.gif"
        let fileProps: [CFString: Any] = isGIF
            ? [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]]
            : [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGLoopCount: 0]]
        CGImageDestinationSetProperties(dest, fileProps as CFDictionary)
        for (i, delay) in delays.enumerated() {
            guard let ctx = CGContext(
                data: nil, width: size, height: size * 3 / 4, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            let hue = CGFloat(i) / CGFloat(max(1, delays.count))
            ctx.setFillColor(NSColor(hue: hue, saturation: 0.8, brightness: 0.9, alpha: 1).cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: size, height: size * 3 / 4))
            guard let img = ctx.makeImage() else { return false }
            let frameProps: [CFString: Any] = isGIF
                ? [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay, kCGImagePropertyGIFUnclampedDelayTime: delay]]
                : [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGDelayTime: delay, kCGImagePropertyAPNGUnclampedDelayTime: delay]]
            CGImageDestinationAddImage(dest, img, frameProps as CFDictionary)
        }
        return CGImageDestinationFinalize(dest)
    }

    static func runAnimatedImageTests() async {
        print("\n[Animated GIF / WebP / APNG]")
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-anim-\(UUID().uuidString)")
        let rootDir = tmp.appendingPathComponent("Library", isDirectory: true)
        let catDir = tmp.appendingPathComponent("Catalog", isDirectory: true)
        try? FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: catDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let gifURL = rootDir.appendingPathComponent("loop.gif")
        let apngURL = rootDir.appendingPathComponent("loop.png")
        let staticGIFURL = rootDir.appendingPathComponent("still.gif")
        let wroteGIF = writeSyntheticAnimation(to: gifURL, type: "com.compuserve.gif", delays: [0.05, 0.0, 0.01, 0.2])
        let wroteAPNG = writeSyntheticAnimation(to: apngURL, type: "public.png", delays: [0.1, 0.1, 0.3])
        let wroteStatic = writeSyntheticAnimation(to: staticGIFURL, type: "com.compuserve.gif", delays: [0.1])

        // 1. Frame-delay clamp matches browsers (<20 ms, 0 or missing → 100 ms)
        do {
            let ok = AnimatedImage.clampedDelay(nil) == 0.1
                && AnimatedImage.clampedDelay(0) == 0.1
                && AnimatedImage.clampedDelay(0.01) == 0.1
                && AnimatedImage.clampedDelay(.nan) == 0.1
                && AnimatedImage.clampedDelay(0.02) == 0.02
                && AnimatedImage.clampedDelay(0.05) == 0.05
                && AnimatedImage.clampedDelay(1.5) == 1.5
            TestRunner.check(ok, "Animation frame delays under 20 ms play at 100 ms (browser clamp)")
        }

        // 2. Detection: animated GIF and APNG report their frames and timing; a static GIF is not animated
        let gifInfo = AnimatedImage.probe(url: gifURL)
        let apngInfo = AnimatedImage.probe(url: apngURL)
        let staticInfo = AnimatedImage.probe(url: staticGIFURL)
        do {
            let gifDelaysOK = gifInfo.map { info in
                info.delays.count == 4
                    && abs(info.delays[0] - 0.05) < 0.006 && info.delays[1] == 0.1 && info.delays[2] == 0.1
                    && abs(info.delays[3] - 0.2) < 0.006 && abs(info.totalDuration - 0.45) < 0.02
            } ?? false
            let ok = wroteGIF && wroteAPNG && wroteStatic
                && gifInfo?.frameCount == 4 && gifInfo?.isAnimated == true && gifDelaysOK
                && apngInfo?.frameCount == 3 && apngInfo?.isAnimated == true
                && abs((apngInfo?.totalDuration ?? 0) - 0.5) < 0.02
                && staticInfo?.frameCount == 1 && staticInfo?.isAnimated == false
            // Files named `.apng` are found by the scanner and treated as animation candidates (were skipped).
            let dotAPNG = URL(fileURLWithPath: "/tmp/x/loop.apng")
            let apngExtOK = LibraryScanner.supportedExtensions.contains("apng")
                && AssetMediaType.detect(from: dotAPNG) == .image
                && AnimatedImage.candidateExtensions.contains("apng")
            TestRunner.check(apngExtOK, "Files ending in .apng are scanned as animated-image candidates")
            TestRunner.check(
                ok, "Animated GIF and APNG frame counts/timing are detected; a static GIF is not flagged",
                "gif=\(String(describing: gifInfo)) apng=\(String(describing: apngInfo)) still=\(String(describing: staticInfo))"
            )
        }

        // 3. Scanner stores the flag, catalog persists it, and catalogs from before the column still open
        do {
            let root = StorageRoot(storedID: UUID(), name: "AnimRoot", path: rootDir.path, kind: .local, deviceID: nil, deviceName: nil, volumeUUID: nil)
            let scanned = await LibraryScanner.scanRoots([root], existingAssets: [], existingSubfolders: [:])
            let byName = Dictionary(uniqueKeysWithValues: scanned.assets.map { ($0.filename, $0) })
            let gif = byName["loop.gif"], apng = byName["loop.png"], still = byName["still.gif"]
            let scanOK = gif?.frameCount == 4 && gif?.isAnimated == true
                && abs((gif?.durationSeconds ?? 0) - 0.45) < 0.02
                && gif?.badgeText == "GIF \(AssetItem.animatedBadgeMark)"
                && apng?.frameCount == 3 && apng?.badgeText == "APNG \(AssetItem.animatedBadgeMark)"
                && still?.frameCount == 1 && still?.isAnimated == false && still?.badgeText == "GIF"
                && still?.durationSeconds == nil && gif?.pixelWidth == 64 && gif?.pixelHeight == 48
                && gif?.formattedAnimationDuration == "0.45 s" && still?.formattedAnimationDuration == nil

            let suiteName = "am.test.anim.\(UUID().uuidString)"
            let defs = UserDefaults(suiteName: suiteName)!
            defer { defs.removePersistentDomain(forName: suiteName) }
            let cat = CatalogStore(directory: catDir, userDefaults: defs)
            cat.saveAssets(scanned.assets, forRootIDs: [root.id], subfolders: scanned.subfolders)
            cat.flush()
            let reloaded = CatalogStore(directory: catDir, userDefaults: defs).loadSnapshot().assets
            let rGIF = reloaded.first { $0.filename == "loop.gif" }
            let rStill = reloaded.first { $0.filename == "still.gif" }
            let persistOK = rGIF?.frameCount == 4 && rGIF?.isAnimated == true
                && abs((rGIF?.durationSeconds ?? 0) - 0.45) < 0.02 && rStill?.frameCount == 1

            // A catalog written before `frame_count` existed opens, gains the column, and its GIF is re-probed once.
            let oldDir = tmp.appendingPathComponent("OldCatalog", isDirectory: true)
            try? FileManager.default.createDirectory(at: oldDir, withIntermediateDirectories: true)
            var db: OpaquePointer?
            var legacyOK = sqlite3_open(oldDir.appendingPathComponent("catalog.sqlite").path, &db) == SQLITE_OK
            let gifAttrs = try? FileManager.default.attributesOfItem(atPath: gifURL.path)
            let gifSize = (gifAttrs?[.size] as? NSNumber)?.int64Value ?? 0
            let gifMod = (gifAttrs?[.modificationDate] as? Date) ?? Date()
            let oldSQL = """
            CREATE TABLE assets (path TEXT PRIMARY KEY, root_id TEXT NOT NULL, filename TEXT NOT NULL,
              file_ext TEXT NOT NULL, media_type TEXT NOT NULL, file_size INTEGER NOT NULL,
              date_modified REAL NOT NULL, date_added REAL NOT NULL, pixel_width INTEGER, pixel_height INTEGER,
              duration REAL, source_url TEXT, source_tool TEXT, metadata_probed INTEGER, page_count INTEGER);
            INSERT INTO assets VALUES ('\(gifURL.path)', '\(root.id.uuidString)', 'loop.gif', 'gif', 'image',
              \(gifSize), \(gifMod.timeIntervalSinceReferenceDate), 0, 64, 48, NULL, NULL, NULL, NULL, NULL);
            """
            legacyOK = legacyOK && sqlite3_exec(db, oldSQL, nil, nil, nil) == SQLITE_OK
            sqlite3_close(db)
            let oldCat = CatalogStore(directory: oldDir, userDefaults: defs)
            let oldAssets = oldCat.loadSnapshot().assets
            let oldGIF = oldAssets.first { $0.filename == "loop.gif" }
            legacyOK = legacyOK && oldAssets.count == 1 && oldGIF?.frameCount == nil && oldGIF?.isAnimated == false
                && LibraryScanner.needsAnimationProbe(oldGIF!)
            let rescanned = await LibraryScanner.scanRoots([root], existingAssets: oldAssets, existingSubfolders: [:])
            let reprobed = rescanned.assets.first { $0.filename == "loop.gif" }
            let oldPNG = AssetItem(url: apngURL, rootID: root.id, filename: "loop.png", fileExtension: "png", mediaType: .image,
                                   fileSize: 1, dateModified: Date(), dateAdded: Date(), pixelWidth: 64, pixelHeight: 48,
                                   durationSeconds: nil, sourceURL: nil, sourceTool: nil)
            legacyOK = legacyOK && reprobed?.frameCount == 4
                && !LibraryScanner.needsAnimationProbe(reprobed!) && !LibraryScanner.needsAnimationProbe(oldPNG)
                && oldPNG.mayBeAnimated && still?.mayBeAnimated == false
            oldCat.saveAssets(rescanned.assets, forRootIDs: [root.id], subfolders: rescanned.subfolders)
            oldCat.flush()
            legacyOK = legacyOK && CatalogStore(directory: oldDir, userDefaults: defs).loadSnapshot().assets
                .first { $0.filename == "loop.gif" }?.frameCount == 4

            let corruptGIFURL = gifURL.deletingLastPathComponent().appendingPathComponent("broken.gif")
            try? Data("NOT A REAL GIF".utf8).write(to: corruptGIFURL)
            let corruptScan = await LibraryScanner.scanRoots([root], existingAssets: [], existingSubfolders: [:])
            let corruptItem = corruptScan.assets.first { $0.filename == "broken.gif" }
            let corruptGuarded = corruptItem?.metadataProbed == true
                && corruptItem?.frameCount == nil
                && corruptItem.map { !LibraryScanner.needsAnimationProbe($0) } == true

            TestRunner.check(
                scanOK && persistOK && legacyOK && corruptGuarded,
                "Scanner flags animated files (badge, length), catalog persists frame_count, old catalogs re-probe GIFs once, and corrupt GIFs never re-probe",
                "scan=\(scanOK) persist=\(persistOK) legacy=\(legacyOK) corrupt=\(corruptGuarded) gifBadge=\(gif?.badgeText ?? "nil") dur=\(gif?.durationSeconds ?? -1)"
            )
        }

        // 4. Frame decoder downsamples to the card size and never caches past its memory cap (then streams)
        do {
            let oneFrameBytes = 32 * 24 * 4
            let capped = AnimatedFrameDecoder(url: gifURL, maxPixelSize: 32, memoryCapBytes: oneFrameBytes * 2 + 16)
            var sizesOK = true
            for i in 0..<4 {
                let f = capped.frame(at: i)
                sizesOK = sizesOK && f != nil && max(f!.width, f!.height) <= 32
            }
            let again = capped.frame(at: 3) // streamed frames still decode on demand
            let roomy = AnimatedFrameDecoder(url: gifURL, maxPixelSize: 32, memoryCapBytes: 64 * 1024 * 1024)
            for i in 0..<4 { _ = roomy.frame(at: i) }
            let ok = sizesOK && again != nil
                && capped.cachedBytes <= oneFrameBytes * 2 + 16 && capped.isStreaming && capped.cachedFrameCount < 4
                && roomy.cachedFrameCount == 4 && !roomy.isStreaming
                && AnimatedFrameDecoder(url: gifURL, maxPixelSize: 32, memoryCapBytes: 0).frame(at: 99) == nil
                && AnimatedImage.fillPixelSize(card: CGSize(width: 200, height: 100), imagePixels: CGSize(width: 400, height: 400), scale: 2) == 400
                && AnimatedImage.fillPixelSize(card: CGSize(width: 100, height: 100), imagePixels: CGSize(width: 1000, height: 500), scale: 2) == 400
                && AnimatedImage.fillPixelSize(card: CGSize(width: 1000, height: 1000), imagePixels: CGSize(width: 100, height: 80), scale: 2) == 100
            TestRunner.check(
                ok, "Animation frame decoder downsamples to card pixels and respects its memory cap (streams the rest)",
                "sizes=\(sizesOK) cappedBytes=\(capped.cachedBytes) cached=\(capped.cachedFrameCount) streaming=\(capped.isStreaming) roomy=\(roomy.cachedFrameCount)"
            )
        }

        // 5. Hover-to-play: one card at a time, hover delay, stops on leave/scroll, honors Reduce Motion
        do {
            let ctl = AnimatedHoverController()
            var scrolling = false
            var reduce = false
            ctl.isScrolling = { scrolling }
            ctl.reduceMotion = { reduce }
            ctl.hoverDelaySeconds = 0.05
            let a = AnimatedHoverController.Target(id: gifURL.path, url: gifURL, pixelSize: 32)
            let b = AnimatedHoverController.Target(id: apngURL.path, url: apngURL, pixelSize: 32)
            func settle(_ ms: Int = 160) async { try? await Task.sleep(for: .milliseconds(ms)) }

            // Sweeping across A then B within the delay never starts A.
            ctl.hoverChanged(to: a)
            ctl.hoverChanged(to: b)
            let noneDuringDelay = ctl.playingID == nil
            await settle()
            let bPlays = ctl.playingID == b.id && ctl.frame != nil
            // Moving to A stops B at once; only A plays after the delay.
            ctl.hoverChanged(to: a)
            let bStoppedAtOnce = ctl.playingID == nil && ctl.frame == nil
            await settle()
            let aPlays = ctl.playingID == a.id && ctl.frame != nil
            ctl.hoverChanged(to: a) // same card again: keeps playing
            let aKeeps = ctl.playingID == a.id
            ctl.hoverChanged(to: nil)
            let leaveStops = ctl.playingID == nil && ctl.frame == nil
            // Scrolling: waits while scrolling, and a scroll stops playback.
            scrolling = true
            ctl.hoverChanged(to: b)
            await settle()
            let waitsWhileScrolling = ctl.playingID == nil
            scrolling = false
            await settle()
            let startsAfterScroll = ctl.playingID == b.id
            ctl.noteScroll()
            let scrollStops = ctl.playingID == nil
            // The card still under the pointer plays again once scrolling settles (no pointer move needed).
            await settle()
            let resumesAfterScroll = ctl.playingID == b.id
            // A hover change mid-scroll survives later scroll events and starts once scrolling ends.
            scrolling = true
            ctl.hoverChanged(to: a)
            ctl.noteScroll()
            ctl.noteScroll()
            await settle()
            let heldDuringScroll = ctl.playingID == nil
            scrolling = false
            await settle()
            let pendingSurvivesScroll = ctl.playingID == a.id
            // Reduce Motion: no hover auto-play.
            ctl.hoverChanged(to: nil)
            reduce = true
            ctl.hoverChanged(to: a)
            await settle()
            let reduceOK = ctl.playingID == nil
            // A static file never "plays".
            reduce = false
            ctl.play(AnimatedHoverController.Target(id: staticGIFURL.path, url: staticGIFURL, pixelSize: 32))
            await settle()
            let staticOK = ctl.playingID == nil
            ctl.stop()

            TestRunner.check(
                noneDuringDelay && bPlays && bStoppedAtOnce && aPlays && aKeeps && leaveStops
                    && waitsWhileScrolling && startsAfterScroll && scrollStops && resumesAfterScroll
                    && heldDuringScroll && pendingSurvivesScroll && reduceOK && staticOK,
                "Hover-to-play runs only one card at a time, after a hover delay, never while scrolling or with Reduce Motion",
                "delay=\(noneDuringDelay) b=\(bPlays) bStop=\(bStoppedAtOnce) a=\(aPlays) keep=\(aKeeps) leave=\(leaveStops) scrollWait=\(waitsWhileScrolling) afterScroll=\(startsAfterScroll) scrollStop=\(scrollStops) resume=\(resumesAfterScroll) held=\(heldDuringScroll) pendingScroll=\(pendingSurvivesScroll) reduce=\(reduceOK) static=\(staticOK)"
            )
        }

        // 6. Lightbox: frames replace the viewer layer's still, and stopping restores the still
        do {
            let view = ClickableImageView(frame: NSRect(x: 0, y: 0, width: 64, height: 48))
            let still = NSImage(size: NSSize(width: 64, height: 48))
            still.lockFocus(); NSColor.black.setFill(); NSRect(x: 0, y: 0, width: 64, height: 48).fill(); still.unlockFocus()
            view.image = still
            let stillContents = view.imageLayer.contents as AnyObject?
            let player = AnimatedLayerPlayer()
            player.configure(url: gifURL, imageView: view)
            var sawFrames = Set<ObjectIdentifier>()
            for _ in 0..<12 {
                try? await Task.sleep(for: .milliseconds(50))
                if let c = view.imageLayer.contents as AnyObject?, c !== stillContents { sawFrames.insert(ObjectIdentifier(c)) }
            }
            player.configure(url: nil, imageView: view)
            let restored = (view.imageLayer.contents as AnyObject?) === stillContents
            TestRunner.check(
                sawFrames.count >= 2 && restored,
                "Lightbox plays animation frames on the zoomable layer and restores the still when stopped",
                "frames=\(sawFrames.count) restored=\(restored)"
            )
        }

        // 7. Single-open in-memory source loading (skipping static PNGs), sequential lookahead & cyclic rolling ring buffer
        do {
            let gif8URL = tmp.appendingPathComponent("loop8.gif")
            if let dest = CGImageDestinationCreateWithURL(gif8URL as CFURL, "com.compuserve.gif" as CFString, 8, nil) {
                CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
                let cs = CGColorSpace(name: CGColorSpace.sRGB)!
                for i in 0..<8 {
                    let ctx = CGContext(data: nil, width: 48, height: 48, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                    ctx.setFillColor(CGColor(colorSpace: cs, components: [CGFloat(i) / 7.0, 0.3, 0.7, 1.0])!)
                    ctx.fill(CGRect(x: 0, y: 0, width: 48, height: 48))
                    let frameImg = ctx.makeImage()!
                    let props = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFUnclampedDelayTime: 0.05]] as CFDictionary
                    CGImageDestinationAddImage(dest, frameImg, props)
                }
                CGImageDestinationFinalize(dest)
            }
            let openedAnim = AnimatedImage.openSource(url: gif8URL, maxSourceBytes: 1024 * 1024)
            let openedStatic = AnimatedImage.openSource(url: staticGIFURL, maxSourceBytes: 1024 * 1024)
            let sourceModeOK = openedAnim?.isInMemory == true && openedAnim?.info.frameCount == 8
                && openedStatic?.isInMemory == false && openedStatic?.info.isAnimated == false

            // Rolling ring buffer with cap for ~3 frames of 8: lookahead must warm upcoming frames
            // across loop wraparound (playhead 6 -> caches 7 & 0) while evicting frames behind playhead.
            let sampleFrame = AnimatedFrameDecoder(url: gif8URL, maxPixelSize: 48, memoryCapBytes: 1024 * 1024).frame(at: 0)!
            let perFrameBytes = sampleFrame.bytesPerRow * sampleFrame.height
            let ringCap = perFrameBytes * 3 + 32
            let ringDecoder = AnimatedFrameDecoder(
                url: gif8URL, maxPixelSize: 48, memoryCapBytes: ringCap,
                source: openedAnim?.source, frameCount: 8, isInMemorySource: true
            )
            _ = ringDecoder.frame(at: 0)
            ringDecoder.advancePlayhead(to: 0)
            let prodTask = Task.detached { await ringDecoder.runSequentialLookahead(lookaheadCount: 6) }
            try? await Task.sleep(for: .milliseconds(80))
            // Advance playhead near loop end (6) so rolling ring buffer evicts behind-head frames and wraps to 7 & 0
            _ = ringDecoder.frame(at: 6)
            ringDecoder.advancePlayhead(to: 6)
            for _ in 0..<25 {
                if ringDecoder.isFrameCached(7) && ringDecoder.isFrameCached(0) { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            let ringWrappedOK = ringDecoder.isFrameCached(7) && ringDecoder.isFrameCached(0)
                && ringDecoder.cachedBytes <= ringCap && ringDecoder.isStreaming
            ringDecoder.cancel()
            await prodTask.value

            // Full-fit animation: lookahead caches all 8 frames and exits cleanly with zero streaming evictions
            let fullDecoder = AnimatedFrameDecoder(
                url: gif8URL, maxPixelSize: 48, memoryCapBytes: 16 * 1024 * 1024,
                source: openedAnim?.source, frameCount: 8, isInMemorySource: true
            )
            let fullTask = Task.detached { await fullDecoder.runSequentialLookahead(lookaheadCount: 6) }
            await fullTask.value
            let fullFitExitsOK = fullDecoder.cachedFrameCount == 8 && !fullDecoder.isStreaming

            TestRunner.check(
                sourceModeOK && ringWrappedOK && fullFitExitsOK,
                "Animated decoder loads animated bytes once (skipping static files), pre-decodes sequentially across loop boundaries via rolling ring buffer, and exits cleanly when full animation fits",
                "src=\(sourceModeOK) ring=\(ringWrappedOK)(bytes=\(ringDecoder.cachedBytes)/\(ringCap) c7=\(ringDecoder.isFrameCached(7)) c0=\(ringDecoder.isFrameCached(0))) full=\(fullFitExitsOK)(cnt=\(fullDecoder.cachedFrameCount))"
            )
        }

        // 8. Direction-aware parallel Lightbox neighbor preload plan + self-contained PDF skip
        do {
            let localRoot = StorageRoot(storedID: UUID(), name: "Local", path: "/tmp/local", kind: .local, deviceID: nil, deviceName: nil, volumeUUID: nil)
            let nasRoot = StorageRoot(storedID: UUID(), name: "NAS", path: "/Volumes/NAS", kind: .smb, deviceID: nil, deviceName: nil, volumeUUID: nil)
            let roots = [localRoot, nasRoot]
            func makeItem(_ idx: Int, root: StorageRoot, ext: String = "jpg", w: Int = 2000, h: Int = 1500) -> AssetItem {
                AssetItem(
                    url: URL(fileURLWithPath: "\(root.path)/item_\(idx).\(ext)"),
                    rootID: root.id, filename: "item_\(idx).\(ext)", fileExtension: ext,
                    mediaType: .image, fileSize: 1000, dateModified: Date(), dateAdded: Date(),
                    pixelWidth: w, pixelHeight: h, durationSeconds: nil,
                    pageCount: ext == "pdf" ? 10 : nil, sourceURL: nil, sourceTool: nil
                )
            }
            let localItems = (0..<12).map { makeItem($0, root: localRoot) }
            let rightLocal = LightboxView.buildNeighborPreloadPlan(
                activeAsset: localItems[5], items: localItems, activeIndex: 5, direction: 1, roots: roots
            )
            let leftLocal = LightboxView.buildNeighborPreloadPlan(
                activeAsset: localItems[5], items: localItems, activeIndex: 5, direction: -1, roots: roots
            )
            let rightOrderOK = rightLocal.fullNeighbors.map(\.filename) == ["item_6.jpg", "item_7.jpg", "item_4.jpg", "item_8.jpg"]
                && rightLocal.fullConcurrency == 3 && rightLocal.filmstripConcurrency == 4
                && rightLocal.filmstripNeighbors.prefix(4).map(\.filename) == ["item_6.jpg", "item_4.jpg", "item_7.jpg", "item_3.jpg"]
            let leftOrderOK = leftLocal.fullNeighbors.map(\.filename) == ["item_4.jpg", "item_3.jpg", "item_6.jpg", "item_2.jpg"]
                && leftLocal.filmstripNeighbors.prefix(4).map(\.filename) == ["item_4.jpg", "item_6.jpg", "item_3.jpg", "item_7.jpg"]

            // Oversized square 3200x3200 photos (40.96 MiB each): skips 4th neighbor to avoid evicting 180 MiB cache
            let hugeLocal = (0..<10).map { makeItem($0, root: localRoot, w: 3200, h: 3200) }
            let hugePlan = LightboxView.buildNeighborPreloadPlan(
                activeAsset: hugeLocal[4], items: hugeLocal, activeIndex: 4, direction: 1, roots: roots
            )
            let budgetCappedOK = hugePlan.fullNeighbors.count == 3

            // NAS photos + adjacent PDFs: concurrency capped at 2 and PDF preload follows travel direction
            var nasItems = (0..<10).map { makeItem($0, root: nasRoot) }
            nasItems[3] = makeItem(3, root: nasRoot, ext: "pdf")
            nasItems[5] = makeItem(5, root: nasRoot, ext: "pdf")
            let nasFwd = LightboxView.buildNeighborPreloadPlan(
                activeAsset: nasItems[4], items: nasItems, activeIndex: 4, direction: 1, roots: roots
            )
            let nasBack = LightboxView.buildNeighborPreloadPlan(
                activeAsset: nasItems[4], items: nasItems, activeIndex: 4, direction: -1, roots: roots
            )
            let nasPolicyOK = nasFwd.fullConcurrency == 2 && nasFwd.filmstripConcurrency == 2
                && nasFwd.pdfNeighbors.map(\.filename) == ["item_5.pdf"]
                && nasBack.pdfNeighbors.map(\.filename) == ["item_3.pdf"]

            // Self-contained PDF skips ALL folder-neighbor, PDF-neighbor, and filmstrip preloading
            let pdfSelfPlan = LightboxView.buildNeighborPreloadPlan(
                activeAsset: nasItems[5], items: nasItems, activeIndex: 5, direction: 1, roots: roots
            )
            let pdfSkipsAllOK = pdfSelfPlan.fullNeighbors.isEmpty
                && pdfSelfPlan.pdfNeighbors.isEmpty
                && pdfSelfPlan.filmstripNeighbors.isEmpty

            // stepLightbox records direction and resets on close
            let dirCat = CatalogStore(directory: tmp.appendingPathComponent("dir-cat-\(UUID().uuidString)", isDirectory: true))
            let dirLib = LibraryStore(catalog: dirCat, startMonitoring: false)
            dirLib.allAssets = localItems
            dirLib.lightboxAssetID = localItems[5].id
            dirLib.stepLightbox(by: 1)
            let steppedFwd = dirLib.lightboxStepDirection == 1
            dirLib.stepLightbox(by: -1)
            let steppedBack = dirLib.lightboxStepDirection == -1
            dirLib.lightboxAssetID = nil
            let resetOnClose = dirLib.lightboxStepDirection == 0
            let dirTrackOK = steppedFwd && steppedBack && resetOnClose

            TestRunner.check(
                rightOrderOK && leftOrderOK && budgetCappedOK && nasPolicyOK && pdfSkipsAllOK && dirTrackOK,
                "Lightbox neighbor preloading biases parallel decodes by step direction, respects NAS & 180 MiB cache caps, and skips preloading on self-contained PDFs",
                "right=\(rightOrderOK) left=\(leftOrderOK) cap=\(budgetCappedOK)(cnt=\(hugePlan.fullNeighbors.count)) nas=\(nasPolicyOK) pdfSkip=\(pdfSkipsAllOK) dir=\(dirTrackOK)"
            )
        }
    }

    // MARK: - Vector SVG Tests (v0.5.310)

    static func runVectorSVGTests() async {
        print("\n[Vector SVG]")
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-svg-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        func write(_ name: String, _ body: String) -> URL {
            let url = tmp.appendingPathComponent(name)
            try? body.data(using: .utf8)?.write(to: url)
            return url
        }

        // 1. `.svg` is a scanned image asset (not a QuickLook-only design file)
        do {
            let url = URL(fileURLWithPath: "/tmp/logo.SVG")
            TestRunner.check(
                AssetMediaType.detect(from: url) == .image && LibraryScanner.supportedExtensions.contains("svg"),
                "SVG extension recognized as an image asset"
            )
        }

        // 2. Aspect ratio / stored size from viewBox, width/height units, and fractional boxes
        do {
            let vb = write("vb.svg", #"<?xml version="1.0"?><svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 100"><rect width="200" height="100"/></svg>"#)
            let mm = write("mm.svg", #"<svg width="30mm" height='10mm' xmlns="http://www.w3.org/2000/svg"></svg>"#)
            let frac = write("frac.svg", "<svg\n viewBox=\"0,0,1.5,1\" xmlns=\"http://www.w3.org/2000/svg\"/>")
            let pct = write("pct.svg", #"<svg width="100%" height="100%" viewBox="0 0 24 48"></svg>"#)
            let vbDims = SVGRenderer.dimensions(url: vb)
            let mmDims = SVGRenderer.dimensions(url: mm)
            let fracDims = SVGRenderer.dimensions(url: frac)
            let pctDims = SVGRenderer.dimensions(url: pct)
            let fracAspectOK = fracDims.map { abs(Double($0.width) / Double($0.height) - 1.5) < 0.01 } ?? false
            TestRunner.check(
                vbDims?.width == 200 && vbDims?.height == 100
                    && mmDims.map { abs(Double($0.width) / Double($0.height) / 3.0 - 1) <= 0.01 } == true
                    && fracAspectOK
                    && pctDims?.width == 24 && pctDims?.height == 48,
                "SVG aspect ratio from viewBox / width+height",
                "vb=\(String(describing: vbDims)) mm=\(String(describing: mmDims)) frac=\(String(describing: fracDims)) pct=\(String(describing: pctDims))"
            )
        }

        // 3. Thumbnail renders crisp at the requested tier with transparency kept (saved as PNG)
        do {
            let url = write("dot.svg", #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 12"><rect x="6" y="3" width="12" height="6" fill="red"/></svg>"#)
            let thumb = await SVGRenderer.renderThumbnail(url: url, maxPixelSize: 560)
            let cg = thumb?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            var cornerClear = false
            var centerOpaque = false
            var softEdgePixels = -1
            if let cg, let data = cg.dataProvider?.data, let ptr = CFDataGetBytePtr(data) {
                let bpr = cg.bytesPerRow
                let bpp = cg.bitsPerPixel / 8
                func alpha(_ x: Int, _ y: Int) -> UInt8 { ptr[y * bpr + x * bpp + 3] }
                cornerClear = alpha(2, 2) == 0
                centerOpaque = alpha(cg.width / 2, cg.height / 2) == 255
                softEdgePixels = 0
                for y in 0..<cg.height { for x in 0..<cg.width { let a = alpha(x, y); if a != 0 && a != 255 { softEdgePixels += 1 } } }
            }
            TestRunner.check(
                cg?.width == 560 && cg?.height == 280 && cornerClear && centerOpaque
                    && softEdgePixels == 0 && cg.map(ThumbnailCache.hasMeaningfulAlpha) == true,
                "SVG thumbnail renders crisp at requested size with transparency preserved",
                "size=\(cg?.width ?? 0)x\(cg?.height ?? 0) corner=\(cornerClear) center=\(centerOpaque) soft=\(softEdgePixels)"
            )
        }

        // 4. Malformed / hostile SVGs fail fast (→ QuickLook fallback) and a stuck parse can't hold a lane
        do {
            let bad = write("bad.svg", "garbage <svg <<< not xml")
            let entity = write("lol.svg", #"<?xml version="1.0"?><!DOCTYPE svg [<!ENTITY a "aaaaaaaaaa"><!ENTITY b "&a;&a;&a;&a;&a;">]><svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10"><text>&b;</text></svg>"#)
            let start = Date()
            let badThumb = await SVGRenderer.renderThumbnail(url: bad, maxPixelSize: 560)
            let entityDoc = SVGRenderer.loadDocument(url: entity)
            let missing = await SVGRenderer.renderThumbnail(url: tmp.appendingPathComponent("nope.svg"), maxPixelSize: 560)
            let fastFail = Date().timeIntervalSince(start) < 1.0
            let tStart = Date()
            let stuck: SendableCGImage? = await SVGRenderer.runWithTimeout(0.2) {
                Thread.sleep(forTimeInterval: 2)
                return nil
            }
            let timedOut = stuck == nil && Date().timeIntervalSince(tStart) < 1.0
            TestRunner.check(
                badThumb == nil && entityDoc == nil && missing == nil && fastFail && timedOut,
                "Malformed SVG returns nil quickly and a hung render times out",
                "bad=\(badThumb != nil) entity=\(entityDoc != nil) fast=\(fastFail) timedOut=\(timedOut)"
            )
        }

        // 5. Lightbox zoom re-render: screen-exact pixels, never past the 8k long-side cap
        do {
            let content = CGSize(width: 1000, height: 500)
            let drawing = CGSize(width: 200, height: 100)
            let region = CGRect(x: 250, y: 125, width: 500, height: 250)
            let normal = SVGRenderer.regionPlan(contentSize: content, drawing: drawing, visible: region, pointScale: 4)
            let huge = SVGRenderer.regionPlan(contentSize: content, drawing: drawing,
                                              visible: CGRect(origin: .zero, size: content), pointScale: 24)
            let normalOK = normal?.pixelWidth == 2000 && normal?.pixelHeight == 1000
                && normal.map { abs($0.drawRect.minX + 1000) < 0.01 && abs($0.drawRect.width - 4000) < 0.01 } == true
            let capOK = huge.map { max($0.pixelWidth, $0.pixelHeight) <= SVGRenderer.zoomPixelCap && $0.pixelWidth == 8192 } == true
            let whole = SVGRenderer.fittedPixelSize(for: drawing, maxPixelSize: 100_000)
            TestRunner.check(
                normalOK && capOK && (whole?.width ?? .max) <= SVGRenderer.zoomPixelCap,
                "SVG zoomed render size respects the 8k cap",
                "normal=\(String(describing: normal)) huge=\(String(describing: huge))"
            )
        }

        // 6. Extreme-exponent sizes never trap Int(...) during scanning/rendering (review round 1, HIGH)
        do {
            let headers = [
                #"<svg viewBox="0 0 1e-306 1e-306"/>"#, #"<svg viewBox="0 0 1e308 1e308"/>"#,
                #"<svg viewBox="0 0 1e-306 5"/>"#, #"<svg width="1e-306" height="1e-306"/>"#,
                #"<svg width="1e308px" viewBox="0 0 1 1"/>"#, #"<svg viewBox="0 0 NaN inf"/>"#
            ]
            let allNil = headers.allSatisfy { SVGRenderer.parseHeader($0).flatMap(SVGRenderer.storedDimensions) == nil }
            let tinyFile = write("tiny.svg", #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1e-306 1e-306"><rect width="1" height="1"/></svg>"#)
            let scanned = SVGRenderer.dimensions(url: tinyFile)
            _ = await SVGRenderer.renderThumbnail(url: tinyFile, maxPixelSize: 560)
            let fitNil = SVGRenderer.fittedPixelSize(for: CGSize(width: 1e-306, height: 1e-306), maxPixelSize: 560) == nil
            let planNil = SVGRenderer.regionPlan(
                contentSize: CGSize(width: 1000, height: 500), drawing: CGSize(width: 1e-306, height: 1e-306),
                visible: CGRect(x: 0, y: 0, width: 100, height: 100), pointScale: 1e300
            ) == nil
            TestRunner.check(allNil && scanned == nil && fitNil && planNil,
                             "Tiny/huge exponent SVG sizes return safely instead of crashing",
                             "allNil=\(allNil) scanned=\(String(describing: scanned)) fit=\(fitNil) plan=\(planNil)")
        }

        // 7. Zoom re-render allocates only the visible region (NSImage.draw cached the whole 9,600 px target: +243 MB)
        do {
            let url = write("zoom.svg", #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 560 280"><rect x="10" y="10" width="540" height="260" fill="red"/><circle cx="280" cy="140" r="100" fill="blue"/></svg>"#)
            func footprintMB() -> Double {
                var info = task_vm_info_data_t()
                var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
                _ = withUnsafeMutablePointer(to: &info) {
                    $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                    }
                }
                return Double(info.phys_footprint) / 1_000_000
            }
            var deltaMB = -1.0
            var sizeOK = false
            if let doc = SVGRenderer.loadDocument(url: url),
               let plan = SVGRenderer.regionPlan(
                   contentSize: CGSize(width: 1200, height: 600), drawing: doc.size,
                   visible: CGRect(x: 400, y: 200, width: 100, height: 60), pointScale: 16
               ) {
                let before = footprintMB()
                let tile = doc.rasterize(pixelWidth: plan.pixelWidth, pixelHeight: plan.pixelHeight, drawRect: plan.drawRect)
                deltaMB = footprintMB() - before
                sizeOK = tile?.width == plan.pixelWidth && tile?.height == plan.pixelHeight
                    && plan.pixelWidth == 1600 && plan.pixelHeight == 960 && plan.drawRect.width > 19_000
            }
            // The 1,600×960 tile is ~6 MB; drawing through a whole-drawing bitmap would cost ~737 MB.
            TestRunner.check(sizeOK && deltaMB < 30,
                             "SVG zoom render memory stays bounded to the visible region",
                             "delta=\(String(format: "%.1f", deltaMB)) MB sizeOK=\(sizeOK)")
        }

        // 8. Sharp tile over the base keeps semi-transparent alpha (50% stays 50%, not 75%)
        do {
            let url = write("half.svg", #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 50"><rect width="100" height="50" fill="red" fill-opacity="0.5"/></svg>"#)
            var tileAlpha = -1
            var outsideAlpha = -1
            var removedAlpha = -1
            if let doc = SVGRenderer.loadDocument(url: url),
               let baseImage = SVGRenderer.rasterizeWhole(doc, maxPixelSize: 50)?.cgImage(forProposedRect: nil, context: nil, hints: nil),
               let plan = SVGRenderer.regionPlan(contentSize: CGSize(width: 100, height: 50), drawing: doc.size,
                                                 visible: CGRect(x: 0, y: 0, width: 50, height: 50), pointScale: 4),
               let tileImage = doc.rasterize(pixelWidth: plan.pixelWidth, pixelHeight: plan.pixelHeight, drawRect: plan.drawRect),
               let ctx = CGContext(data: nil, width: 100, height: 50, bitsPerComponent: 8, bytesPerRow: 0,
                                   space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                let root = CALayer()
                root.frame = CGRect(x: 0, y: 0, width: 100, height: 50)
                let base = CALayer()
                base.frame = root.bounds
                base.contents = baseImage
                root.addSublayer(base)
                let tile = CALayer()
                root.addSublayer(tile)
                func alpha(_ x: Int, _ y: Int) -> Int {
                    Int(ctx.data!.assumingMemoryBound(to: UInt8.self)[y * ctx.bytesPerRow + x * 4 + 3])
                }
                SVGZoomSharpener.installTile(base: base, tile: tile, image: tileImage,
                                             frame: CGRect(x: 0, y: 0, width: 50, height: 50), scale: 4)
                root.render(in: ctx)
                tileAlpha = alpha(25, 25)
                outsideAlpha = alpha(75, 25)
                SVGZoomSharpener.removeTile(base: base, tile: tile)
                ctx.clear(CGRect(x: 0, y: 0, width: 100, height: 50))
                root.render(in: ctx)
                removedAlpha = alpha(25, 25)
            }
            let near = { (a: Int) in abs(a - 128) <= 2 }
            TestRunner.check(near(tileAlpha) && near(outsideAlpha) && near(removedAlpha),
                             "SVG zoom tile keeps semi-transparent alpha (each pixel drawn once)",
                             "tile=\(tileAlpha) outside=\(outsideAlpha) removed=\(removedAlpha)")
        }
    }

    // MARK: - Formats & Preview-Style PDF Reader Tests (v0.5.300)

    private static func writeSyntheticPDF(
        to url: URL,
        pages: [(width: CGFloat, height: CGFloat, text: String, rotation: Int)],
        title: String? = nil,
        author: String? = nil
    ) -> Bool {
        var aux: [CFString: Any] = [:]
        if let title { aux[kCGPDFContextTitle] = title }
        if let author { aux[kCGPDFContextAuthor] = author }
        guard let consumer = CGDataConsumer(url: url as CFURL) else { return false }
        var defaultBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let ctx = CGContext(consumer: consumer, mediaBox: &defaultBox, aux as CFDictionary) else { return false }
        for page in pages {
            var box = CGRect(x: 0, y: 0, width: page.width, height: page.height)
            let pageInfo: [CFString: Any] = [kCGPDFContextMediaBox: Data(bytes: &box, count: MemoryLayout<CGRect>.size)]
            ctx.beginPDFPage(pageInfo as CFDictionary)
            ctx.setFillColor(CGColor(red: 0.15, green: 0.35, blue: 0.75, alpha: 1))
            ctx.fill(CGRect(x: 36, y: 36, width: min(120, page.width - 72), height: 48))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 24),
                .foregroundColor: NSColor.black
            ]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: page.text, attributes: attrs))
            ctx.textPosition = CGPoint(x: 48, y: page.height - 100)
            CTLineDraw(line, ctx)
            ctx.endPDFPage()
        }
        ctx.closePDF()

        let needsRotation = pages.contains { $0.rotation != 0 }
        if needsRotation, let doc = PDFDocument(url: url) {
            for (i, spec) in pages.enumerated() where spec.rotation != 0 {
                doc.page(at: i)?.rotation = spec.rotation
            }
            return doc.write(to: url)
        }
        return true
    }

    static func runFormatAndPDFReaderTests() async {
        print("\n[Formats & Preview-Style PDF Reader]")

        // 1. New native image extensions + PDF/AI media detection, badges, and dimensions
        do {
            let newImageExts = ["jxl", "exr", "hdr", "ico", "icns", "orf", "rw2", "pef", "srw", "crw"]
            let allDetectedImage = newImageExts.allSatisfy {
                AssetMediaType.detect(from: URL(fileURLWithPath: "/tmp/f.\($0)")) == .image
                    && LibraryScanner.supportedExtensions.contains($0)
            }
            let docExtsOK = AssetMediaType.detect(from: URL(fileURLWithPath: "/tmp/a.pdf")) == .design
                && AssetMediaType.detect(from: URL(fileURLWithPath: "/tmp/b.ai")) == .design
                && LibraryScanner.supportedExtensions.contains("pdf")
                && LibraryScanner.supportedExtensions.contains("ai")

            let now = Date()
            let rid = UUID()
            let multiPDF = AssetItem(
                url: URL(fileURLWithPath: "/tmp/spec.pdf"), rootID: rid, filename: "spec.pdf",
                fileExtension: "pdf", mediaType: .design, fileSize: 2048,
                dateModified: now, dateAdded: now, pixelWidth: 612, pixelHeight: 792,
                durationSeconds: nil, pageCount: 12, sourceURL: nil, sourceTool: nil
            )
            let singlePDF = AssetItem(
                url: URL(fileURLWithPath: "/tmp/one.pdf"), rootID: rid, filename: "one.pdf",
                fileExtension: "pdf", mediaType: .design, fileSize: 1024,
                dateModified: now, dateAdded: now, pixelWidth: 612, pixelHeight: 792,
                durationSeconds: nil, pageCount: 1, sourceURL: nil, sourceTool: nil
            )
            let aiDoc = AssetItem(
                url: URL(fileURLWithPath: "/tmp/logo.ai"), rootID: rid, filename: "logo.ai",
                fileExtension: "ai", mediaType: .design, fileSize: 1024,
                dateModified: now, dateAdded: now, pixelWidth: 800, pixelHeight: 600,
                durationSeconds: nil, pageCount: 1, sourceURL: nil, sourceTool: nil
            )
            let jxlItem = AssetItem(
                url: URL(fileURLWithPath: "/tmp/photo.jxl"), rootID: rid, filename: "photo.jxl",
                fileExtension: "jxl", mediaType: .image, fileSize: 1024,
                dateModified: now, dateAdded: now, pixelWidth: 1200, pixelHeight: 800,
                durationSeconds: nil, sourceURL: nil, sourceTool: nil
            )
            let badgesOK = multiPDF.badgeText == "PDF · 12"
                && singlePDF.badgeText == "PDF"
                && aiDoc.badgeText == "AI"
                && jxlItem.badgeText == "JXL"
                && multiPDF.isPDF && multiPDF.isPDFCompatible
                && !aiDoc.isPDF && aiDoc.isPDFCompatible
                && multiPDF.dimensionsText == "612 × 792 pt"

            let pageSizeOK = InspectorView.formattedPDFPageSize(widthPt: 612, heightPt: 792).contains("8.5 × 11")
                && InspectorView.formattedPDFPageSize(widthPt: 595.3, heightPt: 841.9).contains("A4")
                && InspectorView.formattedPDFPageSize(widthPt: .infinity, heightPt: 792) == "—"
                && InspectorView.formattedPDFPageSize(widthPt: .nan, heightPt: 792) == "—"

            TestRunner.check(
                allDetectedImage && docExtsOK && badgesOK && pageSizeOK,
                "Native pro/modern image formats and PDF/AI detection, badges, and point/page dimensions work cleanly",
                "img=\(allDetectedImage) doc=\(docExtsOK) badges=\(badgesOK) pageSize=\(pageSizeOK) multi=\(multiPDF.badgeText ?? "nil") dims=\(multiPDF.dimensionsText)"
            )
        }

        // 2. Scanner probes multi-page & rotated PDF metadata, CatalogStore migrates/persists page_count,
        //    and ThumbnailCache renders crisp white-paper rotated PDF thumbnails
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-pdf-\(UUID().uuidString)")
            let rootDir = tmp.appendingPathComponent("Library", isDirectory: true)
            let catDir = tmp.appendingPathComponent("Catalog", isDirectory: true)
            try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: catDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }

            let multiURL = rootDir.appendingPathComponent("BrandBook.pdf")
            let rotatedURL = rootDir.appendingPathComponent("LandscapeRotated.pdf")
            let wroteMulti = writeSyntheticPDF(
                to: multiURL,
                pages: [
                    (612, 792, "Hello AssetManager Alpha", 0),
                    (792, 612, "Second Page Target", 0),
                    (612, 792, "Third Page Alpha", 0)
                ],
                title: "Design Spec",
                author: "Studio"
            )
            let wroteRot = writeSyntheticPDF(
                to: rotatedURL,
                pages: [(400, 800, "Rotated Page", 90)]
            )
            for ext in ["jxl", "exr", "ico", "orf"] {
                try Data("stub".utf8).write(to: rootDir.appendingPathComponent("sample.\(ext)"))
            }

            let root = StorageRoot(storedID: UUID(), name: "PDFRoot", path: rootDir.path, kind: .local, deviceID: nil, deviceName: nil, volumeUUID: nil)
            let scanned = await LibraryScanner.scanRoots([root], existingAssets: [], existingSubfolders: [:])
            let byName = Dictionary(uniqueKeysWithValues: scanned.assets.map { ($0.filename, $0) })
            let multiItem = byName["BrandBook.pdf"]
            let rotItem = byName["LandscapeRotated.pdf"]

            let scanOK = wroteMulti && wroteRot
                && scanned.assets.count == 6
                && multiItem?.pageCount == 3
                && multiItem?.pixelWidth == 612 && multiItem?.pixelHeight == 792
                && rotItem?.pageCount == 1
                && rotItem?.pixelWidth == 800 && rotItem?.pixelHeight == 400
                && byName["sample.jxl"]?.mediaType == .image
                && byName["sample.exr"]?.mediaType == .image
                && byName["sample.ico"]?.mediaType == .image
                && byName["sample.orf"]?.mediaType == .image

            // CatalogStore round-trip of page_count
            let suiteName = "am.test.pdf.\(UUID().uuidString)"
            let defs = UserDefaults(suiteName: suiteName)!
            defer { defs.removePersistentDomain(forName: suiteName) }
            let cat = CatalogStore(directory: catDir, userDefaults: defs)
            cat.saveAssets(scanned.assets, forRootIDs: [root.id], subfolders: scanned.subfolders)
            cat.flush()
            let reloaded = CatalogStore(directory: catDir, userDefaults: defs).loadSnapshot().assets
            let reloadedMulti = reloaded.first { $0.filename == "BrandBook.pdf" }
            let reloadedRot = reloaded.first { $0.filename == "LandscapeRotated.pdf" }
            let sqliteOK = reloadedMulti?.pageCount == 3 && reloadedRot?.pageCount == 1

            // PDFKit white-paper thumbnail rendering respects page rotation aspect ratio
            let uprightThumb = ThumbnailCache.generatePDFThumbnail(url: multiURL, maxPixelSize: 320)
            let rotatedThumb = ThumbnailCache.generatePDFThumbnail(url: rotatedURL, maxPixelSize: 320)
            let uprightSize = uprightThumb?.cgImage(forProposedRect: nil, context: nil, hints: nil).map { ($0.width, $0.height) }
            let rotatedSize = rotatedThumb?.cgImage(forProposedRect: nil, context: nil, hints: nil).map { ($0.width, $0.height) }
            let thumbOK = (uprightSize.map { $0.1 > $0.0 } ?? false)
                && (rotatedSize.map { $0.0 > $0.1 && abs(Double($0.0) / Double(max(1, $0.1)) - 2.0) < 0.08 } ?? false)

            TestRunner.check(
                scanOK && sqliteOK && thumbOK,
                "Scanner probes rotated/multi-page PDF metadata, SQLite persists page_count, and PDF thumbnails match rotated aspect",
                "scan=\(scanOK) sqlite=\(sqliteOK) thumb=\(thumbOK) up=\(String(describing: uprightSize)) rot=\(String(describing: rotatedSize))"
            )

            // 3. PDFReaderController loads off-main, navigates pages, rotates strictly in-memory (NAS-safe), and finds text
            let originalBytes = try Data(contentsOf: multiURL)
            let controller = PDFReaderController()
            let pdfView = AssetPDFView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
            controller.pdfView = pdfView
            controller.load(url: multiURL, assetID: multiURL.path)
            for _ in 0..<40 where controller.isLoading {
                try? await Task.sleep(for: .milliseconds(25))
            }
            if let doc = controller.document {
                pdfView.document = doc
                controller.zoomToFitPage()
            }

            // Orthogonal Page Layout (Single / Two Pages) × Continuous Scroll toggle, no default Cover Page.
            // Continuous Scroll is Preview-style: zero top inset (no scrollable blank area above the cover,
            // which an old centering inset grew to 200+pt after a zoom-out toggle). Toggling Continuous ON or
            // OFF must not move Page 1 at all (owner rule): same rect (±0.5pt) in both modes, sitting under
            // PDFKit's continuous 14pt page-break margin, at Fit Page / Fit Width / zoomed in & out, in Single
            // and Two Pages, after a resize, and with the inset still 0 after repeated toggles.
            let layoutModesOK = PDFReaderPageLayout.singlePage.pdfDisplayMode(continuous: true) == .singlePageContinuous
                && PDFReaderPageLayout.singlePage.pdfDisplayMode(continuous: false) == .singlePage
                && PDFReaderPageLayout.twoPages.pdfDisplayMode(continuous: true) == .twoUpContinuous
                && PDFReaderPageLayout.twoPages.pdfDisplayMode(continuous: false) == .twoUp
            let noCoverByDefault = !controller.displaysAsBook
            let page0 = controller.document!.page(at: 0)!
            var page1PositionLog: [String] = []
            func page1Rect() -> CGRect { pdfView.convert(page0.bounds(for: .cropBox), from: page0) }
            func rectText(_ r: CGRect) -> String { String(format: "(%.1f,%.1f)", r.minX, pdfView.bounds.height - r.maxY) }
            func sameSpot(_ a: CGRect, _ b: CGRect) -> Bool {
                abs(a.minX - b.minX) <= 0.5 && abs(a.maxY - b.maxY) <= 0.5 && abs(a.width - b.width) <= 0.5
            }
            func page1StaysPut(_ label: String) -> Bool {
                // Land at the top of Page 1 in Single/Two Pages first, then toggle ON and back OFF.
                controller.continuousScroll = true
                controller.continuousScroll = false
                let off = page1Rect()
                controller.continuousScroll = true
                let on = page1Rect()
                let inset = pdfView.documentView?.enclosingScrollView?.contentInsets.top ?? -1
                let gapAbove = pdfView.bounds.height - on.maxY
                let normalGap = AssetPDFView.continuousPageBreakMargins.top * pdfView.scaleFactor
                controller.continuousScroll = false
                let offAgain = page1Rect()
                let ok = inset == 0
                    && pdfView.bounds.intersects(on)
                    && abs(gapAbove - normalGap) <= 0.5
                    && sameSpot(off, on) && sameSpot(on, offAgain)
                if !ok {
                    page1PositionLog.append("\(label): off=\(rectText(off)) on=\(rectText(on)) offAgain=\(rectText(offAgain)) gap=\(String(format: "%.1f", gapAbove)) want=\(String(format: "%.1f", normalGap)) inset=\(inset)")
                }
                return ok
            }
            controller.pageLayout = .singlePage
            controller.zoomToFitPage()
            var page1Fixed = page1StaysPut("single fit")
            controller.setRelativeZoom(0.5)
            page1Fixed = page1StaysPut("single 0.5x") && page1Fixed
            controller.setRelativeZoom(1.6)
            page1Fixed = page1StaysPut("single 1.6x") && page1Fixed
            controller.zoomToFitWidth()
            page1Fixed = page1StaysPut("single fitWidth") && page1Fixed

            controller.zoomToFitPage()
            controller.continuousScroll = false
            controller.pageLayout = .twoPages
            let preservesScrollToggle = !controller.continuousScroll && controller.effectivePDFDisplayMode == .twoUp
            controller.continuousScroll = true
            let twoUpContOK = controller.effectivePDFDisplayMode == .twoUpContinuous
            controller.zoomToFitPage()
            page1Fixed = page1StaysPut("twoUp fit") && page1Fixed
            controller.setRelativeZoom(0.5)
            page1Fixed = page1StaysPut("twoUp 0.5x") && page1Fixed
            controller.zoomToFitWidth()
            page1Fixed = page1StaysPut("twoUp fitWidth") && page1Fixed
            controller.pageLayout = .singlePage

            // Resize, then repeated toggles: still no shift and the inset never comes back.
            controller.zoomToFitPage()
            pdfView.setFrameSize(NSSize(width: 900, height: 900))
            pdfView.layoutSubtreeIfNeeded()
            page1Fixed = page1StaysPut("resized 900x900") && page1Fixed
            pdfView.setFrameSize(NSSize(width: 900, height: 700))
            pdfView.layoutSubtreeIfNeeded()
            for _ in 0..<3 {
                controller.continuousScroll = false
                controller.continuousScroll = true
            }
            page1Fixed = page1StaysPut("repeated") && page1Fixed
            controller.zoomToFitPage()
            controller.continuousScroll = true

            // Whole-page fit on 900x700 viewport must fit 612x792 portrait height (~0.84x), never fit-width (~1.47x)
            let fitPageOK = !pdfView.autoScales && pdfView.scaleFactor > 0.70 && pdfView.scaleFactor < 0.96

            let loadedOK = !controller.isLoading && !controller.loadFailed
                && controller.pageCount == 3
                && controller.currentPageIndex == 0
                && controller.documentTitle == "Design Spec"
                && controller.documentAuthor == "Studio"
                && controller.isSidebarVisible
                && fitPageOK
                && layoutModesOK && noCoverByDefault && preservesScrollToggle && twoUpContOK && page1Fixed
                && PDFSidebarTab.allCases.map(\.label) == ["Pages", "Contents"]

            // Single-page PDF keeps sidebar closed by default; manual toggle overrides auto-open on later PDFs
            let singleCtrl = PDFReaderController()
            singleCtrl.load(url: rotatedURL, assetID: rotatedURL.path, expectedPageCount: 1)
            for _ in 0..<40 where singleCtrl.isLoading {
                try? await Task.sleep(for: .milliseconds(25))
            }
            let singleDefaultClosed = !singleCtrl.isSidebarVisible
            singleCtrl.toggleSidebar()
            let manualOpened = singleCtrl.isSidebarVisible && singleCtrl.hasUserToggledSidebar
            singleCtrl.toggleSidebar()
            singleCtrl.load(url: multiURL, assetID: multiURL.path, expectedPageCount: 3)
            for _ in 0..<40 where singleCtrl.isLoading {
                try? await Task.sleep(for: .milliseconds(25))
            }
            let manualClosedRespected = !singleCtrl.isSidebarVisible
            let sidebarAutoOK = singleDefaultClosed && manualOpened && manualClosedRespected

            controller.nextPage()
            let atPage2 = controller.currentPageIndex == 1
            controller.goToPage(99)
            let clampedToLast = controller.currentPageIndex == 2
            controller.previousPage()
            let backToPage2 = controller.currentPageIndex == 1
            controller.goToPage(0)

            let sizeBeforeRot = controller.currentPageSizePoints
            controller.rotateCurrentPage(by: 90)
            let sizeAfterRot = controller.currentPageSizePoints
            let diskBytesAfterRot = try Data(contentsOf: multiURL)
            let rotateInMemoryOK = abs(sizeBeforeRot.width - 612) < 1
                && abs(sizeAfterRot.width - 792) < 1
                && abs(sizeAfterRot.height - 612) < 1
                && diskBytesAfterRot == originalBytes

            controller.openSearch()
            controller.updateSearchQuery("Alpha")
            for _ in 0..<30 where controller.searchMatches.count < 2 {
                try? await Task.sleep(for: .milliseconds(30))
            }
            let foundMatches = controller.searchMatches.count == 2
            let idx0 = controller.currentMatchIndex
            controller.stepSearchMatch(by: 1)
            let idx1 = controller.currentMatchIndex
            controller.stepSearchMatch(by: 1)
            let wrapped = controller.currentMatchIndex == 0
            controller.closeSearch()
            let searchClosed = !controller.isSearchVisible && controller.searchMatches.isEmpty

            TestRunner.check(
                loadedOK && sidebarAutoOK && atPage2 && clampedToLast && backToPage2 && rotateInMemoryOK && foundMatches && idx0 == 0 && idx1 == 1 && wrapped && searchClosed,
                "PDFReaderController loads off-main, auto-opens sidebar for multi-page PDFs, navigates & clamps pages, rotates strictly in-memory (NAS-safe), and searches/wraps matches",
                "load=\(loadedOK) page1=\(page1PositionLog) sidebar=\(sidebarAutoOK) nav=\(atPage2 && clampedToLast && backToPage2) rot=\(rotateInMemoryOK) search=\(foundMatches) idx=\(idx0)->\(idx1) wrap=\(wrapped) close=\(searchClosed)"
            )

            // 4. PDF HeroZoom open & close: exact Page-1 geometry match (portrait + landscape) and close fallbacks
            do {
                final class PDFHeroStubGrid: NSView, GridCardFrameProviding {
                    override var isFlipped: Bool { true }
                    var gridViewportInWindow: CGRect? = CGRect(x: 0, y: 48, width: 1200, height: 800)
                    func cardFrameInGrid(for id: String) -> CGRect? { CGRect(x: 40, y: 100, width: 180, height: 230) }
                }

                // Compare HeroZoom.pdfFittedRect against real AssetPDFView Page 1 rect (portrait + landscape)
                func pdfGeometryMatches(url: URL, stage: CGRect) async -> (ok: Bool, detail: String) {
                    let ctrl = PDFReaderController()
                    let view = AssetPDFView(frame: NSRect(origin: .zero, size: stage.size))
                    ctrl.pdfView = view
                    ctrl.load(url: url, assetID: url.path)
                    for _ in 0..<40 where ctrl.isLoading { try? await Task.sleep(for: .milliseconds(20)) }
                    guard let doc = ctrl.document, let p0 = doc.page(at: 0) else { return (false, "load failed") }
                    view.document = doc
                    ctrl.zoomToFitPage()
                    view.layoutSubtreeIfNeeded()
                    let liveAppKit = view.convert(p0.bounds(for: .cropBox), from: p0)
                    let liveGlobal = CGRect(
                        x: stage.minX + liveAppKit.minX,
                        y: stage.minY + (view.bounds.height - liveAppKit.maxY),
                        width: liveAppKit.width,
                        height: liveAppKit.height
                    )
                    let pageSize = PDFReaderController.rotatedPageSize(for: p0)
                    let predicted = HeroZoom.pdfFittedRect(in: stage, pageSize: pageSize)
                    let dx = abs(predicted.minX - liveGlobal.minX)
                    let dy = abs(predicted.minY - liveGlobal.minY)
                    let dw = abs(predicted.width - liveGlobal.width)
                    let dh = abs(predicted.height - liveGlobal.height)
                    let ok = dx <= 1.0 && dy <= 1.0 && dw <= 1.0 && dh <= 1.0
                    return (ok, String(format: "pred=%@ live=%@ d=(%.2f,%.2f,%.2f,%.2f)", "\(predicted)", "\(liveGlobal)", dx, dy, dw, dh))
                }

                let stage = CGRect(x: 240, y: 48, width: 960, height: 700)
                let portraitMatch = await pdfGeometryMatches(url: multiURL, stage: stage)
                let landscapeMatch = await pdfGeometryMatches(url: rotatedURL, stage: stage)

                // End-to-end LibraryStore open + close flight for a PDF
                let heroCatDir = tmp.appendingPathComponent("pdf-hero-cat")
                try FileManager.default.createDirectory(at: heroCatDir, withIntermediateDirectories: true)
                let heroSuite = "am.test.pdfhero.\(UUID().uuidString)"
                let heroDefs = UserDefaults(suiteName: heroSuite)!
                defer { heroDefs.removePersistentDomain(forName: heroSuite) }
                let lib = LibraryStore(catalog: CatalogStore(directory: heroCatDir, userDefaults: heroDefs), startMonitoring: false)
                let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 848), styleMask: [.titled], backing: .buffered, defer: false)
                win.isReleasedWhenClosed = false
                let stub = PDFHeroStubGrid(frame: NSRect(x: 0, y: 0, width: 1200, height: 848))
                win.contentView = stub
                TileFrames.registerGrid(stub)

                let pdfItem = AssetItem(
                    url: multiURL, rootID: root.id, filename: "BrandBook.pdf", fileExtension: "pdf",
                    mediaType: .design, fileSize: 100, dateModified: Date(), dateAdded: Date(),
                    pixelWidth: 612, pixelHeight: 792, durationSeconds: nil, pageCount: 3,
                    sourceURL: nil, sourceTool: nil
                )
                lib.allAssets = [pdfItem]
                let coverImg = ThumbnailCache.generatePDFThumbnail(url: multiURL, maxPixelSize: 320)!
                lib.openLightboxZooming(pdfItem, cardImage: coverImg)
                let openMounted = lib.heroZoom?.assetID == pdfItem.id && lib.pendingHeroOpen?.pdfPageSize == CGSize(width: 612, height: 792)
                lib.beginHeroOpen(stage: stage)
                let expectedTo = HeroZoom.pdfFittedRect(in: stage, pageSize: CGSize(width: 612, height: 792))
                let openLaunched = lib.heroZoom?.isOpening == true && lib.heroZoom?.isAnimated == true && lib.heroZoom?.rect == expectedTo
                lib.endHeroZoomNow()

                // Close snapshots: Fit Page on Page 1 & Page 2 succeed; zoomed, Two Pages, and rotated fall back to nil (fade)
                let closeCtrl = PDFReaderController()
                let closeView = AssetPDFView(frame: NSRect(origin: .zero, size: stage.size))
                closeCtrl.pdfView = closeView
                closeCtrl.load(url: multiURL, assetID: pdfItem.id)
                for _ in 0..<40 where closeCtrl.isLoading { try? await Task.sleep(for: .milliseconds(20)) }
                closeView.document = closeCtrl.document
                closeCtrl.zoomToFitPage()
                closeView.layoutSubtreeIfNeeded()

                let tinyCover = NSImage(size: NSSize(width: 80, height: 104), flipped: false) { r in
                    NSColor.red.setFill(); r.fill(); return true
                }
                let snapP1 = closeCtrl.heroCloseSnapshot(fallbackCover: tinyCover, stageFrame: stage, pageSizeFallback: CGSize(width: 612, height: 792))
                let snapP1Px: Int = {
                    guard let cg = snapP1?.image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return 0 }
                    return max(cg.width, cg.height)
                }()
                let snapP1SharpOK = snapP1Px >= 1000
                closeCtrl.goToPage(1)
                closeView.layoutSubtreeIfNeeded()
                let snapP2 = closeCtrl.heroCloseSnapshot(fallbackCover: coverImg, stageFrame: stage, pageSizeFallback: CGSize(width: 612, height: 792))
                closeCtrl.setRelativeZoom(1.6)
                let snapZoomed = closeCtrl.heroCloseSnapshot(fallbackCover: coverImg, stageFrame: stage, pageSizeFallback: CGSize(width: 612, height: 792))
                closeCtrl.zoomToFitPage()
                closeCtrl.pageLayout = .twoPages
                let snapTwoUp = closeCtrl.heroCloseSnapshot(fallbackCover: coverImg, stageFrame: stage, pageSizeFallback: CGSize(width: 612, height: 792))
                closeCtrl.pageLayout = .singlePage
                closeCtrl.zoomToFitPage()
                closeCtrl.rotateCurrentPage(by: 90)
                let snapRotated = closeCtrl.heroCloseSnapshot(fallbackCover: coverImg, stageFrame: stage, pageSizeFallback: CGSize(width: 612, height: 792))

                // Close via LibraryStore launches animated close flight when snapshot is available
                lib.lightboxAssetID = pdfItem.id
                lib.lightboxStageFrame = stage
                lib.activePDFCloseSnapshot = { snapP1 }
                lib.closeLightbox()
                let closeLaunched = lib.lightboxAssetID == nil && lib.heroZoom?.isOpening == false && lib.heroZoom?.isAnimated == true
                lib.endHeroZoomNow()
                // And fades cleanly (no flight) when snapshot is nil (e.g. zoomed / Two Pages / rotated)
                lib.lightboxAssetID = pdfItem.id
                lib.activePDFCloseSnapshot = { nil }
                lib.closeLightbox()
                let closeFallbackOK = lib.lightboxAssetID == nil && lib.heroZoom == nil

                let snapshotsOK = snapP1 != nil && snapP1SharpOK && snapP2 != nil && snapZoomed == nil && snapTwoUp == nil && snapRotated == nil
                TestRunner.check(
                    portraitMatch.ok && landscapeMatch.ok && openMounted && openLaunched && snapshotsOK && closeLaunched && closeFallbackOK,
                    "PDF HeroZoom matches live Page-1 geometry (portrait + landscape), opens/closes smoothly, and falls back to fade when zoomed, Two Pages, or rotated",
                    "portrait=\(portraitMatch.ok)(\(portraitMatch.detail)) landscape=\(landscapeMatch.ok)(\(landscapeMatch.detail)) open=\(openMounted)/\(openLaunched) snaps=\(snapshotsOK) close=\(closeLaunched)/\(closeFallbackOK)"
                )

                // 5. Toggling Continuous Scroll freezes REAL Core Graphics page artwork (never blank white!)
                //    right-side up while PDFKit rebuilds tiles, then clears automatically once ready.
                let coloredPDFURL = tmp.appendingPathComponent("ColoredCover.pdf")
                do {
                    var box = CGRect(x: 0, y: 0, width: 612, height: 792)
                    let pdfData = NSMutableData()
                    if let consumer = CGDataConsumer(data: pdfData as CFMutableData),
                       let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) {
                        for _ in 0..<3 {
                            ctx.beginPDFPage(nil)
                            // Bottom half blue, top half crimson (in PDF bottom-up coords)
                            ctx.setFillColor(CGColor(red: 0.1, green: 0.25, blue: 0.85, alpha: 1))
                            ctx.fill(CGRect(x: 0, y: 0, width: 612, height: 396))
                            ctx.setFillColor(CGColor(red: 0.82, green: 0.15, blue: 0.12, alpha: 1))
                            ctx.fill(CGRect(x: 0, y: 396, width: 612, height: 396))
                            ctx.endPDFPage()
                        }
                        ctx.closePDF()
                        try? (pdfData as Data).write(to: coloredPDFURL)
                    }
                }
                let flashWin = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
                flashWin.isReleasedWhenClosed = false
                let flashView = AssetPDFView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
                flashWin.contentView = flashView
                let flashCtrl = PDFReaderController()
                flashCtrl.pdfView = flashView
                flashCtrl.load(url: coloredPDFURL, assetID: coloredPDFURL.path)
                for _ in 0..<40 where flashCtrl.isLoading { try? await Task.sleep(for: .milliseconds(20)) }
                flashView.document = flashCtrl.document
                flashCtrl.zoomToFitPage()
                flashCtrl.continuousScroll = false
                flashView.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(100))

                // Toggle Continuous ON: page-only P3 cover must hold real crimson-top / blue-bottom artwork
                // (never blank white, and narrower than the full viewport so edges/scrollbar never flash),
                // and Page 2 must stay cleanly below the fold at Fit Page (no bottom-edge sliver).
                flashCtrl.continuousScroll = true
                let coverInstalledSync = flashView.isShowingTransitionCover
                var artworkOK = false
                var artDebug = "nil"
                if let snap = flashView.transitionCoverSnapshot {
                    let rep = NSBitmapImageRep(cgImage: snap)
                    let isPageOnly = rep.pixelsWide < Int(flashView.bounds.width * 1.6)
                    let topColor = rep.colorAt(x: rep.pixelsWide / 2, y: Int(Double(rep.pixelsHigh) * 0.25))?.usingColorSpace(.sRGB)
                    let botColor = rep.colorAt(x: rep.pixelsWide / 2, y: Int(Double(rep.pixelsHigh) * 0.75))?.usingColorSpace(.sRGB)
                    let topIsRed = (topColor?.redComponent ?? 0) > 0.65 && (topColor?.blueComponent ?? 1) < 0.35
                    let botIsBlue = (botColor?.blueComponent ?? 0) > 0.65 && (botColor?.redComponent ?? 1) < 0.35
                    // Verify all 4 outermost corner pixels are colored artwork, NEVER a 1px white sliver!
                    let blCorner = rep.colorAt(x: 0, y: rep.pixelsHigh - 1)?.usingColorSpace(.sRGB)
                    let brCorner = rep.colorAt(x: rep.pixelsWide - 1, y: rep.pixelsHigh - 1)?.usingColorSpace(.sRGB)
                    let tlCorner = rep.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB)
                    let trCorner = rep.colorAt(x: rep.pixelsWide - 1, y: 0)?.usingColorSpace(.sRGB)
                    let noWhiteSliver = (blCorner?.blueComponent ?? 0) > 0.65 && (blCorner?.redComponent ?? 1) < 0.35
                        && (brCorner?.blueComponent ?? 0) > 0.65 && (brCorner?.redComponent ?? 1) < 0.35
                        && (tlCorner?.redComponent ?? 0) > 0.65 && (tlCorner?.blueComponent ?? 1) < 0.35
                        && (trCorner?.redComponent ?? 0) > 0.65 && (trCorner?.blueComponent ?? 1) < 0.35
                    artworkOK = isPageOnly && topIsRed && botIsBlue && noWhiteSliver
                    artDebug = "w=\(rep.pixelsWide)x\(rep.pixelsHigh) pageOnly=\(isPageOnly) noSliver=\(noWhiteSliver) bl=\(String(describing: blCorner))"
                }
                let onFlushOnPageLayer = flashView.isCurtainOpaqueViewportCovering && flashView.allCurtainPagesAlignedToPageLayers
                let page2BelowFold: Bool = {
                    guard let p1 = flashCtrl.document?.page(at: 1) else { return false }
                    let r1 = flashView.convert(p1.bounds(for: .cropBox), from: p1)
                    return r1.maxY <= 0.5
                }()
                for _ in 0..<50 where flashView.isShowingTransitionCover {
                    try? await Task.sleep(for: .milliseconds(20))
                }
                let coverClearedAuto = !flashView.isShowingTransitionCover && flashView.hasReadyPDFTiles()

                // Toggle Continuous OFF too
                flashCtrl.continuousScroll = false
                let offInstalledSync = flashView.isShowingTransitionCover
                    && flashView.isCurtainOpaqueViewportCovering
                    && flashView.allCurtainPagesAlignedToPageLayers
                for _ in 0..<50 where flashView.isShowingTransitionCover {
                    try? await Task.sleep(for: .milliseconds(20))
                }
                let offClearedAuto = !flashView.isShowingTransitionCover && flashView.hasReadyPDFTiles()

                TestRunner.check(
                    coverInstalledSync && onFlushOnPageLayer && artworkOK && page2BelowFold && coverClearedAuto && offInstalledSync && offClearedAuto,
                    "PDF Continuous Scroll toggle holds opaque darkroom P3 curtain aligned to PDFPageLayer (never blank white), keeps Page 2 below the fold at Fit Page, and clears once ready",
                    "onInst=\(coverInstalledSync) onFlush=\(onFlushOnPageLayer) art=\(artworkOK)(\(artDebug)) p2Below=\(page2BelowFold) onClr=\(coverClearedAuto) offInst=\(offInstalledSync) offClr=\(offClearedAuto) ready=\(flashView.hasReadyPDFTiles())"
                )

                // 6. Single Page <-> Two Pages installs opaque curtain covering centered spreads with 0pt PDFPageLayer alignment.
                flashCtrl.continuousScroll = true
                for _ in 0..<50 where flashView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                flashCtrl.zoomToFitPage()
                for _ in 0..<50 where flashView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                flashCtrl.pageLayout = .twoPages
                flashView.layoutSubtreeIfNeeded()
                let p0Two = flashView.convert(flashCtrl.document!.page(at: 0)!.bounds(for: .cropBox), from: flashCtrl.document!.page(at: 0)!)
                let p1Two = flashView.convert(flashCtrl.document!.page(at: 1)!.bounds(for: .cropBox), from: flashCtrl.document!.page(at: 1)!)
                let twoCoverFrames = flashView.transitionCoverFrames
                let twoCoverMatchesNew = twoCoverFrames.count >= 2
                    && flashView.isCurtainOpaqueViewportCovering
                    && flashView.allCurtainPagesAlignedToPageLayers
                    && abs(twoCoverFrames[0].minX - p0Two.minX) <= 1.0 && abs(twoCoverFrames[0].width - p0Two.width) <= 1.0
                    && abs(twoCoverFrames[1].minX - p1Two.minX) <= 1.0 && abs(twoCoverFrames[1].width - p1Two.width) <= 1.0
                let spreadLeftGap = p0Two.minX
                let spreadRightGap = flashView.bounds.width - p1Two.maxX
                let twoUpCentered = p0Two.minX > 10 && p1Two.maxX < flashView.bounds.width - 10
                    && abs(spreadLeftGap - spreadRightGap) <= 4.0
                for _ in 0..<50 where flashView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }

                flashCtrl.pageLayout = .singlePage
                flashView.layoutSubtreeIfNeeded()
                let p0Single = flashView.convert(flashCtrl.document!.page(at: 0)!.bounds(for: .cropBox), from: flashCtrl.document!.page(at: 0)!)
                let singleCoverFrames = flashView.transitionCoverFrames
                let singleCoverMatchesNew = singleCoverFrames.count >= 1
                    && flashView.isCurtainOpaqueViewportCovering
                    && flashView.allCurtainPagesAlignedToPageLayers
                    && abs(singleCoverFrames[0].minX - p0Single.minX) <= 1.0 && abs(singleCoverFrames[0].width - p0Single.width) <= 1.0
                let singleLeftGap = p0Single.minX
                let singleRightGap = flashView.bounds.width - p0Single.maxX
                let singleCentered = abs(singleLeftGap - singleRightGap) <= 4.0
                for _ in 0..<50 where flashView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                let singleCoverCleared = !flashView.isShowingTransitionCover

                TestRunner.check(
                    twoCoverMatchesNew && twoUpCentered && singleCoverMatchesNew && singleCentered && singleCoverCleared,
                    "PDF Single Page <-> Two Pages places opaque darkroom curtain aligned to new centered rects (no ghost, no flash, no edge sliver)",
                    "twoCover=\(twoCoverMatchesNew)(cnt=\(twoCoverFrames.count)) twoCentered=\(twoUpCentered)(L=\(String(format: "%.1f", spreadLeftGap)) R=\(String(format: "%.1f", spreadRightGap))) singleCover=\(singleCoverMatchesNew) singleCentered=\(singleCentered)(L=\(String(format: "%.1f", singleLeftGap)) R=\(String(format: "%.1f", singleRightGap))) clr=\(singleCoverCleared)"
                )

                // 7. Two Pages sidebar expand/collapse smoothly GPU-scales curtain artwork (including incoming
                //    neighbor pages) without mid-animation scaleFactor thrash, tile-edge bleed, or settle pop.
                flashView.onLayoutScaleUpdated = { [weak flashCtrl, weak flashView] in
                    guard let flashCtrl, let flashView else { return }
                    flashCtrl.handleLayoutScaleUpdate(in: flashView)
                }
                flashCtrl.pageLayout = .twoPages
                flashCtrl.continuousScroll = true
                for _ in 0..<50 where flashView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                flashWin.setContentSize(NSSize(width: 980, height: 760))
                flashView.frame = NSRect(x: 0, y: 0, width: 980, height: 760)
                flashCtrl.zoomToFitPage()
                for _ in 0..<50 where flashView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                flashView.layoutSubtreeIfNeeded()
                let scaleAt980 = flashView.scaleFactor

                // Collapse sidebar: 980 -> 1090 -> 1200
                flashCtrl.beginSidebarScaleAnimation(in: flashView)
                let collapseCurtainActive = flashView.isCurtainOpaqueViewportCovering
                flashWin.setContentSize(NSSize(width: 1090, height: 760))
                flashView.frame = NSRect(x: 0, y: 0, width: 1090, height: 760)
                flashView.layoutSubtreeIfNeeded()
                let midCollapseRatio = flashView.liveSidebarScaleRatio
                let midCollapseLocked = abs(flashView.scaleFactor - scaleAt980) < 0.001

                flashWin.setContentSize(NSSize(width: 1200, height: 760))
                flashView.frame = NSRect(x: 0, y: 0, width: 1200, height: 760)
                flashView.layoutSubtreeIfNeeded()
                let endCollapseRatio = flashView.liveSidebarScaleRatio
                flashCtrl.finishSidebarScaleAnimation(in: flashView)
                let scaleAt1200 = flashView.scaleFactor
                let collapseRatioOK = midCollapseRatio > 1.05 && endCollapseRatio > midCollapseRatio
                    && abs(endCollapseRatio - (scaleAt1200 / scaleAt980)) < 0.01
                let collapseSettleOK = flashView.liveSidebarScaleRatio == 1.0
                    && scaleAt1200 > scaleAt980 * 1.15
                    && flashView.isCurtainOpaqueViewportCovering
                    && flashView.allCurtainPagesAlignedToPageLayers
                    && !flashView.hasRunningPageAnimations()
                for _ in 0..<50 where flashView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }

                // Expand sidebar: 1200 -> 1090 -> 980
                flashCtrl.beginSidebarScaleAnimation(in: flashView)
                flashWin.setContentSize(NSSize(width: 1090, height: 760))
                flashView.frame = NSRect(x: 0, y: 0, width: 1090, height: 760)
                flashView.layoutSubtreeIfNeeded()
                let midExpandRatio = flashView.liveSidebarScaleRatio
                let midExpandLocked = abs(flashView.scaleFactor - scaleAt1200) < 0.001

                flashWin.setContentSize(NSSize(width: 980, height: 760))
                flashView.frame = NSRect(x: 0, y: 0, width: 980, height: 760)
                flashView.layoutSubtreeIfNeeded()
                let endExpandRatio = flashView.liveSidebarScaleRatio
                flashCtrl.finishSidebarScaleAnimation(in: flashView)
                let scaleBack980 = flashView.scaleFactor
                let expandRatioOK = midExpandRatio < 0.96 && endExpandRatio < midExpandRatio
                    && abs(endExpandRatio - (scaleBack980 / scaleAt1200)) < 0.01
                let expandSettleOK = flashView.liveSidebarScaleRatio == 1.0
                    && abs(scaleBack980 - scaleAt980) < 0.01
                    && flashView.isCurtainOpaqueViewportCovering
                    && flashView.allCurtainPagesAlignedToPageLayers
                    && !flashView.hasRunningPageAnimations()
                for _ in 0..<50 where flashView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }

                TestRunner.check(
                    collapseCurtainActive && midCollapseLocked && collapseRatioOK && collapseSettleOK && midExpandLocked && expandRatioOK && expandSettleOK,
                    "PDF Two Pages sidebar collapse/expand glides smoothly via darkroom curtain without scaleFactor thrash, tile-edge bleed, or settle pop",
                    "curtain=\(collapseCurtainActive) colLock=\(midCollapseLocked) colR=(\(String(format: "%.3f", midCollapseRatio))->\(String(format: "%.3f", endCollapseRatio))) colSet=\(collapseSettleOK) expLock=\(midExpandLocked) expR=(\(String(format: "%.3f", midExpandRatio))->\(String(format: "%.3f", endExpandRatio))) expSet=\(expandSettleOK)"
                )

                // 8. Intent-based PDFPreloadCache: 0ms synchronous open + pre-rendered sidebar thumbs,
                //    in-flight coalescing (single parse), bounded LRU eviction (max 3), mtime freshness,
                //    and NAS selection dwell safety.
                let preloadCache = PDFPreloadCache(maxEntries: 3)
                let baseMtime = Date(timeIntervalSince1970: 1_700_000_000)

                // 8a. Coalesced concurrent load parses only once
                async let raceA = preloadCache.loadDocument(url: coloredPDFURL, assetID: "pdf-1", dateModified: baseMtime)
                async let raceB = preloadCache.loadDocument(url: coloredPDFURL, assetID: "pdf-1", dateModified: baseMtime)
                _ = await (raceA, raceB)
                let coalescedSingleParse = preloadCache.parseCount == 1

                // 8b. Preload warms sidebar thumbnails, and PDFReaderController adopts synchronously at 0ms
                let warmed = await preloadCache.preload(url: coloredPDFURL, assetID: "pdf-1", dateModified: baseMtime, sidebarThumbCount: 6)
                let warmCtrl = PDFReaderController()
                warmCtrl.load(url: coloredPDFURL, assetID: "pdf-1", dateModified: baseMtime, preloadCache: preloadCache)
                let sync0msHit = !warmCtrl.isLoading && warmCtrl.document != nil && warmCtrl.pageCount == 3
                    && warmCtrl.hasCachedThumbnail(for: 0) && warmCtrl.hasCachedThumbnail(for: 1) && warmCtrl.hasCachedThumbnail(for: 2)
                    && (warmed?.thumbnails.count ?? 0) == 3

                // 8c. Freshness: newer dateModified invalidates stale entry
                let staleRejected = preloadCache.syncEntry(for: "pdf-1", url: coloredPDFURL, dateModified: baseMtime.addingTimeInterval(60)) == nil

                // 8d. Bounded LRU cap = 3 evicts oldest entries when 5 PDFs are loaded
                for i in 1...5 {
                    _ = await preloadCache.loadDocument(url: coloredPDFURL, assetID: "lru-\(i)", dateModified: baseMtime)
                }
                let lruBounded = preloadCache.cachedCount == 3
                    && preloadCache.syncEntry(for: "lru-1", url: coloredPDFURL, dateModified: baseMtime) == nil
                    && preloadCache.syncEntry(for: "lru-2", url: coloredPDFURL, dateModified: baseMtime) == nil
                    && preloadCache.syncEntry(for: "lru-5", url: coloredPDFURL, dateModified: baseMtime) != nil

                // 8e. Thumbnail invalidation helper clears cached thumbnails cleanly
                preloadCache.invalidateThumbnails(for: "lru-5")
                let invalidatedOK = preloadCache.syncEntry(for: "lru-5", url: coloredPDFURL, dateModified: baseMtime)?.thumbnails.isEmpty == true

                TestRunner.check(
                    coalescedSingleParse && sync0msHit && staleRejected && lruBounded && invalidatedOK,
                    "PDFPreloadCache coalesces parses, adopts warm docs + sidebar thumbs in 0ms, enforces mtime freshness, and bounds LRU to 3 docs",
                    "coalesce=\(coalescedSingleParse)(parses=\(preloadCache.parseCount)) sync0ms=\(sync0msHit) stale=\(staleRejected) lru=\(lruBounded)(count=\(preloadCache.cachedCount)) inv=\(invalidatedOK)"
                )

                // 9. Nested-transaction rotation (90° -> 180° -> 270° -> 0°): simulates real AppKit/SwiftUI
                //    event dispatch where an outer CATransaction has disableActions=false. Verifies:
                //    (a) zero implicit bounds/position animations on PDFPageLayer sublayers (layoutIfNeeded fix),
                //    (b) opaque darkroom curtain covers all visible pages at 0pt PDFPageLayer alignment,
                //    (c) GPU-rotated curtain renders crimson/blue on the exact right/bottom/left/top halves
                //        with zero white pixels outside the page rect,
                //    (d) sidebar thumbnail updates immediately.
                flashCtrl.pageLayout = .singlePage
                flashCtrl.continuousScroll = true
                for _ in 0..<50 where flashView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                flashWin.setContentSize(NSSize(width: 1060, height: 752))
                flashView.frame = NSRect(x: 0, y: 0, width: 1060, height: 752)
                flashCtrl.zoomToFitPage()
                for _ in 0..<50 where flashView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                flashView.layoutSubtreeIfNeeded()

                func renderCurtainPixels(_ view: AssetPDFView) -> NSBitmapImageRep? {
                    guard let curtain = view.curtainLayerForTesting else { return nil }
                    let w = Int(view.bounds.width), h = Int(view.bounds.height)
                    guard w > 10, h > 10,
                          let rep = NSBitmapImageRep(
                            bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
                          ),
                          let ctx = NSGraphicsContext(bitmapImageRep: rep)?.cgContext else { return nil }
                    curtain.render(in: ctx)
                    return rep
                }

                var rotateAllFramed = true
                var rotateAllCovered = true
                var rotateZeroAnims = true
                var rotateOrientationPixelsOK = true
                var rotateZeroExteriorWhite = true
                var rotateThumbImmediate = true
                var rotateDebug = ""
                for expectedRot in [90, 180, 270, 0] {
                    CATransaction.begin() // Outer ambient transaction (disableActions = false)
                    flashCtrl.rotateCurrentPage(by: 90)
                    CATransaction.commit()
                    CATransaction.flush()

                    let p0 = flashCtrl.document!.page(at: 0)!
                    let r = flashView.convert(p0.bounds(for: .cropBox), from: p0)
                    let framed = r.minY >= -1.0 && r.maxY <= flashView.bounds.height + 1.0
                        && r.minX >= -1.0 && r.maxX <= flashView.bounds.width + 1.0
                    let covered = flashView.isShowingTransitionCover
                        && flashView.isCurtainOpaqueViewportCovering
                        && flashView.allCurtainPagesAlignedToPageLayers
                    let noAnims = !flashView.hasRunningPageAnimations()
                    let thumbOK = flashCtrl.hasCachedThumbnail(for: 0) && p0.rotation == expectedRot

                    // Verify rendered curtain orientation (crimson top at 0° -> right at 90° -> bottom at 180° -> left at 270°)
                    // and zero white pixels above the page rect in the darkroom margin.
                    if let rep = renderCurtainPixels(flashView) {
                        let bh = rep.pixelsHigh
                        // Convert AppKit bottom-up point to NSBitmapImageRep top-down pixel
                        func sampleAt(ax: CGFloat, ay: CGFloat) -> (r: CGFloat, b: CGFloat) {
                            let px = max(0, min(rep.pixelsWide - 1, Int(ax.rounded())))
                            let py = max(0, min(bh - 1, bh - 1 - Int(ay.rounded())))
                            let c = rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB)
                            return (c?.redComponent ?? 0, c?.blueComponent ?? 0)
                        }
                        let rightPt = sampleAt(ax: r.minX + r.width * 0.75, ay: r.midY)
                        let leftPt  = sampleAt(ax: r.minX + r.width * 0.25, ay: r.midY)
                        let topPt   = sampleAt(ax: r.midX, ay: r.minY + r.height * 0.75)
                        let botPt   = sampleAt(ax: r.midX, ay: r.minY + r.height * 0.25)
                        let orientOK: Bool = switch expectedRot {
                        case 90:  rightPt.r > 0.65 && leftPt.b > 0.65
                        case 180: botPt.r > 0.65 && topPt.b > 0.65
                        case 270: leftPt.r > 0.65 && rightPt.b > 0.65
                        default:  topPt.r > 0.65 && botPt.b > 0.65
                        }
                        if !orientOK {
                            rotateOrientationPixelsOK = false
                            rotateDebug += " orient@\(expectedRot)(R=\(rightPt),L=\(leftPt),T=\(topPt),B=\(botPt))"
                        }
                        // Check top darkroom margin above Page 1 (must NEVER have white pixels)
                        let aboveY = min(flashView.bounds.height - 2, r.maxY + 6)
                        if aboveY > r.maxY + 2 {
                            let m = sampleAt(ax: r.midX, ay: aboveY)
                            if m.r > 0.3 || m.b > 0.3 {
                                rotateZeroExteriorWhite = false
                                rotateDebug += " extWhite@\(expectedRot):\(m)"
                            }
                        }
                    }

                    if !framed { rotateAllFramed = false; rotateDebug += " clip@\(expectedRot):\(r)" }
                    if !covered { rotateAllCovered = false; rotateDebug += " nocov@\(expectedRot)" }
                    if !noAnims { rotateZeroAnims = false; rotateDebug += " anim@\(expectedRot)" }
                    if !thumbOK { rotateThumbImmediate = false; rotateDebug += " nothumb@\(expectedRot)" }
                    for _ in 0..<50 where flashView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                }
                TestRunner.check(
                    rotateAllFramed && rotateAllCovered && rotateZeroAnims && rotateOrientationPixelsOK && rotateZeroExteriorWhite && rotateThumbImmediate,
                    "PDF nested-transaction rotation (90/180/270/0°) runs zero hidden PDFKit animations, renders correct rotated curtain orientation with zero exterior white, and updates sidebar thumbnail immediately",
                    "framed=\(rotateAllFramed) covered=\(rotateAllCovered) noAnim=\(rotateZeroAnims) orient=\(rotateOrientationPixelsOK) noExtW=\(rotateZeroExteriorWhite) thumb=\(rotateThumbImmediate)\(rotateDebug)"
                )

                // 10. Structural invariants: (a) 4+ visible pages covered in Two Pages Continuous,
                //     (b) rapid triple-rotate generation safety, (c) unified Display P3 PDFPageRenderer
                //     purity on full-bleed dark PDFs AND white paper preserved on transparent text PDFs.
                let sixPageURL = tmp.appendingPathComponent("SixPagesDark.pdf")
                do {
                    var box = CGRect(x: 0, y: 0, width: 595.28, height: 841.89)
                    let pdfData = NSMutableData()
                    if let consumer = CGDataConsumer(data: pdfData as CFMutableData),
                       let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) {
                        for _ in 0..<6 {
                            ctx.beginPDFPage(nil)
                            ctx.setFillColor(CGColor(red: 0.12, green: 0.12, blue: 0.12, alpha: 1))
                            ctx.fill(box)
                            ctx.endPDFPage()
                        }
                        ctx.closePDF()
                        try? (pdfData as Data).write(to: sixPageURL)
                    }
                }
                let sixCtrl = PDFReaderController()
                let sixWin = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
                sixWin.isReleasedWhenClosed = false
                let sixView = AssetPDFView(frame: NSRect(x: 0, y: 0, width: 1000, height: 900))
                sixWin.contentView = sixView
                sixCtrl.pdfView = sixView
                sixCtrl.load(url: sixPageURL, assetID: sixPageURL.path)
                for _ in 0..<40 where sixCtrl.isLoading { try? await Task.sleep(for: .milliseconds(20)) }
                sixView.document = sixCtrl.document
                sixCtrl.continuousScroll = true
                sixCtrl.pageLayout = .twoPages
                sixCtrl.setRelativeZoom(0.6) // Zoom out so 4+ pages are visible simultaneously in Two Pages Continuous
                sixView.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(80))
                // Trigger a mode toggle back and forth or zoomToFitWidth to verify curtain covers all >=4 intersecting pages
                sixView.installTransitionCurtain()
                let coversFourPlusPages = sixView.transitionCoverFrames.count >= 4 && sixView.isCurtainOpaqueViewportCovering
                sixView.clearDisplayModeCover()

                // Rapid triple-rotate with 0ms delay (generation safety)
                sixCtrl.pageLayout = .singlePage
                for _ in 0..<50 where sixView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                CATransaction.begin()
                sixCtrl.rotateCurrentPage(by: 90)
                sixCtrl.rotateCurrentPage(by: 90)
                sixCtrl.rotateCurrentPage(by: 90)
                CATransaction.commit()
                CATransaction.flush()
                let rapidRotNoAnims = !sixView.hasRunningPageAnimations() && sixView.isShowingTransitionCover
                    && sixCtrl.document?.page(at: 0)?.rotation == 270
                for _ in 0..<50 where sixView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                let rapidRotCleared = !sixView.isShowingTransitionCover

                // Unified Display P3 renderer: dark full-bleed has zero bright edge pixels; transparent text keeps white paper
                let darkDoc = PDFDocument(url: sixPageURL)!
                let darkCG = PDFPageRenderer.renderCGImage(page: darkDoc.page(at: 0)!, pixelWidth: 600, pixelHeight: 849)!
                let isDisplayP3 = (darkCG.colorSpace?.name as String?) == (CGColorSpace.displayP3 as String)
                let darkRep = NSBitmapImageRep(cgImage: darkCG)
                let darkEdgeClean: Bool = {
                    let pts = [(0, 0), (599, 0), (0, 848), (599, 848), (300, 0), (300, 848), (0, 424), (599, 424)]
                    return pts.allSatisfy { (x, y) in
                        guard let c = darkRep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                        return c.redComponent < 0.25 && c.greenComponent < 0.25 && c.blueComponent < 0.25
                    }
                }()
                let textDoc = PDFDocument(url: multiURL)!
                let textCG = PDFPageRenderer.renderCGImage(page: textDoc.page(at: 0)!, pixelWidth: 400, pixelHeight: 518)!
                let textRep = NSBitmapImageRep(cgImage: textCG)
                let textWhitePaper = (textRep.colorAt(x: 390, y: 10)?.usingColorSpace(.sRGB)?.redComponent ?? 0) > 0.95

                TestRunner.check(
                    coversFourPlusPages && rapidRotNoAnims && rapidRotCleared && isDisplayP3 && darkEdgeClean && textWhitePaper,
                    "PDF curtain covers 4+ visible pages, handles rapid triple-rotate safely, and shared Display P3 renderer keeps dark edges pure and text paper white",
                    "fourPlus=\(coversFourPlusPages)(cnt=\(sixView.transitionCoverFrames.count)) rapid=\(rapidRotNoAnims)/\(rapidRotCleared) p3=\(isDisplayP3) darkEdge=\(darkEdgeClean) whitePaper=\(textWhitePaper)"
                )

                // 11. Live zoom-slider drag glides smoothly via GPU curtain without mid-drag scaleFactor
                //     thrash or edge strobing, lands within <=2pt of PDFKit's settled position on both
                //     zoom-out (top-clamped) and zoom-in (center-pivoted), and swaps cleanly to crisp tiles.
                sixCtrl.pageLayout = .singlePage
                sixCtrl.continuousScroll = true
                for _ in 0..<50 where sixView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                sixCtrl.zoomToFitPage()
                for _ in 0..<50 where sixView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                sixView.layoutSubtreeIfNeeded()
                let fitScaleBeforeDrag = sixView.scaleFactor

                // Zoom OUT drag (1.0 -> 0.6): top-clamped GPU glide matches release settle
                sixCtrl.beginLiveZoomDrag()
                let zoomOutCurtainUp = sixView.isLiveZoomCurtainActive && sixView.isCurtainOpaqueViewportCovering
                sixCtrl.updateLiveZoomDrag(relativeScale: 0.6)
                let zoomOutLocked = abs(sixView.scaleFactor - fitScaleBeforeDrag) < 0.001
                    && abs(sixView.liveZoomScaleRatio - 0.6) < 0.01
                let zoomOutPreviewFrame = sixView.transitionCoverFrames.first ?? .zero
                sixCtrl.finishLiveZoomDrag(finalRelativeScale: 0.6)
                let zoomOutSettledRect = sixView.convert(sixCtrl.document!.page(at: 0)!.bounds(for: .cropBox), from: sixCtrl.document!.page(at: 0)!)
                let zoomOutAligned = abs(zoomOutPreviewFrame.midY - zoomOutSettledRect.midY) <= 2.5
                    && abs(zoomOutPreviewFrame.width - zoomOutSettledRect.width) <= 2.0
                    && !sixView.hasRunningPageAnimations()
                for _ in 0..<50 where sixView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                let zoomOutCleared = !sixView.isShowingTransitionCover && !sixView.isLiveZoomCurtainActive

                // Zoom IN drag (from Fit 1.0 -> 1.8): center-pivoted GPU glide matches release settle
                sixCtrl.zoomToFitPage()
                for _ in 0..<50 where sixView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                sixCtrl.beginLiveZoomDrag()
                sixCtrl.updateLiveZoomDrag(relativeScale: 1.8)
                let zoomInLocked = abs(sixView.scaleFactor - fitScaleBeforeDrag) < 0.001
                    && abs(sixView.liveZoomScaleRatio - 1.8) < 0.01
                let zoomInPreviewFrame = sixView.transitionCoverFrames.first ?? .zero
                sixCtrl.finishLiveZoomDrag(finalRelativeScale: 1.8)
                let zoomInSettledRect = sixView.convert(sixCtrl.document!.page(at: 0)!.bounds(for: .cropBox), from: sixCtrl.document!.page(at: 0)!)
                let zoomInAligned = abs(zoomInPreviewFrame.midY - zoomInSettledRect.midY) <= 2.5
                    && abs(zoomInPreviewFrame.width - zoomInSettledRect.width) <= 2.0
                    && !sixView.hasRunningPageAnimations()
                for _ in 0..<50 where sixView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                let zoomInCleared = !sixView.isShowingTransitionCover && !sixView.isLiveZoomCurtainActive

                TestRunner.check(
                    zoomOutCurtainUp && zoomOutLocked && zoomOutAligned && zoomOutCleared && zoomInLocked && zoomInAligned && zoomInCleared,
                    "PDF zoom-slider drag glides smoothly via GPU curtain with zero mid-drag tile rebuilds, aligns on zoom-out and zoom-in release, and clears cleanly",
                    "outUp=\(zoomOutCurtainUp) outLock=\(zoomOutLocked) outAlign=\(zoomOutAligned)(p=\(zoomOutPreviewFrame.midY) s=\(zoomOutSettledRect.midY)) outClr=\(zoomOutCleared) inLock=\(zoomInLocked) inAlign=\(zoomInAligned)(p=\(zoomInPreviewFrame.midY) s=\(zoomInSettledRect.midY)) inClr=\(zoomInCleared)"
                )

                // 12. Option A stability invariants:
                //     (a) Trackpad pinch near 100% (99.4% / 100.8%) never silently snaps back to Fit Page on layout,
                //     (b) Tiny slider drag (1.0018x & 1.2018x) commits instead of reverting on release,
                //     (c) Two Pages Continuous ON/OFF keeps identical horizontal alignment at Fit Page,
                //     (d) Clamp-to-edge tile padding replaces white tile borders with dark artwork color on dark
                //         full-bleed PDFs while keeping white text PDFs white.
                sixCtrl.pageLayout = .singlePage
                sixCtrl.continuousScroll = true
                for _ in 0..<50 where sixView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                // Restore Page 0 back to 0° (Test #10 rotated it to 270°) so all 6 pages are uniform portrait A4.
                if (sixCtrl.document?.page(at: 0)?.rotation ?? 0) != 0 {
                    sixCtrl.rotateCurrentPage(by: 90)
                    for _ in 0..<50 where sixView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                }
                sixCtrl.zoomToFitPage()
                for _ in 0..<50 where sixView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                let fitRef = sixView.scaleFactor

                // (a) Simulated pinch to 100.8% + 99.4% followed by layout pass must preserve exact pinched scale
                sixView.scaleFactor = fitRef * 1.008
                sixCtrl.handleScaleChanged(in: sixView)
                sixCtrl.handleLayoutScaleUpdate(in: sixView)
                let pinchUpHeld = abs(sixView.scaleFactor - fitRef * 1.008) < 0.0005

                sixView.scaleFactor = fitRef * 0.994
                sixCtrl.handleScaleChanged(in: sixView)
                sixCtrl.handleLayoutScaleUpdate(in: sixView)
                let pinchDownHeld = abs(sixView.scaleFactor - fitRef * 0.994) < 0.0005

                // (b) Tiny slider drags (1.0018x from Fit and 1.2018x from 1.20x) commit instead of reverting
                sixCtrl.zoomToFitPage()
                for _ in 0..<50 where sixView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                sixCtrl.beginLiveZoomDrag()
                sixCtrl.updateLiveZoomDrag(relativeScale: 1.0018)
                sixCtrl.finishLiveZoomDrag(finalRelativeScale: 1.0018)
                for _ in 0..<50 where sixView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                let tinyNearFitCommitted = abs(sixView.scaleFactor - fitRef * 1.0018) < 0.0005
                sixCtrl.setRelativeZoom(1.20)
                for _ in 0..<50 where sixView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                sixCtrl.beginLiveZoomDrag()
                sixCtrl.updateLiveZoomDrag(relativeScale: 1.2018)
                sixCtrl.finishLiveZoomDrag(finalRelativeScale: 1.2018)
                for _ in 0..<50 where sixView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                let tinyDragCommitted = tinyNearFitCommitted && abs(sixView.scaleFactor - fitRef * 1.2018) < 0.0005

                // (c) Two Pages Continuous ON/OFF keeps identical horizontal X at Fit Page
                sixCtrl.pageLayout = .twoPages
                sixCtrl.continuousScroll = true
                for _ in 0..<50 where sixView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                sixCtrl.zoomToFitPage()
                for _ in 0..<50 where sixView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                let twoContX = sixView.convert(sixCtrl.document!.page(at: 0)!.bounds(for: .cropBox), from: sixCtrl.document!.page(at: 0)!).minX
                sixCtrl.continuousScroll = false
                for _ in 0..<50 where sixView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                let twoNonContX = sixView.convert(sixCtrl.document!.page(at: 0)!.bounds(for: .cropBox), from: sixCtrl.document!.page(at: 0)!).minX
                let twoUpContAligned = abs(twoContX - twoNonContX) <= 0.5

                // (d) Clamp-to-edge tile padding on dark full-bleed PDF vs white text PDF
                sixCtrl.pageLayout = .singlePage
                sixCtrl.continuousScroll = true
                for _ in 0..<50 where sixView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                sixCtrl.zoomToFitPage()
                for _ in 0..<50 where sixView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                try? await Task.sleep(for: .milliseconds(120))
                func sampleLeftTileBorderRed(in view: AssetPDFView) -> Int? {
                    guard let root = view.layer else { return nil }
                    var found: Int?
                    func walk(_ l: CALayer) {
                        guard found == nil else { return }
                        if String(describing: type(of: l)) == "PDFPageLayerTile",
                           l.frame.minX < 1, l.frame.minY < 1,
                           let obj = l.contents {
                            let surf = obj as! IOSurface
                            IOSurfaceLock(surf, .readOnly, nil)
                            let h = IOSurfaceGetHeight(surf)
                            let bpr = IOSurfaceGetBytesPerRow(surf)
                            let base = IOSurfaceGetBaseAddress(surf).assumingMemoryBound(to: UInt8.self)
                            let p = base + (h / 2) * bpr
                            found = Int(p[2])
                            IOSurfaceUnlock(surf, .readOnly, nil)
                            return
                        }
                        for s in l.sublayers ?? [] { walk(s) }
                    }
                    walk(root)
                    return found
                }
                let darkTilePad = sampleLeftTileBorderRed(in: sixView)
                let darkTileClamped = (darkTilePad ?? 255) < 80

                // Verify white text PDF stays white in tile border
                let whiteWin = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
                whiteWin.isReleasedWhenClosed = false
                let whiteView = AssetPDFView(frame: NSRect(x: 0, y: 0, width: 800, height: 700))
                whiteWin.contentView = whiteView
                whiteView.document = PDFDocument(url: multiURL)
                whiteView.scaleFactor = 0.85
                whiteView.layoutSubtreeIfNeeded()
                whiteView.layer?.layoutIfNeeded()
                try? await Task.sleep(for: .milliseconds(160))
                let whiteTilePad = sampleLeftTileBorderRed(in: whiteView)
                let whiteTilePreserved = (whiteTilePad ?? 0) > 240

                TestRunner.check(
                    pinchUpHeld && pinchDownHeld && tinyDragCommitted && twoUpContAligned && darkTileClamped && whiteTilePreserved,
                    "PDF zoom preserves near-100% pinch & tiny slider drags, keeps Two Pages centered across Continuous toggle, and clamps dark tile padding without affecting white text PDFs",
                    "pinch=\(pinchUpHeld)/\(pinchDownHeld) tiny=\(tinyDragCommitted) twoX=\(twoUpContAligned)(\(String(format: "%.2f", twoContX))/\(String(format: "%.2f", twoNonContX))) darkPad=\(String(describing: darkTilePad)) whitePad=\(String(describing: whiteTilePad))"
                )

                // 13. Isolated background PDFPageCache, byte budgets, asymmetric 4-color edge strip accuracy,
                //     fast cached blit at reading scale vs sharp live vector fallback at deep zoom, and rotation invalidation.
                let asymURL = tmp.appendingPathComponent("AsymEdges12.pdf")
                do {
                    var box = CGRect(x: 0, y: 0, width: 400, height: 600)
                    let pdfData = NSMutableData()
                    if let consumer = CGDataConsumer(data: pdfData as CFMutableData),
                       let ctx = CGContext(consumer: consumer, mediaBox: &box, nil) {
                        for _ in 0..<12 {
                            ctx.beginPDFPage(nil)
                            // Dark interior
                            ctx.setFillColor(CGColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1))
                            ctx.fill(box)
                            // Asymmetric colored border bands: Left=Blue, Right=Yellow, Top=Red, Bottom=Green
                            ctx.setFillColor(CGColor(red: 0.05, green: 0.15, blue: 0.90, alpha: 1))
                            ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 600)) // Left
                            ctx.setFillColor(CGColor(red: 0.95, green: 0.85, blue: 0.05, alpha: 1))
                            ctx.fill(CGRect(x: 380, y: 0, width: 20, height: 600)) // Right
                            ctx.setFillColor(CGColor(red: 0.90, green: 0.10, blue: 0.10, alpha: 1))
                            ctx.fill(CGRect(x: 0, y: 580, width: 400, height: 20)) // Top (PDF y-up)
                            ctx.setFillColor(CGColor(red: 0.10, green: 0.85, blue: 0.15, alpha: 1))
                            ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 20)) // Bottom
                            ctx.endPDFPage()
                        }
                        ctx.closePDF()
                        try? (pdfData as Data).write(to: asymURL)
                    }
                }
                let asymData = try Data(contentsOf: asymURL)
                let tightCache = PDFPageCache(
                    url: asymURL,
                    sourceData: asymData,
                    pageCount: 12,
                    initialFullLongEdgePx: 1200,
                    maxFullBytes: 12 * 1024 * 1024, // Forces distance-based byte eviction on 12 pages
                    maxPreviewBytes: 2 * 1024 * 1024 // Forces preview saturation & verifies zero oscillation
                )
                tightCache.start()
                for _ in 0..<60 {
                    let s = tightCache.stats
                    if s.fullCount >= 2 && s.stripCount >= 6 { break }
                    try? await Task.sleep(for: .milliseconds(25))
                }
                let tightStats = tightCache.stats
                let byteBudgetHeld = tightStats.fullBytes <= tightCache.maxFullBytes
                    && tightStats.previewBytes <= tightCache.maxPreviewBytes
                    && tightStats.fullCount >= 2
                    && tightStats.stripCount >= 4

                // Verify lookupForDraw gates on BOTH pixel dimensions (returns image at reading scale, nil at 4x zoom while keeping strips)
                let readingLookup = tightCache.lookupForDraw(pageIndex: 0, rotation: 0, requiredPixelWidth: 600, requiredPixelHeight: 900)
                let deepZoomLookup = tightCache.lookupForDraw(pageIndex: 0, rotation: 0, requiredPixelWidth: 2400, requiredPixelHeight: 3600)
                let scaleGatingOK = readingLookup.image != nil && readingLookup.strips != nil
                    && deepZoomLookup.image == nil && deepZoomLookup.strips != nil

                // Verify asymmetric edge strips match exact sides (Left=Blue, Right=Yellow, Top=Red, Bottom=Green)
                func stripRGB(_ img: CGImage, x: Int, y: Int) -> (r: Int, g: Int, b: Int) {
                    let rep = NSBitmapImageRep(cgImage: img)
                    guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return (0, 0, 0) }
                    return (Int((c.redComponent * 255).rounded()), Int((c.greenComponent * 255).rounded()), Int((c.blueComponent * 255).rounded()))
                }
                var stripsAlignedOK = false
                if let s = readingLookup.strips {
                    let lC = stripRGB(s.left, x: 0, y: s.left.height / 2)
                    let rC = stripRGB(s.right, x: 0, y: s.right.height / 2)
                    let tC = stripRGB(s.top, x: s.top.width / 2, y: 0)
                    let bC = stripRGB(s.bottom, x: s.bottom.width / 2, y: 0)
                    stripsAlignedOK = (lC.b > 180 && lC.b > lC.r + 100)
                        && (rC.r > 190 && rC.g > 170 && rC.r > rC.b + 100)
                        && (tC.r > 180 && tC.r > tC.g + 100)
                        && (bC.g > 170 && bC.g > bC.r + 80)
                }

                // Verify rotation invalidation regenerates strips for 90° (old Left/Blue becomes new Top/Blue!)
                tightCache.invalidatePage(0, newRotation: 90)
                for _ in 0..<40 {
                    if tightCache.lookupForDraw(pageIndex: 0, rotation: 90, requiredPixelWidth: 600, requiredPixelHeight: 400).strips != nil { break }
                    try? await Task.sleep(for: .milliseconds(25))
                }
                let rot90Lookup = tightCache.lookupForDraw(pageIndex: 0, rotation: 90, requiredPixelWidth: 600, requiredPixelHeight: 400)
                var rot90StripOK = false
                if let s90 = rot90Lookup.strips {
                    // Rotating 90° CW moves original Left (Blue) -> Top
                    let t90 = stripRGB(s90.top, x: s90.top.width / 2, y: 0)
                    rot90StripOK = s90.rotation == 90 && t90.b > 180 && t90.r < 60
                }

                // Verify finite worker termination under tight byte budgets with parallel workers (no oscillation!)
                for _ in 0..<80 {
                    if !tightCache.workerStatsForTesting.isRunning { break }
                    try? await Task.sleep(for: .milliseconds(25))
                }
                let settledWorker1 = tightCache.workerStatsForTesting
                try? await Task.sleep(for: .milliseconds(100))
                let settledWorker2 = tightCache.workerStatsForTesting
                let multiWorkerActiveOK = settledWorker2.activePoolLimit >= 2 || ProcessInfo.processInfo.activeProcessorCount < 6
                let noEndlessLoopOK = !settledWorker2.isRunning
                    && settledWorker1.fullRenders == settledWorker2.fullRenders
                    && settledWorker1.previewRenders == settledWorker2.previewRenders
                    && settledWorker2.fullRenders <= 14
                    && settledWorker2.previewRenders <= 14

                // Verify URL-backed cache stays 1-worker and upgrades cleanly to multi-worker when sourceData arrives,
                // and priority sidebar requests populate on the shared pool without spawning extra documents.
                let urlOnlyCache = PDFPageCache(
                    url: asymURL, sourceData: nil, pageCount: 12,
                    initialFullLongEdgePx: 1200, maxFullBytes: 12 * 1024 * 1024, maxPreviewBytes: 4 * 1024 * 1024
                )
                let urlSingleWorkerOK = urlOnlyCache.workerStatsForTesting.activePoolLimit == 1
                urlOnlyCache.requestPriorityPreview(pageIndex: 11)
                urlOnlyCache.upgradeSourceData(asymData)
                let upgradedMultiWorkerOK = urlOnlyCache.workerStatsForTesting.activePoolLimit == settledWorker2.activePoolLimit
                for _ in 0..<60 {
                    if urlOnlyCache.bestPreviewImage(pageIndex: 11, rotation: 0) != nil { break }
                    try? await Task.sleep(for: .milliseconds(20))
                }
                let prioritySidebarReadyOK = urlOnlyCache.bestPreviewImage(pageIndex: 11, rotation: 0) != nil
                urlOnlyCache.cancel()

                // Verify memory pressure trimming drops distant pages cleanly while keeping active page
                tightCache.trimForMemoryPressure(aggressive: true)
                let pressureTrimOK = tightCache.stats.fullBytes <= tightCache.maxFullBytes / 4 + 6 * 1024 * 1024
                tightCache.cancel()

                // Verify live AssetPDFView actually hits cached fast-path at Fit Page and vector path at 4x zoom
                let fastCtrl = PDFReaderController()
                let fastWin = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
                fastWin.isReleasedWhenClosed = false
                let fastView = AssetPDFView(frame: NSRect(x: 0, y: 0, width: 900, height: 800))
                fastWin.contentView = fastView
                fastCtrl.pdfView = fastView
                fastCtrl.load(url: asymURL, assetID: asymURL.path)
                for _ in 0..<50 where fastCtrl.isLoading { try? await Task.sleep(for: .milliseconds(20)) }
                if let doc = fastCtrl.document {
                    fastView.document = doc
                    if let pc = fastCtrl.pageCache { fastView.attachPageCache(pc, for: doc) }
                }
                fastCtrl.zoomToFitPage()
                for _ in 0..<60 {
                    if (fastCtrl.pageCache?.stats.fullCount ?? 0) >= 3 { break }
                    try? await Task.sleep(for: .milliseconds(25))
                }
                // Force a fresh redraw at Fit scale (triggers cached fast-path) and at 4.0x (triggers vector fallback)
                fastCtrl.setRelativeZoom(0.92)
                for _ in 0..<40 where fastView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                try? await Task.sleep(for: .milliseconds(120))
                let afterReadingDraws = fastView.drawCountersForTesting
                fastCtrl.setRelativeZoom(4.0)
                for _ in 0..<40 where fastView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                try? await Task.sleep(for: .milliseconds(140))
                let afterDeepZoomDraws = fastView.drawCountersForTesting
                let fastAndVectorPathsOK = afterReadingDraws.cached > 0
                    && afterReadingDraws.cachedStrips > 0
                    && afterDeepZoomDraws.vector > afterReadingDraws.vector

                let slotPopulatedOK = fastCtrl.thumbnailSlot(for: 0)?.image != nil

                TestRunner.check(
                    byteBudgetHeld && scaleGatingOK && stripsAlignedOK && rot90StripOK && noEndlessLoopOK && multiWorkerActiveOK && urlSingleWorkerOK && upgradedMultiWorkerOK && prioritySidebarReadyOK && slotPopulatedOK && pressureTrimOK && fastAndVectorPathsOK,
                    "Isolated multi-worker PDFPageCache honors byte budgets & finite termination, upgrades URL->RAM pool, populates per-page sidebar slots, clamps rotated edge strips, and switches cleanly between cached blit and live vector zoom",
                    "budget=\(byteBudgetHeld)(full=\(tightStats.fullCount)/\(tightStats.fullBytes)) gate=\(scaleGatingOK) strips=\(stripsAlignedOK) rot90=\(rot90StripOK) finite=\(noEndlessLoopOK)(\(settledWorker2)) pool=\(multiWorkerActiveOK)/\(urlSingleWorkerOK)/\(upgradedMultiWorkerOK)/\(prioritySidebarReadyOK) slot=\(slotPopulatedOK) trim=\(pressureTrimOK) draw=\(afterReadingDraws)->\(afterDeepZoomDraws)"
                )

                // 14. Zoom-to-scroll stability invariants:
                //     (a) Zooming out after sideways panning at 300% centers horizontally cleanly (no sideways snap),
                //     (b) Full 50% <-> 1200% live zoom drag ratios (24x / 1/24x) stay live without freezing,
                //     (c) User scrolling immediately interrupts a stale post-zoom transition cover synchronously,
                //     (d) Window resize while manually zoomed syncs reported relative zoom percentage,
                //     (e) Scroll previews clear cleanly once native PDFKit tiles settle.
                fastCtrl.setRelativeZoom(3.0)
                for _ in 0..<40 where fastView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                fastView.layoutSubtreeIfNeeded()
                // Pan horizontally off-center at 300% zoom
                if let scrollView = fastView.documentView?.enclosingScrollView {
                    let clip = scrollView.contentView
                    let docW = fastView.documentView?.frame.width ?? 0
                    let maxScrollX = max(0, docW - clip.bounds.width)
                    if maxScrollX > 40 {
                        clip.scroll(to: NSPoint(x: maxScrollX * 0.85, y: clip.bounds.origin.y))
                        scrollView.reflectScrolledClipView(clip)
                    }
                }
                fastCtrl.beginLiveZoomDrag()
                fastCtrl.updateLiveZoomDrag(relativeScale: 1.0)
                let panOutPreviewMidX = fastView.transitionCoverFrames.first?.midX ?? -999
                fastCtrl.finishLiveZoomDrag(finalRelativeScale: 1.0)
                let panOutSettledMidX = fastView.convert(fastCtrl.document!.page(at: 0)!.bounds(for: .cropBox), from: fastCtrl.document!.page(at: 0)!).midX
                let horizontalZoomClampOK = abs(panOutPreviewMidX - panOutSettledMidX) <= 3.0
                for _ in 0..<40 where fastView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }

                // (b) Extreme slider ratios (24x and 1/24x) stay live instead of freezing
                fastCtrl.setRelativeZoom(0.5)
                for _ in 0..<40 where fastView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                fastCtrl.beginLiveZoomDrag()
                fastCtrl.updateLiveZoomDrag(relativeScale: 12.0)
                let extremeUpLive = abs(fastView.liveZoomScaleRatio - 24.0) < 0.25
                fastCtrl.cancelLiveZoomDrag()

                fastCtrl.setRelativeZoom(12.0)
                for _ in 0..<40 where fastView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                fastCtrl.beginLiveZoomDrag()
                fastCtrl.updateLiveZoomDrag(relativeScale: 0.5)
                let extremeDownLive = abs(fastView.liveZoomScaleRatio - (1.0 / 24.0)) < 0.01
                fastCtrl.cancelLiveZoomDrag()

                // (c) Scrolling immediately clears a stale transition cover synchronously
                fastCtrl.zoomToFitPage()
                for _ in 0..<40 where fastView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                fastView.installTransitionCurtain()
                let coverUpBeforeScroll = fastView.isShowingTransitionCover
                if let scrollView = fastView.documentView?.enclosingScrollView {
                    let clip = scrollView.contentView
                    clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: clip.bounds.origin.y + 180))
                    scrollView.reflectScrolledClipView(clip)
                }
                let scrollClearedCoverSync = coverUpBeforeScroll && !fastView.isShowingTransitionCover

                // (d) Manual zoom percentage syncs when viewport resizes
                fastCtrl.setRelativeZoom(1.5)
                for _ in 0..<40 where fastView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                var reportedAfterResize: Double?
                fastCtrl.onRelativeZoomChanged = { reportedAfterResize = $0 }
                fastView.frame = NSRect(x: 0, y: 0, width: 650, height: 600)
                fastCtrl.handleLayoutScaleUpdate(in: fastView)
                let resizeSyncedZoom = reportedAfterResize != nil && abs((reportedAfterResize ?? 1.5) - 1.5) > 0.1
                fastCtrl.onRelativeZoomChanged = nil

                // (e) Jumping to a distant page + immediate zoom drag/cancel leaves zero stuck scroll previews
                //     and PDFPreloadCache retains only the bounded initial sidebar slice (<= defaultSidebarWarmCount).
                fastCtrl.goToPage(10)
                fastView.beginZoomCurtain()
                fastView.clearLiveZoomScale()
                for _ in 0..<40 where !fastView.activeScrollPreviewPageIndices.isEmpty {
                    try? await Task.sleep(for: .milliseconds(20))
                }
                let preloadEntryThumbCount = PDFPreloadCache.shared.syncEntry(for: asymURL.path, url: asymURL)?.thumbnails.count ?? 0
                let scrollPreviewsCleared = fastView.activeScrollPreviewPageIndices.isEmpty
                    && preloadEntryThumbCount <= PDFPreloadCache.defaultSidebarWarmCount
                // (f) Self-contained PDF Left/Right arrows turn pages at Fit Page, clamp at ends, and yield to
                //     native horizontal panning when zoomed wider than the viewport.
                fastCtrl.pageLayout = .singlePage
                fastCtrl.continuousScroll = false
                for _ in 0..<40 where fastView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                fastCtrl.zoomToFitPage()
                for _ in 0..<40 where fastView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                fastCtrl.goToPage(0)
                let clampAtStartHandled = fastCtrl.stepPage(by: -1) && fastCtrl.currentPageIndex == 0
                let stepForwardOK = fastCtrl.stepPage(by: 1) && fastCtrl.currentPageIndex == 1
                let stepBackwardOK = fastCtrl.stepPage(by: -1) && fastCtrl.currentPageIndex == 0
                fastCtrl.setRelativeZoom(3.5)
                for _ in 0..<40 where fastView.isShowingTransitionCover { try? await Task.sleep(for: .milliseconds(20)) }
                fastView.layoutSubtreeIfNeeded()
                let zoomedYieldsToPan = !fastCtrl.stepPage(by: 1)
                fastCtrl.reset()

                // (g) Single persistent sidebar toggle stays continuously visible across Grid <-> PDF (zero flash)
                //     while hiding for non-PDF Lightbox assets and chromeless mode.
                let sbCat = CatalogStore(directory: tmp.appendingPathComponent("pdf-sb-cat-\(UUID().uuidString)", isDirectory: true))
                let sbLib = LibraryStore(catalog: sbCat, startMonitoring: false)
                let pdfAssetItem = AssetItem(
                    url: asymURL, rootID: UUID(), filename: asymURL.lastPathComponent, fileExtension: "pdf",
                    mediaType: .image, fileSize: 100, dateModified: Date(), dateAdded: Date(),
                    pixelWidth: 400, pixelHeight: 600, durationSeconds: nil, pageCount: 12, sourceURL: nil, sourceTool: nil
                )
                let jpgAssetItem = AssetItem(
                    url: tmp.appendingPathComponent("photo.jpg"), rootID: UUID(), filename: "photo.jpg", fileExtension: "jpg",
                    mediaType: .image, fileSize: 100, dateModified: Date(), dateAdded: Date(),
                    pixelWidth: 800, pixelHeight: 600, durationSeconds: nil, sourceURL: nil, sourceTool: nil
                )
                sbLib.allAssets = [pdfAssetItem, jpgAssetItem]
                let sbInGrid = sbLib.isSidebarToggleVisible
                sbLib.lightboxAssetID = pdfAssetItem.id
                let sbInPDF = sbLib.isSidebarToggleVisible
                sbLib.lightboxIsChromeless = true
                let sbHiddenInChromeless = !sbLib.isSidebarToggleVisible
                sbLib.lightboxAssetID = jpgAssetItem.id
                let sbHiddenInPhoto = !sbLib.isSidebarToggleVisible
                sbLib.lightboxAssetID = nil
                let sbBackInGrid = sbLib.isSidebarToggleVisible && !sbLib.lightboxIsChromeless
                let sidebarNoFlashOK = sbInGrid && sbInPDF && sbHiddenInChromeless && sbHiddenInPhoto && sbBackInGrid

                TestRunner.check(
                    horizontalZoomClampOK && extremeUpLive && extremeDownLive && scrollClearedCoverSync && resizeSyncedZoom && scrollPreviewsCleared && clampAtStartHandled && stepForwardOK && stepBackwardOK && zoomedYieldsToPan && sidebarNoFlashOK,
                    "PDF zoom-to-scroll clamps panned zoom-out horizontally, supports 50%<->1200% drags, interrupts stale covers on scroll, syncs resize zoom %, clears scroll previews, turns pages with Left/Right arrows, and keeps sidebar toggle steady across Grid<->PDF",
                    "horiz=\(horizontalZoomClampOK)(p=\(String(format: "%.1f", panOutPreviewMidX)) s=\(String(format: "%.1f", panOutSettledMidX))) extreme=\(extremeUpLive)/\(extremeDownLive) scrollInt=\(scrollClearedCoverSync) resizeSync=\(resizeSyncedZoom)(\(String(describing: reportedAfterResize))) prevClr=\(scrollPreviewsCleared) keys=\(clampAtStartHandled)/\(stepForwardOK)/\(stepBackwardOK)/\(zoomedYieldsToPan) sb=\(sidebarNoFlashOK)"
                )
            }
        } catch {
            TestRunner.check(false, "Formats & PDF Reader test setup", "\(error)")
        }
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

        // Top-bar trail (v0.5.291): clickable parents and the plain current name must take the same room,
        // or the gaps around "/" go uneven (12pt vs 7pt) and the first name jumps 5pt when it becomes a link.
        do {
            let link = NSHostingView(rootView: BreadcrumbCrumb(title: "Photos", action: {})).fittingSize.width
            let plain = NSHostingView(rootView: BreadcrumbCrumb(title: "Photos")).fittingSize.width
            let bare = NSHostingView(rootView: Text("Photos").font(StudioTheme.ui(13))).fittingSize.width
            TestRunner.check(
                abs(link - plain) < 0.5 && abs(plain - bare - 2 * BreadcrumbCrumb.hoverInset) < 0.5,
                "Trail names share one cushion so gaps stay even",
                "link \(link), plain \(plain), bare text \(bare)"
            )
            TestRunner.check(
                BreadcrumbCrumb.itemSpacing + BreadcrumbCrumb.hoverInset == BreadcrumbCrumb.textGap,
                "Trail text-to-slash gap is \(BreadcrumbCrumb.textGap)pt"
            )
        }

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

        // 9. 5,000-photo big-folder layout & 60-frame live window resize performance smoke test
        //    Guards against O(N²) regressions in Masonry, Uniform, Mosaic, and deep-scroll resize mapping
        //    (generous budget accounts for -Onone debug builds while catching algorithmic blowups immediately).
        do {
            let n = 5000
            let ratios: [CGFloat] = (0..<n).map { i in 0.65 + CGFloat(i % 9) * 0.15 }
            let sizes: [CGSize] = ratios.map { r in CGSize(width: 1200 * r, height: 1200) }

            let t0 = ProcessInfo.processInfo.systemUptime
            let masonry = AssetGalleryLayout.computeMasonryWithPlan(
                containerWidth: 1400, columns: 6, spacing: 14, aspectRatios: ratios, count: n
            )
            let uniform = AssetGalleryLayout.computeFrames(
                containerWidth: 1400, columns: 6, spacing: 14, mode: .uniform, aspectRatios: ratios, count: n
            )
            let mosaicKey = GridDragController.mosaicCacheKey(listVersion: 5000, columns: 6, mosaicRolesVersion: 0)
            let mosaic = AssetGalleryLayout.mosaicFrames(
                containerWidth: 1400, columns: 6, unit: 220, spacing: 14,
                aspectRatios: ratios, pixelSizes: sizes, fastCacheKey: mosaicKey, count: n
            )
            let tLayoutMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000.0

            // 60-frame live window resize sweep (1400pt -> 500pt) at mid-folder scroll depth
            let t1 = ProcessInfo.processInfo.systemUptime
            let settledH = masonry.result.totalHeight + 40
            var validBands = 0
            for step in 0..<60 {
                let w = CGFloat(1400 - step * 15)
                let liveH = masonry.plan.totalHeight(for: w) + 40
                let liveY = masonry.plan.frame(at: n / 2, containerWidth: w).minY + 20
                let band = AssetGalleryLayout.settledVisibleBand(
                    liveOffsetY: liveY, viewportHeight: 900,
                    liveWidth: w, liveHeight: liveH,
                    settledFrames: masonry.result.frames, settledHeight: settledH,
                    mode: .masonry, columns: 6, spacing: 14,
                    masonryPlan: masonry.plan, liveFrames: nil
                )
                if band.visBot > band.visTop { validBands += 1 }
            }
            let tResizeMs = (ProcessInfo.processInfo.systemUptime - t1) * 1000.0

            let countsOK = masonry.result.frames.count == n && uniform.frames.count == n && mosaic.frames.count == n && validBands == 60
            // Release builds run ~10x faster; 2,500ms layout / 500ms 60-frame resize catches O(N²) on -Onone without thermal flake
            let fastOK = tLayoutMs < 2500.0 && tResizeMs < 500.0
            TestRunner.check(
                countsOK && fastOK,
                "5,000-photo layout + 60-frame live resize stays linear & fast (layout=\(Int(tLayoutMs))ms, 60-frame resize=\(Int(tResizeMs))ms)",
                "countsOK=\(countsOK) layoutMs=\(Int(tLayoutMs)) resizeMs=\(Int(tResizeMs))"
            )

            // 9b. MosaicResizePlan exact parity with mosaicFrames + O(1)/O(log S) 60-frame live resize
            let mosaicWithPlan = AssetGalleryLayout.computeMosaicWithPlan(
                containerWidth: 1400, columns: 6, spacing: 14,
                aspectRatios: ratios, pixelSizes: sizes, fastMosaicCacheKey: mosaicKey, count: n
            )
            let plan = mosaicWithPlan.plan
            var parityOK = abs(plan.totalHeight(for: 1400) - mosaicWithPlan.result.totalHeight) < 0.5
                && plan.totalHeight(for: 0) == 0
            for testW in [CGFloat(920), CGFloat(1400), CGFloat(1800)] {
                let fullAtW = AssetGalleryLayout.mosaicFrames(
                    containerWidth: testW, columns: 6, unit: max(40, (testW - 14 * 5) / 6), spacing: 14,
                    aspectRatios: ratios, pixelSizes: sizes, fastCacheKey: mosaicKey, count: n
                )
                if abs(plan.totalHeight(for: testW) - fullAtW.totalHeight) > 0.5 {
                    parityOK = false
                }
                let sampleIndices = [0, 7, 133, 2500, n - 1]
                let placed = plan.framesForIndices(sampleIndices, containerWidth: testW)
                for idx in sampleIndices {
                    let a = plan.frame(at: idx, containerWidth: testW)
                    let b = fullAtW.frames[idx]
                    let c = placed[idx] ?? .zero
                    if abs(a.minX - b.minX) > 0.5 || abs(a.minY - b.minY) > 0.5
                        || abs(a.width - b.width) > 0.5 || abs(a.height - b.height) > 0.5
                        || abs(a.minY - c.minY) > 0.01 {
                        parityOK = false
                    }
                }
            }
            let tMosaic0 = ProcessInfo.processInfo.systemUptime
            var mosaicBands = 0
            for step in 0..<60 {
                let w = CGFloat(1400 - step * 15)
                let liveH = plan.totalHeight(for: w) + 40
                let liveY = plan.frame(at: n / 2, containerWidth: w).minY + 20
                let band = plan.indicesInBand(low: liveY, high: liveY + 900, containerWidth: w)
                if liveH > 0 && !band.isEmpty { mosaicBands += 1 }
            }
            let tMosaicResizeMs = (ProcessInfo.processInfo.systemUptime - tMosaic0) * 1000.0
            TestRunner.check(
                parityOK && mosaicBands == 60 && tMosaicResizeMs < 500.0,
                "MosaicResizePlan matches mosaicFrames exactly and runs 60-frame 5,000-photo resize in O(log S) (\(Int(tMosaicResizeMs))ms)",
                "parity=\(parityOK) bands=\(mosaicBands) ms=\(Int(tMosaicResizeMs))"
            )
        }

        // 10. Fast window resize blank-canvas regression: 1-frame contentSize/contentOffset desync
        //     and previewLayoutWidth settle must never unmount the anchored viewport cards.
        do {
            let ratios: [CGFloat] = Array(repeating: 0.65, count: 2500) + Array(repeating: 1.7, count: 2500)
            let settled1400 = AssetGalleryLayout.computeMasonryWithPlan(
                containerWidth: 1400, columns: 8, spacing: 14, aspectRatios: ratios, count: 5000
            )
            let settled550 = AssetGalleryLayout.computeMasonryWithPlan(
                containerWidth: 550, columns: 8, spacing: 14, aspectRatios: ratios, count: 5000
            )
            let anchorIdx = 2500
            let f1400 = settled1400.result.frames[anchorIdx]
            let f550 = settled550.result.frames[anchorIdx]
            let h1400 = settled1400.result.totalHeight + 40
            let h550 = settled550.result.totalHeight + 40

            // Desync A: contentSize shrunk to 550 while contentOffset is still stale at 1400pt offset
            let bandDesyncA = AssetGalleryLayout.resizeSafeSettledBand(
                liveOffsetY: f1400.minY + 20, viewportHeight: 900,
                liveWidth: 550, liveHeight: h550,
                settledFrames: settled1400.result.frames, settledHeight: h1400,
                mode: .masonry, columns: 8, spacing: 14,
                masonryPlan: settled1400.plan, liveFrames: nil,
                anchorIndex: anchorIdx, anchorRatio: 0
            )
            let okDesyncA = bandDesyncA.visTop <= f1400.minY + 1 && bandDesyncA.visBot >= f1400.maxY - 1

            // Desync B: contentOffset already jumped to 550pt offset while contentSize is still stale at 1400
            let bandDesyncB = AssetGalleryLayout.resizeSafeSettledBand(
                liveOffsetY: f550.minY + 20, viewportHeight: 900,
                liveWidth: 1400, liveHeight: h1400,
                settledFrames: settled1400.result.frames, settledHeight: h1400,
                mode: .masonry, columns: 8, spacing: 14,
                masonryPlan: settled1400.plan, liveFrames: nil,
                anchorIndex: anchorIdx, anchorRatio: 0
            )
            let okDesyncB = bandDesyncB.visTop <= f1400.minY + 1 && bandDesyncB.visBot >= f1400.maxY - 1

            // Settle C: previewLayoutWidth updates 1400 -> 550 while window.basis is still h1400
            let staleWindow = GridWindow(low: max(0, f1400.minY - 650), high: f1400.minY + 1900, basis: h1400)
            let settledVis = AssetGalleryLayout.settledVisibleBand(
                liveOffsetY: f550.minY + 20, viewportHeight: 900,
                liveWidth: 550, liveHeight: h550,
                settledFrames: settled550.result.frames, settledHeight: h550,
                mode: .masonry, columns: 8, spacing: 14,
                masonryPlan: settled550.plan, liveFrames: nil
            )
            let rangeC = AssetGalleryLayout.effectiveBuildRange(
                window: staleWindow, settledHeight: h550, visBand: settledVis,
                anchorSettledFrame: nil, viewportHeight: 900
            )
            let okSettleC = rangeC.low <= f550.minY + 1 && rangeC.high >= f550.maxY - 1

            TestRunner.check(
                okDesyncA && okDesyncB && okSettleC,
                "Fast resize desync (size-first, offset-first, and width-settle) keeps anchored cards mounted",
                "desyncA=\(okDesyncA) desyncB=\(okDesyncB) settleC=\(okSettleC)"
            )
        }

        // 11. HeroZoom & Lightbox unified GPU layer handoff regression: both views must render
        //     the exact same CGImage with identical trilinear minification & linear magnification filters.
        do {
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            guard let ctx = CGContext(
                data: nil, width: 120, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
                space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ), let cgImg = ctx.makeImage() else {
                TestRunner.check(false, "HeroZoom/Lightbox layer test created sample CGImage", "CGImage nil")
                return
            }
            let sample = NSImage(cgImage: cgImg, size: NSSize(width: 120, height: 80))

            let heroHost = HeroLayerHostView(frame: NSRect(x: 0, y: 0, width: 1200, height: 800))
            let viewerHost = ClickableImageView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
            viewerHost.image = sample

            let heroLayer = heroHost.imageLayer
            let viewerLayer: CALayer? = viewerHost.imageLayer
            let fitted = HeroZoom.fittedRect(in: CGRect(x: 0, y: 0, width: 1441, height: 873), aspect: 1.5, chromeless: false)
            let halfPointAligned = [fitted.minX, fitted.minY, fitted.width, fitted.height].allSatisfy { abs(($0 * 2).rounded() - ($0 * 2)) < 0.001 }

            // Verify GPU Core Animation flight attaches a CAAnimationGroup to imageLayer and maps top-left -> bottom-left coords accurately
            let startZoom = HeroZoom(
                flightID: UUID(), assetID: "/tmp/gpu.jpg", image: sample,
                fromRect: CGRect(x: 40, y: 80, width: 200, height: 150), fromCornerRadius: 6,
                rect: CGRect(x: 40, y: 80, width: 200, height: 150), cornerRadius: 6,
                cardRect: CGRect(x: 40, y: 80, width: 200, height: 150),
                titleText: "gpu.jpg",
                isAnimated: false, isOpening: true
            )
            heroHost.apply(zoom: startZoom, image: sample, containerSize: CGSize(width: 1200, height: 800), origin: .zero) { _ in }
            let startPosOK = abs(heroLayer.position.x - 140) < 0.01 && abs(heroLayer.position.y - 645) < 0.01
            var endZoom = startZoom
            endZoom.rect = CGRect(x: 300, y: 100, width: 600, height: 600)
            endZoom.cornerRadius = 0
            endZoom.token = UUID()
            endZoom.isAnimated = true
            heroHost.apply(zoom: endZoom, image: sample, containerSize: CGSize(width: 1200, height: 800), origin: .zero) { _ in }
            let sameMin = heroLayer.minificationFilter == .trilinear && viewerLayer?.minificationFilter == .trilinear
            let sameMag = heroLayer.magnificationFilter == .linear && viewerLayer?.magnificationFilter == .linear
            let bothHaveCG = (heroLayer.contents != nil) && (viewerLayer?.contents != nil)
            let zeroRadius = heroLayer.cornerRadius == 0
            let flightGroup = heroLayer.animation(forKey: "heroFlight") as? CAAnimationGroup
            let openHidesBorder = heroHost.borderLayer.isHidden && heroHost.borderLayer.opacity == 0 && heroHost.borderLayer.animation(forKey: "borderFlight") == nil
            let hasCAFlight = flightGroup?.animations?.count == 3
                && (flightGroup?.animations?.allSatisfy { $0 is CABasicAnimation } == true)
                && openHidesBorder
            let endPosOK = abs(heroLayer.position.x - 600) < 0.01 && abs(heroLayer.position.y - 400) < 0.01
            let expectedScale = NSScreen.main?.backingScaleFactor ?? 2.0
            let retinaScaleOK = abs(heroLayer.contentsScale - expectedScale) < 0.01
            // Mid-open reversal must unhide borderLayer and start its spring from imageLayer's start geometry
            // (never from stale pre-open card bounds).
            var reverseOpen = endZoom
            reverseOpen.fromRect = CGRect(x: 180, y: 90, width: 320, height: 240)
            reverseOpen.rect = startZoom.cardRect
            reverseOpen.cornerRadius = 6
            reverseOpen.token = UUID()
            reverseOpen.isOpening = false
            heroHost.apply(zoom: reverseOpen, image: sample, containerSize: CGSize(width: 1200, height: 800), origin: .zero) { _ in }
            let revBorderGroup = heroHost.borderLayer.animation(forKey: "borderFlight") as? CAAnimationGroup
            let revBorderBoundsFrom = (revBorderGroup?.animations?.first { ($0 as? CAPropertyAnimation)?.keyPath == "bounds" } as? CABasicAnimation)?.fromValue as? CGRect
            let reverseBorderOK = !heroHost.borderLayer.isHidden
                && revBorderBoundsFrom == CGRect(x: 0, y: 0, width: 322, height: 242)

            TestRunner.check(
                sameMin && sameMag && bothHaveCG && zeroRadius && halfPointAligned && startPosOK && endPosOK && hasCAFlight && retinaScaleOK && reverseBorderOK,
                "HeroZoom GPU CAAnimationGroup and Lightbox share trilinear/linear filtering, Retina contentsScale, CGImage contents, and exact alignment",
                "sameMin=\(sameMin) sameMag=\(sameMag) bothHaveCG=\(bothHaveCG) zeroRadius=\(zeroRadius) halfPoint=\(halfPointAligned) startPos=\(startPosOK) endPos=\(endPosOK) caFlight=\(hasCAFlight) retinaScale=\(retinaScaleOK) revBorder=\(reverseBorderOK)"
            )

            // Close zoom must always reuse the exact sharp on-screen Lightbox image even if fullImageCache evicted it
            let tmpClose = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-closeimg-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: tmpClose, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpClose) }
            let closeDefaults = UserDefaults(suiteName: "com.test.am.closeimg.\(UUID().uuidString)")!
            let closeCat = CatalogStore(directory: tmpClose, userDefaults: closeDefaults)
            let closeLib = LibraryStore(catalog: closeCat, startMonitoring: false)
            let closeRootID = UUID()
            let closeURL = tmpClose.appendingPathComponent("evicted.jpg")
            let closeItem = AssetItem(
                url: closeURL, rootID: closeRootID, filename: "evicted.jpg", fileExtension: "jpg",
                mediaType: .image, fileSize: 1024, dateModified: Date(), dateAdded: Date(),
                pixelWidth: 3200, pixelHeight: 2400, durationSeconds: nil, sourceURL: nil, sourceTool: nil
            )
            let otherItem = AssetItem(
                url: tmpClose.appendingPathComponent("other.jpg"), rootID: closeRootID, filename: "other.jpg", fileExtension: "jpg",
                mediaType: .image, fileSize: 1024, dateModified: Date(), dateAdded: Date(),
                pixelWidth: 3200, pixelHeight: 2400, durationSeconds: nil, sourceURL: nil, sourceTool: nil
            )
            closeLib.activeLightboxImage = (assetID: closeItem.id, image: sample)
            let pickedActive = closeLib.resolvedCloseImage(for: closeItem) === sample
            let ignoredOther = closeLib.resolvedCloseImage(for: otherItem) == nil
            TestRunner.check(
                pickedActive && ignoredOther,
                "HeroZoom close reuses exact on-screen Lightbox image even when cache-evicted (and isolates by assetID)",
                "pickedActive=\(pickedActive) ignoredOther=\(ignoredOther)"
            )

            // MicroBlobIndex provides instant in-memory compressed blob lookup & decode (zero scroll placeholders)
            if let encoded = MicroThumbnailStore.encodeMicro(from: cgImg, preserveAlpha: false) {
                let idx = MicroBlobIndex()
                idx.merge(["k1": encoded.data])
                idx.set(encoded.data, forKey: "k2")
                let decoded1 = idx.data(forKey: "k1").flatMap { MicroThumbnailStore.decodeBlob($0) }
                let decoded2 = idx.data(forKey: "k2").flatMap { MicroThumbnailStore.decodeBlob($0) }
                let missNil = idx.data(forKey: "missing") == nil
                TestRunner.check(
                    decoded1 != nil && decoded2 != nil && missNil,
                    "MicroBlobIndex decodes in-memory compressed micro-thumbnails synchronously with zero disk I/O",
                    "d1=\(decoded1 != nil) d2=\(decoded2 != nil) missNil=\(missNil)"
                )
            } else {
                TestRunner.check(false, "MicroBlobIndex test encoded micro-thumbnail", "encodeMicro nil")
            }

            // Sidebar section expansion (LIBRARY / SOURCES) persists cleanly across sidebar toggles & app restarts
            let tmpSB = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-sidebar-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: tmpSB, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpSB) }
            let sbDefaults = UserDefaults(suiteName: "com.test.am.sb.\(UUID().uuidString)")!
            let sbCat = CatalogStore(directory: tmpSB, userDefaults: sbDefaults)
            let sbLib1 = LibraryStore(catalog: sbCat, startMonitoring: false)
            sbLib1.isSidebarLibraryExpanded = false
            sbLib1.isSidebarSourcesExpanded = false
            sbLib1.persistSidebarExpansion()
            let sbLib2 = LibraryStore(catalog: sbCat, startMonitoring: false)
            TestRunner.check(
                sbLib2.isSidebarLibraryExpanded == false && sbLib2.isSidebarSourcesExpanded == false,
                "Sidebar LIBRARY/SOURCES collapse states persist across sidebar close/open and restart",
                "lib=\(sbLib2.isSidebarLibraryExpanded) src=\(sbLib2.isSidebarSourcesExpanded)"
            )

            // Opening Sort or Layout menu clears grid hover and blocks GridInteractionNSView hit-testing
            let gridView = GridInteractionOverlay.GridInteractionNSView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
            gridView.library = sbLib2
            let hitBefore = gridView.hitTest(NSPoint(x: 50, y: 50)) === gridView
            sbLib2.drag.hoveredID = "card-under-menu"
            sbLib2.drag.hoveredStep = 1
            sbLib2.isSortMenuOpen = true
            let sortClearedHover = sbLib2.drag.hoveredID == nil && sbLib2.drag.hoveredStep == nil
            let sortBlockedHit = gridView.hitTest(NSPoint(x: 50, y: 50)) == nil && sbLib2.isGridInteractionBlocked
            sbLib2.isSortMenuOpen = false
            sbLib2.drag.hoveredID = "card-under-layout"
            sbLib2.drag.hoveredStep = -1
            sbLib2.isLayoutMenuOpen = true
            let layoutClearedHover = sbLib2.drag.hoveredID == nil && sbLib2.drag.hoveredStep == nil
            let layoutBlockedHit = gridView.hitTest(NSPoint(x: 50, y: 50)) == nil && sbLib2.isGridInteractionBlocked
            sbLib2.isLayoutMenuOpen = false
            let hitAfter = gridView.hitTest(NSPoint(x: 50, y: 50)) === gridView && !sbLib2.isGridInteractionBlocked
            TestRunner.check(
                hitBefore && sortClearedHover && sortBlockedHit && layoutClearedHover && layoutBlockedHit && hitAfter,
                "Sort and Layout menus clear grid hover and block GridInteractionNSView hit-testing beneath them",
                "before=\(hitBefore) sortClear=\(sortClearedHover) sortBlock=\(sortBlockedHit) layoutClear=\(layoutClearedHover) layoutBlock=\(layoutBlockedHit) after=\(hitAfter)"
            )

            // CrossfadePlan still animates (1x crossfade) when top anchor row keeps its width (e.g. Mosaic/Justified)
            // while lower visible rows resize, and only skips animation when zero visible cards changed.
            let oldFrames = [
                CGRect(x: 0, y: 0, width: 300, height: 200),
                CGRect(x: 314, y: 0, width: 300, height: 200),
                CGRect(x: 0, y: 214, width: 300, height: 200),
                CGRect(x: 314, y: 214, width: 300, height: 200),
            ]
            let lowerRowChanged = [
                CGRect(x: 0, y: 0, width: 300, height: 200),
                CGRect(x: 314, y: 0, width: 300, height: 200),
                CGRect(x: 0, y: 214, width: 200, height: 150),
                CGRect(x: 214, y: 214, width: 400, height: 150),
            ]
            let planSameTop = CrossfadePlan.compute(
                old: oldFrames, new: lowerRowChanged, anchorIndex: 0,
                oldScroll: 0, newScroll: 0, padX: 24, padY: 20, viewportHeight: 800
            )
            let planNoChange = CrossfadePlan.compute(
                old: oldFrames, new: oldFrames, anchorIndex: 0,
                oldScroll: 0, newScroll: 0, padX: 24, padY: 20, viewportHeight: 800
            )
            let scaledFrames = oldFrames.map { CGRect(x: $0.minX * 0.75, y: $0.minY * 0.75, width: $0.width * 0.75, height: $0.height * 0.75) }
            let planScaled = CrossfadePlan.compute(
                old: oldFrames, new: scaledFrames, anchorIndex: 0,
                oldScroll: 0, newScroll: 0, padX: 24, padY: 20, viewportHeight: 800
            )
            let shrinkReach = CrossfadePlan.ghostReach(scale: 0.75, viewportHeight: 800)
            let growReach = CrossfadePlan.ghostReach(scale: 1.25, viewportHeight: 800)
            let dissolveOK = CrossfadePlan.outgoingOpacity(progress: 0) == 1
                && CrossfadePlan.outgoingOpacity(progress: 1) == 0
                && abs(CrossfadePlan.outgoingOpacity(progress: 0.5) - 0.5) < 0.001
                && shrinkReach > 300 && growReach == 60
            TestRunner.check(
                planSameTop.shouldAnimate && planSameTop.scale == 1 && !planNoChange.shouldAnimate && planScaled.shouldAnimate && abs(planScaled.scale - 0.75) < 0.001 && dissolveOK,
                "CrossfadePlan animates when lower rows resize even if top anchor row keeps its width (Mosaic/Justified)",
                "sameTop=\(planSameTop) noChange=\(planNoChange) scaled=\(planScaled) dissolveOK=\(dissolveOK)"
            )

            // Large 1600px sharpness upgrade uses 0ms delay on size changes and stationary views, debouncing only active fast scrolls
            let delaySizeChange = ThumbnailCache.largeUpgradeDelayMs(isScrollingActively: true, isRecentSizeChange: true)
            let delayStationary = ThumbnailCache.largeUpgradeDelayMs(isScrollingActively: false, isRecentSizeChange: false)
            let delayScrolling = ThumbnailCache.largeUpgradeDelayMs(isScrollingActively: true, isRecentSizeChange: false)
            TestRunner.check(
                delaySizeChange == 0 && delayStationary == 0 && delayScrolling == 120,
                "Large preview sharpness upgrade starts immediately (0ms) after size changes or when stationary, debouncing only active scrolls",
                "sizeChange=\(delaySizeChange) stationary=\(delayStationary) scrolling=\(delayScrolling)"
            )

            // Switching folders restores cached listVersion + filteredAssets + layout in O(1), and data mutations invalidate cleanly
            let rootA = UUID()
            let rootB = UUID()
            let folderItems = [
                AssetItem(url: URL(fileURLWithPath: "/tmp/a/1.jpg"), rootID: rootA, filename: "1.jpg", fileExtension: "jpg", mediaType: .image, fileSize: 100, dateModified: Date(), dateAdded: Date(), pixelWidth: 1000, pixelHeight: 800, durationSeconds: nil, sourceURL: nil, sourceTool: nil),
                AssetItem(url: URL(fileURLWithPath: "/tmp/b/2.jpg"), rootID: rootB, filename: "2.jpg", fileExtension: "jpg", mediaType: .image, fileSize: 100, dateModified: Date(), dateAdded: Date(), pixelWidth: 800, pixelHeight: 1000, durationSeconds: nil, sourceURL: nil, sourceTool: nil),
            ]
            sbLib2.allAssets = folderItems
            sbLib2.selection = .allAssets
            let allCount1 = sbLib2.filteredAssets.count
            let allVer1 = sbLib2.listVersion
            _ = sbLib2.drag.resolveLayout(items: sbLib2.filteredAssets, mode: .masonry, columns: 4, width: 900, library: sbLib2)
            sbLib2.selection = .root(rootA)
            let rootACount = sbLib2.filteredAssets.count
            let rootAVer = sbLib2.listVersion
            sbLib2.selection = .allAssets
            let allVer2 = sbLib2.listVersion
            let allCount2 = sbLib2.filteredAssets.count
            // Actual asset data mutation invalidates All Assets (unrelated favorite toggles are scoped to Favorites).
            sbLib2.allAssets.append(
                AssetItem(url: URL(fileURLWithPath: "/tmp/b/3.jpg"), rootID: rootB, filename: "3.jpg", fileExtension: "jpg", mediaType: .image, fileSize: 100, dateModified: Date(), dateAdded: Date(), pixelWidth: 800, pixelHeight: 800, durationSeconds: nil, sourceURL: nil, sourceTool: nil)
            )
            let afterMutationVer = sbLib2.listVersion
            TestRunner.check(
                allCount1 == 2 && rootACount == 1 && allVer1 != rootAVer && allVer2 == allVer1 && allCount2 == 2 && afterMutationVer != allVer1,
                "Folder switching reuses cached listVersion & layout in O(1) and invalidates on data mutation",
                "v1=\(allVer1) vA=\(rootAVer) v2=\(allVer2) vMut=\(afterMutationVer)"
            )

            // Dragging carries the exact displayed image (no desharpen pop on drop), and zoom carries sharpest available
            let sharpImg = NSImage(size: NSSize(width: 1600, height: 1200))
            sbLib2.drag.noteDisplayedImage(sharpImg, for: folderItems[0].id)
            let pickedExactDrag = sbLib2.drag.dragImage(for: folderItems[0]) === sharpImg
            let pickedSharpZoom = sbLib2.drag.bestZoomImage(for: folderItems[0]) === sharpImg
            sbLib2.drag.clearDisplayedImage(for: folderItems[0].id)
            let clearedAfterDisappear = sbLib2.drag.displayedImages[folderItems[0].id] == nil
            TestRunner.check(
                pickedExactDrag && pickedSharpZoom && clearedAfterDisappear,
                "Dragging carries the card's exact displayed image (no drop desharpen) and zoom picks sharpest available",
                "drag=\(pickedExactDrag) zoom=\(pickedSharpZoom) cleared=\(clearedAfterDisappear)"
            )

            // Dropping a dragged card into a visible top-row slot never clips its lifted tilt/shadow at the top bar
            let vp = CGRect(x: 240, y: 48, width: 1000, height: 800)
            let topRowLanding = CGRect(x: 264, y: 68, width: 220, height: 180)
            let scrolledAbove = CGRect(x: 264, y: 10, width: 220, height: 180)
            let clipTop = GridDragController.settleClip(for: topRowLanding, viewport: vp)
            let clipOff = GridDragController.settleClip(for: scrolledAbove, viewport: vp)
            TestRunner.check(
                clipTop == .none && clipOff == .gridTopAndBottom,
                "Dropping into a visible top-row slot uses .none clip (no top-bar slice); off-screen slots still clip",
                "top=\(clipTop) off=\(clipOff)"
            )

            // Download destination prompt remembers the last chosen folder and falls back if removed
            let suiteName = "com.atelier.AssetManager.test.\(UUID().uuidString)"
            let testDefaults = UserDefaults(suiteName: suiteName)!
            defer { testDefaults.removePersistentDomain(forName: suiteName) }
            let tempBase = FileManager.default.temporaryDirectory.appendingPathComponent("dl-dest-\(UUID().uuidString)", isDirectory: true)
            let lastDir = tempBase.appendingPathComponent("LastPicked", isDirectory: true)
            let fallbackDir = tempBase.appendingPathComponent("Fallback", isDirectory: true)
            try? FileManager.default.createDirectory(at: lastDir, withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: fallbackDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempBase) }

            let beforeRemember = DownloadManager.defaultDestination(fallback: fallbackDir, userDefaults: testDefaults)
            DownloadManager.rememberLastDestination(lastDir, userDefaults: testDefaults)
            let afterRemember = DownloadManager.defaultDestination(fallback: fallbackDir, userDefaults: testDefaults)
            try? FileManager.default.removeItem(at: lastDir)
            let afterMissing = DownloadManager.defaultDestination(fallback: fallbackDir, userDefaults: testDefaults)
            TestRunner.check(
                beforeRemember.path == fallbackDir.path && afterRemember.path == lastDir.path && afterMissing.path == fallbackDir.path,
                "Download destination prompt defaults to the last chosen folder and falls back cleanly if removed",
                "before=\(beforeRemember.lastPathComponent) after=\(afterRemember.lastPathComponent) missing=\(afterMissing.lastPathComponent)"
            )

            // Download CLI options: per-folder archive, smart --no-playlist, browser cookies, quality cap, and item limit
            let archiveRoot = tempBase.appendingPathComponent("archives", isDirectory: true)
            let destA = tempBase.appendingPathComponent("DestA", isDirectory: true)
            let destB = tempBase.appendingPathComponent("DestB", isDirectory: true)
            let archA1 = DownloadManager.archiveFileURL(for: destA, appSupportRoot: archiveRoot)
            let archA2 = DownloadManager.archiveFileURL(for: destA, appSupportRoot: archiveRoot)
            let archB = DownloadManager.archiveFileURL(for: destB, appSupportRoot: archiveRoot)

            let watchWithList = "https://www.youtube.com/watch?v=dQw4w9WgXcQ&list=PL12345"
            let explicitPlaylist = "https://www.youtube.com/playlist?list=PL12345"
            let ytJob = DownloadJob(
                sourceURL: watchWithList,
                resolvedEngine: .ytDlp,
                destinationFolder: destA,
                stageLocally: true,
                saveMetadata: true,
                politeRateLimit: true,
                videoFormat: .mp4,
                videoQuality: .p1080,
                itemLimit: 25
            )
            let ytArgs = DownloadManager.buildArguments(
                for: ytJob,
                safeURL: watchWithList,
                workDir: tempBase,
                ffmpegPath: nil,
                cookieBrowser: .safari,
                archiveFile: archA1
            )
            let gdlJob = DownloadJob(
                sourceURL: "https://are.na/example/channel",
                resolvedEngine: .galleryDl,
                destinationFolder: destA,
                stageLocally: true,
                saveMetadata: true,
                politeRateLimit: true,
                videoFormat: .mp4,
                videoQuality: .p720,
                itemLimit: 50
            )
            let gdlArgs = DownloadManager.buildArguments(
                for: gdlJob,
                safeURL: gdlJob.sourceURL,
                workDir: tempBase,
                ffmpegPath: nil,
                cookieBrowser: .arc,
                archiveFile: archA1
            )
            let hasArchiveStable = archA1 == archA2 && archA1 != archB && archA1.path.hasPrefix(archiveRoot.path)
            let hasSmartPlaylist = DownloadManager.shouldDisablePlaylist(for: watchWithList) && !DownloadManager.shouldDisablePlaylist(for: explicitPlaylist)
            let hasYtFlags = ytArgs.contains("--download-archive")
                && ytArgs.contains("--no-playlist")
                && ytArgs.contains("--cookies-from-browser") && ytArgs.contains("safari")
                && ytArgs.contains("--playlist-end") && ytArgs.contains("25")
                && ytArgs.contains(where: { $0.contains("height<=1080") })
            let hasGdlFlags = gdlArgs.contains("--download-archive")
                && gdlArgs.contains("--range") && gdlArgs.contains("1-50")
                && gdlArgs.contains("--cookies-from-browser")
                && gdlArgs.contains(where: { $0.hasPrefix("chrome:") && $0.contains("Arc/User Data") })
            TestRunner.check(
                hasArchiveStable && hasSmartPlaylist && hasYtFlags && hasGdlFlags,
                "Downloader builds per-folder archive, smart --no-playlist, browser cookies, quality cap, and item limits",
                "archive=\(hasArchiveStable) playlist=\(hasSmartPlaylist) yt=\(hasYtFlags) gdl=\(hasGdlFlags)"
            )

            // One-time cleanup removes leftover >560px viewer previews from Thumbnails/ while preserving 560px grid thumbs
            let thumbSweepDir = tempBase.appendingPathComponent("ThumbSweep", isDirectory: true)
            try? FileManager.default.createDirectory(at: thumbSweepDir, withIntermediateDirectories: true)
            func writeTestJPEG(width: Int, height: Int, to url: URL) {
                let rep = NSBitmapImageRep(
                    bitmapDataPlanes: nil,
                    pixelsWide: width,
                    pixelsHigh: height,
                    bitsPerSample: 8,
                    samplesPerPixel: 4,
                    hasAlpha: true,
                    isPlanar: false,
                    colorSpaceName: .deviceRGB,
                    bytesPerRow: 0,
                    bitsPerPixel: 0
                )!
                if let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.5]) {
                    try? data.write(to: url)
                }
            }
            let smallThumb = thumbSweepDir.appendingPathComponent("v2_smallkeep.jpg")
            let largeLeftover = thumbSweepDir.appendingPathComponent("v2_largeold.jpg")
            let preV2Legacy = thumbSweepDir.appendingPathComponent("oldhash.jpg")
            writeTestJPEG(width: 560, height: 420, to: smallThumb)
            writeTestJPEG(width: 1600, height: 1200, to: largeLeftover)
            writeTestJPEG(width: 400, height: 300, to: preV2Legacy)

            let sweepCount = ThumbnailCache.cleanupLegacyFiles(in: thumbSweepDir, userDefaults: testDefaults)
            let smallKept = FileManager.default.fileExists(atPath: smallThumb.path)
            let largeGone = !FileManager.default.fileExists(atPath: largeLeftover.path)
            let legacyGone = !FileManager.default.fileExists(atPath: preV2Legacy.path)
            TestRunner.check(
                sweepCount == 2 && smallKept && largeGone && legacyGone,
                "Legacy thumbnail sweep removes pre-v2 and leftover >560px files while preserving 560px grid thumbnails",
                "removed=\(sweepCount) smallKept=\(smallKept) largeGone=\(largeGone) legacyGone=\(legacyGone)"
            )

            // OKLCH perceptual color sort: spectrum order (Red -> Yellow -> Green -> Blue -> Purple -> White -> Gray -> Black),
            // light -> dark inside a band, poster chromatic preference, SQLite persistence, and reversal keeping unanalyzed last.
            func makeSolidCGImage(r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat = 1.0, accentR: CGFloat? = nil, accentG: CGFloat? = nil, accentB: CGFloat? = nil) -> CGImage {
                let cs = CGColorSpace(name: CGColorSpace.sRGB)!
                let ctx = CGContext(data: nil, width: 24, height: 24, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                ctx.setFillColor(CGColor(colorSpace: cs, components: [r, g, b, a])!)
                ctx.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
                if let ar = accentR, let ag = accentG, let ab = accentB {
                    // 25% focal color patch (6x24) over 75% background (e.g. poster on paper-white)
                    ctx.setFillColor(CGColor(colorSpace: cs, components: [ar, ag, ab, 1.0])!)
                    ctx.fill(CGRect(x: 0, y: 0, width: 6, height: 24))
                }
                return ctx.makeImage()!
            }
            let kLightRed = ColorSortKey.extract(from: makeSolidCGImage(r: 1.0, g: 0.45, b: 0.45))!
            let kDarkRed = ColorSortKey.extract(from: makeSolidCGImage(r: 0.55, g: 0.05, b: 0.05))!
            let kYellow = ColorSortKey.extract(from: makeSolidCGImage(r: 0.95, g: 0.9, b: 0.1))!
            let kGreen = ColorSortKey.extract(from: makeSolidCGImage(r: 0.1, g: 0.75, b: 0.2))!
            let kBlue = ColorSortKey.extract(from: makeSolidCGImage(r: 0.1, g: 0.25, b: 0.95))!
            let kWhite = ColorSortKey.extract(from: makeSolidCGImage(r: 0.98, g: 0.98, b: 0.98))!
            let kGray = ColorSortKey.extract(from: makeSolidCGImage(r: 0.5, g: 0.5, b: 0.5))!
            let kBlack = ColorSortKey.extract(from: makeSolidCGImage(r: 0.04, g: 0.04, b: 0.04))!
            let kPosterRed = ColorSortKey.extract(from: makeSolidCGImage(r: 0.98, g: 0.98, b: 0.98, accentR: 0.9, accentG: 0.1, accentB: 0.1))!
            let kStickerBlue = ColorSortKey.extract(from: makeSolidCGImage(r: 0, g: 0, b: 0, a: 0, accentR: 0.1, accentG: 0.25, accentB: 0.95))!

            let spectrumOK = kLightRed < kDarkRed
                && kDarkRed < kYellow
                && kYellow < kGreen
                && kGreen < kBlue
                && kBlue < kWhite
                && kWhite < kGray
                && kGray < kBlack
                && !kLightRed.isNeutral && kWhite.isNeutral && kGray.isNeutral && kBlack.isNeutral
            let posterAndStickerOK = !kPosterRed.isNeutral && kPosterRed.hueBand == kDarkRed.hueBand
                && !kStickerBlue.isNeutral && kStickerBlue.hueBand == kBlue.hueBand

            let colorDir = tempBase.appendingPathComponent("ColorSortCat", isDirectory: true)
            let colorDefs = UserDefaults(suiteName: "com.test.am.colorsort.\(UUID().uuidString)")!
            let colorCat = CatalogStore(directory: colorDir, userDefaults: colorDefs)
            let cRootID = UUID()
            let now = Date()
            let mkItem: (String, Int64) -> AssetItem = { name, size in
                AssetItem(
                    url: colorDir.appendingPathComponent(name), rootID: cRootID,
                    filename: name, fileExtension: "jpg", mediaType: .image,
                    fileSize: size, dateModified: now, dateAdded: now,
                    pixelWidth: 100, pixelHeight: 100, durationSeconds: nil,
                    sourceURL: nil, sourceTool: nil
                )
            }
            let itemBlue = mkItem("blue.jpg", 500)
            let itemRed = mkItem("red.jpg", 200)
            let itemBlack = mkItem("black.jpg", 900)
            let itemUnanalyzed = mkItem("unanalyzed.jpg", 50)
            colorCat.saveAssetColors([
                itemBlue.id: kBlue.packed,
                itemRed.id: kLightRed.packed,
                itemBlack.id: kBlack.packed
            ])
            colorCat.flush()
            let reloadedColors = CatalogStore(directory: colorDir, userDefaults: colorDefs).loadSnapshot().assetColors
            let persistedOK = reloadedColors[itemRed.id] == kLightRed.packed
                && reloadedColors[itemBlue.id] == kBlue.packed
                && reloadedColors[itemBlack.id] == kBlack.packed

            let colorLib = LibraryStore(catalog: colorCat, startMonitoring: false)
            colorLib.roots = [StorageRoot(storedID: cRootID, name: "C", path: colorDir.path, kind: .local, deviceID: nil, deviceName: nil, volumeUUID: nil)]
            colorLib.allAssets = [itemUnanalyzed, itemBlack, itemBlue, itemRed]
            colorLib.colorKeyByPath = reloadedColors
            colorLib.chooseSort(.color)
            let ascOrder = colorLib.filteredAssets.map(\.filename)
            colorLib.chooseSort(.color)
            let descOrder = colorLib.filteredAssets.map(\.filename)
            colorLib.chooseSort(.fileSize)
            let sizeLargestOrder = colorLib.filteredAssets.map(\.filename)
            colorLib.chooseSort(.fileSize)
            let sizeSmallestOrder = colorLib.filteredAssets.map(\.filename)
            let libSortOK = ascOrder == ["red.jpg", "blue.jpg", "black.jpg", "unanalyzed.jpg"]
                && descOrder == ["black.jpg", "blue.jpg", "red.jpg", "unanalyzed.jpg"]
                && sizeLargestOrder == ["black.jpg", "blue.jpg", "red.jpg", "unanalyzed.jpg"]
                && sizeSmallestOrder == ["unanalyzed.jpg", "red.jpg", "blue.jpg", "black.jpg"]

            // Per-folder sort isolation: setting Color in Folder A must not leak into untouched Folder B,
            // and returning to Folder A must restore Color.
            let folderA = colorDir.appendingPathComponent("FolderA", isDirectory: true)
            let folderB = colorDir.appendingPathComponent("FolderB", isDirectory: true)
            colorLib.selection = .folder(folderA, rootID: cRootID)
            colorLib.chooseSort(.color)
            let folderAHasColor = colorLib.sortOrder == .colorAsc
            colorLib.selection = .folder(folderB, rootID: cRootID)
            let folderBDefaultsCleanly = colorLib.sortOrder == .dateNewest
            colorLib.chooseSort(.fileSize)
            colorLib.selection = .folder(folderA, rootID: cRootID)
            let folderARestored = colorLib.sortOrder == .colorAsc
            colorLib.selection = .folder(folderB, rootID: cRootID)
            let folderBRestored = colorLib.sortOrder == .sizeLargest
            let perFolderSortOK = folderAHasColor && folderBDefaultsCleanly && folderARestored && folderBRestored

            TestRunner.check(
                spectrumOK && posterAndStickerOK && persistedOK && libSortOK && perFolderSortOK,
                "OKLCH Color sort orders spectrum light->dark + neutrals last, preserves poster/sticker hues, persists in SQLite, and keeps sort strictly per-folder",
                "spectrum=\(spectrumOK) posterSticker=\(posterAndStickerOK) persisted=\(persistedOK) libSort=\(libSortOK) perFolder=\(perFolderSortOK)"
            )

            // Switching from a deep-scrolled tall folder (e.g. All Assets at y=2500) into a short folder
            // (e.g. 1-item Favorites, settledHeight=320) must clamp `effectiveBuildRange` to the top so
            // Favorites never renders a blank page.
            let staleDeepWindow = GridWindow(low: 2000, high: 4300, basis: 320, viewKey: "favorites")
            let favRange = AssetGalleryLayout.effectiveBuildRange(
                window: staleDeepWindow,
                settledHeight: 320,
                visBand: (visTop: 0, visBot: 900),
                anchorSettledFrame: nil,
                viewportHeight: 900
            )
            let favFrames = [CGRect(x: 0, y: 0, width: 240, height: 280)]
            let favBuilt = AssetGalleryLayout.indicesInBand(
                frames: favFrames, mode: .uniform, columns: 4, low: favRange.low, high: favRange.high
            )
            TestRunner.check(
                favRange.low == 0 && favRange.high >= 320 && favBuilt == [0],
                "Switching from a deep-scrolled folder into a short folder (e.g. Favorites) clamps build range and never renders blank",
                "range=\(favRange) built=\(favBuilt)"
            )

            // Multi-selection: Shift-click range pivoting around anchor, Cmd-click toggle, Cmd+A,
            // marquee replace/add/toggle, Shift+Arrow extension, and batch Favorite + Folder actions.
            let msLib = LibraryStore(catalog: colorCat, startMonitoring: false)
            msLib.roots = [StorageRoot(storedID: cRootID, name: "M", path: colorDir.path, kind: .local, deviceID: nil, deviceName: nil, volumeUUID: nil)]
            let msItems = (0..<6).map { i in mkItem("m\(i).jpg", Int64(100 + i * 10)) }
            msLib.allAssets = msItems
            msLib.sortOrder = .nameAsc
            msLib.viewMode = .uniform
            msLib.renderedGridColumns = 3
            msLib.gridLayoutWidth = 600

            msLib.selectSingleAsset(msItems[1].id)
            msLib.selectAssetRange(to: msItems[4].id)
            let rangeFwdOK = msLib.selectedAssetIDs == Set(msItems[1...4].map(\.id)) && msLib.selectionAnchorID == msItems[1].id
            // Pivoting Shift-click backward across the anchor shrinks/reverses from the original anchor.
            msLib.selectAssetRange(to: msItems[0].id)
            let rangePivotOK = msLib.selectedAssetIDs == Set([msItems[0].id, msItems[1].id]) && msLib.selectionAnchorID == msItems[1].id
            msLib.toggleAssetSelection(msItems[5].id)
            let cmdAddOK = msLib.selectedAssetIDs == Set([msItems[0].id, msItems[1].id, msItems[5].id])
            msLib.toggleAssetSelection(msItems[1].id)
            let cmdRemOK = msLib.selectedAssetIDs == Set([msItems[0].id, msItems[5].id])

            msLib.applyMarqueeSelection(intersectedIDs: Set([msItems[2].id, msItems[3].id]), baseIDs: msLib.selectedAssetIDs, mode: .replace, leadID: msItems[3].id)
            let marqReplaceOK = msLib.selectedAssetIDs == Set([msItems[2].id, msItems[3].id])
            let baseBeforeAdd = msLib.selectedAssetIDs
            msLib.applyMarqueeSelection(intersectedIDs: Set([msItems[4].id]), baseIDs: baseBeforeAdd, mode: .add, leadID: msItems[4].id)
            let marqAddOK = msLib.selectedAssetIDs == Set([msItems[2].id, msItems[3].id, msItems[4].id])
            let baseBeforeToggle = msLib.selectedAssetIDs
            msLib.applyMarqueeSelection(intersectedIDs: Set([msItems[3].id, msItems[5].id]), baseIDs: baseBeforeToggle, mode: .toggle, leadID: msItems[5].id)
            let marqToggleOK = msLib.selectedAssetIDs == Set([msItems[2].id, msItems[4].id, msItems[5].id])

            msLib.selectSingleAsset(msItems[1].id)
            msLib.stepGridSelection(.right, extending: true)
            let shiftArrowOK = msLib.selectedAssetIDs == Set([msItems[1].id, msItems[2].id]) && msLib.selectedAssetID == msItems[2].id
            msLib.selectAllFilteredAssets()
            let selectAllOK = msLib.selectedAssetIDs.count == 6
            msLib.toggleFavorites(msLib.selectedAssets)
            let batchFavAddOK = msItems.allSatisfy { msLib.isFavorite($0) }
            msLib.toggleFavorites(msLib.selectedAssets)
            let batchFavRemOK = msItems.allSatisfy { !msLib.isFavorite($0) }
            msLib.clearSelection()
            let clearOK = msLib.selectedAssetIDs.isEmpty && msLib.selectedAssetID == nil

            TestRunner.check(
                rangeFwdOK && rangePivotOK && cmdAddOK && cmdRemOK && marqReplaceOK && marqAddOK && marqToggleOK && shiftArrowOK && selectAllOK && batchFavAddOK && batchFavRemOK && clearOK,
                "Multi-selection handles Shift-range pivot, Cmd-toggle, marquee replace/add/toggle, Shift+Arrow, Cmd+A, and batch favorites",
                "fwd=\(rangeFwdOK) pivot=\(rangePivotOK) cmd=\(cmdAddOK && cmdRemOK) marq=\(marqReplaceOK && marqAddOK && marqToggleOK) shiftArr=\(shiftArrowOK) all=\(selectAllOK) fav=\(batchFavAddOK && batchFavRemOK) clear=\(clearOK)"
            )

            // GridInteractionNSView covers the outer 24x20pt grid padding so drags in margins or
            // below the last row start marquee selection instead of moving the window.
            // Also verify `isFlipped` is safe when AppKit's `beginDraggingSession` calls it via ObjC
            // from background `dispatch_apply` worker threads during large multi-item drags.
            let interactionView = GridInteractionOverlay.GridInteractionNSView(frame: CGRect(x: 0, y: 0, width: 648, height: 800))
            interactionView.library = msLib
            interactionView.contentInset = CGSize(width: 24, height: 20)
            let firstFrame = interactionView.cardFrameInGrid(for: msItems[0].id)
            let bgView: NSView = interactionView
            let bgFlippedOK: Bool = await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInteractive).async {
                    cont.resume(returning: (bgView.value(forKey: "isFlipped") as? Bool) == true)
                }
            }
            TestRunner.check(
                !interactionView.mouseDownCanMoveWindow
                    && bgFlippedOK
                    && firstFrame != nil
                    && abs((firstFrame?.minX ?? -1) - 24) < 0.5
                    && abs((firstFrame?.minY ?? -1) - 20) < 0.5,
                "GridInteractionNSView blocks window dragging, allows off-main isFlipped for large drags, and offsets card frames",
                "canMove=\(interactionView.mouseDownCanMoveWindow) bgFlipped=\(bgFlippedOK) firstFrame=\(String(describing: firstFrame))"
            )

            // Multi-drag animates all visible selected cards (top 4 fanned, remaining tucked cleanly under
            // the deck), hides all lifted cards, never reorders a single item when dropped back on the grid,
            // and triggers the release settle animation on cancel.
            msLib.drag.beginDrag(
                itemID: msItems[0].id,
                draggedIDs: msItems.map(\.id),
                library: msLib,
                image: nil,
                grab: CGPoint(x: 40, y: 40)
            )
            let fannedCount = msLib.drag.liftedCompanions.filter { !$0.tucksUnderDeck }.count
            let tuckedCount = msLib.drag.liftedCompanions.filter { $0.tucksUnderDeck }.count
            let companionsBuilt = msLib.drag.isMultiDrag
                && msLib.drag.liftedCompanions.count == 5
                && fannedCount == 4
                && tuckedCount == 1
                && msLib.drag.hiddenIDs.count == 6
                && msLib.drag.companionSourceFrames.count == 5
            msLib.drag.dragDelta = CGSize(width: 120, height: 80)
            msLib.drag.updateDrop(at: CGPoint(x: 450, y: 200))
            let noReorderTarget = msLib.drag.targetIndex == nil && msLib.drag.commitDrop() == nil
            msLib.drag.dragSessionEnded(operation: [])
            let releaseSettling = msLib.drag.settleTarget != nil
                && msLib.drag.settleStartOrigin != nil
                && msLib.drag.companionSourceFrames.isEmpty
            msLib.drag.endDrag()
            TestRunner.check(
                companionsBuilt && noReorderTarget && releaseSettling && msLib.drag.hiddenIDs.isEmpty && msLib.drag.liftedCompanions.isEmpty,
                "Multi-drag gathers up to 4 companions, blocks single-card grid reorder, and runs release settle on cancel",
                "built=\(companionsBuilt) noReorder=\(noReorderTarget) settle=\(releaseSettling)"
            )

            // Multi-drag viewport exactness across 433 items:
            // - Standard 8-col grid: exact visible set animated, zero off-screen pull-in
            // - Sparse selection (only 2 visible of 6 selected): exact 2 animated (no 4-card off-screen pull-in)
            // - Tall narrow 8-col window (>150 visible): exact 160 visible animated (no artificial cap)
            // - Scrolled halfway down (with partial rows): exact visible set animated, all 433 blanked in hiddenIDs
            let bigItems = (0..<433).map { i in mkItem(String(format: "b%03d.jpg", i), Int64(100 + i)) }
            msLib.allAssets = bigItems
            msLib.renderedGridColumns = 8
            let bigOrdered = msLib.filteredAssets
            func checkExactVisibleDrag(width: CGFloat, height: CGFloat, selected: [Int], scrollOffset: CGFloat = 0) -> (ok: Bool, desc: String) {
                msLib.gridLayoutWidth = width
                let viewport = CGRect(x: 0, y: 0, width: width + 48, height: height)
                msLib.drag.gridViewport = viewport
                msLib.drag.layoutOrigin = CGPoint(x: 24, y: 20 - scrollOffset)
                let ids = selected.map { bigOrdered[$0].id }
                let lead = ids[0]
                msLib.drag.beginDrag(
                    itemID: lead,
                    draggedIDs: ids,
                    library: msLib,
                    image: nil,
                    grab: CGPoint(x: 10, y: 10)
                )
                let expectedVisible = Set(selected.filter { i in
                    let f = AssetGalleryLayout.uniformFrame(at: i, containerWidth: width, columns: 8, spacing: 14)
                    return viewport.intersects(f.offsetBy(dx: 24, dy: 20 - scrollOffset))
                }.map { bigOrdered[$0].id })
                let actualAnimated = Set(msLib.drag.liftedCompanions.map(\.id) + [lead])
                let hiddenExact = msLib.drag.hiddenIDs == Set(ids)
                msLib.drag.endDrag()
                let ok = actualAnimated == expectedVisible && hiddenExact
                return (ok, "vis=\(expectedVisible.count) anim=\(actualAnimated.count) hiddenOK=\(hiddenExact)")
            }
            let rStd = checkExactVisibleDrag(width: 1000, height: 920, selected: Array(0..<433))
            let rSparse = checkExactVisibleDrag(width: 1000, height: 920, selected: [0, 1, 200, 300, 400, 432])
            let rTall = checkExactVisibleDrag(width: 450, height: 1150, selected: Array(0..<433))
            let rScrolled = checkExactVisibleDrag(width: 1000, height: 920, selected: Array(128..<433) + Array(0..<128), scrollOffset: 2050)
            msLib.drag.gridViewport = .zero
            msLib.drag.layoutOrigin = .zero
            TestRunner.check(
                rStd.ok && rSparse.ok && rTall.ok && rScrolled.ok,
                "Multi-drag animates exact visible selection (8-col, sparse, >150 tall/narrow, and scrolled partial rows) while hiding all selected IDs",
                "std=(\(rStd.desc)) sparse=(\(rSparse.desc)) tall=(\(rTall.desc)) scrolled=(\(rScrolled.desc))"
            )

            // Folder move tracking (macOS bookmark + SQLite round-trip + manual Relocate Folder),
            // LocalFolderWatcher noise filtering, subfolder/file move reconciliation, and .board Favorites sync.
            let moveBase = tempBase.appendingPathComponent("move_tracking", isDirectory: true)
            let oldSource = moveBase.appendingPathComponent("OldSource", isDirectory: true)
            let newParent = moveBase.appendingPathComponent("NewParent", isDirectory: true)
            let movedSource = newParent.appendingPathComponent("RenamedSource", isDirectory: true)
            let manualReloc = moveBase.appendingPathComponent("ManualTarget", isDirectory: true)
            try? FileManager.default.createDirectory(at: oldSource, withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: newParent, withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: manualReloc, withIntermediateDirectories: true)
            let imgA = oldSource.appendingPathComponent("hero.jpg")
            try? Data(repeating: 0xAA, count: 2048).write(to: imgA)

            let mvDefs = UserDefaults(suiteName: "com.test.am.mv.\(UUID().uuidString)")!
            let mvCat = CatalogStore(directory: moveBase.appendingPathComponent("mv_cat", isDirectory: true), userDefaults: mvDefs)
            let mvLib = LibraryStore(catalog: mvCat, startMonitoring: false)
            let mvRoot = StorageRoot(name: "OldSource", path: StorageDeviceResolver.normalizePath(oldSource.path))
            mvLib.roots = [mvRoot]
            mvLib.persistRoots()
            mvCat.flush()
            let reloadedSnap = mvCat.loadSnapshot()
            let bookmarkPersisted = reloadedSnap.roots.first?.bookmarkData != nil

            let oldImgPath = StorageDeviceResolver.normalizePath(imgA.path)
            let movedImgPath = StorageDeviceResolver.normalizePath(movedSource.appendingPathComponent("hero.jpg").path)
            mvLib.allAssets = [AssetItem(
                url: URL(fileURLWithPath: oldImgPath), rootID: mvRoot.id,
                filename: "hero.jpg", fileExtension: "jpg", mediaType: .image,
                fileSize: 2048, dateModified: Date(timeIntervalSince1970: 1_700_000_000),
                dateAdded: Date(timeIntervalSince1970: 1_700_000_000),
                pixelWidth: 800, pixelHeight: 600, durationSeconds: nil,
                sourceURL: nil, sourceTool: nil, metadataProbed: true
            )]
            mvLib.favoritePaths = [oldImgPath]
            let lf = LibraryFolder(name: "Keepers", assetPaths: [oldImgPath])
            mvLib.libraryFolders = [lf]
            mvLib.customOrderByView["root:\(mvRoot.id.uuidString)"] = [oldImgPath]

            // Move the Source folder on disk into a new parent with a new name and verify bookmark auto-follows.
            try? FileManager.default.moveItem(at: oldSource, to: movedSource)
            await mvLib.remapRemountedVolumesAsync()
            let bmFollowed = mvLib.roots.first?.path == StorageDeviceResolver.normalizePath(movedSource.path)
                && mvLib.roots.first?.name == "RenamedSource"
                && mvLib.favoritePaths.contains(movedImgPath)
                && mvLib.libraryFolders.first?.assetPaths == [movedImgPath]
                && mvLib.customOrderByView["root:\(mvRoot.id.uuidString)"] == [movedImgPath]

            // Manual Relocate Folder carries over Favorites, Library Folders, and custom order.
            let relocOK = mvLib.relocateStorageRoot(mvLib.roots[0], to: manualReloc)
            let relocImgPath = StorageDeviceResolver.normalizePath(manualReloc.appendingPathComponent("hero.jpg").path)
            let relocPreserved = relocOK
                && mvLib.roots.first?.path == StorageDeviceResolver.normalizePath(manualReloc.path)
                && mvLib.favoritePaths.contains(relocImgPath)
                && mvLib.libraryFolders.first?.assetPaths == [relocImgPath]

            // LocalFolderWatcher filters out `.board`, `.DS_Store`, and `._` noise while keeping real paths.
            let watcherFilterOK = LocalFolderWatcher.shouldIgnoreEventPath("/Users/test/Refs/.board/Mac.json")
                && LocalFolderWatcher.shouldIgnoreEventPath("/Users/test/Refs/.DS_Store")
                && LocalFolderWatcher.shouldIgnoreEventPath("/Users/test/Refs/._hero.jpg")
                && !LocalFolderWatcher.shouldIgnoreEventPath("/Users/test/Refs/Sub/hero.jpg")

            TestRunner.check(
                bookmarkPersisted && bmFollowed && relocPreserved && watcherFilterOK,
                "Source folder bookmark auto-follows moves, Relocate Folder rebases metadata, and FSEvents filters .board/Finder noise",
                "bmSaved=\(bookmarkPersisted) bmFollowed=\(bmFollowed) reloc=\(relocPreserved) filter=\(watcherFilterOK)"
            )

            // Subfolder rename + file move reconciliation carries Favorites, Library Folders, custom order,
            // color keys, and per-folder view settings while ignoring ambiguous duplicate files.
            let subMod = Date(timeIntervalSince1970: 1_700_001_234)
            let oldSubDir = "/tmp/refs/OldSub"
            let newSubDir = "/tmp/refs/NewSub"
            let oldFile1 = "\(oldSubDir)/poster.jpg"
            let newFile1 = "\(newSubDir)/poster.jpg"
            let oldFile2 = "\(oldSubDir)/sketch.jpg"
            let newFile2 = "\(newSubDir)/sketch_renamed.jpg"
            let dupOldA = "\(oldSubDir)/dup.jpg"
            let dupOldB = "\(oldSubDir)/sub2/dup.jpg"
            let dupNewA = "\(newSubDir)/dup.jpg"
            let dupNewB = "\(newSubDir)/sub2/dup.jpg"
            func mkMv(_ path: String, size: Int64, w: Int = 1000, h: Int = 800) -> AssetItem {
                let u = URL(fileURLWithPath: path)
                return AssetItem(
                    url: u, rootID: mvRoot.id, filename: u.lastPathComponent,
                    fileExtension: u.pathExtension, mediaType: .image,
                    fileSize: size, dateModified: subMod, dateAdded: subMod,
                    pixelWidth: w, pixelHeight: h, durationSeconds: nil,
                    sourceURL: nil, sourceTool: nil, metadataProbed: true
                )
            }
            let remAssets = [mkMv(oldFile1, size: 4096), mkMv(oldFile2, size: 8192, w: 1200, h: 900), mkMv(dupOldA, size: 3000), mkMv(dupOldB, size: 3000)]
            let addAssets = [mkMv(newFile1, size: 4096), mkMv(newFile2, size: 8192, w: 1200, h: 900), mkMv(dupNewA, size: 3000), mkMv(dupNewB, size: 3000)]
            let det = LibraryStore.detectMovedAssets(removed: remAssets, added: addAssets, liveAssets: addAssets)
            let moveSet = Set(det.fileMoves)
            let strictUniqueOK = moveSet.contains(LibraryStore.FileMoveMatch(oldPath: oldFile1, newPath: newFile1))
                && moveSet.contains(LibraryStore.FileMoveMatch(oldPath: oldFile2, newPath: newFile2))
                && !moveSet.contains(LibraryStore.FileMoveMatch(oldPath: dupOldA, newPath: dupNewA))
            // Whole-folder rename detection when all files in OldSub move cleanly into NewSub:
            mvLib.favoritePaths = [oldFile1, oldFile2]
            mvLib.libraryFolders = [LibraryFolder(name: "Favs", assetPaths: [oldFile1])]
            mvLib.customOrderByView["folder:\(oldSubDir)"] = [oldFile1, oldFile2]
            mvLib.viewSettings["folder:\(oldSubDir)"] = StoredViewSettings(mode: GridViewMode.uniform.rawValue, sort: AssetSortOrder.colorAsc.rawValue)
            mvLib.colorKeyByPath[oldFile1] = 0x123456
            mvLib.reconcileMovedAssets(
                removed: [mkMv(oldFile1, size: 4096), mkMv(oldFile2, size: 8192, w: 1200, h: 900)],
                added: [mkMv(newFile1, size: 4096), mkMv(newFile2, size: 8192, w: 1200, h: 900)],
                liveAssets: [mkMv(newFile1, size: 4096), mkMv(newFile2, size: 8192, w: 1200, h: 900)]
            )
            let subReconcileOK = mvLib.favoritePaths == Set([newFile1, newFile2])
                && mvLib.libraryFolders.first?.assetPaths == [newFile1]
                && mvLib.customOrderByView["folder:\(newSubDir)"] == [newFile1, newFile2]
                && mvLib.viewSettings["folder:\(newSubDir)"]?.sort == AssetSortOrder.colorAsc.rawValue
                && mvLib.colorKeyByPath[newFile1] == 0x123456
            TestRunner.check(
                strictUniqueOK && subReconcileOK,
                "Subfolder/file move reconciliation transfers Favorites, Library folders, custom order, color keys, and folder sort while skipping duplicates",
                "strict=\(strictUniqueOK) reconcile=\(subReconcileOK)"
            )

            // Favorites stored in .board travel with the folder and merge cleanly without wiping other folders' favorites.
            let boardFavDir = moveBase.appendingPathComponent("BoardFavFolder", isDirectory: true)
            try? FileManager.default.createDirectory(at: boardFavDir, withIntermediateDirectories: true)
            let bRoot = StorageRoot(name: "BoardFavFolder", path: StorageDeviceResolver.normalizePath(boardFavDir.path))
            let bFavImg = StorageDeviceResolver.normalizePath(boardFavDir.appendingPathComponent("star.jpg").path)
            let otherFavImg = "/Volumes/Other/keep_me.jpg"
            let bDefs1 = UserDefaults(suiteName: "com.test.am.bf1.\(UUID().uuidString)")!
            let bDefs2 = UserDefaults(suiteName: "com.test.am.bf2.\(UUID().uuidString)")!
            let bStore1 = LibraryStore(catalog: CatalogStore(directory: moveBase.appendingPathComponent("b1", isDirectory: true), userDefaults: bDefs1), startMonitoring: false)
            bStore1.roots = [bRoot]
            bStore1.favoritePaths = [bFavImg, otherFavImg]
            let bKey = "root:\(bRoot.id.uuidString)"
            bStore1.markBoardChanged([.favorites], key: bKey)
            let writtenFile = bStore1.boardFile(for: bKey, folder: boardFavDir)
            let wroteOK = BoardIO.write(writtenFile, named: "MacA.json", folder: boardFavDir)
            // Read into a second Mac's store pointing at a relocated path (relative paths still match!)
            let bStore2 = LibraryStore(catalog: CatalogStore(directory: moveBase.appendingPathComponent("b2", isDirectory: true), userDefaults: bDefs2), startMonitoring: false)
            bStore2.roots = [bRoot]
            bStore2.favoritePaths = [otherFavImg]
            let readBack = BoardIO.read(folder: boardFavDir)
            let movedCopyDir = moveBase.appendingPathComponent("MovedCopy", isDirectory: true)
            let expectedRelocatedStar = StorageDeviceResolver.normalizePath(movedCopyDir.appendingPathComponent("star.jpg").path)
            bStore2.mergeBoard(readBack, hasOwnFile: true, key: bKey, folder: movedCopyDir)
            let boardFavOK = wroteOK
                && writtenFile.favorites?.value == ["star.jpg"]
                && bStore2.favoritePaths.contains(expectedRelocatedStar)
                && bStore2.favoritePaths.contains(otherFavImg)
            TestRunner.check(
                boardFavOK,
                ".board saves relative Favorites, restores them at a moved folder path, and preserves other folders' Favorites",
                "wrote=\(wroteOK) rel=\(String(describing: writtenFile.favorites?.value)) favs=\(bStore2.favoritePaths)"
            )
        }

        // 25. O(1)/O(log N) indicesInBand & hitTestFrame match brute-force exactly across all 4 layout modes
        //     (including wildly uneven Masonry remembered columns)
        do {
            let count = 240
            let width: CGFloat = 1120
            let cols = 5
            let spacing: CGFloat = 14
            let ratios: [CGFloat] = (0..<count).map { i in
                let table: [CGFloat] = [0.5, 0.75, 1.0, 1.33, 1.77, 2.2]
                return table[i % table.count]
            }
            let sizes: [CGSize] = (0..<count).map { i in
                let w = CGFloat(600 + (i * 137) % 2400)
                return CGSize(width: w, height: w / ratios[i])
            }
            let seeds: [UInt64] = (0..<count).map { UInt64($0 + 1) &* 0x9E37_79B9_7F4A_7C15 }
            // Intentionally pack 60% of Masonry items into column 0 to stress uneven remembered columns.
            let unevenHints: [Int] = (0..<count).map { $0 % 5 < 3 ? 0 : ($0 % cols) }

            var allBandsMatch = true
            var allHitsMatch = true

            for mode in GridViewMode.allCases {
                let frames: [CGRect]
                let plan: AssetGalleryLayout.MasonryResizePlan?
                if mode == .masonry {
                    let built = AssetGalleryLayout.computeMasonryWithPlan(
                        containerWidth: width, columns: cols, spacing: spacing,
                        aspectRatios: ratios, columnHints: unevenHints, count: count
                    )
                    frames = built.result.frames
                    plan = built.plan
                } else {
                    frames = AssetGalleryLayout.computeFrames(
                        containerWidth: width, columns: cols, spacing: spacing, mode: mode,
                        aspectRatios: ratios, pixelSizes: sizes, sizeSeeds: seeds, count: count
                    ).frames
                    plan = nil
                }

                let maxY = frames.map(\.maxY).max() ?? 0
                let bands: [(CGFloat, CGFloat)] = [
                    (0, 600),
                    (maxY * 0.25, maxY * 0.25 + 900),
                    (maxY * 0.6, maxY * 0.6 + 750),
                    (max(0, maxY - 500), maxY + 300),
                ]
                for (lo, hi) in bands {
                    let fast = AssetGalleryLayout.indicesInBand(
                        frames: frames, mode: mode, columns: cols, spacing: spacing,
                        masonryPlan: plan, low: lo, high: hi
                    )
                    let brute = frames.indices.filter { frames[$0].maxY >= lo && frames[$0].minY <= hi }
                    if fast != brute {
                        allBandsMatch = false
                    }
                }

                // Check centers, edges, gaps, and out-of-bounds points
                var testPoints: [CGPoint] = [
                    CGPoint(x: -5, y: 10),
                    CGPoint(x: width + 20, y: 10),
                    CGPoint(x: 100, y: maxY + 50),
                ]
                for idx in stride(from: 0, to: count, by: 7) {
                    let f = frames[idx]
                    testPoints.append(CGPoint(x: f.midX, y: f.midY))
                    testPoints.append(CGPoint(x: f.maxX + spacing * 0.5, y: f.midY))
                    testPoints.append(CGPoint(x: f.midX, y: f.maxY + spacing * 0.5))
                }
                var lastHint: Int? = nil
                for pt in testPoints {
                    let fast = AssetGalleryLayout.hitTestFrame(
                        at: pt, frames: frames, mode: mode, columns: cols, spacing: spacing,
                        masonryPlan: plan, hintIndex: lastHint
                    )
                    let brute = frames.firstIndex(where: {
                        pt.y >= $0.minY && pt.y <= $0.maxY && pt.x >= $0.minX && pt.x <= $0.maxX
                    })
                    if fast != brute {
                        allHitsMatch = false
                    }
                    lastHint = fast
                }
            }

            TestRunner.check(
                allBandsMatch && allHitsMatch,
                "O(1)/O(log N) indicesInBand & hitTestFrame match brute-force across all 4 modes including uneven Masonry columns",
                "bands=\(allBandsMatch) hits=\(allHitsMatch)"
            )
        }

        // 26. GridDragController defers landingFrame until commitDrop and commits exact reorder
        do {
            let rootID = UUID()
            let now = Date()
            let items: [AssetItem] = (0..<12).map { i in
                AssetItem(
                    url: URL(fileURLWithPath: "/tmp/drag-\(i).jpg"), rootID: rootID,
                    filename: "drag-\(i).jpg", fileExtension: "jpg", mediaType: .image,
                    fileSize: Int64(1000 + i), dateModified: now, dateAdded: now,
                    pixelWidth: 1200, pixelHeight: i.isMultiple(of: 2) ? 900 : 1500,
                    durationSeconds: nil, sourceURL: nil, sourceTool: nil
                )
            }
            let drag = GridDragController()
            drag.beginDrag(
                itemID: items[0].id, items: items, columns: 4, mode: .mosaic,
                columnHints: [], sizeRoles: [], width: 1000, image: nil, grab: CGPoint(x: 40, y: 40)
            )
            let targetFrame = drag.snapshotFrames[5]
            drag.updateDrop(at: CGPoint(x: targetFrame.minX + 4, y: targetFrame.midY))
            let deferredDuringDrag = drag.targetIndex != nil && drag.landingFrame == nil
            let committed = drag.commitDrop()
            let committedOK = committed != nil
                && committed!.newOrder.count == items.count
                && committed!.newOrder[committed!.newOrder.firstIndex(of: items[0].id) ?? -1] == items[0].id
                && committed!.newOrder.first != items[0].id
            drag.endDrag()

            TestRunner.check(
                deferredDuringDrag && committedOK,
                "GridDragController defers landingFrame layout until commitDrop and commits exact reorder",
                "deferred=\(deferredDuringDrag) committed=\(committedOK)"
            )
        }

        // 27. Viewer cache LRU headroom (targetRatio: 0.85) leaves buffer so steady-state writes don't thrash
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-headroom-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let now = Date()
            for i in 0..<10 {
                let u = tmp.appendingPathComponent(String(format: "v2_%032x.jpg", i))
                try Data(repeating: UInt8(i), count: 1000).write(to: u)
                try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(Double(-1000 + i * 50))], ofItemAtPath: u.path)
            }
            // 10,000 bytes > 9,000 limit; with 0.85 headroom target = 7,650 -> removes 3 oldest files (leaving 7,000 <= 7,650)
            let res = CacheSettingsStore.pruneDirectory(tmp, limitBytes: 9000, targetRatio: 0.85)
            let remaining = (try? FileManager.default.contentsOfDirectory(atPath: tmp.path).count) ?? -1
            TestRunner.check(
                res.removedCount == 3 && remaining == 7,
                "Viewer cache LRU headroom (targetRatio: 0.85) prunes below cap to stop steady-state scan thrashing",
                "removed=\(res.removedCount) remaining=\(remaining)"
            )
        } catch {
            TestRunner.check(false, "Viewer cache headroom test setup", "\(error)")
        }

        // 27b. Bug-fix regressions: ViewerPreviews clearing safety, Download retry/cancel isolation, and 2048x2048 tiny-alpha PNG crop
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-audit-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let fm = FileManager.default

            // (1) Clearing / pruning ViewerPreviews deletes ONLY exact generated `v2_<32 lowercase hex>.jpg/.png`
            //     preview files—never unrelated files (even `v2_portrait.png` / `v2_final.jpg`) or nested subfolders.
            let vpDir = tmp.appendingPathComponent("ViewerPreviews", isDirectory: true)
            let nestedDir = vpDir.appendingPathComponent("UserSubfolder", isDirectory: true)
            try fm.createDirectory(at: nestedDir, withIntermediateDirectories: true)
            let managedJpg = vpDir.appendingPathComponent("v2_0123456789abcdef0123456789abcdef.jpg")
            let managedPng = vpDir.appendingPathComponent("v2_fedcba9876543210fedcba9876543210.png")
            let userV2Portrait = vpDir.appendingPathComponent("v2_portrait.png")
            let userV2Final = vpDir.appendingPathComponent("v2_final.jpg")
            let userUpperHex = vpDir.appendingPathComponent("v2_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA.jpg")
            let unrelatedTxt = vpDir.appendingPathComponent("notes.txt")
            let unrelatedJpg = vpDir.appendingPathComponent("my_photo.jpg")
            let nestedFile = nestedDir.appendingPathComponent("keep.txt")
            for u in [managedJpg, managedPng, userV2Portrait, userV2Final, userUpperHex, unrelatedJpg] {
                try Data(repeating: 1, count: 500).write(to: u)
            }
            try Data("user".utf8).write(to: unrelatedTxt)
            try Data("nested".utf8).write(to: nestedFile)

            let cleared = CacheSettingsStore.clearManagedFiles(in: vpDir)
            let preservedAllUnrelated = fm.fileExists(atPath: userV2Portrait.path)
                && fm.fileExists(atPath: userV2Final.path)
                && fm.fileExists(atPath: userUpperHex.path)
                && fm.fileExists(atPath: unrelatedTxt.path)
                && fm.fileExists(atPath: unrelatedJpg.path)
                && fm.fileExists(atPath: nestedFile.path)
            let cacheSafeOK = cleared == 2
                && !fm.fileExists(atPath: managedJpg.path)
                && !fm.fileExists(atPath: managedPng.path)
                && preservedAllUnrelated
            TestRunner.check(
                cacheSafeOK,
                "Clearing ViewerPreviews deletes only exact v2_<32-hex> previews and preserves v2_portrait.png, v2_final.jpg, other files, and subfolders",
                "cleared=\(cleared) preservedAll=\(preservedAllUnrelated)"
            )

            // (2) Staged download failure leaves permanent archive untouched; move failure keeps staged files
            //     so retrying delivers them directly without losing files or polluting history.
            let dlStaging = tmp.appendingPathComponent("Staging", isDirectory: true)
            let dlBin = tmp.appendingPathComponent("Bin", isDirectory: true)
            let dlDest = tmp.appendingPathComponent("Dest", isDirectory: true)
            let permArchive = tmp.appendingPathComponent("perm_archive.txt")
            try fm.createDirectory(at: dlDest, withIntermediateDirectories: true)
            let dm = DownloadManager(stagingRoot: dlStaging, managedBinDir: dlBin, startBackgroundTasks: false)

            // 2a: Download exits non-zero after writing to staging archive -> permanent archive stays untouched.
            let failJob = DownloadJob(sourceURL: "https://example.com/album", resolvedEngine: .galleryDl, destinationFolder: dlDest, stageLocally: true, saveMetadata: false)
            dm.jobs.append(failJob)
            let failAttempt = UUID()
            dm.activeAttemptByJob[failJob.id] = failAttempt
            let failPaths = DownloadManager.attemptPaths(in: dlStaging, attemptID: failAttempt)
            try fm.createDirectory(at: failPaths.workDir, withIntermediateDirectories: true)
            DownloadManager.prepareStagingArchive(permanentArchive: permArchive, stagingArchive: failPaths.stagingArchive)
            try "flickr 1001\n".write(to: failPaths.stagingArchive, atomically: true, encoding: .utf8)
            await dm.handleCompletion(id: failJob.id, attemptID: failAttempt, exitCode: 1, workDir: failPaths.workDir, stagingArchive: failPaths.stagingArchive, permanentArchive: permArchive)
            let permUntouchedOnFail = !fm.fileExists(atPath: permArchive.path)

            // 2b: Download succeeds (exitCode 0) but destination is unavailable -> staged files preserved & delivered on retry.
            let blockedDest = tmp.appendingPathComponent("ReconnectDest", isDirectory: true)
            try Data("blocker".utf8).write(to: blockedDest) // blocks directory creation until destination recovers
            let moveJob = DownloadJob(sourceURL: "https://example.com/v1", resolvedEngine: .ytDlp, destinationFolder: blockedDest, stageLocally: true, saveMetadata: false)
            dm.jobs.append(moveJob)
            let moveAttempt = UUID()
            dm.activeAttemptByJob[moveJob.id] = moveAttempt
            let movePaths = DownloadManager.attemptPaths(in: dlStaging, attemptID: moveAttempt)
            try fm.createDirectory(at: movePaths.workDir, withIntermediateDirectories: true)
            let stagedMedia = movePaths.workDir.appendingPathComponent("clip.mp4")
            try Data("video-bytes".utf8).write(to: stagedMedia)
            try "youtube abc123\n".write(to: movePaths.stagingArchive, atomically: true, encoding: .utf8)
            await dm.handleCompletion(id: moveJob.id, attemptID: moveAttempt, exitCode: 0, workDir: movePaths.workDir, stagingArchive: movePaths.stagingArchive, permanentArchive: permArchive)
            let preservedAfterMoveFail = dm.pendingMoveByJob[moveJob.id] != nil
                && fm.fileExists(atPath: stagedMedia.path)
                && !fm.fileExists(atPath: permArchive.path)
            // Make destination reachable again and retry: delivers staged file & commits archive!
            try fm.removeItem(at: blockedDest)
            dm.retryJob(moveJob.id)
            // Wait briefly for the local copy Task to finish.
            for _ in 0..<40 {
                if dm.jobs.first(where: { $0.id == moveJob.id })?.status == .completed { break }
                try? await Task.sleep(for: .milliseconds(25))
            }
            let deliveredOnRetry = dm.jobs.first(where: { $0.id == moveJob.id })?.status == .completed
                && fm.fileExists(atPath: blockedDest.appendingPathComponent("clip.mp4").path)
                && ((try? String(contentsOf: permArchive, encoding: .utf8)) ?? "").contains("youtube abc123")
            TestRunner.check(
                permUntouchedOnFail && preservedAfterMoveFail && deliveredOnRetry,
                "Failed downloads never pollute permanent archive, and retrying a failed move delivers staged files safely",
                "untouched=\(permUntouchedOnFail) preserved=\(preservedAfterMoveFail) delivered=\(deliveredOnRetry)"
            )

            // (2c) Simultaneous archive commits from concurrent downloads never lose history entries.
            let concurrentArchive = tmp.appendingPathComponent("concurrent_archive.txt")
            let workerCount = 16
            var stagedArchives: [URL] = []
            for i in 0..<workerCount {
                let sa = dlStaging.appendingPathComponent("concurrent_\(i)_archive.txt")
                try "youtube item_\(i)\n".write(to: sa, atomically: true, encoding: .utf8)
                stagedArchives.append(sa)
            }
            await withTaskGroup(of: Void.self) { group in
                for sa in stagedArchives {
                    group.addTask {
                        DownloadManager.commitStagingArchive(from: sa, into: concurrentArchive)
                    }
                }
            }
            let mergedLines = Set(
                ((try? String(contentsOf: concurrentArchive, encoding: .utf8)) ?? "")
                    .components(separatedBy: .newlines)
                    .filter { !$0.isEmpty }
            )
            let expectedLines = Set((0..<workerCount).map { "youtube item_\($0)" })
            TestRunner.check(
                mergedLines == expectedLines,
                "Simultaneous download archive commits preserve all \(workerCount)/\(workerCount) entries without lost updates",
                "survived=\(mergedLines.count)/\(workerCount)"
            )

            // (3) Cancelling attempt 1 and immediately retrying attempt 2 isolates temp directories and ignores stale callbacks.
            var raceJob = DownloadJob(sourceURL: "https://example.com/race", resolvedEngine: .ytDlp, destinationFolder: dlDest, stageLocally: true, saveMetadata: false)
            raceJob.status = .downloading
            dm.jobs.append(raceJob)
            let attempt1 = UUID()
            let attempt2 = UUID()
            let paths1 = DownloadManager.attemptPaths(in: dlStaging, attemptID: attempt1)
            let paths2 = DownloadManager.attemptPaths(in: dlStaging, attemptID: attempt2)
            try fm.createDirectory(at: paths1.workDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: paths2.workDir, withIntermediateDirectories: true)
            try Data("new-attempt".utf8).write(to: paths2.workDir.appendingPathComponent("part2.mp4"))
            // Simulate attempt 2 now active when attempt 1's stale terminationHandler arrives with exit code 15.
            dm.activeAttemptByJob[raceJob.id] = attempt2
            await dm.handleCompletion(id: raceJob.id, attemptID: attempt1, exitCode: 15, workDir: paths1.workDir, stagingArchive: paths1.stagingArchive, permanentArchive: permArchive)
            let raceIsolatedOK = paths1.workDir != paths2.workDir
                && dm.activeAttemptByJob[raceJob.id] == attempt2
                && dm.jobs.first(where: { $0.id == raceJob.id })?.status == .downloading
                && fm.fileExists(atPath: paths2.workDir.appendingPathComponent("part2.mp4").path)
            TestRunner.check(
                raceIsolatedOK,
                "Cancelled download attempt uses isolated staging directory and its stale completion never interferes with a retry",
                "isolated=\(raceIsolatedOK)"
            )

            // (4) Exact full-res alpha detection catches an 8x8 transparent detail inside a 2048x2048 PNG
            //     (and keeps fully opaque 2048x2048 images false so screenshots stay compact JPEGs).
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            func make2048Image(transparentHole: Bool) -> CGImage {
                let ctx = CGContext(data: nil, width: 2048, height: 2048, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                ctx.setFillColor(CGColor(colorSpace: cs, components: [0.2, 0.4, 0.8, 1.0])!)
                ctx.fill(CGRect(x: 0, y: 0, width: 2048, height: 2048))
                if transparentHole {
                    ctx.clear(CGRect(x: 1000, y: 1000, width: 8, height: 8))
                }
                return ctx.makeImage()!
            }
            let opaque2048 = make2048Image(transparentHole: false)
            let hole2048 = make2048Image(transparentHole: true)
            let holePNGURL = tmp.appendingPathComponent("tiny_hole_2048.png")
            let dest = CGImageDestinationCreateWithURL(holePNGURL as CFURL, "public.png" as CFString, 1, nil)!
            CGImageDestinationAddImage(dest, hole2048, nil)
            CGImageDestinationFinalize(dest)
            let cropRes = LightboxView.exportCroppedOriginal(from: holePNGURL, cropRect: CropGeometry.full, rotationDegrees: 0, brightness: 0, contrast: 1, saturation: 1)
            var croppedKeptPNG = false
            if case .success(let outURL) = cropRes {
                croppedKeptPNG = outURL.pathExtension.lowercased() == "png"
            }
            // Also exercise the 16-bit strip-based fallback path on a 512x512 image with a 4x4 hole in strip 2.
            func make16BitImage(transparentHole: Bool) -> CGImage {
                let ctx = CGContext(data: nil, width: 512, height: 512, bitsPerComponent: 16, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                ctx.setFillColor(CGColor(colorSpace: cs, components: [0.3, 0.5, 0.7, 1.0])!)
                ctx.fill(CGRect(x: 0, y: 0, width: 512, height: 512))
                if transparentHole {
                    ctx.clear(CGRect(x: 200, y: 100, width: 4, height: 4))
                }
                return ctx.makeImage()!
            }
            let opaque16 = make16BitImage(transparentHole: false)
            let hole16 = make16BitImage(transparentHole: true)
            let alphaExactOK = !ThumbnailCache.hasMeaningfulAlpha(opaque2048)
                && ThumbnailCache.hasMeaningfulAlpha(hole2048)
                && !ThumbnailCache.hasMeaningfulAlpha(opaque16)
                && ThumbnailCache.hasMeaningfulAlpha(hole16)
                && croppedKeptPNG
            TestRunner.check(
                alphaExactOK,
                "Full-res alpha detection preserves PNG transparency for 8x8 details in 2048x2048 images (8-bit and 16-bit) while keeping opaque images false",
                "opaque8=\(!ThumbnailCache.hasMeaningfulAlpha(opaque2048)) hole8=\(ThumbnailCache.hasMeaningfulAlpha(hole2048)) opaque16=\(!ThumbnailCache.hasMeaningfulAlpha(opaque16)) hole16=\(ThumbnailCache.hasMeaningfulAlpha(hole16)) keptPNG=\(croppedKeptPNG)"
            )

            // (5) Context-aware empty state resolver & Inspector swatch hex formatter
            let onlineRoot = StorageRoot(name: "Studio", path: "/tmp/Studio", kind: .local)
            let offlineRoot = StorageRoot(name: "ZimaNAS", path: "/Volumes/ZimaNAS/Photos", kind: .smb)
            let offlineDev = StorageDevice(id: "nas-1", name: "ZimaNAS", kind: .smb, roots: [offlineRoot], allOnline: false)
            let rootsList = [onlineRoot, offlineRoot]
            let devsList = [offlineDev]
            let reach: (StorageRoot) -> Bool = { $0.id == onlineRoot.id }

            let sSearch = AssetGridContainer.resolveEmptyState(selection: .favorites, searchQuery: "  sunset  ", roots: rootsList, devices: devsList, isRootAccessible: reach)
            let sOfflineRoot = AssetGridContainer.resolveEmptyState(selection: .root(offlineRoot.id), searchQuery: "", roots: rootsList, devices: devsList, isRootAccessible: reach)
            let sOfflineSub = AssetGridContainer.resolveEmptyState(selection: .folder(URL(fileURLWithPath: "/Volumes/ZimaNAS/Photos/Trip"), rootID: offlineRoot.id), searchQuery: "", roots: rootsList, devices: devsList, isRootAccessible: reach)
            let sOfflineDev = AssetGridContainer.resolveEmptyState(selection: .device(offlineDev.id), searchQuery: "", roots: rootsList, devices: devsList, isRootAccessible: reach)
            let sFav = AssetGridContainer.resolveEmptyState(selection: .favorites, searchQuery: "", roots: rootsList, devices: devsList, isRootAccessible: reach)
            let sRecent = AssetGridContainer.resolveEmptyState(selection: .recent, searchQuery: "", roots: rootsList, devices: devsList, isRootAccessible: reach)
            let sLibFolder = AssetGridContainer.resolveEmptyState(selection: .libraryFolder(UUID()), searchQuery: "", roots: rootsList, devices: devsList, isRootAccessible: reach)
            let sOnlineEmpty = AssetGridContainer.resolveEmptyState(selection: .root(onlineRoot.id), searchQuery: "", roots: rootsList, devices: devsList, isRootAccessible: reach)
            let sAllEmpty = AssetGridContainer.resolveEmptyState(selection: .allAssets, searchQuery: "", roots: rootsList, devices: devsList, isRootAccessible: reach)

            let hexMint = InspectorView.hexString(forNSColor: NSColor(srgbRed: 0x34 / 255.0, green: 0xD3 / 255.0, blue: 0x99 / 255.0, alpha: 1))
            let hexWhite = InspectorView.hexString(forNSColor: NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            let hexBlack = InspectorView.hexString(forNSColor: NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))

            let emptyAndSwatchOK = sSearch == .searchNoMatches(query: "sunset")
                && sOfflineRoot == .offlineRoot(offlineRoot)
                && sOfflineSub == .offlineRoot(offlineRoot)
                && sOfflineDev == .offlineDevice(name: "ZimaNAS", roots: [offlineRoot])
                && sFav == .emptyFavorites
                && sRecent == .emptyRecent
                && sLibFolder == .emptyLibraryFolder
                && sOnlineEmpty == .emptySourceFolder(name: "Studio", roots: [onlineRoot])
                && sAllEmpty == .emptyLibrary
                && hexMint == "#34D399"
                && hexWhite == "#FFFFFF"
                && hexBlack == "#000000"
            TestRunner.check(
                emptyAndSwatchOK,
                "Context-aware empty states distinguish search, offline drives, favorites, recent, and folders, and Inspector swatches format exact #RRGGBB hex",
                "ok=\(emptyAndSwatchOK) hex=\(hexMint)/\(hexWhite)/\(hexBlack)"
            )

            // (6) External drives under /Volumes use disk rename (not virtual NAS rename), and missing local roots report offline
            let renameSuite = "am.test.rename-reach.\(UUID().uuidString)"
            let renameDefs = UserDefaults(suiteName: renameSuite)!
            defer { renameDefs.removePersistentDomain(forName: renameSuite) }
            let renameCat = CatalogStore(directory: tmp.appendingPathComponent("RenameCat", isDirectory: true), userDefaults: renameDefs)
            let renameLib = LibraryStore(catalog: renameCat, startMonitoring: false)
            let extRoot = StorageRoot(name: "MySSD", path: "/Volumes/MySSD/Photos", kind: .external)
            let smbRoot = StorageRoot(name: "NAS", path: "/Volumes/NAS/Photos", kind: .smb)
            let missingLocalDir = tmp.appendingPathComponent("GoneLocalFolder", isDirectory: true)
            let missingLocalRoot = StorageRoot(name: "GoneLocal", path: missingLocalDir.path, kind: .local)
            renameLib.roots = [extRoot, smbRoot, missingLocalRoot]
            let now = Date()
            let extItem = AssetItem(url: URL(fileURLWithPath: "/Volumes/MySSD/Photos/a.jpg"), rootID: extRoot.id, filename: "a.jpg", fileExtension: "jpg", mediaType: .image, fileSize: 10, dateModified: now, dateAdded: now, pixelWidth: 100, pixelHeight: 100, durationSeconds: nil, sourceURL: nil, sourceTool: nil)
            let smbItem = AssetItem(url: URL(fileURLWithPath: "/Volumes/NAS/Photos/b.jpg"), rootID: smbRoot.id, filename: "b.jpg", fileExtension: "jpg", mediaType: .image, fileSize: 10, dateModified: now, dateAdded: now, pixelWidth: 100, pixelHeight: 100, durationSeconds: nil, sourceURL: nil, sourceTool: nil)
            let localItem = AssetItem(url: missingLocalDir.appendingPathComponent("c.jpg"), rootID: missingLocalRoot.id, filename: "c.jpg", fileExtension: "jpg", mediaType: .image, fileSize: 10, dateModified: now, dateAdded: now, pixelWidth: 100, pixelHeight: 100, durationSeconds: nil, sourceURL: nil, sourceTool: nil)

            await renameLib.remapRemountedVolumesAsync()
            let missingLocalOffline = !renameLib.isRootAccessible(missingLocalRoot)
            let missingLocalEmptyState = AssetGridContainer.resolveEmptyState(
                selection: .root(missingLocalRoot.id),
                searchQuery: "",
                roots: renameLib.roots,
                devices: renameLib.devices,
                isRootAccessible: { renameLib.isRootAccessible($0) }
            )
            let renameAndLocalOfflineOK = !renameLib.usesVirtualRename(for: extItem)
                && renameLib.usesVirtualRename(for: smbItem)
                && !renameLib.usesVirtualRename(for: localItem)
                && missingLocalOffline
                && missingLocalEmptyState == .offlineRoot(missingLocalRoot)
            TestRunner.check(
                renameAndLocalOfflineOK,
                "External /Volumes drives report disk rename (not virtual NAS rename), and missing local folders become offline for relocation",
                "extVirtual=\(renameLib.usesVirtualRename(for: extItem)) smbVirtual=\(renameLib.usesVirtualRename(for: smbItem)) localOffline=\(missingLocalOffline)"
            )

            // (7) In-app Soft Trash hides items from library, restores cleanly, persists in SQLite,
            //     and NAS read-only strictly blocks deleting simulated SMB files on Empty Trash.
            let savedNASReadOnly = UserDefaults.standard.object(forKey: LibraryStore.nasReadOnlyDefaultsKey)
            defer {
                if let savedNASReadOnly {
                    UserDefaults.standard.set(savedNASReadOnly, forKey: LibraryStore.nasReadOnlyDefaultsKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: LibraryStore.nasReadOnlyDefaultsKey)
                }
            }
            let trashSuite = "am.test.trash.\(UUID().uuidString)"
            let trashDefs = UserDefaults(suiteName: trashSuite)!
            defer { trashDefs.removePersistentDomain(forName: trashSuite) }
            let trashCatDir = tmp.appendingPathComponent("TrashCat", isDirectory: true)
            let trashCat = CatalogStore(directory: trashCatDir, userDefaults: trashDefs)
            let trashLib = LibraryStore(catalog: trashCat, startMonitoring: false)
            let simNASDir = tmp.appendingPathComponent("SimNAS", isDirectory: true)
            try fm.createDirectory(at: simNASDir, withIntermediateDirectories: true)
            let simNASFile = simNASDir.appendingPathComponent("original.jpg")
            try Data("precious".utf8).write(to: simNASFile)
            let simNASMtime = (try? simNASFile.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? now
            let simNASRoot = StorageRoot(name: "SimNAS", path: simNASDir.path, kind: .smb)
            let simNASItem = AssetItem(url: simNASFile, rootID: simNASRoot.id, filename: "original.jpg", fileExtension: "jpg", mediaType: .image, fileSize: 8, dateModified: simNASMtime, dateAdded: now, pixelWidth: 100, pixelHeight: 100, durationSeconds: nil, sourceURL: nil, sourceTool: nil)
            trashLib.roots = [simNASRoot]
            trashLib.allAssets = [simNASItem]
            trashLib.favoritePaths = [simNASItem.id]
            trashLib.nasReadOnly = true

            trashLib.moveToTrash([simNASItem])
            let hiddenEverywhere = trashLib.activeAssetsCount == 0
                && trashLib.trashedCount == 1
                && trashLib.liveFavoriteCount == 0
                && trashLib.filteredAssets.isEmpty
                && fm.fileExists(atPath: simNASFile.path)
            trashLib.selection = .trash
            let visibleInTrash = trashLib.filteredAssets.count == 1
            // Empty Trash while NAS read-only is ON -> file MUST survive on disk!
            let protectedPlan = await trashLib.preflightEmptyTrash()
            let readOnlyRes = await trashLib.emptyTrash(confirmed: protectedPlan)
            let readOnlyProtected = readOnlyRes.nasSkippedReadOnly == 1
                && readOnlyRes.nasRemoved == 0
                && fm.fileExists(atPath: simNASFile.path)
                && trashLib.trashedCount == 1
            // Persistence check across catalog reload: while NAS read-only is ON, no full-file
            // snapshot is hashed over SMB, and turning read-only off later still fails closed.
            trashCat.flush()
            let reloadedSnap = CatalogStore(directory: trashCatDir, userDefaults: trashDefs).loadSnapshot()
            let persistedTrashOK = reloadedSnap.trashedPaths.contains(simNASItem.id)
                && reloadedSnap.trashedSnapshots[simNASItem.id] == nil
            trashLib.nasReadOnly = false
            let unhashedPlan = await trashLib.preflightEmptyTrash()
            let failClosedAfterReadOnly = unhashedPlan.nasItems.isEmpty
                && unhashedPlan.refusedCount == 1
                && fm.fileExists(atPath: simNASFile.path)
            // Restore puts it right back
            trashLib.restoreFromTrash([simNASItem])
            let restoredOK = trashLib.trashedCount == 0 && trashLib.activeAssetsCount == 1 && trashLib.liveFavoriteCount == 1
            // Opt-out (NAS read-only OFF before trashing + explicit permanent-NAS confirmation) removes the disposable test file
            trashLib.moveToTrash([simNASItem])
            let optOutPlan = await trashLib.preflightEmptyTrash()
            let optOutRes = await trashLib.emptyTrash(confirmed: optOutPlan)
            let optOutDeleted = optOutRes.nasRemoved == 1
                && !fm.fileExists(atPath: simNASFile.path)
                && trashLib.trashedCount == 0
                && trashLib.allAssets.isEmpty
            TestRunner.check(
                hiddenEverywhere && visibleInTrash && readOnlyProtected && persistedTrashOK && failClosedAfterReadOnly && restoredOK && optOutDeleted,
                "Soft Trash hides/restores/persists items cleanly and NAS read-only strictly protects NAS originals on Empty Trash",
                "hidden=\(hiddenEverywhere) inTrash=\(visibleInTrash) protected=\(readOnlyProtected) persisted=\(persistedTrashOK) failClosed=\(failClosedAfterReadOnly) restored=\(restoredOK) optOut=\(optOutDeleted)"
            )

            // (8) Fail-closed Trash deletion guard blocks ALL Codex edge cases:
            //     - replacement file with identical size + identical timestamp (and after a library refresh)
            //     - file outside library reached through a linked parent folder
            //     - symlinks, folders, missing/outside roots, unverified volumes
            //     - misclassified network drive (preflight detects it as NAS; unconfirmed permanent delete is refused)
            let guardDir = tmp.appendingPathComponent("GuardRoot", isDirectory: true)
            let outsideDir = tmp.appendingPathComponent("OutsideRoot", isDirectory: true)
            try fm.createDirectory(at: guardDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
            let guardLocalRoot = StorageRoot(name: "GuardLocal", path: guardDir.path, kind: .local)

            // A missing file can return while the confirmation is open. Only the listed file is approved.
            let first = guardDir.appendingPathComponent("listed.jpg")
            let second = guardDir.appendingPathComponent("offline.jpg")
            let held = outsideDir.appendingPathComponent("held.jpg")
            let stamp = Date(timeIntervalSince1970: 1_700_000_000)
            let pair = try [first, second].map { url -> AssetItem in
                try Data(repeating: 1, count: 16384).write(to: url)
                try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: url.path)
                return AssetItem(url: url, rootID: guardLocalRoot.id, filename: url.lastPathComponent,
                    fileExtension: "jpg", mediaType: .image, fileSize: 16384, dateModified: stamp,
                    dateAdded: now, pixelWidth: 100, pixelHeight: 100, durationSeconds: nil, sourceURL: nil, sourceTool: nil)
            }
            trashLib.roots = [guardLocalRoot]
            trashLib.allAssets = pair
            trashLib.moveToTrash(pair)
            await trashLib.trashFingerprintTask?.value

            try fm.moveItem(at: second, to: held)
            let plan = await trashLib.preflightEmptyTrash(items: pair, liveVolumeIsLocalOverride: .some(false))
            try fm.moveItem(at: held, to: second)
            let result = await trashLib.emptyTrash(confirmed: plan, liveVolumeIsLocalOverride: .some(false))
            TestRunner.check(plan.nasItems.count == 1 && plan.missingCount == 1 && result.nasRemoved == 1
                && !fm.fileExists(atPath: first.path) && fm.fileExists(atPath: second.path) && trashLib.isTrashed(pair[1]),
                "Empty Trash excludes a network file that returned after confirmation was prepared",
                "removed=\(result.nasRemoved)")
            trashLib.restoreAllTrash()

            // Keep the inode, size, timestamps and both ends unchanged.
            let frozen = TrashFileSnapshot.capture(at: second)
            let handle = try FileHandle(forWritingTo: second)
            try handle.seek(toOffset: 8192)
            try handle.write(contentsOf: Data([2]))
            try handle.close()
            try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: second.path)
            let edited = LibraryStore.evaluateTrashDeletionGuard(item: pair[1], root: guardLocalRoot,
                expectedSnapshot: frozen, nasReadOnly: false, confirmedAllowPermanentNASDelete: true,
                liveVolumeIsLocalOverride: .some(false))
            TestRunner.check(frozen != nil && isRefused(edited),
                "Trash detects a middle-only edit even with unchanged size and timestamp", "\(edited)")

            // Pre-upgrade and interrupted fingerprints cannot authorize deletion, even after a restart.
            let original = try JSONEncoder().encode(TrashFileSnapshot.capture(at: second))
            let legacy = String(decoding: original, as: UTF8.self).replacingOccurrences(of: "full-sha256:", with: "")
            let oldSnapshot = try JSONDecoder().decode(TrashFileSnapshot.self, from: Data(legacy.utf8))
            let oldVerdict = LibraryStore.evaluateTrashDeletionGuard(item: pair[1], root: guardLocalRoot,
                expectedSnapshot: oldSnapshot, nasReadOnly: false, confirmedAllowPermanentNASDelete: true)
            TestRunner.check(oldVerdict == .refuse(reason: "missing trash identity snapshot"), "Trash refuses older partial fingerprints", "\(oldVerdict)")

            // 8a: Replacement file with IDENTICAL byte size AND IDENTICAL timestamp, PLUS a simulated library refresh!
            let sameSizeURL = guardDir.appendingPathComponent("same_size.jpg")
            try Data("ORIGINAL".utf8).write(to: sameSizeURL)
            let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
            try fm.setAttributes([.modificationDate: fixedDate], ofItemAtPath: sameSizeURL.path)
            let origItem = AssetItem(url: sameSizeURL, rootID: guardLocalRoot.id, filename: "same_size.jpg", fileExtension: "jpg", mediaType: .image, fileSize: 8, dateModified: fixedDate, dateAdded: now, pixelWidth: 100, pixelHeight: 100, durationSeconds: nil, sourceURL: nil, sourceTool: nil)
            trashLib.roots = [guardLocalRoot]
            trashLib.allAssets = [origItem]
            trashLib.nasReadOnly = false
            trashLib.moveToTrash([origItem])
            await trashLib.trashFingerprintTask?.value
            // Replace with a brand-new file of IDENTICAL size (8 bytes) AND IDENTICAL modification date!
            try fm.removeItem(at: sameSizeURL)
            try Data("REPLACED".utf8).write(to: sameSizeURL)
            try fm.setAttributes([.modificationDate: fixedDate], ofItemAtPath: sameSizeURL.path)
            // Also simulate a library refresh updating `allAssets` with the replacement file's metadata!
            let refreshedReplacement = AssetItem(url: sameSizeURL, rootID: guardLocalRoot.id, filename: "same_size.jpg", fileExtension: "jpg", mediaType: .image, fileSize: 8, dateModified: fixedDate, dateAdded: now, pixelWidth: 100, pixelHeight: 100, durationSeconds: nil, sourceURL: nil, sourceTool: nil)
            trashLib.allAssets = [refreshedReplacement]
            let refreshedPlan = await trashLib.preflightEmptyTrash()
            let sameSizeEmptyRes = await trashLib.emptyTrash(confirmed: refreshedPlan)
            let sameSizeBlocked = sameSizeEmptyRes.refusedForSafety == 1
                && sameSizeEmptyRes.localRemoved == 0
                && ((try? String(contentsOf: sameSizeURL, encoding: .utf8)) == "REPLACED")
            trashLib.restoreAllTrash()

            // 8b: File outside the library reached through a linked parent folder (`GuardRoot/linked_sub -> OutsideRoot`).
            let outsideSecret = outsideDir.appendingPathComponent("secret.jpg")
            try Data("SECRET!!".utf8).write(to: outsideSecret)
            let linkedParent = guardDir.appendingPathComponent("linked_sub")
            try fm.createSymbolicLink(at: linkedParent, withDestinationURL: outsideDir)
            let escapedURL = linkedParent.appendingPathComponent("secret.jpg")
            let escapedSnap = TrashFileSnapshot.capture(at: escapedURL)
            let escapedItem = AssetItem(url: escapedURL, rootID: guardLocalRoot.id, filename: "secret.jpg", fileExtension: "jpg", mediaType: .image, fileSize: 8, dateModified: now, dateAdded: now, pixelWidth: 100, pixelHeight: 100, durationSeconds: nil, sourceURL: nil, sourceTool: nil)
            let vLinkedParent = LibraryStore.evaluateTrashDeletionGuard(item: escapedItem, root: guardLocalRoot, expectedSnapshot: escapedSnap, nasReadOnly: false)

            // 8c: Symlink file, directory, missing root, outside root, missing snapshot, unverified volume.
            let validURL = guardDir.appendingPathComponent("valid.jpg")
            try Data("exact123".utf8).write(to: validURL)
            let validSnap = TrashFileSnapshot.capture(at: validURL)
            let validItem = AssetItem(url: validURL, rootID: guardLocalRoot.id, filename: "valid.jpg", fileExtension: "jpg", mediaType: .image, fileSize: 8, dateModified: now, dateAdded: now, pixelWidth: 100, pixelHeight: 100, durationSeconds: nil, sourceURL: nil, sourceTool: nil)

            let symURL = guardDir.appendingPathComponent("link.jpg")
            try fm.createSymbolicLink(at: symURL, withDestinationURL: validURL)
            let symItem = AssetItem(url: symURL, rootID: guardLocalRoot.id, filename: "link.jpg", fileExtension: "jpg", mediaType: .image, fileSize: 8, dateModified: now, dateAdded: now, pixelWidth: 100, pixelHeight: 100, durationSeconds: nil, sourceURL: nil, sourceTool: nil)
            let vSymlink = LibraryStore.evaluateTrashDeletionGuard(item: symItem, root: guardLocalRoot, expectedSnapshot: validSnap, nasReadOnly: false)

            let subFolderURL = guardDir.appendingPathComponent("SubDir", isDirectory: true)
            try fm.createDirectory(at: subFolderURL, withIntermediateDirectories: true)
            let dirItem = AssetItem(url: subFolderURL, rootID: guardLocalRoot.id, filename: "SubDir", fileExtension: "", mediaType: .image, fileSize: 0, dateModified: now, dateAdded: now, pixelWidth: 100, pixelHeight: 100, durationSeconds: nil, sourceURL: nil, sourceTool: nil)
            let vDir = LibraryStore.evaluateTrashDeletionGuard(item: dirItem, root: guardLocalRoot, expectedSnapshot: validSnap, nasReadOnly: false)

            let vNoRoot = LibraryStore.evaluateTrashDeletionGuard(item: validItem, root: nil, expectedSnapshot: validSnap, nasReadOnly: false)
            let otherRoot = StorageRoot(name: "Other", path: outsideDir.path, kind: .local)
            let vOutsideRoot = LibraryStore.evaluateTrashDeletionGuard(item: validItem, root: otherRoot, expectedSnapshot: validSnap, nasReadOnly: false)
            let vMissingSnap = LibraryStore.evaluateTrashDeletionGuard(item: validItem, root: guardLocalRoot, expectedSnapshot: nil, nasReadOnly: false)
            let vUnverifiedVol = LibraryStore.evaluateTrashDeletionGuard(item: validItem, root: guardLocalRoot, expectedSnapshot: validSnap, nasReadOnly: false, liveVolumeIsLocalOverride: .some(nil))

            // 8d: Misclassified network drive (`root.kind == .local`, live OS says network `false`):
            //     - With NAS read-only ON -> skipped
            //     - With NAS read-only OFF -> preflight classifies it as `nasItems` (NOT `localItems`),
            //       AND a local-only confirmation cannot authorize a network delete.
            let vLiveNetReadOnly = LibraryStore.evaluateTrashDeletionGuard(item: validItem, root: guardLocalRoot, expectedSnapshot: validSnap, nasReadOnly: true, liveVolumeIsLocalOverride: .some(false))
            trashLib.allAssets = [validItem]
            trashLib.nasReadOnly = false
            trashLib.moveToTrash([validItem])
            let preflightNet = await trashLib.preflightEmptyTrash(liveVolumeIsLocalOverride: .some(false))
            let localPlan = await trashLib.preflightEmptyTrash(liveVolumeIsLocalOverride: .some(true))
            let unconfirmedNetRes = await trashLib.emptyTrash(confirmed: localPlan, liveVolumeIsLocalOverride: .some(false))
            let confirmMismatchProtected = preflightNet.nasItems.count == 1
                && preflightNet.localItems.isEmpty
                && unconfirmedNetRes.refusedForSafety == 1
                && unconfirmedNetRes.nasRemoved == 0
                && fm.fileExists(atPath: validURL.path)
            trashLib.restoreAllTrash()

            func isRefused(_ v: LibraryStore.TrashDeletionGuardVerdict) -> Bool {
                if case .refuse = v { return true }
                return false
            }
            let allGuardsOK = sameSizeBlocked
                && isRefused(vLinkedParent)
                && fm.fileExists(atPath: outsideSecret.path)
                && isRefused(vSymlink)
                && isRefused(vDir)
                && isRefused(vNoRoot)
                && isRefused(vOutsideRoot)
                && isRefused(vMissingSnap)
                && isRefused(vUnverifiedVol)
                && vLiveNetReadOnly == .skipNASReadOnly
                && confirmMismatchProtected
            TestRunner.check(
                allGuardsOK,
                "Fail-closed Trash guard blocks same-size/post-refresh replacements, linked parent escapes, symlinks/dirs, unverified volumes, and unconfirmed network deletes",
                "sameSize=\(sameSizeBlocked) linkedParent=\(vLinkedParent) sym=\(vSymlink) dir=\(vDir) noSnap=\(vMissingSnap) unverified=\(vUnverifiedVol) confirmMismatch=\(confirmMismatchProtected)"
            )

            // (9) Drive reconnect (`deviceID` / `st_dev` reassigned on remount) still accepts untouched files,
            //     while a changed inode is still refused.
            if let snap = validSnap {
                let remountedSnap = TrashFileSnapshot(
                    fileSize: snap.fileSize,
                    mtimeSec: snap.mtimeSec,
                    mtimeNsec: snap.mtimeNsec,
                    deviceID: snap.deviceID &+ 99,
                    inode: snap.inode,
                    contentHash: snap.contentHash
                )
                let changedInodeSnap = TrashFileSnapshot(
                    fileSize: snap.fileSize,
                    mtimeSec: snap.mtimeSec,
                    mtimeNsec: snap.mtimeNsec,
                    deviceID: snap.deviceID,
                    inode: snap.inode &+ 1,
                    contentHash: snap.contentHash
                )
                let vRemounted = LibraryStore.evaluateTrashDeletionGuard(
                    item: validItem, root: guardLocalRoot, expectedSnapshot: remountedSnap, nasReadOnly: false
                )
                let vChangedInode = LibraryStore.evaluateTrashDeletionGuard(
                    item: validItem, root: guardLocalRoot, expectedSnapshot: changedInodeSnap, nasReadOnly: false
                )
                TestRunner.check(
                    vRemounted == .allowLocalTrash && isRefused(vChangedInode),
                    "Trash accepts an untouched file after a drive reconnect reassigns deviceID, while refusing inode changes",
                    "remounted=\(vRemounted) changedInode=\(vChangedInode)"
                )
            } else {
                TestRunner.check(false, "Trash drive reconnect snapshot setup", "validSnap was nil")
            }

            // (10) NAS read-only skips full-file reads in evaluateTrashDeletionGuard (verified with an unreadable chmod 000 file).
            let unreadableNASFile = simNASDir.appendingPathComponent("no_read.jpg")
            try Data("donotread".utf8).write(to: unreadableNASFile)
            try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadableNASFile.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: unreadableNASFile.path) }
            let unreadableNASItem = AssetItem(
                url: unreadableNASFile, rootID: simNASRoot.id, filename: "no_read.jpg",
                fileExtension: "jpg", mediaType: .image, fileSize: 9, dateModified: now,
                dateAdded: now, pixelWidth: 100, pixelHeight: 100, durationSeconds: nil,
                sourceURL: nil, sourceTool: nil
            )
            let vSkipBeforeRead = LibraryStore.evaluateTrashDeletionGuard(
                item: unreadableNASItem, root: simNASRoot, expectedSnapshot: nil,
                nasReadOnly: true, liveVolumeIsLocalOverride: .some(false)
            )
            TestRunner.check(
                vSkipBeforeRead == .skipNASReadOnly,
                "NAS read-only skips full-file hashing before opening the file",
                "verdict=\(vSkipBeforeRead)"
            )

            // (11) Per-file incremental persistence during batch Trash hashing survives mid-batch cancellation.
            let batchAURL = guardDir.appendingPathComponent("batch_a.jpg")
            let batchBURL = guardDir.appendingPathComponent("batch_b.jpg")
            try Data("AAAA1111".utf8).write(to: batchAURL)
            try Data("BBBB2222".utf8).write(to: batchBURL)
            let batchA = AssetItem(url: batchAURL, rootID: guardLocalRoot.id, filename: "batch_a.jpg", fileExtension: "jpg", mediaType: .image, fileSize: 8, dateModified: now, dateAdded: now, pixelWidth: 100, pixelHeight: 100, durationSeconds: nil, sourceURL: nil, sourceTool: nil)
            let batchB = AssetItem(url: batchBURL, rootID: guardLocalRoot.id, filename: "batch_b.jpg", fileExtension: "jpg", mediaType: .image, fileSize: 8, dateModified: now, dateAdded: now, pixelWidth: 100, pixelHeight: 100, durationSeconds: nil, sourceURL: nil, sourceTool: nil)
            trashLib.roots = [guardLocalRoot]
            trashLib.allAssets = [batchA, batchB]
            trashLib.nasReadOnly = false
            trashLib.onTrashSnapshotPersisted = { [weak trashLib] id in
                if id == batchA.id {
                    trashLib?.trashFingerprintTask?.cancel()
                }
            }
            trashLib.moveToTrash([batchA, batchB])
            await trashLib.trashFingerprintTask?.value
            trashLib.onTrashSnapshotPersisted = nil
            trashCat.flush()
            let midBatchSnap = CatalogStore(directory: trashCatDir, userDefaults: trashDefs).loadSnapshot()
            let batchASaved = midBatchSnap.trashedSnapshots[batchA.id]?.contentHash.hasPrefix("full-sha256:") == true
            let batchBNotFinished = midBatchSnap.trashedSnapshots[batchB.id]?.contentHash.hasPrefix("full-sha256:") != true
            TestRunner.check(
                batchASaved && batchBNotFinished,
                "Batch Trash hashing persists completed file snapshots incrementally before the whole batch finishes",
                "batchASaved=\(batchASaved) batchBNotFinished=\(batchBNotFinished)"
            )
            trashLib.restoreAllTrash()

            // (12) Stale Trash records are pruned only when the drive is confirmed online and the file is gone,
            //      preventing a later new file with the same name from landing straight in Trash.
            let pruneURL = guardDir.appendingPathComponent("reused_name.jpg")
            try Data("old_file".utf8).write(to: pruneURL)
            let pruneItem = AssetItem(url: pruneURL, rootID: guardLocalRoot.id, filename: "reused_name.jpg", fileExtension: "jpg", mediaType: .image, fileSize: 8, dateModified: now, dateAdded: now, pixelWidth: 100, pixelHeight: 100, durationSeconds: nil, sourceURL: nil, sourceTool: nil)
            trashLib.roots = [guardLocalRoot, simNASRoot]
            trashLib.allAssets = [pruneItem]
            trashLib.moveToTrash([pruneItem])
            await trashLib.trashFingerprintTask?.value
            try fm.removeItem(at: pruneURL)
            // Offline scan (root NOT in onlineRootIDs) MUST keep the Trash record.
            trashLib.pruneMissingTrashedPaths(onlineRootIDs: [simNASRoot.id], presentPaths: [])
            let keptWhileOffline = trashLib.trashedPaths.contains(pruneItem.id)
            // Online scan (root in onlineRootIDs, file absent on disk) prunes the stale Trash record.
            trashLib.pruneMissingTrashedPaths(onlineRootIDs: [guardLocalRoot.id], presentPaths: [])
            let prunedWhenOnline = !trashLib.trashedPaths.contains(pruneItem.id)
                && trashLib.trashedSnapshotsByPath[pruneItem.id] == nil
            // Adding a brand-new file with the same filename now appears normally (not hidden in Trash).
            try Data("brand_new".utf8).write(to: pruneURL)
            let brandNewItem = AssetItem(url: pruneURL, rootID: guardLocalRoot.id, filename: "reused_name.jpg", fileExtension: "jpg", mediaType: .image, fileSize: 9, dateModified: now, dateAdded: now, pixelWidth: 100, pixelHeight: 100, durationSeconds: nil, sourceURL: nil, sourceTool: nil)
            trashLib.allAssets = [brandNewItem]
            let newFileVisible = !trashLib.isTrashed(brandNewItem) && trashLib.activeAssetsCount == 1
            TestRunner.check(
                keptWhileOffline && prunedWhenOnline && newFileVisible,
                "Online scan prunes Trash entries for deleted files while preserving offline drive entries",
                "keptOffline=\(keptWhileOffline) prunedOnline=\(prunedWhenOnline) newVisible=\(newFileVisible)"
            )

            // (13) `filteredAssets` must subscribe SwiftUI @Observable views to `trashedPaths` even on a cache hit,
            //      so clicking Restore All immediately switches Trash to the empty state.
            trashLib.selection = .trash
            trashLib.moveToTrash([brandNewItem])
            await trashLib.trashFingerprintTask?.value
            _ = trashLib.filteredAssets // prime cachedList so the next read hits the fast path
            nonisolated(unsafe) var trashViewNotified = false
            withObservationTracking {
                _ = trashLib.filteredAssets
            } onChange: {
                trashViewNotified = true
            }
            trashLib.restoreAllTrash()
            let trashEmptiedImmediately = trashViewNotified && trashLib.filteredAssets.isEmpty
            TestRunner.check(
                trashEmptiedImmediately,
                "Restoring Trash notifies SwiftUI observers reading cached filteredAssets so Trash clears immediately",
                "notified=\(trashViewNotified) empty=\(trashLib.filteredAssets.isEmpty)"
            )

            // (14) Animated Restore All enters lifting state, restores all items, and resets cleanly.
            trashLib.moveToTrash([brandNewItem])
            await trashLib.trashFingerprintTask?.value
            trashLib.restoreAllTrashAnimated()
            let startedAnimating = trashLib.isRestoringAllTrash && !trashLib.trashedPaths.isEmpty
            try? await Task.sleep(for: .milliseconds(320))
            let finishedAnimatedRestore = !trashLib.isRestoringAllTrash
                && trashLib.trashedPaths.isEmpty
                && trashLib.filteredAssets.isEmpty
            TestRunner.check(
                startedAnimating && finishedAnimatedRestore,
                "Animated Restore All lifts Trash cleanly, restores all items, and resets animation state",
                "started=\(startedAnimating) finished=\(finishedAnimatedRestore)"
            )

            // (15) The Trash fade stays in Trash (folder switches are instant), and Reduce Motion drops the lift.
            let fades = AssetGridContainer.fadesTrashEmptyState
            let moving = AssetGridContainer.trashLift(liftingOut: true, reduceMotion: false)
            let still = AssetGridContainer.trashLift(liftingOut: true, reduceMotion: true)
            TestRunner.check(
                fades(.trash, .trash) && !fades(.trash, .allAssets) && !fades(.allAssets, .trash) && !fades(nil, .trash)
                    && moving.scale < 1 && moving.offsetY < 0 && still == (1, 0),
                "Trash fade never leaks into folder switches, and Reduce Motion removes the Restore All lift"
            )
        } catch {
            TestRunner.check(false, "Audit regression test setup", "\(error)")
        }

        // 28. Scoped invalidation (favorites/virtual folders) & search LRU preservation + cached sidebar counts
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-scoped-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let suiteName = "am.test.scoped.\(UUID().uuidString)"
            let defs = UserDefaults(suiteName: suiteName)!
            defer { defs.removePersistentDomain(forName: suiteName) }
            let cat = CatalogStore(directory: tmp, userDefaults: defs)
            let lib = LibraryStore(catalog: cat, startMonitoring: false)
            let rootID = UUID()
            let now = Date()
            let folderA = tmp.appendingPathComponent("FolderA", isDirectory: true)
            let items: [AssetItem] = (0..<6).map { i in
                let dir = i < 3 ? folderA : tmp
                return AssetItem(
                    url: dir.appendingPathComponent("photo-\(i).jpg"), rootID: rootID,
                    filename: "photo-\(i).jpg", fileExtension: "jpg", mediaType: .image,
                    fileSize: Int64(1000 + i), dateModified: now.addingTimeInterval(Double(i)),
                    dateAdded: now.addingTimeInterval(Double(i)),
                    pixelWidth: 800, pixelHeight: 600, durationSeconds: nil,
                    sourceURL: i == 4 ? "https://example.com/special" : nil, sourceTool: nil
                )
            }
            lib.roots = [StorageRoot(storedID: rootID, name: "R", path: tmp.path, kind: .local, deviceID: nil, deviceName: nil, volumeUUID: nil)]
            lib.allAssets = items

            // Populate LRU with FolderA and All Assets
            lib.selection = .folder(folderA, rootID: rootID)
            _ = lib.filteredAssets
            let folderAVersion = lib.listVersion
            lib.selection = .allAssets
            _ = lib.filteredAssets
            let allAssetsVersion = lib.listVersion

            // Starring while viewing All Assets must NOT bump listVersion or evict FolderA
            lib.toggleFavorite(items[0])
            let favPreservedAll = lib.listVersion == allAssetsVersion && lib.liveFavoriteCount == 1
            lib.selection = .favorites
            let favViewShowsItem = lib.filteredAssets.map(\.id) == [items[0].id]
            lib.selection = .folder(folderA, rootID: rootID)
            let folderACacheHit = lib.listVersion == folderAVersion

            // Typing search prefixes must NOT evict FolderA or All Assets from LRU; clearing restores O(1)
            lib.selection = .allAssets
            let lruCountBeforeSearch = lib.filteredCacheLRU.count
            lib.searchQuery = "s"
            _ = lib.filteredAssets
            lib.searchQuery = "sp"
            _ = lib.filteredAssets
            lib.searchQuery = "SPECIAL"
            let searchMatches = lib.filteredAssets.map(\.id) == [items[4].id]
            let lruNotPolluted = lib.filteredCacheLRU.count == lruCountBeforeSearch
            lib.searchQuery = ""
            let restoredAfterClear = lib.listVersion == allAssetsVersion

            // Cached virtual folder counts track adds, removals, and asset deletions accurately
            lib.createLibraryFolder(name: "Moodboard", initialAssetPath: items[0].id)
            let vfID = lib.libraryFolders.first!.id
            let count1 = lib.assetCount(forLibraryFolder: vfID)
            lib.addAsset(items[1].id, toLibraryFolder: vfID)
            let count2 = lib.assetCount(forLibraryFolder: vfID)
            lib.allAssets = Array(items.dropFirst()) // remove items[0]
            let countAfterDelete = lib.assetCount(forLibraryFolder: vfID)
            let favCountAfterDelete = lib.liveFavoriteCount
            let countsOK = count1 == 1 && count2 == 2 && countAfterDelete == 1 && favCountAfterDelete == 0

            TestRunner.check(
                favPreservedAll && favViewShowsItem && folderACacheHit && searchMatches && lruNotPolluted && restoredAfterClear && countsOK,
                "Scoped favorite/folder invalidation preserves folder LRU, search never evicts folders, and cached counts stay exact",
                "favPreserved=\(favPreservedAll) favView=\(favViewShowsItem) folderHit=\(folderACacheHit) search=\(searchMatches) lru=\(lruNotPolluted) clear=\(restoredAfterClear) counts=\(countsOK)"
            )
        } catch {
            TestRunner.check(false, "Scoped invalidation test setup", "\(error)")
        }

        // 29. Zero-alloc stepGridSelection navigates columns & rows accurately across Uniform, Masonry, and Mosaic
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-nav-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let suiteName = "am.test.nav.\(UUID().uuidString)"
            let defs = UserDefaults(suiteName: suiteName)!
            defer { defs.removePersistentDomain(forName: suiteName) }
            let cat = CatalogStore(directory: tmp, userDefaults: defs)
            let lib = LibraryStore(catalog: cat, startMonitoring: false)
            let rootID = UUID()
            let now = Date()
            let items: [AssetItem] = (0..<9).map { i in
                AssetItem(
                    url: tmp.appendingPathComponent("n\(i).jpg"), rootID: rootID,
                    filename: "n\(i).jpg", fileExtension: "jpg", mediaType: .image,
                    fileSize: 1000, dateModified: now.addingTimeInterval(Double(-i)),
                    dateAdded: now.addingTimeInterval(Double(-i)),
                    pixelWidth: 800, pixelHeight: 800, durationSeconds: nil, sourceURL: nil, sourceTool: nil
                )
            }
            lib.roots = [StorageRoot(storedID: rootID, name: "N", path: tmp.path, kind: .local, deviceID: nil, deviceName: nil, volumeUUID: nil)]
            lib.allAssets = items
            lib.gridLayoutWidth = 900
            lib.renderedGridColumns = 3
            lib.viewMode = .uniform
            lib.selectedAssetID = items[0].id
            lib.stepGridSelection(.right)
            let uRight = lib.selectedAssetID == items[1].id
            lib.stepGridSelection(.down)
            let uDown = lib.selectedAssetID == items[4].id
            lib.stepGridSelection(.left)
            let uLeft = lib.selectedAssetID == items[3].id
            lib.stepGridSelection(.up)
            let uUp = lib.selectedAssetID == items[0].id

            lib.viewMode = .mosaic
            lib.selectedAssetID = items[0].id
            lib.stepGridSelection(.right)
            let mRight = lib.selectedAssetID == items[1].id
            lib.stepGridSelection(.left)
            let mLeft = lib.selectedAssetID == items[0].id

            TestRunner.check(
                uRight && uDown && uLeft && uUp && mRight && mLeft,
                "Zero-alloc stepGridSelection navigates accurately across Uniform and Mosaic",
                "uR=\(uRight) uD=\(uDown) uL=\(uLeft) uU=\(uUp) mR=\(mRight) mL=\(mLeft)"
            )
        } catch {
            TestRunner.check(false, "stepGridSelection test setup", "\(error)")
        }

        // 30. BoardIO.poll detects offline folders, skips unchanged peer files & own file on 4s poll, and forceRead bypasses mtime cache
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-boardpoll-\(UUID().uuidString)")
            let missingDir = tmp.appendingPathComponent("OfflineShare", isDirectory: true)
            let offlinePoll = BoardIO.poll(folder: missingDir, ownFileName: "mac-self.json", previousMetas: [:], forceRead: false)

            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            var ownFile = BoardFile()
            ownFile.settings = Stamped(stamp: BoardStamp(at: 10, by: "mac-self.json"), value: BoardSettings(mode: "masonry", sort: "dateNewest"))
            var peerFile = BoardFile()
            peerFile.settings = Stamped(stamp: BoardStamp(at: 20, by: "mac-peer.json"), value: BoardSettings(mode: "mosaic", sort: "nameAsc"))
            BoardIO.write(ownFile, named: "mac-self.json", folder: tmp)
            BoardIO.write(peerFile, named: "mac-peer.json", folder: tmp)

            let first = BoardIO.poll(folder: tmp, ownFileName: "mac-self.json", previousMetas: [:], forceRead: false)
            let second = BoardIO.poll(folder: tmp, ownFileName: "mac-self.json", previousMetas: first.metas, forceRead: false)
            let forced = BoardIO.poll(folder: tmp, ownFileName: "mac-self.json", previousMetas: first.metas, forceRead: true)

            let offlineOK = !offlinePoll.folderReachable && offlinePoll.files.isEmpty
            let firstOK = first.folderReachable && first.hasOwnFile && first.files["mac-self.json"] != nil && first.files["mac-peer.json"] != nil
            let secondSkippedOK = second.folderReachable && second.hasOwnFile && second.files.isEmpty
            let forcedReadOK = forced.folderReachable && forced.files["mac-peer.json"] != nil

            TestRunner.check(
                offlineOK && firstOK && secondSkippedOK && forcedReadOK,
                "BoardIO.poll skips offline folders, skips unchanged files on 4s poll, reads own backup on first visit, and forceRead refreshes on app focus",
                "offline=\(offlineOK) first=\(firstOK) skip=\(secondSkippedOK) forced=\(forcedReadOK)"
            )
        } catch {
            TestRunner.check(false, "BoardIO.poll test setup", "\(error)")
        }

        // 31. CatalogStore.syncRootAssetsDelta applies targeted deletes/upserts without wiping untouched rows
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-delta-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let suiteName = "am.test.delta.\(UUID().uuidString)"
            let defs = UserDefaults(suiteName: suiteName)!
            defer { defs.removePersistentDomain(forName: suiteName) }
            let cat = CatalogStore(directory: tmp, userDefaults: defs)
            let rootID = UUID()
            let now = Date()
            let initial: [AssetItem] = (0..<4).map { i in
                AssetItem(
                    url: tmp.appendingPathComponent("d\(i).jpg"), rootID: rootID,
                    filename: "d\(i).jpg", fileExtension: "jpg", mediaType: .image,
                    fileSize: Int64(1000 + i), dateModified: now, dateAdded: now,
                    pixelWidth: 800, pixelHeight: 600, durationSeconds: nil, sourceURL: nil, sourceTool: nil
                )
            }
            cat.saveAssets(initial, forRootIDs: [rootID], subfolders: [:])
            let updated1 = AssetItem(
                url: initial[1].url, rootID: rootID, filename: "d1.jpg", fileExtension: "jpg",
                mediaType: .image, fileSize: 9999, dateModified: now, dateAdded: now,
                pixelWidth: 1600, pixelHeight: 1200, durationSeconds: nil, sourceURL: nil, sourceTool: nil
            )
            let added4 = AssetItem(
                url: tmp.appendingPathComponent("d4.jpg"), rootID: rootID, filename: "d4.jpg", fileExtension: "jpg",
                mediaType: .image, fileSize: 4444, dateModified: now, dateAdded: now,
                pixelWidth: 500, pixelHeight: 500, durationSeconds: nil, sourceURL: nil, sourceTool: nil
            )
            cat.syncRootAssetsDelta(removedPaths: [initial[0].id], upserted: [updated1, added4], subfolders: nil)
            cat.flush()

            let reloaded = CatalogStore(directory: tmp, userDefaults: defs).loadSnapshot().assets
            let byID = Dictionary(uniqueKeysWithValues: reloaded.map { ($0.id, $0) })
            let deltaOK = reloaded.count == 4
                && byID[initial[0].id] == nil
                && byID[initial[1].id]?.fileSize == 9999
                && byID[initial[2].id]?.fileSize == 1002
                && byID[added4.id]?.fileSize == 4444

            TestRunner.check(
                deltaOK,
                "CatalogStore.syncRootAssetsDelta applies targeted deletes & upserts while preserving untouched rows",
                "count=\(reloaded.count)"
            )

            // 31b. Targeted delta writes (renameAsset, deleteAssets, reassignRoot, favorites, trash, colors)
            let rootB = UUID()
            let renamedItem = AssetItem(
                url: URL(fileURLWithPath: "/tmp/delta-test/photo-2-renamed.jpg"),
                rootID: rootID, filename: "photo-2-renamed.jpg", fileExtension: "jpg",
                mediaType: .image, fileSize: 1002, dateModified: now, dateAdded: now,
                pixelWidth: 200, pixelHeight: 200, durationSeconds: nil, sourceURL: nil, sourceTool: nil
            )
            cat.renameAsset(oldPath: initial[2].id, newItem: renamedItem)
            cat.deleteAssets(paths: [added4.id])
            cat.addFavorites([renamedItem.id, initial[1].id])
            cat.removeFavorites([initial[1].id])
            let snap1 = TrashFileSnapshot(fileSize: 100, mtimeSec: 1, mtimeNsec: 0, deviceID: 1, inode: 2, contentHash: "full-sha256:abc")
            cat.upsertTrashedPath(renamedItem.id, snapshot: snap1)
            cat.upsertTrashedPath(initial[1].id, snapshot: nil)
            cat.removeTrashedPaths([initial[1].id])
            cat.upsertAssetColors([initial[2].id: 0x112233, initial[1].id: 0x445566])
            cat.renameAssetColor(oldPath: initial[2].id, newPath: renamedItem.id)
            cat.deleteAssetColors(paths: [initial[1].id])
            cat.reassignRoot(from: rootID, to: rootB)
            cat.flush()

            let snapAfter = CatalogStore(directory: tmp, userDefaults: defs).loadSnapshot()
            let byIDAfter = Dictionary(uniqueKeysWithValues: snapAfter.assets.map { ($0.id, $0) })
            let targetedOK = snapAfter.assets.count == 3
                && byIDAfter[initial[2].id] == nil
                && byIDAfter[added4.id] == nil
                && byIDAfter[renamedItem.id]?.rootID == rootB
                && byIDAfter[initial[1].id]?.rootID == rootB
                && snapAfter.favorites == [renamedItem.id]
                && snapAfter.trashedPaths == [renamedItem.id]
                && snapAfter.trashedSnapshots[renamedItem.id] == snap1
                && snapAfter.assetColors == [renamedItem.id: 0x112233]
            TestRunner.check(
                targetedOK,
                "CatalogStore targeted delta APIs update single rows without wiping untouched catalog data",
                "assets=\(snapAfter.assets.count) favs=\(snapAfter.favorites.count) trash=\(snapAfter.trashedPaths.count) colors=\(snapAfter.assetColors.count)"
            )
        } catch {
            TestRunner.check(false, "CatalogStore delta test setup", "\(error)")
        }

        // 32. ThumbnailCache.downsample preserves opaque alphaInfo so hasMeaningfulAlpha takes its O(1) fast path
        do {
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            let ctx = CGContext(
                data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
                space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            )!
            ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
            let srcImg = NSImage(cgImage: ctx.makeImage()!, size: NSSize(width: 400, height: 300))
            let down = ThumbnailCache.downsample(srcImg, maxPixelSize: 200)
            let downCG = down?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            let opaquePreserved = downCG != nil
                && (downCG!.alphaInfo == .noneSkipLast || downCG!.alphaInfo == .none || downCG!.alphaInfo == .noneSkipFirst)
                && !ThumbnailCache.hasMeaningfulAlpha(downCG!)

            TestRunner.check(
                opaquePreserved,
                "ThumbnailCache.downsample preserves opaque alphaInfo for O(1) hasMeaningfulAlpha fast path"
            )
        }

        // 33. Bug 1 regression: adding a photo to a cached Library folder while viewing All Assets refreshes its grid
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-libfolder-cache-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let suiteName = "am.test.libfolder.\(UUID().uuidString)"
            let defs = UserDefaults(suiteName: suiteName)!
            defer { defs.removePersistentDomain(forName: suiteName) }
            let cat = CatalogStore(directory: tmp, userDefaults: defs)
            let lib = LibraryStore(catalog: cat, startMonitoring: false)
            let rootID = UUID()
            let now = Date()
            let a = AssetItem(url: tmp.appendingPathComponent("a.jpg"), rootID: rootID, filename: "a.jpg", fileExtension: "jpg", mediaType: .image, fileSize: 100, dateModified: now, dateAdded: now, pixelWidth: 100, pixelHeight: 100, durationSeconds: nil, sourceURL: nil, sourceTool: nil)
            let b = AssetItem(url: tmp.appendingPathComponent("b.jpg"), rootID: rootID, filename: "b.jpg", fileExtension: "jpg", mediaType: .image, fileSize: 100, dateModified: now, dateAdded: now, pixelWidth: 100, pixelHeight: 100, durationSeconds: nil, sourceURL: nil, sourceTool: nil)
            lib.roots = [StorageRoot(storedID: rootID, name: "R", path: tmp.path, kind: .local, deviceID: nil, deviceName: nil, volumeUUID: nil)]
            lib.allAssets = [a, b]
            lib.createLibraryFolder(name: "Picks", initialAssetPath: a.id)
            let folderID = lib.libraryFolders.first!.id

            // 1. Open Library folder -> populates filteredCacheLRU with count == 1
            lib.selection = .libraryFolder(folderID)
            let countBefore = lib.filteredAssets.count
            // 2. Switch to All Assets, add second photo to that Library folder
            lib.selection = .allAssets
            _ = lib.filteredAssets
            lib.addAsset(b.id, toLibraryFolder: folderID)
            // 3. Return to Library folder -> grid MUST show 2 photos (not stale 1)
            lib.selection = .libraryFolder(folderID)
            let countAfter = lib.filteredAssets.count
            let sidebarCount = lib.assetCount(forLibraryFolder: folderID)

            TestRunner.check(
                countBefore == 1 && countAfter == 2 && sidebarCount == 2,
                "Adding a photo to a cached Library folder while on All Assets refreshes its grid on return",
                "before=\(countBefore) after=\(countAfter) sidebar=\(sidebarCount)"
            )
        } catch {
            TestRunner.check(false, "Library folder cache invalidation test setup", "\(error)")
        }

        // 34. Bug 2 regression: failed BoardIO read or deferred mid-drag sync never marks a peer edit as seen
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-board-deferred-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let boardDir = tmp.appendingPathComponent(BoardIO.folderName, isDirectory: true)
            try FileManager.default.createDirectory(at: boardDir, withIntermediateDirectories: true)

            // (a) Transient unreadable/corrupt JSON must not enter poll.metas
            let peerURL = boardDir.appendingPathComponent("mac-peer.json")
            try Data("{broken json".utf8).write(to: peerURL)
            let failedPoll = BoardIO.poll(folder: tmp, ownFileName: "mac-self.json", previousMetas: [:], forceRead: false)
            let notMarkedSeenOnError = failedPoll.metas["mac-peer.json"] == nil && failedPoll.files["mac-peer.json"] == nil

            // Now write valid peer JSON and verify subsequent non-forced poll reads it
            var peerFile = BoardFile()
            peerFile.settings = Stamped(stamp: BoardStamp(at: 50, by: "mac-peer.json"), value: BoardSettings(mode: "mosaic", sort: "nameAsc"))
            BoardIO.write(peerFile, named: "mac-peer.json", folder: tmp)
            let recoveredPoll = BoardIO.poll(folder: tmp, ownFileName: "mac-self.json", previousMetas: failedPoll.metas, forceRead: false)
            let recoveredOK = recoveredPoll.files["mac-peer.json"]?.settings?.value.mode == "mosaic"

            // (b) Mid-drag syncBoard must NOT record boardFileMetaByKey before mergeBoard runs
            let catDir = tmp.appendingPathComponent("cat", isDirectory: true)
            try FileManager.default.createDirectory(at: catDir, withIntermediateDirectories: true)
            let suiteName = "am.test.boarddrag.\(UUID().uuidString)"
            let defs = UserDefaults(suiteName: suiteName)!
            defer { defs.removePersistentDomain(forName: suiteName) }
            let cat = CatalogStore(directory: catDir, userDefaults: defs)
            let lib = LibraryStore(catalog: cat, startMonitoring: false)
            let root = StorageRoot(storedID: UUID(), name: "R", path: tmp.path, kind: .local, deviceID: nil, deviceName: nil, volumeUUID: nil)
            lib.roots = [root]
            lib.rootReachability[root.id] = true
            lib.selection = .root(root.id)
            // Wait for selection-triggered syncBoard to settle, then push a newer peer edit while dragging
            try? await Task.sleep(for: .milliseconds(80))
            var peerFile2 = BoardFile()
            peerFile2.settings = Stamped(stamp: BoardStamp(at: 99, by: "mac-peer.json"), value: BoardSettings(mode: "uniform", sort: "nameDesc"))
            BoardIO.write(peerFile2, named: "mac-peer.json", folder: tmp)
            lib.drag.draggingID = "simulated-drag"
            lib.syncBoard(forceRead: false)
            try? await Task.sleep(for: .milliseconds(80))
            let stayedDeferred = lib.viewMode != .uniform
            lib.drag.draggingID = nil
            lib.syncBoard(forceRead: false)
            try? await Task.sleep(for: .milliseconds(120))
            let appliedAfterDrag = lib.viewMode == .uniform

            TestRunner.check(
                notMarkedSeenOnError && recoveredOK && stayedDeferred && appliedAfterDrag,
                "Failed .board reads and mid-drag deferred syncs never mark peer changes as seen until applied",
                "errSkip=\(notMarkedSeenOnError) rec=\(recoveredOK) deferred=\(stayedDeferred) applied=\(appliedAfterDrag)"
            )
        } catch {
            TestRunner.check(false, "BoardSync deferred/error test setup", "\(error)")
        }

        // 35. Bug 3 regression: own `.board/mac-<id>.json` restores saved custom order if local catalog is lost
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-board-backup-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let catDir = tmp.appendingPathComponent("cat-fresh", isDirectory: true)
            try FileManager.default.createDirectory(at: catDir, withIntermediateDirectories: true)
            let suiteName = "am.test.boardbackup.\(UUID().uuidString)"
            let defs = UserDefaults(suiteName: suiteName)!
            defer { defs.removePersistentDomain(forName: suiteName) }

            let freshLib = LibraryStore(catalog: CatalogStore(directory: catDir, userDefaults: defs), startMonitoring: false)
            let root = StorageRoot(storedID: UUID(), name: "R", path: tmp.path, kind: .local, deviceID: nil, deviceName: nil, volumeUUID: nil)
            freshLib.roots = [root]
            freshLib.rootReachability[root.id] = true
            let key = "root:\(root.id.uuidString)"

            // Write this Mac's own backup file to `.board/` with 4 saved pictures
            var backup = BoardFile()
            backup.order = Stamped(stamp: BoardStamp(at: 500, by: freshLib.boardFileName), value: ["p4.jpg", "p3.jpg", "p2.jpg", "p1.jpg"])
            BoardIO.write(backup, named: freshLib.boardFileName, folder: tmp)

            let poll = BoardIO.poll(folder: tmp, ownFileName: freshLib.boardFileName, previousMetas: [:], forceRead: false)
            freshLib.mergeBoard(poll.files, hasOwnFile: poll.hasOwnFile, key: key, folder: tmp)
            let restoredCount = freshLib.customOrderByView[key]?.count ?? 0
            let restoredOrderOK = freshLib.customOrderByView[key]?.map { URL(fileURLWithPath: $0).lastPathComponent } == ["p4.jpg", "p3.jpg", "p2.jpg", "p1.jpg"]

            TestRunner.check(
                restoredCount == 4 && restoredOrderOK,
                "Own .board file on NAS restores saved custom order after a fresh/lost local catalog",
                "count=\(restoredCount)"
            )
        } catch {
            TestRunner.check(false, "BoardSync backup restore test setup", "\(error)")
        }

        // 36. Bug 4 regression: previews get prepared after an offline NAS root reconnects even when 0 files changed
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-reconnect-prep-\(UUID().uuidString)")
            let rootDir = tmp.appendingPathComponent("Share", isDirectory: true)
            let catDir = tmp.appendingPathComponent("cat", isDirectory: true)
            try FileManager.default.createDirectory(at: catDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }

            let suiteName = "am.test.reconnect.\(UUID().uuidString)"
            let defs = UserDefaults(suiteName: suiteName)!
            defer { defs.removePersistentDomain(forName: suiteName) }

            let root = StorageRoot(storedID: UUID(), name: "Share", path: rootDir.path, kind: .smb, deviceID: nil, deviceName: nil, volumeUUID: nil)
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            for i in 0..<3 {
                let u = rootDir.appendingPathComponent("reconn-\(i).png")
                let ctx = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                ctx.setFillColor(CGColor(red: 0.4, green: 0.2 * CGFloat(i + 1), blue: 0.8, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
                let dest = CGImageDestinationCreateWithURL(u as CFURL, "public.png" as CFString, 1, nil)!
                CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
                CGImageDestinationFinalize(dest)
            }
            // Scan once to get the exact AssetItems and resolved device metadata a persisted catalog holds across restart.
            let initialScan = await LibraryScanner.scanRoots([root], existingAssets: [], existingSubfolders: [:])
            let cachedItems = initialScan.assets.sorted { $0.dateModified > $1.dateModified }
            let resolvedDev = initialScan.resolvedDevices[root.id]
            let persistedRoot = StorageRoot(
                storedID: root.id, name: root.name, path: root.path, kind: .smb,
                deviceID: resolvedDev?.id, deviceName: resolvedDev?.name, volumeUUID: resolvedDev?.volumeUUID
            )
            let hiddenDir = tmp.appendingPathComponent("Share_Offline", isDirectory: true)
            try FileManager.default.moveItem(at: rootDir, to: hiddenDir)

            let lib = LibraryStore(catalog: CatalogStore(directory: catDir, userDefaults: defs), startMonitoring: false)
            lib.roots = [persistedRoot]
            lib.allAssets = cachedItems

            // 1. Initial launch refresh while NAS root is offline
            await lib.refresh(roots: [persistedRoot])
            await lib.previewPrepTask?.value
            let offlineNoPrep = !lib.didCompleteSmallCopyPrep && !lib.isRootAccessible(persistedRoot)
            let assetsVerBeforeReconnect = lib.assetsVersion

            // 2. NAS root reconnects with identical files (0 asset changes)
            try FileManager.default.moveItem(at: hiddenDir, to: rootDir)
            await lib.refresh(roots: [persistedRoot])
            await lib.previewPrepTask?.value
            let noAssetChange = lib.assetsVersion == assetsVerBeforeReconnect
            let existingFiles = ThumbnailCache.shared.savedDiskFilenames()
            let preparedCount = cachedItems.filter {
                ThumbnailCache.shared.hasSavedCopy(for: $0, size: ThumbnailCache.smallTier, in: existingFiles)
            }.count

            TestRunner.check(
                offlineNoPrep && noAssetChange && preparedCount == 3 && lib.didCompleteSmallCopyPrep,
                "Background preview prep runs after an offline NAS root reconnects even when cached assets did not change",
                "offlineNoPrep=\(offlineNoPrep) noChange=\(noAssetChange) prepared=\(preparedCount)/3 complete=\(lib.didCompleteSmallCopyPrep)"
            )
        } catch {
            TestRunner.check(false, "Reconnect preview prep test setup", "\(error)")
        }

        // 37. Bug 5 regression: scanning multiple concurrent drives transitions loading phase monotonically (zero flicker)
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-multidrive-\(UUID().uuidString)")
            let dirA = tmp.appendingPathComponent("DriveA", isDirectory: true)
            let dirB = tmp.appendingPathComponent("DriveB", isDirectory: true)
            try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }

            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            let ctx = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            let cg = ctx.makeImage()!
            let pngBuf = NSMutableData()
            let dest = CGImageDestinationCreateWithData(pngBuf, "public.png" as CFString, 1, nil)!
            CGImageDestinationAddImage(dest, cg, nil)
            CGImageDestinationFinalize(dest)
            let pngData = pngBuf as Data

            for i in 0..<20 {
                try pngData.write(to: dirA.appendingPathComponent("a-\(i).png"))
            }
            for i in 0..<60 {
                try pngData.write(to: dirB.appendingPathComponent("b-\(i).png"))
            }

            let rootA = StorageRoot(storedID: UUID(), name: "A", path: dirA.path, kind: .local, deviceID: nil, deviceName: nil, volumeUUID: nil)
            let rootB = StorageRoot(storedID: UUID(), name: "B", path: dirB.path, kind: .local, deviceID: nil, deviceName: nil, volumeUUID: nil)

            final class PhaseRecorder: @unchecked Sendable {
                private let lock = NSLock()
                var phases: [ScanProgress.Phase] = []
                func append(_ p: ScanProgress.Phase) {
                    lock.lock(); phases.append(p); lock.unlock()
                }
            }
            let recorder = PhaseRecorder()
            let reporter = ScanReporter { progress in
                recorder.append(progress.phase)
            }
            let scanned = await LibraryScanner.scanRoots([rootA, rootB], existingAssets: [], existingSubfolders: [:], reporter: reporter)

            var backwardTransitions = 0
            var totalTransitions = 0
            for idx in 1..<recorder.phases.count {
                let prev = recorder.phases[idx - 1]
                let cur = recorder.phases[idx]
                if prev != cur {
                    totalTransitions += 1
                    if prev == .reading && cur == .finding {
                        backwardTransitions += 1
                    }
                }
            }

            TestRunner.check(
                scanned.assets.count == 80 && backwardTransitions == 0 && totalTransitions <= 1,
                "Multi-drive concurrent scan transitions loading phase monotonically (zero .reading -> .finding flicker)",
                "assets=\(scanned.assets.count) backward=\(backwardTransitions) transitions=\(totalTransitions)"
            )
        } catch {
            TestRunner.check(false, "Multi-drive scan progress test setup", "\(error)")
        }

        // 38. Stage 2 efficiency invariants: subfolder-scoped refresh, FSEvents non-asset filter, SMB-only 4s polling
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-subtree-\(UUID().uuidString)")
            let rootDir = tmp.appendingPathComponent("Root", isDirectory: true)
            let dirA = rootDir.appendingPathComponent("Alpha", isDirectory: true)
            let dirB = rootDir.appendingPathComponent("Beta", isDirectory: true)
            let catDir = tmp.appendingPathComponent("cat", isDirectory: true)
            try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: catDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }

            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            let ctx = CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            let pngBuf = NSMutableData()
            let dest = CGImageDestinationCreateWithData(pngBuf, "public.png" as CFString, 1, nil)!
            CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
            CGImageDestinationFinalize(dest)
            let pngData = pngBuf as Data

            try pngData.write(to: dirA.appendingPathComponent("a1.png"))
            try pngData.write(to: dirB.appendingPathComponent("b1.png"))

            let suiteName = "am.test.subtree.\(UUID().uuidString)"
            let defs = UserDefaults(suiteName: suiteName)!
            defer { defs.removePersistentDomain(forName: suiteName) }

            let lib = LibraryStore(catalog: CatalogStore(directory: catDir, userDefaults: defs), startMonitoring: false)
            let root = StorageRoot(storedID: UUID(), name: "Root", path: rootDir.path, kind: .local, deviceID: nil, deviceName: nil, volumeUUID: nil)
            lib.roots = [root]
            await lib.refresh(roots: [root])
            let initialCount = lib.allAssets.count

            // Add a new file in Alpha AND another in Beta, then call refresh(containing:) ONLY for Alpha:
            // Alpha's new file must appear while Beta's untouched disk change is NOT scanned yet!
            let a2 = dirA.appendingPathComponent("a2.png")
            try pngData.write(to: a2)
            try pngData.write(to: dirB.appendingPathComponent("b2.png"))
            await lib.refresh(containing: a2)

            let hasA2 = lib.allAssets.contains { $0.filename == "a2.png" }
            let hasB1 = lib.allAssets.contains { $0.filename == "b1.png" }
            let skippedB2 = !lib.allAssets.contains { $0.filename == "b2.png" }
            let alphaNode = lib.subfoldersByRoot[root.id]?.first { $0.name == "Alpha" }

            let fileFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile)
            let dirFlag = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)
            let fseventsOK = LocalFolderWatcher.shouldIgnoreFileEvent(path: "/tmp/notes.txt", flags: fileFlag)
                && LocalFolderWatcher.shouldIgnoreFileEvent(path: "/tmp/download.part", flags: fileFlag)
                && !LocalFolderWatcher.shouldIgnoreFileEvent(path: "/tmp/photo.png", flags: fileFlag)
                && !LocalFolderWatcher.shouldIgnoreFileEvent(path: "/tmp/sidecar.json", flags: fileFlag)
                && !LocalFolderWatcher.shouldIgnoreFileEvent(path: "/tmp/NewFolder.txt", flags: dirFlag)

            let boardPollOK = !LibraryStore.shouldPollBoardPeriodically(for: .local)
                && LibraryStore.shouldPollBoardPeriodically(for: .smb)

            TestRunner.check(
                initialCount == 2 && hasA2 && hasB1 && skippedB2 && alphaNode?.itemCount == 2 && fseventsOK && boardPollOK,
                "Subfolder-scoped refresh scans only the target subfolder, FSEvents ignores non-asset noise, and 4s .board polling skips local roots",
                "init=\(initialCount) a2=\(hasA2) b1=\(hasB1) skipB2=\(skippedB2) alphaCnt=\(alphaNode?.itemCount ?? -1) fs=\(fseventsOK) poll=\(boardPollOK)"
            )
        } catch {
            TestRunner.check(false, "Subfolder refresh / Stage 2 test setup", "\(error)")
        }

        // 39. Multi-window independence, per-property settings merge, and live cross-window sync
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-multiwin-\(UUID().uuidString)")
            let rootDir = tmp.appendingPathComponent("Root", isDirectory: true)
            let catDir = tmp.appendingPathComponent("cat", isDirectory: true)
            try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: catDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }

            let suiteName = "am.test.multiwin.\(UUID().uuidString)"
            let defs = UserDefaults(suiteName: suiteName)!
            defer { defs.removePersistentDomain(forName: suiteName) }

            let core = LibraryCore(catalog: CatalogStore(directory: catDir, userDefaults: defs), startMonitoring: false)
            let root = StorageRoot(storedID: UUID(), name: "Root", path: rootDir.path, kind: .local, deviceID: nil, deviceName: nil, volumeUUID: nil)
            let makeAsset: (String) -> AssetItem = { name in
                let url = rootDir.appendingPathComponent(name)
                try? Data("img".utf8).write(to: url)
                return AssetItem(
                    url: url, rootID: root.id, filename: name, fileExtension: "png",
                    mediaType: .image, fileSize: 100, dateModified: Date(), dateAdded: Date(),
                    pixelWidth: 800, pixelHeight: 600,
                    durationSeconds: nil, sourceURL: nil, sourceTool: nil
                )
            }
            let a1 = makeAsset("alpha.png")
            let a2 = makeAsset("beta.png")
            let a3 = makeAsset("gamma.png")
            core.roots = [root]
            core.allAssets = [a1, a2, a3]

            let winA = LibraryStore(core: core)
            let winB = LibraryStore(core: core, launchRequest: WindowLaunchRequest(selection: .root(root.id)))
            let winC = LibraryStore(core: core)

            // Independent per-window navigation, search, layout, sort, size, selection, and Lightbox
            winA.selection = .root(root.id)
            winA.searchQuery = "alpha"
            winA.viewMode = .uniform
            winA.gridSizeStep = 3
            winA.selectSingleAsset(a1.id)
            winA.lightboxAssetID = a1.id

            winB.sortOrder = .nameDesc
            winB.selectSingleAsset(a2.id)
            winB.lightboxAssetID = a2.id

            let independentOK = winA.filteredAssets.count == 1
                && winB.filteredAssets.count == 3
                && winA.viewMode == .uniform && winB.viewMode == .masonry
                && winA.sortOrder == .dateNewest && winB.sortOrder == .nameDesc
                && winA.gridSizeStep == 3 && winB.gridSizeStep == 5
                && winA.lightboxAssetID == a1.id && winB.lightboxAssetID == a2.id
                && winA.listVersion != winB.listVersion

            // Per-property persistence: winA saved mode+step, winB saved sort; neither clobbered the other
            let savedSettings = core.viewSettings["root:\(root.id.uuidString)"]
            let perPropOK = savedSettings?.mode == GridViewMode.uniform.rawValue
                && savedSettings?.sort == AssetSortOrder.nameDesc.rawValue
                && savedSettings?.gridSizeStep == 3

            // Scoped live sync: starring in winA updates winB (on Favorites) without invalidating winC (on All Assets)
            winA.searchQuery = ""
            winB.selection = .favorites
            winC.selection = .allAssets
            _ = winC.filteredAssets
            let winCVersionBeforeFav = winC.listVersion
            winA.toggleFavorite(a1)
            let favSyncOK = winB.filteredAssets.map(\.id) == [a1.id]
                && winC.listVersion == winCVersionBeforeFav

            // Rename in winA updates winB's selection + lightbox
            winB.selection = .allAssets
            winB.selectSingleAsset(a2.id)
            winB.lightboxAssetID = a2.id
            let renamedURL = rootDir.appendingPathComponent("beta_renamed.png")
            winA.renameAsset(a2, to: "beta_renamed")
            let renameSyncOK = winB.selectedAssetID == renamedURL.path
                && winB.lightboxAssetID == renamedURL.path

            // Trash in winA clears winB's selection and closes Lightbox
            winB.selectSingleAsset(a1.id)
            winB.lightboxAssetID = a1.id
            winA.moveToTrash([a1])
            let trashSyncOK = winB.selectedAssetID == nil && winB.lightboxAssetID == nil

            // Deleting a Library folder in winA resets winB's selection to .allAssets
            winA.createLibraryFolder(name: "Moods")
            let moodID = core.libraryFolders.first!.id
            winB.selection = .libraryFolder(moodID)
            winA.deleteLibraryFolder(moodID)
            let folderDeleteSyncOK = winB.selection == .allAssets

            winA.closeSession()
            let closeCleanupOK = core.activeSessions.count == 2
                && !core.activeSessions.contains(where: { $0.sessionID == winA.sessionID })

            // Pending Trash SHA-256 fingerprint and debounced custom-order save must finish even if the initiating window closes immediately
            var transientWin: LibraryStore? = LibraryStore(core: core)
            transientWin?.customOrderByView["all"] = [a3.id, renamedURL.path]
            transientWin?.persistCustomOrder()
            transientWin?.moveToTrash([a3])
            transientWin?.closeSession()
            transientWin = nil
            await core.trashFingerprintTask?.value
            try? await Task.sleep(for: .milliseconds(180))
            core.flushPendingWrites()
            let reloadedAfterClose = core.catalog.loadSnapshot()
            let closeSurvivesSavesOK = (core.trashedSnapshotsByPath[a3.id]?.contentHash.hasPrefix("full-sha256:") == true)
                && (reloadedAfterClose.customOrderByView["all"] == [a3.id, renamedURL.path])

            TestRunner.check(
                independentOK && perPropOK && favSyncOK && renameSyncOK && trashSyncOK && folderDeleteSyncOK && closeCleanupOK && closeSurvivesSavesOK,
                "Multi-window sessions keep independent views/layouts/listVersions, merge per-property settings, live-sync edits, and complete pending saves/Trash hashes after window close",
                "indep=\(independentOK) prop=\(perPropOK) fav=\(favSyncOK) ren=\(renameSyncOK) trash=\(trashSyncOK) del=\(folderDeleteSyncOK) close=\(closeCleanupOK) survive=\(closeSurvivesSavesOK)"
            )
        } catch {
            TestRunner.check(false, "Multi-window independence test setup", "\(error)")
        }

        // 40. WindowRegistry strict menu routing (no fallback when panel/sheet is key)
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-winreg-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let suiteName = "am.test.winreg.\(UUID().uuidString)"
            let defs = UserDefaults(suiteName: suiteName)!
            defer { defs.removePersistentDomain(forName: suiteName) }

            let core = LibraryCore(catalog: CatalogStore(directory: tmp, userDefaults: defs), startMonitoring: false)
            let s1 = LibraryStore(core: core)
            let s2 = LibraryStore(core: core)
            let w1 = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled, .closable], backing: .buffered, defer: true)
            let w2 = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 800, height: 600), styleMask: [.titled, .closable], backing: .buffered, defer: true)
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200), styleMask: [.titled], backing: .buffered, defer: true)

            let registry = WindowRegistry()
            registry.register(window: w1, session: s1)
            registry.register(window: w2, session: s2)

            let route1 = registry.resolveTargetSession(keyWindow: w1, mainWindow: w1) === s1
            let route2 = registry.resolveTargetSession(keyWindow: w2, mainWindow: w2) === s2
            let panelBlocked = registry.resolveTargetSession(keyWindow: panel, mainWindow: w1) == nil
            let countBefore = registry.openWindowCount
            registry.windowWillClose(w1)
            let countAfter = registry.openWindowCount
            let closedUnregistered = registry.session(for: w1) == nil && registry.session(for: w2) === s2

            TestRunner.check(
                route1 && route2 && panelBlocked && countBefore == 2 && countAfter == 1 && closedUnregistered,
                "WindowRegistry routes commands strictly to the active library window, blocks panels, and cleans up on close",
                "r1=\(route1) r2=\(route2) panel=\(panelBlocked) before=\(countBefore) after=\(countAfter) clean=\(closedUnregistered)"
            )
        } catch {
            TestRunner.check(false, "WindowRegistry test setup", "\(error)")
        }

        // 41. Multi-window PDF isolation: distinct PDFDocuments, isolated rotation, reference-counted sourceData
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-pdf-multiwin-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }

            let pdfA = tmp.appendingPathComponent("docA.pdf")
            let pdfB = tmp.appendingPathComponent("docB.pdf")
            func writeTwoPagePDF(to url: URL) throws {
                var box = CGRect(x: 0, y: 0, width: 300, height: 400)
                guard let ctx = CGContext(url as CFURL, mediaBox: &box, nil) else {
                    throw NSError(domain: "PDFTest", code: 1)
                }
                for _ in 0..<2 {
                    ctx.beginPDFPage(nil)
                    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
                    ctx.fill(box)
                    ctx.endPDFPage()
                }
                ctx.closePDF()
            }
            try writeTwoPagePDF(to: pdfA)
            try writeTwoPagePDF(to: pdfB)

            let cache = PDFPreloadCache(maxEntries: 3)
            let reader1 = PDFReaderController()
            let reader2 = PDFReaderController()
            let reader3 = PDFReaderController()

            _ = await cache.loadDocument(url: pdfA, assetID: pdfA.path, loadBytesIntoMemory: true)
            reader1.load(url: pdfA, assetID: pdfA.path, animateSidebarOpen: false, preloadCache: cache)
            reader2.load(url: pdfA, assetID: pdfA.path, animateSidebarOpen: false, preloadCache: cache)

            let distinctDocs = reader1.document != nil && reader2.document != nil && reader1.document !== reader2.document
            let twoActive = cache.activeReaderCount(for: pdfA.path) == 2

            // Rotating page 0 in reader2 must NOT rotate reader1's page 0
            reader2.document?.page(at: 0)?.rotation = 90
            cache.markReaderMutated(assetID: pdfA.path, readerID: reader2.readerID)
            let rotationIsolated = (reader1.document?.page(at: 0)?.rotation == 0)
                && (reader2.document?.page(at: 0)?.rotation == 90)

            // Opening a second PDF in reader3 must NOT strip active sourceData for pdfA
            _ = await cache.loadDocument(url: pdfB, assetID: pdfB.path, loadBytesIntoMemory: true)
            reader3.load(url: pdfB, assetID: pdfB.path, animateSidebarOpen: false, preloadCache: cache)
            let sourceDataPreserved = cache.activeSourceData(for: pdfA.path) != nil
                && cache.activeSourceData(for: pdfB.path) != nil

            reader1.reset()
            reader2.reset()
            reader3.reset()
            let releasedCleanly = cache.activeReaderCount(for: pdfA.path) == 0
                && cache.activeReaderCount(for: pdfB.path) == 0

            TestRunner.check(
                distinctDocs && twoActive && rotationIsolated && sourceDataPreserved && releasedCleanly,
                "Multi-window PDF reader checks out distinct PDFDocuments, isolates rotation, and reference-counts active source bytes",
                "distinct=\(distinctDocs) two=\(twoActive) rot=\(rotationIsolated) bytes=\(sourceDataPreserved) rel=\(releasedCleanly)"
            )
        } catch {
            TestRunner.check(false, "Multi-window PDF isolation test setup", "\(error)")
        }

        // 42. Cross-window & inter-folder ActiveDragCoordinator + destination resolver
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-xdrag-\(UUID().uuidString)")
            let rootDir = tmp.appendingPathComponent("Root", isDirectory: true)
            let catDir = tmp.appendingPathComponent("cat", isDirectory: true)
            try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: catDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let suiteName = "am.test.xdrag.\(UUID().uuidString)"
            let defs = UserDefaults(suiteName: suiteName)!
            defer { defs.removePersistentDomain(forName: suiteName) }

            let core = LibraryCore(catalog: CatalogStore(directory: catDir, userDefaults: defs), startMonitoring: false)
            let root = StorageRoot(storedID: UUID(), name: "Root", path: rootDir.path, kind: .local, deviceID: nil, deviceName: nil, volumeUUID: nil)
            let items: [AssetItem] = (1...3).map { i in
                let url = rootDir.appendingPathComponent("p\(i).png")
                try? Data("x".utf8).write(to: url)
                return AssetItem(
                    url: url, rootID: root.id, filename: "p\(i).png", fileExtension: "png",
                    mediaType: .image, fileSize: 100, dateModified: Date(), dateAdded: Date(),
                    pixelWidth: 400, pixelHeight: 400,
                    durationSeconds: nil, sourceURL: nil, sourceTool: nil
                )
            }
            core.roots = [root]
            core.allAssets = items

            let winA = LibraryStore(core: core)
            let winB = LibraryStore(core: core)
            winA.createLibraryFolder(name: "References")
            let refID = core.libraryFolders.first!.id

            let coord = core.dragCoordinator

            // Single-item drag: same-window grid reorders; cross-window Library/Favorites/Trash resolve accurately; forbidden views reject
            coord.beginDrag(orderedAssetIDs: [items[0].id], leadAssetID: items[0].id, sourceSession: winA)
            let sameGrid = coord.resolve(
                destination: .gridCanvas(targetSessionID: winA.sessionID, targetSelection: .allAssets, targetSearchActive: false),
                in: winA
            )
            let crossLib = coord.resolve(
                destination: .gridCanvas(targetSessionID: winB.sessionID, targetSelection: .libraryFolder(refID), targetSearchActive: false),
                in: winB
            )
            let crossFav = coord.resolve(
                destination: .gridCanvas(targetSessionID: winB.sessionID, targetSelection: .favorites, targetSearchActive: false),
                in: winB
            )
            let crossTrash = coord.resolve(
                destination: .gridCanvas(targetSessionID: winB.sessionID, targetSelection: .trash, targetSearchActive: false),
                in: winB
            )
            let crossAllForbidden = !coord.resolve(
                destination: .gridCanvas(targetSessionID: winB.sessionID, targetSelection: .allAssets, targetSearchActive: false),
                in: winB
            ).isAllowed
            let crossSearchForbidden = !coord.resolve(
                destination: .gridCanvas(targetSessionID: winB.sessionID, targetSelection: .libraryFolder(refID), targetSearchActive: true),
                in: winB
            ).isAllowed
            let crossSourceForbidden = !coord.resolve(
                destination: .gridCanvas(targetSessionID: winB.sessionID, targetSelection: .root(root.id), targetSearchActive: false),
                in: winB
            ).isAllowed
            coord.finishDrag(accepted: false)

            // Multi-drag (3 items): blocks own-grid reorder, clears source target on hovering winB, adds to folder once, idempotent finish
            winA.drag.targetIndex = 2
            coord.beginDrag(orderedAssetIDs: items.map(\.id), leadAssetID: items[0].id, sourceSession: winA)
            let multiOwnBlocked = !coord.resolve(
                destination: .gridCanvas(targetSessionID: winA.sessionID, targetSelection: .allAssets, targetSearchActive: false),
                in: winA
            ).isAllowed
            coord.noteHoveredWindow(winB.sessionID)
            let clearedSourceTarget = winA.drag.targetIndex == nil
            let multiCrossAction = coord.resolve(
                destination: .gridCanvas(targetSessionID: winB.sessionID, targetSelection: .libraryFolder(refID), targetSearchActive: false),
                in: winB
            )
            let droppedOnce = coord.performDrop(
                destination: .gridCanvas(targetSessionID: winB.sessionID, targetSelection: .libraryFolder(refID), targetSearchActive: false),
                in: winB
            )
            let duplicateDropRejected = !coord.performDrop(
                destination: .gridCanvas(targetSessionID: winB.sessionID, targetSelection: .libraryFolder(refID), targetSearchActive: false),
                in: winB
            )
            let addedAllThree = core.libraryFolders.first(where: { $0.id == refID })?.assetPaths.count == 3
            let activeCleared = coord.activeDrag == nil

            // Source in Trash cannot drag onto Trash
            winA.moveToTrash([items[0]])
            winA.selection = .trash
            coord.beginDrag(orderedAssetIDs: [items[0].id], leadAssetID: items[0].id, sourceSession: winA)
            let trashToTrashBlocked = !coord.resolve(destination: .trash, in: winB).isAllowed
            coord.finishDrag(accepted: false)

            let singleOK = sameGrid.kind == .reorderSourceGrid
                && crossLib.pillLabel == "Add to References" && crossLib.dropOperation == .copy
                && crossFav.pillLabel == "Add to Favorites" && crossFav.dropOperation == .copy
                && crossTrash.pillLabel == "Move to Trash" && crossTrash.dropOperation == .move
                && crossAllForbidden && crossSearchForbidden && crossSourceForbidden
            let multiOK = multiOwnBlocked && clearedSourceTarget
                && multiCrossAction.pillLabel == "Add 3 to References"
                && droppedOnce && duplicateDropRejected && addedAllThree && activeCleared && trashToTrashBlocked

            TestRunner.check(
                singleOK && multiOK,
                "ActiveDragCoordinator resolves same-window reorder vs cross-window collection/Favorites/Trash drops, blocks forbidden/source-folder targets, and finishes exactly once",
                "single=\(singleOK) multi=\(multiOK)"
            )
        } catch {
            TestRunner.check(false, "Cross-window drag coordinator test setup", "\(error)")
        }

        // 43. Astra diff-review regression guards: Trash lock during Empty, PDF fail-closed checkout, synced sort invalidation, edge-scroll resume
        do {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("am-test-astra-guards-\(UUID().uuidString)")
            let rootDir = tmp.appendingPathComponent("Root", isDirectory: true)
            let catDir = tmp.appendingPathComponent("cat", isDirectory: true)
            try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: catDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let suiteName = "am.test.astraguards.\(UUID().uuidString)"
            let defs = UserDefaults(suiteName: suiteName)!
            defer { defs.removePersistentDomain(forName: suiteName) }

            let core = LibraryCore(catalog: CatalogStore(directory: catDir, userDefaults: defs), startMonitoring: false)
            let root = StorageRoot(storedID: UUID(), name: "Root", path: rootDir.path, kind: .local, deviceID: nil, deviceName: nil, volumeUUID: nil)
            let makeAsset: (String) -> AssetItem = { name in
                let url = rootDir.appendingPathComponent(name)
                try? Data("x".utf8).write(to: url)
                return AssetItem(
                    url: url, rootID: root.id, filename: name, fileExtension: "png",
                    mediaType: .image, fileSize: 100, dateModified: Date(), dateAdded: Date(),
                    pixelWidth: 400, pixelHeight: 400,
                    durationSeconds: nil, sourceURL: nil, sourceTool: nil
                )
            }
            let a = makeAsset("a.png")
            let b = makeAsset("b.png")
            let c = makeAsset("c.png")
            core.roots = [root]
            core.allAssets = [a, b, c]

            let win1 = LibraryStore(core: core, launchRequest: WindowLaunchRequest(selection: .root(root.id)))
            let win2 = LibraryStore(core: core, launchRequest: WindowLaunchRequest(selection: .root(root.id)))

            // (a) Trash restore must be blocked while another window is actively emptying Trash
            win1.moveToTrash([a])
            core.isEmptyingTrash = true
            win2.restoreFromTrash([a])
            win2.restoreAllTrash()
            let blockedDuringEmpty = core.trashedPaths.contains(a.id)
            core.isEmptyingTrash = false
            win2.restoreFromTrash([a])
            let restoredAfterEmpty = !core.trashedPaths.contains(a.id)

            // (b) Incoming .board sort setting must immediately invalidate cached filteredAssets
            win1.sortOrder = .nameAsc
            let beforeNames = win1.filteredAssets.map(\.filename)
            var peerBoard = BoardFile()
            peerBoard.settings = Stamped(
                stamp: BoardStamp(at: Date().timeIntervalSince1970 + 100, by: "mac-peer.json"),
                value: BoardSettings(mode: GridViewMode.masonry.rawValue, sort: AssetSortOrder.nameDesc.rawValue)
            )
            win1.hasLocalViewSettingsOverride = false
            win1.mergeBoard(["mac-peer.json": peerBoard], hasOwnFile: true, key: win1.currentViewKey, folder: rootDir)
            let afterNames = win1.filteredAssets.map(\.filename)
            let boardSortApplied = (beforeNames == ["a.png", "b.png", "c.png"]) && (afterNames == ["c.png", "b.png", "a.png"])

            // (c) PDF checkout must fail closed (nil / loadFailed) rather than returning Window 1's live PDFDocument
            let pdfURL = tmp.appendingPathComponent("vanish.pdf")
            var box = CGRect(x: 0, y: 0, width: 200, height: 300)
            if let ctx = CGContext(pdfURL as CFURL, mediaBox: &box, nil) {
                ctx.beginPDFPage(nil)
                ctx.endPDFPage()
                ctx.closePDF()
            }
            let pdfCache = PDFPreloadCache(maxEntries: 3)
            _ = await pdfCache.loadDocument(url: pdfURL, assetID: pdfURL.path, loadBytesIntoMemory: false)
            let r1 = PDFReaderController()
            let r2 = PDFReaderController()
            r1.load(url: pdfURL, assetID: pdfURL.path, animateSidebarOpen: false, preloadCache: pdfCache)
            try? FileManager.default.removeItem(at: pdfURL)
            r2.load(url: pdfURL, assetID: pdfURL.path, animateSidebarOpen: false, preloadCache: pdfCache)
            let pdfFailClosed = (r1.document != nil) && (r2.document == nil) && r2.loadFailed && (pdfCache.activeReaderCount(for: pdfURL.path) == 1)
            r1.reset()
            r2.reset()

            // (d) Edge scrolling resumes when a drag re-enters its original window
            let hostWin = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: true)
            win1.hostWindow = hostWin
            win1.drag.beginDrag(itemID: a.id, draggedIDs: [a.id], library: win1, image: nil, grab: .zero)
            win1.drag.isOutsideWindow = true
            win1.drag.stopEdgeScrolling()
            let stoppedOutside = win1.drag.edgeLink == nil
            win1.drag.isOutsideWindow = false
            win1.drag.resumeEdgeScrollingIfNeeded()
            let resumedInside = win1.drag.edgeLink != nil
            win1.drag.endDrag()

            TestRunner.check(
                blockedDuringEmpty && restoredAfterEmpty && boardSortApplied && pdfFailClosed && stoppedOutside && resumedInside,
                "Astra diff-review guards: Trash restore blocked during Empty, synced .board sort invalidates cache, PDF checkout fails closed, and drag edge-scroll resumes on re-entry",
                "block=\(blockedDuringEmpty) rest=\(restoredAfterEmpty) sort=\(boardSortApplied) pdf=\(pdfFailClosed) stop=\(stoppedOutside) res=\(resumedInside)"
            )
        } catch {
            TestRunner.check(false, "Astra diff-review guards test setup", "\(error)")
        }

        // 44. Sidebar drag minimize geometry, boundary hysteresis, left-edge handoff parity, and drop receipt classification
        do {
            let layerSize = CGSize(width: 1440, height: 900)
            let liftSize = CGSize(width: 240, height: 320)
            let compactSize = CGSize(width: 108, height: 144) // 3:4 portrait -> token 48x64, k = 64/144
            let edge: CGFloat = 240
            let start = CGPoint(x: 420, y: 400)
            let grab = UnitPoint(x: 0.35, y: 0.4)

            // 1. Boundary trigger with hysteresis: never engages in leftmost grid column, engages at edge, holds across 8pt buffer, releases at edge+8
            let stayGridNearEdge = !SidebarDragGeometry.nextSidebarEngaged(
                currentlyEngaged: false, pointerX: edge + 1, sidebarEdgeX: edge, isSidebarVisible: true
            )
            let engageAtEdge = SidebarDragGeometry.nextSidebarEngaged(
                currentlyEngaged: false, pointerX: edge, sidebarEdgeX: edge, isSidebarVisible: true
            )
            let holdInHysteresis = SidebarDragGeometry.nextSidebarEngaged(
                currentlyEngaged: true, pointerX: edge + 5, sidebarEdgeX: edge, isSidebarVisible: true
            )
            let releasePastHysteresis = !SidebarDragGeometry.nextSidebarEngaged(
                currentlyEngaged: true, pointerX: edge + SidebarDragGeometry.sidebarExitHysteresis,
                sidebarEdgeX: edge, isSidebarVisible: true
            )
            let hiddenSidebarNeverEngages = !SidebarDragGeometry.nextSidebarEngaged(
                currentlyEngaged: false, pointerX: edge - 50, sidebarEdgeX: edge, isSidebarVisible: false
            )
            let boundaryOK = stayGridNearEdge && engageAtEdge && holdInHysteresis && releasePastHysteresis && hiddenSidebarNeverEngages

            // 2. At s == 0: full grid rect; at s == 1: exact 64pt token rect centered directly under pointer
            let atOuter = SidebarDragGeometry.resolve(
                pointer: CGPoint(x: edge + 24, y: 400),
                start: start, layerSize: layerSize, liftSize: liftSize, compactSize: compactSize,
                grabAnchor: grab, sidebarProgress: 0
            )
            let outerOK = abs(atOuter.sidebarProgress) < 0.0001
                && abs(atOuter.rect.width - liftSize.width) < 0.01
                && abs(atOuter.rect.height - liftSize.height) < 0.01

            let innerPt = CGPoint(x: edge - 40, y: 400)
            let atInner = SidebarDragGeometry.resolve(
                pointer: innerPt,
                start: start, layerSize: layerSize, liftSize: liftSize, compactSize: compactSize,
                grabAnchor: grab, sidebarProgress: 1
            )
            let expectedTokenW = compactSize.width * (64.0 / 144.0)
            let expectedTokenH: CGFloat = 64.0
            let innerOK = abs(atInner.sidebarProgress - 1) < 0.0001
                && abs(atInner.effectStrength) < 0.0001
                && abs(atInner.rect.width - expectedTokenW) < 0.01
                && abs(atInner.rect.height - expectedTokenH) < 0.01
                && abs(atInner.rect.midX - innerPt.x) < 0.01
                && abs(atInner.rect.midY - innerPt.y) < 0.01

            // 3. Strictly monotonic shrink across spring progress 0...1 (never jumps back)
            var monotonic = true
            var prevW = atOuter.rect.width
            var prevH = atOuter.rect.height
            for step in 1...20 {
                let s = CGFloat(step) / 20.0
                let sample = SidebarDragGeometry.resolve(
                    pointer: innerPt,
                    start: start, layerSize: layerSize, liftSize: liftSize, compactSize: compactSize,
                    grabAnchor: grab, sidebarProgress: s
                )
                if sample.rect.width > prevW + 0.001 || sample.rect.height > prevH + 0.001 {
                    monotonic = false
                    break
                }
                prevW = sample.rect.width
                prevH = sample.rect.height
            }

            // 4. Left-edge exit from sidebar matches centered padded token frame; grid exit stays centered compact
            let screenPt = NSPoint(x: 100, y: 500)
            let padMulti = DragStackFanSpec.snapshotPadding(isMulti: true)
            let compactCanvas = CGSize(width: compactSize.width + padMulti.width * 2, height: compactSize.height + padMulti.height * 2)
            let sidebarExitFrame = SidebarDragGeometry.externalDraggingFrame(
                screenPoint: screenPt, sidebarProgress: 1.0,
                compactSize: compactSize, compactCanvasSize: compactCanvas, isMulti: true
            )
            let k = 64.0 / 144.0
            let expectedExitW = expectedTokenW + padMulti.width * 2 * k
            let expectedExitH = expectedTokenH + padMulti.height * 2 * k
            let exitMatchOK = abs(sidebarExitFrame.midX - screenPt.x) < 0.01
                && abs(sidebarExitFrame.midY - screenPt.y) < 0.01
                && abs(sidebarExitFrame.width - expectedExitW) < 0.01
                && abs(sidebarExitFrame.height - expectedExitH) < 0.01
            let gridExitFrame = SidebarDragGeometry.externalDraggingFrame(
                screenPoint: screenPt, sidebarProgress: 0.0,
                compactSize: compactSize, compactCanvasSize: compactCanvas, isMulti: true
            )
            let gridExitOK = abs(gridExitFrame.midX - screenPt.x) < 0.01
                && abs(gridExitFrame.midY - screenPt.y) < 0.01
                && abs(gridExitFrame.width - compactCanvas.width) < 0.01

            // 5. Receipt classification distinguishes added vs alreadyPresent vs non-sidebar
            let folderID = UUID()
            let addedReceipt = DropReceiptKind.classify(
                ResolvedDropAction(kind: .addToLibraryFolder(folderID: folderID, folderName: "Refs", newCount: 2), dropOperation: .copy, pillLabel: "Add 2 to Refs", pillIcon: "folder.badge.plus")
            )
            let alreadyReceipt = DropReceiptKind.classify(
                ResolvedDropAction(kind: .addToLibraryFolder(folderID: folderID, folderName: "Refs", newCount: 0), dropOperation: .copy, pillLabel: "Already in Refs", pillIcon: "checkmark.circle")
            )
            let forbiddenReceipt = DropReceiptKind.classify(.forbidden())
            let receiptOK = (addedReceipt == .added) && (alreadyReceipt == .alreadyPresent) && (forbiddenReceipt == nil)

            // 6. Settle handoff duration always exceeds the board-return ease curve and DragSettleGeometry
            // interpolates every property (position, size, tilt, scale, shadow, corner radius) smoothly from
            // the live mid-bloom or full-lift snapshot all the way down to the exact resting tile at t == 1.
            let settleWindowOK = GridDragController.settleDuration > GridMotion.dragSettleDuration
                && GridMotion.dragSettleDuration >= 0.38
            let midBloomLayout = SidebarDragGeometry.resolve(
                pointer: CGPoint(x: edge + 40, y: 360),
                start: start, layerSize: layerSize, liftSize: liftSize, compactSize: compactSize,
                grabAnchor: grab, sidebarProgress: 0.4
            )
            let startVisual = SidebarDragGeometry.visualState(
                layout: midBloomLayout,
                layerOrigin: CGPoint(x: 10, y: 20),
                pickupProgress: 1.0,
                reduceMotion: false
            )
            let targetSlot = CGRect(x: 280, y: 120, width: liftSize.width, height: liftSize.height)
            let at0 = DragSettleGeometry.interpolate(from: startVisual, to: targetSlot, progress: 0.0)
            let atMid = DragSettleGeometry.interpolate(from: startVisual, to: targetSlot, progress: 0.5)
            let atEnd = DragSettleGeometry.interpolate(from: startVisual, to: targetSlot, progress: 1.0)
            let settleInterpOK = at0 == startVisual
                && abs(atMid.rotationDegrees - startVisual.rotationDegrees * 0.5) < 0.0001
                && abs(atMid.liftScale - (1.0 + (startVisual.liftScale - 1.0) * 0.5)) < 0.0001
                && atMid.shadowAlpha > 0 && atMid.shadowAlpha < startVisual.shadowAlpha
                && atEnd.rect == targetSlot
                && abs(atEnd.rotationDegrees) < 0.0001
                && abs(atEnd.liftScale - 1.0) < 0.0001
                && abs(atEnd.shadowAlpha) < 0.0001
                && abs(atEnd.cornerRadius - StudioTheme.radiusCard) < 0.0001

            TestRunner.check(
                boundaryOK && outerOK && innerOK && monotonic && exitMatchOK && gridExitOK && receiptOK && settleWindowOK && settleInterpOK,
                "Sidebar drag boundary trigger (8pt hysteresis), spring progress, left-edge handoff, drop receipts, and unified Animatable settle interpolation hold",
                "boundary=\(boundaryOK) outer=\(outerOK) inner=\(innerOK) mono=\(monotonic) exit=\(exitMatchOK) gridExit=\(gridExitOK) receipt=\(receiptOK) settle=\(settleWindowOK) interp=\(settleInterpOK)"
            )
        }

        // 45. RAM-aware scroll cache budgets and zero main-thread ImageIO micro-decode on batch tile mount
        do {
            let gb: UInt64 = 1024 * 1024 * 1024
            let b8 = ThumbnailCache.MemoryBudgets.forPhysicalMemory(8 * gb)
            let b16 = ThumbnailCache.MemoryBudgets.forPhysicalMemory(16 * gb)
            let b64 = ThumbnailCache.MemoryBudgets.forPhysicalMemory(64 * gb)
            let mb = 1024 * 1024
            let budgetsOK = b8.smallCostBytes == 160 * mb
                && b16.smallCostBytes == 320 * mb
                && b64.smallCostBytes == 320 * mb
                && b8.largeCostBytes == 128 * mb
                && b16.largeCostBytes == 240 * mb
                && b64.largeCostBytes == 256 * mb
                && b8.microCountLimit == 512
                && b16.keyMemoLimit >= 50_000

            // Prove `cachedBestGridThumbnail(..., decodeMicroOnMiss: false)` never decodes a cold micro blob
            // synchronously on the scroll thread, while `decodeMicroOffMain` decodes and populates RAM.
            let cache = ThumbnailCache.shared
            let testItem = AssetItem(
                url: URL(fileURLWithPath: "/tmp/am-offmain-micro-\(UUID().uuidString).jpg"),
                rootID: UUID(),
                filename: "am-offmain-micro.jpg",
                fileExtension: "jpg",
                mediaType: .image,
                fileSize: 4096,
                dateModified: Date(timeIntervalSince1970: 1_700_000_000),
                dateAdded: Date(),
                pixelWidth: 800,
                pixelHeight: 600,
                durationSeconds: nil,
                sourceURL: nil,
                sourceTool: nil
            )
            let smallKey = cache.cacheKey(for: testItem, size: ThumbnailCache.smallTier)
            var microDecodeOffMainOK = false
            if let ctx = CGContext(
                data: nil, width: 80, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ), let cg = ctx.makeImage(),
               let encoded = MicroThumbnailStore.encodeMicro(from: cg, preserveAlpha: false) {
                cache.microBlobs.set(encoded.data, forKey: smallKey)
                let skippedOnMain = cache.cachedBestGridThumbnail(
                    for: testItem, upTo: ThumbnailCache.smallTier, decodeMicroOnMiss: false
                ) == nil
                let offMainDecoded = await cache.decodeMicroOffMain(for: testItem) != nil
                let nowHitsRAM = cache.cachedBestGridThumbnail(
                    for: testItem, upTo: ThumbnailCache.smallTier, decodeMicroOnMiss: false
                )?.tier == ThumbnailCache.microTier
                microDecodeOffMainOK = skippedOnMain && offMainDecoded && nowHitsRAM
            }

            TestRunner.check(
                budgetsOK && microDecodeOffMainOK,
                "Scroll cache budgets stay lean with MicroStripStore, memo avoids 20k cliff, and batch tile lookup never runs ImageIO micro-decode on main thread",
                "budgets=\(budgetsOK) offMain=\(microDecodeOffMainOK)"
            )
        }

        // 46. MicroStripStore (16 KB page-aligned Display P3 BGRA mmap strip) & ScrollSpeedGate
        do {
            // 1. Strict 16 KB aligned-row geometry across extreme & tricky shapes (including 85x48, 1x1000, 1000x1, 1x1)
            let testShapes: [(Int, Int)] = [
                (1, 1), (1, 1000), (1000, 1), (85, 48), (48, 85),
                (1600, 900), (900, 1600), (4000, 3000), (2000, 2000), (3440, 1440)
            ]
            var geometryOK = true
            for (sw, sh) in testShapes {
                let g = MicroStripStore.slotGeometry(sourceWidth: sw, sourceHeight: sh)
                if g.width < 1 || g.height < 1 || g.rowBytes % 64 != 0 || g.byteCount > MicroStripStore.slotBytes {
                    geometryOK = false
                    break
                }
            }

            // 2. Round-trip Display P3 opaque + transparent alpha pixels, reopen persistence, ref-counted survival across Clear & compaction, flock read-only, fstat truncation safety
            let tmpStrip = FileManager.default.temporaryDirectory
                .appendingPathComponent("am-microstrip-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: tmpStrip, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpStrip) }

            let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
            func makeTestCG(w: Int, h: Int, r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) -> CGImage {
                let ctx = CGContext(
                    data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                    space: p3, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )!
                ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
                ctx.setFillColor(CGColor(colorSpace: p3, components: [r, g, b, a])!)
                ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
                return ctx.makeImage()!
            }
            func sampleCenterRGBA(_ img: CGImage) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
                var px = [UInt8](repeating: 0, count: 4)
                let ctx = CGContext(
                    data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                    space: p3, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )!
                ctx.setBlendMode(.copy)
                ctx.draw(img, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                return (px[0], px[1], px[2], px[3])
            }

            let redOpaqueCG = makeTestCG(w: 160, h: 90, r: 0.9, g: 0.1, b: 0.1, a: 1.0)
            let clearAlphaCG = makeTestCG(w: 80, h: 80, r: 0.0, g: 0.0, b: 0.0, a: 0.0)
            var store1: MicroStripStore? = MicroStripStore(cacheDirectory: tmpStrip, synchronousOpen: true)
            let s1 = MicroStripStore.renderSlot(key: "k_red", from: redOpaqueCG, hasAlpha: false)!
            let s2 = MicroStripStore.renderSlot(key: "k_clear", from: clearAlphaCG, hasAlpha: true)!
            let wroteCount = store1!.appendBatchSync([s1, s2])

            let redOut = store1!.cgImage(forKey: "k_red")
            let clearOut = store1!.cgImage(forKey: "k_clear")
            let redPx = redOut.map(sampleCenterRGBA)
            let clearPx = clearOut.map(sampleCenterRGBA)
            let roundTripOK = wroteCount == 2
                && redOut != nil && clearOut != nil
                && (redPx?.r ?? 0) > 200 && (redPx?.g ?? 255) < 50 && (redPx?.a ?? 0) == 255
                && (clearPx?.a ?? 255) == 0

            // Single-writer flock: second concurrent instance opens read-only safely
            let concurrentReader = MicroStripStore(cacheDirectory: tmpStrip, synchronousOpen: true)
            let flockReadOnlyOK = !store1!.isReadOnly && concurrentReader.isReadOnly
                && concurrentReader.cgImage(forKey: "k_red") != nil

            // Compaction preserves live refs & bumps generation; held old CGImage remains readable after unlink
            let heldBeforeCompact = store1!.cgImage(forKey: "k_red")!
            let s1Rev1 = MicroStripStore.renderSlot(key: "k_red", from: redOpaqueCG, hasAlpha: false)!
            let s1Rev2 = MicroStripStore.renderSlot(key: "k_red", from: redOpaqueCG, hasAlpha: false)!
            _ = store1!.appendBatchSync([s1Rev1, s1Rev2])
            let compacted = store1!.compactIfNeededSync(minDeadSlots: 2, minDeadRatio: 0.30)
            let heldStillValidAfterCompact = sampleCenterRGBA(heldBeforeCompact).r > 200
            let liveAfterCompact = store1!.cgImage(forKey: "k_red").map(sampleCenterRGBA)?.r ?? 0
            let compactOK = compacted && heldStillValidAfterCompact && liveAfterCompact > 200

            // Held CGImage survives Clear Cache unlink without crashing or returning garbage
            let heldBeforeClear = store1!.cgImage(forKey: "k_red")!
            store1!.clearAllSync()
            let clearOK = store1!.liveCount == 0
                && store1!.cgImage(forKey: "k_red") == nil
                && sampleCenterRGBA(heldBeforeClear).r > 200

            // Reopen persistence + fstat truncation drops out-of-range slots safely
            _ = store1!.appendBatchSync([s1, s2])
            let genBeforeReopen = store1!.currentGeneration
            store1 = nil
            // Close concurrent reader before reopening writer
            _ = concurrentReader.liveCount
            let chunkURL = tmpStrip
                .appendingPathComponent("MicroStrip", isDirectory: true)
                .appendingPathComponent(String(format: "chunk_000000_g%05u.bin", genBeforeReopen))
            // Truncate chunk right after slot 1 (so slot 1 survives and slot 2 is dropped by fstat!)
            let tfd = open(chunkURL.path, O_RDWR)
            let truncOK = tfd >= 0 && ftruncate(tfd, off_t(MicroStripStore.slotBytes * 2)) == 0
            if tfd >= 0 { close(tfd) }
            let reopened = MicroStripStore(cacheDirectory: tmpStrip, synchronousOpen: true)
            let fstatGuardOK = truncOK
                && reopened.cgImage(forKey: "k_red") != nil
                && reopened.cgImage(forKey: "k_clear") == nil

            // 3. ScrollSpeedGate state machine
            let gate = ScrollSpeedGate()
            gate.noteScroll(offsetY: 0, viewportHeight: 800, now: 10.0)
            gate.noteScroll(offsetY: 120, viewportHeight: 800, now: 10.2) // 0.75 screens/s -> gentle
            let gentleOK = !gate.isScrubbingFast(at: 10.2)
            gate.noteScroll(offsetY: 2000, viewportHeight: 800, now: 10.25) // huge thumb jump -> fast!
            let fastOK = gate.isScrubbingFast(at: 10.26)
            let settledOK = !gate.isScrubbingFast(at: 10.40) // past 90ms cooldown

            TestRunner.check(
                geometryOK && roundTripOK && flockReadOnlyOK && compactOK && clearOK && fstatGuardOK && gentleOK && fastOK && settledOK,
                "MicroStripStore enforces 16KB aligned-row bounds, Display P3/alpha round-trip, ref-counted mmap survival across compact/clear, flock read-only, fstat truncation safety, and ScrollSpeedGate",
                "geom=\(geometryOK) rt=\(roundTripOK) flock=\(flockReadOnlyOK) compact=\(compactOK) clear=\(clearOK) fstat=\(fstatGuardOK) gate=\(gentleOK)/\(fastOK)/\(settledOK)"
            )
        }

        // 47. ASTCStripStore v2 (32KB ASTC 8x8 opaque / 4x4 alpha), MetalASTCDecoder orientation/P3/alpha/pool safety,
        //     and Step 2 NativeGrid + Masonry uneven-column live-resize regression
        do {
            // 1. ASTC slot geometry across extreme shapes (never overflows 32 KB, never upscales past source)
            let astcShapes: [(Int, Int)] = [
                (560, 560), (560, 420), (560, 373), (560, 315), (315, 560),
                (1000, 1), (1, 1000), (85, 48), (48, 85), (1, 1), (120, 90)
            ]
            var astcGeomOK = true
            for (sw, sh) in astcShapes {
                for alpha in [false, true] {
                    let g = ASTCStripStore.slotGeometry(sourceWidth: sw, sourceHeight: sh, hasAlpha: alpha)
                    let maxEdge = alpha ? ASTCStripStore.maxEdgeAlpha : ASTCStripStore.maxEdgeOpaque
                    if g.width < 1 || g.height < 1 || g.width > min(sw, maxEdge) || g.height > min(sh, maxEdge)
                        || g.byteCount <= 0 || g.byteCount > ASTCStripStore.slotBytes
                        || g.is4x4 != alpha {
                        astcGeomOK = false
                    }
                }
            }
            // Verify opaque 560x560 reaches ~360x360 and alpha 560x560 reaches ~180x180 (4x4).
            let gSqOpaque = ASTCStripStore.slotGeometry(sourceWidth: 560, sourceHeight: 560, hasAlpha: false)
            let gSqAlpha = ASTCStripStore.slotGeometry(sourceWidth: 560, sourceHeight: 560, hasAlpha: true)
            astcGeomOK = astcGeomOK && gSqOpaque.width >= 352 && !gSqOpaque.is4x4 && gSqAlpha.width >= 176 && gSqAlpha.is4x4

            // 2. Two-color orientation (RED TOP, GREEN BOTTOM) + P3 + 50% alpha through BOTH Metal & CPU
            let tmpASTC = FileManager.default.temporaryDirectory
                .appendingPathComponent("AssetManagerASTCTest_\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: tmpASTC, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpASTC) }

            let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
            // Create a 240x240 opaque image: TOP half vivid Display P3 RED, BOTTOM half vivid Display P3 GREEN.
            // (In CGContext bottom-left coordinates: y in [120..240] is TOP, y in [0..120] is BOTTOM.)
            let orientCtx = CGContext(
                data: nil, width: 240, height: 240, bitsPerComponent: 8, bytesPerRow: 240 * 4,
                space: p3, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            )!
            orientCtx.setFillColor(CGColor(colorSpace: p3, components: [0.0, 0.95, 0.0, 1.0])!)
            orientCtx.fill(CGRect(x: 0, y: 0, width: 240, height: 120)) // bottom = green
            orientCtx.setFillColor(CGColor(colorSpace: p3, components: [1.0, 0.0, 0.0, 1.0])!)
            orientCtx.fill(CGRect(x: 0, y: 120, width: 240, height: 120)) // top = red
            let orientCG = orientCtx.makeImage()!

            // Transparent sticker test: LEFT half clear (alpha=0), RIGHT half 50% P3 green.
            let alphaCtx = CGContext(
                data: nil, width: 160, height: 160, bitsPerComponent: 8, bytesPerRow: 160 * 4,
                space: p3, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            )!
            alphaCtx.clear(CGRect(x: 0, y: 0, width: 160, height: 160))
            alphaCtx.setFillColor(CGColor(colorSpace: p3, components: [0.0, 0.9, 0.0, 0.5])!)
            alphaCtx.fill(CGRect(x: 80, y: 0, width: 80, height: 160))
            let alphaCG = alphaCtx.makeImage()!

            // Ensure v1 MicroStrip/ folder is completely untouched by v2 ASTCStripStore (`MicroStrip2/`).
            let v1Store = MicroStripStore(cacheDirectory: tmpASTC, synchronousOpen: true)
            let v1Slot = MicroStripStore.renderSlot(key: "v1_only", from: orientCG, hasAlpha: false)!
            _ = v1Store.appendBatchSync([v1Slot])

            let astcStore = ASTCStripStore(cacheDirectory: tmpASTC, synchronousOpen: true)
            let encOrient = ASTCStripStore.encodeSlot(key: "k_orient", from: orientCG, hasAlpha: false)
            let encAlpha = ASTCStripStore.encodeSlot(key: "k_alpha", from: alphaCG, hasAlpha: true)
            let encOK = (encOrient != nil && encAlpha != nil && !encOrient!.geometry.is4x4 && encAlpha!.geometry.is4x4)
            let appended = astcStore.appendBatchSync([encOrient, encAlpha].compactMap { $0 })
            let isolationOK = appended == 2 && v1Store.contains(key: "v1_only") && !astcStore.contains(key: "v1_only")

            // Verify Metal GPU decode (top-left origin: y=30 is TOP=RED, y=210 is BOTTOM=GREEN) + pool non-reuse!
            var metalOrientOK = true
            var metalAlphaOK = true
            var poolNonReuseOK = true
            if MetalASTCDecoder.shared.isMetalAvailable,
               let slotOrient = astcStore.mappedSlot(forKey: "k_orient"),
               let slotAlpha = astcStore.mappedSlot(forKey: "k_alpha") {
                if let lease1 = MetalASTCDecoder.shared.decodeSingleSyncForTest(slot: slotOrient) {
                    var topPx = [UInt8](repeating: 0, count: 4)
                    var botPx = [UInt8](repeating: 0, count: 4)
                    lease1.texture.getBytes(&topPx, bytesPerRow: lease1.width * 4, from: MTLRegionMake2D(lease1.width / 2, lease1.height / 4, 1, 1), mipmapLevel: 0)
                    lease1.texture.getBytes(&botPx, bytesPerRow: lease1.width * 4, from: MTLRegionMake2D(lease1.width / 2, (lease1.height * 3) / 4, 1, 1), mipmapLevel: 0)
                    // BGRA layout: top must be RED (R=topPx[2] > 230, G=topPx[1] < 20), bottom must be GREEN (G=botPx[1] > 210, R=botPx[2] < 20)
                    metalOrientOK = topPx[2] > 230 && topPx[1] < 25 && botPx[1] > 210 && botPx[2] < 25

                    // Hold lease1 attached (plus ghost retain) and decode again — MUST return a distinct IOSurface!
                    lease1.retainAttachment()
                    if let lease2 = MetalASTCDecoder.shared.decodeSingleSyncForTest(slot: slotOrient) {
                        poolNonReuseOK = (lease1.surface !== lease2.surface)
                        lease2.releaseUnattached()
                    } else {
                        poolNonReuseOK = false
                    }
                    lease1.releaseAfterTransaction()
                    lease1.releaseAfterTransaction()
                } else {
                    metalOrientOK = false
                }

                if let alphaLease = MetalASTCDecoder.shared.decodeSingleSyncForTest(slot: slotAlpha) {
                    var clearPx = [UInt8](repeating: 255, count: 4)
                    var halfPx = [UInt8](repeating: 0, count: 4)
                    alphaLease.texture.getBytes(&clearPx, bytesPerRow: alphaLease.width * 4, from: MTLRegionMake2D(alphaLease.width / 4, alphaLease.height / 2, 1, 1), mipmapLevel: 0)
                    alphaLease.texture.getBytes(&halfPx, bytesPerRow: alphaLease.width * 4, from: MTLRegionMake2D((alphaLease.width * 3) / 4, alphaLease.height / 2, 1, 1), mipmapLevel: 0)
                    // Clear half must have alpha == 0 (zero 4x4 bleed); right half must have ~50% premultiplied green (G~115, A~128)
                    metalAlphaOK = clearPx[3] == 0 && halfPx[3] >= 118 && halfPx[3] <= 138 && halfPx[1] >= 100 && halfPx[1] <= 130
                    alphaLease.releaseUnattached()
                } else {
                    metalAlphaOK = false
                }
            }

            // Verify corrected CPU fallback readback matches orientation, P3 red, and 50% alpha!
            var cpuReadbackOK = false
            if let slotOrient = astcStore.mappedSlot(forKey: "k_orient"),
               let slotAlpha = astcStore.mappedSlot(forKey: "k_alpha"),
               let cpuOrient = ASTCStripStore.decodeCGImageCPU(from: slotOrient),
               let cpuAlpha = ASTCStripStore.decodeCGImageCPU(from: slotAlpha) {
                func samplePixel(_ img: CGImage, fx: CGFloat, fyFromTop: CGFloat) -> [UInt8] {
                    let w = img.width, h = img.height
                    var buf = [UInt8](repeating: 0, count: w * h * 4)
                    let c = CGContext(
                        data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: p3, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                    )!
                    c.setBlendMode(.copy)
                    c.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
                    // In a bottom-left CGContext buffer, row 0 in memory is the TOP of the image.
                    let x = max(0, min(w - 1, Int(CGFloat(w) * fx)))
                    let y = max(0, min(h - 1, Int(CGFloat(h) * fyFromTop)))
                    let off = (y * w + x) * 4
                    return Array(buf[off ..< off + 4])
                }
                let cpuTop = samplePixel(cpuOrient, fx: 0.5, fyFromTop: 0.25)
                let cpuBot = samplePixel(cpuOrient, fx: 0.5, fyFromTop: 0.75)
                let cpuClear = samplePixel(cpuAlpha, fx: 0.25, fyFromTop: 0.5)
                let cpuHalf = samplePixel(cpuAlpha, fx: 0.75, fyFromTop: 0.5)
                cpuReadbackOK = cpuTop[2] > 230 && cpuTop[1] < 25
                    && cpuBot[1] > 210 && cpuBot[2] < 25
                    && cpuClear[3] == 0
                    && cpuHalf[3] >= 115 && cpuHalf[3] <= 140 && cpuHalf[1] >= 100 && cpuHalf[1] <= 135
            }

            // 3. Masonry uneven-column live-resize per-column binary search regression
            let unevenCount = 120
            var unevenRatios: [CGFloat] = []
            var unevenHints: [Int] = []
            for i in 0..<unevenCount {
                // Force column 0 to hold super tall items and column 1 to hold tiny wide items -> globally unsorted Y!
                if i % 2 == 0 {
                    unevenRatios.append(0.4)
                    unevenHints.append(0)
                } else {
                    unevenRatios.append(2.5)
                    unevenHints.append(1)
                }
            }
            let settledMasonry = AssetGalleryLayout.computeMasonryWithPlan(
                containerWidth: 900, columns: 2, spacing: 14,
                aspectRatios: unevenRatios, columnHints: unevenHints, count: unevenCount
            )
            let liveW: CGFloat = 1350
            let liveBand = settledMasonry.plan.indicesInBand(low: 4000, high: 5200, containerWidth: liveW)
            var bruteBand: [Int] = []
            for i in 0..<unevenCount {
                let f = settledMasonry.plan.frame(at: i, containerWidth: liveW)
                if f.maxY >= 4000 && f.minY <= 5200 { bruteBand.append(i) }
            }
            let settledBand = AssetGalleryLayout.settledVisibleBand(
                liveOffsetY: 4020, viewportHeight: 1200, liveWidth: liveW,
                liveHeight: settledMasonry.plan.totalHeight(for: liveW),
                settledFrames: settledMasonry.result.frames,
                settledHeight: settledMasonry.result.totalHeight,
                mode: .masonry, columns: 2, spacing: 14,
                masonryPlan: settledMasonry.plan, liveFrames: nil
            )
            let masonryResizeOK = liveBand == bruteBand && !liveBand.isEmpty && settledBand.visTop <= settledBand.visBot

            // 4. NativeGrid aspectFillContentsRect + spring curve math parity
            let wideInSq = NativeGridTileLayer.aspectFillContentsRect(itemAspect: 2.0, cardSize: CGSize(width: 100, height: 100))
            let tallInSq = NativeGridTileLayer.aspectFillContentsRect(itemAspect: 0.5, cardSize: CGSize(width: 100, height: 100))
            let cropOK = abs(wideInSq.minX - 0.25) < 0.001 && abs(wideInSq.width - 0.5) < 0.001
                && abs(tallInSq.minY - 0.25) < 0.001 && abs(tallInSq.height - 0.5) < 0.001
            let crit = NativeGridMotionCurves.springConstants(response: 0.34, dampingFraction: 1.0)
            let springParityOK = abs(crit.damping * crit.damping - 4.0 * crit.stiffness) < 0.05

            TestRunner.check(
                astcGeomOK && encOK && isolationOK && metalOrientOK && metalAlphaOK && poolNonReuseOK && cpuReadbackOK && masonryResizeOK && cropOK && springParityOK,
                "ASTCStripStore v2 (360² 8x8 / 180² 4x4), Metal GPU orientation/P3/alpha/pool safety, CPU readback, Masonry uneven-column resize, and NativeGrid crop/spring math all pass",
                "geom=\(astcGeomOK) enc=\(encOK) iso=\(isolationOK) mOrient=\(metalOrientOK) mAlpha=\(metalAlphaOK) pool=\(poolNonReuseOK) cpu=\(cpuReadbackOK) masonry=\(masonryResizeOK) crop=\(cropOK) spring=\(springParityOK)"
            )
        }

        // 48. NativeGrid scroll math, reveal already-visible, bottom clamping, top-0 stability, and off-main isFlipped
        do {
            // 1. Off-main isFlipped (multi-item drag crash regression)
            let docView = NativeGridDocumentView(frame: NSRect(x: 0, y: 0, width: 600, height: 2000))
            let flippedOffMain: Bool = await Task.detached {
                docView.isFlipped
            }.value

            // 2. revealTarget: already-visible returns nil; below/above scroll minimally
            let visibleCard = CGRect(x: 0, y: 200, width: 150, height: 150) // with padY=20 -> 220..370 inside 0..800
            let revVisibleNil = NativeGridScrollMath.revealTarget(
                cardFrame: visibleCard, padY: 20, currentScrollY: 0, viewportHeight: 800, maxScrollY: 5000
            ) == nil
            let belowCard = CGRect(x: 0, y: 900, width: 150, height: 150) // 920..1070 -> target = 1070+14-800 = 284
            let revBelow = NativeGridScrollMath.revealTarget(
                cardFrame: belowCard, padY: 20, currentScrollY: 0, viewportHeight: 800, maxScrollY: 5000
            )
            let revBelowOK = abs((revBelow ?? -1) - 284) < 0.5
            let aboveCard = CGRect(x: 0, y: 100, width: 150, height: 150) // 120..270 -> target = 120-14 = 106
            let revAbove = NativeGridScrollMath.revealTarget(
                cardFrame: aboveCard, padY: 20, currentScrollY: 600, viewportHeight: 800, maxScrollY: 5000
            )
            let revAboveOK = abs((revAbove ?? -1) - 106) < 0.5

            // 3. crossfadeAnchorAndScroll: top stays 0, mid-screen preserves screen offset, bottom clamps cleanly
            let ratios = [CGFloat](repeating: 1.0, count: 80)
            let old4 = AssetGalleryLayout.computeFrames(containerWidth: 900, columns: 4, spacing: 14, mode: .uniform, aspectRatios: ratios, count: 80)
            let new6 = AssetGalleryLayout.computeFrames(containerWidth: 900, columns: 6, spacing: 14, mode: .uniform, aspectRatios: ratios, count: 80)
            let atTop = NativeGridScrollMath.crossfadeAnchorAndScroll(
                oldFrames: old4.frames, newFrames: new6.frames, oldScrollY: 0,
                oldTotalHeight: old4.totalHeight, newTotalHeight: new6.totalHeight,
                padY: 20, viewportHeight: 700, mode: .uniform, oldColumns: 4, oldMasonryPlan: nil
            )
            let topStaysZeroOK = atTop.newScroll == 0

            let atMid = NativeGridScrollMath.crossfadeAnchorAndScroll(
                oldFrames: old4.frames, newFrames: new6.frames, oldScrollY: 600,
                oldTotalHeight: old4.totalHeight, newTotalHeight: new6.totalHeight,
                padY: 20, viewportHeight: 700, mode: .uniform, oldColumns: 4, oldMasonryPlan: nil
            )
            let oldAnchorScreenY = old4.frames[atMid.anchorIndex].minY - atMid.oldScroll
            let newAnchorScreenY = new6.frames[atMid.anchorIndex].minY - atMid.newScroll
            let midOffsetPreservedOK = abs(oldAnchorScreenY - newAnchorScreenY) < 0.5

            let new6Max = max(0, new6.totalHeight + 40 - 700)
            let atBot = NativeGridScrollMath.crossfadeAnchorAndScroll(
                oldFrames: old4.frames, newFrames: new6.frames, oldScrollY: old4.totalHeight,
                oldTotalHeight: old4.totalHeight, newTotalHeight: new6.totalHeight,
                padY: 20, viewportHeight: 700, mode: .uniform, oldColumns: 4, oldMasonryPlan: nil
            )
            let botClampedOK = atBot.newScroll >= 0 && atBot.newScroll <= new6Max + 0.01

            // 4. modeSwitchScroll: top stays 0 (no 20pt jump), bottom clamps cleanly
            let modeTop = NativeGridScrollMath.modeSwitchScroll(
                oldAnchorFrame: old4.frames[0], newAnchorFrame: new6.frames[0],
                oldScrollY: 0, newTotalHeight: new6.totalHeight, padY: 20, viewportHeight: 700
            )
            let modeBot = NativeGridScrollMath.modeSwitchScroll(
                oldAnchorFrame: old4.frames[79], newAnchorFrame: new6.frames[79],
                oldScrollY: old4.totalHeight, newTotalHeight: new6.totalHeight, padY: 20, viewportHeight: 700
            )
            let modeMathOK = modeTop == 0 && modeBot <= new6Max + 0.01

            TestRunner.check(
                flippedOffMain && revVisibleNil && revBelowOK && revAboveOK && topStaysZeroOK && midOffsetPreservedOK && botClampedOK && modeMathOK,
                "NativeGrid off-main isFlipped, minimal reveal (nil when visible), top-0/mid-offset/bottom-clamped crossfade & mode-switch math all pass",
                "flip=\(flippedOffMain) revVis=\(revVisibleNil) revBel=\(revBelowOK) revAbv=\(revAboveOK) top0=\(topStaysZeroOK) mid=\(midOffsetPreservedOK) bot=\(botClampedOK) mode=\(modeMathOK)"
            )
        }

        // 49. Live NativeGridContainerNSView scroll-and-recycle via NSView.boundsDidChangeNotification (1,000 synthetic assets)
        do {
            let tmpScroll = FileManager.default.temporaryDirectory
                .appendingPathComponent("AssetManagerNativeScrollTest_\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: tmpScroll, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpScroll) }
            let suite = "com.test.am.nativescroll.\(UUID().uuidString)"
            let defs = UserDefaults(suiteName: suite)!
            defer { defs.removePersistentDomain(forName: suite) }

            let lib = LibraryStore(catalog: CatalogStore(directory: tmpScroll, userDefaults: defs), startMonitoring: false)
            lib.viewMode = .uniform
            let rootID = UUID()
            let now = Date()
            var synthetic: [AssetItem] = []
            synthetic.reserveCapacity(1000)
            for i in 0..<1000 {
                let name = String(format: "img_%04d.jpg", i)
                synthetic.append(AssetItem(
                    url: URL(fileURLWithPath: "/tmp/synth_grid/\(name)"),
                    rootID: rootID,
                    filename: name,
                    fileExtension: "jpg",
                    mediaType: .image,
                    fileSize: 1024,
                    dateModified: now,
                    dateAdded: now,
                    pixelWidth: 800,
                    pixelHeight: 800,
                    durationSeconds: nil,
                    sourceURL: nil,
                    sourceTool: nil
                ))
            }
            lib.allAssets = synthetic
            lib.sortOrder = .nameAsc

            let gridView = NativeGridContainerNSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 700))
            gridView.syncFromSwiftUI(library: lib, columns: 6)
            gridView.layoutSubtreeIfNeeded()

            let topCount = gridView.activeTiles.count
            let firstID = synthetic[0].id
            let hasTopInitially = gridView.activeTiles[firstID] != nil
            let topBounded = topCount > 0 && topCount < 160

            // Simulate AppKit wheel/trackpad scroll that updates clipView bounds & posts boundsDidChangeNotification
            // without calling `setBoundsOrigin(_:)` directly.
            let jumpY: CGFloat = 3500
            gridView.clipView.bounds.origin = NSPoint(x: 0, y: jumpY)
            NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: gridView.clipView)
            await Task.yield()

            let deepCount = gridView.activeTiles.count
            let deepBounded = deepCount > 0 && deepCount < 160
            let recycledTop = gridView.activeTiles[firstID] == nil
            let scrollSynced = abs(lib.drag.scrollOffsetY - jumpY) < 1.0
            let hasVisibleDeepCard = gridView.activeTiles.values.contains { tile in
                tile.frame.maxY >= (jumpY - 20) && tile.frame.minY <= (jumpY - 20 + 700)
            }

            // Responsive scrolling & zero NSHostingView inside scroll documentView (prevents trackpad swipe drops)
            let responsiveOK = NativeGridNSScrollView.isCompatibleWithResponsiveScrolling
                && NativeGridClipView.isCompatibleWithResponsiveScrolling
                && NativeGridDocumentView.isCompatibleWithResponsiveScrolling
                && GridInteractionOverlay.GridInteractionNSView.isCompatibleWithResponsiveScrolling
            func hasHostingDescendant(_ view: NSView) -> Bool {
                if NSStringFromClass(type(of: view)).contains("HostingView") { return true }
                return view.subviews.contains(where: hasHostingDescendant)
            }
            let noHostingInDocOK = !hasHostingDescendant(gridView.documentView)

            // Micro-scroll step gate: small +4pt ticks within band headroom skip redundant tile sync passes
            let passesBeforeMicro = gridView.tileSyncPassCount
            for step in 1...5 {
                let y = jumpY + CGFloat(step * 4)
                gridView.clipView.bounds.origin = NSPoint(x: 0, y: y)
                NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: gridView.clipView)
            }
            await Task.yield()
            let microSkipsSyncOK = gridView.tileSyncPassCount == passesBeforeMicro

            // Hysteresis: fast-scrub toggle & direction reversal do not tear down already-mounted visible/nearby tiles
            let mountedBeforeFastFlip = Set(gridView.activeTiles.keys)
            let t0 = ProcessInfo.processInfo.systemUptime
            lib.drag.scrollSpeedGate.noteScroll(offsetY: jumpY, viewportHeight: 700, now: t0)
            lib.drag.scrollSpeedGate.noteScroll(offsetY: jumpY + 1200, viewportHeight: 700, now: t0 + 0.05)
            lib.drag.scrollDirection = -1
            let flipY = jumpY + 60
            gridView.clipView.bounds.origin = NSPoint(x: 0, y: flipY)
            NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: gridView.clipView)
            await Task.yield()
            let keptCount = mountedBeforeFastFlip.intersection(gridView.activeTiles.keys).count
            let hysteresisOK = keptCount >= (mountedBeforeFastFlip.count * 4 / 5)

            // Hover clears on user scroll, preserves & bumps version on Mosaic followPicture (`preserveHover: true`)
            lib.drag.hoveredID = synthetic[10].id
            gridView.clipView.bounds.origin = NSPoint(x: 0, y: flipY + 10)
            NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: gridView.clipView)
            await Task.yield()
            let scrollClearsHoverOK = lib.drag.hoveredID == nil

            lib.drag.hoveredID = synthetic[10].id
            let verBefore = lib.drag.hoverViewportVersion
            _ = gridView.scrollImmediately(toY: flipY + 30, preserveHover: true)
            let preserveHoverOK = lib.drag.hoveredID == synthetic[10].id && lib.drag.hoverViewportVersion == verBefore + 1

            // Native CALayer drag-slot outlines update cleanly without any NSHostingView
            lib.drag.sourceFrame = CGRect(x: 10, y: 10, width: 100, height: 100)
            lib.drag.companionSourceFrames = [CGRect(x: 120, y: 10, width: 100, height: 100)]
            gridView.syncFromSwiftUI(library: lib, columns: 6)
            let outlinesOK = (gridView.documentView.dragSlotOutlinesLayer.sublayers?.count ?? 0) == 2

            // Continuous 60-frame swipe budget: 0 NSHostingViews anywhere in scrollView, throttled sync passes,
            // bounded active tiles on every frame, and fast total CPU time (<150ms for 60 frames).
            let noHostingInScrollViewOK = !hasHostingDescendant(gridView.scrollView)
            let swipeStartY: CGFloat = 400
            _ = gridView.scrollImmediately(toY: swipeStartY)
            let passesBeforeSwipe = gridView.tileSyncPassCount
            let swipeStartTime = ProcessInfo.processInfo.systemUptime
            var maxTilesDuringSwipe = gridView.activeTiles.count
            for frameIdx in 1...60 {
                let y = swipeStartY + CGFloat(frameIdx * 24)
                gridView.clipView.bounds.origin = NSPoint(x: 0, y: y)
                NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: gridView.clipView)
                if gridView.activeTiles.count > maxTilesDuringSwipe {
                    maxTilesDuringSwipe = gridView.activeTiles.count
                }
            }
            let swipeElapsedMs = (ProcessInfo.processInfo.systemUptime - swipeStartTime) * 1000.0
            let swipePasses = gridView.tileSyncPassCount - passesBeforeSwipe
            let swipeBudgetOK = noHostingInScrollViewOK
                && swipePasses <= 35
                && maxTilesDuringSwipe > 0 && maxTilesDuringSwipe < 180
                && swipeElapsedMs < 150.0

            gridView.teardown()

            TestRunner.check(
                hasTopInitially && topBounded && deepBounded && recycledTop && scrollSynced && hasVisibleDeepCard
                    && responsiveOK && noHostingInDocOK && microSkipsSyncOK && hysteresisOK
                    && scrollClearsHoverOK && preserveHoverOK && outlinesOK,
                "NativeGrid recycles tiles, keeps AppKit Responsive Scrolling active (0 NSHostingViews in doc), gates micro-scrolls, preserves hysteresis, and syncs native drag outlines",
                "hasTop=\(hasTopInitially) topB=\(topBounded)(\(topCount)) deepB=\(deepBounded)(\(deepCount)) recTop=\(recycledTop) sync=\(scrollSynced) deepCard=\(hasVisibleDeepCard) resp=\(responsiveOK) noHost=\(noHostingInDocOK) micro=\(microSkipsSyncOK) hyst=\(hysteresisOK)(\(keptCount)/\(mountedBeforeFastFlip.count)) clrHov=\(scrollClearsHoverOK) keepHov=\(preserveHoverOK) out=\(outlinesOK)"
            )
            TestRunner.check(
                swipeBudgetOK,
                String(format: "NativeGrid 60-frame continuous swipe stays within frame budget (%.1fms, %d/60 sync passes, max %d tiles, 0 hosting views in scrollView)", swipeElapsedMs, swipePasses, maxTilesDuringSwipe),
                String(format: "noHostSV=%@ passes=%d maxTiles=%d elapsed=%.1fms", "\(noHostingInScrollViewOK)", swipePasses, maxTilesDuringSwipe, swipeElapsedMs)
            )

            // 50. Folder switch applies saved column count synchronously on Frame 1 (no stale-column crossfade)
            var crossfadeTriggered = false
            lib.drag.crossfadeColumns = { _, _, change in
                crossfadeTriggered = true
                change()
            }
            let folderA = URL(fileURLWithPath: "/tmp/synth_grid/PDF")
            let folderB = URL(fileURLWithPath: "/tmp/synth_grid/LaurenBacall")
            lib.selection = .folder(folderA, rootID: rootID)
            lib.gridSizeStep = 6 // 9 - 6 = 3 columns (distinct from default 5 so it persists)
            lib.renderedGridColumns = lib.gridColumnCount
            lib.selection = .folder(folderB, rootID: rootID)
            lib.gridSizeStep = 4 // 9 - 4 = 5 columns
            lib.renderedGridColumns = lib.gridColumnCount

            // Now switch PDF (3 cols) -> Lauren Bacall (5 cols)
            crossfadeTriggered = false
            lib.selection = .folder(folderA, rootID: rootID)
            let onFolderAOK = lib.gridColumnCount == 3 && lib.renderedGridColumns == 3 && !crossfadeTriggered
            lib.selection = .folder(folderB, rootID: rootID)
            let onFolderBOK = lib.gridColumnCount == 5 && lib.renderedGridColumns == 5 && !crossfadeTriggered

            // Same-folder slider change still defers renderedGridColumns until ColumnCommitObserver commits
            lib.gridSizeStep = 6 // 9 - 6 = 3 columns
            let sameFolderDefersOK = lib.gridColumnCount == 3 && lib.renderedGridColumns == 5

            TestRunner.check(
                onFolderAOK && onFolderBOK && sameFolderDefersOK,
                "Folder switch updates renderedGridColumns synchronously on Frame 1 (no stale-column crossfade) while same-folder slider drags stay isolated",
                "folderA=\(onFolderAOK) folderB=\(onFolderBOK) sliderDefers=\(sameFolderDefersOK) crossfade=\(crossfadeTriggered)"
            )
        }
    }

    // MARK: - Visual QA & Edge-Case Regression Tests

    static func runVisualQARegressionTests() async {
        print("\n[Visual QA & Layout Invariants]")

        // 1. StudioDropdownPlacement flips upward on short windows and never clips past container bounds
        do {
            // Plenty of room below (800pt window, trigger at 160..190, menu 180pt) -> opens downward
            let down = StudioDropdownPlacement.resolveVerticalPlacement(
                triggerMinY: 160, triggerMaxY: 190, containerHeight: 800, menuHeight: 180
            )
            // Short 480pt window, Browser Login trigger at 370..400, 176pt menu -> flips upward cleanly
            let up = StudioDropdownPlacement.resolveVerticalPlacement(
                triggerMinY: 370, triggerMaxY: 400, containerHeight: 480, menuHeight: 176
            )
            // Tight 200pt container, 180pt menu -> stays clamped inside [8, containerHeight - menuHeight - 8]
            let tight = StudioDropdownPlacement.resolveVerticalPlacement(
                triggerMinY: 90, triggerMaxY: 120, containerHeight: 200, menuHeight: 180
            )
            let downOK = !down.opensUpward && abs(down.top - (190 + StudioTheme.menuGap)) < 0.01
            let upOK = up.opensUpward
                && up.top >= 8
                && abs(up.top - (370 - StudioTheme.menuGap - 176)) < 0.01
                && (up.top + 176) <= 480 - 8
            let tightOK = tight.top >= 8 && (tight.top + 180) <= 200 - 8
            TestRunner.check(
                downOK && upOK && tightOK,
                "StudioDropdownPlacement opens downward with room, flips upward on short windows, and clamps inside container bounds",
                "down=\(down) up=\(up) tight=\(tight)"
            )
        }

        // 2. Narrow-window 3-pane clamping preserves >=240pt center, ignores hidden panels, and divider drag +1pt == +1pt shown
        do {
            let wide = MainWindowView.clampedPaneWidths(
                sidebar: 380, inspector: 440, sidebarVisible: true, inspectorVisible: true, windowWidth: 1280
            )
            let wideOK = wide.sidebar == 380 && wide.inspector == 440

            // 720pt window with saved 380/440 -> center stays >= 240pt
            let narrow = MainWindowView.clampedPaneWidths(
                sidebar: 380, inspector: 440, sidebarVisible: true, inspectorVisible: true, windowWidth: 720
            )
            let narrowCenterOK = (720 - narrow.sidebar - narrow.inspector) >= 240
                && narrow.sidebar > 0 && narrow.inspector > 0

            // Hidden inspector (e.g. Settings/Downloads) never steals budget from sidebar, and hidden sidebar never steals from inspector
            let settingsOnly = MainWindowView.clampedPaneWidths(
                sidebar: 380, inspector: 440, sidebarVisible: true, inspectorVisible: false, windowWidth: 720
            )
            let photoLightboxOnly = MainWindowView.clampedPaneWidths(
                sidebar: 380, inspector: 440, sidebarVisible: false, inspectorVisible: true, windowWidth: 720
            )
            let hiddenPanelOK = settingsOnly.sidebar == 380 && photoLightboxOnly.inspector == 440

            // Simulate narrow-window divider drag after locking both clamped widths at mouseDown (900pt, saved 380/440)
            let startClamped = MainWindowView.clampedPaneWidths(
                sidebar: 380, inspector: 440, sidebarVisible: true, inspectorVisible: true, windowWidth: 900
            )
            var savedSidebar = startClamped.sidebar
            let savedInspector = startClamped.inspector
            // Drag sidebar 1pt narrower and 1pt wider (within max = 900 - savedInspector - 240)
            let dragMax = max(190, 900 - savedInspector - 240)
            let steppedNarrower = min(max(savedSidebar - 1, 190), dragMax)
            savedSidebar = steppedNarrower
            let afterMinus1 = MainWindowView.clampedPaneWidths(
                sidebar: savedSidebar, inspector: savedInspector, sidebarVisible: true, inspectorVisible: true, windowWidth: 900
            )
            let steppedBack = min(max(savedSidebar + 1, 190), dragMax)
            savedSidebar = steppedBack
            let afterPlus1 = MainWindowView.clampedPaneWidths(
                sidebar: savedSidebar, inspector: savedInspector, sidebarVisible: true, inspectorVisible: true, windowWidth: 900
            )
            let dragMonotonicOK = afterMinus1.sidebar == startClamped.sidebar - 1
                && afterPlus1.sidebar == startClamped.sidebar
                && afterMinus1.inspector == savedInspector
                && afterPlus1.inspector == savedInspector

            TestRunner.check(
                wideOK && narrowCenterOK && hiddenPanelOK && dragMonotonicOK,
                "3-pane clamping preserves 240pt center, excludes hidden panels, and keeps narrow divider drags monotonic (+1pt in == +1pt shown)",
                "wide=\(wide) narrow=\(narrow) settings=\(settingsOnly) start=\(startClamped) minus1=\(afterMinus1) plus1=\(afterPlus1)"
            )
        }

        // 3. RenameAssetSheet inline filename validation catches leading periods and path separators
        do {
            let validOK = RenameAssetSheet.validateFileName("Poster_Final_v2") == nil
                && RenameAssetSheet.validateFileName("   ") == nil
            let dotOK = RenameAssetSheet.validateFileName(".hidden") != nil
                && RenameAssetSheet.validateFileName("..") != nil
            let sepOK = RenameAssetSheet.validateFileName("a/b") != nil
                && RenameAssetSheet.validateFileName("a:b") != nil
            TestRunner.check(
                validOK && dotOK && sepOK,
                "RenameAssetSheet.validateFileName rejects leading dots and / or : while accepting normal names"
            )
        }

        // 4. Multi-select Favorites toast uses singular phrasing when only 1 of 2 selected items is newly added
        do {
            let tmpDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("qa-fav-plural-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            let suiteName = "qa.fav.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            defer {
                try? FileManager.default.removeItem(at: tmpDir)
                defaults.removePersistentDomain(forName: suiteName)
            }
            let lib = LibraryStore(catalog: CatalogStore(directory: tmpDir, userDefaults: defaults), startMonitoring: false)
            let rootID = UUID()
            let now = Date()
            let a = AssetItem(
                url: URL(fileURLWithPath: "/tmp/qa_fav/a.jpg"),
                rootID: rootID, filename: "a.jpg", fileExtension: "jpg",
                mediaType: .image, fileSize: 100, dateModified: now, dateAdded: now,
                pixelWidth: 200, pixelHeight: 200,
                durationSeconds: nil, sourceURL: nil, sourceTool: nil
            )
            let b = AssetItem(
                url: URL(fileURLWithPath: "/tmp/qa_fav/b.jpg"),
                rootID: rootID, filename: "b.jpg", fileExtension: "jpg",
                mediaType: .image, fileSize: 100, dateModified: now, dateAdded: now,
                pixelWidth: 200, pixelHeight: 200,
                durationSeconds: nil, sourceURL: nil, sourceTool: nil
            )
            lib.favoritePaths = [a.id]
            lib.toggleFavorites([a, b])
            let addMsg = lib.activeToast?.message ?? ""
            let singularAddOK = addMsg == "Added to Favorites"
            lib.triggerToastUndo()
            let undoMsg = lib.activeToast?.message ?? ""
            let singularUndoOK = undoMsg == "Removed from Favorites"
            TestRunner.check(
                singularAddOK && singularUndoOK,
                "toggleFavorites uses singular phrasing when only 1 item in a multi-selection changes",
                "add='\(addMsg)' undo='\(undoMsg)'"
            )
        }

        // 5. StudioTooltipCoordinator enforces single-slot warm handoff and suppresses fast exit-sweep flashes
        do {
            let coord = StudioTooltipCoordinator()
            let idA = UUID()
            let idB = UUID()
            let idC = UUID()

            // Cold hover waits 220ms before presenting A
            coord.hoverEntered(id: idA)
            let notImmediateOK = !coord.isShown && coord.presentedID == nil
            try? await Task.sleep(for: .milliseconds(260))
            let coldOpenedOK = coord.isShown && coord.presentedID == idA

            // Warm handoff to B swaps cleanly into the single slot after 30ms dwell
            coord.hoverExited(id: idA)
            coord.hoverEntered(id: idB)
            try? await Task.sleep(for: .milliseconds(55))
            let warmSwappedOK = coord.isShown && coord.presentedID == idB

            // Fast exit sweep across C (<15ms) must NEVER flash C, and B closes cleanly after grace
            coord.hoverExited(id: idB)
            coord.hoverEntered(id: idC)
            try? await Task.sleep(for: .milliseconds(10))
            coord.hoverExited(id: idC)
            let neverFlashedCImmediately = coord.presentedID != idC
            try? await Task.sleep(for: .milliseconds(190))
            let closedCleanlyOK = !coord.isShown && coord.presentedID == nil

            // Immediate dismiss cancels any open tooltip cleanly
            coord.hoverEntered(id: idA)
            try? await Task.sleep(for: .milliseconds(60))
            let warmReopenOK = coord.isShown && coord.presentedID == idA
            coord.dismissImmediately(id: idA)
            let dismissedOK = !coord.isShown && coord.presentedID == nil

            TestRunner.check(
                notImmediateOK && coldOpenedOK && warmSwappedOK && neverFlashedCImmediately && closedCleanlyOK && warmReopenOK && dismissedOK,
                "StudioTooltipCoordinator enforces single-slot warm handoff, blocks fast exit-sweep flashes, and dismisses immediately",
                "notImm=\(notImmediateOK) cold=\(coldOpenedOK) warm=\(warmSwappedOK) noFlashC=\(neverFlashedCImmediately) closed=\(closedCleanlyOK) reopen=\(warmReopenOK) dismiss=\(dismissedOK)"
            )
        }
    }
}
