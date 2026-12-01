import CoreGraphics
import ScreenCaptureKit
import Vision

/// Reads the text of an app's front window from a screenshot, on this Mac, for apps that expose
/// no text through Accessibility. Needs Screen Recording permission.
nonisolated enum OCR {
    static func windowText(pid: pid_t, maxChars: Int = 6000, excludeBottom: Double = 0.18) async -> String {
        guard CGPreflightScreenCaptureAccess(),
            let window = await frontWindow(pid: pid),
            let image = await capture(window)
        else { return "" }
        return tail(recognize(image, excludeBottom: excludeBottom), maxChars)
    }

    /// The text in a small part of the screen (display coordinates), on one line. Used for a model
    /// picker whose label Accessibility doesn't expose.
    /// Captures the app's own window (a region capture can stop on a system prompt) and crops it, and
    /// gives up after `timeout` so a slow capture never holds up a rewrite.
    static func text(in rect: CGRect, pid: pid_t, timeout: Duration = .milliseconds(1500)) async -> String {
        await withTaskGroup(of: String?.self) { group in
            group.addTask { await cropText(rect, pid: pid) }
            group.addTask { try? await Task.sleep(for: timeout); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? ""
        }
    }

    private static func cropText(_ rect: CGRect, pid: pid_t) async -> String {
        guard CGPreflightScreenCaptureAccess(), let window = await frontWindow(pid: pid),
            let image = await capture(window)
        else { return "" }
        let frame = window.frame
        let scale = CGFloat(image.width) / max(frame.width, 1)
        let crop = CGRect(x: (rect.minX - frame.minX) * scale, y: (rect.minY - frame.minY) * scale,
                          width: rect.width * scale, height: rect.height * scale).integral
        guard let part = image.cropping(to: crop) else { return "" }
        return recognize(part, excludeBottom: 0).replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
    }

    /// The front window of `pid`: layer 0, on screen, at least half the area of that app's largest such window.
    private static func frontWindow(pid: pid_t) async -> SCWindow? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) else { return nil }
        let area = { (w: SCWindow) in w.frame.width * w.frame.height }
        let candidates = content.windows.filter {
            $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.isOnScreen
                && $0.frame.width >= 50 && $0.frame.height >= 50
        }
        guard let largest = candidates.max(by: { area($0) < area($1) }) else { return nil }
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        let order = (info as? [[String: Any]] ?? []).compactMap { $0[kCGWindowNumber as String] as? CGWindowID }
        let big = candidates.filter { area($0) >= area(largest) / 2 }
        for id in order { if let w = big.first(where: { $0.windowID == id }) { return w } }
        return largest
    }

    private static func capture(_ window: SCWindow) async -> CGImage? {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let rect = filter.contentRect.isEmpty ? window.frame : filter.contentRect
        let scale = filter.pointPixelScale > 0 ? CGFloat(filter.pointPixelScale) : 2
        let config = SCStreamConfiguration()
        config.width = Int((rect.width * scale).rounded())
        config.height = Int((rect.height * scale).rounded())
        config.captureResolution = .best
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    /// Text in reading order: lines top to bottom, observations that overlap vertically joined left to right.
    /// What a window shows when its app exposes no Accessibility tree: the conversation text (without
    /// the composer area), the model picker's label near the bottom, and whether the top left of
    /// ChatGPT's window names Codex.
    struct Scan { var text = ""; var label: String?; var codex = false }

    static func scan(pid: pid_t, maxChars: Int = 6000) async -> Scan {
        guard CGPreflightScreenCaptureAccess(), let window = await frontWindow(pid: pid),
            let image = await capture(window)
        else { return Scan() }
        let boxes = observations(image)
        var scan = Scan()
        scan.text = tail(join(boxes.filter { $0.0.maxY < 0.82 }), maxChars)
        scan.label = boxes.filter { $0.0.minY > 0.75 }.compactMap { Access.pickerLabel($0.1) }.last
        scan.codex = boxes.contains { $0.0.minY < 0.12 && $0.0.minX < 0.4 && $0.1.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("codex") }
        return scan
    }

    /// Text boxes, normalised with a top-left origin, in reading order.
    private static func observations(_ image: CGImage) -> [(CGRect, String)] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        guard (try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])) != nil else { return [] }
        // Vision boxes are normalised with a bottom-left origin.
        return (request.results ?? []).compactMap { observation -> (CGRect, String)? in
            guard let text = observation.topCandidates(1).first?.string else { return nil }
            let b = observation.boundingBox
            return (CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height), text)
        }.sorted { ($0.0.minY, $0.0.minX) < ($1.0.minY, $1.0.minX) }
    }

    private static func recognize(_ image: CGImage, excludeBottom: Double) -> String {
        join(observations(image).filter { $0.0.maxY < 1 - excludeBottom })
    }

    private static func join(_ boxes: [(CGRect, String)]) -> String {

        var lines: [(top: CGFloat, bottom: CGFloat, items: [(x: CGFloat, text: String)])] = []
        for (box, text) in boxes {
            if let last = lines.last {
                let overlap = min(last.bottom, box.maxY) - max(last.top, box.minY)
                if overlap > 0.5 * min(last.bottom - last.top, box.height) {
                    lines[lines.count - 1].items.append((box.minX, text))
                    continue
                }
            }
            lines.append((box.minY, box.maxY, [(box.minX, text)]))
        }
        return lines.map { $0.items.sorted { $0.x < $1.x }.map(\.text).joined(separator: " ") }.joined(separator: "\n")
    }

    /// The last `n` characters, starting at a line boundary when the cut falls mid-line.
    private static func tail(_ s: String, _ n: Int) -> String {
        guard n > 0, s.count > n else { return s }
        let cut = s.index(s.endIndex, offsetBy: -n)
        var kept = s[cut...]
        if s[s.index(before: cut)] != "\n", let newline = kept.firstIndex(of: "\n") {
            kept = kept[kept.index(after: newline)...]
        }
        return String(kept)
    }
}
