import Foundation
import TerminalDeckNativeCore

/// devices_open with create: a fresh iOS Simulator for whoever asks, named after them so the person knows whose it is.
public struct BackendAppDeviceCreate: Sendable {
    public struct Order: Sendable, Equatable {
        /// Whose it is: the first word(s) of its name.
        public let owner: String
        /// "iPhone 18 Pro", and "iOS 27.3" or "27.3"; nil: the newest iPhone and the newest system.
        public let model: String?, system: String?
        public init(owner: String, model: String? = nil, system: String? = nil) { self.owner = owner; self.model = model; self.system = system }
    }
    typealias S = BackendDeckToolsMachinesShared
    static let leastFree: Int64 = 15 * 1_000_000_000

    struct Choice: Equatable { let model: String, modelID: String, system: String, systemID: String }

    /// `simctl list -j runtimes`: the newest system that fits, and in it the model asked for or its newest iPhone.
    static func choose(_ json: NativeRPCValue, model: String?, system: String?) throws -> Choice {
        func number(_ row: NativeRPCValue) -> [Int] { (row["version"].string ?? "").split(separator: ".").map { Int($0) ?? 0 } }
        let systems = (json["runtimes"].elements ?? [])
            .filter { $0["isAvailable"].bool == true && ($0["name"].string ?? "").hasPrefix("iOS") }
            .sorted { number($1).lexicographicallyPrecedes(number($0)) }
        guard !systems.isEmpty else { throw S.refused("No iOS system for simulators is installed on this Mac. Xcode › Settings › Components installs one.") }
        func names(_ rows: [NativeRPCValue]) -> String { rows.compactMap { $0["name"].string }.joined(separator: ", ") }
        var fitting = systems
        if let system {
            let wanted = system.lowercased().replacingOccurrences(of: "ios", with: "").trimmingCharacters(in: .whitespaces)
            fitting = systems.filter { let version = $0["version"].string ?? ""; return version == wanted || version.hasPrefix(wanted + ".") }
            guard !wanted.isEmpty, !fitting.isEmpty else { throw S.refused("\(system) is not installed here. Installed: \(names(systems)).") }
        }
        for row in fitting {
            let models = row["supportedDeviceTypes"].elements ?? []
            let found = model == nil ? models.first { ($0["name"].string ?? "").hasPrefix("iPhone") }
                : models.first { ($0["name"].string ?? "").lowercased() == model?.lowercased() }
            if let found, let name = found["name"].string, let modelID = found["identifier"].string,
               let systemName = row["name"].string, let systemID = row["identifier"].string {
                return .init(model: name, modelID: modelID, system: systemName, systemID: systemID)
            }
        }
        throw S.refused("There is no \(model ?? "iPhone") for \(names(fitting)). There is: \(names(fitting.first?["supportedDeviceTypes"].elements ?? [])).")
    }
    /// "Claude iPhone 18 Pro", and "… 2" when there is one already.
    static func name(_ owner: String, _ model: String, among names: Set<String>) -> String {
        let plain = (owner.trimmingCharacters(in: .whitespacesAndNewlines) + " " + model).trimmingCharacters(in: .whitespaces)
        var name = plain, number = 2
        while names.contains(name) { name = "\(plain) \(number)"; number += 1 }
        return name
    }
}

extension BackendAppDeviceManager {
    func create(_ order: BackendAppDeviceCreate.Order) async throws -> NativeRPCValue {
        typealias S = BackendDeckToolsMachinesShared
        let free = ((try? FileManager.default.attributesOfFileSystem(forPath: platform.home))?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        guard free >= BackendAppDeviceCreate.leastFree else {
            throw S.refused("A new simulator needs room: 15 GB must stay free on this Mac, and \(free / 1_000_000_000) GB is free. Use one of the devices in devices_list.")
        }
        let listed = await platform.run(BackendAppDeviceApps.xcrun, ["simctl", "list", "-j", "runtimes"], 30_000)
        guard listed.ok, let json = try? NativeRPCValue.parseJSON(Data(listed.stdout.utf8)) else {
            throw NativeRPCError(code: "device-fault", message: "The simulators' systems could not be read. " + BackendAppDeviceApps.reason(listed))
        }
        let choice = try BackendAppDeviceCreate.choose(json, model: order.model, system: order.system)
        let names = Set((await list(refresh: true)["devices"].elements ?? []).compactMap { $0["name"].string })
        let name = BackendAppDeviceCreate.name(order.owner, choice.model, among: names)
        let made = await platform.run(BackendAppDeviceApps.xcrun, ["simctl", "create", name, choice.modelID, choice.systemID], 60_000)
        let udid = made.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard made.ok, UUID(uuidString: udid) != nil else {
            throw NativeRPCError(code: "device-fault", message: "The simulator could not be made. " + BackendAppDeviceApps.reason(made))
        }
        await relist()
        return .object([.init("id", .string("ios:" + udid)), .init("name", .string(name)), .init("model", .string(choice.model)), .init("system", .string(choice.system))])
    }
}
