import Foundation
import Testing
import TerminalDeckNativeCore
import TerminalDeckBackend
@testable import TerminalDeckNative

/// Outside calls are injected; no real account, socket, filesystem owner or app is used.
@Suite("ArrivalE2LifecycleUITests")
struct ArrivalE2LifecycleUITests {
  @Test func helloDuringAttachmentSharesTheInitialDiscovery() async throws {
    let fixture = try Fixture(held: true)
    await fixture.coordinator.attach()
    await fixture.http.waitForRequests(1)
    await fixture.coordinator.event("hello")
    await fixture.http.release()
    #expect(try await fixture.composition.discover() == .legacy)
    #expect(await fixture.http.paths == ["/v1/arrival/capabilities"])
    await fixture.coordinator.stop()
  }

  @Test func helloAfterDiscoveryReusesTheAcceptedOffAnswer() async throws {
    let fixture = try Fixture()
    #expect(try await fixture.composition.discover() == .legacy)
    await fixture.coordinator.attach()
    await fixture.coordinator.event("hello")
    #expect(await fixture.http.paths.count == 1)
    await fixture.coordinator.stop()
  }

  @Test func aReconnectDuringDiscoveryQueuesOneRefresh() async throws {
    let fixture = try Fixture(held: true)
    await fixture.coordinator.event("hello")
    await fixture.http.waitForRequests(1)
    await fixture.coordinator.event("hello")
    await fixture.coordinator.event("hello")
    await fixture.http.release()
    await fixture.http.waitForRequests(2)
    #expect(await fixture.http.paths == ["/v1/arrival/capabilities", "/v1/arrival/capabilities"])
    await fixture.coordinator.stop()
  }

  @Test func serviceOffHintsDoNotConstructAnEngineOrReadContent() async throws {
    let made = Calls(), fixture = try Fixture(make: { _, _ in await made.increment(); throw CloudFailure.unavailable })
    #expect(try await fixture.composition.discover() == .legacy)
    await fixture.coordinator.event(Self.progress())
    await fixture.coordinator.event("arrival.changed")
    await fixture.coordinator.event("sources.ready")
    #expect(await made.count == 0)
    #expect(await fixture.http.paths == ["/v1/arrival/capabilities"])
    await fixture.coordinator.stop()
  }

  @Test func serviceOffDoesNotBecomeAnEmptyCatalogOnSourcesReady() async throws {
    let fixture = try Fixture()
    #expect(try await fixture.composition.discover() == .legacy)
    await fixture.coordinator.event("sources.ready")
    #expect(await fixture.composition.engine == nil)
    #expect(await fixture.composition.state == .legacy)
    #expect(await fixture.http.paths.count == 1)
    await fixture.coordinator.stop()
  }

  @Test func stoppedCoordinatorCannotPerformQueuedReconnectOrLateReplay() async throws {
    let fixture = try Fixture(held: true)
    await fixture.coordinator.event("hello")
    await fixture.http.waitForRequests(1)
    await fixture.coordinator.event("hello")
    await fixture.coordinator.event("sources.ready")
    await fixture.coordinator.stop()
    await fixture.http.release()
    await fixture.coordinator.event("hello")
    await fixture.coordinator.event(Self.progress())
    #expect(await fixture.composition.state == .stopped)
    #expect(await fixture.http.paths.count == 1)
  }

  @Test func unrelatedSocketEventsDoNotDiscoverArrival() async throws {
    let fixture = try Fixture()
    await fixture.coordinator.event("devices")
    await fixture.coordinator.event("changed")
    #expect(await fixture.http.paths.isEmpty)
    #expect(await fixture.composition.state == .idle)
    await fixture.coordinator.stop()
  }

  @Test func malformedProgressDoesNotMakeAContentOrKeyRequest() async throws {
    let fixture = try Fixture()
    #expect(try await fixture.composition.discover() == .legacy)
    await fixture.coordinator.event(.init(v: 1, type: "arrival.changed", id: "synthetic", payload: CloudValue(.object([
      .init("generation", .string("bad")), .init("reportSeq", .string("1"))]))))
    #expect(await fixture.http.paths.count == 1)
    await fixture.coordinator.stop()
  }

  private static func progress() -> CloudEvent {
    .init(v: 1, type: "arrival.changed", id: "synthetic", payload: CloudValue(.object([
      .init("generation", .string("7")), .init("deviceId", .string(Auth.device)), .init("reportSeq", .string("3"))])))
  }

  private struct Fixture {
    let http: Service
    let composition: BackendArrivalComposition
    let coordinator: NativeArrivalCoordinator
    init(held: Bool = false, make: BackendArrivalComposition.MakeEngine? = nil) throws {
      let service = Service(held: held)
      let base = try #require(URL(string: "https://arrival-e2.test/v1"))
      let transport = try CloudArrivalTransport(endpoint: .init(base: base, environment: .test, objectHosts: ["arrival-e2.test"]),
        subject: .init(issuer: "https://identity-e2.test", sub: Auth.subject), auth: Auth(), http: service,
        discoverFromService: true, expectedDeviceId: Auth.device, clock: { 100 })
      let composition = BackendArrivalComposition(transport: transport, current: { true }, makeEngine: make)
      self.http = service
      self.composition = composition
      self.coordinator = NativeArrivalCoordinator(composition: composition)
    }
  }

  private struct Auth: CloudAuthenticationPort {
    static let subject = "30000000-0000-4000-8000-000000000001"
    static let device = "20000000-0000-4000-8000-000000000001"
    func credentials() -> CloudAuthSession {
      .init(accessToken: "synthetic-token", refreshToken: "synthetic-refresh", expiresAt: 10_000,
        user: .init(id: Self.subject, displayName: "Fixture"), capabilities: .closed)
    }
    func deviceRegistration() -> CloudDeviceRegistration {
      let key = CloudPublicJWK(kty: "EC", crv: "P-256", x: String(repeating: "A", count: 43), y: String(repeating: "A", count: 43))
      return .init(deviceId: Self.device, label: "Fixture", platform: .macos, appVersion: "synthetic", signPublicJwk: key, wrapPublicJwk: key)
    }
    func signRequest(method: String, pathAndQuery: String, body: Data, timestamp: Int64, requestId: String) -> CloudRequestProof {
      .init(deviceId: Self.device, time: timestamp, requestId: requestId, signature: "synthetic-proof")
    }
  }
  private actor Service: ArrivalHTTPPort {
    private var held: Bool
    var paths: [String] = []
    private var waiting: [(Int, CheckedContinuation<Void, Never>)] = []
    private var releases: [CheckedContinuation<Void, Never>] = []
    init(held: Bool) { self.held = held }
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> ArrivalHTTPResponse {
      #expect(request.url?.host == "arrival-e2.test")
      #expect(request.httpMethod == "GET")
      #expect(request.url?.path == "/v1/arrival/capabilities")
      paths.append(request.url?.path ?? "")
      let ready = waiting.filter { paths.count >= $0.0 }
      waiting.removeAll { paths.count >= $0.0 }
      for (_, waiter) in ready { waiter.resume() }
      if held { await withCheckedContinuation { releases.append($0) } }
      return .init(status: 404, body: Data())
    }
    func waitForRequests(_ count: Int) async {
      if paths.count >= count { return }
      await withCheckedContinuation { waiting.append((count, $0)) }
    }
    func release() {
      held = false
      let ready = releases; releases.removeAll()
      for waiter in ready { waiter.resume() }
    }
  }
  private actor Calls {
    var count = 0
    func increment() { count += 1 }
  }
}
