import Foundation

/// The App Store customer the server knows this Apple Account (for this app) as.
public struct PixerateAppStoreCustomer: Codable, Sendable, Equatable {
    public var id: String
    public var supportId: String?
    public var linkedUserId: String?

    public init(id: String, supportId: String? = nil, linkedUserId: String? = nil) {
        self.id = id
        self.supportId = supportId
        self.linkedUserId = linkedUserId
    }
}

/// One reason the person has an entitlement.
public struct PixerateEntitlementGrant: Codable, Sendable, Equatable, Hashable {
    /// `pixerate_pro`, `swash_pro`, `jazzpaint_pro`, …
    public var entitlement: String
    /// `app_store`, `plan` or `complimentary` (kept as a string so new sources decode).
    public var source: String
    /// `customer`, `team` or `organization`.
    public var via: String?
    public var teamId: String?
    public var productId: String?
    /// `PURCHASED` or `FAMILY_SHARED` for App Store grants.
    public var ownership: String?
    /// When it ends. `nil`: no end (or not known).
    public var expiresAt: Date?

    public init(
        entitlement: String,
        source: String,
        via: String? = nil,
        teamId: String? = nil,
        productId: String? = nil,
        ownership: String? = nil,
        expiresAt: Date? = nil
    ) {
        self.entitlement = entitlement
        self.source = source
        self.via = via
        self.teamId = teamId
        self.productId = productId
        self.ownership = ownership
        self.expiresAt = expiresAt
    }

    public var isAppStore: Bool { source == "app_store" }
    public var isComplimentary: Bool { source == "complimentary" }
    public var isFamilyShared: Bool { ownership == "FAMILY_SHARED" }
}

/// `GET /api/me/entitlements`.
public struct PixerateEntitlements: Codable, Sendable, Equatable {
    public var entitlements: [String]
    public var grants: [PixerateEntitlementGrant]
    public var supportId: String?
    public var customer: PixerateAppStoreCustomer?
    public var user: User?

    public struct User: Codable, Sendable, Equatable {
        public var id: String
        public var email: String?

        public init(id: String, email: String? = nil) {
            self.id = id
            self.email = email
        }
    }

    public init(
        entitlements: [String] = [],
        grants: [PixerateEntitlementGrant] = [],
        supportId: String? = nil,
        customer: PixerateAppStoreCustomer? = nil,
        user: User? = nil
    ) {
        self.entitlements = entitlements
        self.grants = grants
        self.supportId = supportId
        self.customer = customer
        self.user = user
    }

    enum CodingKeys: String, CodingKey {
        case entitlements, grants, supportId, customer, user
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        entitlements = try c.decodeIfPresent([String].self, forKey: .entitlements) ?? []
        grants = try c.decodeIfPresent([PixerateEntitlementGrant].self, forKey: .grants) ?? []
        supportId = try c.decodeIfPresent(String.self, forKey: .supportId)
        customer = try c.decodeIfPresent(PixerateAppStoreCustomer.self, forKey: .customer)
        user = try c.decodeIfPresent(User.self, forKey: .user)
    }
}

/// `POST /api/auth/app-store`.
struct AppStoreSessionResponse: Decodable, Sendable {
    var token: String
    var expiresAt: Date?
    var customer: PixerateAppStoreCustomer
}

/// The JSON error body the server sends with 4xx/5xx responses.
struct ServerErrorBody: Decodable, Sendable {
    var error: String?
    var message: String?
    var code: String?

    var resolvedMessage: String? {
        for candidate in [error, message] {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }
}

/// Where the person's Pro comes from, most specific first. Apps use it for Settings text.
public enum PixerateProSource: Sendable, Equatable {
    /// Bought in the App Store by this Apple Account, or shared with it by their family.
    case appStore(familyShared: Bool)
    /// A complimentary grant from Pixerate.
    case complimentary
    /// Pixerate Pro, which includes every app's Pro.
    case pixeratePro
    /// A team plan for this app (not Pixerate Pro).
    case plan
    /// The server couldn't be reached; a verified App Store subscription on this device is
    /// standing in until it can.
    case offline

    /// Whether this entitlement is managed in App Store subscriptions.
    public var isManagedInAppStore: Bool {
        if case .appStore = self { return true }
        return false
    }

    /// Standard Settings status copy for this Pro source.
    public func statusText(appProName: String = "Pro") -> String {
        switch self {
        case .appStore(familyShared: false):
            return appProName
        case .appStore(familyShared: true):
            return "\(appProName), shared by your family"
        case .pixeratePro:
            return "Included with Pixerate Pro"
        case .complimentary:
            return "Complimentary"
        case .plan, .offline:
            return appProName
        }
    }
}

/// Why an entitlement-gated request through `PixerateStore.sendAuthorized` / `post` failed or refused.
public enum PixerateRequestRefusal: Error, Sendable, Equatable {
    /// Neither an App Store customer session nor a signed-in Pixerate account is available.
    case signedOut
    /// The feature that asked is off.
    case featureOff
    /// Pro is not unlocked. Nothing is sent until entitlements are refreshed or Pro is bought.
    case subscriptionRequired
    /// The server asked the app to wait (HTTP 429). Nothing is sent before this time.
    case rateLimited(until: Date)
    /// Any other failure, with the HTTP status code and server message when provided.
    case failed(status: Int, message: String?)
}

public enum PixerateStoreError: LocalizedError, Sendable, Equatable {
    /// Purchases aren't offered: the app wasn't installed from the App Store.
    case notAppStoreBuild
    /// Neither an App Store customer session nor a Pixerate sign-in is available.
    case unauthenticated
    /// The App Store customer session could not be minted (e.g. server unreachable or unavailable).
    case customerSessionUnavailable
    /// This App Store purchase is linked to another Pixerate account. Ask, then call
    /// `link(confirmMove: true)`.
    case linkedElsewhere
    /// The purchase has been moved between accounts too often recently.
    case relinkLimited
    /// The server refused, with its `code` and message when it sent them.
    case serverRejected(status: Int, code: String?, message: String?)
    /// The server couldn't be reached.
    case network(String)

    /// True for a request that was cancelled rather than one that failed.
    public var isCancellation: Bool {
        if case .network(let message) = self {
            return Self.isCancellationMessage(message)
        }
        return false
    }

    /// Matches bare cancellation strings (`"cancelled"` / `"canceled"`) without hiding real
    /// messages that happen to mention a cancelled subscription.
    public static func isCancellationMessage(_ message: String) -> Bool {
        let trimmed = message
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            .lowercased()
        return trimmed == "cancelled" || trimmed == "canceled"
    }

    /// True when `error` represents task or URLSession cancellation.
    public static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }

    public var errorDescription: String? {
        switch self {
        case .notAppStoreBuild:
            return "Purchases are only available in the App Store version."
        case .unauthenticated:
            return "Sign in to Pixerate or buy Pro in the App Store version."
        case .customerSessionUnavailable:
            return "Couldn't reach the Pixerate store. Your purchase is safe and will be sent when you're back online."
        case .linkedElsewhere:
            return "This App Store purchase is linked to another Pixerate account."
        case .relinkLimited:
            return "This purchase has been moved between accounts too often. Try again later."
        case .serverRejected(let status, let code, let message):
            if let message, !message.isEmpty {
                let genericStatusPhrases: Set<String> = [
                    "not found",
                    "internal server error",
                    "bad gateway",
                    "service unavailable"
                ]
                if genericStatusPhrases.contains(message.lowercased()) {
                    return "Pixerate couldn't complete the request (\(status): \(message)). Try again later."
                }
                return message
            }
            if let code, !code.isEmpty {
                return "Pixerate couldn't complete the request (\(status), \(code)). Try again later."
            }
            return "Pixerate couldn't complete the request (\(status)). Try again later."
        case .network(let message):
            return message
        }
    }
}

extension JSONDecoder {
    /// ISO 8601 dates, with or without fractional seconds.
    static var pixerateStore: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            if let date = PixerateDates.parse(string) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not an ISO 8601 date: \(string)")
        }
        return decoder
    }
}

enum PixerateDates {
    static func parse(_ string: String) -> Date? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: string) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }
}
