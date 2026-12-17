# Changelog

All notable changes to FitrahTube. Releases are tagged `vX.Y.Z`; 1.0.0 is the first
stable release.

## [Unreleased]

- Android 1.0.15 and iOS 1.0.14 ship the three entries below.
- Mini player follow-ups (Android, iOS): drag the mini window to any corner (it settles in the one you throw it toward; thrown off a side it closes; a tap still opens it). Leaving the app over a playing video keeps it playing in the system's floating window, from the mini window too, while Background play is on (Android 12+ on the Home gesture, older Android on leaving; iOS as before, now also from the mini window). Closing the floating window stops the video, as on YouTube (Android, phone and tablet, tested); on a tablet the floating video plays on from where it was instead of restarting (Android rebuilds the screen for the window), and after a close it stays stopped until the app is opened again, when it plays on (a tablet cannot tell that from expanding the window). A screen the app opens itself, such as a share sheet or Google's consent, never floats the video (Android 8 to 11, the only ones where it could; checked on Android 11 and 16). Android 12+ devices without the floating window (some Go phones, TV boxes) are left alone. Saved videos minimize and play on like any other (both apps, now tested).
- Player (iOS): the ⌄ sits in the video's top corner, left in English and right in Arabic, where the system's fullscreen button was; the player's own fullscreen button beside the controls stands in for it (an iPhone turns sideways for a landscape video and back upright on exit or when the player goes, not while held sideways).
- Android: a tablet turned to landscape no longer goes fullscreen, and a turn keeps the fullscreen its button put on; TV remote Back from a channel or playlist opened from the Channels or Playlists tab returns to that row; Import from YouTube no longer asks for consent twice after Android closed the app in the background; with System default language, a changed phone language shows at the next start without a flash; another app can no longer open screens past the sign-in, age and update checks through navigation extras.

- Mini player (Android): drag a playing video down (or press Back) and it shrinks into a small window in the bottom corner (bottom-left in Arabic) that keeps playing while you browse; tap it to bring it back, ✕ or a swipe closes it, and Up next carries on. Opening another video replaces it; Shorts close it. Lists leave room at their end so the last item scrolls clear of it. Links from other apps open inside the running app instead of a second copy; the screen stays on only while a video plays (or buffers); signing out leaves no player notification. TV is unchanged. Android 1.0.14.

- Unavailable-content message (Android, iOS): says the content may have been removed "by the source" (ar: المصدر, nl: de bron) instead of naming the video platform.
- Google sign-up password, no time limit (backend, Android, iOS): the password typed on the sign-up form is now sent with the profile and set by the server, so it works however long the form takes and never asks to re-confirm Google. The app signs in again with that password right after (setting it ends the old session). Staff and Apple accounts never get a password this way; an existing password is never overwritten. Backend live 2026-12-14; Android 1.0.13, iOS 1.0.12 build 16.

- Google sign-up password (Android, iOS): a new Google account could not set its password when the sign-up form took more than about 5 minutes (every password got "try a different one"; Firebase allows a password change only shortly after sign-in). The app now re-confirms the same Google account and sets the password; it never switches accounts. The message now says "Please try again".
- TV remote (Android): Down/Up step between Shorts and Left/Right reach the Short's buttons and the side menu; Back after the app was closed in the background still returns to the video you picked (same video even if the list changed); the first Up over a "not available" or reconnecting player reaches Fullscreen.
- Shorts Save (iOS): the Shorts screen has a Save button, with the same rules as the regular player.

- Android 1.0.12 and iOS 1.0.12 (build 15) ship the changes above from Google sign-up password down to Shorts Save; iOS 1.0.12 also carries the iOS changes listed for it below.

- TV remote (Android): channel, playlist and player screens work with a D-pad. Opening one puts focus on Subscribe, Play all or the video instead of the side menu; moving down into the list or Up next slides the header away and moving back up brings it back; auto-hiding player controls no longer drop focus onto the side menu; picking an Up next video shows it.
- TV remote (Android) player: Up from the play controls goes straight to Fullscreen (and Down comes back), the focused top-bar button gets a visible highlight, the controls stay up while you move through them, and Back leaves fullscreen before closing the player.
- Shorts (Android): leaving Shorts no longer keeps the app locked to portrait; on a TV, which can't turn, Shorts no longer shrink the whole app into a narrow column.
- TV remote (Android) follow-ups: the selected Subscribe button shows a clear ring; Down from Subscribe goes to the selected tab; Back from a video puts the selection on the video you picked (channel Videos, Live, Playlists and Shorts tabs, playlists); when a video fails, Retry gets the selection and the hidden controls behind the error can't. A playlist whose next page failed no longer comes back empty after Back.
- Me Shorts (Android, iOS): a Short opened from Me plays in the Shorts player, as from a channel's Shorts tab, with Back and its channel's name and picture (only for a channel you follow; tapping it opens the channel). Swipe up goes to the next Short on Me, whichever channel it is from. iOS now shows Me's Shorts in their own row per week, as Android does (they opened as ordinary videos).
- Channel tabs (Android, iOS): a tab whose videos fit on the screen keeps loading by itself to the channel's first upload, instead of stopping after one or two pages behind a "Load more" button. Pull to refresh re-reads the channel, so new uploads and a new Live tab show. Android: a Videos tab whose first page is empty no longer stops at the latest ~100 uploads, and Retry after a failed first load loads the tab again. iOS: the About tab shows the channel's description; a list cut off by YouTube's bot check shows Retry instead of ending early.
- Theme (Android): with Light chosen, the app no longer turns dark on a phone in dark mode after a video with dubbed audio is opened.
- Unavailable live recordings (backend): a live stream whose recording YouTube no longer has (it says "This live stream recording is not available") is archived by validation instead of staying in search, where it could not be opened.
- Shorts everywhere (Android, iOS): a Short opens in the Shorts player wherever it is tapped (search, Home, lists, Favorites, a playlist row, a channel's videos, Me, Downloads, Up next, a link); other videos open in the regular player as before. A saved Short plays its file in the Shorts player offline too. Its channel is named only when approved. Play all and shuffle stay in the regular player.
- Excluded videos (iOS): a channel list no longer ends after 20 pages in a row of hidden videos; it pages on to the next video it may show, as on Android.
- Saved Shorts (Android): a downloaded Short plays its file in the Shorts player online too, after the same checks as the regular player (an excluded or removed video stays hidden); Download answers "Downloaded" and the quality item is hidden for it. Videos saved before this release are checked in the background, so they open in the Shorts player offline too (iOS does the same at launch).
- Unavailable live recordings (backend): archived only when YouTube reports them as unplayable; the same words under another status are retried.
- Offline video saves (iOS): saving a video failed for every video ("no stream"); a save now downloads the video and its sound separately and joins them on the phone into one file that plays offline with picture and sound. A save interrupted in the background or by a full phone keeps what it downloaded and finishes later, offline too.
- Offline banner (iOS): the "offline" banner no longer covers the Back and More buttons of pushed screens (Shorts, the player), on iPhone and iPad, in English and Arabic.
- Playback solver (backend): YouTube's player from 2026-12-06 broke the challenge solver, so the iOS HD upgrade quietly fell back for a week; the solver now runs yt-dlp EJS 0.9.0 and builds current players again.

- iOS 1.0.12 ships the iOS changes above from Me Shorts down to Offline banner.

- Android 1.0.11 (Google Play and APK) ships the Android changes above, including 1.0.10's TV remote work for Play users.

- Android 1.0.10 (downloadable APK only) ships the TV remote and Shorts changes above. Google Play and the App Store get them with their next release.

- Android 1.0.9 and iOS 1.0.11 ship the app changes listed below, from Kids videos down to Me.
- Kids videos (Android, iOS): videos made for kids play again (they showed "not available"); the apps fall back to a second YouTube client when the first refuses them.
- Player channel (Android, iOS): the player names a video's channel only when that channel is approved on FitrahTube, and tapping the name opens the channel; otherwise no channel is mentioned (name line, Up next, lock screen, Cast). A video opened without a channel name takes the real one, so Favorite shows for it too. iOS no longer shows a category as the channel.
- Shorts playlists (iOS): playlists made only of Shorts (many of Noor's) open with their videos instead of an empty screen.
- Me (iOS): tapping a saved playlist's chip opens the playlist, as on Android.
- NewPipeExtractor 0.27.1 (backend, Android).

- Android 1.0.8 and iOS 1.0.10 ship the app changes listed below, from Channel Up next down to iPad.
- Search (backend): whole-word matches rank first, so خفين finds المسح على الخفين before خفي (ال, بال, لل… prefixes ignored; Arabic word endings kept; English singular and plural count as one word; the forms of الله are one word, never له). Titles with the query as a phrase rank higher. With no whole-word match, the apps show their "closest results" note.
- Channel Up next (Android, iOS): a video opened from a channel lists that channel's later videos (newest first) under Up next, loads more on scroll and plays on. Tapping a row continues from that row.
- Channel Shorts (Android, iOS): a Short opened from a channel's Shorts tab swipes up to that channel's next older Short and down to the previous one. Android no longer skips Shorts past the 10th of each page. iOS reports the Short on screen and keeps 3 extraction slots for Retry.
- Android players: the 3-skip limit for unplayable videos now holds, and the video you tapped shows its error instead of being skipped.
- Shorts (Android, iOS): on iOS the Short slides with your finger to the next or previous one, as on YouTube, and the scrubber lands where you let go; a remote Next/Previous during the slide wins. On Android a Short keeps its picture when its title fills in, and liking a Short no longer hides its audio-language and subtitle buttons.
- Favorites (Android, iOS): a favorite is added only once its title and channel are known (tapping before then says it is still preparing), so it always syncs; removing one always works.
- Up next (Android, iOS): when loading more videos fails, a Retry button shows at the bottom of Up next (also after the last loaded video); scrolling still retries on its own.
- iPad: swiping in from the screen edge goes Back on every screen (left edge in English, right edge in Arabic); the side tab bar no longer covers the Cast controls or banners.

- Android 1.0.7 playback: some videos stopped after about 50 s; the app now uses streams that keep playing, and recovers to a compatible stream if one fails mid-play.
- Android 1.0.7: a minimum-version check. The server-side floor sends Play users to the store and sideload users to the in-app updater, and it fails open when the config can't be read.
- Search (backend, Android 1.0.7, iOS 1.0.9): one search bar, Home's, everywhere; results include videos inside approved channels and playlists (excluded ones never); unknown lengths show blank, not 0:00.
- Tabs (backend): the Channels, Playlists and Videos tabs follow the dashboard Content Sorting order (categories top to bottom, then item order, then uncategorized A–Z); changes show immediately.
- iOS 1.0.9: playback continues on the lock screen with play/pause, seek and next; audio-only plays; playlists skip unavailable items.
- Admin dashboard: counts are exact and match on every page; the Content Library lists everything with load more; phone imports show in the Pending Approvals queue with the importer's name; in Content Sorting's add-content picker, clicking a channel or playlist opens its detail window.
- Android 1.0.7: the About screen shows the app logo.
- Exclusions (backend, Android 1.0.6, iOS 1.0.8): videos and playlists an admin excludes from a channel or playlist no longer show in that channel's or playlist's lists, the Me feed or Shorts, also for personal channels and playlists (only the person they belong to can see those). On Android a channel-excluded video also stops playing from Favorites, Search, deep links and saved copies opened online (offline, saved copies still play). A rejected or archived channel blocks its videos unless the video itself was approved; an unreachable server never blocks playback.
- Lists (Android 1.0.6, iOS 1.0.8): coming back after more than 5 minutes refreshes the first page in place, so you keep your place in the list and see new items and exclusions without a manual refresh.
- iOS (1.0.8): after a quality change, a scrub that has not landed yet is kept, so playback resumes at the scrubbed position instead of the old one or 0:00.
- Admin dashboard: a failed later page keeps the rows already loaded and offers a retry of that page; YouTube and server reads time out after 30 s with a message in English, Arabic or Dutch; Content Search "load more" errors show with a retry.
- Android Suggest: "load more" on YouTube search results returns the next page (it returned an empty last page before).
- Backend: the playback helper is sandboxed further (no shared message queues, no writes to its own memory, at most 4 n / 64 s challenges per request); unused admin endpoints check-existing and registry toggle removed.
- iOS (1.0.8): the quality menu is there from the moment a video starts, picking a higher quality takes effect, and videos start faster.
- iOS (1.0.7): the quality menu lists the video's real resolutions (240p to 1080p) instead of a fixed list, and a lower pick takes effect immediately at the same position, also when picking several times in a row.
- iOS (1.0.5): some playlists that opened empty (e.g. "White Noise for Babies") list their videos again.
- Live channels (backend, Android 1.0.5, iOS 1.0.6): the "Channels Live" category scales to hundreds of channels. The apps find each channel's current stream on the phone, and the server only checks it against the catalog. The server checks each channel at most once a day while it is live, and an off-air channel every 4 hours at most, within a fixed daily budget of 864 requests; with a few hundred off-air channels that budget stretches each one's check to about once a day, so a channel that goes live can take that long to appear (before, about 4 channels hit the source's rate limit).
- Live removal (Android 1.0.5, iOS 1.0.6): a channel or stream that an admin removes, or a stream link taken out of the live category, stops within about a minute on every phone that is playing it, and on the TV it is cast to, even after the player screen is closed. A busy or unreachable server never stops playback.
- Admin: a stream link that has ended is hidden from the live category and flagged "Ended" in the sorting view for manual removal.

## [1.0.4] - 2026-11-01

- iOS + backend: the code to switch standard-quality videos to HD shipped switched off (server setting); it stays off until its server helper passes review. Playback is unchanged.
- Live channels: the "Channels Live" category shows each channel's current live stream (a channel with several shows all of them), hides a channel while it is off air, and drops a link to a specific stream once that stream ends; ended streams also leave search and the video lists. Only admins can add to it: channels, or streams that are live right now. Installed apps get this with no update.
- Admin: categories have a type (Standard or Live channels); the live category's sorting view shows each channel's live state and a warning when the live check looks wrong; refusals at every add, approve and import say why, in English, Arabic and Dutch.
- Android: a live channel keeps playing past the stream link's ~6-hour expiry with no visible refresh (before, it rebuffered every 50 minutes); when a live stream ends or restarts under a new link, the player finds the channel's current stream instead of moving to the next video.
- iOS: a live channel keeps playing past the stream link's ~6-hour expiry, with one brief rebuffer about every 6 hours instead of stopping; when a live stream ends or restarts under a new link, the player finds the channel's current stream, and an ended broadcast is never played as a recording in its place.
- Search (server; no app update needed): can also find videos inside approved channels and playlists, not only the channels and playlists themselves. Results are ordinary videos, with longer videos before Shorts, and they are switched on step by step after measurement.
- Share links: a link preview never shows a title, text or image that the sharer supplied. Anything outside the catalog shows a plain FitrahTube card.
- Video titles (both apps): the player, channel pages and playlists show each video's original title instead of an English machine translation.
- Playlists (both apps): a playlist always shows a picture; the server also repairs playlist pictures whose source image is gone.
- iOS: a video opened from a playlist lists the rest of that playlist in Up Next.

## [1.0.3] - 2026-10-16

- Search (both apps): forgives typos, shows the closest or related results when nothing matches, and updates smoothly while you type; on iOS, VoiceOver announces the result count.
- iOS: captions are off by default and turn on only when you pick a language; Off is always in the captions menu, as on Android; iPad fullscreen keeps auto-generated captions (to turn them off there, leave fullscreen and choose Off).
- iOS: no embedded YouTube player anywhere, and description links never open YouTube (both apps follow one shared link rule).
- iOS: the player's action row is evenly spaced.
- Offline (both apps): a signed-in user opens the app and plays downloads with no connection; when the server cannot be reached the app opens on the saved account within about 3 seconds and checks again in the background; a signed-out user sees the sign-in screen with "No internet connection".
- Android: downloads play inside FitrahTube's own player, even offline (before, Android 11+ showed "No video player found"); audio-only and HD downloads finish much faster instead of stalling (they now download in 10 MB ranges, as on iOS); a failed sync while offline no longer crashes the app; reopening after Android closed the app in the background keeps the signed-in account; cancelled downloads remove their partial files.
- iOS: saves finish and open again (a file-path bug since 1.0.0 kept every save from completing); a launch before the phone's first unlock keeps the account and the saved library; favourites made from a saved lecture keep its channel and length.
- iOS: when a video's first stream is refused by the server, playback continues on the standard-quality stream instead of showing an error or a countdown, and that video stays on it for the rest of the session.
- iOS: members-only, private, region-blocked and removed videos say "not available" with no Retry; every other failure keeps the retryable "There was a problem loading this video" message.
- iOS: a temporary block from the video source no longer stops all playback for 1–24 hours; the app renews its session and retries at once, and repeated blocks wait at most 5 minutes.
- iOS: after an automatic recovery the video resumes where it stopped, and keeps playing unless you had paused it; a stream that stops delivering data recovers within about 8 seconds instead of waiting for the system timeout.

## [1.0.2] - 2026-10-13

- Sign-up: an email/password account whose app still held the pre-verification sign-in token could not save its profile ("Couldn't save your profile"); the server now checks the account's current verification state, and Android refreshes the token right after verification (iOS already did).
- Android: profile save errors appear above Continue instead of on the date-of-birth field; a display name the server refuses is shown on the name field; the minimum-age check uses the earlier of the device date and the UTC date, as the server and iOS do; reopening the app before verifying an email/password account returns to email verification instead of the profile step.
- iOS: a refused profile save always shows an error, with Sign out beneath it, instead of silently returning to the form; a refused display name is shown on the name field.
- Sign-in, create account, email verification and the sign-up profile step are vertically centred when they fit (both apps); on iOS they use a 480 pt column on iPad and wider side margins on iPhone.
- iOS: long channel names on Home wrap to two lines inside a fixed-width tile (2/4/6 per screen, as on Android) instead of one wide line.
- iOS: a channel's Live tab shows the current and past livestreams for channels (e.g. Zad) whose first results page arrives empty; up to 5 empty pages are followed, as on Android.
- iOS: the audio-language (globe) button appears on dubbed videos and Shorts; playback starts in the original language, listed first as "Original"; audio-only mode and audio-only downloads use the original track instead of the first dub.
- iOS: Import from YouTube is offered to every signed-in account, as on Android; accounts not signed in with Google pick a Google account, and a Google session is reused only for the account's own Google identity.
- iOS: larger logo in the app icon; splash logo 1.5× larger (kept on screen in iPhone landscape).

## [1.0.1] - 2026-09-28

- Sign-up form: a field's error waits until you leave it; the line above Continue always names what is missing; "Confirm your password" while the confirmation is empty or a correct prefix, "Passwords don't match" otherwise.
- iOS: account deletion retries Apple re-authentication after a one-off failure and gives way to password/Google after two in a row or a different Apple ID.
- Android: a late profile response for a previous account can no longer overwrite the signed-in account.
- Server: an empty phone in `PUT /api/account/profile` removes it (not used by the apps); the privacy policy says the phone can be removed at any time by contacting us.

## [1.0.0] - 2026-09-27

First stable release, published on Google Play (`com.albunyaan.tube.play`) and the App Store.

- Accounts: password-reset and email-change emails are now sent by the server, so they arrive reliably.
- Sign-up: the phone number is optional, and the form always says what is blocking Continue (on both platforms). iOS also accepts international numbers written with `00` (e.g. `0031…`).
- iOS: Sign in with Apple fills in your name and never asks for a password; the Apple and Google buttons follow each company's branding rules; the sign-in screen links to the privacy policy and terms; the developer sheet exists in debug builds only; deleting an account that uses Sign in with Apple also revokes it (falling back to password or Google when Apple is unavailable); the Arabic home-screen name is فطرة تيوب; the Update button opens the App Store listing.
- Android: removed the Recently Watched and History rows from Library, which only showed "coming soon"; the sign-up profile screen is translated into Arabic and Dutch.
- Server: new public support page at `/support`; the privacy policy covers the optional phone, the name shared by Sign in with Apple, and which emails are sent through Microsoft 365.

- Android: fixed crashes on Android 14 and older when search history filled up or when going back to a previous video, and on Android 8.x at launch. Kotlin's `removeLast()` on a `MutableList` compiled to the Java 21 `List#removeLast` (API 35) and the splash used `View#requireViewById` (API 28); replaced with `removeAt(lastIndex)` / `ViewCompat.requireViewById`, removed the lint-baseline entries that hid these `NewApi` errors, and added a unit test that fails on any `removeFirst/removeLast/getFirst/getLast()` call on a non-Deque in app sources.
- Android: videos opened right after a cold start no longer stay black. Concurrent playback-token requests for the same video overwrote each other (only one resolved; the rest waited out a 10 s timeout), and the player's own resolve timeout was treated as a cancellation, so it neither retried nor showed an error. Requests are now keyed per call and a timed-out attempt retries, then shows Retry.
- Android: Google Play build (`play` flavor, `com.albunyaan.tube.play`) prepared for store submission.
- iOS: catalog UI — splash, onboarding, shell (bottom tabs on iPhone, Android-style navigation rail on iPad), Home, Channels/Playlists/Videos, Search, Categories, Featured, Favorites, Settings, About; en/ar/nl with RTL and Dynamic Type support (Phase 1 of the iOS app).
- iOS: project scaffold (XcodeGen, iPhone + iPad), generated FitrahAPI client, DI container, design tokens (Phase 0 of the iOS app).

## [1.0.0-beta.45] - 2026-08-22

### Android

- **View and subscriber counts are now abbreviated everywhere outside the player.** Counts over
  a thousand show compactly — "1.2K", "12.7M", "3.4B" in English, and each locale's own common
  form in Arabic ("١٫٢ ألف", "٣٫٤ مليون", "١٫٢ مليار") and Dutch ("3,4 mln") — instead of the
  full "12,700,000 subscribers". Applied to channel cards, the channel header and About tab,
  search results, video / playlist / live rows, and the featured row. The player keeps its own
  formatting. Backed by a locale-aware `CountFormat` helper (platform `CompactDecimalFormat`)
  with unit tests.
- **In-app updates that downloaded but never installed now install on their own (Android 12+).**
  The updater already downloaded the APK correctly; the install was being stopped at the system
  installer / Google Play Protect step — reproduced on a real Honor (Android 9), where the same
  APK installs fine via `adb`, confirming the APK, signature, and download were never the
  problem. On Android 12 and newer the updater now requests a silent self-update
  (`PackageInstaller.setRequireUserAction` + `UPDATE_PACKAGES_WITHOUT_USER_ACTION`), which the
  platform grants for an app updating itself — so from the next update onward it installs
  without the system confirmation prompt (Play Protect still verifies in the background). This
  first update still shows the prompt because the running (older) code lacks the flag. On
  Android 11 and older the confirmation is an OS limitation and always appears; the download
  step now shows "Preparing to install…" so the bar no longer looks frozen at 100% while the
  installer opens, and a successful update now confirms with a toast instead of silently
  vanishing.

## [1.0.0-beta.44] - 2026-08-20

### Android

- **Opening a video while holding the phone sideways left the navigation bar on top of it.**
  The player only ever decided to go fullscreen when the screen *rotated*, so entering it when
  the phone was already in landscape left the bottom navigation and status bar covering the
  video. It now works out the right state when the player opens, not just when you turn the
  phone. Phones only — tablets keep their navigation rail and full layout.
- **Leaving fullscreen snapped straight back into it.** Exiting forced the screen to portrait,
  and that forced turn cleared the very flag meant to remember you had left — so a phone resting
  in landscape rotated back and re-entered fullscreen immediately. On such a phone the exit
  button did nothing you could see. Reproduced on a real device and fixed; the dismissal now
  survives the forced turn and is cleared once, so a later deliberate rotation still gives you
  fullscreen.

## [1.0.0-beta.43] - 2026-08-19

### Android

- **Updates downloaded but never installed.** On Android 15 and 16 the APK downloaded, the
  installer session committed, and then nothing happened at all. Android blocks the system
  from opening our install-status screen through the handle we give the package installer
  unless we explicitly opt in — so the install confirmation never appeared and the update
  silently did nothing. Reproduced on an Android 16 emulator and verified fixed end to end.
  This is a third, separate cause from the two update failures fixed earlier: it is a launch
  policy that arrived with the newer background-activity rules, not a certificate check or a
  timing problem.

## [1.0.0-beta.41] - 2026-08-19

### Admin dashboard

- **"Mark as Pending" was rejecting content.** The Content Library button that says it returns an
  item to the review queue called the reject endpoint, because no endpoint existed for marking
  something pending — so the item was recorded as rejected instead. Harmless-looking until
  rejecting began clearing content from people's phones, at which point that button would have
  taken it off every device holding it. It now marks the item pending, removes it from the public
  listings while it is under review, and fans nothing out.

## [1.0.0-beta.40] - 2026-08-19 (superseded by beta.41)

### Admin dashboard

- **Approving an item threw you back to the top of the queue.** Every approve and
  reject refetched the queue from the first cursor and discarded every page you had
  loaded, so acting on the 100th item meant scrolling to it again — and cost a full
  reload per decision. Actioned items are now removed from the list in place; the
  scroll position never moves and each decision is one request fewer.
- **Items can be reviewed in batches.** Checkboxes on every card and a sticky bar to
  approve or reject the whole selection, at most four at a time so a large batch does
  not open a socket per item. The batch runs through the same per-item endpoints as a
  single decision, which is what keeps the importers' Me lists, the audit log, the
  category sort order and the pending-status check all correct.
- **A rejection reason is now optional, and can be written once for a whole batch.**
  A blank reason is recorded as absent rather than turned into "OTHER", which used to
  put a reason in front of the submitter that no admin had written.
- **A category is no longer required to approve.** An item approved with no category
  goes live uncategorised: reachable through the channel, playlist and video listings
  and through search, but filed under no category until one is assigned.
- **User imports are now reviewed on their own tab, per person.** Submissions arrive on
  two paths — a moderator adding content in the dashboard, and someone importing in bulk
  from their phone — and every row records which. The queue now shows moderator
  submissions only; imports move to a by-user tab that lists each submitter with a count,
  and opening one shows just their imports. Submissions from before we recorded a source
  stay in the queue, which is the view that hides nothing. The split is applied
  server-side: filtering a fetched page in the browser let the queue hand back a page with
  nothing on it while more waited behind it, and left the pending badge counting rows the
  queue no longer showed. That badge now counts what its tab actually lists.
- **"Submitted by" showed a Firebase user id.** The backend had already resolved the
  submitter's name and email; the dashboard was dropping both and printing the raw id.
- **"Approved" hid whether an item is public.** The Content Library showed the same
  "Approved" for an item in the public catalogue and one granted only to the person
  who imported it. Personal grants now read "Approved for <name>".
- **Opening the category content picker made sixteen requests.** It assembled its
  options by paging the content endpoint in a loop that could not finish: the server's
  page count describes its current fetch window, which grows by one page per content
  type each round, so the target outran the loop until it hit its own safety cap.
  Offset paging also re-read every earlier row on every request, and each record
  carried a description and category list the picker never drew. It is now one request
  carrying the five fields the picker renders — and it has a spinner, so a slow load
  no longer looks like a frozen one.

### Android

- **Content approved in the dashboard stayed "pending" in the app.** The device only
  learned about an approval from the account sync pull, and the only thing that ran it
  was the app returning to the foreground. Pull-to-refresh on the Me screen refetched
  YouTube feeds and nothing else, so the one gesture a user would try could not fetch
  the decision. The refresh worker — which every refresh path goes through — now pulls
  account state first. A failed pull is logged and skipped rather than costing the
  feed refresh.
- **Approving from the Content Library never reached the app at all.** Only the
  Pending Approvals path told the importers' devices about a decision; the Content
  Library wrote the status straight to Firestore, leaving every importer's row stuck
  on "awaiting" with nothing that could ever correct it. Both bulk paths now fan the
  decision out. See "known limitation" below for the reject direction.
- **A long list of pending imports buried the Me feed.** Imported items awaiting
  review sat between the channel chips and the user's own content, so anyone who had
  imported a few hundred videos scrolled past all of them to reach their feed. Content
  and Pending are now separate tabs, each keeping its own scroll position. The Pending
  tab appears only while something is actually waiting.

- **Rejected content now leaves people's phones.** Rejecting only removed content from
  users who were still waiting for a decision. Anyone whose copy had already been approved
  kept it — the admin pulled the content and their app went on offering it. Rejecting now
  clears every copy, whatever state it had reached, including from people who had subscribed
  or saved the content themselves rather than importing it. That matches what the sync layer
  already did on its own write path: rejected content is not supposed to be in anyone's list. Approving stays narrow on purpose: it
  only graduates people who were waiting, because the personal-approval path derives who
  it was granted to from exactly the rows it touches.

- **Deleting content left it on people's phones.** Removing an entry from the library
  deleted the registry record and told nobody: anyone who had subscribed to it, saved it
  or imported it kept a working copy, because the sync hands back the row's stored state
  and the archive check only covers entries that were archived, not ones that are simply
  gone. Deleting now clears the content from every device holding it — the reach archiving
  already had.

### Known limitations

- The by-user roll-up scans a bounded number of pending documents per content type and
  logs when it hits that bound. A queue deeper than the bound under-reports the oldest
  submitters.


## [1.0.0-beta.39] - 2026-08-19

### Admin dashboard

- **Content Library stopped at 200 items per type.** The browse fetch never asked
  Firestore for more than 200 documents per type no matter how deep you paged, and
  the item count was derived from that already-capped list — so the screen reported
  the ceiling as the size of the library, and everything past the 200th item was
  unreachable. Filtering to channels and scrolling to the bottom showed "200" and
  stopped, whatever the real number was. The browse ceiling is now 2000. Search
  keeps its own separate 200 bound: its queries ignore the requested page, so
  letting it follow the browse ceiling would have multiplied the cost of every
  keystroke by the same factor.
- **The header now shows how much is actually in the registry.** Per-type counts for
  channels, playlists and videos, counted server-side and therefore exact even when
  a listing is truncated, labelled "In the registry, all statuses" so a status
  filter doesn't make the number look wrong. Videos counts individually-added videos
  only — approving a channel or a playlist doesn't create video entries, so the
  videos inside them are not counted.

### Android

- **My Submissions ran its text into the screen edges.** The empty-state message had
  no side margin at all and wrapped hard against both bounds; the submission rows
  were uneven, 16dp on the left against 8dp on the right, leaving their text tight
  to the right edge. Both now have proper gutters.
- **In-app auto-update no longer silently skips itself.** On cold start the
  splash probes GitHub for a newer release, but the probe was capped at 2000 ms
  while the splash animates for 2750 ms before it even reads the answer — so the
  probe was cancelled 750 ms *before* it was needed, and `withTimeoutOrNull`
  turned that into a silent "no update available": no dialog, no log entry.
  Whether a device got the prompt came down to whether it won a race it was
  given too little time to win, which is why it worked on some phones and not
  others. Confirmed on a Honor COR-L29 (API 28) sitting on beta.37 with beta.38
  published: cold start offered nothing, while Settings → Available updates —
  the same lookup without the timeout — listed beta.38 correctly. The budget is
  now 2750 ms — exactly the animation length, so it costs no cold-start latency at
  all — and the update check no longer downloads 30 releases to use 5.
- **A blocked release-notes host no longer suppresses updates entirely.** The update
  check pulled the release list (`api.github.com`) and the localized release notes
  (`raw.githubusercontent.com`) as a single all-or-nothing unit, so a failure or stall
  of *either* meant "no update available". The notes are purely cosmetic — the
  cold-start prompt doesn't even display them — yet a network that reached GitHub's
  API but not `raw.githubusercontent.com` (throttling and filtering of that host is
  common on some carriers and in some regions this app serves) froze the device on its
  installed version. The two are now fetched and cached independently: update
  detection depends only on the release list, and the notes can fail without anyone
  noticing beyond a missing subtitle in Available updates.
- **The update check downloads a third of what it used to.** It requested 30 releases
  to display 5 — an envelope sized to absorb a filter that, on a beta build, drops
  nothing at all. That payload grew with every release published (~150 KB by beta.38)
  and was parsed on the device during cold start, which is what gradually pushed the
  check past the budget above. Prerelease builds now request 10.
- **The update check reports what it did.** It was completely silent, so a check that
  gave up looked exactly like "you're up to date" in the logs — the reason this went
  unnoticed for so long. It now logs its outcome and how long it took.

## [1.0.0-beta.38] - 2026-08-19

### All modules

- **Dependency upgrade sweep (latest within current majors).**
  NewPipeExtractor v0.26.5 on both Android and backend — picks up YouTube
  playlist-continuation fixes (0.26.4 #1518) on top of the 0.26.3
  lockupViewModel fixes. Android toolchain: Kotlin 2.3.21, AGP 8.13.2,
  KSP 2.3.11, Hilt 2.58, Firebase BoM 34.17.0, Media3 1.11.0, Room 2.8.4,
  Gradle 8.14.5 and the rest of the androidx stack (Material stays on 1.12.0
  — see below). Backend: Spring Boot
  3.5.16, firebase-admin 9.10.0, protobuf runtime aligned to NewPipe's
  generator (4.35.1), Microsoft mail stack pinned to tested stables (the old
  floating ranges resolved azure-identity to a beta). Frontend: minor bumps +
  npm audit clean; CI Node 18→22. Fixed the pre-existing red
  testReleaseUnitTest (ImportMigrationTest never matched the release-variant
  exclusion glob). Majors deferred: AGP 9, Spring Boot 4, TS 6/7, Vite 7/8,
  Retrofit 3, OkHttp 5, Pinia 3/4, vue-router 5, vue-i18n 10/11, zod 4,
  Material 1.13/1.14.

### Android

- **Videos no longer stop after one minute.** Playback died at ~60s with
  "Unable to recover playback automatically" because YouTube extended its
  proof-of-origin requirement to the Oculus/VR client this app used to fetch
  streams with, so its links expired mid-playback. Stream fetching now goes
  through NewPipeExtractor, whose links keep working — and the HD quality
  ladder, resolution switching and audio-language switching come with it.
  (The same failure was reproduced on the previous release, so it was not
  caused by the dependency upgrade.)
- **Live channels no longer keep interrupting with "Resolving stream…".** Two
  causes: reopening a live channel replayed a cached, minutes-old stream that
  YouTube no longer serves, and live used a delivery format whose segments
  YouTube cut off after about a minute. Live now always fetches fresh, and uses
  the format YouTube serves reliably. Verified on a real live channel: over
  three minutes of continuous playback with no interruption, where before it
  broke roughly every 78 seconds.
- **Switching the audio language is now instant.** Picking a dub used to
  rebuild the whole stream; the player now carries every language in one
  manifest and simply switches track, the same way changing resolution
  already works — no reload, no re-buffer. Verified on-device across 14
  languages.
- Downloads and startup pre-buffering now identify themselves as the same
  client that produced the link, which is what YouTube requires to serve it.
- **Bottom navigation labels are readable again.** Material 1.13/1.14's
  navigation-bar rework sized the bar to ~42dp whatever height the layout
  asked for, cutting every tab label ("Home", "Channels", "Me", "Playlists",
  "Videos") down to a sliver. Material is pinned back to 1.12.0 until the nav
  can be restyled deliberately.
- The active tab no longer shows a stray purple pill behind its icon; it uses
  the app's green, matching the tablet navigation rail. (Pre-existing, fixed
  in passing.)

## [1.0.0-beta.37] - 2026-06-18

### Android

- **Player stability restored: smooth audio-language (dub) and subtitle
  switching is back.** The Android-TV silent-audio recovery added in
  beta.33–35 ran on *every* device with no TV gate; when it judged audio
  "unplayable" it forced the muxed path (one baked-in AAC track) and
  re-prepared mid-playback — which on normal phones/tablets broke dub/subtitle
  switching and destabilized playback. Reverted to the last known-stable
  baseline (beta.30). The unverified Android-9 TV-box silent-audio case is no
  longer auto-handled; it will be re-addressed later behind a proper TV-only
  gate.
- **Live streams still play, without misrouting normal videos.** Live detection
  now keys only on YouTube's authoritative live flags (`isLive` /
  `isPostLiveDvr`), no longer on the `hlsManifestUrl` / `liveStreamability`
  heuristics that also appear on some ordinary videos and were pushing them onto
  the fallback path that drops dub audio tracks.
- Passed the full review pipeline (code-review, security, codex, `/review`
  adversarial, cubic) and the 1352-test unit suite. The beta.36 auto-update fix
  is unchanged.

## [1.0.0-beta.36] - 2026-06-18

### Android

- **Auto-update fixed fleet-wide: the in-app updater no longer false-rejects a
  valid update.** On some OEM ROMs the app's pre-install signature check threw a
  hard error and showed a "signature mismatch" toast, so the update never
  installed — confirmed on a real Huawei/Honor EMUI 9.1 device (API 28), where
  `getPackageArchiveInfo()` returns a null `SigningInfo` for the downloaded APK
  (and likewise on some Android-13+ OEM builds that don't expose the v3 signing
  lineage for a file). The app cannot reliably read the downloaded cert from a
  file parse on those ROMs, so it now defers to the OS `PackageInstaller`, the
  authoritative verifier: it accepts a legitimately key-rotated update and
  rejects a foreign-signed one (`INSTALL_FAILED_UPDATE_INCOMPATIBLE`). Verified
  the in-place install succeeds on the real EMUI device and on API 28/35
  emulators. App-level guards (HTTPS-only download, size verification, package
  name match, installed-cert readable) are unchanged.
  - Note: a device still on beta.35 or earlier runs the *old* updater, so it
    needs one manual install of beta.36 (download the APK and tap it — the OS
    accepts it); after that, in-app auto-update works normally.

## [1.0.0-beta.35] - 2026-06-17

### Android

- **Android TV silent-audio: automatic recovery to a compatible format.** On
  some Android-9 TV boxes a video starts with no sound because the adaptive
  (synthetic-DASH) audio track is not selected/decodable on that hardware, while
  the same audio plays fine through the progressive path (the one behind the
  "audio only" toggle). When the player detects audio present but no
  selected+supported track, it now forces the muxed (itag 18/22, AAC)
  progressive path on a single re-prepare — the proven-working path on that box.
  Isolated onto a dedicated flag so the adaptive-fallback path is byte-for-byte
  unchanged: it can only arm when audio is already unplayable, so normal phone /
  Shorts / VOD playback is unaffected. The beta.33/34 recovery was ineffective
  because it re-prepared the same adaptive path. Passed the full review pipeline
  (code-review, security, codex ×2, cubic, adversarial — all SHIP-SAFE). Note:
  evidence-based fix, not yet confirmed on the specific box (no device access).

## [1.0.0-beta.34] - 2026-06-17

### Android

- **Fixed: live streams would not play.** Every live broadcast failed to start.
  Root cause: when the ANDROID_VR client became the primary stream resolver, it
  resolved live streams as ordinary video-on-demand — it hardcoded `isLive=false`
  and built a synthetic DASH manifest from fixed byte ranges, which cannot
  represent a moving live edge, so the live branch that consumes YouTube's real
  rolling HLS/DASH manifest (via the NewPipe path) was never reached. The
  resolver now detects a live response (`videoDetails.isLive`, or a
  `hlsManifestUrl`/`dashManifestUrl` in `streamingData`) and defers to the
  NewPipe path, which yields a `LIVE_STREAM` with a real live manifest. Finished
  recordings of past live streams (which carry no rolling manifest) keep using
  the fast byte-range path. Verified end-to-end with a real-network probe
  (NewPipe resolves a currently-live stream as `LIVE_STREAM` with both DASH and
  HLS manifest URLs) plus unit tests for the live/VOD detection boundary.
- **Diagnostics: Android-TV silent-audio.** The automatic silent-audio recovery
  added in beta.33 did not resolve the reported Android-9 TV-box case. This
  release adds a release-visible per-audio-track log (codec, channels, sample
  rate, and the renderer's support verdict) at the recovery point, so the exact
  reason the synthetic-DASH audio is rejected on that box — while the identical
  audio plays through the progressive audio-only path — can be pinned from a
  single logcat. No behavioural change to playback.

## [1.0.0-beta.33] - 2026-06-17

### Android

- **Fixed: a channel's Videos list now loads its full history, not just the
  latest page.** Opening a channel and scrolling its Videos tab stopped after
  the first set (~100 videos) and loaded nothing more, even on channels with
  thousands of uploads. Root cause: NewPipe v0.26.3's uploads-playlist
  continuation (`PlaylistInfo.getMoreItems`) throws a NullPointerException
  (`browseMetadataResponse` null) after page 1, so the Videos tab — which paged
  through that uploads playlist — could never reach older uploads. The Videos
  tab now pages through the channel's "Videos" tab (`ChannelTabInfo`, fixed in
  NewPipe v0.26.2), which reaches the first upload with no error; the broken
  uploads-playlist is kept only as a page-1 fallback. Live, Shorts, and
  Playlists already used this path and were unaffected. Verified with a
  real-network NewPipe probe (uploads-playlist dies at page 1; channel tab pages
  300+ and counting) plus channel-pagination unit tests.
- **Fixed: video sometimes starting silent on Android TV boxes.** On some
  Android 9 TV boxes a video would start with no sound until you toggled
  audio-only on and off. The player now detects when audio is present but no
  audio track is selected/decodable on the first prepare and re-resolves the
  stream once automatically (guarded per stream so it cannot loop).
- **Fixed: the in-app updater never found any beta past beta.18.** The update
  check (splash auto-check and Settings → Check for updates) queried GitHub's
  `/releases/latest`, which only ever returns the latest *non-prerelease* — and
  every FitrahTube beta is a pre-release, so it always saw beta.18 and reported
  "up to date" no matter how many newer betas had shipped. It now scans the
  releases list and offers the newest release newer than the installed build, so
  beta→beta auto-updates actually work. (Existing installs need one manual update
  via Settings → Available Updates to pick up this fix; after that it is
  automatic.)
- **Fixed: in-app update "downloading then nothing".** The post-install process
  self-kill (a Samsung/Xiaomi DEX-restore mitigation) fired a blind 2 seconds
  after the install was committed — on slower/OEM devices that landed before the
  user had even confirmed the system install prompt, tearing the install down.
  It now fires only after the OS confirms the install succeeded, and is guarded
  so it cannot kill a freshly-reopened session or live playback. Install
  failures now also surface an immediate message instead of silently doing
  nothing.
- Hardening from a full code-review pass (code-reviewer, security, codex, and
  cubic): cursor-family safety in channel pagination, a rate-limit-aware
  audio-recovery guard, and louder update-failure reporting.

## [1.0.0-beta.32] - 2026-06-16

### Android

- **Fixed: playlist videos under the player were not tappable.** When watching a
  video opened from a playlist, the "up next" list shown beneath the player did
  nothing when tapped — you had to return to the previous screen to play a
  different video. Root cause: `PlayerViewModel.playItem()` located the tapped
  video in its internal queue by full-object equality, but the on-screen list
  holds display copies with the channel name blanked for standalone playlists
  whose parent channel isn't in the approved registry (a fail-closed privacy
  gate). The blanked copy never equalled its queue original, so the lookup
  silently failed and every tap was a no-op. The player now matches by video id
  and plays the real (ungated) queue entry, so tapping any up-next video works.
  Also adds a desync warning log on the now-unreachable miss path and pins a
  deterministic test WorkManager (synchronous executors + drain) to de-flake the
  affected test class.

## [1.0.0-beta.31] - 2026-06-16

### Android

- **Signing-key rotation to the production key.** The app now ships a production
  signing key (CN=FitrahTube) via an APK Signature Scheme **v3.1 lineage**.
  Auto-update is preserved on every supported version with **no reinstall**:
  Android 7–12 (API 24–32) keep verifying the prior certificate through v2/v3.0,
  and Android 13+ (API 33+) rotate to the production key via the v3.1 lineage.
  Verified by in-place upgrade beta.30 → beta.31 on an API 28 emulator, an API 36
  emulator, and a real Android 9 device (Honor 10 Lite / COR-L29). beta.30 had
  already shipped the lineage-aware updater that made this seamless.

### Backend

- **Fixed missing home-screen thumbnails.** Some channel avatars (e.g. Zad
  Academy) and playlist thumbnails (e.g. O Messenger AI-Visualized Series)
  rendered blank. Root cause: thumbnail URLs are captured once at import and
  never refreshed, so legacy seeder stubs (`yt3.ggpht.com/ytc/{channelId}`,
  HTTP 400) and expired playlist `/pl_c/…/studio_square_thumbnail.jpg` /
  `no_thumbnail.jpg` URLs (HTTP 404) were served forever. Added a re-extraction
  repair — admin migration `POST /api/admin/migrations/thumbnail-repair` (gated
  by ADMIN role + `X-Confirm-Migration` header + feature flag, CAS-locked,
  idempotent) — that re-fetches channel avatars via NewPipe and playlist
  thumbnails via YouTube oEmbed (version-independent; avoids a NewPipe bump on
  the live dub path), writing stable `/vi/` and real avatar URLs. The import
  path now persists a stable first-video `/vi/` playlist thumbnail instead of
  the volatile `/pl_c/` URL. Ran in production: repaired 5 channels + 12
  playlists; the remaining playlists are genuinely thumbnail-less on YouTube
  (first video deleted/private), so the placeholder is correct.

## [1.0.0-beta.30] - 2026-06-16

### Android

- **Multi-language dub audio (Phase 2).** Videos that offer dubbed audio now let
  you switch the spoken language (German, Arabic, and more) from the audio
  button, on both the main player and Shorts. The original audio stays the
  default; dubs are opt-in and fall back to the original if a language can't
  load (playback never breaks). Built on the VR HD video spine with the dub
  audio injected as a DASH `AdaptationSet` (architecture B); languages are
  prewarmed at enumerate (one nsig solve + one poToken for all of them) so
  switching is near-instant. nsig is deobfuscated by running the full player JS
  in a dedicated WebView.
- **Fixed playlists that showed "Nothing here."** Bumped NewPipeExtractor to
  0.26.3, restoring playlist-item extraction after YouTube's `lockupViewModel`
  change (the count was correct but the list rendered empty).
- **Standalone playlists no longer surface an unapproved channel's name** on the
  player; the channel name shows only for playlists whose parent channel is
  approved in the registry.
- **Update installer now understands signing-key rotation.** The in-app updater
  accepts an update signed with a new key when the installed key authorised the
  rotation (APK Signature Scheme v3 lineage). This prepares a later beta to move
  off the debug signing key without breaking auto-update for existing users on
  Android 9+; same-key updates are unaffected.

### Backend

- **New `/api/v1/dub-potoken` endpoint** mints the videoId-bound GVS poToken that
  web-client dub audio needs to stream past the preview cap. Hardened on the
  public route: 11-char videoId validation, a concurrent-mint cap, and negative
  caching to bound abuse/cost.

## [1.0.0-beta.29] - 2026-06-10

### Android

- **Edge-to-edge shell: removed the white dead-band under the bottom navigation
  bar** on Android 15. The shell root now paints `background_gray`, so the strip
  behind the transparent system navigation reads as the nav bar's colour instead
  of the white window background; the framework contrast scrim is dropped and the
  nav-bar icons follow the theme. The nav bar, Shorts overlay, and labels are
  unchanged from beta.28 (an earlier attempt that extended the bar shifted the
  Shorts title overlay, so it was reverted in favour of this root-background fix).
- **Fixed the band reappearing after watching a video.** `PlayerFragment` nulled
  the shell background on teardown, reviving the dead-band on the next return to a
  list screen (light mode / Samsung One UI). The fullscreen save/restore now
  leaves the shell's own background intact when nothing was captured.

## [1.0.0-beta.28] - 2026-06-08

### Android

- **Player converged onto one lean DASH path.** Replaced the multi-strategy
  media-source factory plus the recovery / degradation / buffer-health managers
  (~6000 lines) with a single `DashSourceBuilder` → multi-representation DASH MPD
  path (LibreTube style). Quality switching is now a track-selector cap, not a
  media-source rebuild.
- **Fixed the residual 403 loop on VR-unplayable / GVS-gated videos** (e.g. some
  kids-channel episodes). These resolve via the NewPipe fallback, whose adaptive
  segments 403 after ~60s, so the player now serves the always-present muxed 360p
  progressive stream directly (plays immediately, ad-free) instead of a 60s
  false-start + 403 recovery loop. The GVS poToken is bound to the videoId.
  ANDROID_VR (the common path) keeps its full HD/4K adaptive ladder.
- **Honest quality menu:** the picker now offers only qualities that actually play
  (the fallback path shows the single served track instead of a phantom ladder).
- **Steadier playback:** the stall watchdog no longer re-resolves a slow-but-working
  buffer — only a genuinely stuck one — so slow networks aren't turned into failures.
- Hardened by a full review pass (code-reviewer, security, codex, gstack /review,
  cubic): fixed a silent-video fallback, a re-prepare loop, live-stream segment
  caching, and several player/Shorts concurrency guards.

## [1.0.0-beta.27] - 2026-06-06

### Android

- **Fixed videos never playing — the "Resolving stream…" (حل البث) 403 loop — at the
  real root cause, which is external.** Around 2026-06-06 YouTube began requiring a
  valid GVS PO Token on the WEB / iOS / ANDROID clients that NewPipeExtractor
  (0.26.2, the latest release) uses, so every stream URL returned HTTP 403. The
  beta.26 WebView poToken mints a *web-context* token that YouTube rejects for the
  iOS client. Verified by building beta.23 (no poToken) and beta.26 (poToken) on a
  clean Android 9 emulator: **both 403 identically** — so this was not a code
  regression and not fixable by minting a token. yt-dlp pulls working streams from
  the same network using the `ANDROID_VR` client, which YouTube does not gate.
- **Fix:** added `AndroidVrStreamResolver`, which resolves streams via the
  **ANDROID_VR** innertube client. It bootstraps a visitorData + consent cookie,
  posts the player request, and maps the returned **direct** stream URLs (no
  signature deciphering, no WebView, no poToken) into the player. This is now the
  primary resolve path; the NewPipe + poToken path remains as a fallback. Verified
  end-to-end on the Android 9 emulator: `first_frame_rendered ttff=1009ms`,
  `playback_started success=true`, zero 403s. Dropping the WebView dependency also
  removes the Android ≤28 renderer-crash failure mode.

## [1.0.0-beta.26] - 2026-06-06

### Android

- **Fixed videos never playing — the "Resolving stream…" (حل البث) loop — at the
  actual root cause.** YouTube now requires a **GVS PO Token** (a BotGuard
  proof-of-origin token) on its googlevideo stream URLs. The app extracts with the
  iOS client (which returns the full HD/4K ladder), but with no poToken every stream
  URL returned HTTP 403, so playback fell into the reactive 403-refresh loop. The
  beta.25 change (matching the data-source `User-Agent` to the iOS client) treated a
  red herring — its on-device "verification" was a false positive (synthetic DASH
  happened to succeed that run and never exercised the 403 path). Confirmed with
  yt-dlp against the live site: the iOS client's https formats are skipped with
  "require a GVS PO Token … may yield HTTP Error 403".
- **Fix:** ported NewPipe's (GPLv3) WebView poToken generator into the app
  (`data/extractor/potoken/`). A hidden, network-blocked `WebView` runs Google's
  BotGuard challenge to mint a poToken, wired into NewPipeExtractor via
  `YoutubeStreamExtractor.setPoTokenProvider(...)`. The token is returned from every
  streaming-client getter; pinned extractor 0.26.2 consumes it through
  `getIosClientPoToken` and appends it to the iOS client's stream URLs. The RxJava
  reference was adapted to Kotlin coroutines.
- Why the iOS client (not web/android): on 0.26.2 the web client serves no stream
  URLs and the android client is SABR-restricted to a single 360p muxed stream — only
  the iOS client returns the full adaptive ladder. iOS client fetch is the build
  default again (`ENABLE_NPE_IOS_FETCH=true`).
- Verified on-device (Android 9 emulator, instrumented test
  `PoTokenStreamResolutionTest`): the user-reported failing videos now resolve
  iOS-client streams carrying the `pot=` token, with the full ladder (1080p; 2160p on
  4K content) and HTTP 206 fetches, zero 403s.
- Requires a working system WebView (present on all standard devices); falls back to
  tokenless extraction if the WebView is broken.

## [1.0.0-beta.25] - 2026-06-06

### Android

- **Fixed videos never playing — endless "Resolving stream…" (حل البث) loop.**
  Root cause (reproduced on a Huawei Honor Play, EMUI 9 / Android 9): streams are
  extracted with the iOS client (default), but the progressive/DASH data source
  hardcoded the Android `User-Agent`. YouTube returns HTTP 403 for googlevideo URLs
  fetched with a UA that doesn't match the extracting client. HLS already used the
  iOS UA; the progressive/DASH path did not — so when synthetic-DASH failed and
  playback fell back to a raw progressive stream, the iOS URL + Android UA 403'd, and
  the reactive 403-refresh re-resolved into the same 403 indefinitely. The
  progressive/DASH/synthetic-DASH data source now uses the iOS UA when iOS-fetch is
  enabled, matching the extraction client (consistent with the existing HLS path).
  Confirmed on-device. Known follow-up: when iOS extraction fails and rotates to the
  Android client, the UA should track the per-stream source client.

## [1.0.0-beta.24] - 2026-06-06

### Android

- **Silent video fixed (picture, no sound).** When YouTube returned no separate
  audio stream, the extractor fabricated a fake audio track from a *video-only*
  URL, so ExoPlayer played a silent stream as the audio. It now sources fallback
  audio from a muxed track (which carries audio), or none — never a
  guaranteed-silent track. Affects both the regular and Shorts players.
- **Shorts no longer freeze on a playback error.** The Shorts player had no
  `onPlayerError` handling: a hard failure (decoder fault, dead URL after retries)
  dropped the shared player into an unwatched IDLE state and froze forever. It now
  refreshes the stream, then auto-skips to the next short, then surfaces a retry —
  bounded per-short so a broken short can't loop. Plus a stale-URL guard that
  re-resolves expired progressive URLs to avoid a frozen first frame on re-bind.
- **Main player recovers from more stalls.** Several `onPlayerError` codes
  (timeout, behind-live-window, cleartext, DRM, unspecified) previously showed a
  toast and left a frozen surface; they now route to recovery, bounded by a
  per-video lifetime counter so a partial-playback error can't loop. A long video
  that recovers from several *separate* stalls no longer hits a false "can't
  recover" screen — the recovery budget replenishes after sustained healthy
  playback.
- **Update install fixed on older Android (8.0–8.1).** APKs are now signed with
  v1+v2+v3, so the pre-install signature check can read the certificate via the
  legacy `GET_SIGNATURES` path on pre-P devices; the installer also fails open on
  pre-P when it still can't read a v2-only cert (the OS enforces signature match on
  update regardless). Android 9+ already read the cert via `apkContentsSigners`.
  The updater now also refuses non-HTTPS APK URLs.

## [1.0.0-beta.23] - 2026-06-05

### Android

- **Import flow now has a Save button.** After selecting subscriptions, playlists,
  or favorites to import, a clear submit action commits the selection (it was
  previously hidden behind the bottom navigation bar).
- **Pre-import halal-content reminder.** A confirmation dialog before importing
  advises choosing only halal-compliant content, per ahl al-sunnah, and to fear
  Allah in the selection. Strings localized in en/ar/nl.
- **Seek no longer collapses 4K to 360p.** YouTube client rotation is now
  failure-driven instead of refresh-driven: a post-seek URL refresh stays on the
  IOS client (full adaptive ladder) rather than downgrading to the ANDROID
  muxed-only 360p client. Only a genuine extraction failure arms the fallback.

### Backend

- **Per-user vs public approval.** Admins can approve imported content either
  publicly (into the curated catalog) or for the requesting user only
  (`visibility` PUBLIC/PERSONAL + `personalGrants`). PERSONAL items are gated out
  of every public read path through a single `VisibilityPolicy`, and the approve
  write is atomic + compare-and-set safe (no stranding, no reject-race). The
  download manifest is bound to the calling user, not just the token.

## [1.0.0-beta.18] - 2026-05-25

### Android

- **Phone number is now a mandatory field at signup.** First-run profile
  bootstrap gains a country dropdown (populated from libphonenumber-android's
  supported regions, display names from the device locale in en/ar/nl) and a
  number field validated as E.164 via per-country length rules. The backend
  re-validates with a `^\+[1-9]\d{7,14}$` regex as defence-in-depth and rejects
  malformed input with a field-routed `ProfileValidationException`. Trust-based
  collection — no OTP / SMS verification.

- **Email verification gates email/password sign-ups.** A new
  `EmailVerificationFragment` sits between sign-in and splash for any
  password-provider Firebase user with `isEmailVerified=false`. The screen
  sends a verification email on enter (deduplicated across rotations via
  `SavedStateHandle`), surfaces a 60-second cooldown on resend, and routes
  through the splash router only after `currentUser.reload()` reports verified.
  Google and Microsoft sign-ins skip the gate — their tokens already carry
  `email_verified=true`. The backend now reads the `email_verified` claim from
  the Firebase ID token in `FirebaseUserDetails` and `POST /api/account/profile`
  rejects unverified password-provider users with `403 EMAIL_NOT_VERIFIED`, so
  a raw `curl` cannot bypass the client-side gate.

- **Editable email, password, and phone on Personal Info.** The previously
  read-only email row gains an Edit button (hidden for OAuth-only users until
  a follow-up wires their re-auth path). The new password and phone rows each
  open a Material bottom sheet with field-routed errors. Email change uses
  Firebase's `verifyBeforeUpdateEmail`, so the current email stays valid until
  the user clicks the verification link on the new address. Password and phone
  use re-auth + `updatePassword` / `PUT /api/account/profile` respectively.

- **Backend `PUT /api/account/profile` now requires `status=ACTIVE`.** A
  PENDING_PROFILE user can no longer write a phone via the partial-update path
  to skip the age gate enforced by `completeProfile`. The new `phoneNumber`
  field follows the same field-level merge pattern as `displayName` / DOB —
  same-value retries are idempotent (no write, no audit), and changes emit a
  sentinel `"phoneNumber": "changed"` in the audit log (PII-safe; no raw values
  stored).

## [1.0.0-beta.17] - 2026-05-25

### Android

- **In-app installer migrated to `PackageInstaller` API.** The legacy
  `Intent.ACTION_INSTALL_PACKAGE` was deprecated in API 14 and is silently
  dropped by some OEM-modified Androids (Huawei EMUI 9 in particular —
  beta.15 in-app install attempts never moved `lastUpdateTime` in
  `dumpsys`). The new path streams the APK into a `PackageInstaller` session
  and registers a `PendingIntent` so the OS delivers an explicit
  `STATUS_SUCCESS` / `STATUS_FAILURE_*` callback to a new
  `InstallStatusReceiver`. Failure codes are persisted with the OS-provided
  message so we can surface a real reason instead of a generic toast.
- **"Last update didn't complete" banner on splash.** New
  `LastInstallAttempt` DataStore tracks the target version + status (PENDING /
  SUCCESS / FAILURE / ABANDONED) of the most recent in-app install. When the
  splash detects a non-success record for the same version it's about to
  re-offer, a toast appears before the dialog: "Last update attempt didn't
  complete (reason). Tap Install again or try ADB sideload if it keeps
  failing." A PENDING record older than 24 hours is auto-promoted to
  ABANDONED on read — covers the case where the OS killed our process
  before the callback could fire. Localized in en/ar/nl.
- **Picker row stays in sync with reality.** When the install eventually
  succeeds (cold start sees `BuildConfig.VERSION_NAME` matching the recorded
  target), the LastInstallAttempt record is cleared at read time so the
  banner never lingers after a successful update.

## [1.0.0-beta.16] - 2026-05-25

### Android

- **Auth subsystem now starts on pre-Android-12 devices.** Forced
  `kotlinx-serialization-core` to 1.7.3. The transitive 1.6.x pulled in by
  Firebase + kotlin-reflect installs a `ClassValueReferences` subclass of
  `java.lang.ClassValue` at startup; despite Android's SDK declaring
  ClassValue from API 26, ART only fully implements it from API 31, so on
  Android 9–11 (Huawei EMUI especially) the class-init throws
  `NoClassDefFoundError` inside `FirebaseApp.initializeApp`, cascading into
  a silently-failed Firebase Auth bootstrap — the user appears "logged out"
  with personal lists missing. 1.7.0+ added a runtime ART probe instead of
  the bare SDK_INT check.
- **Available Updates: tapping the row body installs.** Previously only the
  small right-side "Install" button was clickable on newer-than-installed
  rows; the row body registered as a no-op. Both now route to the same
  install flow.

## [1.0.0-beta.15] - 2026-05-25

### Android

- **Update prompt now appears before the sign-in screen.** The "new version
  available" dialog reliably surfaces during the splash on cold start instead
  of racing the sign-in screen. Beta-13 users on devices that recreated the
  activity at launch (theme/locale verification) could land on the sign-in
  screen without ever being notified of beta-14; the splash now gates routing
  on the dialog so the prompt is in front of the user before they can sign in.
- **In-app update reliably applies on Samsung One UI.** After the user taps
  Install, the app process exits cleanly ~2 s after the system installer
  takes over so Samsung's aggressive process retention cannot restore the
  prior DEX on next launch (which previously made the install appear to do
  nothing). If the user backs out of the system installer the kill is
  skipped, so an unintentional cancel doesn't yank them out of the app.
- **Settings → Available updates.** New screen lists the last 5 GitHub
  releases with localized one-line summaries (en/ar/nl), tagged "Installed"
  for your current build and "Install" for newer versions. The screen
  reuses the same 5-minute release cache as the splash gate so it costs
  zero extra network calls on a cold start.
- **Videos / Live channel tabs now show content again.** Bumped
  NewPipeExtractor to v0.26.2 (upstream PR #1492) — fixes empty
  Videos/Live tabs after YouTube's `lockupViewModel` response-shape
  rollout. Same bug surfaced as empty Live pickers and missing video
  thumbnails across multiple Detail screens.
- **Empty / error states on channel tabs no longer disappear.** The
  short ~200 dp tab area below an expanded channel header used to clip
  the icon + headline + body + button stack from the bottom, so the
  user saw nothing. Layout now anchors on the body text and clips
  gracefully from the top — the message always renders. A localized
  generic fallback shows up when the upstream surfaces a blank error
  string, so the user never sees a centered icon over white space.
- **Sign-up submit button activates only when the form is valid.**
  Submit was previously enabled the instant loading finished, even on
  a blank form — users on Samsung S25 / Android 16 reported "the
  button does nothing" because the underlying validation toast was
  being missed. The button now greys out until name, date of birth,
  and (for password sign-ups) password+confirm all pass client-side
  checks. Backend re-validates regardless.
- **APK update downloads now verify the signing certificate AND
  package name** against the currently-installed app before handing
  off to the system installer, so a compromised release-server APK
  fails earlier with a clear "signature mismatch" toast instead of an
  opaque OEM-styled "App not installed" dialog. Same backstop as the
  system installer; the in-app check is defense in depth.
- **`releases-meta.json` parse is now bounded.** Caps at 64 KiB body
  and 160 characters per summary string, so a tampered or runaway
  metadata file can no longer OOM the parse or render a phishing-style
  line in the picker.
- **Picker install path survives navigation.** Tapping Install in
  Available Updates and then rotating, navigating back, or
  backgrounding no longer cancels the in-flight APK download — the
  install coroutine is now scoped to the Activity, not the view.
- **Splash gate releases the IO thread on timeout.** The 2-second
  cold-start budget for the GitHub release check now actually cancels
  the underlying OkHttp socket on timeout instead of holding an IO
  dispatcher thread for OkHttp's default 10-second socket timeout.
- **Picker dates and summaries follow the in-app language setting.**
  Previously the date format read the system locale and the summary
  lookup read a different source — users on system-English / app-Arabic
  saw an inconsistent mix. Both now resolve from
  `AppCompatDelegate.getApplicationLocales`.
- **Firebase Bearer token is now scoped to the API host.** Pre-fix the
  token was attached to every outbound request, including GitHub raw
  fetches and image CDNs. Now host-scoped to the configured
  `API_BASE_URL`; no Bearer leaves the trust boundary.

### Internal

- 7-stage review pipeline (bloat-audit + superpowers code-reviewer + cso
  + codex challenge + gstack /review with 4 specialists + 7 cubic rounds)
  ran across the full delta. All P0/P1/P2 findings closed; 12 new
  tests covering HTTP failure semantics, body cap boundaries, cert
  pinning across API 26 / API 28+ signing paths, coroutine cancellation,
  per_page envelope, and form-validation truth table.

## [1.0.0-beta.14] - 2026-05-24

### Android

- **Sign-in screen logo no longer shows a white square.** The sign-in and
  sign-up form (phone, tablet, TV) now displays the transparent splash logo
  on top of the surface, instead of the launcher icon (which had a baked-in
  white square that clashed with dark themes and surface tints).
- **Adaptive launcher icon background is transparent.** The launcher mark now
  sits directly on the OEM mask shape — no white frame leaking behind it on
  Samsung One UI 6.1, Pixel Launcher, or third-party launchers.
- **Auth buttons keep a consistent height across device sizes.** Profile
  bootstrap submit button now uses the `auth_button_height` token on phone,
  tablet, and TV, matching the sign-in button.
- **Sign-in surface respects the active theme.** Sign-in scroll background
  now binds `?android:colorBackground` instead of inheriting from the
  parent, so light/dark mode and surface tints render correctly.
- **Playback hardening follow-up.** Logs swallowed extraction errors so
  silent fallbacks are diagnosable, and the MPD TTL watcher now fires
  unconditionally (single-shot timer cannot re-arm after a paused-state
  skip, so we trust generation guards downstream).
- **Watchdog race fix in Shorts.** Stall recovery now verifies the video
  still bound at refresh time matches the one that began buffering, so a
  fast swipe past a stalled short does not refresh the wrong stream.

### Admin Dashboard

- **Sign-in panel simplified.** Removed the green gradient backdrop and the
  vignette pseudo-element; the panel now sits on the application surface
  with a softer shadow, which matches the rest of the admin UI.

### Infra

- **CI Firebase config materialization hardened.** Main-branch builds now
  fail fast if the `GOOGLE_SERVICES_JSON` secret is missing or structurally
  invalid (wrong project, missing API key, missing OAuth client). PRs
  continue to compile against the non-functional stub.

[1.0.0-beta.14]: https://github.com/talibfitrah/albunyaantube/releases/tag/v1.0.0-beta.14

## [1.0.0-beta.13] - 2026-05-24

### Android

- **Playback starts faster and stays quieter during recovery.** Automatic
  retries no longer expose attempt counters to users. Shorts keep the current
  video visible while fresh streams resolve, and fallback playback now reuses
  the cached Cronet/Media3 pipeline instead of dropping to an uncached path.
- **Shorts refreshes the right video.** Force-refresh now tracks the bound
  short instead of refreshing the last cached stream entry after several swipes.
- **Long sessions get fewer avoidable stream refreshes.** Synthetic DASH MPDs
  live longer, proactive refreshes use their own rate-limit lane, and the
  Media3 cache is larger on capable devices.
- **Playback dependency refresh.** Media3 moves to 1.10.1, which includes the
  upstream HLS crash fix that made the earlier 1.10.0 upgrade unsafe.

### Admin Dashboard

- **Dependency security refresh.** Production frontend dependencies are patched
  and the dashboard ships with a clean npm audit.

[1.0.0-beta.13]: https://github.com/talibfitrah/albunyaantube/releases/tag/v1.0.0-beta.13

## [1.0.0-beta.12] - 2026-05-03

### Android

- **Silent first recovery attempt.** Transient playback hiccups used to flash
  a "Restoring… (1 of 5)" overlay before the first retry even completed,
  alarming users for stalls that resolved in a fraction of a second. The
  overlay now stays hidden on attempt 1 and only appears from attempt 2
  onwards, so persistent failures still get visible feedback.
- **Update dialog body is now localized.** The dialog used to render the
  GitHub release notes verbatim — always English. It now shows a generic,
  localized "new version available" message in the user's language with a
  recommendation to install. Curious users can still tap "View full
  changelog" for the release page. Cancelling the prompt now shows a brief
  warning that older versions may not perform as expected.

[1.0.0-beta.12]: https://github.com/talibfitrah/albunyaantube/releases/tag/v1.0.0-beta.12

## [1.0.0-beta.11] - 2026-05-03

### Android

- **Update dialog stays compact.** Long, multi-language release notes used
  to fill the entire screen — pushing the action buttons off the bottom and
  making the dialog impossible to dismiss or accept on phones. The dialog
  now shows a short bullet summary of the user's locale, hard-caps the
  release-notes box at 200 dp, and offers a "View full changelog" link
  that opens the GitHub release page in the browser.

[1.0.0-beta.11]: https://github.com/talibfitrah/albunyaantube/releases/tag/v1.0.0-beta.11

## [1.0.0-beta.10] - 2026-05-03

### Android

- **Real fix for the playback crash.** beta.9 removed one trigger but the
  underlying bug in the video engine (Media3 1.10.0, androidx/media#3161)
  still crashed the player on its own whenever an HLS chunk failed to load.
  Pinned the engine to 1.9.3, the last stable release before the regression
  was introduced. The crash path no longer exists.

[1.0.0-beta.10]: https://github.com/talibfitrah/albunyaantube/releases/tag/v1.0.0-beta.10

## [1.0.0-beta.9] - 2026-05-03

### Android

- **Player no longer crashes after a few videos.** A Media3 1.10.0 regression
  (androidx/media#3161) made `HlsChunkSource` crash with an array
  out-of-bounds exception whenever an HLS chunk failed to load — usually
  after switching audio language. The audio-language path now rebuilds the
  stream on a non-HLS source so the buggy code path is no longer reachable.
- **Audio language switching keeps working on HLS streams.** When you pick a
  different language on a video that's playing as HLS, the player now
  briefly reloads the stream as DASH (which honors the chosen track) instead
  of silently staying on the original audio.

[1.0.0-beta.9]: https://github.com/talibfitrah/albunyaantube/releases/tag/v1.0.0-beta.9

## [1.0.0-beta.8] - 2026-05-03

### Android

- **Audio language switching works again.** Picking a different audio track
  from the player menu now actually changes the language. For HLS streams a
  `preferredAudioLanguage` hint steers the renderer natively (no source
  rebuild, no stall). For synthetic-DASH streams the cached MPD is
  invalidated and rebuilt around the chosen audio track.
- **Onboarding shows once, not every cold start.** The "onboarding
  completed" flag was being written to DataStore on the view-lifecycle
  scope and the navigate fired synchronously after — destroying the
  fragment cancelled the in-flight write before it committed. Persist now
  awaits completion before navigating, so the flag survives the next cold
  start.
- **Category icons moved to home section headers.** Icons used to render
  twice — once next to the home section title and once again in the full
  categories list. They now appear only on the home screen (left of the
  section title with a 16 dp gap). Long category labels are truncated to
  18 characters with `…` so they can't crowd the "See all" button on
  narrow phones.

[1.0.0-beta.8]: https://github.com/talibfitrah/albunyaantube/releases/tag/v1.0.0-beta.8

## [1.0.0-beta.7] - 2026-05-03

### Android — Update dialog scrollability

- **Update dialog no longer hides its buttons.** When a release had a long
  changelog, the release-notes text expanded the dialog past the screen
  height and the Update / Cancel buttons fell off the bottom — users had
  no way to install or dismiss. Release notes now scroll inside a capped
  280 dp box; the header and action buttons stay anchored.

[1.0.0-beta.7]: https://github.com/talibfitrah/albunyaantube/releases/tag/v1.0.0-beta.7

## [1.0.0-beta.6] - 2026-05-03

### Android — Channel detail reliability and speed

- **Empty videos on first open is fixed.** When NewPipe occasionally returned
  an empty UU-playlist response for an active channel, the app degraded to an
  empty screen — even when 100 cached videos were already on display from a
  previous open. The fresh fetch no longer wipes the cached emission, and an
  empty UU response now falls through to the channel-tab path instead of
  surfacing the empty state.
- **Cold first-open is much faster.** Previously the videos fetch waited on
  the channel-info HTTP before the playlist request even started. Two
  improvements: (1) the videos fetch now derives the UU playlist URL directly
  from the channel ID and runs in parallel with the header; (2) a hybrid
  race fires the smaller channel-tab response alongside the larger UU
  response — whichever returns first paints, then UU's deeper-pagination
  result wins the final state. First-paint speed is back to roughly beta.2
  levels for big channels without re-introducing beta.2's ~30-item scroll
  cap.
- **Stale cooldown no longer locks user-foreground taps.** A persisted
  rate-limiter cooldown could carry over across app starts and gate every
  channel tap. The cooldown read is now scoped to background refresh only;
  user gestures bypass the gate, while 429 / ReCaptcha responses still
  trip cooldown to throttle autonomous traffic.
- **NewPipe gets its own OkHttp dispatcher.** Background ATOM refresh was
  consuming 4 of 5 youtube.com slots on the shared dispatcher and starving
  user gestures. The NewPipe stack now has its own dispatcher (shared
  connection pool, separate slot quota), restoring user-tap throughput.

### Backend / Frontend

- No code changes — version not bumped.

[1.0.0-beta.6]: https://github.com/talibfitrah/albunyaantube/releases/tag/v1.0.0-beta.6

## [1.0.0-beta.5] - 2026-05-01

### Android
- **Kebab menu icons** — overflow menus on Home, Channel detail, Playlist detail
  and Shorts player now show icons next to each label (Downloads, Settings,
  Share, Report, Quality). Adds the `ic_hd` vector for the Shorts quality
  action.
- **Playlist detail action bar** — replaced the stacked Play / Shuffle /
  Download / Save buttons with a single evenly-spread action bar matching the
  regular video player (icon + caption per cell, `weight=1`). The videos list
  is now visible without scrolling on phones. Applied across phone, `sw600dp`
  tablet, and `sw720dp` TV layouts.
- **Save button accessibility** — TalkBack now announces the correct state
  ("Save" vs "Saved") because content description toggles with the saved
  state.

### Backend
- Channel + Playlist validation schedulers (introduced in beta.4) continue
  refreshing cached metadata daily on staggered, rate-safe schedules.
- ContentValidationService uses type-specific `maxItems` fallbacks so
  channels and playlists honour their own configured caps.
- Validation lock TTLs raised to 120 minutes; dedicated scheduler thread pool
  prevents starvation when refresh runs overlap.

### Frontend (Admin Dashboard)
- Version bump only — no behavioural changes since beta.2.

### Player resilience (carried from PLAYER-RESILIENCE-01)
- MPD TTL watcher wired into the regular video player.
- Offline banner emits aggregate online state and dismisses correctly when
  any network transport recovers.
- Predictive prefetch default disabled to fix a 57-second tap-lockout caused
  by rate-limit exhaustion on slow networks.

[1.0.0-beta.5]: https://github.com/talibfitrah/albunyaantube/releases/tag/v1.0.0-beta.5
