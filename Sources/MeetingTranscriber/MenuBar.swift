import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

@main
@MainActor
final class MenuBar: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private let workspace = Workspace()
    private let menu = NSMenu()
    private let noticePanel: NSPanel = {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        // A status-item popover takes over the button until it closes. This panel leaves clicks to the menu.
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        return panel
    }()
    private var statusItem: NSStatusItem?
    private var setupWindow: NSWindow?
    private var reviewWindow: NSWindow?
    private var captionsWindow: NSWindow?
    private var dismissNotice: Task<Void, Never>?
    private var subscriptions = Set<AnyCancellable>()

    static func main() {
        let application = NSApplication.shared
        let delegate = MenuBar()
        application.setActivationPolicy(.accessory)
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu
        statusItem = item

        workspace.$recordingSince.map { $0 != nil }.removeDuplicates().sink { [weak self] recording in
            self?.updateIcon(recording: recording)
            if !recording { self?.captionsWindow?.close() }
        }.store(in: &subscriptions)
        workspace.notices.sink { [weak self] message in
            self?.showNotice(message)
        }.store(in: &subscriptions)
        workspace.reviewReady.sink { [weak self] id in
            // Present after transcription has cleared its busy state.
            Task { @MainActor in
                guard let self, self.workspace.draft?.id == id else { return }
                self.presentReview(automatically: true)
            }
        }.store(in: &subscriptions)
        workspace.$problem.compactMap { $0 }.sink { [weak self] message in
            guard let self, reviewWindow?.isKeyWindow != true || workspace.draft?.ready != true else { return }
            showNotice(message, isError: true)
        }.store(in: &subscriptions)
    }

    private func updateIcon(recording: Bool) {
        let label = recording ? "Meeting Transcriber, recording" : "Meeting Transcriber"
        let image = NSImage(systemSymbolName: recording ? "record.circle.fill" : "waveform",
                            accessibilityDescription: label)
        image?.isTemplate = true
        statusItem?.button?.image = image
        statusItem?.button?.contentTintColor = recording ? .systemRed : nil
        statusItem?.button?.setAccessibilityLabel(label)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if let since = workspace.recordingSince {
            addItem("Recording since \(since.formatted(date: .omitted, time: .shortened))")
            addItem("Stop and Transcribe", #selector(stopRecording))
            if workspace.preferences.enableLiveCaptions {
                addItem("Show Live Captions…", #selector(showLiveCaptions))
            }
        } else if let activity = workspace.activity {
            addItem(activity)
        } else {
            if let draft = workspace.draft, draft.ready {
                addItem(draft.savedNote == nil ? "Review Meeting…" : "Finish Cleanup…", #selector(showReview))
            } else if let draft = workspace.draft, !draft.tracks.isEmpty {
                addItem("Transcribe Saved Audio", #selector(transcribe))
            } else if !workspace.hasDraft {
                if workspace.configured {
                    addItem("Start Recording", #selector(startRecording))
                    addItem("Import Audio…", #selector(importAudio))
                } else {
                    addItem("Set Up Transcription…", #selector(showSetup))
                }
            }
            if workspace.hasDraft {
                addItem("Delete Draft…", #selector(confirmDiscard))
            }
        }

        menu.addItem(.separator())
        addItem("Review Existing Note…", #selector(reviewExistingNote),
                enabled: !workspace.hasDraft && !workspace.busy && workspace.recordingSince == nil)
        addItem("Open Last Note", #selector(openLastNote),
                enabled: workspace.savedNote != nil || workspace.preferences.vault != nil)
        if workspace.savedNote != nil {
            addItem("Show Saved Note in Finder", #selector(showSavedNote))
        }
        addItem("Open Notes Folder in Finder", #selector(openNotesFolder),
                enabled: workspace.preferences.vault != nil)

        menu.addItem(.separator())
        if workspace.problem != nil {
            addItem("Show Last Error…", #selector(showLastError))
        }
        let idle = !workspace.busy && workspace.recordingSince == nil
        addItem("Setup…", #selector(showSetup), enabled: idle)

        menu.addItem(.separator())
        addItem("Quit Meeting Transcriber", #selector(quit), key: "q", enabled: idle)
    }

    func menuWillOpen(_ menu: NSMenu) {
        dismissNotice?.cancel()
        noticePanel.orderOut(nil)
    }

    private func addItem(_ title: String, _ action: Selector? = nil, key: String = "", enabled: Bool = true) {
        let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
        item.target = self
        item.isEnabled = action != nil && enabled
    }

    private func showNotice(_ message: String, isError: Bool = false) {
        dismissNotice?.cancel()
        dismissNotice = Task {
            // Let menu actions and window dismissals finish before showing the notice.
            guard !Task.isCancelled,
                  let button = statusItem?.button,
                  let buttonWindow = button.window, buttonWindow.isVisible,
                  let screen = buttonWindow.screen else { return }
            let anchor = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
            let width: CGFloat = 272
            let left = max(screen.visibleFrame.minX + 8,
                           min(anchor.midX - width / 2, screen.visibleFrame.maxX - width - 8))
            let pointer = min(max(anchor.midX - left, 16), width - 16)
            let background = Color(nsColor: .windowBackgroundColor)
            let content = HStack(alignment: .firstTextBaseline, spacing: 9) {
                Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(isError ? Color.orange : Color.green)
                    .accessibilityHidden(true)
                Text(verbatim: message)
                    .lineLimit(isError ? 4 : nil)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(width: width, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .background(background, in: RoundedRectangle(cornerRadius: 16))
            .padding(.top, 8)
            .background(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(background)
                    .frame(width: 12, height: 12)
                    .rotationEffect(.degrees(45))
                    .offset(x: pointer - 6, y: 3)
            }
            let host = NSHostingController(rootView: content)
            let height = host.view.fittingSize.height
            let top = min(anchor.minY, screen.visibleFrame.maxY)
            noticePanel.contentViewController = host
            noticePanel.setFrame(NSRect(x: left, y: top - height, width: width, height: height), display: true)
            noticePanel.orderFrontRegardless()
            NSAccessibility.post(element: button, notification: .announcementRequested, userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ])
            try? await Task.sleep(for: .seconds(isError ? 8 : 4))
            if !Task.isCancelled { noticePanel.orderOut(nil) }
        }
    }

    @objc private func startRecording() {
        Task {
            await workspace.start()
            if workspace.recordingSince != nil, workspace.preferences.enableLiveCaptions {
                showLiveCaptions()
            }
        }
    }

    @objc private func stopRecording() { Task { await workspace.stop() } }
    @objc private func transcribe() { Task { await workspace.transcribe() } }
    @objc private func importAudio() { Task { await workspace.importAudio() } }

    @objc private func showSetup() {
        guard !workspace.busy, workspace.recordingSince == nil else { return }
        if setupWindow == nil {
            setupWindow = makeWindow("Meeting Transcriber Setup", size: NSSize(width: 615, height: 610),
                                     view: SetupView(workspace: workspace, dismiss: { [weak self] in
                                         self?.setupWindow?.close()
                                     }))
        }
        NSApp.activate()
        setupWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func showReview() { presentReview(automatically: false) }

    @objc private func reviewExistingNote() {
        let panel = NSOpenPanel()
        panel.title = "Review Existing Meeting Note"
        panel.prompt = "Review"
        panel.allowedContentTypes = [.init(filenameExtension: "md") ?? .plainText]
        panel.directoryURL = workspace.preferences.vault
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try workspace.reviewNote(at: url)
            showReview()
        } catch { showNotice(error.localizedDescription, isError: true) }
    }

    private func presentReview(automatically: Bool) {
        guard workspace.draft?.ready == true else { return }
        if reviewWindow == nil {
            reviewWindow = makeWindow("Review Meeting", size: NSSize(width: 680, height: 760),
                                      view: ReviewView(
                                        workspace: workspace,
                                        dismiss: { [weak self] in self?.reviewWindow?.close() },
                                        deleteDraft: { [weak self] in self?.confirmDiscard() }
                                      ))
        }
        guard let window = reviewWindow else { return }
        if automatically && !NSApp.isActive {
            // macOS may decline an activation request from a background menu bar app.
            window.level = .floating
            window.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary]
        } else {
            restoreReviewWindow(window)
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.orderFrontRegardless()
        NSApp.activate()
        if !automatically || NSApp.isActive { window.makeKeyAndOrderFront(nil) }
    }

    private func restoreReviewWindow(_ window: NSWindow) {
        window.level = .normal
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    }

    @objc private func showLiveCaptions() {
        guard workspace.recordingSince != nil, workspace.preferences.enableLiveCaptions else { return }
        if captionsWindow == nil {
            let dualInput = workspace.liveCaptions.channels.count > 1
            let window = makeWindow("Live Captions", size: NSSize(width: 560, height: dualInput ? 440 : 280),
                                    view: LiveCaptionsView(captions: workspace.liveCaptions))
            window.contentMinSize = NSSize(width: 360, height: dualInput ? 320 : 220)
            captionsWindow = window
        }
        NSApp.activate()
        captionsWindow?.makeKeyAndOrderFront(nil)
    }

    private func makeWindow<Content: View>(_ title: String, size: NSSize, view: Content) -> NSWindow {
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setContentSize(size)
        window.center()
        window.setFrameUsingName(title)
        window.setFrameAutosaveName(title)
        return window
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === setupWindow {
            workspace.cancelChatSignIn()
            setupWindow = nil
        } else if window === reviewWindow {
            workspace.stopPlayback()
            reviewWindow = nil
        } else if window === captionsWindow {
            captionsWindow = nil
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === reviewWindow else { return }
        restoreReviewWindow(window)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard let window = reviewWindow, window.level == .floating, window.isVisible,
              !window.isMiniaturized else { return }
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func showSavedNote() {
        if let note = workspace.savedNote { NSWorkspace.shared.activateFileViewerSelecting([note]) }
    }

    @objc private func openLastNote() {
        do {
            guard let note = try workspace.lastNoteToOpen() else {
                showNotice("No saved meeting notes were found in the notes folder.", isError: true)
                return
            }
            guard try note.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                  NSWorkspace.shared.open(note) else {
                throw MeetingError.message("The file is unavailable or no app can open it.")
            }
        } catch {
            showNotice("Couldn’t open the last note. \(error.localizedDescription)", isError: true)
        }
    }

    @objc private func openNotesFolder() {
        guard let folder = workspace.preferences.vault else { return }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path(percentEncoded: false), isDirectory: &isDirectory),
              isDirectory.boolValue, NSWorkspace.shared.open(folder) else {
            showNotice("Couldn’t open the notes folder. Check that it’s available or choose it again in Setup.", isError: true)
            return
        }
    }

    @objc private func showLastError() {
        guard let message = workspace.problem else { return }
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Meeting Transcriber"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    @objc private func confirmDiscard() {
        guard workspace.hasDraft, !workspace.busy, workspace.recordingSince == nil else { return }
        let draftID = workspace.draft?.id
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Delete this local draft?"
        alert.informativeText = "This deletes its temporary audio and review data. Any Obsidian note already saved stays in your vault."
        alert.addButton(withTitle: "Keep Draft")
        alert.addButton(withTitle: "Delete Draft")
        alert.buttons.last?.hasDestructiveAction = true

        let confirm: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .alertSecondButtonReturn, workspace.draft?.id == draftID,
                  workspace.hasDraft else { return }
            workspace.discard()
            if !workspace.hasDraft { reviewWindow?.close() }
        }
        if let reviewWindow, reviewWindow.isVisible {
            guard reviewWindow.attachedSheet == nil else { return }
            alert.beginSheetModal(for: reviewWindow, completionHandler: confirm)
        } else {
            confirm(alert.runModal())
        }
    }

    @objc private func quit() {
        guard !workspace.busy, workspace.recordingSince == nil else { return }
        NSApp.terminate(nil)
    }

    private func installMainMenu() {
        // AppKit uses the main menu to route standard shortcuts to the hosted editors.
        let main = NSMenu()
        let app = NSMenu()
        let quit = app.addItem(withTitle: "Quit Meeting Transcriber", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: NSSelectorFromString("undo:"), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: NSSelectorFromString("redo:"), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        for submenu in [app, edit, window] {
            let item = NSMenuItem()
            main.addItem(item)
            item.submenu = submenu
        }
        NSApp.mainMenu = main
    }
}
