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

func clock(_ seconds: Double) -> String {
    let ms = Int((seconds * 1000).rounded())
    return String(format: "%02d:%02d:%02d.%03d", ms / 3600000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000)
}

@MainActor
final class ClipSession: ObservableObject {
    let player = AVPlayer()
    @Published var address = ""
    @Published var profileID = ""
    @Published var zoom = 60.0
    @Published var jump = ""
    @Published var spokenCaptions = false
    @Published var captionWindow = CaptionWindow.halfSecond
    @Published var notice: String?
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
    @Published private(set) var looping = false
    private var stepTask: Task<Void, Never>?
    private var measuredFPS: Double?
    private let cache: NSCache<NSURL, NSData> = {
        let cache = NSCache<NSURL, NSData>()
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()
    private var seekGeneration = 0
    private var seeking = false
    private var pendingSeek = false
    private var loadGeneration = 0
    private var loadTask: Task<Void, Never>?

    func stop() {
        loadGeneration += 1
        loadTask?.cancel()
        loading = false
        resetPlayer()
    }

    private func resetPlayer() {
        stopLoop()
        stepTask?.cancel()
        measuredFPS = nil
        cache.removeAllObjects()
        player.pause()
        player.replaceCurrentItem(with: nil)
        video = nil
        seekGeneration += 1
        pendingSeek = false
        seeking = false
        playing = false
        dragging = false
        error = nil
    }

    func exportSettings(to board: NSPasteboard) {
        guard let selected, video != nil, !loading, start < end else { return }
        do {
            let settings = ClipSettings(version: 1, address: address.trimmingCharacters(in: .whitespacesAndNewlines),
                                        quality: selected.qualityKey, start: start, end: end, cursor: cursor,
                                        zoom: zoom, jump: jump, profileID: profileID,
                                        spokenCaptions: spokenCaptions, captionWindow: captionWindow,
                                        parentQuality: selected.parentQuality)
            let text = try settings.encoded()
            board.clearContents()
            guard board.setString(text, forType: .string) else {
                throw EncodeError.message("Could not copy settings to the clipboard.")
            }
            error = nil
            notice = "Settings copied to clipboard"
        } catch { self.error = error.localizedDescription }
    }

    func importSettings(from board: NSPasteboard, profiles: [String]) {
        do {
            let settings = try ClipSettings.decode(board.string(forType: .string) ?? "", profiles: profiles)
            load(settings.address, restoring: settings)
        } catch { self.error = error.localizedDescription }
    }

    func load(_ address: String, variant: HLSVariant? = nil, restoring settings: ClipSettings? = nil, stream: StreamSource? = nil) {
        if settings == nil {
            stop()
            if variant == nil { variants = [] }
            selected = variant
        } else {
            // Keep the current edit until the new recording and marks validate.
            loadGeneration += 1
            loadTask?.cancel()
            pause()
            error = nil
        }
        notice = nil
        loading = true
        let generation = loadGeneration
        loadTask = Task {
            @MainActor func checkCurrent() throws {
                guard generation == loadGeneration else { throw CancellationError() }
                try Task.checkCancellation()
            }
            defer { if generation == loadGeneration { loading = false } }
            do {
                var address = address
                if let stream {
                    guard let archive = try await stream.archive() else { throw URLError(.resourceUnavailable) }
                    try checkCurrent()
                    address = archive.absoluteString
                    self.address = address
                }
                let original = try HLS.source(address.trimmingCharacters(in: .whitespacesAndNewlines))
                let request = try VODResolver.request(for: original)
                let url = variant?.url ?? original
                var source = url
                var initialTime = 0.0
                var nextVariants = variant == nil ? [] : variants
                var nextSelection = variant
                if variant == nil, let request {
                    if settings == nil { initialTime = VODResolver.timestamp(in: url) ?? 0 }
                    let choices = try await VODResolver.resolve(request)
                    try checkCurrent()
                    guard let choice = try settings?.select(choices, resolver: true) ?? choices.first else { return }
                    nextVariants = choices
                    nextSelection = choice
                    if settings == nil { variants = choices; selected = choice }
                    source = choice.url
                }
                var playlist = try await HLS.lines(source)
                try checkCurrent()
                // A resolver format may itself point to a master playlist.
                let choices = try HLS.variants(playlist.lines, base: playlist.base)
                if let first = choices.first, first.bandwidth > 0 {
                    let children = choices.map { child in
                        var child = child
                        child.parentQuality = nextSelection?.qualityKey
                        return child
                    }
                    let choice = try settings?.select(children) ?? children[0]
                    nextVariants = children
                    nextSelection = choice
                    if settings == nil { variants = children; selected = choice }
                    playlist = try await HLS.lines(choice.url)
                    try checkCurrent()
                } else if nextSelection == nil {
                    nextVariants = choices
                    nextSelection = choices.first
                }
                let recording = try HLS.media(playlist.lines, base: playlist.base,
                                              twitchArchive: request?.path.hasPrefix("/twitch/") == true)
                if stream != nil { initialTime = max(0, recording.duration - 30) }
                if let settings {
                    guard nextSelection?.qualityKey == settings.quality,
                          nextSelection?.parentQuality == settings.parentQuality else {
                        throw EncodeError.message("The copied source quality is no longer available.")
                    }
                    guard settings.end <= recording.duration, settings.cursor <= recording.duration else {
                        throw EncodeError.message("The copied times exceed this recording’s duration.")
                    }
                    resetPlayer()
                    self.address = settings.address
                    profileID = settings.profileID
                    zoom = settings.zoom
                    jump = settings.jump
                    spokenCaptions = settings.spokenCaptions
                    captionWindow = settings.captionWindow
                    start = settings.start
                    end = settings.end
                    cursor = settings.cursor
                    notice = "Settings imported"
                }
                variants = nextVariants
                selected = nextSelection
                video = recording
                let item = AVPlayerItem(url: playlist.base)
                item.preferredForwardBufferDuration = 12
                player.replaceCurrentItem(with: item)
                if variant == nil && settings == nil {
                    let range = recording.initialSelection(at: initialTime)
                    if range.lowerBound != initialTime {
                        error = "The link’s timestamp is past the end of this recording. Starting at 00:00."
                    }
                    start = range.lowerBound
                    end = range.upperBound
                    jump = start > 0 ? clock(start) : ""
                    seek(start)
                } else {
                    start = min(start, recording.duration)
                    end = min(end, recording.duration)
                    seek(cursor)
                }
            } catch where generation == loadGeneration && !Task.isCancelled {
                if let stream {
                    self.address = stream.channel.absoluteString
                    selected = nil
                    variants = []
                    let encoder = Encoder()
                    do {
                        let recording = try await withTaskCancellationHandler {
                            try await encoder.snapshot(stream.channel)
                        } onCancel: { encoder.cancel() }
                        try checkCurrent()
                        guard let snapshot = recording.segments.first?.snapshot else { return }
                        video = recording
                        player.replaceCurrentItem(with: AVPlayerItem(url: snapshot.file))
                        start = max(0, recording.duration - 30)
                        end = recording.duration
                        jump = clock(start)
                        seek(start)
                        notice = "Archive unavailable. Saved the recent live window locally for this edit."
                    } catch where generation == loadGeneration && !Task.isCancelled {
                        self.error = "No usable archive or live window. Check Streamlink and try again."
                    } catch {}
                    return
                }
                self.error = (error as? EncodeError)?.localizedDescription ?? "Could not load the playlist. Check the URL or try a fresh link."
            } catch {}
        }
    }

    func inspect(_ segment: HLSVideo.Segment, at time: Double?) async throws -> Data {
        let worker = Encoder()
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) { [cache] in
                try worker.inspectSegment(segment, at: time, cache: cache)
            }.value
        } onCancel: {
            worker.cancel()
        }
    }

    func step(_ direction: Int) {
        guard let segment = video?.segment(at: cursor) else { return }
        pause()
        if let item = player.currentItem, !seeking, !pendingSeek,
           direction > 0 ? item.canStepForward : item.canStepBackward {
            item.step(byCount: direction)
            return
        }
        // HLS commonly reports canStepForward/Backward == false. Use the
        // rendition's frame interval, probing just this segment if unknown.
        if let fps = measuredFPS ?? selected?.frameRate, fps.isFinite, fps > 0 {
            seek(cursor + Double(direction) / fps)
            return
        }
        stepTask = Task {
            if let data = try? await inspect(segment, at: nil), !Task.isCancelled {
                let rate = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).first
                let pair = rate?.split(separator: "/").compactMap { Double($0) } ?? []
                if pair.count == 2, pair[0] > 0, pair[1] > 0 {
                    measuredFPS = pair[0] / pair[1]
                    seek(cursor + Double(direction) * pair[1] / pair[0])
                    return
                }
            }
            if !Task.isCancelled { error = "Could not determine this segment’s frame rate." }
        }
    }

    func play() {
        stepTask?.cancel()
        player.play()
    }

    func pause() {
        stepTask?.cancel()
        stopLoop()
        player.pause()
        playing = false
    }

    func stopLoop() {
        guard looping else { return }
        looping = false
        player.pause()
        playing = false
        player.currentItem?.forwardPlaybackEndTime = .invalid
    }

    func preview() {
        guard let item = player.currentItem, end > start else { return }
        pause()
        looping = true
        item.forwardPlaybackEndTime = CMTime(seconds: end, preferredTimescale: 60000)
        restartLoop()
    }

    func restartLoop() {
        guard looping else { return }
        move(to: start)
    }

    func seek(_ seconds: Double) {
        stepTask?.cancel()
        stopLoop()
        move(to: seconds)
    }

    private func move(to seconds: Double) {
        guard let video else { return }
        cursor = min(video.duration, max(0, seconds))
        seekGeneration += 1
        let generation = seekGeneration
        pendingSeek = player.currentItem?.status != .readyToPlay
        guard !pendingSeek else { return }
        seeking = true
        player.seek(to: CMTime(seconds: cursor, preferredTimescale: 60000),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            DispatchQueue.main.async {
                guard self?.seekGeneration == generation else { return }
                self?.seeking = false
                if self?.looping == true {
                    if finished { self?.player.play() }
                    else { self?.stopLoop() }
                }
            }
        }
    }

    func tick() {
        guard let video else { return }
        if player.currentItem?.status == .failed {
            stopLoop()
            error = "Preview unavailable. Try another quality or reload the URL."
        }
        let active = player.timeControlStatus != .paused
        if playing != active { playing = active }
        if pendingSeek {
            if !dragging && player.currentItem?.status == .readyToPlay { move(to: cursor) }
            return
        }
        let time = player.currentTime().seconds
        if !dragging && !seeking && time.isFinite && time != cursor { cursor = min(video.duration, max(0, time)) }
    }
}

private struct CaptionReview: View {
    @ObservedObject var session: ClipSession
    let pages: [Captions.Page]

    // Binary search keeps playback independent of transcript length.
    private func activePage(at time: Double) -> Int? {
        var lo = 0, hi = pages.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if pages[mid].end <= time { lo = mid + 1 } else { hi = mid }
        }
        return lo < pages.count && pages[lo].start <= time ? lo : nil
    }

    var body: some View {
        let time = session.cursor - session.start
        let current = activePage(at: time)
        return HStack(spacing: 0) {
            ClipPlayer(player: session.player)
                .overlay(alignment: .bottom) {
                    if let current {
                        let words = pages[current].words
                        words.reduce(Text("")) { line, word in
                            let token = Text(word.text).foregroundColor(
                                word.start <= time && time < word.end ? .white : .gray)
                            return Text("\(line)\(token) ")
                        }.font(.title3.bold()).multilineTextAlignment(.center)
                            .padding(6).background(.black.opacity(0.8)).padding(10)
                    }
                }
            ScrollViewReader { reader in
                List(pages.indices, id: \.self) { index in
                    let page = pages[index]
                    Button {
                        session.pause()
                        session.seek(session.start + page.words[0].start)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(clock(page.start)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            Text(page.words.map(\.text).joined(separator: " ")).fixedSize(horizontal: false, vertical: true)
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .listRowBackground(index == current ? Color.accentColor.opacity(0.25) : Color.clear)
                }
                .listStyle(.plain).frame(width: 244)
                .onChange(of: current) { _, index in
                    if let index, session.playing { reader.scrollTo(index, anchor: .center) }
                }
                .onAppear {
                    if let current { reader.scrollTo(current, anchor: .center) }
                    else if let first = pages.first { session.seek(session.start + first.words[0].start) }
                }
            }
        }
    }
}

struct ClipEditor: View {
    @ObservedObject var model: EncodeModel
    let stream: StreamSource?
    let close: () -> Void
    @StateObject private var session = ClipSession()
    @StateObject private var preview = ClipPreview()
    private let timer = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()

    private func loadAddress() {
        let live = stream?.channel.absoluteString == session.address ? stream : nil
        session.load(session.address, stream: live)
    }

    private var profiles: [EncodeProfile] { model.profiles.filter { $0.fileExtension == "mp4" } }

    private var recipe: ClipRecipe? {
        guard !session.loading, let video = session.video, session.end > session.start,
              let profile = profiles.first(where: { $0.id == session.profileID }) else { return nil }
        return ClipRecipe(selection: ClipSelection(recording: video.id, start: session.start, end: session.end),
                          profile: profile, captions: session.spokenCaptions ? session.captionWindow : nil)
    }

    private var busy: Bool { session.loading || preview.progress != nil }
    private var reviewingCaptions: Bool {
        session.spokenCaptions && preview.showCaptions && preview.hasTranscript(recipe?.selection)
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                TextField("Twitch VOD, YouTube video or HTTPS playlist URL", text: Binding(get: { session.address }, set: {
                    guard $0 != session.address else { return }
                    session.stop()
                    session.variants = []
                    session.selected = nil
                    session.address = $0
                })).onSubmit { loadAddress() }
                Button("Load") { loadAddress() }.disabled(session.address.isEmpty || session.loading)
                if let selected = session.selected {
                    Picker("Source", selection: Binding(get: { selected }, set: { session.load(session.address, variant: $0) })) {
                        ForEach(session.variants, id: \.self) { Text($0.label).tag($0) }
                    }.fixedSize()
                }
            }.disabled(preview.progress != nil)
            ZStack {
                Color.black
                if preview.showOutput, let player = preview.player {
                    PreviewPlayer(player: player)
                } else if reviewingCaptions {
                    CaptionReview(session: session, pages: preview.pages)
                } else {
                    ClipPlayer(player: session.player)
                }
                if let notice = session.notice {
                    Text(notice).padding(8).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                        .task(id: notice) {
                            try? await Task.sleep(nanoseconds: 1_600_000_000)
                            if !Task.isCancelled { session.notice = nil }
                        }
                }
                if let (stage, fraction) = preview.progress {
                    VStack(spacing: 10) {
                        Text(stage)
                        ProgressView(value: fraction)
                        Button("Stop Preview") { preview.stop() }
                    }.frame(width: 240).padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                } else if session.loading {
                    ProgressView("Loading playlist…").colorScheme(.dark)
                } else if session.video == nil {
                    Text("Paste a Twitch or YouTube recording link, or a direct .m3u8 URL.").foregroundStyle(.white)
                }
            }.frame(minHeight: 240)
            if let error = session.error ?? preview.error {
                Text(error).foregroundStyle(.red).lineLimit(3).textSelection(.enabled)
            }
            if preview.showOutput {
                HStack {
                    Button("Back to Editor") { preview.player?.pause(); preview.showOutput = false }
                    Spacer()
                    Text(preview.matches(recipe) ? "Rendered clip" : "Settings changed. Render again before saving.")
                }
            } else if let video = session.video, !session.loading {
                controls(video).disabled(busy)
                HStack(spacing: 16) {
                    Toggle("Burn in spoken captions", isOn: $session.spokenCaptions)
                    if session.spokenCaptions {
                        CaptionWindowSlider(window: $session.captionWindow).frame(maxWidth: 260)
                    }
                    Spacer()
                    if session.spokenCaptions {
                        Button(reviewingCaptions ? "Hide Captions" : "Preview Captions") {
                            if preview.hasTranscript(recipe?.selection) {
                                preview.showCaptions.toggle()
                            } else { render(captionsOnly: true) }
                        }.disabled(recipe == nil).help("Transcribe the marked audio on this Mac without encoding video")
                    }
                }.disabled(busy)
            }
            Divider()
            HStack {
                Picker("Export", selection: $session.profileID) {
                    ForEach(profiles) { Text($0.title).tag($0.id) }
                }.frame(minWidth: 185, idealWidth: 240, maxWidth: 260).disabled(busy || preview.showOutput)
                Spacer()
                Button("Import Settings") { session.importSettings(from: .general, profiles: profiles.map(\.id)) }
                    .help("Restore clip settings from the clipboard").disabled(busy)
                Button("Export Settings") { session.exportSettings(to: .general) }
                    .help("Copy settings including the original URL to the clipboard")
                    .disabled(busy || recipe == nil || session.video?.segments.first?.snapshot != nil)
                Spacer()
                Button("Close", action: close).keyboardShortcut(.cancelAction)
                if let recipe, preview.matches(recipe) {
                    if let saved = preview.saved {
                        Button("Reveal Saved Clip") { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
                    } else {
                        Button("Save Clip") { save(recipe) }.keyboardShortcut(.return, modifiers: .command)
                    }
                } else {
                    Button(preview.player == nil ? "Render Preview" : "Update Preview") { render() }
                        .keyboardShortcut("p", modifiers: .command).disabled(busy || recipe == nil)
                }
                Menu {
                    if preview.player != nil && !preview.showOutput {
                        Button("Show Rendered Clip") { session.pause(); preview.showOutput = true }
                    }
                    Button("Queue Without Preview") { queue() }.disabled(model.cancelling || recipe == nil)
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).fixedSize().disabled(busy)
                    .accessibilityLabel("Clip actions")
            }
        }
        .padding(16).frame(minWidth: 760, minHeight: 560)
        .onAppear {
            if session.profileID.isEmpty { session.profileID = profiles.first?.id ?? "" }
            if let stream, session.address.isEmpty {
                session.address = stream.channel.absoluteString
                loadAddress()
            }
        }
        .onReceive(timer) { _ in session.tick() }
        .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification)) { note in
            if let item = note.object as? AVPlayerItem, item === session.player.currentItem { session.restartLoop() }
        }
        .onChange(of: session.video?.id) { preview.stop() }
        .onChange(of: session.captionWindow) { _, window in preview.regroup(window) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in preview.stop() }
        .onDisappear { preview.stop(); session.stop() }
    }

    private func controls(_ video: HLSVideo) -> some View {
        VStack(spacing: 6) {
            HStack {
                Button(session.playing || session.looping ? "Pause" : "Play") {
                    if session.playing || session.looping { session.pause() }
                    else { session.play() }
                }.frame(width: 58)
                Button("−1 s") { session.seek(session.cursor - 1) }
                Button { session.step(-1) } label: { Image(systemName: "backward.frame.fill") }
                    .help("Previous frame").accessibilityLabel("Previous frame")
                Button { session.step(1) } label: { Image(systemName: "forward.frame.fill") }
                    .help("Next frame").accessibilityLabel("Next frame")
                Button("+1 s") { session.seek(session.cursor + 1) }
                Text(clock(session.cursor)).fontWeight(.semibold)
                Spacer()
                TextField("HH:MM:SS", text: $session.jump).frame(width: 116).onSubmit { go(video) }
                Button("Go") { go(video) }
            }
            HStack {
                Text("Recording").frame(width: 78, alignment: .leading)
                ClipTimeline(session: session, duration: video.duration, span: nil)
            }.zIndex(2)
            HStack {
                Picker("Zoom", selection: $session.zoom) {
                    Text("5 s").tag(5.0)
                    Text("1 min").tag(60.0)
                    Text("5 min").tag(300.0)
                    Text("1 hr").tag(3600.0)
                }.labelsHidden().frame(width: 78).help("Zoom around playhead")
                ClipTimeline(session: session, duration: video.duration, span: session.zoom)
            }.zIndex(1)
            HStack {
                Button("Set In") { session.stopLoop(); session.start = session.cursor }.keyboardShortcut("i", modifiers: .command)
                Button(clock(session.start)) { session.seek(session.start) }.buttonStyle(.link)
                Button("Set Out") { session.stopLoop(); session.end = session.cursor }.keyboardShortcut("o", modifiers: .command)
                Button(clock(session.end)) { session.seek(session.end) }.buttonStyle(.link)
                Spacer()
                Text(session.end > session.start ? "Clip  " + clock(session.end - session.start) : "Out must follow In")
                Button {
                    if session.looping { session.pause() } else { session.preview() }
                } label: {
                    Label(session.looping ? "Stop Loop" : "Loop Clip", systemImage: session.looping ? "stop.fill" : "repeat")
                }.disabled(session.end <= session.start)
            }
        }.monospacedDigit()
    }

    private func go(_ video: HLSVideo) {
        let parts = session.jump.split(separator: ":", omittingEmptySubsequences: false)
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

    private func render(captionsOnly: Bool = false) {
        guard let video = session.video, let recipe else { return }
        session.pause()
        session.error = nil
        preview.start(video: video, recipe: recipe, captionsOnly: captionsOnly, destination: model.destination)
    }

    private func save(_ recipe: ClipRecipe) {
        do {
            let url = try preview.save(recipe, destination: model.destination)
            if !model.busy { model.savedPreview(url) }
            session.notice = "Clip saved to ~/Screenshots"
        } catch { session.error = error.localizedDescription }
    }

    private func queue() {
        guard let video = session.video, let profile = profiles.first(where: { $0.id == session.profileID }) else { return }
        do {
            let clip = try video.clip(from: session.start, to: session.end)
            let name = "Clip-" + clock(session.start).replacingOccurrences(of: ":", with: "-") + ".mp4"
            let captions = session.spokenCaptions ? session.captionWindow : nil
            model.enqueue([URL(fileURLWithPath: name)], title: profile.title) { worker, _, destination, progress in
                try worker.encodeClip(clip, profile: profile, destination: destination, captions: captions, progress: progress)
            }
            session.notice = "Clip queued"
        } catch { session.error = error.localizedDescription }
    }
}
