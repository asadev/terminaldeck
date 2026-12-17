import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// 13 Dec 2026: the Mac's device signer refused every PUT, so the first Code backup with files (a PUT to /v1/transfers/…)
/// failed with invalidRequest before anything was sent, and that one record held every other record of this Mac.
@Suite("The device signer signs file uploads, and no other new method")
struct CloudSignerUploadTests {
    private struct NoNetwork: BackendCloudAccountHTTP {
        func send(_ request: BackendCloudAccountRequest) async throws -> BackendCloudAccountResponse { throw CloudFailure.unavailable }
    }
    /// The real signer with no saved device: a request that passes the method rule fails next, at the device, with gateClosed.
    private func signer() throws -> BackendCloudAccountIdentity {
        let base = try #require(URL(string: "https://signer.test/v1"))
        let configuration = try CloudAccountConfiguration(baseURL: base, issuer: "https://signer.test/auth/v1",
            websiteStartURL: try #require(URL(string: "https://signer.test/start")),
            storeAuthURL: try #require(URL(string: "https://signer.test/auth/v1")), publishableKey: "synthetic-public",
            deviceLabel: "Synthetic", appVersion: "test", environment: .fixture)
        return BackendCloudAccountIdentity(configuration: configuration, store: .init(
            read: { nil }, write: { _ in throw CloudFailure.unavailable }, remove: { throw CloudFailure.unavailable }), http: NoNetwork())
    }
    private func failure(_ method: String, _ path: String) async throws -> CloudFailure? {
        do {
            _ = try await signer().signRequest(method: method, pathAndQuery: path, body: Data(),
                                               timestamp: Int64(Date().timeIntervalSince1970 * 1000), requestId: UUID().uuidString)
            return nil
        } catch let failure as CloudFailure { return failure }
    }
    @Test func aFileUploadPassesTheMethodRule() async throws {
        #expect(try await failure("PUT", "/v1/transfers/t1/parts/1") == .gateClosed)
        #expect(try await failure("GET", "/v1/chats/head") == .gateClosed)
        #expect(try await failure("POST", "/v1/blobs") == .gateClosed)
    }
    @Test func otherPutsAndMethodsAreStillRefused() async throws {
        #expect(try await failure("PUT", "/v1/blobs/b1") == .invalidRequest)
        #expect(try await failure("DELETE", "/v1/transfers/t1") == .invalidRequest)
        #expect(try await failure("PUT", "/v2/transfers/t1") == .invalidRequest)
    }
}
