import Foundation

/// A JavaScript world isolates globals, not cookies or the person's sign-in.
/// Powerful page controls therefore require a separate, temporary website store.
public enum BrowserAutomationPolicy {
    /// 26 Dec: `agentWindow`: a connected agent opened this window. The page's questions, its console, its size and light
    /// or dark work there with his sign-ins. `thisMac`: the page is served by this Mac itself; only then also scripts, the
    /// request log and storage. Everything else still needs the separate store.
    public static func refusal(operation: String, arguments: NativeRPCValue, isolated: Bool,
                               agentWindow: Bool = false, thisMac: Bool = false) -> String? {
        if operation == "permissions", ["camera", "microphone"].contains(where: { arguments[$0].string == "allow" }) {
            return "Only the person can allow the camera or microphone on the tab. Use ask or deny."
        }
        if operation == "route" {
            for mock in arguments["mock"].elements ?? [] where !mock["status"].isNullish {
                guard let raw = mock["status"].number, let status = Int(exactly: raw), (200...599).contains(status) else {
                    return "A mocked response status must be a whole number from 200 to 599."
                }
            }
        }
        let needsIsolation: Bool
        switch operation {
        case "evaluate", "storage", "route", "requests", "console", "dialogs", "emulate": needsIsolation = true
        case "wait": needsIsolation = arguments["for"].string == "function"
        default: needsIsolation = false
        }
        if needsIsolation && !isolated && agentWindow {
            switch operation {
            case "dialogs", "console": return nil
            case "emulate":
                if ["locale", "timezone", "geolocation"].allSatisfy({ arguments[$0].isNullish }) { return nil }
                return "Language, time zone and place need an isolated window (browser_open with newWindow and isolate: true). Screen size and light or dark work here."
            case "evaluate", "requests", "storage", "wait":
                if thisMac { return nil }
                return "On a window that has the person's sign-ins this works only for a page of this Mac itself (localhost or 127.0.0.1). For this address use browser_open with newWindow and isolate: true."
            default: break
            }
        }
        if needsIsolation && !isolated {
            return "This control needs an isolated browser tab, so it cannot use the person's saved sign-ins or storage. Open a new window with isolate: true; sessions can use only their own windows."
        }
        return nil
    }
}
