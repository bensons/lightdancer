import AppKit
import MetalKit

private final class Quitter: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
}

/// What the light answers. The raw value is the key that chooses it while the app runs.
enum Mode: Int, CaseIterable {
    case music = 1, mind, test
    var name: String { "\(self)" }
}

/// Hands the renderer whichever source is current. The lock lets a key press change the source without
/// depending on which thread draws.
final class Stage {
    private let lock = NSLock()
    private var source: (Double) -> Features = { _ in Features() }

    func perform(_ next: @escaping (Double) -> Features) {
        lock.lock(); source = next; lock.unlock()
    }

    func features(_ dt: Double) -> Features {
        lock.lock(); let current = source; lock.unlock()
        return current(dt)
    }
}

/// Opens the performance window and runs the app. `enter` starts a mode: it is called with `mode` once the
/// app has finished launching, and again whenever a number key chooses one.
func runApp(mode: Mode, enter: @escaping (Mode) -> Void, source: @escaping (Double) -> Features,
            display: Int?, windowed: Bool, film: Bool) -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    let quitter = Quitter()   // app.delegate is weak; main() never returns, so this stays alive
    app.delegate = quitter

    // Minimal menu so Cmd-Q works.
    let menu = NSMenu(), appItem = NSMenuItem(), appMenu = NSMenu()
    appMenu.addItem(withTitle: "Quit Lightdancer", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    appItem.submenu = appMenu
    menu.addItem(appItem)
    app.mainMenu = menu

    let screens = NSScreen.screens
    for (i, s) in screens.enumerated() { print("display \(i): \(s.localizedName) \(Int(s.frame.width))x\(Int(s.frame.height))") }
    var screen = NSScreen.main ?? screens[0]
    if let d = display {
        if screens.indices.contains(d) { screen = screens[d] }
        else { fputs("lightdancer: no display \(d); using the main screen\n", stderr) }
    }

    let size = NSSize(width: 1280, height: 720)
    // With `screen:` the rect is relative to that screen's own bottom-left corner, not global.
    let frame = NSRect(x: (screen.frame.width - size.width) / 2, y: (screen.frame.height - size.height) / 2,
                       width: size.width, height: size.height)
    let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false, screen: screen)
    window.title = "Lightdancer"
    window.backgroundColor = .black
    window.collectionBehavior.insert(.fullScreenPrimary)
    window.isReleasedWhenClosed = false

    let view = MTKView(frame: NSRect(origin: .zero, size: size))
    view.preferredFramesPerSecond = screen.maximumFramesPerSecond
    window.contentView = view
    guard let renderer = Renderer(view: view) else {
        let alert = NSAlert()
        alert.messageText = "Lightdancer cannot start"
        alert.informativeText = "No usable Metal GPU was found."
        alert.runModal()
        exit(1)
    }
    renderer.source = source
    renderer.film = film

    let activity = ProcessInfo.processInfo.beginActivity(
        options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Lightdancer performance")

    // No words are drawn on the performance, so a change of mode shows in the window's title and on stdout.
    func perform(_ mode: Mode) {
        enter(mode)
        window.title = "Lightdancer: \(mode.name)"
        print("mode \(mode.rawValue): \(mode.name)")
    }

    let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
        let key = event.charactersIgnoringModifiers?.lowercased()
        if let chosen = key.flatMap({ Int($0) }).flatMap(Mode.init(rawValue:)) {
            perform(chosen)      // the current mode's own key starts it again from rest
            return nil
        }
        switch key {
        case "\u{1b}", "q": NSApp.terminate(nil)
        case "f": window.toggleFullScreen(nil)
        case "d": renderer.debug.toggle()
        case " ": renderer.film.toggle()
        default: return event
        }
        return nil
    }

    // Hide the cursor until the mouse moves; re-armed every 3 s.
    let hider = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
        NSCursor.setHiddenUntilMouseMoves(true)
    }

    window.makeKeyAndOrderFront(nil)
    app.activate(ignoringOtherApps: true)
    // Both wait for the run loop: fullscreen is unreliable before the app has finished launching.
    DispatchQueue.main.async {
        print("performing on: \(window.screen?.localizedName ?? "unknown screen")")
        if !windowed { window.toggleFullScreen(nil) }
        perform(mode)
    }

    // Strong references for the life of the app.
    withExtendedLifetime((renderer, window, activity, monitor, hider, quitter)) { app.run() }
    exit(0)
}
