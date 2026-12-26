import AppKit
import SwiftUI

/// Non-observed holder for a dropdown trigger's global frame so resizing/scrolling never invalidates views.
final class StudioDropdownFrameBox {
    var frame: CGRect = .zero
}

/// Shared motion and styling for all app-styled dropdowns (matches Layout & Sort menus exactly).
enum StudioDropdownMotion {
    static var animation: Animation {
        StudioMotion.opacityOrEaseOut(duration: 0.2, reducedDuration: 0.12)
    }
}

/// Pure vertical placement helper for floating dropdown menus (flip above trigger when space below is tight,
/// or clamp within container bounds). Non-generic so unit tests can call it directly.
enum StudioDropdownPlacement {
    static func resolveVerticalPlacement(
        triggerMinY: CGFloat,
        triggerMaxY: CGFloat,
        containerHeight: CGFloat,
        menuHeight: CGFloat,
        gap: CGFloat = StudioTheme.menuGap,
        edgePadding: CGFloat = 8
    ) -> (top: CGFloat, opensUpward: Bool) {
        let resolvedHeight = max(menuHeight, 44)
        let belowTop = triggerMaxY + gap
        if belowTop + resolvedHeight <= containerHeight - edgePadding {
            return (max(edgePadding, belowTop), false)
        }

        let spaceBelow = max(0, containerHeight - edgePadding - belowTop)
        let aboveBottom = triggerMinY - gap
        let spaceAbove = max(0, aboveBottom - edgePadding)
        let fitsAbove = aboveBottom - resolvedHeight >= edgePadding

        if fitsAbove || spaceAbove > spaceBelow {
            return (max(edgePadding, aboveBottom - resolvedHeight), true)
        } else {
            let maxTop = max(edgePadding, containerHeight - resolvedHeight - edgePadding)
            return (max(edgePadding, min(belowTop, maxTop)), false)
        }
    }
}

/// Studio Dark dropdown trigger button with a single rotating chevron (zero native macOS Menu chrome).
struct StudioDropdownTrigger: View {
    let label: String
    let isOpen: Bool
    var width: CGFloat? = nil
    var height: CGFloat = StudioTheme.controlHeight
    var useMono: Bool = false
    var isDisabled: Bool = false
    let frameBox: StudioDropdownFrameBox
    let onToggle: () -> Void

    @ViewState private var isHovered = false

    var body: some View {
        Button {
            guard !isDisabled else { return }
            withAnimation(StudioDropdownMotion.animation) {
                onToggle()
            }
        } label: {
            HStack(spacing: width != nil ? 0 : 8) {
                Group {
                    if width != nil {
                        Text(label)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else {
                        Text(label)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .font(useMono ? StudioTheme.mono(11, weight: .medium) : StudioTheme.ui(12.5))
                .foregroundStyle(isDisabled ? StudioTheme.textMuted : StudioTheme.textPrimary)

                if width != nil {
                    Spacer(minLength: 8)
                }

                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(isDisabled ? StudioTheme.textMuted : (isOpen ? StudioTheme.textPrimary : StudioTheme.textMuted))
                    .rotationEffect(.degrees(isOpen && !isDisabled ? 180 : 0))
                    .animation(StudioDropdownMotion.animation, value: isOpen)
            }
            .padding(.horizontal, 12)
            .frame(width: width, height: height)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                    .fill(!isDisabled && (isOpen || isHovered) ? Color(hex: 0x1A1A21) : Color(hex: 0x141418))
                    .overlay(
                        RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                            .stroke(!isDisabled && isOpen ? StudioTheme.borderStrong : Color(hex: 0x282832), lineWidth: 1)
                    )
            )
            .opacity(isDisabled ? 0.45 : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(StudioPressButtonStyle())
        .disabled(isDisabled)
        .onHover { isHovered = $0 }
        .onGeometryChange(for: CGRect.self) { geo in
            geo.frame(in: .global)
        } action: { rect in
            frameBox.frame = rect
        }
    }
}

/// One option row inside a `StudioDropdownOverlay` — identical look & hover feel to `ToolbarMenuRow`.
struct StudioDropdownRow: View {
    let title: String
    var icon: String? = nil
    var subtitle: String? = nil
    let isSelected: Bool
    let action: () -> Void

    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(isSelected || isHovered ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                        .frame(width: 16, alignment: .center)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(StudioTheme.ui(12.5, weight: isSelected ? .medium : .regular))
                        .foregroundStyle(isSelected ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                    if let subtitle {
                        Text(subtitle)
                            .font(StudioTheme.ui(11))
                            .foregroundStyle(StudioTheme.textMuted)
                    }
                }
                Spacer(minLength: 8)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(StudioTheme.textPrimary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, StudioTheme.menuRowPadding)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.radiusControl)
                    .fill(isSelected ? StudioTheme.bgChip : (isHovered ? StudioTheme.bgSurfaceHover : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

/// Custom single-pass layout that positions a floating dropdown menu directly from its true
/// measured height on Frame 0 (zero 1-frame initial-estimate jump when flipping upward).
private struct StudioDropdownPositionLayout: Layout {
    let triggerInOverlay: CGRect
    let alignment: HorizontalAlignment
    let menuWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for menu in subviews {
            let measured = menu.sizeThatFits(ProposedViewSize(width: menuWidth, height: nil))
            let placement = StudioDropdownPlacement.resolveVerticalPlacement(
                triggerMinY: triggerInOverlay.minY,
                triggerMaxY: triggerInOverlay.maxY,
                containerHeight: bounds.height,
                menuHeight: measured.height
            )
            let idealLeft = alignment == .trailing
                ? (triggerInOverlay.maxX - menuWidth)
                : triggerInOverlay.minX
            let left = max(8, min(idealLeft, bounds.width - menuWidth - 8))
            menu.place(
                at: CGPoint(x: bounds.minX + left, y: bounds.minY + placement.top),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: menuWidth, height: measured.height)
            )
        }
    }
}

/// Scales and fades a floating dropdown menu from the exact corner touching its trigger,
/// flipping smoothly to `.bottomLeading` / `.bottomTrailing` when the menu opens upward.
private struct StudioDropdownMenuScaleModifier: ViewModifier {
    let hidden: Bool
    let trigger: CGRect
    let isTrailing: Bool
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        content.visualEffect { [hidden, trigger, isTrailing, reduceMotion] c, p in
            let upward = p.frame(in: .global).midY < trigger.midY
            let anchor: UnitPoint = switch (isTrailing, upward) {
            case (true, false): .topTrailing
            case (false, false): .topLeading
            case (true, true): .bottomTrailing
            case (false, true): .bottomLeading
            }
            return c
                .scaleEffect((hidden && !reduceMotion) ? 0.95 : 1, anchor: anchor)
                .opacity(hidden ? 0 : 1)
        }
    }
}

/// Floating Studio Dark dropdown overlay anchored directly under its trigger button (matches Layout & Sort
/// menus: `bgSurface` fill, `borderStrong` border, `10pt` radius, permanent click-outside dismiss layer).
struct StudioDropdownOverlay<MenuContent: View>: View {
    let isOpen: Bool
    let alignment: HorizontalAlignment
    let menuWidth: CGFloat
    let frameBox: StudioDropdownFrameBox
    let onDismiss: () -> Void
    @ViewBuilder let content: () -> MenuContent

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Permanent click-outside layer (never removed on close so the next click is never lost).
            Color.black.opacity(0.001)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(StudioDropdownMotion.animation) {
                        onDismiss()
                    }
                }
                .allowsHitTesting(isOpen)

            GeometryReader { geo in
                let origin = geo.frame(in: .global).origin
                let trigger = frameBox.frame
                let localTrigger = CGRect(
                    x: trigger.minX - origin.x,
                    y: trigger.minY - origin.y,
                    width: trigger.width,
                    height: trigger.height
                )
                let isTrailing = alignment == .trailing
                let reduceMotion = StudioMotion.shouldReduceMotion

                StudioDropdownPositionLayout(
                    triggerInOverlay: localTrigger,
                    alignment: alignment,
                    menuWidth: menuWidth
                ) {
                    if isOpen {
                        VStack(spacing: 2) {
                            content()
                        }
                        .padding(StudioTheme.menuInset)
                        .frame(width: menuWidth)
                        .background(
                            RoundedRectangle(cornerRadius: StudioTheme.radiusMenu)
                                .fill(StudioTheme.bgSurface)
                                .overlay(
                                    RoundedRectangle(cornerRadius: StudioTheme.radiusMenu)
                                        .stroke(StudioTheme.borderStrong, lineWidth: 1)
                                )
                                .shadow(color: .black.opacity(0.45), radius: 18, y: 10)
                        )
                        .transition(
                            .modifier(
                                active: StudioDropdownMenuScaleModifier(
                                    hidden: true,
                                    trigger: trigger,
                                    isTrailing: isTrailing,
                                    reduceMotion: reduceMotion
                                ),
                                identity: StudioDropdownMenuScaleModifier(
                                    hidden: false,
                                    trigger: trigger,
                                    isTrailing: isTrailing,
                                    reduceMotion: reduceMotion
                                )
                            )
                        )
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                .animation(StudioDropdownMotion.animation, value: isOpen)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(isOpen)
    }
}
