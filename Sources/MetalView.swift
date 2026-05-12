import AppKit
import QuartzCore

final class MetalView: NSView {
    weak var keyEventTarget: AppDelegate?

    override func makeBackingLayer() -> CALayer {
        CAMetalLayer()
    }

    override var wantsUpdateLayer: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if let keyEventTarget {
            keyEventTarget.handleDemoKeyEvent(event)
        } else {
            super.keyDown(with: event)
        }
    }
}
