import Foundation
import PixerateAccount

/// Zero-network demo modes parsed from launch arguments for SwiftUI previews, UI tests, and
/// screenshot captures. Host apps typically gate `PixerateDemoMode.parse()` behind `#if DEBUG`.
public enum PixerateDemoMode: String, Sendable, Equatable, CaseIterable {
    case auth
    case pro
    case unauth

    /// Parses `--demo-auth`, `--demo-pro`, or `--demo-unauth` from `arguments`.
    public static func parse(arguments: [String] = ProcessInfo.processInfo.arguments) -> PixerateDemoMode? {
        if arguments.contains("--demo-auth") { return .auth }
        if arguments.contains("--demo-pro") { return .pro }
        if arguments.contains("--demo-unauth") { return .unauth }
        return nil
    }
}

/// Stubbed StoreKit client for zero-network demo launches and UI tests.
public struct DemoStoreKitClient: PixerateStoreKitClient {
    public var products: [PixerateStoreProduct]
    public var hasActiveSubscription: Bool
    public var activeProductId: String?

    public init(
        products: [PixerateStoreProduct] = [],
        hasActiveSubscription: Bool = false,
        activeProductId: String? = nil
    ) {
        self.products = products
        self.hasActiveSubscription = hasActiveSubscription
        self.activeProductId = activeProductId ?? products.first?.id
    }

    public func appTransactionJWS() async -> String? {
        "jws_demo_app_transaction"
    }

    public func products(for ids: [String]) async throws -> [PixerateStoreProduct] {
        products.filter { ids.contains($0.id) }
    }

    public func purchase(productId: String) async throws -> PixeratePurchaseOutcome {
        .purchased(
            PixerateStoreTransaction(
                id: 1,
                originalId: 1,
                productId: productId,
                jwsRepresentation: "jws_demo_purchase_\(productId)",
                isXcodeTestEnvironment: false
            )
        )
    }

    public func sync() async throws {}

    public func currentEntitlements() async -> [PixerateStoreTransaction] {
        guard hasActiveSubscription, let productId = activeProductId else { return [] }
        return [
            PixerateStoreTransaction(
                id: 1,
                originalId: 1,
                productId: productId,
                jwsRepresentation: "jws_demo_active",
                isXcodeTestEnvironment: false
            )
        ]
    }

    public func unfinishedTransactions() async -> [PixerateStoreTransaction] { [] }

    public func transactionUpdates() -> AsyncStream<PixerateStoreTransaction> {
        AsyncStream { $0.finish() }
    }
}

/// `URLProtocol` backing `--demo-auth` and `--demo-pro` with offline Pixerate API responses.
///
/// Configure per-session behavior via `URLSessionConfiguration.httpAdditionalHeaders`:
/// - `X-Pixerate-Demo-Entitlement` (defaults to `swash_pro`)
/// - `X-Pixerate-Demo-Product-ID` (defaults to `com.pixerate.app.pro.monthly`)
/// - `X-Pixerate-Demo-Support-ID` (defaults to `DEMO-PRO1`)
public final class DemoPixerateURLProtocol: URLProtocol {
    public static let entitlementHeader = "X-Pixerate-Demo-Entitlement"
    public static let productIdHeader = "X-Pixerate-Demo-Product-ID"
    public static let supportIdHeader = "X-Pixerate-Demo-Support-ID"
    public static let customerTokenHeader = "X-Pixerate-Demo-Customer-Token"

    override public class func canInit(with request: URLRequest) -> Bool { true }
    override public class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override public func stopLoading() {}

    override public func startLoading() {
        let url = request.url ?? PixerateServerDefaults.defaultBaseURL
        let authHeader = request.value(forHTTPHeaderField: "Authorization")
        let customerHeader = request.value(forHTTPHeaderField: PixerateStoreAPI.customerHeader)
        let appEntitlement = request.value(forHTTPHeaderField: Self.entitlementHeader) ?? PixerateEntitlement.swashPro
        let productId = request.value(forHTTPHeaderField: Self.productIdHeader) ?? "com.pixerate.app.pro.monthly"
        let supportId = request.value(forHTTPHeaderField: Self.supportIdHeader) ?? "DEMO-PRO1"
        let mintedCustomerToken = request.value(forHTTPHeaderField: Self.customerTokenHeader) ?? "appstore_demo_pro"

        let (status, body): (Int, String)
        switch url.path {
        case "/api/teams":
            status = 200
            body = """
            {"user":{"id":"user_demo","email":"writer@example.com","displayName":"Demo User"},
             "defaultTeamId":"team_demo",
             "teams":[{"id":"team_demo","name":"Personal","ownerId":"user_demo","planId":"pro"},
                      {"id":"team_studio","name":"Studio","ownerId":"user_other","planId":"free"}]}
            """
        case "/api/auth/app-store":
            status = 200
            body = """
            {"token":"\(mintedCustomerToken)","customer":{"id":"cust_demo_pro","supportId":"\(supportId)"}}
            """
        case "/api/me/entitlements":
            status = 200
            if authHeader != nil {
                body = """
                {"entitlements":["\(PixerateEntitlement.pixeratePro)","\(appEntitlement)"],
                 "grants":[{"entitlement":"\(PixerateEntitlement.pixeratePro)","source":"plan","via":"team","teamId":"team_demo"}],
                 "supportId":"\(supportId)",
                 "customer":{"id":"cust_demo","supportId":"\(supportId)","linkedUserId":"user_demo"},
                 "user":{"id":"user_demo","email":"writer@example.com"}}
                """
            } else if customerHeader == "appstore_demo_pro" {
                body = """
                {"entitlements":["\(appEntitlement)"],
                 "grants":[{"entitlement":"\(appEntitlement)","source":"app_store","via":"customer","productId":"\(productId)","ownership":"PURCHASED"}],
                 "supportId":"\(supportId)",
                 "customer":{"id":"cust_demo_pro","supportId":"\(supportId)"}}
                """
            } else {
                body = """
                {"entitlements":[],"grants":[],"supportId":"\(supportId)","customer":{"id":"cust_demo","supportId":"\(supportId)"}}
                """
            }
        case "/api/billing/apple/verify":
            status = 200
            body = """
            {"entitlements":["\(appEntitlement)"],
             "grants":[{"entitlement":"\(appEntitlement)","source":"app_store","via":"customer","productId":"\(productId)","ownership":"PURCHASED"}],
             "supportId":"\(supportId)",
             "customer":{"id":"cust_demo_pro","supportId":"\(supportId)"}}
            """
        case "/api/app-store/link":
            status = 200
            body = """
            {"customer":{"id":"cust_demo_pro","supportId":"\(supportId)","linkedUserId":"user_demo"}}
            """
        default:
            status = 404
            body = #"{"error":"Not in the demo server."}"#
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// Pre-wired zero-network `PixerateAccountClient`, `PixerateStore`, and `URLSession` for a
/// `PixerateDemoMode` launch.
public struct PixerateDemoEnvironment {
    public let mode: PixerateDemoMode
    public let account: PixerateAccountClient
    public let store: PixerateStore
    public let session: URLSession

    public init(
        mode: PixerateDemoMode,
        account: PixerateAccountClient,
        store: PixerateStore,
        session: URLSession
    ) {
        self.mode = mode
        self.account = account
        self.store = store
        self.session = session
    }
}

extension PixerateStore {
    /// Builds a zero-network demo environment for `--demo-auth`, `--demo-pro`, or `--demo-unauth`.
    @MainActor
    public static func demo(
        _ mode: PixerateDemoMode,
        configuration: PixerateStoreConfiguration,
        products: [PixerateStoreProduct] = [],
        supportId: String = "DEMO-PRO1"
    ) -> PixerateDemoEnvironment {
        var config = configuration
        config.distributionMode = .fixed(.appStore)

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [DemoPixerateURLProtocol.self]
        sessionConfig.httpAdditionalHeaders = [
            DemoPixerateURLProtocol.entitlementHeader: config.appEntitlement,
            DemoPixerateURLProtocol.productIdHeader: config.productIds.first ?? "com.pixerate.app.pro.monthly",
            DemoPixerateURLProtocol.supportIdHeader: supportId,
            DemoPixerateURLProtocol.customerTokenHeader: mode == .unauth ? "appstore_demo_unauth" : "appstore_demo_pro"
        ]
        let session = URLSession(configuration: sessionConfig)

        switch mode {
        case .auth:
            let account = PixerateAccountClient(
                baseURL: config.baseURL,
                tokenStore: InMemoryTokenStore(token: "pix_live_demo", selectedTeamId: "team_demo"),
                session: session
            )
            let customerSession = PixerateCustomerSession(
                token: "appstore_demo_auth",
                expiresAt: nil,
                customer: PixerateAppStoreCustomer(id: "cust_demo", supportId: supportId, linkedUserId: "user_demo")
            )
            let store = PixerateStore(
                configuration: config,
                account: account,
                storeKit: DemoStoreKitClient(products: products),
                transport: URLSessionTransport(session: session),
                sessionStore: InMemoryCustomerSessionStore(customerSession)
            )
            return PixerateDemoEnvironment(mode: mode, account: account, store: store, session: session)

        case .pro:
            let account = PixerateAccountClient(
                baseURL: config.baseURL,
                tokenStore: InMemoryTokenStore(),
                session: session
            )
            let customerSession = PixerateCustomerSession(
                token: "appstore_demo_pro",
                expiresAt: nil,
                customer: PixerateAppStoreCustomer(id: "cust_demo_pro", supportId: supportId)
            )
            let store = PixerateStore(
                configuration: config,
                account: account,
                storeKit: DemoStoreKitClient(
                    products: products,
                    hasActiveSubscription: true,
                    activeProductId: config.productIds.first
                ),
                transport: URLSessionTransport(session: session),
                sessionStore: InMemoryCustomerSessionStore(customerSession)
            )
            return PixerateDemoEnvironment(mode: mode, account: account, store: store, session: session)

        case .unauth:
            let account = PixerateAccountClient(
                baseURL: config.baseURL,
                tokenStore: InMemoryTokenStore(),
                session: session
            )
            let store = PixerateStore(
                configuration: config,
                account: account,
                storeKit: DemoStoreKitClient(products: products),
                transport: URLSessionTransport(session: session),
                sessionStore: InMemoryCustomerSessionStore()
            )
            return PixerateDemoEnvironment(mode: mode, account: account, store: store, session: session)
        }
    }
}
