import CoreGraphics
import Darwin
import Foundation
import ImageIO
import TerminalDeckNativeCore

/// The picture itself in the answer of a screenshot tool, for a caller that cannot open a path on this Mac: a connected
/// agent (a key, also through the relay) or a session on another computer. (26 Dec: "Pictures never arrive".)
///
/// A session on this Mac keeps the plain answer: it opens the path. files.read of a picture gives it to every caller.
enum BackendDeckCoreAnswerPicture {
    static let tools: Set<String> = ["devices.screenshot", "browser.screenshot", "devices.steps"]
    static let longestSide = 1_280, sides = 200...2_560
    /// Before base64, which makes it a third larger: under 1 MB in the answer, all pieces together. The app's door and
    /// the relay on Cloudflare each let 8 MB through (`BackendRelayPacketCodec.maximumMCPResponseBytes`).
    static let maximumBytes = 700 * 1_024
    /// A long page is cut into pieces of this width instead of becoming a strip nobody can read.
    static let readableWidth = 1_000, mostPieces = 4

    struct Picture: Sendable {
        let jpeg: Data
        let width: Int, height: Int
        let fullWidth: Int, fullHeight: Int
        var smaller: Bool { width != fullWidth || height != fullHeight }
    }
    struct Pieces: Sendable {
        let pictures: [Picture]
        /// How many pixels from the top of the full picture the pieces show.
        let shownHeight: Int
    }

    static func isWanted(tool: String, answer: NativeRPCValue, caller: BackendDeckCoreSecurityCaller) -> Bool {
        if tool == "files.read" { return answer["kind"].string == "picture" }
        guard tools.contains(tool) else { return false }
        switch caller.kind {
        case .key, .remote: return true
        case .session: return caller.machineID?.isEmpty == false
        case .local: return false
        }
    }

    /// The tool's own answer with a note that fits it, and the MCP picture blocks (none when no picture could be made).
    static func added(to value: NativeRPCValue, tool: String, arguments: NativeRPCValue) async -> (value: NativeRPCValue, pictures: [NativeRPCValue]) {
        let file = tool == "files.read"
        guard let path = value[file ? "file" : "path"].string else { return (value, []) }
        if value["format"].string == "pdf" {
            return (value.setting("note", .string("The PDF is saved on the Mac at this path. files_read with this path hands it over in parts; leave format out to get the page as a picture.")), [])
        }
        let side = arguments["maxSide"].number.map { Int(min(max($0, Double(sides.lowerBound)), Double(sides.upperBound))) } ?? longestSide
        let longPage = value["fullPage"].bool == true
        // Decoding and shrinking a full-resolution picture takes a moment; it must not hold up the door's other calls.
        let made = await Task.detached(priority: .userInitiated) { () -> Pieces? in
            guard let source = file ? sourceWithoutLinks(path) : source(path) else { return nil }
            return pieces(source, longest: side, longPage: longPage)
        }.value
        let full = file ? "Ask again with part 1 to get the file as it is, in parts."
            : "The path is where the full picture is saved on the Mac; files_read with this path hands the file over."
        guard let made, let first = made.pictures.first else {
            return (value.setting("note", .string("The picture is saved on the Mac, but it could not be put into this answer. " + full)), [])
        }
        let blocks = made.pictures.map { NativeRPCValue.object([.init("type", .string("image")), .init("data", .string($0.jpeg.base64EncodedString())), .init("mimeType", .string("image/jpeg"))]) }
        var answer = value
        if made.pictures.count > 1 {
            answer = answer.setting("pictureSent", .object([.init("width", .number(Double(first.width))), .init("height", .number(Double(made.pictures.reduce(0) { $0 + $1.height }))),
                                                            .init("pieces", .number(Double(blocks.count)))]))
            let left = first.fullHeight - made.shownHeight
            return (answer.setting("note", .string("The picture is long, so it is in this answer in \(blocks.count) pieces from top to bottom, each \(first.width) pixels wide, from \(first.fullWidth) x \(first.fullHeight). "
                + (left > 0 ? "Left out: the lowest \(left) of its \(first.fullHeight) pixels" + (file ? ". " : "; to see them, scroll there or name one element with selector. ") : "Nothing is left out. ") + full)), blocks)
        }
        if first.smaller {
            answer = answer.setting("pictureSent", .object([.init("width", .number(Double(first.width))), .init("height", .number(Double(first.height)))]))
        }
        return (answer.setting("note", .string("The picture is in this answer, \(first.width) x \(first.height) pixels"
            + (first.smaller ? ", made smaller from \(first.fullWidth) x \(first.fullHeight)" : "") + ". " + full)), blocks)
    }

    private static var unread: CFDictionary { [kCGImageSourceShouldCache: false] as CFDictionary }
    private static func source(_ path: String) -> CGImageSource? {
        path.hasPrefix("/") ? CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, unread) : nil
    }
    /// files.read checked the real path; a link put anywhere into it since then is refused by the open itself.
    private static func sourceWithoutLinks(_ path: String) -> CGImageSource? {
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        guard URL(fileURLWithPath: String(cString: real)).standardizedFileURL.path == path else { return nil }
        let fd = open(real, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        guard let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: true).readToEnd() else { return nil }
        return CGImageSourceCreateWithData(data as CFData, unread)
    }

    /// The file as one JPEG within both limits, never enlarged.
    static func read(_ path: String, longest: Int = longestSide) -> Picture? { source(path).flatMap { whole($0, longest: longest) } }

    private static func size(_ source: CGImageSource) -> (width: Int, height: Int)? {
        guard let facts = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (facts[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (facts[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, width > 0, height > 0 else { return nil }
        // A photo that lies on its side is turned upright below.
        let turned = ((facts[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1) >= 5
        return turned ? (height, width) : (width, height)
    }
    static func pieces(_ source: CGImageSource, longest: Int, longPage: Bool) -> Pieces? {
        guard let (width, height) = size(source) else { return nil }
        let readable = min(readableWidth, width, longest)
        // A phone's screen is a little over twice as high as wide and stays one picture.
        guard longPage || height > 3 * width, height > longest, width * longest / height < readable,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil), image.width == width, image.height == height else {
            return whole(source, longest: longest).map { .init(pictures: [$0], shownHeight: height) }
        }
        let tile = max(1, longest * width / readable), count = min(mostPieces, (height + tile - 1) / tile)
        var made: [Picture] = []
        for index in 0..<count {
            let top = index * tile, rows = min(tile, height - top)
            guard let cut = image.cropping(to: CGRect(x: 0, y: top, width: width, height: rows)),
                  let flat = onWhite(cut, width: readable, height: max(1, rows * readable / width)) else { return nil }
            var jpeg: Data?
            for quality in [0.8, 0.6, 0.4, 0.25, 0.1] {
                guard let data = encoded(flat, quality: quality) else { return nil }
                jpeg = data
                if data.count <= maximumBytes / count { break }
            }
            guard let jpeg else { return nil }
            made.append(.init(jpeg: jpeg, width: flat.width, height: flat.height, fullWidth: width, fullHeight: height))
        }
        return .init(pictures: made, shownHeight: min(height, count * tile))
    }
    private static func whole(_ source: CGImageSource, longest: Int) -> Picture? {
        guard let (width, height) = size(source) else { return nil }
        for side in [longest, longest * 3 / 4, longest / 2, longest / 4] {
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                            kCGImageSourceThumbnailMaxPixelSize: min(side, max(width, height))]
            guard let small = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  let flat = onWhite(small, width: small.width, height: small.height) else { return nil }
            for quality in [0.8, 0.6, 0.4] {
                guard let data = encoded(flat, quality: quality) else { return nil }
                if data.count <= maximumBytes { return .init(jpeg: data, width: flat.width, height: flat.height, fullWidth: width, fullHeight: height) }
            }
        }
        return nil
    }
    private static func encoded(_ image: CGImage, quality: Double) -> Data? {
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? out as Data : nil
    }

    /// JPEG has no transparency: what is see-through in the PNG (a window's corners) becomes white, not black.
    private static func onWhite(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(canvas)
        context.interpolationQuality = .high
        context.draw(image, in: canvas)
        return context.makeImage()
    }
}
