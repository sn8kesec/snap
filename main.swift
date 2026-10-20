import Cocoa
import Carbon.HIToolbox
import CoreGraphics
import ServiceManagement

private enum DefaultsKey {
    static let evidenceFolders = "evidenceFolders"
    static let filenameTemplate = "filenameTemplate"
    static let openInPreview = "openInPreview"
}

private enum SnapError: LocalizedError {
    case captureToolMissing
    case captureFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .captureToolMissing:
            return "The macOS screencapture tool could not be found."
        case .captureFailed(let status):
            return "Screen capture failed (exit status \(status))."
        }
    }
}

private struct CaptureResult {
    let status: Int32
    let launchError: Error?
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let defaults = UserDefaults.standard
    private let files = FileManager.default
    private let home = FileManager.default.homeDirectoryForCurrentUser
    private let engagementItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let folderItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var statusItem: NSStatusItem!
    private var captureItem: NSMenuItem!
    private var capturing = false
    private var hotKeyRef: EventHotKeyRef?
    private var hotKeyHandlerRef: EventHandlerRef?

    private var engagementFile: URL {
        home.appendingPathComponent(".current_engagement", isDirectory: false)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        defaults.register(defaults: [
            DefaultsKey.filenameTemplate: "{engagement}_{date}_{time}",
            DefaultsKey.openInPreview: true
        ])

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "camera.viewfinder",
                                   accessibilityDescription: "Snap screenshot utility")
            button.toolTip = "Snap — pentest evidence capture"
        }

        let menu = NSMenu()
        menu.delegate = self

        engagementItem.isEnabled = false
        folderItem.isEnabled = false
        folderItem.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        menu.addItem(engagementItem)
        menu.addItem(folderItem)
        menu.addItem(.separator())

        captureItem = item("Capture Region", #selector(capture), "c", symbol: "viewfinder")
        captureItem.keyEquivalent = "s"
        captureItem.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(captureItem)
        menu.addItem(item("Set Engagement…", #selector(setEngagement), "e",
                          symbol: "person.text.rectangle"))
        menu.addItem(item("Choose Evidence Folder…", #selector(chooseFolder), "",
                          symbol: "folder.badge.plus"))
        menu.addItem(item("Open Evidence Folder", #selector(openFolder), "o",
                          symbol: "folder"))
        menu.addItem(.separator())
        menu.addItem(item("Settings…", #selector(showSettings), ",", symbol: "gearshape"))
        menu.addItem(item("Screen Recording Settings…", #selector(openPrivacySettings), "",
                          symbol: "lock.shield"))
        menu.addItem(.separator())
        menu.addItem(item("Quit Snap", #selector(NSApplication.terminate(_:)), "q",
                          symbol: "power", target: NSApp))
        statusItem.menu = menu

        registerGlobalHotKey()
        removeTemporaryCaptures(olderThan: 24 * 60 * 60)
        refreshMenu()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let hotKeyHandlerRef { RemoveEventHandler(hotKeyHandlerRef) }
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshMenu()
    }

    private func item(_ title: String, _ action: Selector, _ key: String,
                      symbol: String, target: AnyObject? = nil) -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: action, keyEquivalent: key)
        menuItem.target = target ?? self
        menuItem.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        return menuItem
    }

    private func refreshMenu() {
        let engagement = currentEngagement()
        let folder = evidenceDirectory(for: engagement)
        engagementItem.title = "Engagement: \(engagement)"
        folderItem.title = abbreviatedPath(folder.path)
        folderItem.toolTip = folder.path
        captureItem?.title = capturing ? "Capturing…" : "Capture Region"
        captureItem?.isEnabled = !capturing
    }

    private func registerGlobalHotKey() {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        let handlerStatus = InstallEventHandler(
            GetApplicationEventTarget(), snapHotKeyHandler, 1, &eventType,
            Unmanaged.passUnretained(self).toOpaque(), &hotKeyHandlerRef
        )
        guard handlerStatus == noErr else {
            showError("Could not install the global shortcut handler (error \(handlerStatus)).")
            return
        }

        let hotKeyID = EventHotKeyID(signature: 0x534E4150, id: 1) // "SNAP"
        let registerStatus = RegisterEventHotKey(
            UInt32(kVK_ANSI_S), UInt32(cmdKey | shiftKey), hotKeyID,
            GetApplicationEventTarget(), 0, &hotKeyRef
        )
        if registerStatus != noErr {
            if let hotKeyHandlerRef { RemoveEventHandler(hotKeyHandlerRef) }
            self.hotKeyHandlerRef = nil
            showError("Could not register ⌘⇧S because another app is already using it (error \(registerStatus)).")
        }
    }

    func handleGlobalHotKey() {
        capture()
    }

    private func currentEngagement() -> String {
        let raw = (try? String(contentsOf: engagementFile, encoding: .utf8)) ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = normalizedEngagement(trimmed)
        return normalized.isEmpty ? "misc" : normalized
    }

    private func normalizedEngagement(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let scalars = trimmed.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && $0 != "/" && $0 != ":"
        }
        let normalized = String(String.UnicodeScalarView(scalars))
            .trimmingCharacters(in: .whitespaces)
        return normalized == "." || normalized == ".." ? "" : normalized
    }

    private func evidenceDirectory(for engagement: String) -> URL {
        if let paths = defaults.dictionary(forKey: DefaultsKey.evidenceFolders) as? [String: String],
           let customPath = paths[engagement], !customPath.isEmpty {
            return URL(fileURLWithPath: customPath, isDirectory: true)
        }
        return home.appendingPathComponent("engagements", isDirectory: true)
            .appendingPathComponent(engagement, isDirectory: true)
            .appendingPathComponent("evidence", isDirectory: true)
    }

    private func ensureDirectory(_ directory: URL) -> Bool {
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            var isDirectory: ObjCBool = false
            guard files.fileExists(atPath: directory.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                showError("The evidence path is not a folder:\n\(directory.path)")
                return false
            }
            return true
        } catch {
            showError("Could not create the evidence folder:\n\(directory.path)\n\n\(error.localizedDescription)")
            return false
        }
    }

    private func abbreviatedPath(_ path: String) -> String {
        let homePath = home.path
        let displayed = path.hasPrefix(homePath) ? "~" + path.dropFirst(homePath.count) : path
        if displayed.count <= 54 { return displayed }
        return "…" + displayed.suffix(53)
    }

    @objc private func capture() {
        guard !capturing else { return }

        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            showPermissionAlert()
            return
        }

        let engagement = currentEngagement()
        let directory = evidenceDirectory(for: engagement)
        guard ensureDirectory(directory) else { return }

        let defaultName = renderedFilename(for: engagement)
        let temporaryURL = files.temporaryDirectory
            .appendingPathComponent("snap-capture-\(UUID().uuidString).png", isDirectory: false)

        capturing = true
        refreshMenu()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = AppDelegate.runCapture(to: temporaryURL)
                DispatchQueue.main.async { [weak self] in
                    self?.captureFinished(result, temporaryURL: temporaryURL,
                                          directory: directory, defaultName: defaultName)
                }
            }
        }
    }

    nonisolated private static func runCapture(to destination: URL) -> CaptureResult {
        let process = Process()
        let executable = URL(fileURLWithPath: "/usr/sbin/screencapture")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            return CaptureResult(status: -1, launchError: SnapError.captureToolMissing)
        }
        process.executableURL = executable
        process.arguments = ["-i", "-s", destination.path]
        do {
            try process.run()
            process.waitUntilExit()
            return CaptureResult(status: process.terminationStatus, launchError: nil)
        } catch {
            return CaptureResult(status: -1, launchError: error)
        }
    }

    private func captureFinished(_ result: CaptureResult, temporaryURL: URL,
                                 directory: URL, defaultName: String) {
        if let error = result.launchError {
            try? files.removeItem(at: temporaryURL)
            finishCapture()
            showError("Could not start screen capture:\n\(error.localizedDescription)")
            return
        }

        let byteCount = ((try? files.attributesOfItem(atPath: temporaryURL.path)[.size]) as? NSNumber)?.intValue ?? 0
        guard byteCount > 0 else {
            try? files.removeItem(at: temporaryURL)
            finishCapture()
            if result.status != 0 {
                showError(SnapError.captureFailed(result.status).localizedDescription)
            }
            return
        }

        presentNamePrompt(temporaryURL: temporaryURL, directory: directory,
                          suffixFilename: defaultName)
    }

    private func finishCapture() {
        capturing = false
        refreshMenu()
    }

    private func renderedFilename(for engagement: String, at date: Date = Date()) -> String {
        let template = defaults.string(forKey: DefaultsKey.filenameTemplate)
            ?? "{engagement}_{date}_{time}"
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.timeZone = TimeZone(secondsFromGMT: 0)
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let datePart = dateFormatter.string(from: date)
        dateFormatter.dateFormat = "HHmmss'Z'"
        let timePart = dateFormatter.string(from: date)

        var name = template
            .replacingOccurrences(of: "{engagement}", with: engagement)
            .replacingOccurrences(of: "{date}", with: datePart)
            .replacingOccurrences(of: "{time}", with: timePart)
            .replacingOccurrences(of: "{timestamp}", with: "\(datePart)_\(timePart)")

        name = name.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        name = String(String.UnicodeScalarView(name.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0)
        }))
        if name.isEmpty { name = "screenshot_\(datePart)_\(timePart)" }
        if !name.lowercased().hasSuffix(".png") { name += ".png" }
        return name
    }

    private func presentNamePrompt(temporaryURL: URL, directory: URL,
                                   suffixFilename: String) {
        var enteredName = ""
        while true {
            let alert = NSAlert()
            alert.messageText = "Name Screenshot"
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
            field.placeholderString = "Name"
            field.stringValue = enteredName
            alert.accessoryView = field
            alert.addButton(withTitle: "Save")
            alert.addButton(withTitle: "Cancel")
            alert.window.initialFirstResponder = field
            NSApp.activate(ignoringOtherApps: true)

            guard alert.runModal() == .alertFirstButtonReturn else {
                try? files.removeItem(at: temporaryURL)
                finishCapture()
                return
            }

            enteredName = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if enteredName.lowercased().hasSuffix(".png") {
                enteredName.removeLast(4)
                enteredName = enteredName.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard isValidCaptureName(enteredName) else {
                showError("Enter a non-empty name of 150 characters or fewer without slashes, colons, or control characters.")
                continue
            }

            let suffix = suffixFilename.lowercased().hasSuffix(".png")
                ? String(suffixFilename.dropLast(4)) : suffixFilename
            let filename = "\(enteredName)_\(suffix).png"
            let destination = availableDestination(in: directory, filename: filename)
            do {
                try files.moveItem(at: temporaryURL, to: destination)
                finishCapture()
                if defaults.bool(forKey: DefaultsKey.openInPreview) {
                    openInPreview(destination)
                }
            } catch {
                finishCapture()
                showError("The screenshot could not be saved. It is preserved here:\n\(temporaryURL.path)\n\n\(error.localizedDescription)")
            }
            return
        }
    }

    private func isValidCaptureName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 150, name != ".", name != ".." else { return false }
        return name.unicodeScalars.allSatisfy {
            !CharacterSet.controlCharacters.contains($0) && $0 != "/" && $0 != ":"
        }
    }

    private func availableDestination(in directory: URL, filename: String) -> URL {
        let initial = directory.appendingPathComponent(filename, isDirectory: false)
        guard files.fileExists(atPath: initial.path) else { return initial }

        let stem = initial.deletingPathExtension().lastPathComponent
        for number in 2...9999 {
            let candidate = directory.appendingPathComponent("\(stem)-\(number).png",
                                                              isDirectory: false)
            if !files.fileExists(atPath: candidate.path) { return candidate }
        }
        return directory.appendingPathComponent("\(stem)-\(UUID().uuidString).png",
                                                 isDirectory: false)
    }

    private func openInPreview(_ file: URL) {
        let preview = URL(fileURLWithPath: "/System/Applications/Preview.app", isDirectory: true)
        guard files.fileExists(atPath: preview.path) else {
            NSWorkspace.shared.open(file)
            return
        }
        NSWorkspace.shared.open([file], withApplicationAt: preview,
                                configuration: NSWorkspace.OpenConfiguration())
    }

    @objc private func setEngagement() {
        let alert = NSAlert()
        alert.messageText = "Set Engagement"
        alert.informativeText = "This name is included in default filenames and selects its evidence folder."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.stringValue = currentEngagement()
        field.placeholderString = "Client or engagement name"
        alert.accessoryView = field
        alert.addButton(withTitle: "Set")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let engagement = normalizedEngagement(field.stringValue)
        guard !engagement.isEmpty, engagement == field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) else {
            showError("Use a non-empty engagement name without slashes, colons, or control characters.")
            return
        }
        guard engagement.count <= 100 else {
            showError("Keep the engagement name to 100 characters or fewer.")
            return
        }

        do {
            try (engagement + "\n").write(to: engagementFile, atomically: true, encoding: .utf8)
            _ = ensureDirectory(evidenceDirectory(for: engagement))
            refreshMenu()
        } catch {
            showError("Could not update \(engagementFile.path):\n\(error.localizedDescription)")
        }
    }

    @objc private func chooseFolder() {
        let engagement = currentEngagement()
        let panel = NSOpenPanel()
        panel.title = "Choose Evidence Folder for \(engagement)"
        panel.prompt = "Choose"
        panel.message = "New captures for this engagement will default to this folder."
        panel.directoryURL = evidenceDirectory(for: engagement)
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        NSApp.activate(ignoringOtherApps: true)

        guard panel.runModal() == .OK, let folder = panel.url else { return }
        var paths = defaults.dictionary(forKey: DefaultsKey.evidenceFolders) as? [String: String] ?? [:]
        paths[engagement] = folder.standardizedFileURL.path
        defaults.set(paths, forKey: DefaultsKey.evidenceFolders)
        refreshMenu()
    }

    @objc private func openFolder() {
        let directory = evidenceDirectory(for: currentEngagement())
        guard ensureDirectory(directory) else { return }
        NSWorkspace.shared.open(directory)
    }

    @objc private func showSettings() {
        let alert = NSAlert()
        alert.messageText = "Snap Settings"
        alert.informativeText = "Customize the suffix appended after the name you enter."

        let label = NSTextField(labelWithString: "Filename suffix template:")
        let field = NSTextField(string: defaults.string(forKey: DefaultsKey.filenameTemplate)
                                ?? "{engagement}_{date}_{time}")
        field.placeholderString = "{engagement}_{date}_{time}"
        let help = NSTextField(wrappingLabelWithString:
            "Saved as Name_Suffix.png. Tokens: {engagement}, {date}, {time}, {timestamp}. Date and 24-hour time use UTC; Z marks UTC.")
        help.textColor = .secondaryLabelColor
        let previewCheckbox = NSButton(checkboxWithTitle: "Open saved screenshots in Preview",
                                       target: nil, action: nil)
        previewCheckbox.state = defaults.bool(forKey: DefaultsKey.openInPreview) ? .on : .off
        let loginCheckbox = NSButton(checkboxWithTitle: "Launch Snap at login",
                                     target: nil, action: nil)
        loginCheckbox.state = SMAppService.mainApp.status == .enabled ? .on : .off

        let stack = NSStackView(views: [label, field, help, previewCheckbox, loginCheckbox])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setFrameSize(NSSize(width: 420, height: 120))
        field.widthAnchor.constraint(equalToConstant: 420).isActive = true
        help.widthAnchor.constraint(equalToConstant: 420).isActive = true
        alert.accessoryView = stack
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let template = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !template.isEmpty else {
            showError("The filename template cannot be empty.")
            return
        }
        defaults.set(template, forKey: DefaultsKey.filenameTemplate)
        defaults.set(previewCheckbox.state == .on, forKey: DefaultsKey.openInPreview)
        updateLoginItem(enabled: loginCheckbox.state == .on)
    }

    private func updateLoginItem(enabled: Bool) {
        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
            } else if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            showError("Could not update the login item:\n\(error.localizedDescription)\n\nInstall Snap in Applications and try again.")
        }
    }

    private func showPermissionAlert() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Screen Recording Permission Required"
        alert.informativeText = "Allow Snap in Privacy & Security → Screen & System Audio Recording, then quit and reopen Snap."
        alert.addButton(withTitle: "Open Settings")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { openPrivacySettings() }
    }

    @objc private func openPrivacySettings() {
        guard let url = URL(string:
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") else { return }
        NSWorkspace.shared.open(url)
    }

    private func removeTemporaryCaptures(olderThan seconds: TimeInterval) {
        let temp = files.temporaryDirectory
        guard let urls = try? files.contentsOfDirectory(at: temp,
            includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) else { return }
        let cutoff = Date().addingTimeInterval(-seconds)
        for url in urls where url.lastPathComponent.hasPrefix("snap-capture-") && url.pathExtension == "png" {
            let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if modified == nil || modified! <= cutoff { try? files.removeItem(at: url) }
        }
    }

    private func showError(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Snap"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

private let snapHotKeyHandler: EventHandlerUPP = { _, event, userData in
    guard let event, let userData else { return OSStatus(eventNotHandledErr) }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr, hotKeyID.signature == 0x534E4150, hotKeyID.id == 1 else {
        return OSStatus(eventNotHandledErr)
    }

    let delegate = Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            delegate.handleGlobalHotKey()
        }
    }
    return noErr
}

@main
enum SnapApplication {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
