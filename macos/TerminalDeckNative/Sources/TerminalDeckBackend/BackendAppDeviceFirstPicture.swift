import CoreGraphics
import Foundation
import ImageIO

/// 31 Dec 2026: "started" means that the simulator shows its screen. The system calls one started while it still shows
/// the start picture (the Apple logo), and under load one can come up without any screen at all (26 Dec, simctl: "Device
/// does not have a 'default' display port"): that one was listed as running and showed nothing.
enum BackendAppDeviceFirstPicture: Equatable {
    case shown, startPicture, noScreen, unread

    /// How long a start waits for the screen, and how often it looks.
    static let waitSeconds: Double = 30
    static let everyMilliseconds = 700
    /// Looks without a picture for another reason before it is left at that: the start itself was fine.
    static let unreadLooks = 3

    static func of(_ picture: Data?, errors: String) -> Self {
        if errors.range(of: #"does not have a.*display"#, options: [.regularExpression, .caseInsensitive]) != nil { return .noScreen }
        guard let picture, let share = oneColour(picture) else { return .unread }
        return share > 0.92 ? .startPicture : .shown
    }
    /// How much of the picture has the colour of its upper middle: nearly all of it on the start picture, a small mark
    /// on black or white. A home screen has its wallpaper and icons.
    static func oneColour(_ picture: Data) -> Double? {
        guard let source = CGImageSourceCreateWithData(picture as CFData, nil),
              let small = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 96] as CFDictionary)
        else { return nil }
        let width = small.width, height = small.height
        guard width > 0, height > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(small, in: CGRect(x: 0, y: 0, width: width, height: height)); return true
        }
        guard drawn else { return nil }
        let base = ((height / 8) * width + width / 2) * 4
        var same = 0
        for at in stride(from: 0, to: pixels.count, by: 4)
        where (0..<3).allSatisfy({ abs(Int(pixels[at + $0]) - Int(pixels[base + $0])) <= 12 }) { same += 1 }
        return Double(same) / Double(width * height)
    }
}

extension BackendAppDevicePlatform {
    /// One look at a simulator's screen.
    func pictureNow(_ udid: String, timeout: Int) async -> BackendAppDeviceFirstPicture {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("td-start-\(UUID().uuidString).jpeg")
        defer { try? FileManager.default.removeItem(at: file) }
        let out = await run("/usr/bin/xcrun", ["simctl", "io", udid, "screenshot", "--type=jpeg", file.path], timeout)
        return .of(out.ok ? try? Data(contentsOf: file) : nil, errors: out.ok ? "" : out.stderr)
    }
    /// Waits until a simulator that has just started shows its screen; `.startPicture` when it still does not at the end.
    func firstPicture(_ udid: String, within seconds: Double = BackendAppDeviceFirstPicture.waitSeconds) async -> BackendAppDeviceFirstPicture {
        let end = Date().addingTimeInterval(seconds)
        var unread = 0, last = BackendAppDeviceFirstPicture.unread
        while !Task.isCancelled {
            last = await pictureNow(udid, timeout: 15_000)
            if last == .unread { unread += 1 }
            if last == .shown || last == .noScreen || unread >= BackendAppDeviceFirstPicture.unreadLooks || Date() >= end { break }
            try? await Task.sleep(for: .milliseconds(BackendAppDeviceFirstPicture.everyMilliseconds))
        }
        return last
    }
}

/// 31 Dec 2026: the list never calls a simulator without a screen running, whoever started it. The system says "Booted"
/// for it all the same, so each one is looked at once per start; only one without a screen is looked at again in every
/// read. It is never shut down or restarted here.
actor BackendAppDeviceScreens {
    /// The state and the words of a simulator that is on and has no screen.
    static let state = "offline"
    static let note = "It is running without a screen. Shut it down and start it again."
    private struct Seen { let start: Date?; var looks = 0; var settled = false }
    private var seen: [String: Seen] = [:]

    func checked(_ simulators: [BackendAppDeviceDiskSimulator], platform: BackendAppDevicePlatform) async -> [BackendAppDeviceDiskSimulator] {
        let on = Set(simulators.filter { $0.state == "ready" }.map(\.udid))
        seen = seen.filter { on.contains($0.key) }
        var ask: [String] = []
        for udid in on {
            // CoreSimulator writes this file anew at every start.
            let file = URL(fileURLWithPath: BackendAppDeviceListWatch.Roots(home: platform.home).simulators).appendingPathComponent(udid + "/device.plist")
            let start = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
            if seen[udid] == nil || seen[udid]?.start != start { seen[udid] = Seen(start: start) }
            if seen[udid]?.settled == false { ask.append(udid) }
        }
        guard !ask.isEmpty else { return simulators }
        var states: [String: String] = [:]
        await withTaskGroup(of: (String, BackendAppDeviceFirstPicture, String).self) { group in
            for udid in ask {
                group.addTask {
                    let picture = await platform.pictureNow(udid, timeout: 5_000)
                    guard picture == .noScreen else { return (udid, picture, "ready") }
                    // A screen can also be missing for a moment while it starts: this ends at once when the start is over.
                    let start = await platform.run("/usr/bin/xcrun", ["simctl", "bootstatus", udid], 3_000)
                    return (udid, picture, start.killed ? "booting" : Self.state)
                }
            }
            for await (udid, picture, state) in group {
                states[udid] = state
                seen[udid]?.looks += 1
                if picture == .shown || picture == .startPicture { seen[udid]?.settled = true }
                if picture == .unread, (seen[udid]?.looks ?? 0) >= BackendAppDeviceFirstPicture.unreadLooks { seen[udid]?.settled = true }
            }
        }
        return simulators.map { .init(udid: $0.udid, name: $0.name, runtime: $0.runtime, state: states[$0.udid] ?? $0.state) }
    }
}
