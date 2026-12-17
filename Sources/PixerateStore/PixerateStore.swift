import Foundation
import Observation
import os
import PixerateAccount

private let storeLogger = Logger(subsystem: "com.pixerate.PixerateStore", category: "Store")

/// An app's Pro subscription: bought in the App Store without needing a Pixerate account, or
/// held through a Pixerate account (Pixerate Pro, a complimentary grant).
///
/// Call `start()` once at launch. It works out whether the app came from the App Store,
/// identifies this Apple Account to the server (an *App Store customer*, the same on every
/// device signed in to it), listens for renewals and Family Sharing changes, loads the
/// products and fetches the entitlements. Then read `hasPro`, `proSource` and `supportId`,
/// and send gated API calls through `sendAuthorized(path:method:body:timeout:isFeatureEnabled:)`.
///
/// Call `accountDidChange()` after signing in to or out of Pixerate.
@MainActor
@Observable
public final class PixerateStore {
    public let configuration: PixerateStoreConfiguration
    /// The Pixerate account, when the app offers sign-in.
    public let account: PixerateAccountClient?

    public private(set) var distribution: PixerateDistribution = .unknown
    /// The app's products, cheapest first. Empty until loaded, and always empty outside the
    /// App Store.
    public private(set) var products: [PixerateStoreProduct] = []
    public private(set) var entitlements: Set<String> = []
    public private(set) var grants: [PixerateEntitlementGrant] = []
    public private(set) var customer: PixerateAppStoreCustomer?
    public private(set) var supportId: String?
    /// Set when the server couldn't be reached and a verified App Store subscription on this
    /// device stands in for it.
    public private(set) var hasOfflinePro = false
    /// Set when `configuration.trustLocalTestTransactions` is enabled and an active StoreKit
    /// transaction from Xcode's `.storekit` environment unlocks Pro locally.
    public private(set) var hasLocalTestPro = false
    public private(set) var isRefreshing = false
    public private(set) var isPurchasing = false
    /// Set after the server responds with HTTP 402 (`subscription_required`). Cleared by the
    /// next refresh or a `2xx` gated request.
    public private(set) var needsSubscription = false
    /// Set after the server responds with HTTP 429 (`Retry-After`).
    public private(set) var pausedUntil: Date?
    /// The last user-facing error (`buy`, `restore`). Background refreshes record into
    /// `backgroundError` instead so launch/refresh failures do not show unprompted UI errors.
    public var lastError: PixerateStoreError?
    /// The most recent non-cancelled error from background work (`start`, `refreshEntitlements`,
    /// `loadProducts`, customer session minting), for diagnostics.
    public private(set) var backgroundError: PixerateStoreError?

    /// Whether a `429` cooldown is currently active.
    public var isRateLimited: Bool {
        guard let pausedUntil else { return false }
        return now() < pausedUntil
    }

    /// The app's Pro is unlocked: its own entitlement or Pixerate Pro, a local Xcode StoreKit
    /// test transaction (when trusted), or (offline) a verified App Store subscription on this device.
    public var hasPro: Bool {
        entitlements.contains(configuration.appEntitlement)
            || entitlements.contains(PixerateEntitlement.pixeratePro)
            || hasLocalTestPro
            || hasOfflinePro
    }

    /// Whether Pro is currently unlocked and neither expired nor latched by a `402` response.
    public var hasActivePro: Bool {
        guard hasPro, !needsSubscription else { return false }
        let current = now()
        let relevant = grants.filter {
            $0.entitlement == configuration.appEntitlement || $0.entitlement == PixerateEntitlement.pixeratePro
        }
        if !relevant.isEmpty, relevant.allSatisfy({ $0.expiresAt != nil && $0.expiresAt! <= current }) {
            return false
        }
        if let team = account?.activeTeam,
           grants.isEmpty,
           let complimentary = team.complimentary,
           team.planId.isEmpty || team.planId == "free",
           !complimentary.isActive(at: current) {
            return false
        }
        return true
    }

    /// Expiry date for a complimentary grant, if present on the store grants or active team.
    public var complimentaryExpiresAt: Date? {
        if let grantExpiry = grants.first(where: \.isComplimentary)?.expiresAt {
            return grantExpiry
        }
        return account?.activeTeam?.complimentary?.expiresAtDate
    }

    /// Where Pro comes from, for Settings. `nil` without Pro.
    public var proSource: PixerateProSource? {
        let relevant = grants.filter {
            $0.entitlement == configuration.appEntitlement || $0.entitlement == PixerateEntitlement.pixeratePro
        }
        if let appStore = relevant.first(where: \.isAppStore) {
            return .appStore(familyShared: appStore.isFamilyShared && !relevant.contains { $0.isAppStore && !$0.isFamilyShared })
        }
        if relevant.contains(where: \.isComplimentary) { return .complimentary }
        if entitlements.contains(PixerateEntitlement.pixeratePro) { return .pixeratePro }
        if entitlements.contains(configuration.appEntitlement) { return .plan }
        if hasLocalTestPro { return .appStore(familyShared: localTestFamilyShared) }
        if hasOfflinePro { return .offline }
        return nil
    }

    /// Whether `source` is managed through App Store subscriptions.
    public static func isManagedInAppStore(_ source: PixerateProSource?) -> Bool {
        source?.isManagedInAppStore == true
    }

    /// Purchases can be offered.
    public var canPurchase: Bool { distribution == .appStore }

    @ObservationIgnored private let storeKit: any PixerateStoreKitClient
    @ObservationIgnored private let transport: any PixerateHTTPTransport
    @ObservationIgnored private let sessionStore: any PixerateCustomerSessionStore
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var session: PixerateCustomerSession?
    @ObservationIgnored private var updatesTask: Task<Void, Never>?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var hasLoadedEntitlements = false
    @ObservationIgnored private var localTestFamilyShared = false
    /// When a customer session was last asked for, so a store without one (minting failed at
    /// launch, usually offline) asks again, but not on every refresh or request.
    @ObservationIgnored private var lastSessionAttempt: Date?

    /// The least time between two attempts to mint a customer session the store doesn't have.
    public static let sessionRecoveryInterval: TimeInterval = 30

    public init(
        configuration: PixerateStoreConfiguration,
        account: PixerateAccountClient? = nil,
        storeKit: any PixerateStoreKitClient = LiveStoreKitClient(),
        transport: any PixerateHTTPTransport = URLSessionTransport(),
        sessionStore: (any PixerateCustomerSessionStore)? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.configuration = configuration
        self.account = account
        self.storeKit = storeKit
        self.transport = transport
        self.sessionStore = sessionStore ?? KeychainCustomerSessionStore(account: configuration.bundleIdentifier)
        self.now = now
        self.session = self.sessionStore.load()
        self.customer = session?.customer
        self.supportId = session?.customer.supportId
    }

    // MARK: - Launch

    /// Sets everything up. Safe to call more than once; later calls only refresh.
    public func start() async {
        if lastError?.isCancellation == true {
            lastError = nil
        }
        // `refreshEntitlements()` clears `needsSubscription`; a `429` cooldown is left alone so
        // calling `start()` again (e.g. on every foreground) can't bypass `Retry-After`.
        guard !started else {
            await refreshEntitlements()
            return
        }
        started = true
        distribution = await resolveDistribution()

        if distribution == .appStore {
            listenForUpdates()
            for transaction in await storeKit.unfinishedTransactions() {
                await handle(transaction, finish: true, refresh: false, userInitiated: false)
            }
            await loadProducts()
        }
        await refreshEntitlements()
    }

    /// Call after signing in to or out of Pixerate, or changing team.
    public func accountDidChange() async {
        resetRefusals()
        await refreshEntitlements()
    }

    /// Clears `needsSubscription` and `pausedUntil` latches.
    public func resetRefusals() {
        needsSubscription = false
        pausedUntil = nil
    }

    private func resolveDistribution() async -> PixerateDistribution {
        switch configuration.distributionMode {
        case .fixed(let distribution):
            if distribution == .appStore { await ensureCustomerSession(userInitiated: false) }
            return distribution
        case .automatic:
            #if os(macOS)
            // A downloaded Mac app has no App Store receipt. Asking StoreKit anyway can show an
            // App Store sign-in prompt, so don't.
            let receipt = Bundle.main.bundleURL.appendingPathComponent("Contents/_MASReceipt/receipt")
            guard FileManager.default.fileExists(atPath: receipt.path) else { return .direct }
            #endif
            guard await storeKit.appTransactionJWS() != nil else { return .direct }
            await ensureCustomerSession(userInitiated: false)
            return .appStore
        }
    }

    private func listenForUpdates() {
        guard updatesTask == nil else { return }
        let stream = storeKit.transactionUpdates()
        updatesTask = Task { [weak self] in
            for await transaction in stream {
                guard let self else { return }
                await self.handle(transaction, finish: true, userInitiated: false)
            }
        }
    }

    private func loadProducts() async {
        do {
            products = try await storeKit.products(for: configuration.productIds).sorted { $0.price < $1.price }
        } catch {
            recordNetworkError(error, userInitiated: false)
        }
    }

    // MARK: - Customer session

    /// Mints (or reuses) the App Store customer token. Returns whether one is available.
    @discardableResult
    ///
    /// Without an `AppTransaction` (macOS TestFlight builds can't read one), a user-initiated
    /// call asks the App Store to refresh it, then falls back to `transactionJWS`: a signed
    /// purchase whose `appTransactionId` identifies the same customer on the server.
    private func ensureCustomerSession(
        forceNew: Bool = false,
        userInitiated: Bool = false,
        transactionJWS: String? = nil
    ) async -> Bool {
        if !forceNew, let session, session.isFresh(at: now()) { return true }
        lastSessionAttempt = now()
        var proof: [String: String]?
        if let jws = await storeKit.appTransactionJWS() {
            proof = ["appTransaction": jws]
        } else if userInitiated, let jws = await storeKit.refreshedAppTransactionJWS() {
            proof = ["appTransaction": jws]
        } else if let transactionJWS {
            storeLogger.notice("No AppTransaction; identifying the App Store customer from a signed transaction")
            proof = ["signedTransactionInfo": transactionJWS]
        }
        guard let proof else { return session != nil }
        do {
            let body = try JSONSerialization.data(withJSONObject: proof)
            let (data, http) = try await transport.send(request(PixerateStoreAPI.appStoreSessionPath, method: "POST", body: body))
            guard (200..<300).contains(http.statusCode) else {
                recordError(rejection(http.statusCode, data, path: PixerateStoreAPI.appStoreSessionPath), userInitiated: userInitiated)
                return session != nil
            }
            let decoded = try JSONDecoder.pixerateStore.decode(AppStoreSessionResponse.self, from: data)
            let minted = PixerateCustomerSession(token: decoded.token, expiresAt: decoded.expiresAt, customer: decoded.customer)
            session = minted
            sessionStore.save(minted)
            customer = minted.customer
            if supportId == nil { supportId = minted.customer.supportId }
            return true
        } catch {
            recordNetworkError(error, userInitiated: userInitiated)
            return session != nil
        }
    }

    /// In the App Store build with no customer session, mints one, at most every
    /// `sessionRecoveryInterval`. Without this, a launch whose mint failed (no network yet, a
    /// server error) unlocks Pro from the offline fallback, then refuses every gated request as
    /// `.signedOut` until the app is relaunched or purchases are restored, even once the
    /// network is back.
    @discardableResult
    private func recoverCustomerSessionIfNeeded() async -> Bool {
        guard distribution == .appStore, customerToken == nil else { return customerToken != nil }
        if let last = lastSessionAttempt, now().timeIntervalSince(last) < Self.sessionRecoveryInterval {
            return false
        }
        let recovered = await ensureCustomerSession(userInitiated: false)
        if recovered { storeLogger.notice("Minted the App Store customer session the store started without") }
        return recovered && customerToken != nil
    }

    // MARK: - Purchases

    /// Buys a product. Returns `true` once the server has accepted it (or unlocked locally for
    /// trusted Xcode `.storekit` test transactions).
    @discardableResult
    public func buy(_ productId: String) async -> Bool {
        guard canPurchase else {
            lastError = .notAppStoreBuild
            return false
        }
        lastError = nil
        isPurchasing = true
        defer { isPurchasing = false }
        do {
            switch try await storeKit.purchase(productId: productId) {
            case .purchased(let transaction):
                return await handle(transaction, finish: true, userInitiated: true)
            case .pending, .cancelled:
                return false
            }
        } catch {
            recordNetworkError(error, userInitiated: true)
            return false
        }
    }

    /// Restore Purchases: syncs with the App Store and sends every current subscription to the
    /// server. Returns whether Pro is unlocked afterwards.
    @discardableResult
    public func restore() async -> Bool {
        guard canPurchase else {
            lastError = .notAppStoreBuild
            return false
        }
        lastError = nil
        isPurchasing = true
        defer { isPurchasing = false }
        do {
            try await storeKit.sync()
        } catch {
            recordNetworkError(error, userInitiated: true)
        }
        await ensureCustomerSession(userInitiated: true)
        for transaction in await storeKit.currentEntitlements() where configuration.productIds.contains(transaction.productId) {
            await handle(transaction, finish: false, refresh: false, userInitiated: true)
        }
        await refreshEntitlements()
        return hasPro
    }

    /// Sends one of the app's verified transactions to the server, then finishes it, but only
    /// after the server accepted it, so StoreKit delivers it again otherwise.
    @discardableResult
    private func handle(_ transaction: PixerateStoreTransaction, finish: Bool, refresh: Bool = true, userInitiated: Bool) async -> Bool {
        guard configuration.productIds.contains(transaction.productId) else { return false }

        if configuration.trustLocalTestTransactions, transaction.isXcodeTestEnvironment {
            hasLocalTestPro = true
            localTestFamilyShared = transaction.isFamilyShared
            needsSubscription = false
            if finish { await transaction.finish() }
            return true
        }

        guard await ensureCustomerSession(userInitiated: userInitiated, transactionJWS: transaction.jwsRepresentation),
              let session else {
            recordError(.customerSessionUnavailable, userInitiated: userInitiated)
            return false
        }
        do {
            let body = try JSONSerialization.data(withJSONObject: ["signedTransactionInfo": transaction.jwsRepresentation])
            var req = request(PixerateStoreAPI.verifyPath, method: "POST", body: body)
            req.setValue(session.token, forHTTPHeaderField: PixerateStoreAPI.customerHeader)
            let (data, http) = try await transport.send(req)
            guard (200..<300).contains(http.statusCode) else {
                recordError(rejection(http.statusCode, data, path: PixerateStoreAPI.verifyPath), userInitiated: userInitiated)
                return false
            }
            if finish { await transaction.finish() }
            needsSubscription = false
            if let payload = try? JSONDecoder.pixerateStore.decode(PixerateEntitlements.self, from: data),
               !payload.entitlements.isEmpty || !payload.grants.isEmpty {
                apply(payload)
            } else if refresh {
                await refreshEntitlements()
            }
            return true
        } catch {
            recordNetworkError(error, userInitiated: userInitiated)
            return false
        }
    }

    // MARK: - Entitlements

    /// Fetches the entitlements for this App Store customer and the signed-in account.
    public func refreshEntitlements() async {
        if lastError?.isCancellation == true {
            lastError = nil
        }
        needsSubscription = false
        defer { hasLoadedEntitlements = true }

        if customerToken == nil, accountToken == nil {
            await recoverCustomerSessionIfNeeded()
        }
        guard customerToken != nil || accountToken != nil else {
            apply(PixerateEntitlements(supportId: session?.customer.supportId, customer: session?.customer))
            // In the App Store build, no customer token means minting it failed (usually no
            // network), so a verified subscription on this device stands in.
            await refreshLocalTestPro()
            await applyOfflineFallback(serverReachable: distribution != .appStore)
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }
        do {
            var (data, http) = try await transport.send(authorizedRequestUnchecked(PixerateStoreAPI.entitlementsPath, method: "GET"))
            if http.statusCode == 401, distribution == .appStore, await ensureCustomerSession(forceNew: true, userInitiated: false) {
                (data, http) = try await transport.send(authorizedRequestUnchecked(PixerateStoreAPI.entitlementsPath, method: "GET"))
            }
            guard (200..<300).contains(http.statusCode) else {
                recordError(rejection(http.statusCode, data, path: PixerateStoreAPI.entitlementsPath), userInitiated: false)
                await refreshLocalTestPro()
                await applyOfflineFallback(serverReachable: http.statusCode < 500)
                return
            }
            backgroundError = nil
            apply(try JSONDecoder.pixerateStore.decode(PixerateEntitlements.self, from: data))
            hasOfflinePro = false
            await refreshLocalTestPro()
        } catch {
            recordNetworkError(error, userInitiated: false)
            await refreshLocalTestPro()
            await applyOfflineFallback(serverReachable: false)
        }
    }

    private func refreshLocalTestPro() async {
        guard configuration.trustLocalTestTransactions, distribution == .appStore else {
            hasLocalTestPro = false
            localTestFamilyShared = false
            return
        }
        let date = now()
        if let active = await storeKit.currentEntitlements().first(where: {
            $0.isXcodeTestEnvironment && configuration.productIds.contains($0.productId) && $0.isActive(at: date)
        }) {
            hasLocalTestPro = true
            localTestFamilyShared = active.isFamilyShared
        } else {
            hasLocalTestPro = false
            localTestFamilyShared = false
        }
    }

    private func apply(_ payload: PixerateEntitlements) {
        entitlements = Set(payload.entitlements)
        grants = payload.grants
        if let customer = payload.customer {
            self.customer = customer
            if var session, session.customer != customer {
                session.customer = customer
                self.session = session
                sessionStore.save(session)
            }
        }
        supportId = payload.supportId ?? customer?.supportId
    }

    /// Without the server, a verified, active App Store subscription on this device keeps Pro
    /// showing as unlocked. Server features still need the network.
    private func applyOfflineFallback(serverReachable: Bool) async {
        guard !serverReachable, distribution == .appStore else {
            hasOfflinePro = false
            return
        }
        let date = now()
        hasOfflinePro = await storeKit.currentEntitlements().contains {
            configuration.productIds.contains($0.productId) && $0.isActive(at: date)
        }
    }

    // MARK: - Linking to a Pixerate account

    /// Links this App Store customer to the signed-in Pixerate account, so its purchases show
    /// on the web. Throws `.linkedElsewhere` when another account has it; ask, then call again
    /// with `confirmMove: true`.
    public func link(confirmMove: Bool = false) async throws {
        guard customerToken != nil, accountToken != nil else { throw PixerateStoreError.unauthenticated }
        var body: [String: Any] = [:]
        if confirmMove { body["confirmMove"] = true }
        try await sendLink(method: "POST", body: JSONSerialization.data(withJSONObject: body))
    }

    /// Unlinks this App Store customer from the signed-in Pixerate account.
    public func unlink() async throws {
        guard customerToken != nil, accountToken != nil else { throw PixerateStoreError.unauthenticated }
        try await sendLink(method: "DELETE", body: nil)
    }

    private func sendLink(method: String, body: Data?) async throws {
        let data: Data
        let http: HTTPURLResponse
        do {
            (data, http) = try await transport.send(authorizedRequestUnchecked(PixerateStoreAPI.linkPath, method: method, body: body))
        } catch {
            throw PixerateStoreError.network(error.localizedDescription)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw rejection(http.statusCode, data, path: PixerateStoreAPI.linkPath)
        }
        struct LinkResponse: Decodable { var customer: PixerateAppStoreCustomer? }
        if let linked = try? JSONDecoder.pixerateStore.decode(LinkResponse.self, from: data).customer {
            customer = linked
        }
        await refreshEntitlements()
    }

    // MARK: - Requests

    /// Sends an entitlement-gated request carrying the App Store customer header (when available)
    /// and the Pixerate account bearer key (when signed in), and returns the response body.
    ///
    /// In the App Store build without a customer session it first mints one
    /// (at most every `sessionRecoveryInterval`).
    ///
    /// Pre-flight checks refuse without hitting the network when:
    /// - `isFeatureEnabled()` returns `false` (`.featureOff`)
    /// - neither an App Store customer session nor a Pixerate account token exists (`.signedOut`)
    /// - Pro is not unlocked or is expired / `402`-latched (`.subscriptionRequired`)
    /// - a `429 Retry-After` cooldown is still active (`.rateLimited(until:)`)
    ///
    /// Responses handle `401` (in the App Store build, mint a fresh customer token and retry once;
    /// then sign out a rejected account key and refresh), `402` (latch
    /// `needsSubscription`), and `429` (`Retry-After` cooldown in `pausedUntil`).
    public func sendAuthorized(
        path: String,
        method: String = "POST",
        body: Data? = nil,
        timeout: TimeInterval? = nil,
        isFeatureEnabled: () -> Bool = { true }
    ) async throws -> Data {
        guard isFeatureEnabled() else { throw PixerateRequestRefusal.featureOff }
        // A store that started without its customer session (offline at launch) gets one now,
        // then its entitlements from the server rather than the offline fallback
        if customerToken == nil, accountToken == nil, await recoverCustomerSessionIfNeeded() {
            await refreshEntitlements()
        }
        guard customerToken != nil || accountToken != nil else {
            throw PixerateRequestRefusal.signedOut
        }
        if let pausedUntil {
            if now() < pausedUntil {
                throw PixerateRequestRefusal.rateLimited(until: pausedUntil)
            }
            self.pausedUntil = nil
        }
        if let account, account.token != nil, !account.isAuthenticated {
            await account.restoreSession()
            if !account.isAuthenticated && customer == nil && customerToken == nil {
                throw PixerateRequestRefusal.signedOut
            }
        }
        if !hasLoadedEntitlements {
            await refreshEntitlements()
        }
        guard hasActivePro else {
            throw PixerateRequestRefusal.subscriptionRequired
        }

        func makeRequest() throws -> URLRequest {
            var req: URLRequest
            do {
                req = try authorizedRequest(path: path, method: method, body: body)
            } catch {
                throw PixerateRequestRefusal.signedOut
            }
            if let timeout {
                req.timeoutInterval = timeout
            }
            return req
        }

        var (data, http) = try await transport.send(try makeRequest())
        // A stale App Store customer token is the likelier cause of a 401 in the App Store
        // build: mint a fresh one and retry once before blaming the account key.
        if http.statusCode == 401, distribution == .appStore, customerToken != nil,
           await ensureCustomerSession(forceNew: true, userInitiated: false) {
            (data, http) = try await transport.send(try makeRequest())
        }
        switch http.statusCode {
        case 200..<300:
            needsSubscription = false
            return data
        case 401:
            if accountToken != nil {
                account?.signOut()
            }
            hasLoadedEntitlements = false
            await accountDidChange()
            throw PixerateRequestRefusal.signedOut
        case 402:
            needsSubscription = true
            throw PixerateRequestRefusal.subscriptionRequired
        case 429:
            let seconds = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init) ?? 30
            let until = now().addingTimeInterval(max(1, seconds))
            pausedUntil = until
            throw PixerateRequestRefusal.rateLimited(until: until)
        default:
            let decoded = try? JSONDecoder().decode(ServerErrorBody.self, from: data)
            throw PixerateRequestRefusal.failed(status: http.statusCode, message: decoded?.resolvedMessage)
        }
    }

    /// Convenience wrapper around `sendAuthorized(path:method:body:timeout:isFeatureEnabled:)` for JSON `POST` calls.
    public func post(
        path: String,
        body: Data,
        timeout: TimeInterval? = nil,
        isFeatureEnabled: () -> Bool = { true }
    ) async throws -> Data {
        try await sendAuthorized(
            path: path,
            method: "POST",
            body: body,
            timeout: timeout,
            isFeatureEnabled: isFeatureEnabled
        )
    }

    /// A request to the Pixerate server carrying the App Store customer token and, when signed
    /// in, the account's key, so gated endpoints see both. Throws `.unauthenticated` with
    /// neither.
    public func authorizedRequest(path: String, method: String = "POST", body: Data? = nil) throws -> URLRequest {
        guard customerToken != nil || accountToken != nil else { throw PixerateStoreError.unauthenticated }
        return authorizedRequestUnchecked(path, method: method, body: body)
    }

    private var customerToken: String? { session?.token }

    private var accountToken: String? {
        guard let token = account?.token, !token.isEmpty else { return nil }
        return token
    }

    private func authorizedRequestUnchecked(_ path: String, method: String, body: Data? = nil) -> URLRequest {
        var req = request(path, method: method, body: body)
        if let customerToken { req.setValue(customerToken, forHTTPHeaderField: PixerateStoreAPI.customerHeader) }
        if let accountToken { req.setValue("Bearer \(accountToken)", forHTTPHeaderField: "Authorization") }
        return req
    }

    private func request(_ path: String, method: String, body: Data? = nil) -> URLRequest {
        let base = configuration.baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var req = URLRequest(url: URL(string: base + (path.hasPrefix("/") ? path : "/" + path))!)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if let client = configuration.client { req.setValue(client, forHTTPHeaderField: PixerateStoreAPI.clientHeader) }
        req.httpBody = body
        return req
    }

    private func recordNetworkError(_ error: any Error, userInitiated: Bool) {
        if PixerateStoreError.isCancellation(error) {
            return
        }
        recordError(.network(error.localizedDescription), userInitiated: userInitiated)
    }

    private func recordError(_ error: PixerateStoreError, userInitiated: Bool) {
        if error.isCancellation {
            return
        }
        if userInitiated {
            lastError = error
        } else {
            backgroundError = error
        }
    }

    private func rejection(_ status: Int, _ data: Data, path: String) -> PixerateStoreError {
        let body = try? JSONDecoder().decode(ServerErrorBody.self, from: data)
        let message = body?.resolvedMessage
        let code = body?.code
        storeLogger.error("PixerateStore request failed: path=\(path, privacy: .public) status=\(status) code=\(code ?? "none", privacy: .public)")
        switch (status, code) {
        case (409, "linked_elsewhere"): return .linkedElsewhere
        case (429, "relink_limited"): return .relinkLimited
        case (401, _) where code == nil || code == "unauthenticated": return .unauthenticated
        default: return .serverRejected(status: status, code: code, message: message)
        }
    }

    // MARK: - Previews

    /// For previews and screenshots: fixed state, no StoreKit or network.
    public static func preview(
        configuration: PixerateStoreConfiguration = .init(productIds: [], appEntitlement: PixerateEntitlement.swashPro, bundleIdentifier: "preview"),
        distribution: PixerateDistribution = .appStore,
        products: [PixerateStoreProduct] = [],
        entitlements: PixerateEntitlements = PixerateEntitlements()
    ) -> PixerateStore {
        let store = PixerateStore(
            configuration: configuration,
            storeKit: PreviewStoreKitClient(),
            transport: PreviewTransport(),
            sessionStore: InMemoryCustomerSessionStore()
        )
        store.started = true
        store.hasLoadedEntitlements = true
        store.distribution = distribution
        store.products = products
        store.apply(entitlements)
        return store
    }
}

/// Does nothing; for `PixerateStore.preview`.
private struct PreviewStoreKitClient: PixerateStoreKitClient {
    func appTransactionJWS() async -> String? { nil }
    func products(for ids: [String]) async throws -> [PixerateStoreProduct] { [] }
    func purchase(productId: String) async throws -> PixeratePurchaseOutcome { .cancelled }
    func sync() async throws {}
    func currentEntitlements() async -> [PixerateStoreTransaction] { [] }
    func unfinishedTransactions() async -> [PixerateStoreTransaction] { [] }
    func transactionUpdates() -> AsyncStream<PixerateStoreTransaction> { AsyncStream { $0.finish() } }
}

/// Never reaches a server; for `PixerateStore.preview`.
private struct PreviewTransport: PixerateHTTPTransport {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        throw URLError(.notConnectedToInternet)
    }
}
