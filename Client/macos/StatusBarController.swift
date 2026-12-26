//
//  StatusBarController.swift
//  Menu bar presence: lets you connect, flip NC/Ambient/Off, and toggle launch-at-login
//  without opening the main window. Also owns the global hotkey that cycles modes.
//

import AppKit
import Combine
import ServiceManagement
import Carbon.HIToolbox

@objc final class StatusBarControllerFactory: NSObject {
    @objc static func start(window: NSWindow?) {
        StatusBarController.shared.attach(window: window)
    }
}

final class StatusBarController: NSObject {
    static let shared = StatusBarController()

    private let model = HeadphonesModel.shared
    private var statusItem: NSStatusItem!
    private weak var mainWindow: NSWindow?
    private var cancellables = Set<AnyCancellable>()

    private var hotKeyRef: EventHotKeyRef?
    private var hotKeyHandler: EventHandlerRef?

    // UI order: NC -> Ambient -> Off -> NC ...
    private let modeCycle: [SHCAmbientMode] = [.noiseCanceling, .ambientSound, .off]

    func attach(window: NSWindow?) {
        guard statusItem == nil else { return }
        mainWindow = window
        window?.isReleasedWhenClosed = false

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        updateIcon()
        rebuildMenu()

        model.$mode.sink { [weak self] _ in self?.onStateChanged() }.store(in: &cancellables)
        model.$connected.sink { [weak self] _ in self?.onStateChanged() }.store(in: &cancellables)
        model.$connecting.sink { [weak self] _ in self?.onStateChanged() }.store(in: &cancellables)
        model.$deviceName.sink { [weak self] _ in self?.onStateChanged() }.store(in: &cancellables)

        registerHotKey()
        model.startAutoReconnect()
    }

    private func onStateChanged() {
        updateIcon()
        rebuildMenu()
    }

    private func updateIcon() {
        guard let button = statusItem.button else { return }
        let symbol: String
        switch (model.connected, model.connecting, model.mode) {
        case (false, true, _): symbol = "antenna.radiowaves.left.and.right"
        case (false, false, _): symbol = "headphones"
        case (true, _, .noiseCanceling): symbol = "speaker.slash.fill"
        case (true, _, .ambientSound): symbol = "wind"
        case (true, _, .off): symbol = "headphones.circle.fill"
        @unknown default: symbol = "headphones"
        }
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "SonyBridge")
    }

    private func rebuildMenu() {
        let menu = NSMenu()

        let headerTitle: String
        if model.connected {
            headerTitle = model.deviceName
        } else if model.connecting {
            headerTitle = "Connecting…"
        } else {
            headerTitle = "Waiting for headphones…"
        }
        let header = NSMenuItem(title: headerTitle, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        if model.connected {
            menu.addItem(modeItem("Noise Canceling", mode: .noiseCanceling))
            menu.addItem(modeItem("Ambient Sound", mode: .ambientSound))
            menu.addItem(modeItem("Off", mode: .off))
            menu.addItem(.separator())
            menu.addItem(action("Disconnect", #selector(disconnect)))
        } else if !model.connecting {
            menu.addItem(action("Connect Manually…", #selector(connect)))
        }

        menu.addItem(.separator())
        menu.addItem(action("Open SonyBridge", #selector(openWindow)))

        let loginItem = action("Launch at Login", #selector(toggleLaunchAtLogin))
        loginItem.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        menu.addItem(loginItem)

        menu.addItem(.separator())
        menu.addItem(action("Quit SonyBridge", #selector(quit), key: "q"))

        statusItem.menu = menu
    }

    private func modeItem(_ title: String, mode: SHCAmbientMode) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(selectMode(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = mode.rawValue
        item.state = (model.mode == mode) ? .on : .off
        return item
    }

    private func action(_ title: String, _ selector: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func selectMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? Int, let mode = SHCAmbientMode(rawValue: raw) else { return }
        model.setMode(mode)
    }

    @objc private func connect() { model.connect() }
    @objc private func disconnect() { model.disconnect() }

    @objc private func openWindow() {
        NSApp.activate(ignoringOtherApps: true)
        mainWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            NSLog("SonyBridge: failed to toggle launch-at-login: \(error)")
        }
        rebuildMenu()
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: - Global hotkey (Option+Shift+N) to cycle NC -> Ambient -> Off without opening the app.

    private func registerHotKey() {
        var hotKeyID = EventHotKeyID(signature: OSType(0x53484342), id: 1) // 'SHCB'
        let modifiers = UInt32(optionKey | shiftKey)
        let keyCode = UInt32(kVK_ANSI_N)

        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData -> OSStatus in
            guard let userData = userData else { return noErr }
            let controller = Unmanaged<StatusBarController>.fromOpaque(userData).takeUnretainedValue()
            controller.cycleMode()
            return noErr
        }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &hotKeyHandler)

        RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
    }

    private func cycleMode() {
        guard model.connected else { return }
        let idx = modeCycle.firstIndex(of: model.mode) ?? 0
        model.setMode(modeCycle[(idx + 1) % modeCycle.count])
    }

    deinit {
        if let hotKeyRef = hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let hotKeyHandler = hotKeyHandler { RemoveEventHandler(hotKeyHandler) }
    }
}
