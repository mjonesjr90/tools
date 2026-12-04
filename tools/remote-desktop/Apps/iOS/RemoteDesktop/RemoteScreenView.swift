import RDInput
import RDProtocol
import SwiftUI

/// The Mac's screen with the input surfaces stacked exactly over it (M2-DESIGN §4.5), the secondary pane of the
/// session's `ArrangementView` (M5-DESIGN §3.3).
///
/// It fills its pane, safe area included, and fits the picture into the rectangle `ScreenPlacement` picks: the
/// whole pane when the picture touches no bar or camera, otherwise the pane less those bands. The video, the
/// pointer and direct touch are framed to that rectangle, whose size is the view size the stream follows; the
/// transparent trackpad and the hardware-keyboard capture keep the whole pane. The badge, the banner and the
/// statistics sit on the picture.
struct RemoteScreenView: View {
    let model: SessionModel
    /// The stream on screen: its size gives the picture's aspect without reading the viewport, which changes at
    /// touch rate.
    let config: VideoConfig
    /// False while a sheet or menu is up, so the hardware keyboard does not type into the Mac.
    var capturesKeyboard = true
    /// The keyboard lies over the bottom of the screen (layered deck): the statistics would be under it.
    var hidesStats = false
    /// The laptop pose: the bars are hidden and the pane draws these controls in a row above the picture.
    var controlRow: SessionControls?

    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        // The outer reader respects the safe area only to learn its insets: a reader that ignores the safe area
        // reports zero insets.
        GeometryReader { outer in
            let safe = outer.safeAreaInsets
            GeometryReader { proxy in
                pane(proxy: proxy, safe: safe)
            }
            .ignoresSafeArea()
        }
    }

    private func pane(proxy: GeometryProxy, safe: EdgeInsets) -> some View {
        let placement = placement(in: proxy, safe: safe)
        return ZStack(alignment: .topLeading) {
            KeyCaptureView(isEnabled: model.canControl && capturesKeyboard, onInput: model.send)
            ScreenPicture(model: model)
                .frame(width: placement.content.width, height: placement.content.height)
                .offset(x: placement.content.minX, y: placement.content.minY)
            if model.inputMode == .trackpad {
                RemoteTrackpadView(configuration: model.inputConfiguration, isEnabled: model.canControl,
                                   onInput: model.send, onPinch: { model.pinch($0, anchor: .pointer) })
            }
            ScreenOverlays(model: model, config: config, hidesStats: hidesStats)
                .frame(width: placement.overlays.width, height: placement.overlays.height)
                .offset(x: placement.overlays.minX, y: placement.overlays.minY)
                .allowsHitTesting(false)
            if let controlRow, let row = placement.controlRow {
                SessionControlRow(controls: controlRow)
                    .environment(\.layoutDirection, layoutDirection)
                    .frame(width: row.width, height: row.height)
                    .offset(x: row.minX, y: row.minY)
            }
        }
        // Pane coordinates are physical: the Mac's screen is never mirrored.
        .environment(\.layoutDirection, .leftToRight)
        .onChange(of: placement.content.size, initial: true) { _, size in
            model.setViewSize(size, scale: displayScale)
        }
        .onChange(of: displayScale) { _, scale in
            model.setViewSize(placement.content.size, scale: scale)
        }
    }

    private struct Placement {
        /// Where the picture is fitted, in pane points.
        var content: CGRect
        /// The unzoomed picture less the home-indicator band: where the badge, banner and statistics go.
        var overlays: CGRect
        /// The laptop pose's control row, across the top of the pane inside its safe area.
        var controlRow: CGRect?
    }

    private func placement(in proxy: GeometryProxy, safe: EdgeInsets) -> Placement {
        let isLTR = layoutDirection == .leftToRight
        var insets = ScreenPlacement.Insets(
            top: safe.top, left: isLTR ? safe.leading : safe.trailing, bottom: safe.bottom,
            right: isLTR ? safe.trailing : safe.leading)
        var row: CGRect?
        if controlRow != nil {
            // The row is a bar of our own: it counts as top inset, so the picture is fitted under it.
            let height = DeckLayout.Metrics().controlRowHeight
            row = CGRect(x: insets.left, y: insets.top, width: max(proxy.size.width - insets.left - insets.right, 0),
                         height: height)
            insets.top += height
        }
        let occlusions = proxy.reservedRegions(kind: .occlusion, layoutDirectionBehavior: .fixed)
            .filter(\.isActive)
            .map(\.frame)
        let aspect = config.height > 0 ? CGFloat(config.width) / CGFloat(config.height) : 0
        let content = ScreenPlacement.contentRect(bounds: proxy.size, insets: insets, occlusions: occlusions,
                                                  aspect: aspect)
        var overlays = ScreenPlacement.pictureRect(in: content, aspect: aspect)
        if overlays.isEmpty { overlays = content }
        overlays.size.height = max(min(overlays.maxY, proxy.size.height - insets.bottom) - overlays.minY, 0)
        return Placement(content: content, overlays: overlays, controlRow: row)
    }
}

/// The video and the pointer, and direct touch over them, in the content rectangle. Its own view because it reads
/// the viewport, which changes on every pan and zoom step.
private struct ScreenPicture: View {
    let model: SessionModel

    var body: some View {
        ZStack {
            VideoDisplayView(layer: model.displayLayer, pictureRect: model.viewport.pictureRect)
            CursorLayerView(model: model)
                .allowsHitTesting(false)
            if model.inputMode == .direct {
                DirectTouchView(viewport: model.viewport, epoch: model.videoEpoch, configuration: model.inputConfiguration,
                                isEnabled: model.canControl, onInput: model.send,
                                onPinch: { model.pinch($0, anchor: .fingers) })
            }
        }
    }
}

/// The reconnect badge or the input banner at the top of the picture, the statistics at its bottom leading
/// corner. Each reads its fast-changing state inside `Isolated`, so a stats tick or an input-status change
/// re-renders only that overlay, not the session view and its toolbar: an open menu would otherwise be rebuilt
/// every second and flicker.
private struct ScreenOverlays: View {
    let model: SessionModel
    let config: VideoConfig
    let hidesStats: Bool

    var body: some View {
        Color.clear
            .overlay(alignment: .top) { Isolated {
                if let badge = model.badge {
                    Label(badge, systemImage: "arrow.triangle.2.circlepath")
                        .font(.footnote.bold())
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.thinMaterial, in: .capsule)
                        .padding(.top, 4)
                        .symbolEffect(.rotate, options: .repeat(.continuous))
                } else {
                    inputBanner
                }
            } }
            .overlay(alignment: .bottomLeading) { Isolated {
                if !hidesStats, model.statsDisplay != .off {
                    StatsOverlay(values: StatsOverlay.Values(model: model, config: config),
                                 detailed: model.statsDisplay == .detailed)
                    .padding(8)
                }
            } }
    }

    /// "View only" when the Mac won't take input, and a lock badge while a password field has focus there.
    @ViewBuilder
    private var inputBanner: some View {
        if let message = viewOnlyMessage {
            banner(message, systemImage: "eye")
        } else if model.inputStatus?.secureInput == true {
            banner("Secure input on the Mac", systemImage: "lock.fill")
        }
    }

    private func banner(_ message: String, systemImage: String) -> some View {
        Label(message, systemImage: systemImage)
            .font(.footnote)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.thinMaterial, in: .capsule)
            .padding(.top, 4)
    }

    private var viewOnlyMessage: String? {
        guard let status = model.inputStatus else { return "View only: the Mac agent doesn't accept input" }
        if status.enabled { return nil }
        switch status.reason {
        case .accessibilityDenied: return "View only: allow Accessibility for Remote Desktop Agent on the Mac"
        case .disabled: return "View only: control is switched off on the Mac"
        default: return "View only"
        }
    }
}

/// Runs `content` in its own body, so the observable state it reads invalidates only this view and not the
/// view that contains it.
struct Isolated<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}
