package com.albunyaan.tube.ui.bootstrap

import android.content.Context
import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.albunyaan.tube.auth.AccountRepository
import com.albunyaan.tube.auth.AgeIneligibleError
import com.albunyaan.tube.auth.InvalidDisplayNameError
import com.albunyaan.tube.auth.InvalidPasswordError
import com.albunyaan.tube.auth.ProfileAlreadyCompletedError
import com.albunyaan.tube.util.PhoneFormat
import com.google.firebase.auth.FirebaseAuth
import com.google.firebase.auth.FirebaseAuthInvalidCredentialsException
import com.google.firebase.auth.FirebaseUser
import dagger.hilt.android.lifecycle.HiltViewModel
import dagger.hilt.android.qualifiers.ApplicationContext
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.tasks.await
import retrofit2.HttpException
import java.io.IOException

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
}

@HiltViewModel
class ProfileBootstrapViewModel @Inject constructor(
    private val accountRepository: AccountRepository,
    private val firebaseAuth: FirebaseAuth,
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
         * attached (no password). The profile then carries a password, which
         * the backend attaches so the same email can later sign in to the
         * admin dashboard via email/password too — the Android side of
         * bidirectional auth (the web side handles password→Google via
         * account linking on LoginView).
         */
        val passwordRequired: Boolean = false,
        val isLoading: Boolean = false,
        val error: BootstrapError? = null,
        /** Fields the user has changed; seeds and setText echoes don't count. */
        val touched: Set<BootstrapField> = emptySet(),
        /** Fields the user has left (focus lost) at least once. */
        val left: Set<BootstrapField> = emptySet(),
    )

    private val _ui = MutableStateFlow(UiState())
    val ui: StateFlow<UiState> = _ui.asStateFlow()

    private val _nav = MutableStateFlow<BootstrapNav>(BootstrapNav.Idle)
    val nav: StateFlow<BootstrapNav> = _nav.asStateFlow()

    /**
     * The owner's uid and email and the password a committed profile carried: all a retry needs, since the profile is
     * never re-sent. Memory only, never saved state: a screen restored after process death signs in with the password
     * typed again. Not a data class: its toString would print the password.
     */
    private class SignInStep(val uid: String, val email: String?, val password: String)
    private var signInStep: SignInStep? = null

    /**
     * The form's account, pinned by the first submit (nobody can change accounts on this screen before it): every later
     * submit acts for it, even after Firebase signs its revoked session out. Memory only; a restored screen re-reads it.
     */
    private var formOwner: FirebaseUser? = null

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
        // A committed profile is never re-sent: a retry only signs in again, with the password it carried.
        val step = signInStep
        if (step != null) {
            viewModelScope.launch { signInAgain(step) }
            return
        }
        // The form's owner, before anything suspends: the sign-in below must still be for this user.
        val owner = formOwner ?: firebaseAuth.currentUser.also { formOwner = it }
        val password = s.password.takeIf { s.passwordRequired }  // the validated password, whatever is typed later
        viewModelScope.launch {
            // Skip completeProfile if a screen lost to process death already saved it: re-sent, it would 409.
            if (!profileSavedFor(owner?.uid)) {
                var e = accountRepository.completeProfile(name, dob, phoneE164, password).exceptionOrNull()
                if (e != null && mayHaveSetPassword(e) && password != null && owner != null) {
                    // The server sets the password before it saves the profile, and that revokes this session: an
                    // answer lost after the set (5xx, timeout, 401, 409) means the password works. A sign-in with it
                    // proves that; the profile is then re-sent on the new session (the server keeps the password).
                    if (signedInAgain(SignInStep(owner.uid, owner.email, password)) == true) {
                        // The account has its password now: the re-send carries none (the server would skip it).
                        if (e !is ProfileAlreadyCompletedError) e = accountRepository.completeProfile(name, dob, phoneE164, null).exceptionOrNull()
                        if (e == null) return@launch toMain()
                        if (e is ProfileAlreadyCompletedError) return@launch refreshedToMain()
                    } else if (e is ProfileAlreadyCompletedError && firebaseAuth.currentUser?.uid == owner.uid) {
                        // Completed without this password: the account works with Google, so the owner goes on.
                        return@launch refreshedToMain()
                    }
                }
                if (e != null) {
                    _ui.update { it.copy(isLoading = false) }
                    when (e) {
                        is AgeIneligibleError -> _nav.value = BootstrapNav.NavigateToAgeIneligible
                        is InvalidDisplayNameError -> _ui.update { it.copy(error = BootstrapError.INVALID_NAME_CHARACTERS) }
                        is InvalidPasswordError -> _ui.update { it.copy(error = BootstrapError.INVALID_PASSWORD) }
                        else -> _ui.update { it.copy(error = BootstrapError.SAVE_FAILED) }
                    }
                    return@launch
                }
                savedState[KEY_PROFILE_SAVED_FOR] = owner?.uid
            }
            if (password == null) return@launch toMain()
            // The backend's password set revoked this session: sign in again with the password. Signed out, or another
            // user signed in, since submit: the profile is committed; the user has to sign in again.
            if (owner == null) return@launch passwordSetFailed()
            signInAgain(SignInStep(owner.uid, owner.email, password).also { signInStep = it })
        }
    }

    /**
     * True when this screen already saved [uid]'s profile. Kept in saved state, so a screen restored after process
     * death doesn't re-send it, and tied to the uid: a re-sent profile that differs gets a 409, another user's save
     * means nothing.
     */
    private fun profileSavedFor(uid: String?) = uid != null && savedState.get<String>(KEY_PROFILE_SAVED_FOR) == uid

    /**
     * The answers a password POST can give after the server set the password: none (I/O), a 401 on the session the set
     * revoked, a 5xx (not its own PASSWORD_SET_FAILED, a separate type), and the 409 of a POST whose answer was lost.
     * Every other refusal comes before anything is set: probing then only feeds Firebase's lockout (429), or signs a
     * blocked account (403) back in.
     */
    private fun mayHaveSetPassword(e: Throwable) = e is IOException || e is ProfileAlreadyCompletedError ||
        (e is HttpException && (e.code() == 401 || e.code() >= 500))

    /** After a 200 that carried [step]'s password. */
    private suspend fun signInAgain(step: SignInStep) {
        when (signedInAgain(step)) {
            true -> toMain()
            false -> passwordSetFailed()
            // The 200 set no password (one existed, or the backend ignored it), so it revoked nothing: the owner's
            // session still works; without one, the user signs in again.
            null -> if (firebaseAuth.currentUser?.uid == step.uid) refreshedToMain() else surfaceError(BootstrapError.SAVE_FAILED)
        }
    }

    /**
     * Signs [step]'s owner in with its password: true when it did, null when Firebase refused the password (the backend
     * never set it), false on any other failure (still owed). Either answer but false settles [signInStep]. Never acts
     * on another account: false when someone else is signed in, and a sign-in that lands on another uid is signed out.
     */
    private suspend fun signedInAgain(step: SignInStep): Boolean? {
        val current = firebaseAuth.currentUser
        if (step.email == null || (current != null && current.uid != step.uid)) return false
        return try {
            val user = firebaseAuth.signInWithEmailAndPassword(step.email, step.password).await().user
            if (user?.uid != step.uid) return false.also { firebaseAuth.signOut() }
            _ui.update { it.copy(passwordRequired = false) }
            signInStep = null
            true
        } catch (e: FirebaseAuthInvalidCredentialsException) {
            signInStep = null
            null
        } catch (e: Exception) {
            currentCoroutineContext().ensureActive() // a gone screen stops; a cancelled task is a failure
            false
        }
    }

    /** Main after a 409 or a 200 the sign-in didn't follow: re-read /me so the PENDING_PROFILE record goes. */
    private suspend fun refreshedToMain() {
        accountRepository.fetchMe()
        toMain()
    }

    private fun toMain() {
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
