// prompt-revision-ocr: capture the front window of a process and print its text.
// Usage and exit codes: see ../../README.md.

import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import Vision

let usage = "usage: prompt-revision-ocr (--pid <pid> | --image PATH) [--max-chars N] [--exclude-bottom FRACTION] [--json]"

struct Failure: Error {
    var code: Int32  // 1 other, 2 no window, 3 no Screen Recording permission
    var message: String

    static let permission = Failure(
        code: 3,
        message: "Screen Recording permission is missing: grant it to the app that runs prompt-revision-ocr "
            + "(e.g. Hammerspoon) in System Settings > Privacy & Security > Screen & System Audio Recording.")
}

struct Options {
    var pid: pid_t = 0
    var imagePath: String?  // testing: OCR an image file instead of capturing a window
    var maxChars = 6000
    var excludeBottom = 0.0
    var json = false

    init(_ args: [String]) throws(Failure) {
        var pid: pid_t?
        var rest = args[...]
        func value(_ flag: String) throws(Failure) -> String {
            guard let v = rest.popFirst() else { throw Failure(code: 1, message: "\(flag) needs a value\n\(usage)") }
            return v
        }
        while let arg = rest.popFirst() {
            switch arg {
            case "--pid":
                guard let p = pid_t(try value(arg)), p > 0 else { throw Failure(code: 1, message: "--pid must be a positive integer") }
                pid = p
            case "--max-chars":
                guard let n = Int(try value(arg)) else { throw Failure(code: 1, message: "--max-chars must be an integer") }
                maxChars = n
            case "--exclude-bottom":
                guard let f = Double(try value(arg)), (0..<1).contains(f) else {
                    throw Failure(code: 1, message: "--exclude-bottom must be a fraction in [0, 1)")
                }
                excludeBottom = f
            case "--image":
                imagePath = try value(arg)
            case "--json":
                json = true
            case "-h", "--help":
                print(usage)
                exit(0)
            default:
                throw Failure(code: 1, message: "unknown argument \(arg)\n\(usage)")
            }
        }
        guard pid != nil || imagePath != nil else { throw Failure(code: 1, message: usage) }
        self.pid = pid ?? 0
    }
}

struct Output: Encodable {
    var text: String
    var windowTitle: String?
    var width: Int
    var height: Int
    var ms: Int

    enum CodingKeys: String, CodingKey { case text, windowTitle = "window_title", width, height, ms }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(text, forKey: .text)
        try c.encode(windowTitle, forKey: .windowTitle)  // null when the window has no title
        try c.encode(width, forKey: .width)
        try c.encode(height, forKey: .height)
        try c.encode(ms, forKey: .ms)
    }
}

/// Maps ScreenCaptureKit's "user declined" error to exit code 3.
func classify(_ error: any Error) -> Failure {
    let e = error as NSError
    if e.domain == SCStreamErrorDomain && e.code == SCStreamError.Code.userDeclined.rawValue { return .permission }
    return Failure(code: 1, message: e.localizedDescription)
}

/// The front window of `pid`: layer 0, on screen, at least half the area of that app's largest such window.
/// Front-to-back order comes from the window server; if it's unavailable, the largest window wins.
func frontWindow(pid: pid_t) async throws(Failure) -> SCWindow {
    let content: SCShareableContent
    do {
        content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
    } catch {
        throw classify(error)
    }
    let area = { (w: SCWindow) in w.frame.width * w.frame.height }
    let candidates = content.windows.filter {
        $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.isOnScreen
            && $0.frame.width >= 50 && $0.frame.height >= 50
    }
    guard let largest = candidates.max(by: { area($0) < area($1) }) else {
        throw Failure(code: 2, message: "no on-screen window for pid \(pid)")
    }
    let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
    let order = (info as? [[String: Any]] ?? []).compactMap { $0[kCGWindowNumber as String] as? CGWindowID }
    let big = candidates.filter { area($0) >= area(largest) / 2 }
    for id in order { if let w = big.first(where: { $0.windowID == id }) { return w } }
    return largest
}

func capture(_ window: SCWindow) async throws(Failure) -> CGImage {
    let filter = SCContentFilter(desktopIndependentWindow: window)
    let rect = filter.contentRect.isEmpty ? window.frame : filter.contentRect
    let scale = filter.pointPixelScale > 0 ? CGFloat(filter.pointPixelScale) : 2
    let config = SCStreamConfiguration()
    config.width = Int((rect.width * scale).rounded())
    config.height = Int((rect.height * scale).rounded())
    config.captureResolution = .best
    config.showsCursor = false
    config.ignoreShadowsSingleWindow = true
    do {
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    } catch {
        throw classify(error)
    }
}

struct Line {
    var top: CGFloat  // vertical span of the line's first (topmost) observation, top-left origin
    var bottom: CGFloat
    var items: [(x: CGFloat, text: String)]
}

/// Text in reading order: lines top to bottom, observations that overlap vertically joined left to right.
func recognize(_ image: CGImage, excludeBottom: Double) throws(Failure) -> String {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = true
    request.automaticallyDetectsLanguage = true
    do {
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
    } catch {
        throw Failure(code: 1, message: "text recognition failed: \(error.localizedDescription)")
    }
    // Vision boxes are normalised with a bottom-left origin.
    let boxes = (request.results ?? []).compactMap { obs -> (CGRect, String)? in
        guard let text = obs.topCandidates(1).first?.string, obs.boundingBox.maxY > excludeBottom else { return nil }
        let b = obs.boundingBox
        return (CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height), text)
    }.sorted { ($0.0.minY, $0.0.minX) < ($1.0.minY, $1.0.minX) }

    var lines: [Line] = []
    for (box, text) in boxes {
        if let last = lines.last {
            let overlap = min(last.bottom, box.maxY) - max(last.top, box.minY)
            if overlap > 0.5 * min(last.bottom - last.top, box.height) {
                lines[lines.count - 1].items.append((box.minX, text))
                continue
            }
        }
        lines.append(Line(top: box.minY, bottom: box.maxY, items: [(box.minX, text)]))
    }
    return lines.map { $0.items.sorted { $0.x < $1.x }.map(\.text).joined(separator: " ") }
        .joined(separator: "\n")
}

func loadImage(_ path: String) throws(Failure) -> CGImage {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
        let image = CGImageSourceCreateImageAtIndex(src, 0, nil)
    else { throw Failure(code: 1, message: "can't read image \(path)") }
    return image
}

/// The last `n` characters, starting at a line boundary when the cut falls mid-line.
func tail(_ s: String, _ n: Int) -> String {
    guard n > 0, s.count > n else { return s }
    let cut = s.index(s.endIndex, offsetBy: -n)
    var kept = s[cut...]
    if s[s.index(before: cut)] != "\n", let nl = kept.firstIndex(of: "\n") {
        kept = kept[kept.index(after: nl)...]
    }
    return String(kept)
}

@main
struct PromptRevisionOCR {
    static func main() async {
        let start = ContinuousClock.now
        do {
            let opts = try Options(Array(CommandLine.arguments.dropFirst()))
            let image: CGImage
            var title: String?
            if let path = opts.imagePath {
                image = try loadImage(path)
            } else {
                // Check without prompting; ScreenCaptureKit would show the system prompt instead.
                guard CGPreflightScreenCaptureAccess() else { throw Failure.permission }
                let window = try await frontWindow(pid: opts.pid)
                image = try await capture(window)
                title = window.title
            }
            let text = tail(try recognize(image, excludeBottom: opts.excludeBottom), opts.maxChars)
            if opts.json {
                let d = start.duration(to: .now).components
                let ms = Int(d.seconds * 1000 + d.attoseconds / 1_000_000_000_000_000)
                let out = Output(text: text, windowTitle: title, width: image.width, height: image.height, ms: ms)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                FileHandle.standardOutput.write(try encoder.encode(out) + Data("\n".utf8))
            } else if !text.isEmpty {
                print(text)
            }
            exit(0)
        } catch let f as Failure {
            FileHandle.standardError.write(Data("prompt-revision-ocr: \(f.message)\n".utf8))
            exit(f.code)
        } catch {
            FileHandle.standardError.write(Data("prompt-revision-ocr: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
