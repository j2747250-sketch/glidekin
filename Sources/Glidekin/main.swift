import AppKit

MainActor.assumeIsolated {
    let app = NSApplication.shared, controller = AppController()
    app.delegate = controller
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(controller) { app.run() }
}
