import AuthenticationServices
import Foundation
import Testing
@testable import FitrahTube

/// The raw `Int`s Firebase iOS puts in `NSError.code` for the ten conditions Android's
/// `AuthErrorMapper.kt` names. Ruling C12: the iOS SDK raises `NSError`s in `FIRAuthErrorDomain`
/// whose `code` is a `FirebaseAuth.AuthErrorCode` raw value, NOT Android's `"ERROR_INVALID_EMAIL"`
/// strings — so the port is a different table with the same output, and it is pinned by number.
///
/// Copied from `FirebaseAuth/Sources/Swift/Utilities/AuthErrors.swift`; the SDK case name is in the
/// comment. Written out here, rather than read off the SDK, so this target imports nothing
/// Firebase-side (plan Global Constraints: Firebase names live in five app files and nowhere else).
///
/// The cost of that choice: a raw value the SDK RENUMBERED would leave this suite green and the
/// app mapping wrong, so the numbers are only ever as fresh as the last person who checked them.
/// The ten below, plus the `17000` the default-arm test names, were re-read against **12.19.1** at
/// the Task 32 bump. The only raw-value edits in that whole span were two REMOVALS
/// (`dynamicLinkNotActivated` 17068, `invalidDynamicLinkDomain` 17074 — neither ever in this table)
/// and one addition (`passwordDoesNotMeetRequirements` 17211 — deliberately unmapped, CF-A-43).
/// Re-read them on the next Firebase major.
private enum FirebaseCode {
    static let invalidCredential = 17004      // AuthErrorCode.invalidCredential
    static let userDisabled = 17005           // AuthErrorCode.userDisabled
    static let emailAlreadyInUse = 17007      // AuthErrorCode.emailAlreadyInUse
    static let invalidEmail = 17008           // AuthErrorCode.invalidEmail
    static let wrongPassword = 17009          // AuthErrorCode.wrongPassword
    static let tooManyRequests = 17010        // AuthErrorCode.tooManyRequests
    static let userNotFound = 17011           // AuthErrorCode.userNotFound
    static let requiresRecentLogin = 17014    // AuthErrorCode.requiresRecentLogin
    static let invalidUserToken = 17017       // AuthErrorCode.invalidUserToken
    static let networkError = 17020           // AuthErrorCode.networkError
    static let userMismatch = 17024           // AuthErrorCode.userMismatch (12.19.1)
    static let weakPassword = 17026           // AuthErrorCode.weakPassword
}

@Suite struct AuthErrorMappingTests {

    /// One row per condition Android's mapper covers, including the two it deliberately collapses
    /// (`ERROR_INVALID_CREDENTIAL` and `ERROR_INVALID_USER_TOKEN` both → `INVALID_CREDENTIAL`,
    /// `AuthErrorMapper.kt:24`).
    @Test func everyConditionAndroidsMapperCoversMapsFromItsIOSRawValue() {
        let table: [(Int, AuthErrorCode)] = [
            (FirebaseCode.invalidEmail, .invalidEmail),
            (FirebaseCode.wrongPassword, .wrongPassword),
            (FirebaseCode.userNotFound, .userNotFound),
            (FirebaseCode.userDisabled, .userDisabled),
            (FirebaseCode.emailAlreadyInUse, .emailAlreadyInUse),
            (FirebaseCode.weakPassword, .weakPassword),
            (FirebaseCode.invalidCredential, .invalidCredential),
            (FirebaseCode.invalidUserToken, .invalidCredential),
            (FirebaseCode.networkError, .network),
            (FirebaseCode.tooManyRequests, .tooManyRequests),
            // 1.0.1: not Android's, iOS's own — the delete confirmation's Apple leg must tell
            // "another Apple ID" (fall back) from a transient failure (offer Apple again).
            (FirebaseCode.userMismatch, .userMismatch),
            // iOS's own: the profile form's password step re-confirms a Google sign-in this old.
            (FirebaseCode.requiresRecentLogin, .requiresRecentLogin),
        ]
        for (raw, expected) in table {
            #expect(AuthErrorCode(firebaseCode: raw) == expected, "\(raw) mapped wrong")
        }
    }

    /// The default arm. `17000` is a real SDK code (`invalidCustomToken`) this app can never
    /// provoke, and `-1`/`0` are what a non-Auth `NSError` would carry: all three are `.unknown`,
    /// never a nearby case.
    @Test func aCodeOutsideTheTableIsUnknown() {
        #expect(AuthErrorCode(firebaseCode: 17000) == .unknown)   // AuthErrorCode.invalidCustomToken
        #expect(AuthErrorCode(firebaseCode: 0) == .unknown)
        #expect(AuthErrorCode(firebaseCode: -1) == .unknown)
    }

    /// Android's 13 codes minus `MICROSOFT_SIGN_IN_FAILED` (spec §3 Out) plus `appleSignInFailed`
    /// and `userMismatch` (1.0.1, read by `DeleteAccountViewModel`) and `requiresRecentLogin` (read by
    /// `ProfileBootstrapViewModel`). A 16th case added without a `messageKey` and without a reader is what this catches.
    @Test func theTableIsFifteenCodes() {
        #expect(AuthErrorCode.allCases.count == 15)
    }

    // MARK: - 1.0.3 R2: a provider leg that failed offline says "No internet connection"

    /// AppAuth's token exchange (the step after Google's web sheet) wraps the URL-loading error:
    /// `OIDGeneralErrorDomain` -5 with the `NSURLErrorDomain` cause under `NSUnderlyingErrorKey`
    /// (`OIDErrorUtilities errorWithCode:underlyingError:description:`), which `GIDSignIn` passes on.
    private static func wrapped(_ domain: String, _ code: Int, _ cause: URLError.Code) -> NSError {
        NSError(domain: domain, code: code, userInfo: [NSUnderlyingErrorKey: URLError(cause)])
    }

    @Test func anOfflineGoogleLegIsTheNetworkCode() {
        #expect(GoogleAuthProvider.failure(for: Self.wrapped("org.openid.appauth.general", -5, .notConnectedToInternet))
                == .failed(.network))
        #expect(GoogleAuthProvider.failure(for: URLError(.networkConnectionLost)) == .failed(.network))
        #expect(GoogleAuthProvider.failure(for: Self.wrapped("org.openid.appauth.general", -5, .timedOut)) == .failed(.network))
        // Unchanged: a cancel is silent and any other failure keeps Google's own copy.
        #expect(GoogleAuthProvider.failure(for: NSError(domain: "com.google.GIDSignIn", code: -5)) == .cancelled)
        #expect(GoogleAuthProvider.failure(for: NSError(domain: "com.google.GIDSignIn", code: -1)) == .failed(.googleSignInFailed))
        #expect(GoogleAuthProvider.failure(for: Self.wrapped("org.openid.appauth.general", -5, .badServerResponse))
                == .failed(.googleSignInFailed))
    }

    @Test func anOfflineAppleLegIsTheNetworkCode() {
        let domain = ASAuthorizationError.errorDomain
        #expect(AppleAuthProvider.failure(for: Self.wrapped(domain, ASAuthorizationError.failed.rawValue, .notConnectedToInternet))
                == .failed(.network))
        #expect(AppleAuthProvider.failure(for: URLError(.notConnectedToInternet)) == .failed(.network))
        // Unchanged: a cancel is silent and any other failure keeps Apple's own copy.
        #expect(AppleAuthProvider.failure(for: NSError(domain: domain, code: ASAuthorizationError.canceled.rawValue)) == .cancelled)
        #expect(AppleAuthProvider.failure(for: NSError(domain: domain, code: ASAuthorizationError.unknown.rawValue))
                == .failed(.appleSignInFailed))
    }

    /// Every code an auth screen can render must have copy in all three locales — a missing key
    /// resolves to the key itself, which is what the user would see.
    ///
    /// Task 10 authored `auth_error_apple` with the Apple button it belongs to, so the exclusion
    /// `.appleSignInFailed` used to carry is gone and the table is covered whole.
    @Test func everyMessageKeyResolvesInEnglishArabicAndDutch() {
        for code in AuthErrorCode.allCases {
            for locale in ["en", "ar", "nl"] {
                let bundle = Format.localizedBundle(for: Locale(identifier: locale))
                let value = bundle.localizedString(forKey: code.messageKey, value: nil, table: nil)
                #expect(value != code.messageKey, "\(locale)/\(code.messageKey) is missing")
            }
        }
    }
}
