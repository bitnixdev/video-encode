import AppKit
import SwiftUI

if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "--validate-profiles" {
    guard CommandLine.arguments.count == 3 else {
        fputs("Usage: video-encode --validate-profiles FILE\n", stderr)
        exit(2)
    }
    do {
        let profiles = try ProfileStore.decode(Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2])))
        print("Valid profiles: \(profiles.map(\.id).joined(separator: ", "))")
    } catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
    exit(0)
}

// Headless entry point also exercises the same engine used by the UI.
if CommandLine.arguments.count > 1, CommandLine.arguments[1] == "--encode" {
    let args = CommandLine.arguments
    guard args.count >= 5 else {
        fputs("Usage: video-encode --encode PROFILE OUTPUT_DIRECTORY VIDEO...\n", stderr)
        exit(2)
    }
    do {
        let store = try ProfileStore()
        if let warning = store.warning { fputs("\(warning)\n", stderr) }
        guard let profile = store.profiles.first(where: { $0.id == args[2] }) else {
            throw EncodeError.message("Unknown profile: \(args[2]). Available: \(store.profiles.map(\.id).joined(separator: ", ")).")
        }
        let encoder = Encoder()
        for file in args.dropFirst(4) {
            let result = try encoder.encode(URL(fileURLWithPath: file), profile: profile,
                                            destination: URL(fileURLWithPath: args[3])) { _, _ in }
            print(result.path)
        }
    } catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
    exit(0)
}

struct PresetTarget: View {
    let title: String
    let detail: String
    let symbol: String
    let enabled: Bool
    let choose: () -> Void
    let receive: ([URL]) -> Void
    @ViewState private var targeted = false
    @ViewState private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10)
        Button(action: choose) {
            HStack(spacing: 12) {
                Image(systemName: targeted ? "arrow.down.circle.fill" : symbol)
                    .font(.system(size: 23)).frame(width: 32)
                    .foregroundStyle(targeted ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline).lineLimit(2)
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 88, alignment: .leading)
            .background(targeted ? Color.accentColor.opacity(0.15) : hovered ? Color.primary.opacity(0.05) : Color.clear, in: shape)
            .overlay(shape.strokeBorder(targeted ? Color.accentColor : Color.secondary.opacity(0.55),
                                        style: StrokeStyle(lineWidth: targeted ? 2 : 1, dash: targeted ? [] : [5, 4])))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { hovered = $0 && enabled }
        .accessibilityLabel("\(title), \(detail)")
        .dropDestination(for: URL.self) { urls, _ in
            guard enabled, !urls.isEmpty else { return false }
            receive(urls)
            return true
        } isTargeted: { targeted = $0 && enabled }
    }
}

struct EncodeView: View {
    @ObservedObject var model: EncodeModel

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 330), spacing: 12)], spacing: 12) {
                    ForEach(model.profiles) { profile in
                        PresetTarget(title: profile.title, detail: profile.detail, symbol: profile.symbol,
                                     enabled: !model.cancelling, choose: { model.choose(profile) },
                                     receive: { model.start($0, profile: profile) })
                    }
                    Button { model.editClip?() } label: {
                        Label("Clip HLS Recording…", systemImage: "scissors")
                            .frame(maxWidth: .infinity, minHeight: 52)
                    }.disabled(model.cancelling)
                    PresetTarget(title: "Audio to Video", detail: "One audio file with optional artwork and titles",
                                 symbol: "waveform", enabled: !model.busy,
                                 choose: { model.editAudio?(nil) }, receive: model.prepareAudio)
                }.padding(16)
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                if let warning = model.profileWarning {
                    Text(warning).font(.callout).lineLimit(2).help(warning)
                }
                if model.error != nil || !model.failures.isEmpty {
                    ScrollView {
                        Text(([model.error].compactMap { $0 } + model.failures).joined(separator: "\n"))
                            .foregroundStyle(.red).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 60)
                }
                if model.busy {
                    HStack {
                        Text(model.fileName).lineLimit(1).truncationMode(.middle).help(model.fileName)
                        Spacer()
                        if !model.pending.isEmpty {
                            Menu("\(model.pending.count) waiting") {
                                ForEach(model.pending) { job in
                                    Text("\(job.title) · \(job.input.lastPathComponent)")
                                }
                            }.fixedSize()
                        }
                        Button("Cancel All") { model.cancel() }.disabled(model.cancelling)
                    }
                    ProgressView(value: model.fraction)
                }
                HStack {
                    if model.busy {
                        Text(model.cancelling ? "Cancelling…" : "\(model.phase) · \(EncodingProgress.percent(model.fraction))%")
                            .lineLimit(1)
                    } else if model.outputs.isEmpty {
                        Text("Drop files on a preset or click to choose.")
                    }
                    Spacer()
                    if !model.outputs.isEmpty {
                        Button("Reveal \(model.outputs.count) saved") { model.reveal() }
                    } else if !model.busy {
                        Button("~/Screenshots") { NSWorkspace.shared.open(model.destination) }
                            .buttonStyle(.link)
                    }
                    Menu {
                        Button("Open Screenshots") { NSWorkspace.shared.open(model.destination) }
                        Divider()
                        Button("Reload Profiles") { model.reloadProfiles() }
                        Button("Reveal Profiles JSON") { model.showProfileConfiguration() }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).fixedSize()
                    .accessibilityLabel("Video Encode options")
                }.font(.callout)
            }.padding(.horizontal, 16).padding(.vertical, 10)
        }.frame(minWidth: 400, minHeight: 340)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = EncodeModel()
    private var window: NSWindow!
    private var quitting = false
    private var clipPanel: EditorPanel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        let menu = NSMenu()
        let appMenu = NSMenu()
        menu.addItem(withTitle: "Video Encode", action: nil, keyEquivalent: "").submenu = appMenu
        appMenu.addItem(withTitle: "Hide Video Encode", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit Video Encode", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let windowMenu = NSMenu(title: "Window")
        menu.addItem(withTitle: "Window", action: nil, keyEquivalent: "").submenu = windowMenu
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        NSApp.mainMenu = menu
        NSApp.windowsMenu = windowMenu

        window = NSWindow(contentViewController: NSHostingController(rootView: EncodeView(model: model)))
        window.title = "Video Encode"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 760, height: 510))
        window.center()
        window.setFrameAutosaveName("Video Encode")
        showWindow()
        var launchStream = StreamSource(CommandLine.arguments)
        model.editClip = { [weak self] in
            guard let self else { return }
            if let panel = self.clipPanel, panel.isVisible {
                panel.makeKeyAndOrderFront(nil)
                return
            }
            self.model.reloadProfiles()
            let panel = EditorPanel(title: "Clip HLS Recording", resizable: true)
            let stream = launchStream
            launchStream = nil
            panel.contentViewController = NSHostingController(rootView: ClipEditor(model: self.model, stream: stream) { [weak panel] in
                panel?.close()
            })
            panel.setContentSize(NSSize(width: 900, height: 680))
            panel.center()
            panel.onClose = { [weak self, weak panel] in
                panel?.contentViewController = nil
                self?.clipPanel = nil
            }
            self.clipPanel = panel
            panel.makeKeyAndOrderFront(nil)
        }
        if launchStream != nil { model.editClip?() }
        model.editAudio = { [weak self] input in
            // Let the initiating click/drop finish before entering AppKit's modal loop.
            RunLoop.main.perform(inModes: [.default]) {
                guard let self, !self.model.busy, NSApp.modalWindow == nil else { return }
                switch AudioEditor.run(input: input, destination: self.model.destination) {
                case .create(let url, let card, let profile):
                    self.model.exportAudio(url, card: card, profile: profile)
                case .saved(let url):
                    self.model.savedPreview(url)
                case nil: return
                }
            }
        }
        model.didFinish = { [weak self] in
            guard let self else { return }
            if self.quitting { NSApp.reply(toApplicationShouldTerminate: true) }
        }
    }

    private func showWindow() {
        if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
            var frame = window.frame
            frame.size.width = min(frame.width, visible.width)
            frame.size.height = min(frame.height, visible.height)
            frame.origin.x = max(visible.minX, min(frame.minX, visible.maxX - frame.width))
            frame.origin.y = max(visible.minY, min(frame.minY, visible.maxY - frame.height))
            window.setFrame(frame, display: false)
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if NSApp.modalWindow == nil { showWindow() }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.busy else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Cancel encoding and quit?"
        alert.informativeText = "Completed copies will be kept. The unfinished copy and queued jobs will be discarded."
        alert.addButton(withTitle: "Keep Encoding")
        alert.addButton(withTitle: "Cancel and Quit")
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        guard model.busy else { return .terminateNow }
        quitting = true
        model.cancel()
        return .terminateLater
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
