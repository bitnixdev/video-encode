import AppKit
import SwiftUI
import UniformTypeIdentifiers

// Use SwiftUI's property wrapper rather than the newer @State macro, whose
// compiler plugin isn't distributed with the Nix Swift toolchain.
typealias ViewState<Value> = SwiftUI.State<Value>

// The app has no Edit menu to dispatch the standard text shortcuts.
final class EditorPanel: NSPanel {
    convenience init(title: String, resizable: Bool = false) {
        var style: NSWindow.StyleMask = [.titled, .closable]
        if resizable { style.insert(.resizable) }
        self.init(contentRect: .zero, styleMask: style, backing: .buffered, defer: false)
        self.title = title
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers == .command, let key = event.charactersIgnoringModifiers {
            if key == "w" { performClose(nil); return true }
            let actions = ["x": "cut:", "c": "copy:", "v": "paste:", "a": "selectAll:", "z": "undo:"]
            if let action = actions[key], tryToPerformOnResponder(action) { return true }
        } else if modifiers == [.shift, .command], event.charactersIgnoringModifiers?.lowercased() == "z",
                  tryToPerformOnResponder("redo:") { return true }
        return super.performKeyEquivalent(with: event)
    }

    private func tryToPerformOnResponder(_ selector: String) -> Bool {
        NSApp.sendAction(Selector(selector), to: nil, from: self)
    }

    var onClose: (() -> Void)?

    override func close() {
        onClose?()
        if NSApp.modalWindow === self { NSApp.abortModal() }
        super.close()
    }
}

struct AudioEditor: View {
    enum Selection {
        case create(URL, AudioCard, AudioExportProfile)
        case saved(URL)
    }
    @ObservedObject var preview: AudioPreview
    let finish: (Selection?) -> Void
    @AppStorage("audioExportProfile") private var profile = AudioExportProfile.standard
    @ViewState private var input: URL?
    @ViewState private var card: AudioCard
    @ViewState private var error: String?

    init(input: URL?, preview: AudioPreview, finish: @escaping (Selection?) -> Void) {
        self.preview = preview
        self.finish = finish
        _input = State(initialValue: input)
        _card = State(initialValue: AudioCard(title: input?.deletingPathExtension().lastPathComponent ?? ""))
    }

    static func run(input: URL?, destination: URL) -> Selection? {
        let preview = AudioPreview(destination: destination)
        defer { preview.stop() }
        let panel = EditorPanel(title: "Audio to Video")
        var result: Selection?
        panel.contentViewController = NSHostingController(rootView: AudioEditor(input: input, preview: preview) { selection in
            result = selection
            NSApp.stopModal()
        })
        panel.center()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        NSApp.runModal(for: panel)
        panel.close()
        return result
    }

    private func setInput(_ url: URL) {
        // Preserve an edited title, but update one that followed the old filename.
        if input == nil && card.title.isEmpty || card.title == input?.deletingPathExtension().lastPathComponent {
            card.title = url.deletingPathExtension().lastPathComponent
        }
        input = url
    }

    private func fileRow(_ name: String, url: URL?, image: Bool, set: @escaping (URL) -> Void,
                         remove: (() -> Void)? = nil) -> some View {
        GridRow {
            Text(name)
            FileSlot(name: name, url: url, isImage: image, select: { url in error = nil; set(url) },
                     report: { error = $0 }, remove: remove)
        }
    }

    private var matchesEditor: Bool { preview.matches(input, card, profile) }
    private var canSavePreview: Bool {
        if case .ready = preview.state { return matchesEditor }
        return false
    }

    var body: some View {
        let width = min(1000, (NSScreen.main?.visibleFrame.width ?? 1032) - 32)
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 20) {
                PreviewView(preview: preview, matchesEditor: matchesEditor, canRender: input != nil) {
                    if let input { preview.start(input: input, card: card, profile: profile) }
                }.frame(width: width * 0.47)
                Divider()
                editorFields
            }
            if let error { Text(error).foregroundStyle(.red).font(.callout) }
            Divider()
            HStack {
                Text("720p · \(profile.frameRate) fps · ~/Screenshots").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { finish(nil) }.keyboardShortcut(.cancelAction)
                Button(canSavePreview ? "Save Video" : "Create Video") {
                    if canSavePreview {
                        do { finish(.saved(try preview.save())) } catch { self.error = error.localizedDescription }
                    } else if let input { finish(.create(input, card, profile)) }
                }
                .keyboardShortcut(.return, modifiers: .command).buttonStyle(.borderedProminent)
                .disabled(input == nil || preview.isRendering)
            }
        }.padding(22).frame(width: width).fixedSize(horizontal: false, vertical: true)
    }

    private var editorFields: some View {
        VStack(alignment: .leading, spacing: 16) {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                fileRow("Audio", url: input, image: false, set: setInput)
                GridRow {
                    Text("Title")
                    TextField("Optional title", text: $card.title).accessibilityLabel("Title")
                }
                GridRow {
                    Text("Subtitle")
                    TextField("Artist, show, or date", text: $card.subtitle).accessibilityLabel("Subtitle")
                }
                fileRow("Background", url: card.background, image: true, set: { card.background = $0 }, remove: { card.background = nil })
                fileRow(card.background == nil ? "Cover art" : "Profile photo", url: card.artwork, image: true,
                        set: { card.artwork = $0 }, remove: { card.artwork = nil })
                GridRow {
                    Text("In the video")
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("Show playback bar", isOn: $card.playbackBar)
                        Toggle("Burn in spoken captions", isOn: $card.spokenCaptions)
                        if card.spokenCaptions {
                            CaptionWindowSlider(window: $card.captionWindow)
                        }
                        Text("Speech is transcribed on this Mac.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Divider()
            Picker("Export profile", selection: $profile) {
                ForEach(AudioExportProfile.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
        }
    }
}

struct CaptionWindowSlider: View {
    @Binding var window: CaptionWindow

    var body: some View {
        let stops = CaptionWindow.allCases
        let position = Binding<Double>(
            get: { Double(stops.firstIndex(of: window)!) },
            set: { window = stops[Int($0.rounded())] }
        )
        let value = window.label
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Speech per caption")
                Spacer()
                Text(value).monospacedDigit().foregroundStyle(.secondary)
            }.accessibilityHidden(true)
            Slider(value: position, in: 0...Double(stops.count - 1), step: 1) {
                Text("Speech per caption")
            }
            .labelsHidden()
            .accessibilityValue(Text(value))
            .help("Show whole words spanning up to this much speech at once. Longer captions wrap.")
        }
    }
}

private struct FileSlot: View {
    let name: String
    let url: URL?
    let isImage: Bool
    let select: (URL) -> Void
    let report: (String) -> Void
    let remove: (() -> Void)?
    @ViewState private var targeted = false

    private func accept(_ url: URL) {
        guard url.isFileURL, let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentTypeKey]),
              values.isRegularFile == true,
              !isImage || values.contentType?.conforms(to: .image) == true else {
            report("Choose a local \(isImage ? "image" : "audio file") for \(name.lowercased())."); return
        }
        select(url)
    }

    var body: some View {
        HStack {
            Button {
                let panel = NSOpenPanel()
                panel.title = "Choose \(name.lowercased())"
                if isImage { panel.allowedContentTypes = [.image] }
                panel.canChooseDirectories = false
                if panel.runModal() == .OK, let url = panel.url { accept(url) }
            } label: {
                Label(url?.lastPathComponent ?? "Drop or choose \(isImage ? "an image" : "audio")…",
                      systemImage: isImage ? "photo" : "waveform")
                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
            }
            .keyboardShortcut(isImage ? nil : KeyboardShortcut("o", modifiers: .command))
            .accessibilityLabel("Choose \(name.lowercased())").help(url?.path ?? "Choose or drop a file")
            if url != nil, let remove { Button("Remove", action: remove).buttonStyle(.link) }
        }
        .padding(4).overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(targeted ? Color.accentColor : .clear, lineWidth: 2))
        .onDrop(of: [UTType.fileURL], isTargeted: $targeted) { providers in
            guard providers.count == 1, let provider = providers.first else { report("Drop one file at a time."); return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                RunLoop.main.perform(inModes: [.modalPanel, .default]) {
                    if let url { accept(url) } else { report("Could not read that file. Click the row to choose it instead.") }
                }
            }
            return true
        }
    }
}
