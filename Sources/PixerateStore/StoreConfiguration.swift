import Foundation

/// How the app was installed, which decides whether it may sell anything through the App Store.
public enum PixerateDistribution: String, Sendable, Equatable {
    /// Installed from the App Store (or TestFlight, or run from Xcode with a StoreKit
    /// configuration). Purchases are offered.
    case appStore
    /// Installed some other way (a notarized download, a Homebrew cask, a build from source).
    /// Purchases are never offered; Pro comes only from signing in to Pixerate.
    case direct
    /// Not worked out yet (`start()` hasn't run).
    case unknown
}

/// How `PixerateStore` decides the distribution.
public enum PixerateDistributionMode: Sendable, Equatable {
    /// Ask StoreKit. On macOS, an app without a Mac App Store receipt is treated as `.direct`
    /// without asking StoreKit, so a downloaded app never shows an App Store sign-in prompt.
    case automatic
    /// Use this distribution. Apps that know at build time (an `APP_STORE` compile flag, or a
    /// debug build run with a StoreKit configuration file) can say so here.
    case fixed(PixerateDistribution)
}

/// Default server configuration keys shared across Pixerate host apps.
public enum PixerateServerDefaults {
    /// Environment variable overriding the Pixerate server address.
    public static let environmentKey = "PIXERATE_URL"
    /// `UserDefaults` key overriding the Pixerate server address when `PIXERATE_URL` is unset.
    public static let baseURLDefaultsKey = "pixerateBaseURL"
    /// Default production Pixerate server address.
    public static let defaultBaseURL = URL(string: "https://pixerate.com")!
}

/// What one app sells and where its server is.
public struct PixerateStoreConfiguration: Sendable {
    /// Default for `trustLocalTestTransactions`: enabled in `DEBUG` builds so Xcode `.storekit`
    /// testing unlocks Pro locally without hitting the server, disabled in Release builds.
    public static var defaultTrustLocalTestTransactions: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    /// The Pixerate server. Default `https://pixerate.com`.
    public var baseURL: URL
    /// The app's auto-renewable subscription product ids, as set up in App Store Connect.
    public var productIds: [String]
    /// The entitlement the app's Pro unlocks, e.g. `"swash_pro"`. Pixerate Pro
    /// (`"pixerate_pro"`) always counts too.
    public var appEntitlement: String
    /// The app's bundle id; it names the Keychain item that keeps the customer token.
    public var bundleIdentifier: String
    public var distributionMode: PixerateDistributionMode
    /// When `true`, verified StoreKit transactions from Xcode's local `.storekit` test environment
    /// (`Transaction.Environment.xcode`) unlock Pro locally without sending JWS to the server.
    public var trustLocalTestTransactions: Bool
    /// Which app is calling, sent as `X-Pixerate-Client` on every request so the server's
    /// telemetry can tell the apps apart. A `ServiceClient` value from `@pixerate/schemas`,
    /// such as `"swash"` or `"jazzpaint"`. `nil` sends no header (the server then assumes `pixerate`).
    public var client: String?

    public init(
        baseURL: URL = PixerateServerDefaults.defaultBaseURL,
        productIds: [String],
        appEntitlement: String,
        bundleIdentifier: String = Bundle.main.bundleIdentifier ?? "com.pixerate.app",
        distributionMode: PixerateDistributionMode = .automatic,
        trustLocalTestTransactions: Bool = Self.defaultTrustLocalTestTransactions,
        client: String? = nil
    ) {
        self.baseURL = baseURL
        self.productIds = productIds
        self.appEntitlement = appEntitlement
        self.bundleIdentifier = bundleIdentifier
        self.distributionMode = distributionMode
        self.trustLocalTestTransactions = trustLocalTestTransactions
        self.client = client
    }

    /// Resolves the Pixerate server base URL in precedence order:
    /// `PIXERATE_URL` environment variable -> `UserDefaults` (`pixerateBaseURL`) -> `https://pixerate.com`.
    /// Only valid `http` or `https` URLs with a non-nil host are accepted.
    public static func resolveBaseURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard,
        defaultsKey: String = PixerateServerDefaults.baseURLDefaultsKey,
        fallback: URL = PixerateServerDefaults.defaultBaseURL
    ) -> URL {
        for candidate in [environment[PixerateServerDefaults.environmentKey], defaults.string(forKey: defaultsKey)] {
            if let candidate,
               let url = URL(string: candidate.trimmingCharacters(in: .whitespacesAndNewlines)),
               let scheme = url.scheme?.lowercased(),
               scheme == "https" || scheme == "http",
               url.host != nil {
                return url
            }
        }
        return fallback
    }
}

/// Entitlement ids the Pixerate server knows.
public enum PixerateEntitlement {
    public static let pixeratePro = "pixerate_pro"
    public static let swashPro = "swash_pro"
    public static let jazzPaintPro = "jazzpaint_pro"
}

/// Server paths and headers, in one place.
enum PixerateStoreAPI {
    static let appStoreSessionPath = "/api/auth/app-store"
    static let verifyPath = "/api/billing/apple/verify"
    static let entitlementsPath = "/api/me/entitlements"
    static let linkPath = "/api/app-store/link"
    static let customerHeader = "X-Pixerate-App-Store-Customer"
    static let clientHeader = "X-Pixerate-Client"
}
