import Cocoa

struct LaunchOptions {
	let initialTopic: MetalDemoTopic?
	let selfCheckFrameLimit: Int?

	init(arguments: [String]) {
		var topic: MetalDemoTopic?
		var frameLimit: Int?
		var index = 1
		while index < arguments.count {
			let argument = arguments[index]
			switch argument {
			case "--topic":
				if index + 1 < arguments.count, let value = Int(arguments[index + 1]), let parsedTopic = MetalDemoTopic(rawValue: value) {
					topic = parsedTopic
				}
				index += 2
			case "--self-check-frames":
				if index + 1 < arguments.count, let value = Int(arguments[index + 1]), value > 0 {
					frameLimit = value
				}
				index += 2
			default:
				index += 1
			}
		}
		self.initialTopic = topic
		self.selfCheckFrameLimit = frameLimit
	}
}

let app = NSApplication.shared
let delegate = AppDelegate(launchOptions: LaunchOptions(arguments: ProcessInfo.processInfo.arguments))
app.delegate = delegate
app.setActivationPolicy(.regular)
app.activate(ignoringOtherApps: true)
app.run()
