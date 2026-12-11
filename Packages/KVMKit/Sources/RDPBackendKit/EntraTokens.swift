// SPDX-License-Identifier: AGPL-3.0-or-later

import AppKit
import AuthenticationServices
import CryptoKit
import Foundation
import OSLog
import RDPKitAVD
import Security

private let log = Logger(subsystem: "app.regi.mac", category: "rdp")

/// Answers the RDP core's Microsoft Entra token requests. It keeps the refresh
/// token in the Keychain and redeems it for each request, so Regi reconnects
/// after a relaunch without a browser. Without a token that works it signs in
/// through the browser: auth code + PKCE with Windows App's broker redirect,
/// the only redirect Azure Virtual Desktop's client ID accepts.
@MainActor
final class EntraTokens: NSObject {
    /// Whose token to use: the Windows user, who on Azure Virtual Desktop is the Entra user too.
    var account = ""
    /// Refresh tokens by Keychain account, so a failing Keychain still lasts the launch.
    private var cached: [String: String] = [:]
    private var signIn: ASWebAuthenticationSession?
    private var finishSignIn: ((Result<URL, Error>) -> Void)?
    private var inFlightTokenRequest: Task<Reply, Error>?

    private nonisolated static let trustedAuthorityHosts: Set<String> = [
        "login.microsoftonline.com",
        "login.windows.net",
        "login.microsoft.com",
        "login.partner.microsoftonline.cn",
        "login.microsoftonline.us",
        "login.usgovcloudapi.net",
    ]

    /// Microsoft Azure Virtual Desktop gateway and resource domain suffixes.
    private nonisolated static let trustedAVDDomains: [String] = [
        "wvd.microsoft.com",
        "wvd.azure.us",
        "wvd.azure.cn",
        "wvd.microsoft.scloud",
        "wvd.eaglex.ic.gov",
    ]

    /// Known Microsoft AVD first-party OAuth client IDs (WVD / Windows App).
    private nonisolated static let trustedClientIDs: Set<String> = [
        RDPAVDBrokerClient.defaultClientID.lowercased(),
        "a4a365df-50f1-4397-bc59-1a1564b8bb9c",
    ]

    /// Known Microsoft AVD resource application IDs (AVD ARM / RDWeb).
    private nonisolated static let trustedResourceAppIDs: Set<String> = [
        "9cdead84-a844-4324-93f2-b2e6bb768d07",
    ]

    private nonisolated static let oidcScopes: Set<String> = [
        "offline_access",
        "openid",
        "profile",
        "email",
    ]

    /// The access token, or nil after logging why there is none.
    func accessToken(for request: RDPAVDTokenRequest) async -> String? {
        let authority: String
        let clientID: String
        let scope: String
        do {
            authority = try Self.validatedAuthority(request.authority)
            clientID = try Self.validatedClientID(request.clientID)
            scope = try Self.validatedScope(request.scope)
        } catch {
            log.error("Entra token request rejected: \(error.localizedDescription, privacy: .public)")
            return nil
        }

        let validatedRequest = RDPAVDTokenRequest(
            authority: authority,
            clientID: clientID,
            scope: scope,
            claims: request.claims,
            reqCnf: request.reqCnf
        )
        let key = Self.cacheKey(account: account, authority: authority, clientID: clientID, scope: scope)
        if let stored = cached[key] ?? RefreshTokens.load(key) {
            do {
                return try await redeem(stored, for: validatedRequest, authority: authority, key: key)
            } catch is EntraError {
                // Expired or revoked: sign in again.
                log.error("Entra refused the stored refresh token; signing in again")
                cached[key] = nil
                RefreshTokens.delete(key)
            } catch {
                log.error("Entra token: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
        do {
            return try await redeem(signInInBrowser(for: validatedRequest, authority: authority), for: validatedRequest, authority: authority, key: key)
        } catch {
            log.error("Entra sign-in: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func redeem(_ refreshToken: String, for request: RDPAVDTokenRequest, authority: String, key: String) async throws -> String? {
        var form = [
            ("client_id", request.clientID),
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
            ("scope", request.scope),
        ]
        if let claims = request.claims { form.append(("claims", claims)) }
        if let reqCnf = request.reqCnf { form += [("req_cnf", reqCnf), ("token_type", "pop")] }
        let reply = try await post(form, to: authority)
        let rotated = reply.refresh_token ?? refreshToken
        if rotated != cached[key] {
            cached[key] = rotated
            RefreshTokens.save(rotated, for: key)
        }
        return reply.access_token
    }

    private func completeSignIn(_ result: Result<URL, Error>) {
        guard let pendingFinish = finishSignIn else { return }
        finishSignIn = nil
        signIn = nil
        pendingFinish(result)
    }

    /// Closes the sign-in window, resumes any awaiting browser sign-in
    /// continuation immediately (programmatic `ASWebAuthenticationSession.cancel()`
    /// does not reliably invoke its completion handler on macOS), and cancels
    /// any in-flight token HTTP request.
    func cancelSignIn() {
        signIn?.cancel()
        completeSignIn(.failure(CancellationError()))
        inFlightTokenRequest?.cancel()
        inFlightTokenRequest = nil
    }

    /// The refresh token from a browser sign-in.
    private func signInInBrowser(for request: RDPAVDTokenRequest, authority: String) async throws -> String {
        let redirect = "ms-appx-web://Microsoft.AAD.BrokerPlugin/\(request.clientID)"
        let verifier = Self.randomURLSafe(32)
        let state = Self.randomURLSafe(16)
        guard var authorize = URLComponents(string: authority + "/oauth2/v2.0/authorize") else {
            throw EntraError("bad authority \(authority)")
        }
        authorize.queryItems = [
            URLQueryItem(name: "client_id", value: request.clientID),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "response_mode", value: "query"),
            URLQueryItem(name: "scope", value: request.scope),
            URLQueryItem(name: "code_challenge", value: Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ]
        guard let url = authorize.url else { throw EntraError("bad authority \(authority)") }

        let callback: URL = try await withCheckedThrowingContinuation { continuation in
            finishSignIn = { continuation.resume(with: $0) }
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "ms-appx-web") { [weak self] url, error in
                let result: Result<URL, Error> = url.map { .success($0) }
                    ?? .failure(error ?? EntraError("sign-in ended without an answer"))
                Task { @MainActor [weak self] in
                    self?.completeSignIn(result)
                }
            }
            session.presentationContextProvider = self
            signIn = session
            if !session.start() {
                completeSignIn(.failure(EntraError("couldn't open the sign-in window")))
            }
        }

        let query = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let param = { (name: String) in query.first { $0.name == name }?.value }
        if let error = param("error") {
            throw EntraError("\(error): \(param("error_description") ?? "")")
        }
        guard param("state") == state, let code = param("code") else {
            throw EntraError("the sign-in answer doesn't match the request")
        }
        let reply = try await post([
            ("client_id", request.clientID),
            ("grant_type", "authorization_code"),
            ("code", code),
            ("redirect_uri", redirect),
            ("code_verifier", verifier),
            ("scope", request.scope),
        ], to: authority)
        guard let refreshToken = reply.refresh_token else { throw EntraError("no refresh token after signing in") }
        return refreshToken
    }

    private struct Reply: Decodable, Sendable {
        let access_token: String?
        let refresh_token: String?
        let error: String?
        let error_description: String?
    }

    private func post(_ form: [(String, String)], to authority: String) async throws -> Reply {
        let validAuthority = try Self.validatedAuthority(authority)
        guard let url = URL(string: validAuthority + "/oauth2/v2.0/token") else {
            throw EntraError("bad authority \(authority)")
        }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        request.httpBody = Data(form
            .map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "")" }
            .joined(separator: "&").utf8)

        let httpRequest = request
        let task = Task<Reply, Error> {
            let (data, _) = try await URLSession.shared.data(for: httpRequest)
            let reply = try JSONDecoder().decode(Reply.self, from: data)
            if let error = reply.error {
                throw EntraError("\(error): \(reply.error_description ?? "")")
            }
            return reply
        }
        inFlightTokenRequest?.cancel()
        inFlightTokenRequest = task
        defer {
            if inFlightTokenRequest == task {
                inFlightTokenRequest = nil
            }
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Defense-in-depth validation of the Entra authority URL so refresh tokens
    /// and browser sign-in never leave Microsoft's Entra endpoints.
    nonisolated static func validatedAuthority(_ authority: String) throws -> String {
        var trimmed = authority.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        guard let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil
        else {
            throw EntraError("bad authority \(authority)")
        }
        guard trustedAuthorityHosts.contains(host) else {
            throw EntraError("untrusted Entra authority host \(host)")
        }
        return trimmed
    }

    /// Ensures AVD brokering only talks to Microsoft Azure Virtual Desktop
    /// gateway hosts, so a crafted `.rdp` file cannot redirect a Bearer token
    /// or `WWW-Authenticate` challenge to an attacker-controlled server.
    nonisolated static func validatedGatewayHost(_ rawHost: String) throws -> String {
        let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("://"),
              !trimmed.contains("/"),
              !trimmed.contains("@"),
              !trimmed.contains("?"),
              !trimmed.contains("#"),
              let components = URLComponents(string: "https://\(trimmed)"),
              let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.path.isEmpty,
              components.query == nil,
              components.fragment == nil
        else {
            throw EntraError("invalid AVD gateway host \(rawHost)")
        }
        guard isTrustedAVDHost(host) else {
            throw EntraError("untrusted AVD gateway host \(host)")
        }
        return host
    }

    /// Restricts Entra token redemption to known Microsoft AVD client IDs.
    nonisolated static func validatedClientID(_ rawClientID: String) throws -> String {
        let trimmed = rawClientID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trustedClientIDs.contains(trimmed) else {
            throw EntraError("untrusted AVD client ID \(rawClientID)")
        }
        return trimmed
    }

    /// Ensures every resource scope requested belongs to a Microsoft AVD
    /// endpoint (plus standard OIDC scopes), preventing silent refresh-token
    /// redemption for arbitrary resources.
    nonisolated static func validatedScope(_ rawScope: String) throws -> String {
        let tokens = rawScope.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else {
            throw EntraError("empty Entra scope")
        }
        var sawResource = false
        for token in tokens {
            let lower = token.lowercased()
            if oidcScopes.contains(lower) {
                continue
            }
            if let components = URLComponents(string: token),
               components.scheme?.lowercased() == "https",
               let host = components.host?.lowercased(),
               components.user == nil,
               components.password == nil,
               components.query == nil,
               components.fragment == nil,
               isTrustedAVDHost(host)
            {
                sawResource = true
                continue
            }
            if let slash = lower.firstIndex(of: "/"),
               trustedResourceAppIDs.contains(String(lower[..<slash]))
            {
                sawResource = true
                continue
            }
            throw EntraError("untrusted Entra scope \(token)")
        }
        guard sawResource else {
            throw EntraError("Entra scope missing AVD resource")
        }
        return tokens.joined(separator: " ")
    }

    /// Scopes cached refresh tokens by account, authority, client ID, and
    /// requested scope so tokens are never cross-redeemed across clients or resources.
    nonisolated static func cacheKey(
        account: String,
        authority: String,
        clientID: String,
        scope: String
    ) -> String {
        "\(account) \(authority) \(clientID) \(scope)"
    }

    private nonisolated static func isTrustedAVDHost(_ host: String) -> Bool {
        trustedAVDDomains.contains { domain in
            host == domain || host.hasSuffix("." + domain)
        }
    }

    private static func randomURLSafe(_ count: Int) -> String {
        base64URL(Data((0..<count).map { _ in UInt8.random(in: .min ... .max) }))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

extension EntraTokens: ASWebAuthenticationPresentationContextProviding {
    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated { NSApp.keyWindow ?? NSApp.windows.first ?? ASPresentationAnchor() }
    }
}

/// A sign-in or token request that failed for a reason other than the network.
private struct EntraError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Refresh tokens in the login Keychain, by "<Windows user> <authority>".
private enum RefreshTokens {
    static let service = "app.regi.mac.entra-refresh-token"

    static func load(_ account: String) -> String? {
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query(account).merging([
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]) { $1 } as CFDictionary, &item)
        if status != errSecSuccess && status != errSecItemNotFound {
            log.error("keychain load of the refresh token failed: OSStatus \(status, privacy: .public)")
        }
        return (item as? Data).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func save(_ token: String, for account: String) {
        delete(account)
        let status = SecItemAdd(query(account).merging([
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrSynchronizable as String: false,
        ]) { $1 } as CFDictionary, nil)
        if status != errSecSuccess {
            log.error("keychain save of the refresh token failed: OSStatus \(status, privacy: .public)")
        }
    }

    static func delete(_ account: String) {
        SecItemDelete(query(account) as CFDictionary)
    }

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }
}
