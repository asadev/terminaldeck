import Foundation
import TerminalDeckNativeCore

/// 26 Dec: how long an answer may take on the road through the relay. Claude waits 60 seconds for a connector to start
/// answering a request (code.claude.com/docs/en/mcp, "Time limits on MCP tool calls"); the relay itself waits 150. A
/// later answer reaches nobody, and the news in it counts as delivered. So a call that came through the relay is
/// answered after 50 seconds at most: a waiting tool waits no longer, any other tool answers "still running" then.
/// Calls made on this Mac keep their own, longer limits.
public enum BackendMCPRoad {
    public static let seconds: Double = 50
    /// A waiting tool whose name does not say "wait" is under the call budget as well: it ends this much earlier.
    static let margin: Double = 5
    /// Set by `answerRelayMarked` only: the milliseconds the relay held the call while the app was restarting.
    static let heldHeader = "x-td-held-ms"

    /// What is left of the 50 seconds for a call the relay held; never under 10, so quick work still gets done.
    static func seconds(held: String?) -> Double {
        let held = held.flatMap(Double.init).map { $0.isFinite ? max($0, 0) / 1000 : 0 } ?? 0
        return max(10, (seconds - held).rounded(.down))
    }

    private struct Wait { let argument: String; let usual: Double }
    /// The tools that wait: their argument in seconds, and how long they wait when it is left out.
    private static let waits: [String: Wait] = [
        "sessions_wait": .init(argument: "timeoutSeconds", usual: 40),
        "notifications_wait": .init(argument: "timeoutSeconds", usual: 45),
        "agents_work_wait": .init(argument: "timeoutSeconds", usual: 45),
        "lead_answer": .init(argument: "timeoutSeconds", usual: 80),
        "sessions_conversations": .init(argument: "timeoutSeconds", usual: 0),
        "fixed_check": .init(argument: "wait", usual: 45),
        "fixed_results": .init(argument: "wait", usual: 0),
        "machines_copilot": .init(argument: "waitSeconds", usual: 0),
    ]

    /// The tools that run another tool, whose own waiting time is inside their `arguments`.
    private static let runners: Set<String> = [BackendDeckCoreCatalogueDescribe.runWire, BackendDeckCoreCatalogueDescribe.lookWire]

    /// True for a waiting tool whose wait is capped here; any other one stays under the call budget on this road.
    static func capsWait(name: String, arguments: NativeRPCValue) -> Bool {
        let tool = name.replacingOccurrences(of: ".", with: "_")
        guard runners.contains(tool) else { return waits[tool] != nil }
        let inner = (arguments["name"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return waits[inner.replacingOccurrences(of: ".", with: "_")] != nil
    }

    /// The same arguments with a wait that fits the road; also inside tools_run and tools_look. Anything else is left as it came.
    static func capped(name: String, arguments: NativeRPCValue, road: Double) -> NativeRPCValue {
        let tool = name.replacingOccurrences(of: ".", with: "_")
        if runners.contains(tool) {
            guard let target = try? BackendDeckCoreCatalogueRunTarget.parse(arguments) else { return arguments }
            let inner = capped(name: target.name, arguments: target.arguments, road: road)
            return inner == target.arguments ? arguments : arguments.setting("arguments", inner)
        }
        guard let wait = waits[tool], arguments.isNullish || arguments.fields != nil else { return arguments }
        let most = tool.contains("wait") ? road : road - margin
        let given = arguments[wait.argument]
        guard given.isNullish ? wait.usual > most : (given.number ?? 0) > most else { return arguments }
        return (arguments.isNullish ? .object([]) : arguments).setting(wait.argument, .number(most))
    }
}
