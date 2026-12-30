import Foundation
import Testing
@testable import TerminalDeckNativeCore

struct MigrationGraphCostTests {
  @Test func indexedAncestryStillRefusesCyclesAcrossSavedIncomingAndSnapshotEdges() throws {
    let f = CloudSyncTests(), root = try f.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try f.makeStore(root)
    let a = UUID().uuidString.lowercased(), b = UUID().uuidString.lowercased(), c = UUID().uuidString.lowercased()
    try store.remember([f.op(id: a, parents: [b])])
    #expect(throws: CloudFailure.invalidRequest) { try store.checkIdentity([f.op(id: b, parents: [a])]) }
    #expect(throws: CloudFailure.invalidRequest) { try store.checkIdentity([f.op(id: b, parents: [c]), f.op(id: c, parents: [a])]) }
    #expect(throws: CloudFailure.invalidRequest) { try store.checkIdentity([f.op(id: b, parents: [c]), f.op(id: c, parents: [b])]) }
    try store.execute("INSERT INTO snapshot_links(snapshotId,child,parent) VALUES (?,?,?)", [Data("fixture".utf8), Data(c.utf8), Data(a.utf8)])
    #expect(throws: CloudFailure.invalidRequest) { try store.checkIdentity([f.op(id: b, parents: [c])], snapshot: "fixture") }
    try store.checkIdentity([f.op(id: b, parents: [])])
    // A failed probe leaves no saved links behind and cannot poison a later valid record.
    try store.remember([f.op(id: b)])
    #expect(try store.operations().count == 2)
  }
}
