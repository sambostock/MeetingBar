//
//  AuthErrorClassifierTests.swift
//  MeetingBar
//

import AppAuthCore
@testable import MeetingBar
import XCTest

final class AuthErrorClassifierTests: XCTestCase {

    // MARK: - Permanent OAuth errors (refresh token actually invalid)

    func test_invalidGrant_isPermanent() {
        let err = NSError(domain: OIDOAuthTokenErrorDomain,
                          code: OIDErrorCodeOAuthToken.invalidGrant.rawValue)
        XCTAssertTrue(AuthErrorClassifier.isPermanent(err))
    }

    func test_invalidClient_isPermanent() {
        let err = NSError(domain: OIDOAuthTokenErrorDomain,
                          code: OIDErrorCodeOAuthToken.invalidClient.rawValue)
        XCTAssertTrue(AuthErrorClassifier.isPermanent(err))
    }

    func test_unauthorizedClient_isPermanent() {
        let err = NSError(domain: OIDOAuthTokenErrorDomain,
                          code: OIDErrorCodeOAuthToken.unauthorizedClient.rawValue)
        XCTAssertTrue(AuthErrorClassifier.isPermanent(err))
    }

    func test_invalidScope_isPermanent() {
        let err = NSError(domain: OIDOAuthTokenErrorDomain,
                          code: OIDErrorCodeOAuthToken.invalidScope.rawValue)
        XCTAssertTrue(AuthErrorClassifier.isPermanent(err))
    }

    // MARK: - Transient OAuth errors (must NOT wipe state)

    func test_unknownTokenErrorCode_isNotPermanent() {
        // `clientError` and `other` wrap server 5xx and parsing failures.
        // Treating them as permanent caused #832/#869/#900 by discarding the
        // refresh token on any flaky network response.
        let other = NSError(domain: OIDOAuthTokenErrorDomain,
                            code: OIDErrorCodeOAuthToken.other.rawValue)
        let clientError = NSError(domain: OIDOAuthTokenErrorDomain,
                                  code: OIDErrorCodeOAuthToken.clientError.rawValue)
        XCTAssertFalse(AuthErrorClassifier.isPermanent(other))
        XCTAssertFalse(AuthErrorClassifier.isPermanent(clientError))
    }

    // MARK: - Network and other domains (must NOT wipe state)

    func test_networkError_isNotPermanent() {
        // A real-world post-wake failure: URLError.notConnectedToInternet,
        // which AppAuth surfaces verbatim or wraps under OIDGeneralErrorDomain.
        let urlErr = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        let generalErr = NSError(domain: "org.openid.appauth.general", code: -5)
        XCTAssertFalse(AuthErrorClassifier.isPermanent(urlErr))
        XCTAssertFalse(AuthErrorClassifier.isPermanent(generalErr))
    }

    func test_httpServerError_isNotPermanent() {
        // 5xx from the token endpoint surfaces in OIDHTTPErrorDomain — must be
        // retried, not treated as a final auth failure.
        let httpErr = NSError(domain: "org.openid.appauth.remote-http", code: 503)
        XCTAssertFalse(AuthErrorClassifier.isPermanent(httpErr))
    }

    func test_arbitraryError_isNotPermanent() {
        // POSIX-style errors from the OS networking layer.
        let posix = NSError(domain: NSPOSIXErrorDomain, code: 60) // ETIMEDOUT
        XCTAssertFalse(AuthErrorClassifier.isPermanent(posix))
    }
}
