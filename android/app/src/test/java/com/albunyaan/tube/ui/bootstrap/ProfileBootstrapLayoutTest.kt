package com.albunyaan.tube.ui.bootstrap

import android.view.ContextThemeWrapper
import android.view.LayoutInflater
import android.view.View
import androidx.test.core.app.ApplicationProvider
import com.albunyaan.tube.R
import org.junit.Assert.assertFalse
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/** The typed password never goes into saved view state (written to disk when the app is backgrounded). */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [31])
class ProfileBootstrapLayoutTest {

    @Test
    fun passwordFieldsKeepNoSavedStateOnEveryScreenSize() {
        for (qualifiers in listOf("w411dp-h891dp", "sw600dp", "sw720dp-land")) {
            RuntimeEnvironment.setQualifiers(qualifiers)
            val context = ContextThemeWrapper(ApplicationProvider.getApplicationContext(), R.style.Theme_Albunyaan)
            val root = LayoutInflater.from(context).inflate(R.layout.fragment_profile_bootstrap, null)
            for (id in listOf(R.id.passwordField, R.id.passwordConfirmField)) {
                assertFalse("$qualifiers: ${context.resources.getResourceEntryName(id)}", root.findViewById<View>(id).isSaveEnabled)
            }
        }
    }
}
