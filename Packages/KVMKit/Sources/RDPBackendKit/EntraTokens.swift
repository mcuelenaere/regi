// SPDX-License-Identifier: AGPL-3.0-or-later

import AppKit
import AuthenticationServices
import CryptoKit
import Foundation
import OSLog

private let log = Logger(subsystem: "app.regi.mac", category: "rdp")

/// Answers the RDP core's Microsoft Entra token requests. It keeps the refresh
/// token and redeems it for each request. Without one it signs in through the
/// browser: auth code + PKCE with Windows App's broker redirect, the only
/// redirect Azure Virtual Desktop's client ID accepts.
@MainActor
final class EntraTokens: NSObject {
    // ponytail: in memory only, so each launch signs in again; the Keychain comes with unattended reconnects.
    private var refreshToken: String?
    private var signIn: ASWebAuthenticationSession?

    /// The access token, or nil after logging why there is none.
    func accessToken(for request: RDPCoreSession.TokenRequest) async -> String? {
        do {
            let current: String
            if let refreshToken {
                current = refreshToken
            } else {
                current = try await signInInBrowser(for: request)
            }
            var form = [
                ("client_id", request.clientID),
                ("grant_type", "refresh_token"),
                ("refresh_token", current),
                ("scope", request.scope),
            ]
            if let claims = request.claims { form.append(("claims", claims)) }
            if let reqCnf = request.reqCnf { form += [("req_cnf", reqCnf), ("token_type", "pop")] }
            let reply = try await Self.post(form, to: request.authority)
            refreshToken = reply.refresh_token ?? current
            return reply.access_token
        } catch {
            // Entra refused the token (expired, revoked): sign in again next time.
            if error is EntraError { refreshToken = nil }
            log.error("Entra token: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Closes the sign-in window, if one is open.
    func cancelSignIn() {
        signIn?.cancel()
        signIn = nil
    }

    /// The refresh token from a browser sign-in.
    private func signInInBrowser(for request: RDPCoreSession.TokenRequest) async throws -> String {
        let redirect = "ms-appx-web://Microsoft.AAD.BrokerPlugin/\(request.clientID)"
        let verifier = Self.randomURLSafe(32)
        let state = Self.randomURLSafe(16)
        guard var authorize = URLComponents(string: Self.trimmed(request.authority) + "/oauth2/v2.0/authorize") else {
            throw EntraError("bad authority \(request.authority)")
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
        guard let url = authorize.url else { throw EntraError("bad authority \(request.authority)") }

        let callback: URL = try await withCheckedThrowingContinuation { continuation in
            var resumed = false
            let finish = { (result: Result<URL, Error>) in
                guard !resumed else { return }
                resumed = true
                continuation.resume(with: result)
            }
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "ms-appx-web") { url, error in
                finish(url.map { .success($0) } ?? .failure(error ?? EntraError("sign-in ended without an answer")))
            }
            session.presentationContextProvider = self
            signIn = session
            if !session.start() { finish(.failure(EntraError("couldn't open the sign-in window"))) }
        }
        signIn = nil

        let query = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let param = { (name: String) in query.first { $0.name == name }?.value }
        if let error = param("error") {
            throw EntraError("\(error): \(param("error_description") ?? "")")
        }
        guard param("state") == state, let code = param("code") else {
            throw EntraError("the sign-in answer doesn't match the request")
        }
        let reply = try await Self.post([
            ("client_id", request.clientID),
            ("grant_type", "authorization_code"),
            ("code", code),
            ("redirect_uri", redirect),
            ("code_verifier", verifier),
            ("scope", request.scope),
        ], to: request.authority)
        guard let refreshToken = reply.refresh_token else { throw EntraError("no refresh token after signing in") }
        return refreshToken
    }

    private struct Reply: Decodable {
        let access_token: String?
        let refresh_token: String?
        let error: String?
        let error_description: String?
    }

    private static func post(_ form: [(String, String)], to authority: String) async throws -> Reply {
        guard let url = URL(string: trimmed(authority) + "/oauth2/v2.0/token") else {
            throw EntraError("bad authority \(authority)")
        }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        request.httpBody = Data(form
            .map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "")" }
            .joined(separator: "&").utf8)
        let (data, _) = try await URLSession.shared.data(for: request)
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        if let error = reply.error {
            throw EntraError("\(error): \(reply.error_description ?? "")")
        }
        return reply
    }

    private static func trimmed(_ authority: String) -> String {
        authority.hasSuffix("/") ? String(authority.dropLast()) : authority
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
