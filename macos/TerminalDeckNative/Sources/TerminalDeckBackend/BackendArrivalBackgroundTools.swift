import Foundation
import TerminalDeckNativeCore

/// L2g registers this contribution on the existing deck-tools door. Construction opens no endpoint.
/// The progress-tool owner delegates projects/devices reads to discoveryReply; it owns those common tool ids.
public enum BackendArrivalBackgroundTools {
  public static func definitions() throws -> [BackendMCPTool] {
    let empty = try NativeRPCValue.parseJSON(Data(#"{"type":"object","properties":{},"additionalProperties":false}"#.utf8))
    let run = try NativeRPCValue.parseJSON(Data(#"{"type":"object","properties":{"itemId":{"type":"string"},"requestId":{"type":"string","format":"uuid"}},"required":["itemId","requestId"],"additionalProperties":false}"#.utf8))
    return [
      try .init(id: "cloud.arrival.background", wireName: "cloud_arrival_background",
                description: "List portable background definitions without starting them.", inputSchema: empty, tier: .read),
      try .init(id: "cloud.arrival.servers", wireName: "cloud_arrival_servers",
                description: "List server definitions without credentials.", inputSchema: empty, tier: .read),
      try .init(id: "cloud.arrival.background_start", wireName: "cloud_arrival_background_start",
                description: "Start a background item using its existing management approval.", inputSchema: run, tier: .alter)
    ]
  }

  public static func register(on server: BackendNativeMCPServer, ownerID: String,
                              discovery: BackendArrivalDiscovery, background: BackendArrivalBackground) async throws {
    let contributions: [(BackendMCPTool, BackendNativeMCPServer.Handler)] = try definitions().map { spec in
      (spec, { (context: BackendMCPCallContext, arguments: NativeRPCValue) async throws -> BackendMCPToolReply in
        guard !context.cancellation.isCancelled else { throw CancellationError() }
        let task = Task {
          try await invoke(spec.id, arguments: arguments, discovery: discovery, background: background)
        }
        let observer = context.cancellation.observe { task.cancel() }
        defer { context.cancellation.removeObserver(observer) }
        do {
          return try await withTaskCancellationHandler {
            BackendMCPToolReply.value(try await task.value)
          } onCancel: {
            task.cancel()
          }
        } catch is CancellationError { throw CancellationError() }
        catch {
          // Provider/secret/launch failures can contain command/environment values. Never echo underlying errors.
          return .failure("The arrival action could not be completed.")
        }
      })
    }
    try await server.replaceTools(ownerID: ownerID, tools: contributions)
  }

  public static func invoke(_ id: String, arguments: NativeRPCValue, discovery: BackendArrivalDiscovery,
                            background: BackendArrivalBackground) async throws -> NativeRPCValue {
    let allowed: Set<String>
    switch id {
    case "cloud.arrival.background", "cloud.arrival.servers": allowed = []
    case "cloud.arrival.background_start": allowed = ["itemId", "requestId"]
    default: throw BackendArrivalBackgroundFailure.invalidDefinition
    }
    guard let fields = arguments.fields, Set(fields.map(\.key)).count == fields.count,
          fields.allSatisfy({ allowed.contains($0.key) }) else {
      throw BackendArrivalBackgroundFailure.invalidDefinition
    }
    switch id {
    case "cloud.arrival.background":
      let items = try await background.capture()
      return .object([.init("items", .array(items.map { definition in
        .object([.init("itemId", .string(definition.itemId)), .init("name", .string(definition.name)),
                 .init("platform", .string(definition.platform)), .init("autostart", .bool(false))])
      }))])
    case "cloud.arrival.servers":
      // The owner can retain arbitrary portable settings; the read tool intentionally returns only safe identity.
      let servers = try await discovery.servers()
      return .object([.init("servers", .array(servers.map { server in
        .object([.init("serverId", .string(server.serverId)), .init("name", .string(server.name)),
                 .init("host", .string(server.host)), .init("port", .number(Double(server.port)))])
      }))])
    case "cloud.arrival.background_start":
      guard let item = arguments["itemId"].string, !item.isEmpty,
            let request = arguments["requestId"].string, UUID(uuidString: request) != nil else {
        throw BackendArrivalBackgroundFailure.invalidDefinition
      }
      let result = try await background.runHere(itemId: item, requestId: request)
      switch result {
      case .running(let runId):
        return .object([.init("itemId", .string(item)), .init("state", .string("running")), .init("runId", .string(runId))])
      case .waiting(let reason):
        return .object([.init("itemId", .string(item)), .init("state", .string("waiting")), .init("reason", .string(reason.rawValue))])
      }
    default: throw BackendArrivalBackgroundFailure.invalidDefinition
    }
  }

  /// For the common read tool owner's existing caller scope; local absolute locations never enter its answer.
  public static func discoveryReply(for id: String, discovery: BackendArrivalDiscovery) async throws -> NativeRPCValue {
    switch id {
    case "cloud.arrival.projects":
      let projects = try await discovery.projects()
      return .object([.init("projects", try value(projects.records)), .init("scanComplete", .bool(projects.scanComplete))])
    case "cloud.arrival.devices":
      let devices = try await discovery.devices()
      return .object([.init("devices", try value(devices))])
    default: throw BackendArrivalBackgroundFailure.invalidDefinition
    }
  }

  private static func value<T: Encodable>(_ value: T) throws -> NativeRPCValue {
    try NativeRPCValue.parseJSON(CloudWire.canonical(value))
  }
}
