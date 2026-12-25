import AppKit
import SwiftUI

/// Shared fanned-card geometry for multi-drag previews so the in-window token state and the
/// off-window AppKit `NSDraggingItem` composite snapshot match pixel-for-pixel.
struct DragStackFanSpec: Sendable, Equatable {
    /// Horizontal offset in points at compact snapshot scale (positive = right).
    let dx: CGFloat
    /// Vertical offset in AppKit y-up points at compact snapshot scale (negate for SwiftUI y-down).
    let dyAppKit: CGFloat
    /// Rotation angle in degrees (clockwise in SwiftUI, counter-clockwise in AppKit).
    let angleDegrees: Double
    /// Black scrim opacity applied over the trailing card for stack depth.
    let darkenAlpha: CGFloat

    static let cards: [DragStackFanSpec] = [
        DragStackFanSpec(dx: 7, dyAppKit: 4, angleDegrees: -4.2, darkenAlpha: 0.22),
        DragStackFanSpec(dx: -6, dyAppKit: 2, angleDegrees: 3.6, darkenAlpha: 0.12)
    ]

    static func snapshotPadding(isMulti: Bool) -> CGSize {
        isMulti ? CGSize(width: 18, height: 16) : CGSize(width: 2, height: 2)
    }

    /// Accent badge fill (`StudioTheme.accentFocus`, `#E8E8EE`) shared by SwiftUI & AppKit snapshots.
    static let badgeFillNSColor = NSColor(red: 0.910, green: 0.910, blue: 0.933, alpha: 1.0)
}

/// Pure, side-effect-free geometry for the lifted drag card across the grid, window edges, and sidebar.
/// Called identically by `LiftedTile`, `draggingSession(_:movedTo:)`, `DropAbsorbGhost`, and offline tests.
enum SidebarDragGeometry {
    static let tokenLongEdge: CGFloat = 64
    /// Small horizontal buffer when pulling back out of the sidebar so resting on the 1px divider
    /// never chatters between shrunk and full size.
    static let sidebarExitHysteresis: CGFloat = 8

    struct Layout: Equatable {
        /// 0 inside the grid, smoothly rising to 1 across the sidebar boundary.
        let sidebarProgress: CGFloat
        /// Window-edge file-shrink progress damped out inside the sidebar (`p * (1 - s)`).
        let fileProgress: CGFloat
        /// Strength of card lift tilt & 4% pickup scale (`1 - max(fileProgress, sidebarProgress)`).
        let effectStrength: CGFloat
        /// Final lead-card frame in window-local SwiftUI top-left coordinates.
        let rect: CGRect
        /// Full minimized token size (64pt long edge, preserving aspect ratio).
        let tokenSize: CGSize
        /// Scale ratio `tokenSize / compactSize`.
        let tokenScale: CGFloat
        /// Blended corner radius from `StudioTheme.radiusCard` down to `max(4, radiusCard * tokenScale)`.
        let cornerRadius: CGFloat
        /// Blended grab anchor used for lift scaling.
        let anchor: UnitPoint
    }

    private static func smoothstep(_ x: CGFloat) -> CGFloat {
        let t = min(1, max(0, x))
        return t * t * (3 - 2 * t)
    }

    static func tokenMetrics(for compactSize: CGSize) -> (size: CGSize, scale: CGFloat) {
        let longEdge = max(1, max(compactSize.width, compactSize.height))
        let k = tokenLongEdge / longEdge
        return (CGSize(width: compactSize.width * k, height: compactSize.height * k), k)
    }

    /// Window-edge shrink progress (left/right 64pt, top 44pt), clamped away from the pickup point.
    static func edgeFileProgress(pointer: CGPoint, start: CGPoint, layerSize: CGSize) -> CGFloat {
        func zone(_ maxZone: CGFloat, _ startDistance: CGFloat) -> CGFloat {
            Swift.max(12, Swift.min(maxZone, startDistance - 6))
        }
        let left = 1 - pointer.x / zone(64, start.x)
        let right = 1 - (layerSize.width - pointer.x) / zone(64, layerSize.width - start.x)
        let top = 1 - pointer.y / zone(44, start.y)
        return smoothstep(max(left, right, top))
    }

    /// Boundary trigger for the sidebar shrink spring:
    /// stays `false` anywhere inside the grid (zero accidental shrinking in the leftmost column),
    /// engages the instant the pointer crosses into the sidebar (`pointerX <= sidebarEdgeX`),
    /// and holds through an 8pt hysteresis margin before blooming back out into the grid.
    static func nextSidebarEngaged(
        currentlyEngaged: Bool,
        pointerX: CGFloat,
        sidebarEdgeX: CGFloat,
        isSidebarVisible: Bool
    ) -> Bool {
        guard isSidebarVisible, sidebarEdgeX > 1 else { return false }
        if currentlyEngaged {
            return pointerX < sidebarEdgeX + sidebarExitHysteresis
        } else {
            return pointerX <= sidebarEdgeX
        }
    }

    static func resolve(
        pointer: CGPoint,
        start: CGPoint,
        layerSize: CGSize,
        liftSize: CGSize,
        compactSize: CGSize,
        grabAnchor: UnitPoint,
        sidebarProgress: CGFloat
    ) -> Layout {
        let rawFile = edgeFileProgress(pointer: pointer, start: start, layerSize: layerSize)
        let s = min(1, max(0, sidebarProgress))
        let pPrime = rawFile * (1 - s)

        let fileW = liftSize.width + (compactSize.width - liftSize.width) * pPrime
        let fileH = liftSize.height + (compactSize.height - liftSize.height) * pPrime
        let anchor = UnitPoint(
            x: grabAnchor.x + (0.5 - grabAnchor.x) * max(pPrime, s),
            y: grabAnchor.y + (0.5 - grabAnchor.y) * max(pPrime, s)
        )
        let fileAnchor = UnitPoint(
            x: grabAnchor.x + (0.5 - grabAnchor.x) * pPrime,
            y: grabAnchor.y + (0.5 - grabAnchor.y) * pPrime
        )
        let fileRect = CGRect(
            x: pointer.x - fileAnchor.x * fileW,
            y: pointer.y - fileAnchor.y * fileH,
            width: fileW,
            height: fileH
        )

        let token = tokenMetrics(for: compactSize)
        let tokenRect = CGRect(
            x: pointer.x - token.size.width * 0.5,
            y: pointer.y - token.size.height * 0.5,
            width: token.size.width,
            height: token.size.height
        )

        let rect = CGRect(
            x: fileRect.minX + (tokenRect.minX - fileRect.minX) * s,
            y: fileRect.minY + (tokenRect.minY - fileRect.minY) * s,
            width: fileRect.width + (tokenRect.width - fileRect.width) * s,
            height: fileRect.height + (tokenRect.height - fileRect.height) * s
        )

        let tokenRadius = max(4, StudioTheme.radiusCard * token.scale)
        let cornerRadius = StudioTheme.radiusCard + (tokenRadius - StudioTheme.radiusCard) * s
        let effectStrength = max(0, 1 - max(pPrime, s))

        return Layout(
            sidebarProgress: s,
            fileProgress: pPrime,
            effectStrength: effectStrength,
            rect: rect,
            tokenSize: token.size,
            tokenScale: token.scale,
            cornerRadius: cornerRadius,
            anchor: anchor
        )
    }

    /// Computes the AppKit screen-space (y-up) frame for the lead `NSDraggingItem` when leaving
    /// the window. Exits from the sidebar (`s >= 0.5`) preserve the exact centered 64pt token rect
    /// so the handoff across the left/top edge is pixel-identical; grid exits stay centered at compact size.
    static func externalDraggingFrame(
        screenPoint: NSPoint,
        sidebarProgress s: CGFloat,
        compactSize: CGSize,
        compactCanvasSize: CGSize,
        isMulti: Bool
    ) -> NSRect {
        if s >= 0.5 {
            let token = tokenMetrics(for: compactSize)
            let pad = DragStackFanSpec.snapshotPadding(isMulti: isMulti)
            let padX = pad.width * token.scale
            let padY = pad.height * token.scale
            let totalW = token.size.width + padX * 2
            let totalH = token.size.height + padY * 2
            return NSRect(
                x: screenPoint.x - totalW * 0.5,
                y: screenPoint.y - totalH * 0.5,
                width: totalW,
                height: totalH
            )
        }
        return NSRect(
            x: screenPoint.x - compactCanvasSize.width * 0.5,
            y: screenPoint.y - compactCanvasSize.height * 0.5,
            width: compactCanvasSize.width,
            height: compactCanvasSize.height
        )
    }

    /// Evaluates the full lifted lead-card visual state in global coordinates for a live drag frame.
    static func visualState(
        layout: Layout,
        layerOrigin: CGPoint,
        pickupProgress: CGFloat,
        reduceMotion: Bool
    ) -> DragVisualState {
        let lift = min(1, max(0, pickupProgress))
        let s = layout.sidebarProgress
        let p = layout.fileProgress
        let eff = layout.effectStrength
        return DragVisualState(
            rect: layout.rect.offsetBy(dx: layerOrigin.x, dy: layerOrigin.y),
            cornerRadius: layout.cornerRadius,
            rotationDegrees: reduceMotion ? 0 : 1.5 * Double(eff * lift),
            liftScale: reduceMotion ? 1.0 : 1.0 + 0.04 * eff * lift,
            liftAnchor: layout.anchor,
            shadowAlpha: (0.45 * Double(1 - p) * Double(1 - s) + 0.30 * Double(s)) * Double(lift),
            shadowRadius: 4 + ((22 * (1 - s) + 6 * s) - 4) * lift,
            shadowY: 2 + ((14 * (1 - s) + 3 * s) - 2) * lift,
            borderAlpha: 0.10 + 0.25 * Double(max(p, s)),
            borderWidth: 1.0 + 0.5 * s + 1.0 * p,
            sidebarProgress: s,
            fileProgress: p,
            effectStrength: eff,
            tokenScale: layout.tokenScale
        )
    }
}

/// Complete visual state of the lifted lead card in global coordinates.
/// Captured on every drag frame so releasing into a board settle starts pixel-for-pixel from
/// the live on-screen transform (even mid-sidebar-bloom or mid-pickup) and interpolates every
/// property from one unified `settleProgress` (`0...1`).
struct DragVisualState: Equatable, Sendable {
    var rect: CGRect
    var cornerRadius: CGFloat
    var rotationDegrees: Double
    var liftScale: CGFloat
    var liftAnchor: UnitPoint
    var shadowAlpha: Double
    var shadowRadius: CGFloat
    var shadowY: CGFloat
    var borderAlpha: Double
    var borderWidth: CGFloat
    var sidebarProgress: CGFloat
    var fileProgress: CGFloat
    var effectStrength: CGFloat
    var tokenScale: CGFloat
}

enum DragSettleGeometry {
    /// Pure interpolation of every lead-card visual property across `progress` (`0...1`) so
    /// position, size, tilt, lift scale, shadow, corner radius, and border all reach the exact
    /// resting grid tile state on the same frame with zero mid-air snap or handoff pop.
    static func interpolate(
        from start: DragVisualState,
        to targetRect: CGRect,
        progress rawProgress: CGFloat
    ) -> DragVisualState {
        let t = min(1, max(0, rawProgress))
        let td = Double(t)
        func lerp(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * t }
        func lerpd(_ a: Double, _ b: Double) -> Double { a + (b - a) * td }

        return DragVisualState(
            rect: CGRect(
                x: lerp(start.rect.minX, targetRect.minX),
                y: lerp(start.rect.minY, targetRect.minY),
                width: max(1, lerp(start.rect.width, targetRect.width)),
                height: max(1, lerp(start.rect.height, targetRect.height))
            ),
            cornerRadius: lerp(start.cornerRadius, StudioTheme.radiusCard),
            rotationDegrees: lerpd(start.rotationDegrees, 0),
            liftScale: lerp(start.liftScale, 1.0),
            liftAnchor: start.liftAnchor,
            shadowAlpha: lerpd(start.shadowAlpha, 0.0),
            shadowRadius: lerp(start.shadowRadius, 0.0),
            shadowY: lerp(start.shadowY, 0.0),
            borderAlpha: lerpd(start.borderAlpha, 0.06),
            borderWidth: lerp(start.borderWidth, 1.0),
            sidebarProgress: lerp(start.sidebarProgress, 0.0),
            fileProgress: lerp(start.fileProgress, 0.0),
            effectStrength: lerp(start.effectStrength, 0.0),
            tokenScale: start.tokenScale
        )
    }
}

/// Distinguishes a drop that actually added/moved items from an accepted no-op drop (`newCount == 0`).
enum DropReceiptKind: Equatable, Sendable {
    case added
    case alreadyPresent

    static func classify(_ action: ResolvedDropAction) -> DropReceiptKind? {
        switch action.kind {
        case .addToLibraryFolder(_, _, let newCount):
            return newCount > 0 ? .added : .alreadyPresent
        case .addToFavorites(_, let newCount):
            return newCount > 0 ? .added : .alreadyPresent
        case .moveToTrash(let newCount):
            return newCount > 0 ? .added : .alreadyPresent
        case .reorderSourceGrid, .forbidden:
            return nil
        }
    }
}

/// Ephemeral ghost rendered by `DropAbsorbLayer` in the receiving window for ~180ms after an
/// accepted sidebar drop, drawing the carried token smoothly into the cursor tip.
struct DropAbsorbGhost: Identifiable {
    let id: UUID
    let leadImage: NSImage?
    let companionImages: [NSImage?]
    let count: Int
    /// Window-local SwiftUI top-left rect where the token sat on the frame of release.
    let fromRect: CGRect
    /// Window-local SwiftUI top-left point (pointer tip) that the token absorbs into.
    let toPoint: CGPoint
    let cornerRadius: CGFloat
    let fanScale: CGFloat

    init(
        id: UUID = UUID(),
        leadImage: NSImage?,
        companionImages: [NSImage?],
        count: Int,
        fromRect: CGRect,
        toPoint: CGPoint,
        cornerRadius: CGFloat,
        fanScale: CGFloat
    ) {
        self.id = id
        self.leadImage = leadImage
        self.companionImages = companionImages
        self.count = count
        self.fromRect = fromRect
        self.toPoint = toPoint
        self.cornerRadius = cornerRadius
        self.fanScale = fanScale
    }
}

/// Captures a `DropAbsorbGhost` immediately before `performDrop` resets `dragDelta`.
@MainActor
enum SidebarDropReceiptBuilder {
    static func buildGhost(
        for payload: ActiveAssetDragPayload,
        in targetLibrary: LibraryStore
    ) -> DropAbsorbGhost? {
        guard let targetWindow = targetLibrary.hostWindow ?? NSApp.keyWindow ?? NSApp.mainWindow else {
            return nil
        }
        let screenPt = NSEvent.mouseLocation
        let winPt = targetWindow.convertPoint(fromScreen: screenPt)
        let contentBounds = targetWindow.contentView?.bounds ?? NSRect(origin: .zero, size: targetWindow.frame.size)
        let pointer = CGPoint(x: winPt.x, y: contentBounds.height - winPt.y)

        let sourceDrag = payload.sourceDragController
        let leadImage = sourceDrag?.liftImage
            ?? targetLibrary.cachedByID[payload.leadAssetID].flatMap { targetLibrary.drag.dragImage(for: $0) }
        let companionImages: [NSImage?] = {
            if let comps = sourceDrag?.liftedCompanions, !comps.isEmpty {
                return Array(comps.prefix(2).map(\.image))
            }
            return payload.orderedAssetIDs
                .filter { $0 != payload.leadAssetID }
                .prefix(2)
                .map { id in
                    targetLibrary.cachedByID[id].flatMap { targetLibrary.drag.dragImage(for: $0) }
                }
        }()

        let compactSize = sourceDrag?.compactSize ?? CGSize(width: 96, height: 96)
        let sameWindow = (payload.sourceSessionID == targetLibrary.sessionID)
            && (sourceDrag?.isOutsideWindow == false)

        if sameWindow, let drag = sourceDrag {
            let start = CGPoint(
                x: drag.liftStartOrigin.x + drag.grabPoint.x - drag.windowLayerOrigin.x,
                y: drag.liftStartOrigin.y + drag.grabPoint.y - drag.windowLayerOrigin.y
            )
            let layout = SidebarDragGeometry.resolve(
                pointer: pointer,
                start: start,
                layerSize: contentBounds.size,
                liftSize: drag.liftSize == .zero ? compactSize : drag.liftSize,
                compactSize: compactSize,
                grabAnchor: drag.liftGrabAnchor,
                sidebarProgress: drag.liveSidebarProgress
            )
            return DropAbsorbGhost(
                leadImage: leadImage,
                companionImages: companionImages,
                count: payload.count,
                fromRect: layout.rect,
                toPoint: pointer,
                cornerRadius: layout.cornerRadius,
                fanScale: layout.tokenScale
            )
        } else {
            // Cross-window drop: macOS drew our composite stack centered on the pointer at compactSize.
            let fromRect = CGRect(
                x: pointer.x - compactSize.width * 0.5,
                y: pointer.y - compactSize.height * 0.5,
                width: compactSize.width,
                height: compactSize.height
            )
            return DropAbsorbGhost(
                leadImage: leadImage,
                companionImages: companionImages,
                count: payload.count,
                fromRect: fromRect,
                toPoint: pointer,
                cornerRadius: StudioTheme.radiusCard,
                fanScale: 1.0
            )
        }
    }
}

/// Window-level overlay drawing the dropped token absorbing into the cursor tip over ~180ms.
/// Isolated from `GridContent` so dropping onto the sidebar triggers zero grid rebuilds.
struct DropAbsorbLayer: View {
    let controller: GridDragController

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let ghost = controller.dropAbsorbGhost {
                DropAbsorbGhostView(ghost: ghost)
                    .id(ghost.id)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
        .ignoresSafeArea()
    }
}

private struct DropAbsorbGhostView: View {
    let ghost: DropAbsorbGhost
    @ViewState private var absorbed = false
    @ViewState private var fadedOut = false
    @ViewState private var badgeHidden = false

    var body: some View {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let fromCenter = CGPoint(x: ghost.fromRect.midX, y: ghost.fromRect.midY)
        let center = (absorbed && !reduceMotion) ? ghost.toPoint : fromCenter
        let scale: CGFloat = (absorbed && !reduceMotion) ? 0.32 : 1.0
        let opacity: Double = fadedOut ? 0 : 1
        let compFactor: CGFloat = (absorbed && !reduceMotion) ? 0 : 1

        ZStack {
            if ghost.count > 1 {
                let specs = DragStackFanSpec.cards
                ForEach(Array(0..<min(ghost.companionImages.count, specs.count)).reversed(), id: \.self) { idx in
                    let spec = specs[idx]
                    Group {
                        if let img = ghost.companionImages[idx] {
                            Image(nsImage: img)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        } else {
                            StudioTheme.bgSurface
                        }
                    }
                    .frame(width: ghost.fromRect.width, height: ghost.fromRect.height)
                    .overlay(Color.black.opacity(Double(spec.darkenAlpha)))
                    .clipShape(RoundedRectangle(cornerRadius: ghost.cornerRadius))
                    .overlay(
                        RoundedRectangle(cornerRadius: ghost.cornerRadius)
                            .stroke(Color.white.opacity(0.18), lineWidth: 1)
                    )
                    .rotationEffect(.degrees(reduceMotion ? 0 : -spec.angleDegrees * Double(compFactor)))
                    .offset(
                        x: spec.dx * ghost.fanScale * compFactor,
                        y: -spec.dyAppKit * ghost.fanScale * compFactor
                    )
                }
            }

            Group {
                if let img = ghost.leadImage {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    StudioTheme.bgSurface
                }
            }
            .frame(width: ghost.fromRect.width, height: ghost.fromRect.height)
            .clipShape(RoundedRectangle(cornerRadius: ghost.cornerRadius))
            .overlay(
                RoundedRectangle(cornerRadius: ghost.cornerRadius)
                    .stroke(Color.white.opacity(0.35), lineWidth: 1.5)
            )
            .overlay(alignment: .topTrailing) {
                if ghost.count > 1 {
                    Text("\(ghost.count)")
                        .font(StudioTheme.ui(11, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(Color.black)
                        .padding(StudioTheme.pillSmall)
                        .background(StudioTheme.accentFocus, in: Capsule())
                        .scaleEffect(0.85)
                        .offset(x: 6, y: -6)
                        .opacity(badgeHidden ? 0 : 1)
                }
            }
            .shadow(
                color: .black.opacity(absorbed ? 0 : 0.30),
                radius: absorbed ? 0 : 6,
                y: absorbed ? 0 : 3
            )
        }
        .scaleEffect(scale, anchor: .center)
        .opacity(opacity)
        .position(center)
        .onAppear {
            if reduceMotion {
                withAnimation(.easeOut(duration: 0.12)) {
                    fadedOut = true
                    badgeHidden = true
                }
            } else {
                withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 0.18)) {
                    absorbed = true
                }
                withAnimation(.easeOut(duration: 0.10)) {
                    badgeHidden = true
                }
                withAnimation(.timingCurve(0.4, 0, 1, 1, duration: 0.15).delay(0.03)) {
                    fadedOut = true
                }
            }
        }
    }
}
