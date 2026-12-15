import SwiftUI

struct ClipTimeline: View {
    @ObservedObject var session: ClipSession
    let duration: Double
    let span: Double?
    @ViewState private var drag: Drag?
    @ViewState private var hover: Double?
    @ViewState private var image: NSImage?
    @ViewState private var unavailable = false

    private struct Drag {
        enum Target { case playhead, start, end }
        let target: Target
        let range: ClosedRange<Double>
        let origin: Double
    }

    private var range: ClosedRange<Double> {
        if let drag { return drag.range }
        guard let span else { return 0...duration }
        let left = max(0, min(session.cursor - span / 2, duration - span))
        return left...min(duration, left + span)
    }

    var body: some View {
        let window = range
        return HStack(spacing: 8) {
            Text(clock(window.lowerBound))
            GeometryReader { proxy in
                let width = max(1, proxy.size.width - 28)
                let scale = width / (window.upperBound - window.lowerBound)
                let x = { (time: Double) in 14 + (time - window.lowerBound) * scale }
                let time = { (point: CGFloat) in window.lowerBound + min(width, max(0, point - 14)) / scale }
                let left = x(session.start)
                let right = x(session.end)
                ZStack(alignment: .leading) {
                    Capsule().fill(.secondary.opacity(0.24)).frame(width: width, height: 8).offset(x: 14)
                    if min(width + 14, right) > max(14, left) {
                        Rectangle().fill(Color.accentColor.opacity(0.48))
                            .frame(width: min(width + 14, right) - max(14, left), height: 10)
                            .offset(x: max(14, left))
                    }
                    if window.contains(session.start) { grip.offset(x: left - 12) }
                    if window.contains(session.end) { grip.offset(x: right) }
                    if window.contains(session.cursor) {
                        Capsule().fill(.primary).frame(width: 2, height: 28).offset(x: x(session.cursor) - 1)
                    }
                    if let hover, window.contains(hover) {
                        let point = x(hover)
                        Rectangle().fill(.secondary).frame(width: 1, height: 22).offset(x: point)
                        bubble(hover).offset(x: min(width + 28 - 160, max(0, point - 80)), y: span == nil ? -118 : -154)
                    }
                }
                .frame(width: proxy.size.width, height: 30, alignment: .leading)
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    if drag != nil { return }
                    switch phase {
                    case .active(let point): hover = time(point.x)
                    case .ended: hover = nil
                    }
                }
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    if drag == nil {
                        session.pause()
                        session.dragging = true
                        let p = value.startLocation.x
                        if window.contains(session.start), p >= left - 14, p < left {
                            drag = Drag(target: .start, range: window, origin: session.start)
                        } else if window.contains(session.end), p >= right, p <= right + 14 {
                            drag = Drag(target: .end, range: window, origin: session.end)
                        } else {
                            drag = Drag(target: .playhead, range: window, origin: 0)
                        }
                    }
                    guard let drag else { return }
                    let shifted = min(window.upperBound, max(window.lowerBound, drag.origin + value.translation.width / scale))
                    switch drag.target {
                    case .playhead: session.cursor = time(value.location.x)
                    case .start:
                        session.start = min(shifted, max(window.lowerBound, session.end))
                        session.cursor = session.start
                    case .end:
                        session.end = max(shifted, min(window.upperBound, session.start))
                        session.cursor = session.end
                    }
                    hover = session.cursor
                }.onEnded { _ in
                    hover = nil
                    drag = nil
                    session.dragging = false
                    session.seek(session.cursor)
                })
            }.frame(height: 30)
            Text(clock(window.upperBound))
        }
        .font(.callout.monospacedDigit())
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(span == nil ? "Recording" : "Zoomed timeline")
        .accessibilityValue(clock(session.cursor))
        .accessibilityAdjustableAction { action in
            session.seek(session.cursor + (action == .increment ? 1 : -1) * (span ?? duration) / 100)
        }
        .task(id: hover) {
            image = nil
            unavailable = false
            guard let hover else { return }
            do {
                try await Task.sleep(nanoseconds: 180_000_000)
                guard let segment = session.video?.segment(at: hover) else { return }
                let bytes = try await session.inspect(segment, at: hover)
                try Task.checkCancellation()
                image = NSImage(data: bytes)
                unavailable = image == nil
            } catch {
                if !Task.isCancelled { unavailable = true }
            }
        }
    }

    private var grip: some View {
        RoundedRectangle(cornerRadius: 3).fill(Color.accentColor).frame(width: 12, height: 24)
            .overlay { Capsule().fill(.white).frame(width: 2, height: 12) }
    }

    private func bubble(_ time: Double) -> some View {
        VStack(spacing: 4) {
            if let image {
                Image(nsImage: image).resizable().scaledToFit().frame(width: 152, height: 86)
            } else if unavailable {
                Text("No thumbnail").font(.caption)
            }
            Text(clock(time)).font(.callout.monospacedDigit())
        }
        .padding(4).frame(width: 160).foregroundStyle(.white)
        .background(.black, in: RoundedRectangle(cornerRadius: 6))
        .allowsHitTesting(false)
    }
}
