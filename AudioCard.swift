import AppKit
import ImageIO
import UniformTypeIdentifiers

/// The still is drawn once, so titles use macOS font fallback and never enter
/// ffmpeg's filter language. Coordinates below are in the final 1280×720 frame.
struct AudioCard: Equatable {
    var title: String
    var subtitle = ""
    var artwork: URL?
    var background: URL?
    var playbackBar = true
    var spokenCaptions = false
    var captionWindow = CaptionWindow.halfSecond

    private var columnX: Int { background != nil ? (artwork == nil ? 64 : 270) : (artwork == nil ? 160 : 670) }
    private var columnWidth: Int { background != nil ? 1216 - columnX : (artwork == nil ? 960 : 550) }
    private var barTop: Int { background != nil ? 630 : (title.isEmpty && subtitle.isEmpty ? 344 : 482) }

    private func image(_ url: URL, maxSize: Int) throws -> CGImage {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: maxSize]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw EncodeError.message("Could not read \(url.lastPathComponent). Choose another image or remove it.")
        }
        return image
    }

    func filter(duration: Double, frameRate: Int) -> String {
        let still = "[1:v]format=yuv420p,setsar=1,tpad=stop_mode=clone:stop=-1"
        guard playbackBar else { return still + "[video]" }
        // Slide the fill across a clipped track, not across the artwork. The
        // audio stream ends the encode; the duration estimate only scales the bar.
        let size = "s=\(columnWidth)x12:r=\(frameRate)"
        let clock = "drawtext=fontfile=/System/Library/Fonts/Menlo.ttc:fontsize=23:fontcolor=0xe0e0e0:y=\(barTop+23)"
        let elapsed = #"%{eif\:trunc(t/60)\:d}\:%{eif\:mod(t,60)\:d\:2}"#
        let seconds = Int(min(duration, Double(Int32.max)))
        let total = String(format: #"%d\:%02d"#, seconds/60, seconds%60)
        return still + "[still];color=c=0x414141:\(size)[track];color=c=white:\(size)[fill];"
            + "[track][fill]overlay=x='-W+W*min(t/\(duration),1)':y=0[bar];"
            + "[still][bar]overlay=x=\(columnX):y=\(barTop),\(clock):text='\(elapsed)':x=\(columnX),"
            + "\(clock):text='\(total)':x=\(columnX + columnWidth)-tw[video]"
    }

    func render(to url: URL) throws {
        guard let canvas = CGContext(data: nil, width: 1280, height: 720, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw EncodeError.message("Could not prepare the video canvas.")
        }
        canvas.setFillColor(CGColor(gray: 0, alpha: 1))
        canvas.fill(CGRect(x: 0, y: 0, width: 1280, height: 720))
        canvas.interpolationQuality = .high
        let hasCaption = !title.isEmpty || !subtitle.isEmpty || playbackBar
        if let background {
            let image = try image(background, maxSize: 1920)
            // Scale to width, keeping a 3:1 banner intact. Taller pictures
            // fill the canvas with a centered vertical crop.
            let h = 1280 * CGFloat(image.height) / CGFloat(image.width)
            let y = h >= 720 || (!hasCaption && artwork == nil) ? (720-h)/2 : 720-h
            canvas.draw(image, in: CGRect(x: 0, y: y, width: 1280, height: h))
            if hasCaption {
                let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(),
                                          colors: [CGColor(gray: 0, alpha: 0), CGColor(gray: 0, alpha: 0.88)] as CFArray,
                                          locations: [0, 1])!
                canvas.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 400), end: CGPoint(x: 0, y: 255),
                                          options: .drawsAfterEndLocation)
            }
        }
        if let artwork {
            let image = try image(artwork, maxSize: 560)
            let avatar = background != nil
            let scale = avatar ? 176 / CGFloat(min(image.width, image.height)) : 560 / CGFloat(max(image.width, image.height))
            let w = CGFloat(image.width) * scale, h = CGFloat(image.height) * scale
            let center = avatar ? CGPoint(x: 152, y: 258) : CGPoint(x: hasCaption ? 350 : 640, y: 360)
            canvas.saveGState()
            if avatar {
                let circle = CGRect(x: center.x-88, y: center.y-88, width: 176, height: 176)
                canvas.setFillColor(CGColor(gray: 0, alpha: 1))
                canvas.fillEllipse(in: circle.insetBy(dx: -5, dy: -5))
                canvas.addEllipse(in: circle); canvas.clip()
            }
            canvas.draw(image, in: CGRect(x: center.x-w/2, y: center.y-h/2, width: w, height: h))
            canvas.restoreGState()
        }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: canvas, flipped: false)
        func label(_ text: String, top: CGFloat, height: CGFloat, font: NSFont, gray: CGFloat,
                   alignment: NSTextAlignment) -> CGFloat {
            let style = NSMutableParagraphStyle()
            style.alignment = alignment
            let rect = CGRect(x: CGFloat(columnX), y: 720-top-height, width: CGFloat(columnWidth), height: height)
            let string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor(white: gray, alpha: 1), .paragraphStyle: style])
            let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
            string.draw(with: rect, options: options)
            return min(height, ceil(string.boundingRect(with: rect.size, options: options).height))
        }
        let titleTop: CGFloat = background != nil ? 452 : (playbackBar ? 202 : 274)
        let alignment: NSTextAlignment = background != nil ? .left : .center
        let titleHeight = label(title, top: titleTop, height: 90, font: .systemFont(ofSize: 36, weight: .medium), gray: 1, alignment: alignment)
        _ = label(subtitle, top: title.isEmpty ? titleTop : titleTop + titleHeight + 8, height: 66,
                  font: .systemFont(ofSize: 26), gray: 0.8, alignment: alignment)
        guard let frame = canvas.makeImage(),
              let writer = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw EncodeError.message("Could not create the video artwork.")
        }
        CGImageDestinationAddImage(writer, frame, nil)
        guard CGImageDestinationFinalize(writer) else { throw EncodeError.message("Could not save the video artwork.") }
    }
}
