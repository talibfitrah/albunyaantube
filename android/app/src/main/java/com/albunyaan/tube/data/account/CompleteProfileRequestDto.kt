package com.albunyaan.tube.data.account

import com.squareup.moshi.JsonClass

@JsonClass(generateAdapter = true)
data class CompleteProfileRequestDto(
    val displayName: String,
    /** Wire format: "YYYY-MM-DD". */
    val dateOfBirth: String,
    /** E.164 international format, e.g. "+31612345678"; null = not given (optional). */
    val phoneNumber: String?,
    /** A Google sign-up's new password, set by the backend with the profile; null = none (not sent). */
    val password: String? = null,
)
