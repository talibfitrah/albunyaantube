package com.albunyaan.tube.ui.bootstrap

import android.content.Context
import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.albunyaan.tube.auth.AccountRepository
import com.albunyaan.tube.auth.AgeIneligibleError
import com.albunyaan.tube.auth.GoogleAccount
import com.albunyaan.tube.auth.InvalidDisplayNameError
import com.albunyaan.tube.util.PhoneFormat
import com.google.firebase.auth.FirebaseAuth
import com.google.firebase.auth.FirebaseAuthRecentLoginRequiredException
import com.google.firebase.auth.FirebaseUser
import com.google.firebase.auth.GoogleAuthProvider
import dagger.hilt.android.lifecycle.HiltViewModel
import dagger.hilt.android.qualifiers.ApplicationContext
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.tasks.await

import java.time.Clock
import java.time.LocalDate
import java.time.ZoneOffset
import javax.inject.Inject

enum class BootstrapError {
    INVALID_NAME,
    /** The server's displayName rejection: format/control characters or a link (length is local). */
    INVALID_NAME_CHARACTERS,
    INVALID_DOB,
    UNDER_AGE,
    INVALID_PHONE_COUNTRY,
    INVALID_PHONE,
    INVALID_PASSWORD,
    CONFIRM_PASSWORD,
    PASSWORD_MISMATCH,
    PASSWORD_SET_FAILED,
    SAVE_FAILED,
}

enum class BootstrapField { NAME, DOB, PHONE, PASSWORD, CONFIRM }

/** What the screen shows: [error] on its own field when [onField], else in the line above Continue. */
data class ShownError(val error: BootstrapError, val onField: Boolean)

sealed interface BootstrapNav {
    data object Idle : BootstrapNav
    data object NavigateToMain : BootstrapNav
    data object NavigateToAgeIneligible : BootstrapNav
    /** Firebase wants a recent sign-in and Google can't confirm the account silently: ask the user. */
    data object ConfirmGoogle : BootstrapNav
}

@HiltViewModel
class ProfileBootstrapViewModel @Inject constructor(
    private val accountRepository: AccountRepository,
    private val firebaseAuth: FirebaseAuth,
    private val googleAccount: GoogleAccount,
    @ApplicationContext private val appContext: Context,
    private val savedState: SavedStateHandle,
) : ViewModel() {

    data class UiState(
        val displayName: String = "",
        val dateOfBirth: LocalDate? = null,
        val phoneCountry: String? = null,    // ISO-3166-1 alpha-2 e.g. "NL"
        val phoneNumber: String = "",         // national-portion as typed
        val password: String = "",
        val passwordConfirm: String = "",
        /**
         * True when the signed-in Firebase user has only a Google provider
         * attached (no password). Setting a password during profile
         * completion attaches the password provider so the same email can
         * later sign in to the admin dashboard via email/password too —
         * the Android side of bidirectional auth (the web side handles
         * password→Google via account linking on LoginView).
         */
        val passwordRequired: Boolean = false,
        /**
         * True once accountRepository.completeProfile() has returned
         * success in this session. If the subsequent updatePassword call
         * fails, the user can retry without re-sending the profile data
         * (which the backend may reject as duplicate).
         */
        val profileSaved: Boolean = false,
        val isLoading: Boolean = false,
        val error: BootstrapError? = null,
        /** Fields the user has changed; seeds and setText echoes don't count. */
        val touched: Set<BootstrapField> = emptySet(),
        /** Fields the user has left (focus lost) at least once. */
        val left: Set<BootstrapField> = emptySet(),
    )

    private val _ui = MutableStateFlow(UiState(profileSaved = profileSavedFor(firebaseAuth.currentUser?.uid)))
    val ui: StateFlow<UiState> = _ui.asStateFlow()

    private val _nav = MutableStateFlow<BootstrapNav>(BootstrapNav.Idle)
    val nav: StateFlow<BootstrapNav> = _nav.asStateFlow()

    /**
     * Returns the first validation error in field-order, or null when the
     * state is valid. Shared source of truth between [isFormValid] (button
     * enable state) and [submit] (error-message dispatch) so the two cannot
     * drift out of sync.
     *
     * Requires [appContext] for libphonenumber, so lives on the ViewModel
     * rather than inside [UiState].
     */
    fun firstValidationError(s: UiState = _ui.value): BootstrapError? {
        val name = s.displayName.trim()
        if (name.isBlank() || name.length > 40) return BootstrapError.INVALID_NAME
        if (s.dateOfBirth == null)              return BootstrapError.INVALID_DOB
        // Catch under-13 here, before submitting. The server's rejection is deliberately
        // permanent -- it revokes tokens, disables the Firebase account and tombstones it
        // (AccountProfileService.rejectUnderAge) so the age gate cannot be retried around.
        // That is correct for a real under-13 user, but it means a mistyped or mis-tapped
        // year destroys the account with no recovery. Failing locally keeps an honest
        // mistake a correctable form error.
        if (isUnderMinimumAge(s.dateOfBirth)) return BootstrapError.UNDER_AGE
        // Phone is optional (owner ruling); a typed number is validated as before.
        if (s.phoneNumber.isNotBlank()) {
            if (s.phoneCountry.isNullOrBlank()) return BootstrapError.INVALID_PHONE_COUNTRY
            PhoneFormat.formatE164(appContext, s.phoneCountry, s.phoneNumber)
                ?: return BootstrapError.INVALID_PHONE
        }
        if (s.passwordRequired) {
            if (s.password.length < MIN_PASSWORD_LENGTH) return BootstrapError.INVALID_PASSWORD
            if (s.passwordConfirm.isEmpty())             return BootstrapError.CONFIRM_PASSWORD
            if (s.password != s.passwordConfirm)         return BootstrapError.PASSWORD_MISMATCH
        }
        return null
    }

    /** Drives submit button enable state. True iff the form passes [firstValidationError]. */
    val isFormValid: Boolean get() = firstValidationError() == null

    /**
     * The error the screen shows: a submit/server error, else — once the user has started
     * filling the form — the first thing keeping Continue disabled. A disabled button can't
     * be tapped to reveal submit errors, so without this the user gets no reason at all.
     * It goes on its field once the user has changed that field — or, for a typed field in
     * [LEAVE_FIRST], once the user has left it; until then it is shown by Continue. A
     * confirmation that is still a prefix of the password asks to confirm until its field is
     * left; any other wrong confirmation is a mismatch.
     */
    fun shownError(s: UiState = _ui.value): ShownError? {
        // SAVE_FAILED is the server's answer, not a field's: it goes by Continue.
        s.error?.let { return ShownError(it, onField = it != BootstrapError.SAVE_FAILED) }
        if (s.touched.isEmpty()) return null
        val e = firstValidationError(s) ?: return null
        val field = fieldOf(e)
        if (e == BootstrapError.PASSWORD_MISMATCH && field !in s.left && s.password.startsWith(s.passwordConfirm)) {
            return ShownError(BootstrapError.CONFIRM_PASSWORD, onField = false)  // still typing it
        }
        return ShownError(e, onField = if (field in LEAVE_FIRST) field in s.left else field in s.touched)
    }

    private fun fieldOf(e: BootstrapError): BootstrapField? = when (e) {
        BootstrapError.INVALID_NAME, BootstrapError.INVALID_NAME_CHARACTERS -> BootstrapField.NAME
        BootstrapError.INVALID_DOB, BootstrapError.UNDER_AGE -> BootstrapField.DOB
        BootstrapError.INVALID_PHONE_COUNTRY, BootstrapError.INVALID_PHONE -> BootstrapField.PHONE
        BootstrapError.INVALID_PASSWORD -> BootstrapField.PASSWORD
        BootstrapError.CONFIRM_PASSWORD, BootstrapError.PASSWORD_MISMATCH -> BootstrapField.CONFIRM
        BootstrapError.PASSWORD_SET_FAILED, BootstrapError.SAVE_FAILED -> null
    }

    private fun Set<BootstrapField>.plusIf(changed: Boolean, f: BootstrapField) = if (changed) this + f else this

    fun seedDisplayName(initial: String) {
        if (_ui.value.displayName.isEmpty()) _ui.update { it.copy(displayName = initial) }
    }

    /**
     * Called by the Fragment after inspecting firebaseAuth.currentUser's
     * providerData. Drives the visibility of the password fields in the
     * UI — Google-only accounts get the prompt, email/password accounts
     * already have a password and shouldn't be asked again.
     */
    fun setPasswordRequirement(required: Boolean) {
        _ui.update { it.copy(passwordRequired = required) }
    }

    fun onDisplayNameChanged(v: String) {
        _ui.update { it.copy(displayName = v, error = null, touched = it.touched.plusIf(v != it.displayName, BootstrapField.NAME)) }
    }

    fun onDobChanged(d: LocalDate) {
        _ui.update { it.copy(dateOfBirth = d, error = null, touched = it.touched + BootstrapField.DOB) }
    }

    fun onPhoneCountryChanged(region: String) {
        _ui.update { it.copy(phoneCountry = region, error = null) }
    }

    fun onPhoneNumberChanged(v: String) {
        _ui.update { it.copy(phoneNumber = v, error = null, touched = it.touched.plusIf(v != it.phoneNumber, BootstrapField.PHONE)) }
    }

    fun onPasswordChanged(v: String) {
        _ui.update { it.copy(password = v, error = null, touched = it.touched.plusIf(v != it.password, BootstrapField.PASSWORD)) }
    }

    fun onPasswordConfirmChanged(v: String) {
        _ui.update { it.copy(passwordConfirm = v, error = null, touched = it.touched.plusIf(v != it.passwordConfirm, BootstrapField.CONFIRM)) }
    }

    fun onFieldLeft(f: BootstrapField) {
        _ui.update { it.copy(left = it.left + f) }
    }

    fun setLoading(loading: Boolean) {
        _ui.update { it.copy(isLoading = loading) }
    }

    fun surfaceError(e: BootstrapError) {
        _ui.update { it.copy(isLoading = false, error = e) }
    }

    fun consumeNav() { _nav.value = BootstrapNav.Idle }

    fun submit() {
        val s = _ui.value
        if (s.isLoading) return  // de-dupe rapid double-taps
        val validationError = firstValidationError(s)
        if (validationError != null) {
            _ui.update { it.copy(error = validationError) }
            return
        }
        val name = s.displayName.trim()
        val dob = s.dateOfBirth!!  // firstValidationError() guarantees non-null
        // null = no phone given; firstValidationError() guarantees a typed one formats.
        val phoneE164 = if (s.phoneNumber.isBlank()) null
            else PhoneFormat.formatE164(appContext, s.phoneCountry!!, s.phoneNumber)!!
        _ui.update { it.copy(isLoading = true, error = null) }
        // The form's owner, before anything suspends: every password write below must still be for this user.
        val owner = firebaseAuth.currentUser?.uid
        viewModelScope.launch {
            // Skip completeProfile if a prior submit already saved it and
            // we're only retrying the password step (which can fail
            // independently — see PASSWORD_SET_FAILED branch below).
            if (!profileSavedFor(owner)) {
                val profileResult = accountRepository.completeProfile(name, dob, phoneE164)
                profileResult.fold(
                    onSuccess = {
                        savedState[KEY_PROFILE_SAVED_FOR] = owner
                        _ui.update { it.copy(profileSaved = true) }
                    },
                    onFailure = { e ->
                        _ui.update { it.copy(isLoading = false) }
                        if (e is AgeIneligibleError) {
                            _nav.value = BootstrapNav.NavigateToAgeIneligible
                        } else {
                            val error = if (e is InvalidDisplayNameError) BootstrapError.INVALID_NAME_CHARACTERS else BootstrapError.SAVE_FAILED
                            _ui.update { it.copy(error = error) }
                        }
                        return@launch
                    }
                )
            }

            if (_ui.value.passwordRequired) {
                passwordStep = owner?.let { it to s.password }  // the validated password, whatever is typed later
                // Signed out, or another user signed in, since submit: the profile is committed backend-side; the user
                // has to sign in again to attach a password.
                val user = stepUser() ?: return@launch passwordSetFailed()
                try {
                    user.updatePassword(s.password).await()
                } catch (e: FirebaseAuthRecentLoginRequiredException) {
                    // Firebase sets a password only within ~5 minutes of the sign-in; filling this form can take
                    // longer. A Google user re-confirms the same account (silently when Google can), then retry once.
                    if (user.providerData.none { it.providerId == GoogleAuthProvider.PROVIDER_ID }) return@launch passwordSetFailed()
                    // No silent token, or one Firebase refuses (another Google account on this device): Google's chooser.
                    val idToken = googleAccount.silentIdToken()
                    if (idToken == null || !reconfirm(idToken)) return@launch run { _nav.value = BootstrapNav.ConfirmGoogle }  // still loading meanwhile
                    return@launch setPassword()
                } catch (e: Exception) {
                    // Profile is saved, password attach failed. Stay on
                    // screen so the user can retry password without
                    // re-submitting the profile (profileSaved guards
                    // against duplicate completeProfile calls).
                    return@launch passwordSetFailed()
                }
            }

            _ui.update { it.copy(isLoading = false) }
            _nav.value = BootstrapNav.NavigateToMain
        }
    }

    /**
     * The uid and password the password step started with. Memory only, never saved state: a screen restored after
     * process death has none, so it asks the user to try again instead of setting an empty password.
     */
    private var passwordStep: Pair<String, String>? = null

    /** The user's own Google confirmation ([BootstrapNav.ConfirmGoogle]): its id token, or null when cancelled or failed. */
    fun onGoogleConfirmed(idToken: String?) {
        if (idToken == null) return passwordSetFailed()
        viewModelScope.launch { if (reconfirm(idToken)) setPassword() else passwordSetFailed() }
    }

    /**
     * True when this screen already saved [uid]'s profile. Kept in saved state, since Google's chooser can outlast the
     * process, and tied to the uid: a re-sent profile that differs gets a 409, another user's save means nothing.
     */
    private fun profileSavedFor(uid: String?) = uid != null && savedState.get<String>(KEY_PROFILE_SAVED_FOR) == uid

    /** The password step's user, while it is still the one signed in. */
    private fun stepUser(): FirebaseUser? = firebaseAuth.currentUser?.takeIf { it.uid == passwordStep?.first }

    /**
     * Re-authenticates the step's user with [idToken]. Never a new sign-in: Firebase refuses a different Google account
     * here, so the session can't change hands; that refusal is false.
     */
    private suspend fun reconfirm(idToken: String): Boolean = try {
        val user = stepUser()
        user != null && run { user.reauthenticate(GoogleAuthProvider.getCredential(idToken, null)).await(); true }
    } catch (e: Exception) {
        false
    }

    private suspend fun setPassword() {
        val password = passwordStep?.second
        val user = stepUser()
        if (password == null || user == null) return passwordSetFailed()
        try {
            user.updatePassword(password).await()
        } catch (e: Exception) {
            return passwordSetFailed()
        }
        _ui.update { it.copy(isLoading = false) }
        _nav.value = BootstrapNav.NavigateToMain
    }

    private fun passwordSetFailed() {
        _ui.update { it.copy(isLoading = false, error = BootstrapError.PASSWORD_SET_FAILED) }
    }

    companion object {
        const val MIN_PASSWORD_LENGTH = 8
        private const val KEY_PROFILE_SAVED_FOR = "profile_saved_for_uid"

        /** Typed fields whose own error stays off the field while the user is still in it. */
        private val LEAVE_FIRST = setOf(BootstrapField.PHONE, BootstrapField.PASSWORD, BootstrapField.CONFIRM)

        /** Mirrors AccountProfileService.MIN_AGE on the backend. */
        const val MIN_AGE_YEARS = 13

        /**
         * True when [dob] is younger than [MIN_AGE_YEARS] as of the earlier of [clock]'s local
         * date and its UTC date. The server measures on the UTC date (ClockConfig), which east of
         * UTC is still yesterday: a day's "too young" here is correctable, its rejection is not.
         */
        fun isUnderMinimumAge(dob: LocalDate, clock: Clock = Clock.systemDefaultZone()): Boolean {
            val local = LocalDate.now(clock)
            val utc = LocalDate.now(clock.withZone(ZoneOffset.UTC))
            val today = if (utc < local) utc else local
            return dob.isAfter(today.minusYears(MIN_AGE_YEARS.toLong()))
        }
    }
}
