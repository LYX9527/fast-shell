import AppKit
import SwiftUI

struct KafkaMessageSplit {
    static let initialFraction: CGFloat = 0.44
    static let dividerWidth: CGFloat = 9
    private static let minimumListWidth: CGFloat = 248
    private static let minimumInspectorWidth: CGFloat = 328
    static let minimumWidth = minimumListWidth + dividerWidth + minimumInspectorWidth

    let width: CGFloat
    var availableWidth: CGFloat { width - Self.dividerWidth }

    func clampedListWidth(_ proposed: CGFloat) -> CGFloat {
        min(max(Self.minimumListWidth, proposed), availableWidth - Self.minimumInspectorWidth)
    }

    func fraction(for proposed: CGFloat) -> CGFloat { clampedListWidth(proposed) / availableWidth }
}

private struct KafkaMessageDividerHandle: NSViewRepresentable {
    let drag: (CGFloat, Bool) -> Void
    let reset: () -> Void

    func makeNSView(context: Context) -> Handle { Handle() }

    func updateNSView(_ view: Handle, context: Context) {
        view.drag = drag
        view.reset = reset
    }

    final class Handle: NSView {
        var drag: ((CGFloat, Bool) -> Void)?
        var reset: (() -> Void)?
        private var initialX: CGFloat?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                initialX = nil
                reset?()
            } else {
                initialX = event.locationInWindow.x
            }
        }

        override func mouseDragged(with event: NSEvent) {
            if let initialX { drag?(event.locationInWindow.x - initialX, false) }
        }

        override func mouseUp(with event: NSEvent) {
            if let initialX { drag?(event.locationInWindow.x - initialX, true) }
            initialX = nil
        }
    }
}

@MainActor
struct KafkaMessageDivider: View {
    let split: KafkaMessageSplit
    let leftWidth: CGFloat
    @Binding var fraction: CGFloat
    @Binding var delta: CGFloat
    @State private var hovered = false

    var body: some View {
        let active = hovered || delta != 0
        Rectangle().fill(PanelPalette.surface)
            .overlay { Rectangle().fill(active ? PanelPalette.accent : PanelPalette.track).frame(width: active ? 2 : 1) }
            .frame(width: KafkaMessageSplit.dividerWidth).frame(maxHeight: .infinity)
            .overlay {
                KafkaMessageDividerHandle(drag: { translation, ended in
                    if ended {
                        if translation != 0 {
                            let startingWidth = split.clampedListWidth(split.availableWidth * fraction)
                            fraction = split.fraction(for: startingWidth + translation)
                        }
                        delta = 0
                    } else {
                        delta = translation
                    }
                }, reset: {
                    delta = 0
                    fraction = KafkaMessageSplit.initialFraction
                })
            }
            .onHover { hovered = $0 }
            .onDisappear {
                hovered = false
                delta = 0
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("消息列表和详情分隔线")
            .accessibilityValue("列表 \(Double(leftWidth / split.availableWidth).formatted(.percent.precision(.fractionLength(0))))")
            .accessibilityHint("可调整左右栏宽度，连按两次恢复默认宽度")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: fraction = split.fraction(for: leftWidth + split.availableWidth * 0.10)
                case .decrement: fraction = split.fraction(for: leftWidth - split.availableWidth * 0.10)
                @unknown default: break
                }
            }
            .accessibilityAction(named: Text("恢复默认宽度")) { fraction = KafkaMessageSplit.initialFraction }
    }
}
