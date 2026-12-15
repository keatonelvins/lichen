import SwiftUI

#if os(macOS)
import AppKit
import Observation
import Synchronization

/// Opens SQLite and reads initial note summaries on a background thread while AppKit initializes
/// `NSApplication.shared` on the main thread, hiding local DB I/O behind WindowServer startup.
private final class StartupPreloader: Sendable {
	private let semaphore = DispatchSemaphore(value: 0)
	private let storage = Mutex<PreloadedStore?>(nil)

	private init() {}

	static func start() -> StartupPreloader {
		let loader = StartupPreloader()
		DispatchQueue.global(qos: .userInteractive).async {
			let store = PreloadedStore.loadOnDisk()
			loader.storage.withLock { $0 = store }
			loader.semaphore.signal()
		}
		return loader
	}

	func wait() -> PreloadedStore {
		semaphore.wait()
		guard let store = storage.withLock({ $0 }) else {
			return PreloadedStore.loadOnDisk()
		}
		return store
	}
}

@main
enum LichenMacEntry {
	static func main() {
		// Render Kozo at its true outline weight (pure grayscale AA) instead of CoreGraphics's
		// LCD stem dilation, matching terminal renderers like Rex.
		UserDefaults.standard.register(defaults: [
			"CGFontRenderingFontSmoothingDisabled": true,
			"AppleFontSmoothing": 0,
		])

		// Keep unit-test host runs headless and side-effect free.
		if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
			let app = NSApplication.shared
			let testDelegate = TestHostAppDelegate()
			app.delegate = testDelegate
			withExtendedLifetime(testDelegate) {
				app.run()
			}
			return
		}

		// Kick off DB open + summary read immediately in parallel with NSApplication startup.
		let preloader = StartupPreloader.start()

		let app = NSApplication.shared
		let delegate = LichenMacAppDelegate(preloader: preloader)
		app.delegate = delegate
		withExtendedLifetime(delegate) {
			app.run()
		}
	}
}

private final class TestHostAppDelegate: NSObject, NSApplicationDelegate {}

private final class LichenMacAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
	private static let windowAutosaveName = "LichenMainWindow"

	private let preloader: StartupPreloader
	private var model: AppModel?
	private var window: NSWindow?
	private var windowMetrics: MacWindowMetrics?
	private var keyboardController: MacKeyboardController?
	private var pendingURLs: [URL] = []
	private var didCompleteLaunch = false

	init(preloader: StartupPreloader) {
		self.preloader = preloader
		super.init()
	}

	func applicationWillFinishLaunching(_ notification: Notification) {
		let store = preloader.wait()
		let model = AppModel(preloaded: store, deferCredentialsLoad: true, noteSessions: .onDisk())
		self.model = model

		if !pendingURLs.isEmpty {
			let urls = pendingURLs
			pendingURLs.removeAll()
			for url in urls {
				model.handleIncomingURL(url)
			}
		}

		let defaultRect = NSRect(x: 0, y: 0, width: 1060, height: 720)
		let window = NSWindow(
			contentRect: defaultRect,
			styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
			backing: .buffered,
			defer: false
		)
		window.title = "Lichen"
		window.titleVisibility = .hidden
		window.titlebarAppearsTransparent = true
		window.isReleasedWhenClosed = false
		window.minSize = NSSize(width: 480, height: 420)
		window.backgroundColor = NSColor(named: "Ground") ?? .windowBackgroundColor
		if !window.setFrameUsingName(Self.windowAutosaveName) {
			window.center()
		}
		window.setFrameAutosaveName(Self.windowAutosaveName)
		applyWindowAppearance(model.appearance, to: window)

		let metrics = MacWindowMetrics(width: window.contentLayoutRect.width)
		self.windowMetrics = metrics
		let hostingView = NSHostingView(
			rootView: MacRootHostView(model: model, metrics: metrics)
		)
		hostingView.frame = NSRect(origin: .zero, size: window.contentLayoutRect.size)
		hostingView.autoresizingMask = [.width, .height]
		window.contentView = hostingView
		window.delegate = self
		self.window = window

		window.makeKeyAndOrderFront(nil)
	}

	func applicationDidFinishLaunching(_ notification: Notification) {
		NSApp.activate(ignoringOtherApps: true)
		observeAppearanceChanges()

		// Defer menu bar, keyboard monitor, and async Keychain/sync until right after the first frame commits.
		DispatchQueue.main.async { [weak self] in
			guard let self, let model = self.model else { return }
			let keyboard = MacKeyboardController(model: model)
			keyboard.install()
			self.keyboardController = keyboard
			NSApp.mainMenu = self.buildMainMenu()
			self.didCompleteLaunch = true
			model.onSceneActive()
		}
	}

	func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
		false
	}

	func windowDidResize(_ notification: Notification) {
		guard let window = notification.object as? NSWindow else { return }
		windowMetrics?.update(width: window.contentLayoutRect.width)
	}

	func windowWillClose(_ notification: Notification) {
		model?.flushActiveBufferIfDirty()
	}

	func windowDidBecomeKey(_ notification: Notification) {
		model?.noteSessions?.isWindowActive = true
	}

	func windowDidResignKey(_ notification: Notification) {
		model?.noteSessions?.isWindowActive = false
	}

	func application(_ application: NSApplication, open urls: [URL]) {
		if let model {
			for url in urls {
				model.handleIncomingURL(url)
			}
			window?.makeKeyAndOrderFront(nil)
			NSApp.activate(ignoringOtherApps: true)
		} else {
			pendingURLs.append(contentsOf: urls)
		}
	}

	func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
		if !flag {
			window?.makeKeyAndOrderFront(nil)
		}
		return true
	}

	func applicationDidBecomeActive(_ notification: Notification) {
		guard didCompleteLaunch else { return }
		model?.onSceneActive()
	}

	func applicationDidResignActive(_ notification: Notification) {
		model?.onSceneInactive()
	}

	func applicationWillTerminate(_ notification: Notification) {
		keyboardController?.uninstall()
		model?.flushActiveBufferIfDirty()
		model?.noteSessions?.isWindowActive = false
	}

	// MARK: - Appearance Sync

	private func applyWindowAppearance(_ appearance: AppAppearance, to window: NSWindow) {
		switch appearance {
		case .system:
			window.appearance = nil
		case .light:
			window.appearance = NSAppearance(named: .aqua)
		case .dark:
			window.appearance = NSAppearance(named: .darkAqua)
		}
	}

	private func observeAppearanceChanges() {
		guard let model else { return }
		withObservationTracking {
			_ = model.appearance
		} onChange: { [weak self] in
			Task { @MainActor [weak self] in
				guard let self, let model = self.model, let window = self.window else { return }
				self.applyWindowAppearance(model.appearance, to: window)
				self.observeAppearanceChanges()
			}
		}
	}

	// MARK: - Menu Bar

	private func buildMainMenu() -> NSMenu {
		let mainMenu = NSMenu()

		// App menu
		let appMenuItem = NSMenuItem()
		let appMenu = NSMenu(title: "Lichen")
		appMenu.addItem(withTitle: "About Lichen", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
		appMenu.addItem(.separator())
		appMenu.addItem(withTitle: "Hide Lichen", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
		let hideOthers = appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
		hideOthers.keyEquivalentModifierMask = [.command, .option]
		appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
		appMenu.addItem(.separator())
		appMenu.addItem(withTitle: "Quit Lichen", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
		appMenuItem.submenu = appMenu
		mainMenu.addItem(appMenuItem)

		// File menu
		let fileMenuItem = NSMenuItem()
		let fileMenu = NSMenu(title: "File")
		fileMenu.addItem(makeItem("New Note", action: #selector(newNoteAction), key: "n"))
		fileMenu.addItem(makeItem("Today's Journal", action: #selector(todayJournalAction), key: "j"))
		fileMenu.addItem(.separator())
		fileMenu.addItem(makeItem("Command Palette", action: #selector(commandPaletteAction), key: "k"))
		fileMenu.addItem(.separator())
		fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
		fileMenuItem.submenu = fileMenu
		mainMenu.addItem(fileMenuItem)

		// Edit menu (keeps native NSTextView editing shortcuts working)
		let editMenuItem = NSMenuItem()
		let editMenu = NSMenu(title: "Edit")
		editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
		let redo = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
		redo.keyEquivalentModifierMask = [.command, .shift]
		editMenu.addItem(.separator())
		editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
		editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
		editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
		editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
		editMenuItem.submenu = editMenu
		mainMenu.addItem(editMenuItem)

		// Navigate menu
		let navMenuItem = NSMenuItem()
		let navMenu = NSMenu(title: "Navigate")
		navMenu.addItem(makeItem("Notes", action: #selector(openNotesAction), key: "1"))
		navMenu.addItem(makeItem("Journal", action: #selector(openJournalAction), key: "2"))
		navMenu.addItem(makeItem("Cuts", action: #selector(openCutsAction), key: "3"))
		navMenu.addItem(.separator())
		navMenu.addItem(makeItem("Back", action: #selector(navigateBackAction), key: "["))
		navMenu.addItem(makeItem("Forward", action: #selector(navigateForwardAction), key: "]"))
		navMenu.addItem(.separator())
		navMenu.addItem(makeItem("History", action: #selector(openHistoryAction), key: "h", modifiers: [.command, .shift]))
		navMenu.addItem(makeItem("Toggle Cut Edit", action: #selector(toggleCutEditAction), key: "e", modifiers: [.command, .shift]))
		navMenu.addItem(.separator())
		navMenu.addItem(makeItem("Sync Now", action: #selector(syncNowAction), key: ""))
		navMenuItem.submenu = navMenu
		mainMenu.addItem(navMenuItem)

		// Window menu
		let windowMenuItem = NSMenuItem()
		let windowMenu = NSMenu(title: "Window")
		windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
		windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
		windowMenu.addItem(.separator())
		windowMenu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
		windowMenuItem.submenu = windowMenu
		mainMenu.addItem(windowMenuItem)
		NSApp.windowsMenu = windowMenu

		// Help menu
		let helpMenuItem = NSMenuItem()
		let helpMenu = NSMenu(title: "Help")
		helpMenu.addItem(makeItem("Keys Reference", action: #selector(keysReferenceAction), key: ""))
		helpMenuItem.submenu = helpMenu
		mainMenu.addItem(helpMenuItem)
		NSApp.helpMenu = helpMenu

		return mainMenu
	}

	private func makeItem(
		_ title: String,
		action: Selector,
		key: String,
		modifiers: NSEvent.ModifierFlags = .command
	) -> NSMenuItem {
		let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
		item.target = self
		if !key.isEmpty {
			item.keyEquivalentModifierMask = modifiers
		}
		return item
	}

	func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
		guard let model else { return false }
		switch menuItem.action {
		case #selector(openHistoryAction):
			return model.activeNote != nil && model.activeNote?.isDeleted != true
		case #selector(toggleCutEditAction):
			return model.activeNote?.space == .cut
		default:
			return true
		}
	}

	private func ensureWindowVisible() {
		if let window, !window.isVisible {
			window.makeKeyAndOrderFront(nil)
		}
	}

	@objc private func newNoteAction() {
		ensureWindowVisible()
		model?.createNewNote()
	}
	@objc private func todayJournalAction() {
		ensureWindowVisible()
		model?.openOrCreateTodayJournal()
	}
	@objc private func commandPaletteAction() {
		guard let model else { return }
		ensureWindowVisible()
		model.openPalette()
	}
	@objc private func openNotesAction() {
		ensureWindowVisible()
		model?.navigate(to: .list(.note))
	}
	@objc private func openJournalAction() {
		ensureWindowVisible()
		model?.navigate(to: .list(.journal))
	}
	@objc private func openCutsAction() {
		ensureWindowVisible()
		model?.navigate(to: .list(.cut))
	}
	@objc private func navigateBackAction() { model?.navigateBack() }
	@objc private func navigateForwardAction() { model?.navigateForward() }
	@objc private func openHistoryAction() { model?.openHistory() }
	@objc private func toggleCutEditAction() { model?.toggleCutEditing() }
	@objc private func syncNowAction() {
		guard let model else { return }
		Task { await model.syncNow() }
	}
	@objc private func keysReferenceAction() {
		ensureWindowVisible()
		model?.keysSheetOpen = true
	}
}

private struct MacRootHostView: View {
	let model: AppModel
	let metrics: MacWindowMetrics

	var body: some View {
		MacRootView(model: model, metrics: metrics)
			.tint(Color(.ink))
			.preferredColorScheme(model.appearance.colorScheme)
	}
}

#else
import UIKit

@main
struct LichenApp: App {
	@State private var model = AppModel(deferCredentialsLoad: true, noteSessions: .onDisk())
	@Environment(\.scenePhase) private var scenePhase

	var body: some Scene {
		WindowGroup {
			PhoneRootView(model: model)
				.tint(Color(.ink))
				.preferredColorScheme(model.appearance.colorScheme)
				.onOpenURL { url in
					model.handleIncomingURL(url)
				}
				.onChange(of: scenePhase) { _, phase in
					handleScenePhase(phase)
				}
				.onChange(of: model.appearance) { _, appearance in
					applyWindowAppearance(appearance)
				}
				.task {
					applyWindowAppearance(model.appearance)
					model.onSceneActive()
				}
		}
	}

	private func applyWindowAppearance(_ appearance: AppAppearance) {
		// `.preferredColorScheme(nil)` alone does not reliably revert `UIWindow.overrideUserInterfaceStyle`
		// back to `.unspecified` after `.light`/`.dark` was active, so sync UIKit windows explicitly.
		let style = appearance.userInterfaceStyle
		for scene in UIApplication.shared.connectedScenes {
			guard let windowScene = scene as? UIWindowScene else { continue }
			for window in windowScene.windows {
				window.overrideUserInterfaceStyle = style
			}
		}
	}

	private func handleScenePhase(_ phase: ScenePhase) {
		switch phase {
		case .active:
			model.onSceneActive()
		case .inactive, .background:
			model.onSceneInactive()
		@unknown default:
			break
		}
	}
}

#endif
