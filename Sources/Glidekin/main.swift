import AppKit

if let i = CommandLine.arguments.firstIndex(of: "--speech-test"), CommandLine.arguments.count > i + 2 {
    SpeechTest.run(Array(CommandLine.arguments[(i + 1)...]))
}

MainActor.assumeIsolated {
    let app = NSApplication.shared, controller = AppController()
    app.delegate = controller
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(controller) { app.run() }
}
