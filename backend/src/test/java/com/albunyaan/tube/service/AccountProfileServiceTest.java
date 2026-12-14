package com.albunyaan.tube.service;

import com.albunyaan.tube.config.ClockConfig;
import com.albunyaan.tube.model.User;
import com.albunyaan.tube.model.UserStatus;
import com.albunyaan.tube.repository.UserRepository;
import com.google.cloud.Timestamp;
import com.google.firebase.ErrorCode;
import com.google.firebase.FirebaseException;
import com.google.firebase.auth.FirebaseAuth;
import com.google.firebase.auth.FirebaseAuthException;
import com.google.firebase.auth.UserInfo;
import com.google.firebase.auth.UserRecord;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.mockito.Mock;
import org.mockito.junit.jupiter.MockitoExtension;

import java.time.Clock;
import java.time.LocalDate;
import java.time.ZoneOffset;
import java.util.Optional;

import static org.junit.jupiter.api.Assertions.*;
import static org.mockito.ArgumentMatchers.any;
// Note: ProfileValidationException is in the same package — no explicit import needed.
import static org.mockito.ArgumentMatchers.argThat;
import static org.mockito.ArgumentMatchers.eq;
import static org.mockito.Mockito.*;

@ExtendWith(MockitoExtension.class)
class AccountProfileServiceTest {

    @Mock private UserRepository userRepository;
    @Mock private FirebaseAuth firebaseAuth;
    @Mock private AuditLogService auditLogService;

    private AccountProfileService service;
    private final Clock fixedClock = Clock.fixed(
        LocalDate.of(2026, 5, 11).atStartOfDay(ZoneOffset.UTC).toInstant(),
        ZoneOffset.UTC
    );

    @BeforeEach
    void setUp() {
        // Cubic R7 P1 — AccountProfileService now depends on AuditLogService
        // for the orphan-audit emission path. Mocked so the noop path returns
        // cleanly (the audit call itself is best-effort, wrapped in catch).
        service = new AccountProfileService(userRepository, firebaseAuth, fixedClock, auditLogService);
    }

    @Test
    void completeProfileAdultSuccess() throws Exception {
        User existing = new User("uid-1", "a@b.com", null, "user");
        existing.setStatusEnum(UserStatus.PENDING_PROFILE);
        when(userRepository.findByUid("uid-1")).thenReturn(Optional.of(existing));
        when(userRepository.save(any(User.class))).thenAnswer(inv -> inv.getArgument(0));

        User result = service.completeProfile("uid-1", "Alice",
            LocalDate.of(2000, 1, 1), "+31612345678", null); // age 26

        assertEquals(UserStatus.ACTIVE, result.getStatusEnum());
        assertEquals("Alice", result.getDisplayName());
        assertNotNull(result.getDateOfBirth());
        assertNotNull(result.getProfileCompletedAt());
        verify(userRepository).save(any(User.class));
        verify(firebaseAuth, never()).deleteUser(any());
    }

    @Test
    void completeProfileUnder13Rejected() throws Exception {
        User existing = new User("uid-1", "a@b.com", null, "user");
        existing.setStatusEnum(UserStatus.PENDING_PROFILE);
        // Cubic R5 Tier C P1 #11 — rejectUnderAge now SOFT-deletes rather
        // than hard-deletes; the path is findByUid → recordSoftDelete → save.
        when(userRepository.findByUid("uid-1")).thenReturn(Optional.of(existing));
        when(userRepository.save(any(User.class))).thenAnswer(inv -> inv.getArgument(0));

        AgeIneligibleException ex = assertThrows(AgeIneligibleException.class,
            () -> service.completeProfile("uid-1", "Tot", LocalDate.of(2020, 1, 1), "+31612345678", null));

        // Revoke must happen BEFORE the soft-delete write — see Tier C javadoc:
        // if we wrote first and revoke failed, a stale ID token could be used
        // to re-bootstrap from a different device before the tombstone landed.
        var order = inOrder(firebaseAuth, userRepository);
        order.verify(firebaseAuth).revokeRefreshTokens("uid-1");
        order.verify(userRepository).save(argThat((User u) -> u.isDeleted()
                && "age-ineligible".equals(u.getDeleteReason())));
        // hard-delete path is gone — the user remains as a soft-delete tombstone
        // so retry sign-in returns ACCOUNT_DELETED instead of lazy-creating a
        // fresh PENDING_PROFILE row that bypasses the age gate.
        verify(userRepository, never()).deleteByUid(any());
    }

    @Test
    void completeProfileBoundaryExactly13() throws Exception {
        // 2026-05-11 minus 13 years = 2013-05-11 → age 13, eligible
        User existing = new User("uid-1", "a@b.com", null, "user");
        existing.setStatusEnum(UserStatus.PENDING_PROFILE);
        when(userRepository.findByUid("uid-1")).thenReturn(Optional.of(existing));
        when(userRepository.save(any(User.class))).thenAnswer(inv -> inv.getArgument(0));

        User result = service.completeProfile("uid-1", "Teen", LocalDate.of(2013, 5, 11), "+31612345678", null);
        assertEquals(UserStatus.ACTIVE, result.getStatusEnum());
    }

    @Test
    void completeProfileBoundaryDayUnder13() throws Exception {
        // 2013-05-12: birthday in 1 day → still 12, rejected
        User existing = new User("uid-1", "a@b.com", null, "user");
        existing.setStatusEnum(UserStatus.PENDING_PROFILE);
        when(userRepository.findByUid("uid-1")).thenReturn(Optional.of(existing));

        assertThrows(AgeIneligibleException.class,
            () -> service.completeProfile("uid-1", "Almost",
                LocalDate.of(2013, 5, 12), "+31612345678", null));
    }

    private AccountProfileService serviceAt(String instant) {
        // ClockConfig is Clock.systemUTC(): the server's "today" is the UTC date.
        return new AccountProfileService(userRepository, firebaseAuth,
                Clock.fixed(java.time.Instant.parse(instant), ZoneOffset.UTC), auditLogService);
    }

    private void anyUidIsPendingProfile() throws Exception {
        when(userRepository.findByUid(any())).thenAnswer(inv -> {
            User u = new User(inv.getArgument(0), "a@b.com", null, "user");
            u.setStatusEnum(UserStatus.PENDING_PROFILE);
            return Optional.of(u);
        });
        when(userRepository.save(any(User.class))).thenAnswer(inv -> inv.getArgument(0));
    }

    /** The age gate's "today" is the application Clock's date, and that clock is UTC. */
    @Test
    void ageGateClockIsUtc() {
        assertEquals(ZoneOffset.UTC, new ClockConfig().systemClock().getZone());
    }

    /** Period.between: a Feb 29 birth is 13 on Mar 1 of a common year. */
    @Test
    void feb29BirthTurnsThirteenOnMarch1InACommonYear() throws Exception {
        anyUidIsPendingProfile();

        assertThrows(AgeIneligibleException.class, () -> serviceAt("2025-02-28T12:00:00Z")
                .completeProfile("uid-feb28", "Leap", LocalDate.of(2012, 2, 29), null, null));
        assertEquals(UserStatus.ACTIVE, serviceAt("2025-03-01T00:00:00Z")
                .completeProfile("uid-mar1", "Leap", LocalDate.of(2012, 2, 29), null, null).getStatusEnum());
    }

    @Test
    void completeProfileRejectsAlreadyCompleted() throws Exception {
        User existing = new User("uid-1", "a@b.com", "Alice", "user");
        existing.setStatusEnum(UserStatus.ACTIVE);
        existing.setProfileCompletedAt(Timestamp.now());
        when(userRepository.findByUid("uid-1")).thenReturn(Optional.of(existing));

        assertThrows(ProfileAlreadyCompletedException.class,
            () -> service.completeProfile("uid-1", "Alice", LocalDate.of(2000, 1, 1), "+31612345678", null));
    }

    @Test
    void completeProfileRejectsMissingUser() throws Exception {
        when(userRepository.findByUid("ghost")).thenReturn(Optional.empty());
        assertThrows(UserNotFoundException.class,
            () -> service.completeProfile("ghost", "x", LocalDate.of(2000, 1, 1), "+31612345678", null));
    }

    @Test
    void completeProfileRejectsBlankDisplayName() {
        // Validation fires before any repository call — no stub needed.
        assertThrows(ProfileValidationException.class,
            () -> service.completeProfile("uid-1", "   ", LocalDate.of(2000, 1, 1), "+31612345678", null));
    }

    @Test
    void completeProfileRejectsTooLongDisplayName() {
        // Validation fires before any repository call — no stub needed.
        String over40 = "a".repeat(41);
        assertThrows(ProfileValidationException.class,
            () -> service.completeProfile("uid-1", over40, LocalDate.of(2000, 1, 1), "+31612345678", null));
    }

    @Test
    void validateDisplayNameRejectsControlChars() {
        assertThrows(ProfileValidationException.class,
            () -> service.validateDisplayName("BadName"));
    }

    @Test
    void validateDisplayNameRejectsUrls() {
        assertThrows(ProfileValidationException.class,
            () -> service.validateDisplayName("Visit https://spam.com"));
    }

    @Test
    void validateDisplayNameAcceptsValidName() {
        // Should not throw — 40 chars exactly, no control chars, no URLs.
        assertDoesNotThrow(() -> service.validateDisplayName("a".repeat(40)));
    }

    @Test
    void completeProfileFailsClosedIfRevokeFails() throws Exception {
        User existing = new User("uid-1", "a@b.com", null, "user");
        existing.setStatusEnum(UserStatus.PENDING_PROFILE);
        when(userRepository.findByUid("uid-1")).thenReturn(Optional.of(existing));
        doThrow(new FirebaseAuthException(
                new FirebaseException(ErrorCode.UNKNOWN, "revoke-failed", null)))
            .when(firebaseAuth).revokeRefreshTokens("uid-1");

        assertThrows(AgeIneligibleAbortedException.class,
            () -> service.completeProfile("uid-1", "Tot", LocalDate.of(2020, 1, 1), "+31612345678", null));

        // Did NOT delete the doc — abort preserves recoverability.
        verify(userRepository, never()).deleteByUid(any());
    }

    /** Phone is optional (owner ruling 2026-09-27): missing or blank is stored as null. */
    @Test
    void completeProfileWithoutPhoneNumberStoresNull() throws Exception {
        for (String phone : new String[] {null, "", "   "}) {
            User existing = new User("uid-1", "a@b.com", null, "user");
            existing.setStatusEnum(UserStatus.PENDING_PROFILE);
            when(userRepository.findByUid("uid-1")).thenReturn(Optional.of(existing));
            when(userRepository.save(any(User.class))).thenAnswer(inv -> inv.getArgument(0));

            User result = service.completeProfile("uid-1", "Alice", LocalDate.of(2000, 1, 1), phone, null);

            assertNull(result.getPhoneNumber(), "phone <" + phone + "> was not stored as null");
            assertEquals(UserStatus.ACTIVE, result.getStatusEnum());
        }
    }

    /** A lost-response retry of a phone-less sign-up is the same intent: 200, not a 409 lock-out. */
    @Test
    void completeProfileRetryWithoutPhoneNumberIsIdempotent() throws Exception {
        User existing = completedAlice(null);
        when(userRepository.findByUid("uid-1")).thenReturn(Optional.of(existing));

        assertSame(existing, service.completeProfile("uid-1", "Alice", LocalDate.of(2000, 1, 1), null, null));
        assertSame(existing, service.completeProfile("uid-1", "Alice", LocalDate.of(2000, 1, 1), " ", null));
        verify(userRepository, never()).save(any(User.class));
    }

    /** The profile is locked once set: a retry that ADDS a phone is a different intent → 409. */
    @Test
    void completeProfileRetryAddingAPhoneNumberIsRejected() throws Exception {
        User existing = completedAlice(null);
        when(userRepository.findByUid("uid-1")).thenReturn(Optional.of(existing));

        assertThrows(ProfileAlreadyCompletedException.class,
            () -> service.completeProfile("uid-1", "Alice", LocalDate.of(2000, 1, 1), "+31612345678", null));
        verify(userRepository, never()).save(any(User.class));
    }

    /** …and so is a retry that DROPS the stored phone. */
    @Test
    void completeProfileRetryDroppingThePhoneNumberIsRejected() throws Exception {
        User existing = completedAlice("+31612345678");
        when(userRepository.findByUid("uid-1")).thenReturn(Optional.of(existing));

        assertThrows(ProfileAlreadyCompletedException.class,
            () -> service.completeProfile("uid-1", "Alice", LocalDate.of(2000, 1, 1), null, null));
        assertThrows(ProfileAlreadyCompletedException.class,
            () -> service.completeProfile("uid-1", "Alice", LocalDate.of(2000, 1, 1), " ", null));
        verify(userRepository, never()).save(any(User.class));
    }

    private static User completedAlice(String phone) {
        User u = new User("uid-1", "a@b.com", "Alice", "user");
        u.setStatusEnum(UserStatus.ACTIVE);
        u.setDateOfBirth(Timestamp.ofTimeSecondsAndNanos(
            LocalDate.of(2000, 1, 1).atStartOfDay(ZoneOffset.UTC).toEpochSecond(), 0));
        u.setPhoneNumber(phone);
        u.setProfileCompletedAt(Timestamp.now());
        return u;
    }

    @Test
    void completeProfileRejectsMalformedPhoneNumber() {
        // Validation fires before any repository call — no stub needed.
        // Missing leading + sign
        assertThrows(ProfileValidationException.class,
            () -> service.completeProfile("uid-1", "Alice", LocalDate.of(2000, 1, 1), "31612345678", null));
        // Too short (7 digits after +)
        assertThrows(ProfileValidationException.class,
            () -> service.completeProfile("uid-1", "Alice", LocalDate.of(2000, 1, 1), "+1234567", null));
        // Leading zero after + is invalid (E.164: first digit 1-9)
        assertThrows(ProfileValidationException.class,
            () -> service.completeProfile("uid-1", "Alice", LocalDate.of(2000, 1, 1), "+0123456789", null));
    }

    @Test
    void completeProfileAcceptsValidE164PhoneNumber() throws Exception {
        User existing = new User("uid-1", "a@b.com", null, "user");
        existing.setStatusEnum(UserStatus.PENDING_PROFILE);
        when(userRepository.findByUid("uid-1")).thenReturn(Optional.of(existing));
        when(userRepository.save(any(User.class))).thenAnswer(inv -> inv.getArgument(0));

        User result = service.completeProfile("uid-1", "Alice",
            LocalDate.of(2000, 1, 1), "+31612345678", null);

        assertEquals("+31612345678", result.getPhoneNumber());
        assertEquals(UserStatus.ACTIVE, result.getStatusEnum());
    }

    // ── First password at profile setup (no recent-login window) ───────────

    private User pendingUser() throws Exception {
        User existing = new User("uid-1", "a@b.com", null, "user");
        existing.setStatusEnum(UserStatus.PENDING_PROFILE);
        when(userRepository.findByUid("uid-1")).thenReturn(Optional.of(existing));
        return existing;
    }

    private void firebaseProviders(String... providerIds) throws Exception {
        UserRecord record = mock(UserRecord.class);
        UserInfo[] infos = new UserInfo[providerIds.length];
        for (int i = 0; i < providerIds.length; i++) {
            infos[i] = mock(UserInfo.class);
            when(infos[i].getProviderId()).thenReturn(providerIds[i]);
        }
        when(record.getProviderData()).thenReturn(infos);
        when(firebaseAuth.getUser("uid-1")).thenReturn(record);
    }

    /** UpdateRequest's getters are package-private; read the property map it sends. */
    @SuppressWarnings("unchecked")
    private static Object requested(UserRecord.UpdateRequest req, String key) {
        try {
            var f = UserRecord.UpdateRequest.class.getDeclaredField("properties");
            f.setAccessible(true);
            return ((java.util.Map<String, Object>) f.get(req)).get(key);
        } catch (ReflectiveOperationException e) {
            throw new AssertionError(e);
        }
    }

    @Test
    void completeProfileWithoutPasswordNeverTouchesFirebaseAuth() throws Exception {
        pendingUser();
        when(userRepository.save(any(User.class))).thenAnswer(inv -> inv.getArgument(0));

        service.completeProfile("uid-1", "Alice", LocalDate.of(2000, 1, 1), null, null);

        verifyNoInteractions(firebaseAuth);
    }

    @Test
    void completeProfileSetsFirstPasswordBeforeCommittingActive() throws Exception {
        pendingUser();
        firebaseProviders("google.com");
        when(userRepository.save(any(User.class))).thenAnswer(inv -> inv.getArgument(0));

        User result = service.completeProfile("uid-1", "Alice", LocalDate.of(2000, 1, 1), null, "s3cret-pass");

        assertEquals(UserStatus.ACTIVE, result.getStatusEnum());
        var order = inOrder(firebaseAuth, userRepository);
        order.verify(firebaseAuth).updateUser(argThat((UserRecord.UpdateRequest r) ->
                "uid-1".equals(requested(r, "localId")) && "s3cret-pass".equals(requested(r, "password"))));
        order.verify(userRepository).save(any(User.class));
    }

    @Test
    void completeProfileCommitsNothingWhenFirebaseRefusesThePassword() throws Exception {
        User existing = pendingUser();
        firebaseProviders("google.com");
        when(firebaseAuth.updateUser(any(UserRecord.UpdateRequest.class))).thenThrow(
                new FirebaseAuthException(new FirebaseException(ErrorCode.UNAVAILABLE, "down", null)));

        assertThrows(FirebaseAuthException.class,
            () -> service.completeProfile("uid-1", "Alice", LocalDate.of(2000, 1, 1), null, "s3cret-pass"));

        verify(userRepository, never()).save(any(User.class));
        assertEquals(UserStatus.PENDING_PROFILE, existing.getStatusEnum());
        assertNull(existing.getProfileCompletedAt());
    }

    /** Password set, then the save fails: the doc stays pending, and the re-signed-in retry
     *  (now with a password provider) skips the Firebase step — see the never-overwrite test. */
    @Test
    void saveFailureAfterThePasswordLeavesTheProfilePending() throws Exception {
        pendingUser();
        firebaseProviders("google.com");
        when(userRepository.save(any(User.class))).thenThrow(new java.util.concurrent.ExecutionException("down", null));

        // The save error reaches the caller (500); nothing in Firestore said ACTIVE.
        assertThrows(java.util.concurrent.ExecutionException.class,
            () -> service.completeProfile("uid-1", "Alice", LocalDate.of(2000, 1, 1), null, "s3cret-pass"));

        var order = inOrder(firebaseAuth, userRepository);
        order.verify(firebaseAuth).updateUser(any(UserRecord.UpdateRequest.class));
        order.verify(userRepository).save(any(User.class));
    }

    /** No real client sends a password for an Apple account; only a stolen token would. */
    @Test
    void appleAccountCompletesWithoutGettingAPassword() throws Exception {
        pendingUser();
        firebaseProviders("apple.com");
        when(userRepository.save(any(User.class))).thenAnswer(inv -> inv.getArgument(0));

        User result = service.completeProfile("uid-1", "Alice", LocalDate.of(2000, 1, 1), null, "s3cret-pass");

        assertEquals(UserStatus.ACTIVE, result.getStatusEnum());
        verify(userRepository).save(any(User.class));
        verify(firebaseAuth, never()).updateUser(any());
        verifyNoInteractions(auditLogService);
    }

    @Test
    void completeProfileNeverOverwritesAnExistingPassword() throws Exception {
        pendingUser();
        firebaseProviders("google.com", "password");
        when(userRepository.save(any(User.class))).thenAnswer(inv -> inv.getArgument(0));

        User result = service.completeProfile("uid-1", "Alice", LocalDate.of(2000, 1, 1), null, "s3cret-pass");

        assertEquals(UserStatus.ACTIVE, result.getStatusEnum());
        verify(firebaseAuth, never()).updateUser(any());
        verifyNoInteractions(auditLogService);
    }

    /** The security boundary: only an unfinished sign-up can get a first password here. */
    @Test
    void completedProfileNeverGetsAPassword() throws Exception {
        User existing = completedAlice(null);
        when(userRepository.findByUid("uid-1")).thenReturn(Optional.of(existing));

        assertThrows(ProfileAlreadyCompletedException.class,
            () -> service.completeProfile("uid-1", "Bob", LocalDate.of(2000, 1, 1), null, "s3cret-pass"));
        // The idempotent retry (same payload) answers 200 and must not set one either.
        assertSame(existing, service.completeProfile("uid-1", "Alice", LocalDate.of(2000, 1, 1), null, "s3cret-pass"));

        verifyNoInteractions(firebaseAuth);
        verify(userRepository, never()).save(any(User.class));
    }

    /** An ACTIVE account without profileCompletedAt (legacy / admin-made) finished sign-up too. */
    @Test
    void activeAccountWithoutCompletedAtNeverGetsAPassword() throws Exception {
        User existing = new User("uid-1", "a@b.com", null, "user");
        existing.setStatusEnum(UserStatus.ACTIVE);
        when(userRepository.findByUid("uid-1")).thenReturn(Optional.of(existing));

        assertThrows(ProfileAlreadyCompletedException.class,
            () -> service.completeProfile("uid-1", "Alice", LocalDate.of(2000, 1, 1), null, "s3cret-pass"));

        verifyNoInteractions(firebaseAuth);
        verify(userRepository, never()).save(any(User.class));
    }

    /** Lazy-create re-mints PENDING_PROFILE rows with the token's role: staff never get a password
     *  here, but still finish the profile (the form always sends one for a Google-only account). */
    @Test
    void staffPendingProfileCompletesWithoutGettingAPassword() throws Exception {
        when(userRepository.save(any(User.class))).thenAnswer(inv -> inv.getArgument(0));
        for (String role : new String[] {"admin", "moderator"}) {
            User existing = new User("uid-1", "a@b.com", null, role);
            existing.setStatusEnum(UserStatus.PENDING_PROFILE);
            when(userRepository.findByUid("uid-1")).thenReturn(Optional.of(existing));

            User result = service.completeProfile("uid-1", "Alice", LocalDate.of(2000, 1, 1), null, "s3cret-pass");

            assertEquals(UserStatus.ACTIVE, result.getStatusEnum());
        }
        verifyNoInteractions(firebaseAuth, auditLogService);
        verify(userRepository, times(2)).save(any(User.class));
    }

    /** A first password set this way leaves an audit row naming the uid, never the password. */
    @Test
    void firstPasswordSetIsAudited() throws Exception {
        pendingUser();
        firebaseProviders("google.com");
        when(userRepository.save(any(User.class))).thenAnswer(inv -> inv.getArgument(0));

        service.completeProfile("uid-1", "Alice", LocalDate.of(2000, 1, 1), null, "s3cret-pass");

        verify(auditLogService).logSystem(eq("USER_FIRST_PASSWORD_SET"), eq("user"), eq("uid-1"),
                argThat((String d) -> !d.contains("s3cret-pass")));
    }

    @Test
    void underAgeNeverGetsAPassword() throws Exception {
        pendingUser();
        when(userRepository.save(any(User.class))).thenAnswer(inv -> inv.getArgument(0));

        assertThrows(AgeIneligibleException.class,
            () -> service.completeProfile("uid-1", "Tot", LocalDate.of(2020, 1, 1), null, "s3cret-pass"));

        verify(firebaseAuth, never()).getUser(any());
        verify(firebaseAuth).updateUser(argThat((UserRecord.UpdateRequest r) -> requested(r, "password") == null));
    }
}
