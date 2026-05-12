import Cocoa
import QuartzCore

private func makeHUDLabel(frame: NSRect, fontSize: CGFloat, color: NSColor, bold: Bool) -> NSTextField {
    let label = NSTextField(frame: frame)
    label.isBezeled = false
    label.isEditable = false
    label.isSelectable = false
    label.drawsBackground = false
    label.textColor = color
    label.lineBreakMode = .byWordWrapping
    label.usesSingleLineMode = false
    label.font = .monospacedSystemFont(ofSize: fontSize, weight: bold ? .semibold : .regular)
    return label
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let launchOptions: LaunchOptions
    private var window: NSWindow!
    private var metalView: MetalView!
    private var renderer: Renderer!
    private var renderTimer: Timer?
    private var topicInputBuffer = ""
    private var topicInputTimer: Timer?
    private var renderedFrameCount = 0

    private var runtimePanel: NSVisualEffectView?
    private var metricsLabel: NSTextField?
    private var parameterLabel: NSTextField?
    private var errorHintLabel: NSTextField?
    private var timeScaleSlider: NSSlider?
    private var edgeGainSlider: NSSlider?
    private var exposureGainSlider: NSSlider?
    private var timeScaleValueLabel: NSTextField?
    private var edgeGainValueLabel: NSTextField?
    private var exposureGainValueLabel: NSTextField?
    private var errorToggleButton: NSButton?

    private var docWindow: NSWindow?
    private var docTextView: NSTextView?

    private var errorMenuItem: NSMenuItem?
    private var docMenuItem: NSMenuItem?
    private var lastDrawableSize = CGSize.zero
    private var hudRefreshCounter: UInt = 0

    init(launchOptions: LaunchOptions) {
        self.launchOptions = launchOptions
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let frame = NSRect(x: 100, y: 100, width: 800, height: 600)
        window = NSWindow(
            contentRect: frame,
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Metal Swift Learning Demo"
        window.isRestorable = false
        window.makeKeyAndOrderFront(nil)

        metalView = MetalView(frame: frame)
        metalView.keyEventTarget = self
        metalView.wantsLayer = true
        window.contentView = metalView
        window.makeFirstResponder(metalView)

        guard let layer = metalView.layer as? CAMetalLayer else {
            NSLog("MetalView backing layer is not CAMetalLayer.")
            NSApp.terminate(nil)
            return
        }

        layer.frame = metalView.bounds
        layer.contentsScale = window.backingScaleFactor
        layer.drawableSize = CGSize(width: metalView.bounds.width * layer.contentsScale,
                                    height: metalView.bounds.height * layer.contentsScale)

        guard let renderer = Renderer(layer: layer) else {
            NSLog("Renderer initialization failed.")
            NSApp.terminate(nil)
            return
        }
        self.renderer = renderer

        switchToTopic(launchOptions.initialTopic ?? .resourceMemory)
        installDemoMenu()
        installRuntimePanel()
        if launchOptions.selfCheckFrameLimit == nil {
            installDocumentationWindow()
        }
        applyUserParametersFromPanel()
        refreshRuntimePanel()
        if launchOptions.selfCheckFrameLimit == nil {
            updateDocumentationPage()
        } else {
            runtimePanel?.isHidden = true
        }
        startRenderTimer()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        topicInputTimer?.invalidate()
        renderTimer?.invalidate()
    }

    private func startRenderTimer() {
        renderTimer?.invalidate()
        renderTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.drawFrame()
        }
        if let renderTimer {
            RunLoop.main.add(renderTimer, forMode: .common)
        }
    }

    private func installDemoMenu() {
        let mainMenu = NSApp.mainMenu ?? NSMenu(title: "MainMenu")
        if NSApp.mainMenu == nil {
            NSApp.mainMenu = mainMenu
        }

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)
        appMenu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let demoMenuItem = NSMenuItem(title: "Demo", action: nil, keyEquivalent: "")
        let demoMenu = NSMenu(title: "Demo")
        demoMenuItem.submenu = demoMenu
        mainMenu.addItem(demoMenuItem)

        for (index, title) in MetalDemoTopic.allTitles.enumerated() {
            let topicValue = index + 1
            let key = topicValue <= 9 ? String(topicValue) : ""
            let item = NSMenuItem(title: "\(topicValue). \(title)", action: #selector(selectDemoTopicFromMenu(_:)), keyEquivalent: key)
            item.target = self
            item.tag = topicValue
            demoMenu.addItem(item)
        }

        demoMenu.addItem(.separator())

        let errorItem = NSMenuItem(title: "错误示例开关 (E)", action: #selector(toggleErrorExample(_:)), keyEquivalent: "e")
        errorItem.target = self
        errorItem.state = .off
        demoMenu.addItem(errorItem)
        errorMenuItem = errorItem

        let docItem = NSMenuItem(title: "显示/隐藏说明页 (H)", action: #selector(toggleDocumentationWindow(_:)), keyEquivalent: "h")
        docItem.target = self
        docItem.state = .on
        demoMenu.addItem(docItem)
        docMenuItem = docItem
    }

    private func updateWindowTitle() {
        window.title = "Metal Learning Demo - \(renderer.demoTopic.rawValue). \(renderer.demoTopicTitle())"
    }

    private func switchToTopic(_ topic: MetalDemoTopic) {
        renderer.setDemoTopic(topic)
        updateWindowTitle()
        updateDocumentationPage()
        refreshRuntimePanel()
    }

    private func installRuntimePanel() {
        guard runtimePanel == nil else { return }

        let panel = NSVisualEffectView(frame: NSRect(x: 14, y: 14, width: 370, height: 360))
        panel.material = .hudWindow
        panel.blendingMode = .withinWindow
        panel.state = .active
        panel.wantsLayer = true
        panel.layer?.cornerRadius = 10.0
        panel.autoresizingMask = [.maxXMargin, .maxYMargin]

        let title = makeHUDLabel(frame: NSRect(x: 12, y: 330, width: 346, height: 20), fontSize: 12, color: .white, bold: true)
        title.stringValue = "实时参数面板"
        panel.addSubview(title)

        let metrics = makeHUDLabel(frame: NSRect(x: 12, y: 262, width: 346, height: 60), fontSize: 11, color: .white, bold: false)
        panel.addSubview(metrics)
        metricsLabel = metrics

        let params = makeHUDLabel(frame: NSRect(x: 12, y: 190, width: 346, height: 68), fontSize: 11, color: NSColor(white: 0.92, alpha: 1.0), bold: false)
        panel.addSubview(params)
        parameterLabel = params

        let timeLabel = makeHUDLabel(frame: NSRect(x: 12, y: 184, width: 170, height: 16), fontSize: 11, color: NSColor(white: 0.9, alpha: 1.0), bold: false)
        timeLabel.stringValue = "时间倍率"
        panel.addSubview(timeLabel)

        let timeValue = makeHUDLabel(frame: NSRect(x: 300, y: 184, width: 58, height: 16), fontSize: 11, color: .white, bold: false)
        timeValue.alignment = .right
        panel.addSubview(timeValue)
        timeScaleValueLabel = timeValue

        let timeSlider = NSSlider(value: 1.0, minValue: 0.5, maxValue: 2.0, target: self, action: #selector(handleParameterSliderChanged(_:)))
        timeSlider.frame = NSRect(x: 12, y: 163, width: 346, height: 20)
        panel.addSubview(timeSlider)
        timeScaleSlider = timeSlider

        let edgeLabel = makeHUDLabel(frame: NSRect(x: 12, y: 143, width: 170, height: 16), fontSize: 11, color: NSColor(white: 0.9, alpha: 1.0), bold: false)
        edgeLabel.stringValue = "边缘强度倍率"
        panel.addSubview(edgeLabel)

        let edgeValue = makeHUDLabel(frame: NSRect(x: 300, y: 143, width: 58, height: 16), fontSize: 11, color: .white, bold: false)
        edgeValue.alignment = .right
        panel.addSubview(edgeValue)
        edgeGainValueLabel = edgeValue

        let edgeSlider = NSSlider(value: 1.0, minValue: 0.5, maxValue: 2.5, target: self, action: #selector(handleParameterSliderChanged(_:)))
        edgeSlider.frame = NSRect(x: 12, y: 122, width: 346, height: 20)
        panel.addSubview(edgeSlider)
        edgeGainSlider = edgeSlider

        let exposureLabel = makeHUDLabel(frame: NSRect(x: 12, y: 102, width: 170, height: 16), fontSize: 11, color: NSColor(white: 0.9, alpha: 1.0), bold: false)
        exposureLabel.stringValue = "曝光倍率"
        panel.addSubview(exposureLabel)

        let exposureValue = makeHUDLabel(frame: NSRect(x: 300, y: 102, width: 58, height: 16), fontSize: 11, color: .white, bold: false)
        exposureValue.alignment = .right
        panel.addSubview(exposureValue)
        exposureGainValueLabel = exposureValue

        let exposureSlider = NSSlider(value: 1.0, minValue: 0.5, maxValue: 2.5, target: self, action: #selector(handleParameterSliderChanged(_:)))
        exposureSlider.frame = NSRect(x: 12, y: 81, width: 346, height: 20)
        panel.addSubview(exposureSlider)
        exposureGainSlider = exposureSlider

        let errorToggle = NSButton(checkboxWithTitle: "错误示例开关 (E)", target: self, action: #selector(toggleErrorExample(_:)))
        errorToggle.frame = NSRect(x: 12, y: 56, width: 220, height: 20)
        panel.addSubview(errorToggle)
        errorToggleButton = errorToggle

        let errorHint = makeHUDLabel(frame: NSRect(x: 12, y: 12, width: 346, height: 42), fontSize: 10.5, color: NSColor(calibratedRed: 1.0, green: 0.84, blue: 0.35, alpha: 1.0), bold: false)
        panel.addSubview(errorHint)
        errorHintLabel = errorHint

        runtimePanel = panel
        metalView.addSubview(panel)
    }

    private func installDocumentationWindow() {
        guard docWindow == nil else { return }

        let docWindow = NSWindow(
            contentRect: NSRect(x: 940, y: 120, width: 500, height: 580),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        docWindow.isReleasedWhenClosed = false
        docWindow.title = "场景说明页"

        let scrollView = NSScrollView(frame: docWindow.contentView!.bounds)
        scrollView.autoresizingMask = [.width, .height]
        scrollView.hasVerticalScroller = true

        let textView = NSTextView(frame: scrollView.contentView.bounds)
        textView.isEditable = false
        textView.isSelectable = true
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textColor = .textColor
        textView.backgroundColor = NSColor(white: 0.98, alpha: 1.0)
        textView.autoresizingMask = [.width, .height]
        scrollView.documentView = textView

        docWindow.contentView?.addSubview(scrollView)
        docWindow.orderFront(nil)

        self.docWindow = docWindow
        self.docTextView = textView
    }

    private func applyUserParametersFromPanel() {
        renderer.setUserParameterTimeScale(
            Float(timeScaleSlider?.doubleValue ?? 1.0),
            edgeGain: Float(edgeGainSlider?.doubleValue ?? 1.0),
            exposureGain: Float(exposureGainSlider?.doubleValue ?? 1.0)
        )
    }

    private func refreshRuntimePanel() {
        let stats = renderer.runtimeStats()
        let gpuText = stats.gpuFrameTimeMs >= 0.0 ? String(format: "%.2f ms", stats.gpuFrameTimeMs) : "N/A"
        let cpuText = String(format: "%.2f", stats.cpuFrameTimeMs)
        let memoryText = String(format: "%.1f", stats.estimatedMemoryMB)

        metricsLabel?.stringValue = "主题 \(renderer.demoTopic.rawValue): \(renderer.demoTopicTitle())\nCPU 帧时: \(cpuText) ms   GPU 帧时: \(gpuText)\n显存占用: \(memoryText) MB"
        parameterLabel?.stringValue = "实时参数\nScene \(renderer.scenePathSummary())\nPost \(renderer.postPathSummary())\nUpscale \(renderer.upscalePathSummary())\nFallback \(renderer.runtimeFallbackSummary())"

        timeScaleValueLabel?.stringValue = String(format: "%.2f", timeScaleSlider?.doubleValue ?? 1.0)
        edgeGainValueLabel?.stringValue = String(format: "%.2f", edgeGainSlider?.doubleValue ?? 1.0)
        exposureGainValueLabel?.stringValue = String(format: "%.2f", exposureGainSlider?.doubleValue ?? 1.0)

        errorToggleButton?.state = stats.errorExampleEnabled ? .on : .off
        errorMenuItem?.state = errorToggleButton?.state ?? .off
        if stats.errorExampleEnabled {
            errorHintLabel?.stringValue = "错误示例: \(renderer.errorExampleSummary())"
        } else {
            errorHintLabel?.stringValue = "错误示例: 已关闭。可按 E 快速切换。"
        }
    }

    private func updateDocumentationPage() {
        guard let docTextView else { return }
        let errorPart = renderer.errorExampleEnabled() ? renderer.errorExampleSummary() : "错误示例关闭时显示标准实现路径。"
        docTextView.string = "主题 \(renderer.demoTopic.rawValue): \(renderer.demoTopicTitle())\n\n\(topicDocumentation(renderer.demoTopic))\n\n错误示例开关说明:\n\(errorPart)\n\n快捷键:\nE 错误示例开关\nH 显示/隐藏说明页\nC 触发单帧 GPU Capture（写入 /tmp/MetalDemoSwift_frame.gputrace）"
        docWindow?.title = "场景说明页 - \(renderer.demoTopic.rawValue). \(renderer.demoTopicTitle())"
    }

    @objc private func handleParameterSliderChanged(_ sender: Any?) {
        _ = sender
        applyUserParametersFromPanel()
        refreshRuntimePanel()
    }

    @objc func toggleErrorExample(_ sender: Any?) {
        let enabled: Bool
        if let button = sender as? NSButton {
            enabled = button.state == .on
        } else {
            enabled = !renderer.errorExampleEnabled()
        }
        renderer.setErrorExampleEnabled(enabled)
        errorToggleButton?.state = enabled ? .on : .off
        errorMenuItem?.state = errorToggleButton?.state ?? .off
        updateDocumentationPage()
        refreshRuntimePanel()
        window.makeFirstResponder(metalView)
    }

    @objc func toggleDocumentationWindow(_ sender: Any?) {
        _ = sender
        guard let docWindow else { return }
        if docWindow.isVisible {
            docWindow.orderOut(nil)
            docMenuItem?.state = .off
        } else {
            docWindow.orderFront(nil)
            docMenuItem?.state = .on
        }
        window.makeFirstResponder(metalView)
    }

    private func commitTopicBuffer() {
        guard !topicInputBuffer.isEmpty else { return }
        let value = Int(topicInputBuffer) ?? 0
        topicInputBuffer = ""
        topicInputTimer?.invalidate()
        topicInputTimer = nil
        if let topic = MetalDemoTopic(rawValue: value) {
            switchToTopic(topic)
        }
    }

    func handleDemoKeyEvent(_ event: NSEvent) {
        guard let characters = event.charactersIgnoringModifiers, let scalar = characters.unicodeScalars.first else {
            return
        }

        let c = scalar.value
        if c == 69 || c == 101 {
            toggleErrorExample(nil)
            return
        }
        if c == 72 || c == 104 {
            toggleDocumentationWindow(nil)
            return
        }
        if c == 67 || c == 99 {
            renderer.requestOneFrameCapture()
            return
        }

        if c >= 48 && c <= 57 {
            topicInputBuffer.append(String(UnicodeScalar(c)!))
            if topicInputBuffer.count >= 2 || (topicInputBuffer.count == 1 && topicInputBuffer != "1") {
                commitTopicBuffer()
            } else {
                topicInputTimer?.invalidate()
                topicInputTimer = Timer.scheduledTimer(withTimeInterval: 0.24, repeats: false) { [weak self] _ in
                    self?.commitTopicBuffer()
                }
            }
            return
        }

        if c == 0x0d || c == 0x03 {
            commitTopicBuffer()
            return
        }
        if c == 0x1b {
            topicInputBuffer = ""
            topicInputTimer?.invalidate()
            topicInputTimer = nil
        }
    }

    @objc private func selectDemoTopicFromMenu(_ sender: NSMenuItem) {
        if let topic = MetalDemoTopic(rawValue: sender.tag) {
            switchToTopic(topic)
        }
    }

    func drawFrame() {
        guard let metalLayer = metalView.layer as? CAMetalLayer else { return }
        metalLayer.frame = metalView.bounds
        let scale = window.backingScaleFactor
        metalLayer.contentsScale = scale
        let newDrawableSize = CGSize(width: metalView.bounds.width * scale, height: metalView.bounds.height * scale)
        if newDrawableSize != lastDrawableSize {
            metalLayer.drawableSize = newDrawableSize
            lastDrawableSize = newDrawableSize
        }
        renderer.render()
        renderedFrameCount += 1
        hudRefreshCounter += 1
        if hudRefreshCounter >= 12 {
            hudRefreshCounter = 0
            refreshRuntimePanel()
        }
        if let selfCheckFrameLimit = launchOptions.selfCheckFrameLimit, renderedFrameCount >= selfCheckFrameLimit {
            emitSelfCheckAndTerminate()
        }
    }

    private func emitSelfCheckAndTerminate() {
        renderTimer?.invalidate()
        renderTimer = nil
        let stats = renderer.runtimeStats()
        let summary = [
            "SELF_CHECK",
            "topic=\(renderer.demoTopic.rawValue)",
            "title=\(renderer.demoTopicTitle().replacingOccurrences(of: " ", with: "_"))",
            "scene=\(renderer.scenePathSummary().replacingOccurrences(of: " ", with: "_"))",
            "post=\(renderer.postPathSummary().replacingOccurrences(of: " ", with: "_"))",
            "upscale=\(renderer.upscalePathSummary().replacingOccurrences(of: " ", with: "_"))",
            "fallback=\(renderer.runtimeFallbackSummary().replacingOccurrences(of: " ", with: "_"))",
            String(format: "cpuMs=%.2f", stats.cpuFrameTimeMs),
            String(format: "gpuMs=%.2f", stats.gpuFrameTimeMs),
            String(format: "memoryMB=%.1f", stats.estimatedMemoryMB)
        ].joined(separator: " ")
        print(summary)
        fflush(stdout)
        NSApp.terminate(nil)
    }
}
