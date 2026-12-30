@preconcurrency import Carbon.HIToolbox
import CoreServices
import Foundation

/// Where a letter sits on this Mac's keyboard. macOS turns a key number into a letter with the layout in use, so a
/// shortcut must press the key that makes the letter THERE: key 0 is A on a US keyboard and Q on a French one, where ⌘A
/// sent as key 0 quits the app in front. Digits keep their key: the row is the same everywhere, only Shift differs.
enum BackendMacKeyLayout {
    /// The key for a letter in the layout in use, or nil for anything but a letter. A layout without Latin letters
    /// (Russian outside ⌘) is followed by the Latin one macOS itself uses beside it. Text Input Sources answer only on
    /// the main thread; nothing there ever waits for a phone's input lane.
    static func code(for name: String, command: Bool) -> CGKeyCode? {
        guard isLetter(name) else { return nil }
        let layouts = Thread.isMainThread ? inUse() : DispatchQueue.main.sync { inUse() }
        return layouts.lazy.compactMap { code(for: name, command: command, layout: $0) }.first
    }

    /// The same for one layout's own data (pure: tested with a French and a German one).
    static func code(for name: String, command: Bool, layout: Data) -> CGKeyCode? {
        guard isLetter(name) else { return nil }
        // Some layouts have other letters while ⌘ is held (Dvorak - QWERTY ⌘), so the key is looked up as it is pressed.
        let modifiers = command ? UInt32((cmdKey >> 8) & 0xFF) : 0
        return layout.withUnsafeBytes { bytes -> CGKeyCode? in
            guard let keys = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return nil }
            for code in UInt16(0)..<128 {
                var dead: UInt32 = 0, length = 0
                var units = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(keys, code, UInt16(kUCKeyActionDown), modifiers, UInt32(LMGetKbdType()),
                    OptionBits(1 << kUCKeyTranslateNoDeadKeysBit), &dead, units.count, &length, &units)
                if status == noErr, length > 0, String(utf16CodeUnits: units, count: length).lowercased() == name { return code }
            }
            return nil
        }
    }

    static func data(_ source: TISInputSource) -> Data? {
        guard let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        return Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
    }

    private static func inUse() -> [Data] {
        [TISCopyCurrentKeyboardLayoutInputSource(), TISCopyCurrentASCIICapableKeyboardLayoutInputSource()]
            .compactMap { $0?.takeRetainedValue() }.compactMap(data)
    }

    private static func isLetter(_ name: String) -> Bool { name.utf8.count == 1 && name.utf8.allSatisfy { (97...122).contains($0) } }
}
