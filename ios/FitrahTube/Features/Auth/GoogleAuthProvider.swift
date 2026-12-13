import GoogleSignIn
import UIKit

/// One of the five app files allowed to name a Google/Firebase SDK type (plan Global Constraints).
/// Above this file the Google flow is `any OAuthSignInProvider` and an `OAuthCredential`.
///
/// It shadows `FirebaseAuth.GoogleAuthProvider` inside this module, which is why
/// `FirebaseAuthClient` qualifies that reference — same defence it already applies to
/// `FitrahTube.OAuthCredential`.
///
/// **Main actor throughout.** `GIDSignIn.sharedInstance` is main-thread-affine and carries no actor
/// annotation, so every touch of it here is on the MainActor by the protocol's own isolation; a
/// caller from elsewhere hops before it arrives. `FirebaseBootstrap` stays `nonisolated`.
@MainActor final class GoogleAuthProvider: OAuthSignInProvider {

    /// A missing client id DISABLES the button, never traps (`SignInFragment.kt:220-226`). Asked
    /// through `SignInCapabilities` so the screen and the provider cannot disagree about who is
    /// available — and since Stage 9 round 5 / R5-P1 that is strictly more than
    /// `FirebaseBootstrap.googleClientID != nil`: a client id with no matching callback scheme in
    /// this bundle is what makes `presentSignIn()` below raise an uncatchable
    /// `NSInvalidArgumentException` inside `GIDSignIn`.
    var isAvailable: Bool { SignInCapabilities.current().google }

    func presentSignIn(hint: String?) async throws(OAuthSignInFailure) -> OAuthCredential {
        // Configure-first, and not merely "read the client id": the `GIDConfiguration` hand-off
        // lives INSIDE `FirebaseBootstrap`'s configure latch, so a path that read `googleClientID`
        // and skipped the latch would reach a `GIDSignIn` whose `configuration` is still nil.
        //
        // Stage 9 round 5 / NB-D: `isAvailable` FIRST, so the trap is closed once for every caller
        // rather than at each of them. It is strictly more than the configure latch — a plist that
        // configured fine but whose reversed client id is not among this bundle's
        // `CFBundleURLSchemes` is what makes `GIDSignIn` raise `NSInvalidArgumentException`, an
        // Objective-C exception the `catch` below cannot see.
        guard isAvailable, FirebaseBootstrap.configureIfPossible(), let presenter = Self.presenter else {
            throw .failed(.googleSignInFailed)
        }
        do {
            let result = try await GIDSignIn.sharedInstance.signIn(withPresenting: presenter, hint: hint)
            guard let idToken = result.user.idToken?.tokenString else { throw OAuthSignInFailure.failed(.googleSignInFailed) }
            // `google.com` — `FirebaseAuth.GoogleAuthProvider.id`, spelled literally so this file's
            // output stays readable without importing FirebaseAuth.
            return OAuthCredential(providerID: "google.com", idToken: idToken,
                                   accessTokenOrNonce: result.user.accessToken.tokenString)
        } catch let failure as OAuthSignInFailure {
            throw failure
        } catch {
            throw Self.failure(for: error)
        }
    }

    /// The ONE case worth telling apart: the user backed out. `NS_ERROR_ENUM` bridges
    /// `kGIDSignInErrorCodeCanceled` to `GIDSignInError.canceled`, and the domain is checked too so
    /// a `-5` from some other `NSError` can never read as a cancel. Everything else is one app
    /// code — this is the pre-Firebase leg, with no domain worth mapping further — except offline
    /// (1.0.3 R2), which says "No internet connection" like every other leg of the wall.
    nonisolated static func failure(for error: any Error) -> OAuthSignInFailure {
        let nsError = error as NSError
        if nsError.domain == kGIDSignInErrorDomain, nsError.code == GIDSignInError.canceled.rawValue {
            return .cancelled
        }
        return .failed(AuthErrorCode.isOffline(error) ? .network : .googleSignInFailed)
    }

    /// Stage 4 / I1. `GIDSignIn.sharedInstance.signOut()` clears the SDK's Keychain-persisted
    /// `currentUser` — the access token AND the refresh token for the user's Google account.
    /// Firebase's own `signOut()` clears only Firebase's items, and `LocalAccountWiper` sweeps
    /// files, rows, defaults and caches but has no reach into another SDK's Keychain. Never
    /// `disconnect()`: that revokes the grant server-side, which is not what "sign out" or "delete
    /// my FitrahTube account" asked for (ruling C6).
    func signOutProvider() { GIDSignIn.sharedInstance.signOut() }

    /// GIDSignIn uses this only as the presentation context for `ASWebAuthenticationSession`, so the
    /// key window's root is enough — it does not need the topmost presented controller.
    private static var presenter: UIViewController? {
        UIApplication.shared.fitrahKeyWindow?.rootViewController
    }
}
