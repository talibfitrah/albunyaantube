package com.albunyaan.tube.ui.bootstrap

import android.os.Bundle
import android.text.Editable
import android.text.TextWatcher
import android.view.View
import androidx.activity.OnBackPressedCallback
import androidx.activity.result.contract.ActivityResultContracts
import androidx.fragment.app.Fragment
import androidx.fragment.app.viewModels
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import androidx.navigation.fragment.findNavController
import com.albunyaan.tube.R
import com.albunyaan.tube.auth.AuthRepository
import com.albunyaan.tube.auth.GoogleAccount
import com.google.android.gms.auth.api.signin.GoogleSignIn
import com.google.android.gms.common.api.ApiException
import com.google.android.material.button.MaterialButton
import com.google.android.material.datepicker.MaterialDatePicker
import android.widget.ArrayAdapter
import android.widget.AutoCompleteTextView
import android.widget.TextView
import com.albunyaan.tube.util.PhoneFormat
import com.google.android.material.textfield.TextInputEditText
import com.google.android.material.textfield.TextInputLayout
import com.google.firebase.auth.EmailAuthProvider
import com.google.firebase.auth.FirebaseAuth
import dagger.hilt.android.AndroidEntryPoint
import kotlinx.coroutines.launch

import java.time.Instant
import java.time.LocalDate
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import javax.inject.Inject

/**
 * Plan C T8: Profile-bootstrap form.
 *
 * Shown after first sign-in when the user's account status is PENDING_PROFILE.
 * Collects displayName + date-of-birth, submits to AccountRepository which
 * calls POST /api/account/profile. On success, navigates to main shell. On
 * 422 AGE_INELIGIBLE, navigates to AgeIneligibleFragment (T9). Any other save
 * failure shows in the line above Continue (formHint).
 *
 * Navigation: see app_nav_graph.xml — profileBootstrapFragment node (T8 stub,
 * finalised in T10).
 */
@AndroidEntryPoint
class ProfileBootstrapFragment : Fragment(R.layout.fragment_profile_bootstrap) {

    @Inject lateinit var firebaseAuth: FirebaseAuth
    @Inject lateinit var authRepository: AuthRepository
    @Inject lateinit var googleAccount: GoogleAccount
    private val viewModel: ProfileBootstrapViewModel by viewModels()

    /** Google's own confirmation of the signed-in account, when it can't be done silently (registered before CREATED). */
    private val googleConfirmLauncher = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        // Cancelled or failed: no account, so no token.
        val idToken = runCatching { GoogleSignIn.getSignedInAccountFromIntent(result.data).getResult(ApiException::class.java).idToken }
            .getOrNull()
        viewModel.onGoogleConfirmed(idToken)
    }

    private lateinit var displayNameLayout: TextInputLayout
    private lateinit var displayNameField: TextInputEditText
    private lateinit var dobLayout: TextInputLayout
    private lateinit var dobField: TextInputEditText
    private lateinit var passwordExplainer: View
    private lateinit var passwordLayout: TextInputLayout
    private lateinit var passwordField: TextInputEditText
    private lateinit var passwordConfirmLayout: TextInputLayout
    private lateinit var passwordConfirmField: TextInputEditText
    private lateinit var phoneCountryLayout: TextInputLayout
    private lateinit var phoneCountryField: AutoCompleteTextView
    private lateinit var phoneLayout: TextInputLayout
    private lateinit var phoneField: TextInputEditText
    private lateinit var submitButton: MaterialButton
    private lateinit var formHint: TextView

    override fun onViewCreated(view: View, savedInstanceState: Bundle?) {
        super.onViewCreated(view, savedInstanceState)
        bindViews(view)
        // A rebuilt view (theme, locale) shows the password fields empty: they keep no saved state, so the typed
        // password never reaches disk. The form forgets it too, so Continue can't set a password the user can't see.
        if (savedInstanceState != null) {
            viewModel.onPasswordChanged("")
            viewModel.onPasswordConfirmChanged("")
        }

        // Populate phone-country dropdown
        val countries = PhoneFormat.countryRows(requireContext())
        val countryAdapter = ArrayAdapter(
            requireContext(),
            android.R.layout.simple_list_item_1,
            countries.map { it.second },
        )
        phoneCountryField.setAdapter(countryAdapter)
        phoneCountryField.setOnItemClickListener { _, _, position, _ ->
            val row = countries.getOrNull(position) ?: return@setOnItemClickListener
            viewModel.onPhoneCountryChanged(row.first)
        }
        // Seed default selection from device locale — only on first creation,
        // not on rotation, so the user's own selection is not overwritten.
        val defaultIso = (requireContext().resources.configuration.locales[0].country)
            .takeIf { it.isNotBlank() } ?: "NL"
        if (savedInstanceState == null && viewModel.ui.value.phoneCountry == null) {
            countries.firstOrNull { it.first == defaultIso }?.let { (iso, display) ->
                phoneCountryField.setText(display, /* filter */ false)
                viewModel.onPhoneCountryChanged(iso)
            }
        }

        wireListeners()

        // D11: back-nav cancels sign-in. Sign out and route to signIn so the user
        // isn't trapped in a splash → /me → PENDING_PROFILE → bootstrap → back loop.
        requireActivity().onBackPressedDispatcher.addCallback(
            viewLifecycleOwner,
            object : OnBackPressedCallback(true) {
                override fun handleOnBackPressed() {
                    viewLifecycleOwner.lifecycleScope.launch {
                        authRepository.signOut()
                        findNavController().navigate(R.id.action_bootstrap_to_signIn)
                    }
                }
            }
        )

        viewModel.seedDisplayName(firebaseAuth.currentUser?.displayName.orEmpty())

        // Path B (bidirectional auth): if the user signed in via Google
        // (or any non-password provider) we prompt for a password so we
        // can attach the password provider after the profile saves. If
        // the user already has a password provider, hide the fields —
        // they already use email/password and don't need another one.
        val providers = firebaseAuth.currentUser?.providerData
            ?.map { it.providerId }
            .orEmpty()
        viewModel.setPasswordRequirement(EmailAuthProvider.PROVIDER_ID !in providers)

        viewLifecycleOwner.lifecycleScope.launch {
            viewLifecycleOwner.repeatOnLifecycle(Lifecycle.State.STARTED) {
                viewModel.ui.collect(::render)
            }
        }

        viewLifecycleOwner.lifecycleScope.launch {
            viewLifecycleOwner.repeatOnLifecycle(Lifecycle.State.STARTED) {
                viewModel.nav.collect { nav ->
                    when (nav) {
                        BootstrapNav.Idle -> Unit
                        BootstrapNav.NavigateToMain -> {
                            findNavController().navigate(R.id.action_bootstrap_to_main)
                            viewModel.consumeNav()
                        }
                        BootstrapNav.NavigateToAgeIneligible -> {
                            findNavController().navigate(R.id.action_bootstrap_to_ageIneligible)
                            viewModel.consumeNav()
                        }
                        BootstrapNav.ConfirmGoogle -> {
                            viewModel.consumeNav()
                            val options = googleAccount.options() ?: return@collect viewModel.onGoogleConfirmed(null)
                            val client = GoogleSignIn.getClient(requireContext(), options)
                            // As SignInFragment: revoke first so Google shows its chooser; a plain sign-in intent
                            // returns the cached account again, which may be the one Firebase just refused.
                            client.revokeAccess().addOnCompleteListener {
                                if (isAdded) googleConfirmLauncher.launch(client.signInIntent) else viewModel.onGoogleConfirmed(null)
                            }
                        }
                    }
                }
            }
        }
    }

    private fun bindViews(v: View) {
        displayNameLayout = v.findViewById(R.id.displayNameLayout)
        displayNameField = v.findViewById(R.id.displayNameField)
        dobLayout = v.findViewById(R.id.dobLayout)
        dobField = v.findViewById(R.id.dobField)
        passwordExplainer = v.findViewById(R.id.passwordExplainer)
        passwordLayout = v.findViewById(R.id.passwordLayout)
        passwordField = v.findViewById(R.id.passwordField)
        passwordConfirmLayout = v.findViewById(R.id.passwordConfirmLayout)
        passwordConfirmField = v.findViewById(R.id.passwordConfirmField)
        phoneCountryLayout = v.findViewById(R.id.phoneCountryLayout)
        phoneCountryField  = v.findViewById(R.id.phoneCountryField)
        phoneLayout        = v.findViewById(R.id.phoneLayout)
        phoneField         = v.findViewById(R.id.phoneField)
        submitButton = v.findViewById(R.id.submitButton)
        formHint = v.findViewById(R.id.formHint)
    }

    private fun wireListeners() {
        displayNameField.addTextChangedListener(object : TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
            override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) = Unit
            override fun afterTextChanged(s: Editable?) {
                viewModel.onDisplayNameChanged(s?.toString().orEmpty())
            }
        })
        passwordField.addTextChangedListener(object : TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
            override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) = Unit
            override fun afterTextChanged(s: Editable?) {
                viewModel.onPasswordChanged(s?.toString().orEmpty())
            }
        })
        passwordConfirmField.addTextChangedListener(object : TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
            override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) = Unit
            override fun afterTextChanged(s: Editable?) {
                viewModel.onPasswordConfirmChanged(s?.toString().orEmpty())
            }
        })
        phoneField.addTextChangedListener(object : TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
            override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) = Unit
            override fun afterTextChanged(s: Editable?) {
                viewModel.onPhoneNumberChanged(s?.toString().orEmpty())
            }
        })
        // Typed fields keep their own error off until the user leaves them (ViewModel.shownError).
        fun View.reportLeft(f: BootstrapField) =
            setOnFocusChangeListener { _, hasFocus -> if (!hasFocus) viewModel.onFieldLeft(f) }
        phoneField.reportLeft(BootstrapField.PHONE)
        passwordField.reportLeft(BootstrapField.PASSWORD)
        passwordConfirmField.reportLeft(BootstrapField.CONFIRM)
        dobField.setOnClickListener { openDatePicker() }
        dobField.isFocusable = false
        submitButton.setOnClickListener { viewModel.submit() }
    }

    private fun openDatePicker() {
        // Cubic R7 P1 — constrain DOB to past dates within a plausible
        // human-lifetime window.
        //
        // Pre-fix MaterialDatePicker.Builder.datePicker() accepted any date
        // including the future. A user picking DOB="2099-01-01" hit a server
        // 422 from validateDateOfBirth, but ate a round-trip the picker
        // could have refused locally. CalendarConstraints.before(today)
        // disables future days in the UI; the 120-year lower bound rejects
        // obviously-bogus 1800s dates that no live user could legitimately
        // claim.
        val nowUtcMs = System.currentTimeMillis()
        val constraints = com.google.android.material.datepicker.CalendarConstraints.Builder()
            .setEnd(nowUtcMs)
            .setStart(nowUtcMs - 120L * 365 * 24 * 60 * 60 * 1000)
            .setValidator(com.google.android.material.datepicker.DateValidatorPointBackward.before(nowUtcMs))
            .build()
        // Open on a plausible adult birth year, NOT on today. Without this the picker
        // lands on the current month, so the nearest tappable day yields an age of 0 --
        // and the server treats under-13 as permanent: it revokes tokens, disables the
        // Firebase account and tombstones it (AccountProfileService.rejectUnderAge), with
        // no recovery. One mis-tap therefore destroys the account for good, which for a
        // Play reviewer means destroying the test credentials we gave them.
        val defaultDobUtcMs = nowUtcMs - ADULT_DOB_DEFAULT_YEARS * 365L * 24 * 60 * 60 * 1000
        val picker = MaterialDatePicker.Builder.datePicker()
            .setTitleText(getString(R.string.bootstrap_dob_label))
            .setCalendarConstraints(constraints)
            .setSelection(defaultDobUtcMs)
            .build()
        picker.addOnPositiveButtonClickListener { utcMillis ->
            val date = Instant.ofEpochMilli(utcMillis).atOffset(ZoneOffset.UTC).toLocalDate()
            viewModel.onDobChanged(date)
        }
        picker.show(parentFragmentManager, "dob-picker")
    }

    private fun render(state: ProfileBootstrapViewModel.UiState) {
        if (displayNameField.text?.toString() != state.displayName) {
            displayNameField.setText(state.displayName)
            displayNameField.setSelection(state.displayName.length)
        }
        dobField.setText(state.dateOfBirth?.format(DateTimeFormatter.ISO_LOCAL_DATE).orEmpty())
        submitButton.isEnabled = viewModel.isFormValid && !state.isLoading

        // Password section visibility is driven entirely by the
        // passwordRequired flag (set on entry from providerData). Don't
        // mutate text-field contents here — the user types in them.
        val passwordVisibility = if (state.passwordRequired) View.VISIBLE else View.GONE
        passwordExplainer.visibility = passwordVisibility
        passwordLayout.visibility = passwordVisibility
        passwordConfirmLayout.visibility = passwordVisibility

        // Field errors only on a field the user touched (typed fields: left); any other blocker goes in formHint
        // by Continue. Set only on change so TalkBack doesn't re-announce every render.
        val shown = viewModel.shownError(state)
        val onField = shown?.takeIf { it.onField }?.error
        fun msg(e: BootstrapError?): String? = e?.let { getString(errorText(it)) }
        displayNameLayout.setErrorIfChanged(msg(onField.takeIf {
            it == BootstrapError.INVALID_NAME || it == BootstrapError.INVALID_NAME_CHARACTERS
        }))
        dobLayout.setErrorIfChanged(msg(onField.takeIf {
            it == BootstrapError.INVALID_DOB || it == BootstrapError.UNDER_AGE
        }))
        // PASSWORD_SET_FAILED: profile already saved; retry the password step (the saved-profile marker
        // guards against a duplicate completeProfile call).
        passwordLayout.setErrorIfChanged(msg(onField.takeIf {
            it == BootstrapError.INVALID_PASSWORD || it == BootstrapError.PASSWORD_SET_FAILED
        }))
        passwordConfirmLayout.setErrorIfChanged(msg(onField.takeIf {
            it == BootstrapError.PASSWORD_MISMATCH || it == BootstrapError.CONFIRM_PASSWORD
        }))
        phoneCountryLayout.setErrorIfChanged(msg(onField.takeIf { it == BootstrapError.INVALID_PHONE_COUNTRY }))
        phoneLayout.setErrorIfChanged(msg(onField.takeIf { it == BootstrapError.INVALID_PHONE }))
        val hint = msg(shown?.takeIf { !it.onField }?.error)
        if (formHint.text?.toString().orEmpty() != hint.orEmpty()) {
            formHint.text = hint
            formHint.visibility = if (hint == null) View.GONE else View.VISIBLE
        }
    }

    private fun TextInputLayout.setErrorIfChanged(message: String?) {
        if (error?.toString() != message) error = message
    }

    private fun errorText(e: BootstrapError): Int = when (e) {
        BootstrapError.INVALID_NAME -> R.string.bootstrap_error_invalid_name
        BootstrapError.INVALID_NAME_CHARACTERS -> R.string.bootstrap_error_invalid_name_characters
        BootstrapError.INVALID_DOB -> R.string.bootstrap_error_invalid_dob
        BootstrapError.UNDER_AGE -> R.string.bootstrap_error_under_age
        BootstrapError.INVALID_PHONE_COUNTRY -> R.string.bootstrap_error_invalid_phone_country
        BootstrapError.INVALID_PHONE -> R.string.bootstrap_error_invalid_phone
        BootstrapError.INVALID_PASSWORD -> R.string.bootstrap_error_invalid_password
        BootstrapError.CONFIRM_PASSWORD -> R.string.bootstrap_error_confirm_password
        BootstrapError.PASSWORD_MISMATCH -> R.string.bootstrap_error_password_mismatch
        BootstrapError.PASSWORD_SET_FAILED -> R.string.bootstrap_error_password_set_failed
        BootstrapError.SAVE_FAILED -> R.string.bootstrap_error_save_failed
    }


    companion object {
        private const val TAG = "ProfileBootstrapFragment"

        /**
         * Year offset the date picker opens on. Any comfortably-adult value works; the
         * point is only that it is not the current year, so an accidental tap cannot
         * produce an under-13 date of birth. See [openDatePicker].
         */
        private const val ADULT_DOB_DEFAULT_YEARS = 25
    }
}
