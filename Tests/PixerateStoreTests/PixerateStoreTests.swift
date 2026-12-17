import Foundation
import PixerateAccount
@testable import PixerateStore
import StoreKitTest
import XCTest

// MARK: - Fakes

/// Records requests and answers them from a handler.
private final class MockTransport: PixerateHTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    var handler: @Sendable (URLRequest) throws -> (Int, [String: String], String)

    init(_ handler: @escaping @Sendable (URLRequest) throws -> (Int, String)) {
        self.handler = { req in
            let (status, body) = try handler(req)
            return (status, [:], body)
        }
    }

    static func withHeaders(_ handler: @escaping @Sendable (URLRequest) throws -> (Int, [String: String], String)) -> MockTransport {
        let transport = MockTransport { _ in (200, "{}") }
        transport.handler = handler
        return transport
    }

    var requests: [URLRequest] { lock.withLock { _requests } }
    func requests(to path: String) -> [URLRequest] { requests.filter { $0.url?.path == path } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { _requests.append(request) }
        let (status, headers, body) = try handler(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
        return (Data(body.utf8), response)
    }
}

/// A scripted StoreKit.
private final class FakeStoreKit: PixerateStoreKitClient, @unchecked Sendable {
    private let lock = NSLock()
    var appTransaction: String? = "app-transaction-jws"
    var refreshedAppTransaction: String?
    private(set) var refreshCalls = 0
    var available: [PixerateStoreProduct] = []
    var outcome: PixeratePurchaseOutcome = .cancelled
    var current: [PixerateStoreTransaction] = []
    var unfinished: [PixerateStoreTransaction] = []
    private(set) var events: [String] = []
    private(set) var appTransactionCalls = 0

    func record(_ event: String) { lock.withLock { events.append(event) } }

    func appTransactionJWS() async -> String? {
        lock.withLock { appTransactionCalls += 1 }
        return appTransaction
    }
    func refreshedAppTransactionJWS() async -> String? {
        lock.withLock { refreshCalls += 1 }
        return refreshedAppTransaction
    }
    func products(for ids: [String]) async throws -> [PixerateStoreProduct] {
        record("products")
        return available.filter { ids.contains($0.id) }
    }
    func purchase(productId: String) async throws -> PixeratePurchaseOutcome {
        record("purchase \(productId)")
        return outcome
    }
    func sync() async throws { record("sync") }
    func currentEntitlements() async -> [PixerateStoreTransaction] { current }
    func unfinishedTransactions() async -> [PixerateStoreTransaction] { unfinished }
    func transactionUpdates() -> AsyncStream<PixerateStoreTransaction> { AsyncStream { _ in } }

    func transaction(_ productId: String, id: UInt64 = 1, expires: Date? = nil, familyShared: Bool = false) -> PixerateStoreTransaction {
        PixerateStoreTransaction(
            id: id,
            originalId: id,
            productId: productId,
            jwsRepresentation: "tx-jws-\(id)",
            expirationDate: expires,
            isFamilyShared: familyShared,
            finish: { [weak self] in self?.record("finish \(id)") }
        )
    }
}

private let monthly = "com.pixerate.test.pro.monthly"
private let yearly = "com.pixerate.test.pro.yearly"

private let sessionJSON = """
{"token":"pix_asc_token","expiresAt":"2099-01-01T00:00:00.000Z","customer":{"id":"asc_1","supportId":"K7QM-4XRT","linkedUserId":null}}
"""

private func entitlementsJSON(_ entitlements: [String], source: String = "app_store", ownership: String? = "PURCHASED") -> String {
    let grants = entitlements.map {
        "{\"entitlement\":\"\($0)\",\"source\":\"\(source)\",\"via\":\"customer\"\(ownership.map { ",\"ownership\":\"\($0)\"" } ?? "")}"
    }
    return "{\"entitlements\":[\(entitlements.map { "\"\($0)\"" }.joined(separator: ","))],\"grants\":[\(grants.joined(separator: ","))],\"supportId\":\"K7QM-4XRT\",\"customer\":{\"id\":\"asc_1\",\"supportId\":\"K7QM-4XRT\"}}"
}

@MainActor
final class PixerateStoreTests: XCTestCase {
    private func makeStore(
        storeKit: FakeStoreKit,
        transport: MockTransport,
        distribution: PixerateDistribution = .appStore,
        account: PixerateAccountClient? = nil,
        sessionStore: InMemoryCustomerSessionStore = InMemoryCustomerSessionStore(),
        now: Date = Date(timeIntervalSince1970: 1_800_000_000),
        client: String? = nil
    ) -> PixerateStore {
        PixerateStore(
            configuration: PixerateStoreConfiguration(
                baseURL: URL(string: "https://pixerate.test")!,
                productIds: [monthly, yearly],
                appEntitlement: PixerateEntitlement.swashPro,
                bundleIdentifier: "com.pixerate.test",
                distributionMode: .fixed(distribution),
                client: client
            ),
            account: account,
            storeKit: storeKit,
            transport: transport,
            sessionStore: sessionStore,
            now: { now }
        )
    }

    /// A server that mints sessions and returns `entitlements` from the entitlements endpoint.
    private func server(entitlements: [String] = [], source: String = "app_store", ownership: String? = "PURCHASED", verifyStatus: Int = 200) -> MockTransport {
        MockTransport { request in
            switch request.url?.path {
            case "/api/auth/app-store": return (200, sessionJSON)
            case "/api/me/entitlements": return (200, entitlementsJSON(entitlements, source: source, ownership: ownership))
            case "/api/billing/apple/verify":
                return verifyStatus == 200
                    ? (200, entitlementsJSON([PixerateEntitlement.swashPro]))
                    : (verifyStatus, "{\"error\":\"Nope\",\"code\":\"invalid_argument\"}")
            default: return (404, "{}")
            }
        }
    }

    // MARK: Session

    func testStartMintsACustomerSessionAndLoadsEverything() async throws {
        let storeKit = FakeStoreKit()
        storeKit.available = [
            PixerateStoreProduct(id: yearly, displayName: "Yearly", displayPrice: "$29.99", price: 29.99, isFamilyShareable: true),
            PixerateStoreProduct(id: monthly, displayName: "Monthly", displayPrice: "$3.99", price: 3.99, isFamilyShareable: true)
        ]
        let transport = server()
        let sessions = InMemoryCustomerSessionStore()
        let store = makeStore(storeKit: storeKit, transport: transport, sessionStore: sessions)

        await store.start()

        XCTAssertEqual(store.distribution, .appStore)
        XCTAssertEqual(store.products.map(\.id), [monthly, yearly], "cheapest first")
        XCTAssertEqual(store.supportId, "K7QM-4XRT")
        XCTAssertEqual(sessions.load()?.token, "pix_asc_token")

        let mint = try XCTUnwrap(transport.requests(to: "/api/auth/app-store").first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: mint.httpBody ?? Data()) as? [String: String])
        XCTAssertEqual(body["appTransaction"], "app-transaction-jws")

        let fetch = try XCTUnwrap(transport.requests(to: "/api/me/entitlements").first)
        XCTAssertEqual(fetch.value(forHTTPHeaderField: "X-Pixerate-App-Store-Customer"), "pix_asc_token")
        XCTAssertNil(fetch.value(forHTTPHeaderField: "Authorization"))
    }

    func testAFreshSavedSessionIsReused() async {
        let saved = PixerateCustomerSession(
            token: "pix_asc_saved",
            expiresAt: Date(timeIntervalSince1970: 1_800_000_000 + 7 * 86_400),
            customer: PixerateAppStoreCustomer(id: "asc_1", supportId: "SAVE-D000")
        )
        let transport = server()
        let store = makeStore(storeKit: FakeStoreKit(), transport: transport, sessionStore: InMemoryCustomerSessionStore(saved))

        await store.start()

        XCTAssertTrue(transport.requests(to: "/api/auth/app-store").isEmpty)
        XCTAssertEqual(transport.requests(to: "/api/me/entitlements").first?.value(forHTTPHeaderField: "X-Pixerate-App-Store-Customer"), "pix_asc_saved")
    }

    func testASessionAboutToExpireIsReplaced() async {
        let saved = PixerateCustomerSession(
            token: "pix_asc_old",
            expiresAt: Date(timeIntervalSince1970: 1_800_000_000 + 3_600),
            customer: PixerateAppStoreCustomer(id: "asc_1")
        )
        let transport = server()
        let store = makeStore(storeKit: FakeStoreKit(), transport: transport, sessionStore: InMemoryCustomerSessionStore(saved))

        await store.start()

        XCTAssertEqual(transport.requests(to: "/api/auth/app-store").count, 1)
        XCTAssertEqual(transport.requests(to: "/api/me/entitlements").first?.value(forHTTPHeaderField: "X-Pixerate-App-Store-Customer"), "pix_asc_token")
    }

    func testARejectedTokenIsMintedAgainOnce() async {
        let saved = PixerateCustomerSession(token: "pix_asc_revoked", expiresAt: nil, customer: PixerateAppStoreCustomer(id: "asc_1"))
        let transport = MockTransport { request in
            switch request.url?.path {
            case "/api/auth/app-store": return (200, sessionJSON)
            case "/api/me/entitlements":
                let token = request.value(forHTTPHeaderField: "X-Pixerate-App-Store-Customer")
                return token == "pix_asc_token" ? (200, entitlementsJSON(["swash_pro"])) : (401, "{\"code\":\"unauthenticated\"}")
            default: return (404, "{}")
            }
        }
        let store = makeStore(storeKit: FakeStoreKit(), transport: transport, sessionStore: InMemoryCustomerSessionStore(saved))

        await store.start()

        XCTAssertTrue(store.hasPro)
        XCTAssertEqual(transport.requests(to: "/api/me/entitlements").count, 2)
    }

    // MARK: Entitlements

    func testPixerateProCountsAsTheAppsPro() async {
        let store = makeStore(storeKit: FakeStoreKit(), transport: server(entitlements: ["pixerate_pro", "swash_pro", "jazzpaint_pro"], source: "plan", ownership: nil))
        await store.start()
        XCTAssertTrue(store.hasPro)
        XCTAssertEqual(store.proSource, .pixeratePro)
    }

    func testPixerateProAloneIsEnough() async {
        let store = makeStore(storeKit: FakeStoreKit(), transport: server(entitlements: ["pixerate_pro"], source: "plan", ownership: nil))
        await store.start()
        XCTAssertTrue(store.hasPro)
    }

    func testAnotherAppsProDoesNotCount() async {
        let store = makeStore(storeKit: FakeStoreKit(), transport: server(entitlements: ["jazzpaint_pro"]))
        await store.start()
        XCTAssertFalse(store.hasPro)
        XCTAssertNil(store.proSource)
    }

    func testProSourceForFamilySharingAndComplimentary() async {
        let family = makeStore(storeKit: FakeStoreKit(), transport: server(entitlements: ["swash_pro"], ownership: "FAMILY_SHARED"))
        await family.start()
        XCTAssertEqual(family.proSource, .appStore(familyShared: true))

        let comp = makeStore(storeKit: FakeStoreKit(), transport: server(entitlements: ["pixerate_pro"], source: "complimentary", ownership: nil))
        await comp.start()
        XCTAssertEqual(comp.proSource, .complimentary)
    }

    func testOfflineFallsBackToAVerifiedSubscriptionOnThisDevice() async {
        let storeKit = FakeStoreKit()
        storeKit.current = [storeKit.transaction(monthly, expires: Date(timeIntervalSince1970: 1_900_000_000))]
        let transport = MockTransport { _ in throw URLError(.notConnectedToInternet) }
        let store = makeStore(storeKit: storeKit, transport: transport)

        await store.start()

        XCTAssertTrue(store.hasPro)
        XCTAssertEqual(store.proSource, .offline)
    }

    /// A launch offline unlocks Pro from the subscription on this device but has no customer
    /// session: once the network is back, the store mints one (not before
    /// `sessionRecoveryInterval`) instead of refusing every gated request as signed out.
    func testAStoreThatStartedOfflineMintsItsSessionOnceTheNetworkIsBack() async throws {
        final class World: @unchecked Sendable {
            let lock = NSLock()
            var _online = false
            var _now = Date(timeIntervalSince1970: 1_800_000_000)
            var online: Bool { get { lock.withLock { _online } } set { lock.withLock { _online = newValue } } }
            var now: Date { get { lock.withLock { _now } } set { lock.withLock { _now = newValue } } }
        }
        let world = World()
        let storeKit = FakeStoreKit()
        storeKit.current = [storeKit.transaction(monthly, expires: Date(timeIntervalSince1970: 1_900_000_000))]
        let transport = MockTransport { request in
            guard world.online else { throw URLError(.notConnectedToInternet) }
            switch request.url?.path {
            case "/api/auth/app-store": return (200, sessionJSON)
            case "/api/me/entitlements": return (200, entitlementsJSON([PixerateEntitlement.swashPro]))
            case "/api/agent/text-lead":
                return request.value(forHTTPHeaderField: PixerateStoreAPI.customerHeader) == "pix_asc_token"
                    ? (200, #"{"ok":true}"#) : (401, #"{"error":"Unauthorized"}"#)
            default: return (404, "{}")
            }
        }
        let store = PixerateStore(
            configuration: PixerateStoreConfiguration(
                baseURL: URL(string: "https://pixerate.test")!,
                productIds: [monthly, yearly],
                appEntitlement: PixerateEntitlement.swashPro,
                bundleIdentifier: "com.pixerate.test",
                distributionMode: .fixed(.appStore)
            ),
            storeKit: storeKit,
            transport: transport,
            sessionStore: InMemoryCustomerSessionStore(),
            now: { world.now }
        )

        await store.start()
        XCTAssertTrue(store.hasActivePro)
        XCTAssertEqual(store.proSource, .offline)
        let attemptsAtLaunch = transport.requests(to: "/api/auth/app-store").count
        XCTAssertEqual(attemptsAtLaunch, 1, "the launch tried once, offline")

        // Back online, but straight after the failed mint: refused without asking again
        world.online = true
        do {
            _ = try await store.post(path: "/api/agent/text-lead", body: Data("{}".utf8))
            XCTFail("Expected a refusal inside the recovery interval")
        } catch PixerateRequestRefusal.signedOut {
        } catch {
            XCTFail("Unexpected error \(error)")
        }
        XCTAssertEqual(transport.requests(to: "/api/auth/app-store").count, attemptsAtLaunch)

        // Later: the session is minted, entitlements come from the server, and the request goes
        world.now = world.now.addingTimeInterval(PixerateStore.sessionRecoveryInterval + 1)
        let data = try await store.post(path: "/api/agent/text-lead", body: Data("{}".utf8))
        XCTAssertEqual(String(decoding: data, as: UTF8.self), #"{"ok":true}"#)
        XCTAssertEqual(transport.requests(to: "/api/auth/app-store").count, attemptsAtLaunch + 1)
        XCTAssertFalse(store.hasOfflinePro)
        XCTAssertEqual(store.proSource, .appStore(familyShared: false))
    }

    /// A refresh also mints the missing session once the interval has passed, and only in the
    /// App Store build.
    func testRefreshMintsAMissingSessionInTheAppStoreBuildOnly() async throws {
        final class Clock: @unchecked Sendable {
            let lock = NSLock()
            var _now = Date(timeIntervalSince1970: 1_800_000_000)
            var now: Date { get { lock.withLock { _now } } set { lock.withLock { _now = newValue } } }
        }
        for distribution in [PixerateDistribution.appStore, .direct] {
            let clock = Clock()
            let storeKit = FakeStoreKit()
            storeKit.appTransaction = nil
            let transport = server(entitlements: [PixerateEntitlement.swashPro])
            let store = PixerateStore(
                configuration: PixerateStoreConfiguration(
                    baseURL: URL(string: "https://pixerate.test")!,
                    productIds: [monthly, yearly],
                    appEntitlement: PixerateEntitlement.swashPro,
                    bundleIdentifier: "com.pixerate.test",
                    distributionMode: .fixed(distribution)
                ),
                storeKit: storeKit,
                transport: transport,
                sessionStore: InMemoryCustomerSessionStore(),
                now: { clock.now }
            )
            await store.start()
            XCTAssertTrue(transport.requests(to: "/api/auth/app-store").isEmpty, "\(distribution): no app transaction yet")

            storeKit.appTransaction = "app-transaction-jws"
            await store.refreshEntitlements()
            XCTAssertTrue(transport.requests(to: "/api/auth/app-store").isEmpty, "\(distribution): inside the interval")

            clock.now = clock.now.addingTimeInterval(PixerateStore.sessionRecoveryInterval + 1)
            await store.refreshEntitlements()
            let minted = transport.requests(to: "/api/auth/app-store").count
            XCTAssertEqual(minted, distribution == .appStore ? 1 : 0, "\(distribution)")
            XCTAssertEqual(store.hasActivePro, distribution == .appStore, "\(distribution)")
        }
    }

    func testOfflineIgnoresExpiredOrOtherSubscriptions() async {
        let storeKit = FakeStoreKit()
        storeKit.current = [
            storeKit.transaction(monthly, id: 1, expires: Date(timeIntervalSince1970: 1_700_000_000)),
            storeKit.transaction("com.other.pro", id: 2, expires: Date(timeIntervalSince1970: 1_900_000_000))
        ]
        let store = makeStore(storeKit: storeKit, transport: MockTransport { _ in throw URLError(.timedOut) })

        await store.start()

        XCTAssertFalse(store.hasPro)
    }

    // MARK: Purchases

    func testBuySendsTheTransactionToTheServerBeforeFinishingIt() async throws {
        let storeKit = FakeStoreKit()
        storeKit.outcome = .purchased(storeKit.transaction(monthly, id: 42))
        let transport = server()
        transport.handler = { [storeKit] request in
            if request.url?.path == "/api/billing/apple/verify" { storeKit.record("verify") }
            switch request.url?.path {
            case "/api/auth/app-store": return (200, [:], sessionJSON)
            case "/api/billing/apple/verify": return (200, [:], entitlementsJSON(["swash_pro"]))
            default: return (200, [:], entitlementsJSON([]))
            }
        }
        let store = makeStore(storeKit: storeKit, transport: transport)
        await store.start()

        let accepted = await store.buy(monthly)

        XCTAssertTrue(accepted)
        XCTAssertTrue(store.hasPro)
        XCTAssertEqual(storeKit.events.suffix(3), ["purchase \(monthly)", "verify", "finish 42"])
        let verify = try XCTUnwrap(transport.requests(to: "/api/billing/apple/verify").first)
        XCTAssertEqual(verify.value(forHTTPHeaderField: "X-Pixerate-App-Store-Customer"), "pix_asc_token")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: verify.httpBody ?? Data()) as? [String: Any])
        XCTAssertEqual(body["signedTransactionInfo"] as? String, "tx-jws-42")
        XCTAssertNil(body["target"], "customer purchases carry no team target")
    }

    func testARejectedPurchaseIsNotFinished() async {
        let storeKit = FakeStoreKit()
        storeKit.outcome = .purchased(storeKit.transaction(monthly, id: 7))
        let store = makeStore(storeKit: storeKit, transport: server(verifyStatus: 400))
        await store.start()

        let accepted = await store.buy(monthly)

        XCTAssertFalse(accepted)
        XCTAssertFalse(storeKit.events.contains("finish 7"))
        XCTAssertEqual(store.lastError, .serverRejected(status: 400, code: "invalid_argument", message: "Nope"))
    }

    func testUnfinishedTransactionsAreSentAtLaunch() async {
        let storeKit = FakeStoreKit()
        storeKit.unfinished = [storeKit.transaction(yearly, id: 9), storeKit.transaction("com.other", id: 10)]
        let transport = server()
        let store = makeStore(storeKit: storeKit, transport: transport)

        await store.start()

        XCTAssertEqual(transport.requests(to: "/api/billing/apple/verify").count, 1)
        XCTAssertTrue(storeKit.events.contains("finish 9"))
        XCTAssertFalse(storeKit.events.contains("finish 10"))
    }

    func testRestoreSyncsAndSendsCurrentSubscriptions() async {
        let storeKit = FakeStoreKit()
        storeKit.current = [storeKit.transaction(yearly, id: 3, familyShared: true)]
        let transport = server(entitlements: ["swash_pro"], ownership: "FAMILY_SHARED")
        let store = makeStore(storeKit: storeKit, transport: transport)
        await store.start()

        let restored = await store.restore()

        XCTAssertTrue(restored)
        XCTAssertTrue(storeKit.events.contains("sync"))
        XCTAssertEqual(transport.requests(to: "/api/billing/apple/verify").count, 1)
        XCTAssertEqual(store.proSource, .appStore(familyShared: true))
    }

    func testDirectDistributionNeverTouchesTheAppStore() async {
        let storeKit = FakeStoreKit()
        storeKit.available = [PixerateStoreProduct(id: monthly, displayName: "Monthly", displayPrice: "$3.99", price: 3.99)]
        let transport = server()
        let store = makeStore(storeKit: storeKit, transport: transport, distribution: .direct)

        await store.start()
        let bought = await store.buy(monthly)

        XCTAssertFalse(store.canPurchase)
        XCTAssertTrue(store.products.isEmpty)
        XCTAssertFalse(bought)
        XCTAssertEqual(store.lastError, .notAppStoreBuild)
        XCTAssertEqual(storeKit.appTransactionCalls, 0)
        XCTAssertTrue(storeKit.events.isEmpty)
        XCTAssertTrue(transport.requests.isEmpty, "signed out in a direct build: nothing to ask")
    }

    func testDirectDistributionUsesTheSignedInAccount() async throws {
        let account = PixerateAccountClient(baseURL: URL(string: "https://pixerate.test")!, tokenStore: InMemoryTokenStore(token: "pix_live_key"))
        let transport = server(entitlements: ["pixerate_pro"], source: "complimentary", ownership: nil)
        let store = makeStore(storeKit: FakeStoreKit(), transport: transport, distribution: .direct, account: account)

        await store.start()

        XCTAssertTrue(store.hasPro)
        let fetch = try XCTUnwrap(transport.requests(to: "/api/me/entitlements").first)
        XCTAssertEqual(fetch.value(forHTTPHeaderField: "Authorization"), "Bearer pix_live_key")
        XCTAssertNil(fetch.value(forHTTPHeaderField: "X-Pixerate-App-Store-Customer"))
    }

    // MARK: Requests and linking

    func testAuthorizedRequestCarriesBothCredentials() async throws {
        let account = PixerateAccountClient(baseURL: URL(string: "https://pixerate.test")!, tokenStore: InMemoryTokenStore(token: "pix_live_key"))
        let store = makeStore(storeKit: FakeStoreKit(), transport: server(), account: account)
        await store.start()

        let request = try store.authorizedRequest(path: "/api/agent/text-lead", body: Data("{}".utf8))

        XCTAssertEqual(request.url?.absoluteString, "https://pixerate.test/api/agent/text-lead")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Pixerate-App-Store-Customer"), "pix_asc_token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer pix_live_key")
        XCTAssertEqual(request.httpMethod, "POST")
    }

    func testAuthorizedRequestNeedsSomeCredential() async {
        let store = makeStore(storeKit: FakeStoreKit(), transport: server(), distribution: .direct)
        await store.start()
        XCTAssertThrowsError(try store.authorizedRequest(path: "/api/x")) { error in
            XCTAssertEqual(error as? PixerateStoreError, .unauthenticated)
        }
    }

    func testLinkMapsConflictsAndRetriesWithConfirmation() async throws {
        let account = PixerateAccountClient(baseURL: URL(string: "https://pixerate.test")!, tokenStore: InMemoryTokenStore(token: "pix_live_key"))
        let transport = MockTransport { request in
            switch request.url?.path {
            case "/api/auth/app-store": return (200, sessionJSON)
            case "/api/app-store/link":
                let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]) ?? [:]
                return body["confirmMove"] as? Bool == true
                    ? (200, "{\"customer\":{\"id\":\"asc_1\",\"supportId\":\"K7QM-4XRT\",\"linkedUserId\":\"u1\"}}")
                    : (409, "{\"error\":\"Linked elsewhere\",\"code\":\"linked_elsewhere\"}")
            default:
                // After linking, the server reports the customer with its linked user.
                let linked = "{\"entitlements\":[\"swash_pro\"],\"grants\":[],\"supportId\":\"K7QM-4XRT\",\"customer\":{\"id\":\"asc_1\",\"supportId\":\"K7QM-4XRT\",\"linkedUserId\":\"u1\"}}"
                return (200, linked)
            }
        }
        let store = makeStore(storeKit: FakeStoreKit(), transport: transport, account: account)
        await store.start()

        do {
            try await store.link()
            XCTFail("expected linkedElsewhere")
        } catch {
            XCTAssertEqual(error as? PixerateStoreError, .linkedElsewhere)
        }
        try await store.link(confirmMove: true)
        XCTAssertEqual(store.customer?.linkedUserId, "u1")
    }

    func testLinkRateLimitAndUnlink() async throws {
        let account = PixerateAccountClient(baseURL: URL(string: "https://pixerate.test")!, tokenStore: InMemoryTokenStore(token: "pix_live_key"))
        let transport = MockTransport { request in
            switch (request.url?.path, request.httpMethod) {
            case ("/api/auth/app-store", _): return (200, sessionJSON)
            case ("/api/app-store/link", "POST"): return (429, "{\"code\":\"relink_limited\"}")
            case ("/api/app-store/link", "DELETE"): return (200, "{\"customer\":{\"id\":\"asc_1\",\"linkedUserId\":null}}")
            default: return (200, entitlementsJSON([]))
            }
        }
        let store = makeStore(storeKit: FakeStoreKit(), transport: transport, account: account)
        await store.start()

        do {
            try await store.link(confirmMove: true)
            XCTFail("expected relinkLimited")
        } catch {
            XCTAssertEqual(error as? PixerateStoreError, .relinkLimited)
        }
        try await store.unlink()
        XCTAssertNil(store.customer?.linkedUserId)
    }

    func testLinkNeedsASignedInAccount() async {
        let store = makeStore(storeKit: FakeStoreKit(), transport: server())
        await store.start()
        do {
            try await store.link()
            XCTFail("expected unauthenticated")
        } catch {
            XCTAssertEqual(error as? PixerateStoreError, .unauthenticated)
        }
    }

    // MARK: Decoding

    func testEntitlementsDecodeWithAndWithoutFractionalSeconds() throws {
        let json = Data("""
        {"entitlements":["swash_pro"],"grants":[
          {"entitlement":"swash_pro","source":"app_store","via":"customer","ownership":"FAMILY_SHARED","expiresAt":"2030-01-01T00:00:00.000Z"},
          {"entitlement":"pixerate_pro","source":"complimentary","via":"team","teamId":"t1","expiresAt":null},
          {"entitlement":"swash_pro","source":"something_new","expiresAt":"2030-01-01T00:00:00Z"}
        ],"supportId":"K7QM-4XRT","customer":null,"user":{"id":"u1","email":"a@b.c"}}
        """.utf8)
        let decoded = try JSONDecoder.pixerateStore.decode(PixerateEntitlements.self, from: json)
        XCTAssertEqual(decoded.grants.count, 3)
        XCTAssertTrue(decoded.grants[0].isFamilyShared)
        XCTAssertNotNil(decoded.grants[0].expiresAt)
        XCTAssertNil(decoded.grants[1].expiresAt)
        XCTAssertEqual(decoded.grants[2].source, "something_new")
        XCTAssertEqual(decoded.user?.id, "u1")
    }

    func testPaywallPriceAndSourceText() {
        let product = PixerateStoreProduct(id: monthly, displayName: "Monthly", displayPrice: "$3.99", price: 3.99, periodDescription: "month")
        XCTAssertEqual(PixerateProPaywall.price(product), "$3.99 / month")
        XCTAssertEqual(PixerateProPaywall.describe(.appStore(familyShared: true)), "Shared by your family through the App Store")
    }

    // MARK: StoreKit

    /// Runs the live StoreKit client against the test configuration file. Local StoreKit
    /// testing isn't available everywhere `swift test` runs (it needs a signed-in macOS
    /// session), so this skips when the session can't start.
    func testLiveClientWithStoreKitConfiguration() async throws {
        guard let url = Bundle.module.url(forResource: "PixerateStoreTests", withExtension: "storekit") else {
            throw XCTSkip("StoreKit configuration file missing from the test bundle")
        }
        let session: SKTestSession
        do {
            session = try SKTestSession(contentsOf: url)
        } catch {
            throw XCTSkip("Local StoreKit testing unavailable: \(error)")
        }
        session.disableDialogs = true
        session.clearTransactions()
        defer { session.clearTransactions() }

        let client = LiveStoreKitClient()
        let products: [PixerateStoreProduct]
        do {
            products = try await client.products(for: [monthly, yearly])
        } catch {
            throw XCTSkip("StoreKit products unavailable: \(error)")
        }
        guard !products.isEmpty else { throw XCTSkip("StoreKit returned no products in this environment") }

        XCTAssertEqual(Set(products.map(\.id)), [monthly, yearly])
        XCTAssertTrue(products.allSatisfy(\.isFamilyShareable))
        XCTAssertEqual(products.first { $0.id == monthly }?.periodDescription, "month")

        let transport = server()
        transport.handler = { request in
            switch request.url?.path {
            case "/api/auth/app-store": return (200, [:], sessionJSON)
            case "/api/billing/apple/verify": return (200, [:], entitlementsJSON(["swash_pro"]))
            default: return (200, [:], entitlementsJSON([]))
            }
        }
        let store = PixerateStore(
            configuration: PixerateStoreConfiguration(
                baseURL: URL(string: "https://pixerate.test")!,
                productIds: [monthly, yearly],
                appEntitlement: PixerateEntitlement.swashPro,
                bundleIdentifier: "com.pixerate.test",
                distributionMode: .fixed(.appStore),
                trustLocalTestTransactions: false
            ),
            storeKit: client,
            transport: transport,
            sessionStore: InMemoryCustomerSessionStore(PixerateCustomerSession(token: "pix_asc_token", expiresAt: nil, customer: .init(id: "asc_1")))
        )
        await store.start()
        let bought = await store.buy(monthly)

        XCTAssertTrue(bought)
        XCTAssertEqual(transport.requests(to: "/api/billing/apple/verify").count, 1)
        let current = await client.currentEntitlements()
        XCTAssertTrue(current.contains { $0.productId == monthly })
    }

    // MARK: Error Clarity, Background Separation & Local Xcode Unlock (#5)

    func testServerErrorBodyMessageAndGenericHTTPFormatting() throws {
        let svelte404 = PixerateStoreError.serverRejected(status: 404, code: nil, message: "Not Found")
        XCTAssertEqual(svelte404.errorDescription, "Pixerate couldn't complete the request (404: Not Found). Try again later.")

        let bareStatus = PixerateStoreError.serverRejected(status: 500, code: "internal_error", message: nil)
        XCTAssertEqual(bareStatus.errorDescription, "Pixerate couldn't complete the request (500, internal_error). Try again later.")

        let explicit = PixerateStoreError.serverRejected(status: 400, code: "invalid_argument", message: "Nope")
        XCTAssertEqual(explicit.errorDescription, "Nope")
    }

    /// macOS TestFlight builds can't read `AppTransaction`: the purchase itself identifies the customer.
    func testBuyWithoutAnAppTransactionMintsTheSessionFromThePurchase() async throws {
        let storeKit = FakeStoreKit()
        storeKit.appTransaction = nil
        storeKit.outcome = .purchased(storeKit.transaction(monthly, id: 7))
        let transport = server()
        let store = makeStore(storeKit: storeKit, transport: transport)
        await store.start()
        XCTAssertTrue(transport.requests(to: "/api/auth/app-store").isEmpty)
        XCTAssertEqual(storeKit.refreshCalls, 0, "start() never asks the App Store to refresh")

        let bought = await store.buy(monthly)

        XCTAssertTrue(bought)
        XCTAssertTrue(store.hasPro)
        XCTAssertNil(store.lastError)
        XCTAssertEqual(storeKit.refreshCalls, 1, "a purchase tries a refresh first")
        let mint = try XCTUnwrap(transport.requests(to: "/api/auth/app-store").first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: mint.httpBody ?? Data()) as? [String: String])
        XCTAssertEqual(body, ["signedTransactionInfo": "tx-jws-7"])
        XCTAssertEqual(storeKit.events.last, "finish 7")
    }

    func testBuyPrefersARefreshedAppTransactionOverThePurchase() async throws {
        let storeKit = FakeStoreKit()
        storeKit.appTransaction = nil
        storeKit.refreshedAppTransaction = "refreshed-app-transaction"
        storeKit.outcome = .purchased(storeKit.transaction(monthly, id: 8))
        let transport = server()
        let store = makeStore(storeKit: storeKit, transport: transport)
        await store.start()

        let bought = await store.buy(monthly)

        XCTAssertTrue(bought)
        let mint = try XCTUnwrap(transport.requests(to: "/api/auth/app-store").first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: mint.httpBody ?? Data()) as? [String: String])
        XCTAssertEqual(body, ["appTransaction": "refreshed-app-transaction"])
    }

    func testRestoreWithoutAnAppTransactionMintsTheSessionFromACurrentSubscription() async throws {
        let storeKit = FakeStoreKit()
        storeKit.appTransaction = nil
        storeKit.current = [storeKit.transaction(yearly, id: 9)]
        let transport = server(entitlements: [PixerateEntitlement.swashPro])
        let store = makeStore(storeKit: storeKit, transport: transport)
        await store.start()

        let restored = await store.restore()

        XCTAssertTrue(restored)
        let mint = try XCTUnwrap(transport.requests(to: "/api/auth/app-store").last)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: mint.httpBody ?? Data()) as? [String: String])
        XCTAssertEqual(body, ["signedTransactionInfo": "tx-jws-9"])
        XCTAssertEqual(transport.requests(to: "/api/billing/apple/verify").count, 1)
    }

    func testCustomerSessionFailureDuringBuySetsCustomerSessionUnavailable() async {
        let storeKit = FakeStoreKit()
        storeKit.outcome = .purchased(storeKit.transaction(monthly, id: 12))
        let transport = MockTransport.withHeaders { request in
            if request.url?.path == "/api/auth/app-store" {
                return (404, [:], #"{"message":"Not Found"}"#)
            }
            return (200, [:], entitlementsJSON([]))
        }
        let store = makeStore(storeKit: storeKit, transport: transport)
        await store.start()
        // Background start() error goes to backgroundError, not lastError.
        XCTAssertNil(store.lastError)
        XCTAssertEqual(store.backgroundError, .serverRejected(status: 404, code: nil, message: "Not Found"))
        XCTAssertEqual(store.backgroundError?.errorDescription, "Pixerate couldn't complete the request (404: Not Found). Try again later.")

        let bought = await store.buy(monthly)
        XCTAssertFalse(bought)
        XCTAssertEqual(store.lastError, .customerSessionUnavailable)
    }

    func testCancelledRequestsDoNotSetErrorsAndRefreshClearsStaleCancellation() async {
        let storeKit = FakeStoreKit()
        let transport = MockTransport { _ in throw URLError(.cancelled) }
        let store = makeStore(storeKit: storeKit, transport: transport)

        await store.start()
        XCTAssertNil(store.lastError)
        XCTAssertNil(store.backgroundError)

        store.lastError = .network("cancelled")
        await store.refreshEntitlements()
        XCTAssertNil(store.lastError)

        store.lastError = .serverRejected(status: 400, code: nil, message: "Real user error")
        await store.refreshEntitlements()
        XCTAssertEqual(store.lastError, .serverRejected(status: 400, code: nil, message: "Real user error"))
    }

    func testXcodeTestEnvironmentUnlocksProLocallyWithoutSendingToServer() async {
        let storeKit = FakeStoreKit()
        let xcodeTx = PixerateStoreTransaction(
            id: 55,
            originalId: 55,
            productId: monthly,
            jwsRepresentation: "jws_xcode_local",
            isFamilyShared: false,
            isXcodeTestEnvironment: true,
            finish: { [storeKit] in storeKit.record("finish 55") }
        )
        storeKit.outcome = .purchased(xcodeTx)
        let transport = server(entitlements: [])
        let store = PixerateStore(
            configuration: PixerateStoreConfiguration(
                baseURL: URL(string: "https://pixerate.test")!,
                productIds: [monthly, yearly],
                appEntitlement: PixerateEntitlement.swashPro,
                bundleIdentifier: "com.pixerate.test",
                distributionMode: .fixed(.appStore),
                trustLocalTestTransactions: true
            ),
            storeKit: storeKit,
            transport: transport,
            sessionStore: InMemoryCustomerSessionStore()
        )
        await store.start()
        let bought = await store.buy(monthly)

        XCTAssertTrue(bought)
        XCTAssertTrue(store.hasPro)
        XCTAssertTrue(store.hasLocalTestPro)
        XCTAssertEqual(store.proSource, .appStore(familyShared: false))
        XCTAssertTrue(storeKit.events.contains("finish 55"))
        XCTAssertTrue(transport.requests(to: "/api/billing/apple/verify").isEmpty)
    }

    // MARK: Base URL, Gated Requests (401/402/429), Status Copy & Demo (#6)

    func testResolveBaseURLPrecedence() {
        let suite = "PixerateStoreTests.resolveBaseURL"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(
            PixerateStoreConfiguration.resolveBaseURL(environment: [:], defaults: defaults).absoluteString,
            "https://pixerate.com"
        )
        defaults.set("http://localhost:5173", forKey: PixerateServerDefaults.baseURLDefaultsKey)
        XCTAssertEqual(
            PixerateStoreConfiguration.resolveBaseURL(environment: [:], defaults: defaults).absoluteString,
            "http://localhost:5173"
        )
        XCTAssertEqual(
            PixerateStoreConfiguration.resolveBaseURL(
                environment: ["PIXERATE_URL": " https://staging.pixerate.test "],
                defaults: defaults
            ).absoluteString,
            "https://staging.pixerate.test"
        )
        XCTAssertEqual(
            PixerateStoreConfiguration.resolveBaseURL(
                environment: ["PIXERATE_URL": "not a url"],
                defaults: defaults
            ).absoluteString,
            "http://localhost:5173"
        )
        defaults.set("ftp://example.com", forKey: PixerateServerDefaults.baseURLDefaultsKey)
        XCTAssertEqual(
            PixerateStoreConfiguration.resolveBaseURL(environment: [:], defaults: defaults).absoluteString,
            "https://pixerate.com"
        )
    }

    func testGatedRequestsHandle401402429AndPreFlightChecks() async throws {
        final class State: @unchecked Sendable {
            private let lock = NSLock()
            private var _now = Date(timeIntervalSince1970: 1_800_000_000)
            private var _endpointReply: (Int, [String: String], String) = (200, [:], #"{"ok":true}"#)
            private var _entitlements: String

            init(_ entitlements: String) {
                self._entitlements = entitlements
            }

            var now: Date {
                get { lock.withLock { _now } }
                set { lock.withLock { _now = newValue } }
            }
            var endpointReply: (Int, [String: String], String) {
                get { lock.withLock { _endpointReply } }
                set { lock.withLock { _endpointReply = newValue } }
            }
            var entitlements: String {
                get { lock.withLock { _entitlements } }
                set { lock.withLock { _entitlements = newValue } }
            }
        }

        final class TeamsProtocol: URLProtocol {
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func stopLoading() {}
            override func startLoading() {
                let body = #"{"user":{"id":"u1","email":"a@example.com"},"defaultTeamId":"t1","teams":[{"id":"t1","name":"Personal","ownerId":"u1","planId":"pro"}]}"#
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(body.utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
        }

        let state = State(entitlementsJSON(["swash_pro"], source: "plan", ownership: nil))
        let accountSessionConfig = URLSessionConfiguration.ephemeral
        accountSessionConfig.protocolClasses = [TeamsProtocol.self]
        let accountSession = URLSession(configuration: accountSessionConfig)

        let account = PixerateAccountClient(
            baseURL: URL(string: "https://pixerate.test")!,
            tokenStore: InMemoryTokenStore(token: "pix_live_key"),
            session: accountSession
        )

        let transport = MockTransport.withHeaders { request in
            switch request.url?.path {
            case "/api/me/entitlements":
                return (200, [:], state.entitlements)
            case "/api/agent/text-lead":
                return state.endpointReply
            default:
                return (404, [:], "{}")
            }
        }

        let store = PixerateStore(
            configuration: PixerateStoreConfiguration(
                baseURL: URL(string: "https://pixerate.test")!,
                productIds: [monthly, yearly],
                appEntitlement: PixerateEntitlement.swashPro,
                bundleIdentifier: "com.pixerate.test",
                distributionMode: .fixed(.direct)
            ),
            account: account,
            storeKit: FakeStoreKit(),
            transport: transport,
            sessionStore: InMemoryCustomerSessionStore(),
            now: { state.now }
        )

        // Feature off blocks before network.
        do {
            _ = try await store.post(path: "/api/agent/text-lead", body: Data("{}".utf8), isFeatureEnabled: { false })
            XCTFail("expected featureOff")
        } catch let error as PixerateRequestRefusal {
            XCTAssertEqual(error, .featureOff)
        }
        XCTAssertTrue(transport.requests.isEmpty)

        // Happy path refreshes entitlements and posts.
        let ok = try await store.post(path: "/api/agent/text-lead", body: Data("{}".utf8))
        XCTAssertEqual(String(decoding: ok, as: UTF8.self), #"{"ok":true}"#)

        // 402 latches needsSubscription until next refresh.
        state.endpointReply = (402, [:], #"{"error":"Subscription required","code":"subscription_required"}"#)
        do {
            _ = try await store.post(path: "/api/agent/text-lead", body: Data("{}".utf8))
            XCTFail("expected subscriptionRequired")
        } catch let error as PixerateRequestRefusal {
            XCTAssertEqual(error, .subscriptionRequired)
        }
        XCTAssertTrue(store.needsSubscription)
        XCTAssertFalse(store.hasActivePro)

        let countBeforeLatched = transport.requests.count
        do {
            _ = try await store.post(path: "/api/agent/text-lead", body: Data("{}".utf8))
            XCTFail("expected subscriptionRequired while latched")
        } catch let error as PixerateRequestRefusal {
            XCTAssertEqual(error, .subscriptionRequired)
        }
        XCTAssertEqual(transport.requests.count, countBeforeLatched)

        state.endpointReply = (200, [:], #"{"ok":true}"#)
        await store.refreshEntitlements()
        XCTAssertFalse(store.needsSubscription)

        // 429 sets pausedUntil cooldown from Retry-After.
        state.endpointReply = (429, ["Retry-After": "30"], #"{"error":"Slow down"}"#)
        let expectedUntil = state.now.addingTimeInterval(30)
        do {
            _ = try await store.post(path: "/api/agent/text-lead", body: Data("{}".utf8))
            XCTFail("expected rateLimited")
        } catch let error as PixerateRequestRefusal {
            XCTAssertEqual(error, .rateLimited(until: expectedUntil))
        }
        XCTAssertTrue(store.isRateLimited)

        let countBeforeCooldown = transport.requests.count
        do {
            _ = try await store.post(path: "/api/agent/text-lead", body: Data("{}".utf8))
            XCTFail("expected rateLimited during cooldown")
        } catch let error as PixerateRequestRefusal {
            XCTAssertEqual(error, .rateLimited(until: expectedUntil))
        }
        XCTAssertEqual(transport.requests.count, countBeforeCooldown)

        state.now = state.now.addingTimeInterval(31)
        state.endpointReply = (200, [:], #"{"ok":true}"#)
        _ = try await store.post(path: "/api/agent/text-lead", body: Data("{}".utf8))
        XCTAssertNil(store.pausedUntil)

        // 401 signs out the rejected account key and refreshes entitlements.
        state.entitlements = entitlementsJSON([])
        state.endpointReply = (401, [:], #"{"error":"Unauthorized"}"#)
        do {
            _ = try await store.post(path: "/api/agent/text-lead", body: Data("{}".utf8))
            XCTFail("expected signedOut")
        } catch let error as PixerateRequestRefusal {
            XCTAssertEqual(error, .signedOut)
        }
        XCTAssertNil(account.token)
        XCTAssertFalse(account.isAuthenticated)
    }

    func testSendAuthorized401RemintsCustomerSessionAndRetriesInAppStoreBuild() async throws {
        final class Counter: @unchecked Sendable {
            let lock = NSLock()
            var _mints = 0
            var mints: Int { lock.withLock { _mints } }
            func mint() -> Int { lock.withLock { _mints += 1; return _mints } }
        }
        let counter = Counter()
        let transport = MockTransport { request in
            switch request.url?.path {
            case "/api/auth/app-store":
                let n = counter.mint()
                return (200, sessionJSON.replacingOccurrences(of: "pix_asc_token", with: "pix_asc_token_\(n)"))
            case "/api/me/entitlements":
                return (200, entitlementsJSON([PixerateEntitlement.swashPro]))
            case "/api/agent/text-lead":
                let token = request.value(forHTTPHeaderField: PixerateStoreAPI.customerHeader)
                return token == "pix_asc_token_1" ? (401, #"{"error":"Unauthorized"}"#) : (200, #"{"ok":true}"#)
            default:
                return (404, "{}")
            }
        }
        let store = makeStore(storeKit: FakeStoreKit(), transport: transport)
        await store.start()
        XCTAssertTrue(store.hasPro)

        let data = try await store.post(path: "/api/agent/text-lead", body: Data("{}".utf8))
        XCTAssertEqual(String(decoding: data, as: UTF8.self), #"{"ok":true}"#)
        XCTAssertEqual(counter.mints, 2)
        XCTAssertEqual(transport.requests(to: "/api/agent/text-lead").count, 2)
    }

    func testRepeatedStartKeepsRateLimitCooldown() async throws {
        let transport = MockTransport.withHeaders { request in
            switch request.url?.path {
            case "/api/auth/app-store": return (200, [:], sessionJSON)
            case "/api/me/entitlements": return (200, [:], entitlementsJSON([PixerateEntitlement.swashPro]))
            case "/api/agent/text-lead": return (429, ["Retry-After": "60"], #"{"error":"Slow down"}"#)
            default: return (404, [:], "{}")
            }
        }
        let store = makeStore(storeKit: FakeStoreKit(), transport: transport)
        await store.start()
        _ = try? await store.post(path: "/api/agent/text-lead", body: Data("{}".utf8))
        XCTAssertTrue(store.isRateLimited)

        await store.start()
        XCTAssertTrue(store.isRateLimited)
        let before = transport.requests(to: "/api/agent/text-lead").count
        _ = try? await store.post(path: "/api/agent/text-lead", body: Data("{}".utf8))
        XCTAssertEqual(transport.requests(to: "/api/agent/text-lead").count, before)
    }

    func testProSourceStatusTextAndManagedInAppStore() {
        XCTAssertEqual(PixerateProSource.appStore(familyShared: false).statusText(appProName: "Swash Pro"), "Swash Pro")
        XCTAssertEqual(PixerateProSource.appStore(familyShared: true).statusText(appProName: "Swash Pro"), "Swash Pro, shared by your family")
        XCTAssertEqual(PixerateProSource.pixeratePro.statusText(appProName: "Swash Pro"), "Included with Pixerate Pro")
        XCTAssertEqual(PixerateProSource.complimentary.statusText(appProName: "Swash Pro"), "Complimentary")
        XCTAssertTrue(PixerateStore.isManagedInAppStore(.appStore(familyShared: false)))
        XCTAssertFalse(PixerateStore.isManagedInAppStore(.pixeratePro))
    }

    func testDemoModeParsingAndEnvironments() async {
        XCTAssertEqual(PixerateDemoMode.parse(arguments: ["App", "--demo-auth"]), .auth)
        XCTAssertEqual(PixerateDemoMode.parse(arguments: ["App", "--demo-pro"]), .pro)
        XCTAssertEqual(PixerateDemoMode.parse(arguments: ["App", "--demo-unauth"]), .unauth)
        XCTAssertNil(PixerateDemoMode.parse(arguments: ["App"]))

        let config = PixerateStoreConfiguration(
            productIds: [monthly, yearly],
            appEntitlement: PixerateEntitlement.swashPro,
            bundleIdentifier: "com.pixerate.test.demo"
        )

        let authEnv = PixerateStore.demo(.auth, configuration: config, supportId: "DEMO-1111")
        await authEnv.account.restoreSession()
        await authEnv.store.start()
        XCTAssertTrue(authEnv.account.isAuthenticated)
        XCTAssertTrue(authEnv.store.hasPro)
        XCTAssertEqual(authEnv.store.supportId, "DEMO-1111")

        let proEnv = PixerateStore.demo(.pro, configuration: config, supportId: "DEMO-2222")
        await proEnv.store.start()
        XCTAssertFalse(proEnv.account.isAuthenticated)
        XCTAssertTrue(proEnv.store.hasPro)
        XCTAssertEqual(proEnv.store.proSource, .appStore(familyShared: false))
        XCTAssertEqual(proEnv.store.supportId, "DEMO-2222")

        let unauthEnv = PixerateStore.demo(.unauth, configuration: config, supportId: "DEMO-3333")
        await unauthEnv.store.start()
        XCTAssertFalse(unauthEnv.account.isAuthenticated)
        XCTAssertFalse(unauthEnv.store.hasPro)
    }

    func testEveryRequestNamesTheClientWhenOneIsSet() async throws {
        let storeKit = FakeStoreKit()
        let transport = server()
        let store = makeStore(storeKit: storeKit, transport: transport, client: "jazzpaint")
        await store.start()

        XCTAssertFalse(transport.requests.isEmpty)
        for request in transport.requests {
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Pixerate-Client"), "jazzpaint", request.url?.path ?? "")
        }
        let signed = try store.authorizedRequest(path: "/api/agent/paint-lead", body: Data("{}".utf8))
        XCTAssertEqual(signed.value(forHTTPHeaderField: "X-Pixerate-Client"), "jazzpaint")
    }

    func testNoClientSendsNoHeader() async throws {
        let transport = server()
        let store = makeStore(storeKit: FakeStoreKit(), transport: transport)
        await store.start()
        XCTAssertTrue(transport.requests.allSatisfy { $0.value(forHTTPHeaderField: "X-Pixerate-Client") == nil })
    }

}
