import AppKit
import Carbon
import CoreGraphics
import ScreenCaptureKit
import Vision

// Window layout and bubble parsing adapted from Cosein Mac at 1fa064a4.
struct ChatLine { var sender: String; var text: String }
struct ChatRead { var title: String; var messages: [ChatLine]; var group: Bool? = nil }

struct WeChatLayout: Equatable {
    var title: CGRect
    var messages: CGRect
}

// MARK: - pixels

/// An 8-bit grey copy of an image, for edges and fingerprints.
struct GreyImage {
    let w: Int, h: Int
    var px: [UInt8]

    init?(_ img: CGImage) {
        w = img.width; h = img.height
        guard w > 32, h > 32 else { return nil }
        px = [UInt8](repeating: 0, count: w * h)
        let ok = px.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        if !ok { return nil }
    }

    @inline(__always) func at(_ x: Int, _ y: Int) -> Int { Int(px[y * w + x]) }

    /// A 32x32 mean-grey fingerprint of a rectangle.
    func fingerprint(_ r: CGRect) -> [UInt8] {
        let n = 32
        let x0 = max(0, Int(r.minX)), y0 = max(0, Int(r.minY)), x1 = min(w, Int(r.maxX)), y1 = min(h, Int(r.maxY))
        guard x1 - x0 >= n, y1 - y0 >= n else { return [] }
        var out = [UInt8](repeating: 0, count: n * n)
        for gy in 0..<n {
            let ya = y0 + (y1 - y0) * gy / n, yb = y0 + (y1 - y0) * (gy + 1) / n
            for gx in 0..<n {
                let xa = x0 + (x1 - x0) * gx / n, xb = x0 + (x1 - x0) * (gx + 1) / n
                var s = 0, c = 0
                var y = ya
                while y < yb { var x = xa; while x < xb { s += at(x, y); c += 1; x += 2 }; y += 2 }
                out[gy * n + gx] = UInt8(c > 0 ? s / c : 0)
            }
        }
        return out
    }

    /// WeChat's chat pane: the vertical line between the chat list and the conversation, then the header line and the
    /// composer line inside the conversation. nil when the window does not look like that (a different view is open).
    func wechatLayout() -> WeChatLayout? {
        // vertical: the column where most rows change brightness, between 12 % and 60 % of the width. The lines are
        // faint in dark mode (a step of 2–4 grey levels), so a line is "almost every row/column differs by ≥ 2".
        var bestX = -1, bestS = 0.0
        let ys = stride(from: h * 15 / 100, to: h * 92 / 100, by: 2).map { $0 }
        for x in max(1, w * 12 / 100)..<(w * 60 / 100) {
            var c = 0
            for y in ys where abs(at(x, y) - at(x - 1, y)) >= 2 { c += 1 }
            let s = Double(c) / Double(ys.count)
            if s >= bestS { bestS = s; bestX = x }
        }
        guard bestX > 0, bestS > 0.85 else { return nil }
        let x0 = bestX + 1
        let xs = stride(from: x0 + 8, to: w - 8, by: 2).map { $0 }
        guard xs.count > 20 else { return nil }
        func rowScore(_ y: Int) -> Double {
            var c = 0
            for x in xs where abs(at(x, y) - at(x, y - 1)) >= 2 { c += 1 }
            return Double(c) / Double(xs.count)
        }
        // the header line: the first full-width line below the window's own top edge
        var top = -1
        for y in max(12, h * 3 / 100)..<(h * 30 / 100) where rowScore(y) > 0.9 { top = y; break }
        var bottom = -1
        for y in stride(from: h * 95 / 100, to: h * 45 / 100, by: -1) where rowScore(y) > 0.9 { bottom = y; break }
        guard top > 0, bottom > top + 60 else { return nil }
        return WeChatLayout(title: CGRect(x: x0, y: 0, width: w - x0, height: top - 1),
                            messages: CGRect(x: x0, y: top + 2, width: w - x0 - 1, height: bottom - top - 4))
    }
}

func fingerprintChanges(_ before: [UInt8], _ after: [UInt8]) -> (moved: Bool, edited: Bool) {
    guard before.count == after.count, !before.isEmpty else { return (true, false) }
    var total = 0
    var changedCells = 0
    for (old, new) in zip(before, after) {
        let difference = abs(Int(old) - Int(new))
        total += difference
        if difference >= 6 { changedCells += 1 }
    }
    return (Double(total) / Double(before.count) > 0.8, changedCells >= 2)
}

// MARK: - OCR

struct OCRLine {
    var text: String
    var box: CGRect // pixels in the cropped image, top-left origin
    var confidence: Float
}

// Vision can report 0.30 for correctly recognized Chinese text.
private let minimumOCRConfidence: Float = 0.28

func wechatHeading(_ lines:[OCRLine],width:CGFloat, scale:CGFloat = 1) -> (title:String,group:Bool)? {
    let marks = #"^[(（]\s*[0-9]+\s*[)）]$"#
    let suffix = #"\s*[(（]\s*[0-9]+\s*[)）]$"#
    let valid = lines.filter { $0.confidence >= minimumOCRConfidence }
    // The chat title starts at the left inset. The larger glyphs on the right
    // are toolbar controls, sometimes returned by Vision as Chinese characters.
    let leading = valid.filter { line in
        line.box.minX >= 0 && line.box.minX <= min(width * 0.33, 52 * scale)
            && line.box.height >= 7 * scale && line.box.height <= 33 * scale
            && line.text.trimmingCharacters(in:.whitespaces).range(of:marks,options:.regularExpression) == nil
    }
    guard let titleLine = leading.min(by:{ $0.box.minX < $1.box.minX }) else { return nil }
    var name = titleLine.text.trimmingCharacters(in:.whitespacesAndNewlines)
    let tail = name.range(of:suffix,options:.regularExpression)
    if let tail { name.removeSubrange(tail) }
    guard !OCRQuality.suspectTitle(titleLine.text), !OCRQuality.suspectTitle(name) else { return nil }
    let separated = valid.contains { line in
        line.text.trimmingCharacters(in:.whitespaces).range(of:marks,options:.regularExpression) != nil &&
        abs(line.box.midY-titleLine.box.midY) <= titleLine.box.height*0.7 &&
        line.box.minX >= titleLine.box.maxX-titleLine.box.height*0.25 &&
        line.box.minX-titleLine.box.maxX <= titleLine.box.height*3
    }
    return (name,tail != nil || separated || GroupFocus.groupTitle(name))
}

func senseOCR(_ img: CGImage) -> [OCRLine] {
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .accurate
    req.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
    req.usesLanguageCorrection = true
    let h = VNImageRequestHandler(cgImage: img, options: [:])
    guard (try? h.perform([req])) != nil else { return [] }
    let W = CGFloat(img.width), H = CGFloat(img.height)
    return (req.results ?? []).compactMap { o in
        guard let candidate = o.topCandidates(1).first,
              !candidate.string.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        let b = o.boundingBox
        return OCRLine(text: candidate.string,
                       box: CGRect(x: b.minX * W, y: (1 - b.maxY) * H, width: b.width * W, height: b.height * H),
                       confidence: candidate.confidence)
    }.sorted { $0.box.minY < $1.box.minY }
}

private struct BubblePixels {
    let width: Int
    let height: Int
    private var rgba: [UInt8]

    init?(_ image: CGImage) {
        width = image.width
        height = image.height
        let rowBytes = width * 4
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        rgba = [UInt8](repeating: 0, count: rowBytes * height)
        let pixels = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: Int(bounds.width), height: Int(bounds.height),
                                          bitsPerComponent: 8, bytesPerRow: rowBytes,
                                          space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(image, in: bounds)
            return true
        }
        guard pixels else { return nil }
    }

    private func green(atX x: CGFloat, y: CGFloat) -> Bool {
        guard x >= 0, x < CGFloat(width), y >= 0, y < CGFloat(height) else { return false }
        let index = (Int(y) * width + Int(x)) * 4
        let green = Int(rgba[index + 1])
        return green >= 55 && green - Int(rgba[index]) >= 22 && green - Int(rgba[index + 2]) >= 18
    }

    func isOutgoing(behind box: CGRect) -> Bool {
        // Sample the background across the OCR line. A green glyph alone should not count as a green bubble.
        let samples = [0.2, 0.4, 0.6, 0.8]
        let rows = [0.18, 0.5, 0.82]
        return rows.filter { y in
            samples.filter { x in green(atX: box.minX + x * box.width, y: box.minY + y * box.height) }.count >= 3
        }.count >= 2
    }

    func hasGreenPadding(leftOf box: CGRect, scale: CGFloat) -> Bool {
        [0.2, 0.5, 0.8].allSatisfy { green(atX: box.minX - 3 * scale, y: box.minY + $0 * box.height) }
    }

    // On an incoming bubble its neutral fill extends a few points left of the
    // first glyph. Further to the left the same scanline returns to the chat pane.
    func incomingEnvelope(_ boxes:[CGRect],scale:CGFloat) -> Bool {
        guard let first=boxes.first, let last=boxes.last,
              first.minX >= 16*scale, first.minX <= 125*scale else { return false }
        let x = Int(first.minX-3*scale), y = Int(first.midY)
        guard x >= 0, y >= 0, y < height, x < width else { return false }
        let offset = (y*width+x)*4
        let color = (0..<3).map { Int(rgba[offset+$0]) }
        guard (color.max() ?? 255) - (color.min() ?? 0) < 32 else { return false }
        func same(_ xx:Int,_ yy:Int) -> Bool {
            guard xx>=0,xx<width,yy>=0,yy<height else { return false }
            let i=(yy*width+xx)*4
            return (0..<3).allSatisfy { abs(Int(rgba[i+$0])-color[$0]) < 5 }
        }
        let padding = max(1,Int(3*scale))
        guard same(x,y-padding), same(x,y+padding) else { return false }
        let step = max(1,Int(scale))
        func endsWithin(_ points:Int,_ pixel:(Int)->Bool) -> Bool {
            stride(from:step,through:Int(CGFloat(points)*scale),by:step).contains { !pixel($0) }
        }
        return endsWithin(23) { same(x-$0,y) }
            && endsWithin(24) { same(x,Int(first.minY)-$0) }
            && endsWithin(24) { same(x,Int(last.maxY)+$0) }
    }

    func connects(_ upper: CGRect, _ lower: CGRect) -> Bool {
        let left = max(upper.minX, lower.minX)
        let right = min(upper.maxX, lower.maxX)
        guard left < right else { return false }
        let y = (upper.maxY + lower.minY) / 2
        return [0.2, 0.5, 0.8].contains { green(atX: left + $0 * (right - left), y: y) }
    }
}

/// Use the green outgoing bubble before falling back to positions of text lines. Skip centred notices and cropped bubbles.
func wechatMessages(_ lines: [OCRLine], area: CGSize, title: String, group: Bool, pixelsPerPoint: CGFloat,
                    messageImage: CGImage? = nil) -> [ChatLine] {
    let W = area.width, H = area.height
    let pixels = messageImage.flatMap(BubblePixels.init)
    if messageImage != nil && pixels == nil { return [] }
    enum Side { case left, right, outgoingBubble, centre, unknown }
    func side(_ b: CGRect) -> Side {
        if pixels?.isOutgoing(behind: b) == true { return .outgoingBubble }
        // A wrapped incoming message may extend well beyond the centre.
        // Its text still begins at the incoming inset.
        if pixels != nil, b.minX < min(W*0.27,125*pixelsPerPoint) { return .left }
        let lg = b.minX, rg = W - b.maxX
        if abs(lg - rg) < W * 0.12 { return b.width < W * 0.6 ? .centre : .unknown }
        return rg < lg ? .right : .left
    }
    let heights = lines.map { $0.box.height }.sorted()
    let median = heights.isEmpty ? 16 : heights[heights.count / 2]
    let edgeInset = max(6 * pixelsPerPoint, median * 0.45)
    let sides = lines.map { side($0.box) }
    var bubbles: [(Side, [OCRLine])] = []
    for (index, l) in lines.enumerated() {
        var s = OCRQuality.unread(l.text) ? .centre : sides[index]
        if s != .outgoingBubble, let pixels, pixels.hasGreenPadding(leftOf: l.box, scale: pixelsPerPoint) {
            let sharesOutgoingBubble = [index - 1, index + 1].contains { neighbor in
                guard sides.indices.contains(neighbor), sides[neighbor] == .outgoingBubble else { return false }
                let upper = lines[min(index, neighbor)].box
                let lower = lines[max(index, neighbor)].box
                return lower.minY - upper.maxY < median * 0.9 &&
                    abs(upper.minX - lower.minX) <= 6 * pixelsPerPoint && pixels.connects(upper, lower)
            }
            if sharesOutgoingBubble { s = .outgoingBubble }
        }
        if s == .centre { bubbles.append((s, [l])); continue }
        if let last = bubbles.last, last.0 == s, let p = last.1.last, l.box.minY - p.box.maxY < median * 0.9 {
            let joins = s == .outgoingBubble ? pixels?.connects(p.box, l.box) == true :
                abs(l.box.minX - p.box.minX) < W * 0.08 || s == .right
            if joins {
                bubbles[bubbles.count - 1].1.append(l)
                continue
            }
        }
        bubbles.append((s, [l]))
    }
    var out: [ChatLine] = []
    var pendingName: String?
    for (s, ls) in bubbles {
        guard s != .centre, let first = ls.first, let last = ls.last else { pendingName = nil; continue }
        var body = ls
        // a group member's name: a lone shorter line just above the bubble
        if group, s == .left, first.box.height < median * 0.88 {
            pendingName = first.confidence >= minimumOCRConfidence ? first.text : nil
            if ls.count == 1 { continue }
            body = Array(ls.dropFirst())
        }
        let name = pendingName
        pendingName = nil
        guard first.box.minY >= edgeInset, last.box.maxY <= H - edgeInset,
              body.allSatisfy({ $0.confidence >= minimumOCRConfidence }) else { continue }
        let text = body.map(\.text).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty || body.contains(where:{ OCRQuality.unread($0.text) }) { continue }
        var confirmedSide = s
        if let pixels, s != .outgoingBubble {
            guard pixels.incomingEnvelope(body.map(\.box),scale:pixelsPerPoint) else { continue }
            confirmedSide = .left
        }
        let sender: String
        switch confirmedSide {
        case .right, .outgoingBubble: sender = "我"
        case .left: sender = group ? (name ?? "") : title
        case .centre, .unknown: sender = ""
        }
        out.append(ChatLine(sender: sender, text: text))
    }
    return out
}

private struct FrameRead {
    let fingerprint: [UInt8]
    let moved: Bool
    let read: ChatRead?
}

@MainActor
final class WeChatCapture {
    private var last: [UInt8] = []
    private var dirty = true
    private var lastRead: Date?
    private var cache: (id: CGWindowID, window: SCWindow, date: Date)?

    func reset() {
        last = []
        dirty = true
        lastRead = nil
        cache = nil
    }

    static func frontWeChat() -> NSRunningApplication? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == "com.tencent.xinWeChat" else { return nil }
        return app
    }

    static func blocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session["CGSSessionScreenIsLocked"] as? Bool != true,
              session[kCGSessionOnConsoleKey as String] as? Bool != false else { return true }
        return IsSecureEventInputEnabled() || ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    func scan(scope:CaptureGroupScope) async throws -> ChatRead? {
        guard let app = Self.frontWeChat(), !Self.blocked(), CGPreflightScreenCaptureAccess(),
              let (id, size) = Self.mainWindow(app.processIdentifier) else { reset(); return nil }
        let window: SCWindow
        if let cache, cache.id == id, Date().timeIntervalSince(cache.date) < 20 {
            window = cache.window
        } else {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard let found = content.windows.first(where: { $0.windowID == id }) else { reset(); return nil }
            window = found
            cache = (id, found, Date())
        }
        guard Self.frontWeChat()?.processIdentifier == app.processIdentifier, !Self.blocked() else { reset(); return nil }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = max(1, CGFloat(filter.pointPixelScale))
        let config = SCStreamConfiguration()
        config.width = Int((size.width * scale).rounded())
        config.height = Int((size.height * scale).rounded())
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        let image: CGImage
        do {
            image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            cache = nil
            throw StillError("微信窗口暂时无法读取。")
        }
        guard Self.frontWeChat()?.processIdentifier == app.processIdentifier, !Self.blocked() else { reset(); return nil }
        let previous = last
        let elapsed = lastRead.map { Date().timeIntervalSince($0) } ?? .infinity
        let needsRead = dirty || elapsed >= 20
        let pixelsPerPoint = CGFloat(image.width) / size.width
        let result = await Task.detached(priority: .utility) {
            Self.readFrame(image, previous: previous, needsRead: needsRead, pixelsPerPoint: pixelsPerPoint,scope:scope)
        }.value
        guard Self.frontWeChat()?.processIdentifier == app.processIdentifier, !Self.blocked(), Self.mainWindow(app.processIdentifier)?.0 == id, let result else {
            reset()
            return nil
        }
        last = result.fingerprint
        if result.read != nil { lastRead = Date() }
        dirty = result.moved || (needsRead && result.read == nil)
        return result.read
    }

    nonisolated private static func readFrame(_ image: CGImage, previous: [UInt8], needsRead: Bool, pixelsPerPoint: CGFloat,scope:CaptureGroupScope) -> FrameRead? {
        guard let gray = GreyImage(image), let layout = gray.wechatLayout() else { return nil }
        let fingerprint = gray.fingerprint(layout.title) + gray.fingerprint(layout.messages)
        let (moved, edited) = fingerprintChanges(previous, fingerprint)
        guard !moved, needsRead || edited,
              let heading = image.cropping(to: layout.title) else {
            return FrameRead(fingerprint: fingerprint, moved: moved, read: nil)
        }
        guard let header = wechatHeading(senseOCR(heading),width:layout.title.width,scale:pixelsPerPoint) else {
            return FrameRead(fingerprint:fingerprint,moved:false,read:nil)
        }
        let title = header.title, group = header.group || scope.known.contains(title)
        if !scope.shouldRead(title,group:group) {
            return FrameRead(fingerprint:fingerprint,moved:false,read:ChatRead(title:title,messages:[],group:group))
        }
        guard let messageImage = image.cropping(to: layout.messages) else {
            return FrameRead(fingerprint: fingerprint, moved: false, read: nil)
        }
        let lines = wechatMessages(senseOCR(messageImage), area: layout.messages.size, title: title,
                                   group: group, pixelsPerPoint: pixelsPerPoint, messageImage: messageImage)
        return FrameRead(fingerprint: fingerprint, moved: false, read: ChatRead(title: title, messages: lines, group: group))
    }

    private static func mainWindow(_ pid: pid_t) -> (CGWindowID, CGSize)? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        for window in list where (window[kCGWindowOwnerPID as String] as? pid_t) == pid &&
            (window[kCGWindowLayer as String] as? Int) == 0 {
            guard let bounds = window[kCGWindowBounds as String] as? [String: CGFloat],
                  let id = window[kCGWindowNumber as String] as? CGWindowID,
                  let width = bounds["Width"], let height = bounds["Height"], 
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0.5 else { continue }
            // The window list is front-to-back. Never read a larger conversation
            // behind the foreground window (for example while viewing an attachment).
            guard width > 300, height > 300 else { return nil }
            return (id,CGSize(width:width,height:height))
        }
        return nil
    }
}
