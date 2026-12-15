import AVKit
import Combine
import SwiftUI

private struct ClipPlayer: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.player = player
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {}
}

private func clock(_ seconds: Double) -> String {
    let ms = Int((seconds * 1000).rounded())
    return String(format: "%02d:%02d:%02d.%03d", ms / 3600000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000)
}

@MainActor
private final class ClipSession: ObservableObject {
    let player = AVPlayer()
    @Published var variants = [HLSVariant]()
    @Published var selected: HLSVariant?
    @Published var video: HLSVideo?
    @Published var loading = false
    @Published var error: String?
    @Published var cursor = 0.0
    @Published var start = 0.0
    @Published var end = 0.0
    @Published var dragging = false
    @Published var playing = false
    private var seekGeneration = 0
    private var seeking = false
    private var pendingSeek = false
    private var loadGeneration = 0
    private var loadTask: Task<Void, Never>?

    func stop() {
        loadGeneration += 1
        loadTask?.cancel()
        player.pause()
        player.replaceCurrentItem(with: nil)
        video = nil
        loading = false
        seekGeneration += 1
        pendingSeek = false
        seeking = false
        playing = false
        dragging = false
        error = nil
    }

    func load(_ address: String, variant: HLSVariant? = nil) {
        stop()
        if variant == nil { variants = [] }
        selected = variant
        loading = true
        let generation = loadGeneration
        loadTask = Task {
            @MainActor func checkCurrent() throws {
                guard generation == loadGeneration else { throw CancellationError() }
                try Task.checkCancellation()
            }
            defer { if generation == loadGeneration { loading = false } }
            do {
                let url = try variant?.url ?? HLS.source(address.trimmingCharacters(in: .whitespacesAndNewlines))
                var source = url
                if variant == nil, let request = try VODResolver.request(for: url) {
                    let choices = try await VODResolver.resolve(request)
                    try checkCurrent()
                    guard let first = choices.first else { return }
                    variants = choices
                    selected = first
                    source = first.url
                }
                var playlist = try await HLS.lines(source)
                try checkCurrent()
                // A resolver format may itself point to a master playlist.
                let choices = try HLS.variants(playlist.lines, base: playlist.base)
                if let first = choices.first, first.bandwidth > 0 {
                    variants = choices
                    selected = first
                    playlist = try await HLS.lines(first.url)
                    try checkCurrent()
                } else if selected == nil {
                    variants = choices
                    selected = choices.first
                }
                let recording = try HLS.media(playlist.lines, base: playlist.base)
                video = recording
                let item = AVPlayerItem(url: playlist.base)
                item.preferredForwardBufferDuration = 12
                player.replaceCurrentItem(with: item)
                if variant == nil {
                    start = 0
                    end = min(30, recording.duration)
                    cursor = 0
                } else {
                    start = min(start, recording.duration)
                    end = min(end, recording.duration)
                    seek(cursor)
                }
            } catch where generation == loadGeneration && !Task.isCancelled {
                self.error = (error as? EncodeError)?.localizedDescription ?? "Could not load the playlist. Check the URL or try a fresh link."
            } catch {}
        }
    }

    func seek(_ seconds: Double) {
        guard let video else { return }
        cursor = min(video.duration, max(0, seconds))
        seekGeneration += 1
        let generation = seekGeneration
        pendingSeek = player.currentItem?.status != .readyToPlay
        guard !pendingSeek else { return }
        seeking = true
        player.seek(to: CMTime(seconds: cursor, preferredTimescale: 60000),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                guard self?.seekGeneration == generation else { return }
                self?.seeking = false
            }
        }
    }

    func tick() {
        guard let video else { return }
        if player.currentItem?.status == .failed {
            error = "Preview unavailable. Try another quality or reload the URL."
        }
        playing = player.timeControlStatus != .paused
        if pendingSeek {
            if !dragging && player.currentItem?.status == .readyToPlay { seek(cursor) }
            return
        }
        let time = player.currentTime().seconds
        if !dragging && !seeking && time.isFinite { cursor = min(video.duration, max(0, time)) }
    }
}

struct ClipEditor: View {
    @ObservedObject var model: EncodeModel
    let close: () -> Void
    @StateObject private var session = ClipSession()
    @ViewState private var address = ""
    @ViewState private var profileID = ""
    @ViewState private var detail: ClosedRange<Double>?
    @ViewState private var jump = ""
    private let timer = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()

    private var profiles: [EncodeProfile] { model.profiles.filter { $0.fileExtension == "mp4" } }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                TextField("Twitch VOD, YouTube video or HTTPS playlist URL", text: $address)
                    .onChange(of: address) { _ in
                        session.stop()
                        session.variants = []
                        session.selected = nil
                    }
                    .onSubmit { session.load(address) }
                Button("Load") { session.load(address) }.disabled(address.isEmpty || session.loading)
                if let selected = session.selected {
                    Picker("Source", selection: Binding(get: { selected }, set: { session.load(address, variant: $0) })) {
                        ForEach(session.variants, id: \.self) { Text($0.label).tag($0) }
                    }.fixedSize()
                }
            }
            ZStack {
                Color.black
                ClipPlayer(player: session.player)
                if session.loading {
                    ProgressView("Loading playlist…").colorScheme(.dark)
                } else if session.video == nil {
                    Text("Paste a Twitch or YouTube recording link, or a direct .m3u8 URL.").foregroundStyle(.white)
                }
            }.frame(minHeight: 240)
            if let error = session.error { Text(error).foregroundStyle(.red) }
            if let video = session.video { controls(video) }
            Divider()
            HStack {
                Picker("Export", selection: $profileID) {
                    ForEach(profiles) { Text($0.title).tag($0.id) }
                }.frame(width: 230)
                Spacer()
                Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                Button(model.busy ? "Queue Clip" : "Export Clip") { export() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(session.video == nil || session.end <= session.start || model.cancelling || profiles.isEmpty)
            }
        }
        .padding(16).frame(minWidth: 760, minHeight: 560)
        .onAppear { profileID = profiles.first?.id ?? "" }
        .onReceive(timer) { _ in session.tick() }
        .onDisappear { session.stop() }
    }

    private func controls(_ video: HLSVideo) -> some View {
        let left = max(0, min(session.cursor - 30, video.duration - 60))
        let window = detail ?? left...min(video.duration, left + 60)
        return VStack(spacing: 8) {
            HStack {
                Button(session.playing ? "Pause" : "Play") {
                    if session.playing { session.player.pause() } else { session.player.play() }
                }.frame(width: 58)
                Button("−1 s") { session.seek(session.cursor - 1) }
                Button("+1 s") { session.seek(session.cursor + 1) }
                Text(clock(session.cursor) + " / " + clock(video.duration))
                Spacer()
                TextField("HH:MM:SS", text: $jump).frame(width: 116).onSubmit { go(video) }
                Button("Go") { go(video) }
            }
            scrubber("Recording", 0...video.duration)
            scrubber("Fine", window)
            HStack {
                Button("Set In") { session.start = session.cursor }.keyboardShortcut("i", modifiers: .command)
                Button(clock(session.start)) { session.seek(session.start) }.buttonStyle(.link)
                Button("Set Out") { session.end = session.cursor }.keyboardShortcut("o", modifiers: .command)
                Button(clock(session.end)) { session.seek(session.end) }.buttonStyle(.link)
                Spacer()
                Text(session.end > session.start ? "Clip  " + clock(session.end - session.start) : "Out must follow In")
            }
        }.monospacedDigit()
    }

    private func scrubber(_ name: String, _ range: ClosedRange<Double>) -> some View {
        HStack {
            Text(name).frame(width: 72, alignment: .leading)
            Text(clock(range.lowerBound))
            Slider(value: Binding(get: { min(range.upperBound, max(range.lowerBound, session.cursor)) },
                                  set: { session.cursor = $0 }),
                   in: range, onEditingChanged: { editing in
                session.dragging = editing
                if editing {
                    session.player.pause()
                    detail = name == "Fine" ? range : nil
                } else {
                    detail = nil
                    session.seek(session.cursor)
                }
            }).accessibilityLabel(name)
                .overlay(alignment: .bottomLeading) {
                    GeometryReader { proxy in
                        let scale = proxy.size.width / (range.upperBound - range.lowerBound)
                        let lo = max(range.lowerBound, session.start)
                        let hi = min(range.upperBound, session.end)
                        if hi > lo {
                            Capsule().fill(Color.accentColor)
                                .frame(width: max(2, (hi - lo) * scale), height: 3)
                                .offset(x: (lo - range.lowerBound) * scale)
                        }
                    }.frame(height: 3).allowsHitTesting(false)
                }
            Text(clock(range.upperBound))
        }.font(.callout).foregroundStyle(.secondary)
    }

    private func go(_ video: HLSVideo) {
        let parts = jump.split(separator: ":", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { Double($0) }
        let seconds = numbers.reduce(0) { $0 * 60 + $1 }
        guard parts.count == numbers.count, (1...3).contains(parts.count), seconds <= video.duration,
              numbers.allSatisfy({ $0 >= 0 }), numbers.dropFirst().allSatisfy({ $0 < 60 }) else {
            session.error = "Enter a time within the recording, such as 13:42:05.250."
            return
        }
        session.error = nil
        session.seek(seconds)
    }

    private func export() {
        guard let video = session.video, let profile = profiles.first(where: { $0.id == profileID }) else { return }
        do {
            let clip = try video.clip(from: session.start, to: session.end)
            let name = "Clip-" + clock(session.start).replacingOccurrences(of: ":", with: "-") + ".mp4"
            model.enqueue([URL(fileURLWithPath: name)], title: profile.title) { worker, _, destination, progress in
                try worker.encodeClip(clip, profile: profile, destination: destination, progress: progress)
            }
            close()
        } catch { session.error = error.localizedDescription }
    }
}
