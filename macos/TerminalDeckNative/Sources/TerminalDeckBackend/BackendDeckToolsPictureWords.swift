import Foundation
import TerminalDeckNativeCore

/// What devices.screenshot says and takes since its picture travels in the answer (26 Dec 2026). Kept beside the
/// extracted catalogue, which holds every machine tool in one line.
enum BackendDeckToolsPictureWords {
    static let description = "A full-resolution PNG of the device’s screen, saved in the Pictures folder of the computer running this app. A connected agent gets the picture itself in the answer, made smaller (maxSide), with the path of the full one, which files.read hands over. A session on this Mac gets the path and the size in pixels, and opens the file. To decide what to tap, devices.tree or devices.find give names and positions."
    static let index = "Photograph a device’s screen: the picture in the answer for a connected agent, the path of the full PNG for a session on this Mac."
    static let maxSide = "The longest side in pixels of the picture in the answer, 200 to 2560. Default 1280. The saved PNG stays full size."

    static func applied(to row: NativeRPCValue) -> NativeRPCValue {
        guard row["id"].string == "devices.screenshot" else { return row }
        let schema = row["inputSchema"]
        let side = NativeRPCValue.object([.init("type", .string("integer")), .init("description", .string(maxSide))])
        return row.setting("description", .string(description)).setting("index", .string(index))
            .setting("inputSchema", schema.setting("properties", schema["properties"].setting("maxSide", side)))
    }
}
