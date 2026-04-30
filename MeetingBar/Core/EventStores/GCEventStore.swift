//
//  GCEventStore.swift
//  MeetingBar
//
//  Created by Andrii Leitsius on 21.11.2021.
//  Copyright © 2021 Andrii Leitsius. All rights reserved.
//

import AppAuthCore
import AppKit
import Foundation

let googleClientNumber = Bundle.main.object(forInfoDictionaryKey: "GOOGLE_CLIENT_NUMBER") as! String
let googleClientSecret = Bundle.main.object(forInfoDictionaryKey: "GOOGLE_CLIENT_SECRET") as! String
let googleAuthKeychainName = Bundle.main.object(forInfoDictionaryKey: "GOOGLE_AUTH_KEYCHAIN_NAME") as! String

extension OIDServiceConfiguration: @unchecked @retroactive Sendable {}

enum AuthError: Error {
    case notSignedIn
    case refreshFailed
}

/// Classifies AppAuth/OAuth errors so we only discard the refresh token when the
/// upstream IdP has *actually* invalidated it. Network blips, clock skew, server
/// 5xx, and other transient failures must not wipe auth — that was the source of
/// the "must re-add Google Calendar every morning" regression (see issues
/// #832, #836, #869, #900).
enum AuthErrorClassifier {
    /// OAuth 2.0 RFC 6749 §5.2 codes that indicate the refresh token (or client
    /// credentials) is no longer accepted by the IdP — no amount of retrying
    /// will help, the user must re-authenticate.
    static let permanentTokenErrorCodes: Set<Int> = [
        OIDErrorCodeOAuthToken.invalidGrant.rawValue,
        OIDErrorCodeOAuthToken.invalidClient.rawValue,
        OIDErrorCodeOAuthToken.unauthorizedClient.rawValue,
        OIDErrorCodeOAuthToken.invalidScope.rawValue,
        OIDErrorCodeOAuthToken.unsupportedGrantType.rawValue
    ]

    /// Returns true only for errors that mean the stored auth state can never
    /// recover — i.e., the refresh token has been revoked or is invalid.
    /// Defaults to `false` so unknown / transient errors keep the auth state.
    static func isPermanent(_ error: Error) -> Bool {
        let nsErr = error as NSError
        guard nsErr.domain == OIDOAuthTokenErrorDomain else { return false }
        return permanentTokenErrorCodes.contains(nsErr.code)
    }
}

extension OIDAuthState {
    /// token is considered fresh if it expires later than 300 seconds from now
    var isTokenFresh: Bool {
        guard let exp = lastTokenResponse?.accessTokenExpirationDate else { return false }
        return exp > Date().addingTimeInterval(300)
    }

    /// convenience email extraction from ID token
    var userEmail: String? {
        guard let idToken = lastTokenResponse?.idToken else { return nil }
        let parts = idToken.split(separator: ".")
        guard parts.count > 1,
              let payloadData = Data(base64Encoded: String(parts[1])),
              let json = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any]
        else { return nil }
        return json["email"] as? String
    }
}

// MARK: - GCEventStore
@MainActor
final class GCEventStore: NSObject,
                           EventStore,
                           @preconcurrency OIDExternalUserAgent,
                          @preconcurrency OIDAuthStateChangeDelegate,
                          @preconcurrency OIDAuthStateErrorDelegate {

    // MARK: Static constants
    private static let kIssuer       = "https://accounts.google.com"
    private static let kClientID     = "\(googleClientNumber).apps.googleusercontent.com"
    private static let kClientSecret = googleClientSecret
    private static let kRedirectURI  = "com.googleusercontent.apps.\(googleClientNumber):/oauthredirect"
    private static let kKeychainName = googleAuthKeychainName

    // MARK: Stored properties
    @MainActor var currentAuthorizationFlow: OIDExternalUserAgentSession?
    private(set) var userEmail: String?

    private var authState: OIDAuthState? {
        didSet {
            // ensure delegates always set
            authState?.stateChangeDelegate = self
            authState?.errorDelegate       = self
            persistAuthState()
        }
    }

    private var signInTask: Task<Void, Error>?
    private var refreshTask: Task<String, Error>?

    // Shared URLSession to leverage connection reuse
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.waitsForConnectivity          = true
        return URLSession(configuration: cfg)
    }()
    private var urlSession: URLSession { Self.session }

    // Singleton
    static let shared = GCEventStore()
    private override init() {
        super.init()
        self.authState = restoreAuthState()
        // delegates were set in didSet, but set them again just in case restore returned nil
        self.authState?.stateChangeDelegate = self
        self.authState?.errorDelegate       = self
    }

    // MARK: Public API

    func signIn(forcePrompt: Bool = false) async throws {
        // if already authorised, nothing to do
        if authState?.isAuthorized == true { return }

        // discover configuration for Google issuer
        let config = try await withCheckedThrowingContinuation { cont in
            OIDAuthorizationService.discoverConfiguration(forIssuer: URL(string: Self.kIssuer)!) { cfg, err in
                if let cfg { cont.resume(returning: cfg) } else { cont.resume(throwing: err ?? NSError(domain: "GoogleSignIn", code: -1)) }
            }
        }

        // request scopes we need
        let scopes = [
            "email",
            "https://www.googleapis.com/auth/calendar.calendarlist.readonly",
            "https://www.googleapis.com/auth/calendar.events.readonly"
        ]

        // additional parameters to be sure we get refresh_token
        var extra = [
            "access_type": "offline"
        ]
        if forcePrompt {
            extra["prompt"] = "consent"
        }

        let request = OIDAuthorizationRequest(
            configuration: config,
            clientId: Self.kClientID,
            clientSecret: Self.kClientSecret,
            scopes: scopes,
            redirectURL: URL(string: Self.kRedirectURI)!,
            responseType: OIDResponseTypeCode,
            additionalParameters: extra
        )

        try await withCheckedThrowingContinuation { cont in
            self.currentAuthorizationFlow = OIDAuthState.authState(byPresenting: request,
                                                                   externalUserAgent: self) { [weak self] state, error in
                guard let self else { return }
                if let state {
                    self.authState = state    // didSet handles persistence & delegates
                    self.userEmail = state.userEmail
                    sendNotification("Google Account connected", "\(self.userEmail ?? "") is connected")
                    cont.resume()
                } else {
                    cont.resume(throwing: error ?? NSError(domain: "GoogleSignIn", code: 1))
                }
            }
        }
    }

    func signOut() async {
        guard let state = authState else { return }

        if let flow = currentAuthorizationFlow {
                currentAuthorizationFlow = nil
                await MainActor.run { flow.cancel() }
            } else {
                currentAuthorizationFlow = nil
            }

        // Revoke tokens in parallel
        let access  = state.lastTokenResponse?.accessToken
        let refresh = state.lastTokenResponse?.refreshToken
        await withTaskGroup(of: Void.self) { grp in
            if let acc = access { grp.addTask { try? await self.revoke(token: acc) } }
            if let ref = refresh { grp.addTask { try? await self.revoke(token: ref) } }
        }

        clearAuthState()
    }

    func refreshSources() async {}

    func fetchAllCalendars() async throws -> [MBCalendar] {
        try await ensureSignedIn()

        let url = URL(string: "https://www.googleapis.com/calendar/v3/users/me/calendarList?maxResults=250&showHidden=true")!
        let items = try await fetchJSON(url)

        return items.compactMap { item -> MBCalendar? in
            guard let title = item["summary"] as? String,
                  let calendarID = item["id"] as? String,
                  let backgroundColor = item["backgroundColor"] as? String else { return nil }

            return MBCalendar(title: title,
                              id: calendarID,
                              source: userEmail,
                              email: userEmail,
                              color: hexStringToUIColor(hex: backgroundColor))
        }
    }

    private func getCalendarEventsForDateRange(calendar: MBCalendar,
                                               dateFrom: Date,
                                               dateTo: Date) async throws -> [MBEvent] {
        let iso = ISO8601DateFormatter()
        let timeMin = iso.string(from: dateFrom)
        let timeMax = iso.string(from: dateTo)

        var comps = URLComponents(string: "https://www.googleapis.com/calendar/v3/calendars/\(calendar.id)/events")!
        comps.queryItems = [
            .init(name: "singleEvents", value: "true"),
            .init(name: "orderBy", value: "startTime"),
            .init(name: "eventTypes", value: "default"),
            .init(name: "timeMax", value: timeMax),
            .init(name: "timeMin", value: timeMin)
        ]

        let items = try await fetchJSON(comps.url!)
        return items.compactMap { GCParser.event(from: $0, calendar: calendar) }
    }

    func fetchEventsForDateRange(for calendars: [MBCalendar],
                                 from: Date,
                                 to: Date) async throws -> [MBEvent] {
        try await ensureSignedIn()
        var result: [MBEvent] = []
        for cal in calendars {
            let ev = try await getCalendarEventsForDateRange(calendar: cal, dateFrom: from, dateTo: to)
            result.append(contentsOf: ev)
        }
        return result
    }

    // MARK: - Private helpers
    private func ensureSignedIn() async throws {
        if authState?.isAuthorized == true,
           authState?.lastTokenResponse?.refreshToken != nil {
            return
        }

        if let running = signInTask { return try await running.value }

        let forceConsent = authState?.lastTokenResponse?.refreshToken == nil

        let task = Task {
            try await signIn(forcePrompt: forceConsent)
        }
        signInTask = task
        defer { signInTask = nil }
        try await task.value
    }

    /// Backoff schedule for a transient refresh failure. Total budget ~31s
    /// gives the network time to come up after a sleep/wake before we surface
    /// failure to the user. We must NOT retry permanent OAuth errors — those
    /// will only succeed after the user re-authenticates.
    private static let refreshBackoffSeconds: [UInt64] = [1, 2, 4, 8, 16]

    private func validAccessToken(forceRefresh: Bool = false) async throws -> String {
        guard let state = authState else { throw AuthError.notSignedIn }

        if !forceRefresh,
           state.isTokenFresh,
           let token = state.lastTokenResponse?.accessToken {
            return token
        }

        if let running = refreshTask { return try await running.value }

        let task = Task<String, Error> {
            defer { refreshTask = nil }
            return try await self.performTokenRefreshWithBackoff(state: state, forceRefresh: forceRefresh)
        }

        refreshTask = task
        return try await task.value
    }

    private func performTokenRefreshWithBackoff(state: OIDAuthState, forceRefresh: Bool) async throws -> String {
        var lastError: Error?
        // attempt 0 + retries from the backoff schedule
        for attempt in 0 ... Self.refreshBackoffSeconds.count {
            do {
                return try await performTokenRefresh(state: state, forceRefresh: forceRefresh)
            } catch {
                lastError = error
                // Permanent errors mean the refresh token is invalid — stop
                // immediately and clear state so the user is prompted to sign
                // back in.
                if AuthErrorClassifier.isPermanent(error) {
                    clearAuthState()
                    throw error
                }
                // Transient error: wait and try again, unless we're out of
                // retries.
                if attempt < Self.refreshBackoffSeconds.count {
                    let seconds = Self.refreshBackoffSeconds[attempt]
                    try? await Task.sleep(nanoseconds: seconds * NSEC_PER_SEC)
                }
            }
        }
        throw lastError ?? AuthError.refreshFailed
    }

    private func performTokenRefresh(state: OIDAuthState, forceRefresh: Bool) async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            if forceRefresh { state.setNeedsTokenRefresh() }

            state.performAction { accessToken, _, error in
                if let token = accessToken {
                    cont.resume(returning: token) // stateChangeDelegate persists new tokens
                } else {
                    cont.resume(throwing: error ?? AuthError.refreshFailed)
                }
            }
        }
    }

    // MARK: Keychain persistence

    private func persistAuthState() {
        guard let state = authState else {
            Keychain.delete(for: Self.kKeychainName)
            return
        }
        do {
            let data = try NSKeyedArchiver.archivedData(withRootObject: state, requiringSecureCoding: true)
            Keychain.save(data: data, for: Self.kKeychainName)
        } catch {
            NSLog("Error archiving OIDAuthState: \(error)")
        }
    }

    private func restoreAuthState() -> OIDAuthState? {
        guard let data = Keychain.load(for: Self.kKeychainName) else { return nil }
        do {
            guard let state = try NSKeyedUnarchiver.unarchivedObject(ofClass: OIDAuthState.self, from: data) else { return nil }
            userEmail = state.userEmail
            return state
        } catch {
            NSLog("Error unarchiving OIDAuthState: \(error)")
            return nil
        }
    }

    private func clearAuthState() {
        authState  = nil
        userEmail  = nil
        Keychain.delete(for: Self.kKeychainName)
    }

    // MARK: Networking helper
    private func fetchJSON(_ url: URL, retrying: Bool = false) async throws -> [[String: Any]] {
        let token = try await validAccessToken()

        var req = URLRequest(url: url)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await urlSession.data(for: req)

        if let http = response as? HTTPURLResponse {
            switch http.statusCode {
            case 401, 403:
                if !retrying {
                    // force-refresh and retry. validAccessToken handles
                    // permanent vs. transient classification internally.
                    _ = try await validAccessToken(forceRefresh: true)
                    return try await fetchJSON(url, retrying: true)
                }
                // Already retried with a fresh token and still 401/403 — the
                // grant itself is invalid (revoked/scope changed). Force
                // re-login.
                clearAuthState()
                throw AuthError.notSignedIn
            case 200...299:
                break
            default:
                throw NSError(domain: "HTTP", code: http.statusCode)
            }
        }

        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        return root["items"] as! [[String: Any]]
    }

    private func revoke(token: String) async throws {
        var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/revoke")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("token=\(token)".utf8)

        let (_, resp) = try await urlSession.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            throw NSError(domain: "GoogleRevoke", code: (resp as? HTTPURLResponse)?.statusCode ?? -1)
        }
    }

    // MARK: - OIDAuthState Delegates
    func didChange(_ state: OIDAuthState) {
        // persist every change (e.g., refreshed token)
        persistAuthState()
    }

    func authState(_ state: OIDAuthState, didEncounterAuthorizationError error: Error) {
        // Only discard auth state on RFC 6749 §5.2 codes that mean the IdP has
        // permanently rejected the grant. Transient network/server errors must
        // not nuke the refresh token (issues #832, #836, #869, #900).
        if AuthErrorClassifier.isPermanent(error) {
            clearAuthState()
        }
    }

    // MARK: - OIDExternalUserAgent
    func present(_ request: OIDExternalUserAgentRequest, session _: OIDExternalUserAgentSession) -> Bool {
        if let url = request.externalUserAgentRequestURL(), NSWorkspace.shared.open(url) {
            return true
        }
        return false
    }

    func dismiss(animated _: Bool, completion: @escaping () -> Void) { completion() }

    // MARK: - Google JSON ➜ MBEvent converter
    enum GCParser {
        static func event(from item: [String: Any],
                          calendar: MBCalendar) -> MBEvent? {
            let eventID = item["id"] as! String

            let formatter = ISO8601DateFormatter()
            let lastModifiedDate = formatter.date(from: item["updated"] as? String ?? "")
            let title = item["summary"] as? String
            var status: MBEventStatus
            switch item["status"] as? String {
            case "confirmed":
                status = .confirmed
            case "tentative":
                status = .tentative
            case "cancelled":
                status = .canceled
            default:
                status = .none
            }

            let notes = item["description"] as? String
            let location = item["location"] as? String

            var url: URL?
            if let conferenceData = item["conferenceData"] as? [String: Any] {
                if let entryPoints = conferenceData["entryPoints"] as? [[String: String]] {
                    if let videoEntryPoint = entryPoints.first(where: { $0["entryPointType"] == "video" }) {
                        url = URL(string: videoEntryPoint["uri"] ?? "")
                    }
                }
            }

            let organizerRaw = item["organizer"] as? [String: String]
            let organizer = MBEventOrganizer(email: organizerRaw?["email"], name: organizerRaw?["name"])

            var attendees: [MBEventAttendee] = []
            let rawAttendees = item["attendees"] as? [[String: Any]] ?? []
            for jsonAttendee in rawAttendees {
                let email = jsonAttendee["email"] as? String
                let name = jsonAttendee["displayName"] as? String
                let optional = jsonAttendee["optional"] as? Bool ?? false
                let isCurrentUser = jsonAttendee["self"] as? Bool ?? false

                var attendeeStatus: MBEventAttendeeStatus
                switch jsonAttendee["responseStatus"] as? String {
                case "accepted":
                    attendeeStatus = .accepted
                case "declined":
                    attendeeStatus = .declined
                case "tentative":
                    attendeeStatus = .tentative
                case "needsAction":
                    attendeeStatus = .pending
                default:
                    attendeeStatus = .unknown
                }
                let attendee = MBEventAttendee(email: email, name: name, status: attendeeStatus, optional: optional, isCurrentUser: isCurrentUser)
                attendees.append(attendee)
            }

            var startDate: Date
            var endDate: Date
            var isAllDay: Bool

            let itemStart = item["start"] as! [String: String]
            let itemEnd = item["end"] as! [String: String]

            if let startDateTime = itemStart["dateTime"], let endDateTime = itemEnd["dateTime"] {
                let formatter = ISO8601DateFormatter()
                startDate = formatter.date(from: startDateTime)!
                endDate = formatter.date(from: endDateTime)!
                isAllDay = false
            } else {
                let formatter = DateFormatter()
                formatter.dateFormat = "yyyy-MM-dd"
                startDate = formatter.date(from: itemStart["date"]!)!
                endDate = formatter.date(from: itemEnd["date"]!)!
                isAllDay = true
            }

            let recurrent = (item["recurringEventId"] != nil) ? true : false

            return MBEvent(
                id: eventID,
                lastModifiedDate: lastModifiedDate,
                title: title,
                status: status,
                notes: notes,
                location: location,
                url: url,
                organizer: organizer,
                attendees: attendees,
                startDate: startDate,
                endDate: endDate,
                isAllDay: isAllDay,
                recurrent: recurrent,
                calendar: calendar
            )
        }
    }
}
