package com.albunyaan.tube.ui.bootstrap

import android.content.Context
import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.cancel
import androidx.test.core.app.ApplicationProvider
import com.google.android.gms.tasks.TaskCompletionSource
import com.albunyaan.tube.auth.AccountRepository
import com.albunyaan.tube.auth.AccountState
import com.albunyaan.tube.auth.AccountStatus
import com.albunyaan.tube.auth.AgeIneligibleError
import com.albunyaan.tube.auth.InvalidPasswordError
import com.albunyaan.tube.auth.PasswordNotSetError
import com.google.firebase.auth.FirebaseAuthInvalidCredentialsException
import com.albunyaan.tube.auth.ProfileAlreadyCompletedError
import com.google.android.gms.tasks.Task
import com.google.firebase.auth.AuthResult
import com.google.android.gms.tasks.Tasks
import com.google.firebase.auth.FirebaseUser
import com.albunyaan.tube.auth.InvalidDisplayNameError
import com.google.firebase.auth.FirebaseAuth
import kotlinx.coroutines.Dispatchers
import okhttp3.ResponseBody.Companion.toResponseBody
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.mockito.kotlin.*
import org.robolectric.RobolectricTestRunner

import java.time.LocalDate

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
class ProfileBootstrapViewModelTest {

    private val dispatcher = StandardTestDispatcher()
    private lateinit var repository: AccountRepository
    private lateinit var firebaseAuth: FirebaseAuth
    private lateinit var ctx: Context
    private lateinit var viewModel: ProfileBootstrapViewModel
    private val savedState = SavedStateHandle()

    @Before
    fun setUp() {
        Dispatchers.setMain(dispatcher)
        repository = mock()
        whenever(repository.accountState).thenReturn(MutableStateFlow(AccountState.NotSignedIn))
        firebaseAuth = mock()
        ctx = ApplicationProvider.getApplicationContext()
        viewModel = ProfileBootstrapViewModel(repository, firebaseAuth, ctx, savedState)
    }

    @After fun tearDown() { Dispatchers.resetMain() }

    @Test fun `initial state has empty fields`() {
        val s = viewModel.ui.value
        assertEquals("", s.displayName)
        assertNull(s.dateOfBirth)
        assertFalse(s.isLoading)
        assertNull(s.error)
    }

    @Test fun `onDisplayNameChanged updates field and clears error`() {
        viewModel.surfaceError(BootstrapError.SAVE_FAILED)
        viewModel.onDisplayNameChanged("Alice")
        assertEquals("Alice", viewModel.ui.value.displayName)
        assertNull(viewModel.ui.value.error)
    }

    @Test fun `submit with blank name surfaces INVALID_NAME`() = runTest(dispatcher) {
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))
        viewModel.submit()
        advanceUntilIdle()
        assertEquals(BootstrapError.INVALID_NAME, viewModel.ui.value.error)
        verify(repository, never()).completeProfile(any(), any(), anyOrNull(), anyOrNull())
    }

    @Test fun `submit with missing dob surfaces INVALID_DOB`() = runTest(dispatcher) {
        viewModel.onDisplayNameChanged("Alice")
        viewModel.submit()
        advanceUntilIdle()
        assertEquals(BootstrapError.INVALID_DOB, viewModel.ui.value.error)
    }

    @Test fun `submit happy path transitions to NavigateToMain`() = runTest(dispatcher) {
        whenever(repository.completeProfile("Alice", LocalDate.of(2000, 1, 1), "+31612345678", null))
            .thenReturn(Result.success(AccountState.Loaded(
                uid = "uid-1", email = "a@b.com", displayName = "Alice",
                dateOfBirth = null, phoneNumber = "+31612345678",
                status = AccountStatus.ACTIVE, role = "user")))

        viewModel.onDisplayNameChanged("Alice")
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))
        viewModel.onPhoneCountryChanged("NL")
        viewModel.onPhoneNumberChanged("612345678")
        viewModel.submit()
        advanceUntilIdle()

        assertEquals(BootstrapNav.NavigateToMain, viewModel.nav.value)
    }

    @Test fun `submit 422 AGE_INELIGIBLE transitions to NavigateToAgeIneligible`() = runTest(dispatcher) {
        whenever(repository.completeProfile(any(), any(), anyOrNull(), anyOrNull()))
            .thenReturn(Result.failure(AgeIneligibleError()))

        viewModel.onDisplayNameChanged("Kid")
        // Deliberately an adult date. This test is about handling the server's 422
        // AGE_INELIGIBLE response, which the mock above supplies -- the server stays the
        // authority on age. An under-13 date here would now be stopped by the client's
        // own validation (see MinimumAgeTest) and the request would never be sent, so the
        // test would silently stop exercising the path it is named for.
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))
        viewModel.onPhoneCountryChanged("NL")
        viewModel.onPhoneNumberChanged("612345678")
        viewModel.submit()
        advanceUntilIdle()

        assertEquals(BootstrapNav.NavigateToAgeIneligible, viewModel.nav.value)
    }

    @Test fun `submit puts the server's displayName rejection on the name field`() = runTest(dispatcher) {
        whenever(repository.completeProfile(any(), any(), anyOrNull(), anyOrNull()))
            .thenReturn(Result.failure(InvalidDisplayNameError()))

        viewModel.onDisplayNameChanged("Ali\u200F")
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))
        viewModel.submit()
        advanceUntilIdle()

        // Not the 1–40 length message: the server rejects format/control characters and links.
        assertEquals(ShownError(BootstrapError.INVALID_NAME_CHARACTERS, onField = true), viewModel.shownError())
    }

    @Test fun `submit network error surfaces SAVE_FAILED`() = runTest(dispatcher) {
        whenever(repository.completeProfile(any(), any(), anyOrNull(), anyOrNull()))
            .thenReturn(Result.failure(java.io.IOException("offline")))

        viewModel.onDisplayNameChanged("Alice")
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))
        viewModel.onPhoneCountryChanged("NL")
        viewModel.onPhoneNumberChanged("612345678")
        viewModel.submit()
        advanceUntilIdle()

        assertEquals(BootstrapError.SAVE_FAILED, viewModel.ui.value.error)
        verify(firebaseAuth, never()).signInWithEmailAndPassword(any(), any()) // no password sent, none to try
    }

    @Test fun `submit during loading is no-op`() = runTest(dispatcher) {
        viewModel.setLoading(true)
        viewModel.onDisplayNameChanged("Alice")
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))
        viewModel.submit()
        advanceUntilIdle()
        verify(repository, never()).completeProfile(any(), any(), anyOrNull(), anyOrNull())
    }

    @Test fun `isFormValid is false on initial empty state`() {
        assertFalse(viewModel.isFormValid)
    }

    @Test fun `isFormValid is false when name is blank but dob is set`() {
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))
        assertFalse(viewModel.isFormValid)
    }

    @Test fun `isFormValid is false when dob is missing but name is set`() {
        viewModel.onDisplayNameChanged("Alice")
        assertFalse(viewModel.isFormValid)
    }

    @Test fun `isFormValid is false when name exceeds 40 chars`() {
        viewModel.onDisplayNameChanged("A".repeat(41))
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))
        assertFalse(viewModel.isFormValid)
    }

    @Test fun `isFormValid is true with name, dob, and phone when password not required`() {
        viewModel.onDisplayNameChanged("Alice")
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))
        viewModel.onPhoneCountryChanged("NL")
        viewModel.onPhoneNumberChanged("612345678")
        assertTrue(viewModel.isFormValid)
    }

    @Test fun `isFormValid is false when passwordRequired but password missing`() {
        viewModel.onDisplayNameChanged("Alice")
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))
        viewModel.onPhoneCountryChanged("NL")
        viewModel.onPhoneNumberChanged("612345678")
        viewModel.setPasswordRequirement(true)
        assertFalse(viewModel.isFormValid)
    }

    @Test fun `isFormValid is false when password is too short`() {
        viewModel.onDisplayNameChanged("Alice")
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))
        viewModel.onPhoneCountryChanged("NL")
        viewModel.onPhoneNumberChanged("612345678")
        viewModel.setPasswordRequirement(true)
        viewModel.onPasswordChanged("short")
        viewModel.onPasswordConfirmChanged("short")
        assertFalse(viewModel.isFormValid)
    }

    @Test fun `isFormValid is false when passwords do not match`() {
        viewModel.onDisplayNameChanged("Alice")
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))
        viewModel.onPhoneCountryChanged("NL")
        viewModel.onPhoneNumberChanged("612345678")
        viewModel.setPasswordRequirement(true)
        viewModel.onPasswordChanged("validpass1")
        viewModel.onPasswordConfirmChanged("validpass2")
        assertFalse(viewModel.isFormValid)
    }

    @Test fun `isFormValid is true with matching 8+ char password when required`() {
        viewModel.onDisplayNameChanged("Alice")
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))
        viewModel.onPhoneCountryChanged("NL")
        viewModel.onPhoneNumberChanged("612345678")
        viewModel.setPasswordRequirement(true)
        viewModel.onPasswordChanged("validpass1")
        viewModel.onPasswordConfirmChanged("validpass1")
        assertTrue(viewModel.isFormValid)
    }

    @Test fun `isFormValid trims whitespace-only name as blank`() {
        viewModel.onDisplayNameChanged("   ")
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))
        assertFalse(viewModel.isFormValid)
    }

    @Test fun `submit with missing phone country surfaces INVALID_PHONE_COUNTRY`() = runTest(dispatcher) {
        viewModel.onDisplayNameChanged("Alice")
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))
        viewModel.onPhoneNumberChanged("612345678")
        viewModel.submit()
        advanceUntilIdle()
        assertEquals(BootstrapError.INVALID_PHONE_COUNTRY, viewModel.ui.value.error)
    }

    /** Owner ruling: the phone is optional. Empty phone → valid, and no phone is sent. */
    @Test fun `empty phone is optional - form valid and request has no phone`() = runTest(dispatcher) {
        whenever(repository.completeProfile(any(), any(), anyOrNull(), anyOrNull()))
            .thenReturn(Result.success(AccountState.Loaded(
                uid = "uid-1", email = "a@b.com", displayName = "Alice",
                dateOfBirth = null, phoneNumber = null,
                status = AccountStatus.ACTIVE, role = "user")))

        viewModel.onDisplayNameChanged("Alice")
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))
        assertTrue("no country, no phone", viewModel.isFormValid)
        viewModel.onPhoneCountryChanged("NL")  // the Fragment seeds this from the device locale
        viewModel.onPhoneNumberChanged("  ")
        assertTrue("seeded country, blank phone", viewModel.isFormValid)
        viewModel.submit()
        advanceUntilIdle()

        verify(repository).completeProfile("Alice", LocalDate.of(2000, 1, 1), null, null)
        verify(firebaseAuth, never()).signInWithEmailAndPassword(any(), any()) // an email account keeps its session
        assertEquals(BootstrapNav.NavigateToMain, viewModel.nav.value)
    }

    @Test fun `submit with too-short national number surfaces INVALID_PHONE`() = runTest(dispatcher) {
        viewModel.onDisplayNameChanged("Alice")
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))
        viewModel.onPhoneCountryChanged("NL")
        viewModel.onPhoneNumberChanged("12345")
        viewModel.submit()
        advanceUntilIdle()
        assertEquals(BootstrapError.INVALID_PHONE, viewModel.ui.value.error)
    }

    /**
     * Continue is disabled while the form is invalid, so errors that only appear after a
     * submit are never seen. Once the user has started filling the form, the first thing
     * blocking Continue is shown: on its field if the user has touched that field, otherwise
     * in the line above Continue. A pristine form shows nothing.
     */
    @Test fun `shownError is null on a pristine form, even with a seeded name`() {
        viewModel.seedDisplayName("Alice")
        viewModel.onDisplayNameChanged("Alice")   // the Fragment's setText echo
        viewModel.onPhoneCountryChanged("NL")     // locale seed
        viewModel.setPasswordRequirement(true)
        assertFalse(viewModel.isFormValid)
        assertNull(viewModel.shownError())
    }

    @Test fun `typing a name puts the date-of-birth reason by Continue, not on the untouched date field`() {
        viewModel.onDisplayNameChanged("A")
        assertEquals(ShownError(BootstrapError.INVALID_DOB, onField = false), viewModel.shownError())
    }

    @Test fun `a Google user who picks a date sees the password rule by Continue, not on the password field`() {
        viewModel.seedDisplayName("Alice")
        viewModel.setPasswordRequirement(true)
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))
        assertEquals(ShownError(BootstrapError.INVALID_PASSWORD, onField = false), viewModel.shownError())

        // Still typing in the password field: no error on it, but Continue says why it is off.
        viewModel.onPasswordChanged("short")
        assertEquals(ShownError(BootstrapError.INVALID_PASSWORD, onField = false), viewModel.shownError())
        viewModel.onFieldLeft(BootstrapField.PASSWORD)
        assertEquals(ShownError(BootstrapError.INVALID_PASSWORD, onField = true), viewModel.shownError())
    }

    @Test fun `the password rule stays off the password field on every keystroke until it is left`() {
        viewModel.onDisplayNameChanged("Alice")
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))
        viewModel.setPasswordRequirement(true)
        for (typed in listOf("v", "va", "val", "vali")) {
            viewModel.onPasswordChanged(typed)
            assertEquals(ShownError(BootstrapError.INVALID_PASSWORD, onField = false), viewModel.shownError())
        }
    }

    @Test fun `a valid password with an empty confirmation asks to confirm it, by Continue`() {
        viewModel.onDisplayNameChanged("Alice")
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))
        viewModel.setPasswordRequirement(true)
        viewModel.onPasswordChanged("validpass1")
        assertEquals(ShownError(BootstrapError.CONFIRM_PASSWORD, onField = false), viewModel.shownError())
        assertFalse(viewModel.isFormValid)
        // Leaving the confirmation empty puts the same ask on its field.
        viewModel.onFieldLeft(BootstrapField.CONFIRM)
        assertEquals(ShownError(BootstrapError.CONFIRM_PASSWORD, onField = true), viewModel.shownError())
    }

    @Test fun `password mismatch waits until the confirmation is as long as the password`() {
        viewModel.onDisplayNameChanged("Alice")
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))
        viewModel.setPasswordRequirement(true)
        viewModel.onPasswordChanged("validpass1")

        viewModel.onPasswordConfirmChanged("valid")          // a prefix, still typing: not a mismatch yet
        assertEquals(ShownError(BootstrapError.CONFIRM_PASSWORD, onField = false), viewModel.shownError())
        viewModel.onPasswordConfirmChanged("validpass2")     // same length, different: by Continue while focused
        assertEquals(ShownError(BootstrapError.PASSWORD_MISMATCH, onField = false), viewModel.shownError())
        viewModel.onFieldLeft(BootstrapField.CONFIRM)
        assertEquals(ShownError(BootstrapError.PASSWORD_MISMATCH, onField = true), viewModel.shownError())
        viewModel.onPasswordConfirmChanged("validpass1")
        assertNull(viewModel.shownError())
        assertTrue(viewModel.isFormValid)
    }

    @Test fun `a confirmation that is not a prefix of the password is a mismatch at once`() {
        viewModel.onDisplayNameChanged("Alice")
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))
        viewModel.setPasswordRequirement(true)
        viewModel.onPasswordChanged("validpass1")
        viewModel.onPasswordConfirmChanged("vx")             // shorter, but already wrong
        assertEquals(ShownError(BootstrapError.PASSWORD_MISMATCH, onField = false), viewModel.shownError())
        viewModel.onFieldLeft(BootstrapField.CONFIRM)
        assertEquals(ShownError(BootstrapError.PASSWORD_MISMATCH, onField = true), viewModel.shownError())
    }

    @Test fun `a short confirmation is a mismatch once its field is left`() {
        viewModel.onDisplayNameChanged("Alice")
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))
        viewModel.setPasswordRequirement(true)
        viewModel.onPasswordChanged("validpass1")
        viewModel.onPasswordConfirmChanged("valid")
        viewModel.onFieldLeft(BootstrapField.CONFIRM)
        assertEquals(ShownError(BootstrapError.PASSWORD_MISMATCH, onField = true), viewModel.shownError())
    }

    @Test fun `a typed but invalid phone goes on the phone field only once the field is left`() {
        viewModel.onDisplayNameChanged("Alice")
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))
        viewModel.onPhoneCountryChanged("NL")
        viewModel.onPhoneNumberChanged("1")
        assertEquals(ShownError(BootstrapError.INVALID_PHONE, onField = false), viewModel.shownError())
        viewModel.onPhoneNumberChanged("12345")
        assertEquals(ShownError(BootstrapError.INVALID_PHONE, onField = false), viewModel.shownError())
        viewModel.onFieldLeft(BootstrapField.PHONE)
        assertEquals(ShownError(BootstrapError.INVALID_PHONE, onField = true), viewModel.shownError())
        viewModel.onPhoneNumberChanged("")
        assertNull(viewModel.shownError())
    }

    /** SAVE_FAILED is the server's answer, not any one field's: it goes in the line by Continue,
     *  never on a field (it used to sit on Date of birth, painting a valid date red). */
    @Test fun `shownError prefers a submit or server error`() {
        viewModel.onDisplayNameChanged("Alice")
        viewModel.surfaceError(BootstrapError.SAVE_FAILED)
        assertEquals(ShownError(BootstrapError.SAVE_FAILED, onField = false), viewModel.shownError())
    }

    /**
     * The server's under-13 rejection is permanent: it revokes tokens, disables the
     * Firebase account and tombstones it, with no recovery. So a mistyped year must never
     * reach it. This pins that the request is not even sent.
     */
    @Test fun `submit with an under-age dob surfaces UNDER_AGE and never calls the server`() =
        runTest(dispatcher) {
            viewModel.onDisplayNameChanged("Alice")
            viewModel.onDobChanged(LocalDate.now().minusYears(12))
            viewModel.onPhoneCountryChanged("NL")
            viewModel.onPhoneNumberChanged("612345678")
            viewModel.submit()
            advanceUntilIdle()

            assertEquals(BootstrapError.UNDER_AGE, viewModel.ui.value.error)
            assertEquals(BootstrapNav.Idle, viewModel.nav.value)
            verify(repository, never()).completeProfile(any(), any(), anyOrNull(), anyOrNull())
        }

    // --- Google sign-up: the backend sets the password with the profile; that revokes the session ---

    private fun firebaseUser(id: String): FirebaseUser = mock {
        on { uid } doReturn id
        on { email } doReturn "a@b.com"
    }

    /** The Google user filling the form, signed in. */
    private fun googleOwner(): FirebaseUser = firebaseUser("uid-1").also { whenever(firebaseAuth.currentUser).thenReturn(it) }

    private fun signedInAs(id: String): Task<AuthResult> {
        val user = firebaseUser(id) // built first: Mockito can't build a mock inside another's stubbing
        return Tasks.forResult(mock<AuthResult> { on { this.user } doReturn user })
    }

    private fun signInAnswers(vararg answers: Task<AuthResult>) {
        whenever(firebaseAuth.signInWithEmailAndPassword(any(), any())).thenReturn(answers.first(), *answers.drop(1).toTypedArray())
    }

    private suspend fun profileAnswers(result: Result<AccountState.Loaded>) {
        whenever(repository.completeProfile(any(), any(), anyOrNull(), anyOrNull())).thenReturn(result)
    }

    private fun saved() = Result.success(AccountState.Loaded(
        uid = "uid-1", email = "a@b.com", displayName = "Alice",
        dateOfBirth = null, phoneNumber = null, status = AccountStatus.ACTIVE, role = "user"))

    private fun fillGoogleSignUpForm(password: String = "longenough1") {
        viewModel.setPasswordRequirement(true)
        viewModel.onDisplayNameChanged("Alice")
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))
        viewModel.onPasswordChanged(password)
        viewModel.onPasswordConfirmChanged(password)
    }

    @Test fun `a Google sign-up sends its password with the profile and signs in again with it`() = runTest(dispatcher) {
        val owner = googleOwner()
        profileAnswers(saved())
        signInAnswers(signedInAs("uid-1"))
        fillGoogleSignUpForm()

        viewModel.submit()
        advanceUntilIdle()

        verify(repository).completeProfile("Alice", LocalDate.of(2000, 1, 1), null, "longenough1")
        verify(firebaseAuth).signInWithEmailAndPassword("a@b.com", "longenough1")
        verify(owner, never()).updatePassword(any())
        assertEquals(BootstrapNav.NavigateToMain, viewModel.nav.value)
        assertNull(viewModel.ui.value.error)
    }

    @Test fun `Main waits for the new sign-in`() = runTest(dispatcher) {
        googleOwner()
        profileAnswers(saved())
        val signIn = TaskCompletionSource<AuthResult>()
        signInAnswers(signIn.task)
        fillGoogleSignUpForm()

        viewModel.submit()
        advanceUntilIdle()
        assertEquals(BootstrapNav.Idle, viewModel.nav.value)
        assertTrue(viewModel.ui.value.isLoading)

        signIn.setResult(signedInAs("uid-1").result)
        advanceUntilIdle()
        assertEquals(BootstrapNav.NavigateToMain, viewModel.nav.value)
    }

    @Test fun `a failed sign-in stays on screen, and its retry only signs in, with the password sent`() = runTest(dispatcher) {
        googleOwner()
        profileAnswers(saved())
        signInAnswers(Tasks.forException(java.io.IOException("offline")), signedInAs("uid-1"))
        fillGoogleSignUpForm()

        viewModel.submit()
        advanceUntilIdle()
        assertEquals(BootstrapError.PASSWORD_SET_FAILED, viewModel.ui.value.error)
        assertFalse(viewModel.ui.value.isLoading)
        assertEquals(BootstrapNav.Idle, viewModel.nav.value)

        // The password set revoked the session: Firebase may have signed the owner out meanwhile.
        whenever(firebaseAuth.currentUser).thenReturn(null)
        fillGoogleSignUpForm(password = "typed-meanwhile")
        viewModel.submit()
        advanceUntilIdle()

        verify(repository, times(1)).completeProfile(any(), any(), anyOrNull(), anyOrNull()) // committed: never re-sent
        verify(firebaseAuth, times(2)).signInWithEmailAndPassword("a@b.com", "longenough1")
        verify(firebaseAuth, never()).signInWithEmailAndPassword(any(), eq("typed-meanwhile"))
        assertEquals(BootstrapNav.NavigateToMain, viewModel.nav.value)
    }

    @Test fun `a sign-in that lands on another account is signed out, never taken to Main`() = runTest(dispatcher) {
        googleOwner()
        profileAnswers(saved())
        signInAnswers(signedInAs("uid-2"))
        fillGoogleSignUpForm()

        viewModel.submit()
        advanceUntilIdle()

        verify(firebaseAuth).signOut()
        assertEquals(BootstrapError.PASSWORD_SET_FAILED, viewModel.ui.value.error)
        assertEquals(BootstrapNav.Idle, viewModel.nav.value)
    }

    @Test fun `a user change while the profile saves is left alone`() = runTest(dispatcher) {
        val owner = googleOwner()
        val other = firebaseUser("uid-2")
        val profileSent = { mockingDetails(repository).invocations.any { it.method.name.startsWith("completeProfile") } }
        whenever(firebaseAuth.currentUser).thenAnswer { if (profileSent()) other else owner }
        profileAnswers(saved())
        fillGoogleSignUpForm()

        viewModel.submit()
        advanceUntilIdle()

        verify(firebaseAuth, never()).signInWithEmailAndPassword(any(), any())
        assertEquals(BootstrapError.PASSWORD_SET_FAILED, viewModel.ui.value.error)
    }

    @Test fun `a 400 invalid_password goes on the password field`() = runTest(dispatcher) {
        googleOwner()
        profileAnswers(Result.failure(InvalidPasswordError()))
        fillGoogleSignUpForm()

        viewModel.submit()
        advanceUntilIdle()

        assertEquals(ShownError(BootstrapError.INVALID_PASSWORD, onField = true), viewModel.shownError())
        verify(firebaseAuth, never()).signInWithEmailAndPassword(any(), any())
    }

    // --- a save that failed after the server set the password (it sets it first, revoking the session) ---

    @Test fun `a 401 save whose password works re-sends the profile on the new session, never a sign-out`() = runTest(dispatcher) {
        googleOwner()
        val revoked = retrofit2.HttpException(retrofit2.Response.error<Any>(401, "".toResponseBody()))
        whenever(repository.completeProfile(any(), any(), anyOrNull(), anyOrNull())).thenReturn(Result.failure(revoked), saved())
        signInAnswers(signedInAs("uid-1"))
        fillGoogleSignUpForm()

        viewModel.submit()
        advanceUntilIdle()

        verify(firebaseAuth, times(1)).signInWithEmailAndPassword("a@b.com", "longenough1")
        verify(repository).completeProfile("Alice", LocalDate.of(2000, 1, 1), null, "longenough1")
        verify(repository).completeProfile("Alice", LocalDate.of(2000, 1, 1), null, null) // it has its password now
        verify(firebaseAuth, never()).signOut()
        assertEquals(BootstrapNav.NavigateToMain, viewModel.nav.value)
    }

    @Test fun `a lost save whose password does not work shows SAVE_FAILED and the retry re-sends the profile`() = runTest(dispatcher) {
        googleOwner()
        whenever(repository.completeProfile(any(), any(), anyOrNull(), anyOrNull()))
            .thenReturn(Result.failure(java.io.IOException("timeout")), saved())
        signInAnswers(Tasks.forException(IllegalStateException("wrong password")), signedInAs("uid-1"))
        fillGoogleSignUpForm()

        viewModel.submit()
        advanceUntilIdle()
        assertEquals(BootstrapError.SAVE_FAILED, viewModel.ui.value.error)
        assertEquals(BootstrapNav.Idle, viewModel.nav.value)

        viewModel.submit()
        advanceUntilIdle()
        verify(repository, times(2)).completeProfile(any(), any(), anyOrNull(), anyOrNull())
        assertEquals(BootstrapNav.NavigateToMain, viewModel.nav.value)
    }

    private fun httpError(code: Int) = retrofit2.HttpException(retrofit2.Response.error<Any>(code, "".toResponseBody()))

    /** 403 (unverified email, blocked envelope), 404, 429, a plain 400: refused before anything was set. */
    @Test fun `a refusal that sets nothing tries no sign-in`() = runTest(dispatcher) {
        googleOwner()
        signInAnswers(signedInAs("uid-1"))
        for (code in listOf(400, 403, 404, 429)) {
            profileAnswers(Result.failure(httpError(code)))
            fillGoogleSignUpForm()
            viewModel.submit()
            advanceUntilIdle()
            assertEquals("$code", BootstrapError.SAVE_FAILED, viewModel.ui.value.error)
        }
        verify(firebaseAuth, never()).signInWithEmailAndPassword(any(), any())
    }

    @Test fun `a 503 save may have set the password, so it signs in first`() = runTest(dispatcher) {
        googleOwner()
        whenever(repository.completeProfile(any(), any(), anyOrNull(), anyOrNull())).thenReturn(Result.failure(httpError(503)), saved())
        signInAnswers(signedInAs("uid-1"))
        fillGoogleSignUpForm()

        viewModel.submit()
        advanceUntilIdle()

        verify(firebaseAuth).signInWithEmailAndPassword("a@b.com", "longenough1")
        assertEquals(BootstrapNav.NavigateToMain, viewModel.nav.value)
    }

    @Test fun `the form keeps its owner after Firebase signs the revoked session out`() = runTest(dispatcher) {
        googleOwner()
        whenever(repository.completeProfile(any(), any(), anyOrNull(), anyOrNull()))
            .thenReturn(Result.failure(java.io.IOException("timeout")), Result.failure(httpError(401)), saved())
        whenever(firebaseAuth.signInWithEmailAndPassword(any(), any())).thenAnswer {
            whenever(firebaseAuth.currentUser).thenReturn(null) // the set revoked the session; Firebase signed it out
            Tasks.forException<AuthResult>(java.io.IOException("offline"))
        }
        fillGoogleSignUpForm()
        viewModel.submit()
        advanceUntilIdle()
        assertEquals(BootstrapError.SAVE_FAILED, viewModel.ui.value.error)

        signInAnswers(signedInAs("uid-1"))
        viewModel.submit() // the unsigned POST 401s; the owner's password is still tried
        advanceUntilIdle()

        verify(firebaseAuth, times(2)).signInWithEmailAndPassword("a@b.com", "longenough1")
        assertEquals(BootstrapNav.NavigateToMain, viewModel.nav.value)
    }

    @Test fun `a 500 PASSWORD_SET_FAILED tries no sign-in, and the retry re-sends the profile`() = runTest(dispatcher) {
        googleOwner()
        whenever(repository.completeProfile(any(), any(), anyOrNull(), anyOrNull()))
            .thenReturn(Result.failure(PasswordNotSetError()), saved())
        signInAnswers(signedInAs("uid-1"))
        fillGoogleSignUpForm()

        viewModel.submit()
        advanceUntilIdle()
        assertEquals(BootstrapError.SAVE_FAILED, viewModel.ui.value.error)
        verify(firebaseAuth, never()).signInWithEmailAndPassword(any(), any())

        viewModel.submit()
        advanceUntilIdle()
        verify(repository, times(2)).completeProfile(any(), any(), anyOrNull(), anyOrNull())
        assertEquals(BootstrapNav.NavigateToMain, viewModel.nav.value)
    }

    @Test fun `once the password signs in, a failed re-send is retried without a password`() = runTest(dispatcher) {
        googleOwner()
        val revoked = retrofit2.HttpException(retrofit2.Response.error<Any>(401, "".toResponseBody()))
        whenever(repository.completeProfile(any(), any(), anyOrNull(), anyOrNull()))
            .thenReturn(Result.failure(revoked), Result.failure(java.io.IOException("offline")), saved())
        signInAnswers(signedInAs("uid-1"))
        fillGoogleSignUpForm()

        viewModel.submit()
        advanceUntilIdle()
        assertEquals(BootstrapError.SAVE_FAILED, viewModel.ui.value.error)
        assertFalse("the account has its password now", viewModel.ui.value.passwordRequired)

        viewModel.submit()
        advanceUntilIdle()
        verify(repository, times(2)).completeProfile("Alice", LocalDate.of(2000, 1, 1), null, null) // the re-send and the retry
        verify(firebaseAuth, times(1)).signInWithEmailAndPassword(any(), any())
        assertEquals(BootstrapNav.NavigateToMain, viewModel.nav.value)
    }

    // --- a 200 that set no password (one existed, or a backend that ignores the field) ---

    private fun wrongPassword(): Task<AuthResult> =
        Tasks.forException(FirebaseAuthInvalidCredentialsException("ERROR_WRONG_PASSWORD", "wrong password"))

    @Test fun `a 200 whose password is refused goes to Main as the owner, refreshed`() = runTest(dispatcher) {
        googleOwner()
        profileAnswers(saved())
        signInAnswers(wrongPassword())
        fillGoogleSignUpForm()

        viewModel.submit()
        advanceUntilIdle()

        verify(repository).fetchMe()
        assertEquals(BootstrapNav.NavigateToMain, viewModel.nav.value)
    }

    @Test fun `a refused password does not lock the retry to it`() = runTest(dispatcher) {
        val owner = googleOwner()
        profileAnswers(saved())
        whenever(firebaseAuth.signInWithEmailAndPassword(any(), any())).thenAnswer {
            whenever(firebaseAuth.currentUser).thenReturn(null) // the owner's session is gone meanwhile
            wrongPassword()
        }
        fillGoogleSignUpForm()
        viewModel.submit()
        advanceUntilIdle()
        assertEquals("the password was never set", BootstrapError.SAVE_FAILED, viewModel.ui.value.error)

        whenever(firebaseAuth.currentUser).thenReturn(owner)
        signInAnswers(signedInAs("uid-1"))
        fillGoogleSignUpForm(password = "typed-again")
        viewModel.submit()
        advanceUntilIdle()

        verify(firebaseAuth).signInWithEmailAndPassword("a@b.com", "typed-again")
        assertEquals(BootstrapNav.NavigateToMain, viewModel.nav.value)
    }

    // --- 409: the profile was already committed (e.g. the first response was lost) ---

    @Test fun `a 409 with a password signs in with it and goes to Main`() = runTest(dispatcher) {
        googleOwner()
        profileAnswers(Result.failure(ProfileAlreadyCompletedError()))
        signInAnswers(signedInAs("uid-1"))
        fillGoogleSignUpForm()

        viewModel.submit()
        advanceUntilIdle()

        verify(firebaseAuth).signInWithEmailAndPassword("a@b.com", "longenough1")
        verify(repository).fetchMe() // the PENDING_PROFILE record is replaced before Main
        assertEquals(BootstrapNav.NavigateToMain, viewModel.nav.value)
    }

    @Test fun `a 409 whose sign-in fails goes to Main while the owner is still signed in`() = runTest(dispatcher) {
        googleOwner()
        profileAnswers(Result.failure(ProfileAlreadyCompletedError()))
        signInAnswers(Tasks.forException(IllegalStateException("wrong password")))
        fillGoogleSignUpForm()

        viewModel.submit()
        advanceUntilIdle()

        verify(repository).fetchMe()
        assertEquals(BootstrapNav.NavigateToMain, viewModel.nav.value)
    }

    @Test fun `a 409 whose sign-in fails with the owner gone shows SAVE_FAILED`() = runTest(dispatcher) {
        val owner = googleOwner()
        profileAnswers(Result.failure(ProfileAlreadyCompletedError()))
        whenever(firebaseAuth.signInWithEmailAndPassword(any(), any())).thenAnswer {
            whenever(firebaseAuth.currentUser).thenReturn(null) // the revoked session is gone too
            Tasks.forException<AuthResult>(IllegalStateException("wrong password"))
        }
        fillGoogleSignUpForm()

        viewModel.submit()
        advanceUntilIdle()

        assertEquals(BootstrapError.SAVE_FAILED, viewModel.ui.value.error)
        assertEquals(BootstrapNav.Idle, viewModel.nav.value)
        verify(owner, never()).updatePassword(any())
    }

    @Test fun `a 409 for an email account stays SAVE_FAILED`() = runTest(dispatcher) {
        googleOwner()
        profileAnswers(Result.failure(ProfileAlreadyCompletedError()))
        viewModel.onDisplayNameChanged("Alice")
        viewModel.onDobChanged(LocalDate.of(2000, 1, 1))

        viewModel.submit()
        advanceUntilIdle()

        assertEquals(BootstrapError.SAVE_FAILED, viewModel.ui.value.error)
        verify(firebaseAuth, never()).signInWithEmailAndPassword(any(), any())
    }

    // --- process death and a gone screen ---

    @Test fun `a restored screen whose profile was saved only signs in again`() = runTest(dispatcher) {
        googleOwner()
        profileAnswers(saved())
        signInAnswers(Tasks.forException(java.io.IOException("offline")), signedInAs("uid-1"))
        fillGoogleSignUpForm()
        viewModel.submit()
        advanceUntilIdle()

        // The process dies; the restored screen gets a fresh ViewModel and the user types the password again.
        viewModel = ProfileBootstrapViewModel(repository, firebaseAuth, ctx, savedState)
        fillGoogleSignUpForm()
        viewModel.submit()
        advanceUntilIdle()

        verify(repository, times(1)).completeProfile(any(), any(), anyOrNull(), anyOrNull())
        assertEquals(BootstrapNav.NavigateToMain, viewModel.nav.value)
    }

    @Test fun `a profile saved for another user before process death is not trusted`() = runTest(dispatcher) {
        googleOwner()
        profileAnswers(saved())
        signInAnswers(Tasks.forException(java.io.IOException("offline")))
        fillGoogleSignUpForm()
        viewModel.submit()
        advanceUntilIdle() // uid-1's profile saved, its sign-in failed

        val other = firebaseUser("uid-2")
        whenever(firebaseAuth.currentUser).thenReturn(other)
        signInAnswers(signedInAs("uid-2"))
        viewModel = ProfileBootstrapViewModel(repository, firebaseAuth, ctx, savedState)
        fillGoogleSignUpForm()
        viewModel.submit()
        advanceUntilIdle()

        verify(repository, times(2)).completeProfile(any(), any(), anyOrNull(), anyOrNull()) // uid-2's own profile is sent
        assertEquals(BootstrapNav.NavigateToMain, viewModel.nav.value)
    }

    @Test fun `a gone screen during the sign-in ends quietly`() = runTest(dispatcher) {
        googleOwner()
        profileAnswers(saved())
        signInAnswers(TaskCompletionSource<AuthResult>().task)
        fillGoogleSignUpForm()
        viewModel.submit()
        advanceUntilIdle()

        viewModel.viewModelScope.cancel()
        advanceUntilIdle()

        assertNull(viewModel.ui.value.error)
    }

    @Test fun `a cancelled sign-in task is a failure, not a stuck screen`() = runTest(dispatcher) {
        googleOwner()
        profileAnswers(saved())
        signInAnswers(Tasks.forCanceled())
        fillGoogleSignUpForm()

        viewModel.submit()
        advanceUntilIdle()

        assertEquals(BootstrapError.PASSWORD_SET_FAILED, viewModel.ui.value.error)
        assertFalse(viewModel.ui.value.isLoading)
    }
}
