# Settings trust links audit (lever 53, 2026-12-23)

Audited the Settings About block on main `aca34c9`
(`packages/dual_cameras/example/lib/main.dart`, About StoryCam block).
Gap: the block carried only "Rate StoryCam" and "Share StoryCam"
(lever 45). There was no in-app surface for the privacy policy, for
reporting a problem, or for open-source licenses — zero hits in
`example/lib` for privacy/feedback/`showLicensePage`/`launchUrl`/
mailto, and no `url_launcher` dependency. A user who wanted the
privacy policy (which exists at
https://dzianisv.github.io/dual_cameras/privacy.html, verified 200)
or a way to report a problem had to leave the app and search.

Fix, no new dependency:

1. `ShareChannel.kt` (existing `dual_cameras_example/share` channel)
   gains `openUrl {url}`: `Intent(ACTION_VIEW, Uri.parse(url))`,
   `ActivityNotFoundException` caught and returned as channel error
   `open_failed`. The native side hardcode-allowlists exactly two
   URLs — the privacy policy above and
   https://github.com/dzianisv/dual_cameras/issues (verified 200) —
   and rejects anything else, so this never becomes a general URL
   opener. No `<queries>` manifest change (ACTION_VIEW to a browser
   needs none).
2. The About block gains three TextButtons inside the existing
   `!Platform.isIOS` gate: "Privacy policy" (`privacy-policy`) and
   "Report a problem" (`report-problem`) invoke `openUrl` with the
   exact allowlisted URLs, failure sets status like `_shareStoryCam`;
   "Open-source licenses" (`open-source-licenses`) calls Flutter's
   built-in `showLicensePage(applicationName: 'StoryCam')`. Labels
   are honest: reporting goes to GitHub issues, which requires a
   GitHub account; no support email is claimed or invented.
3. The existing T1b widget test now records method + arguments on
   the share-channel mock, taps both link buttons and asserts the
   exact `openUrl` URLs, then taps the licenses button and asserts
   `LicensePage` appears.

Honesty notes: captions remain Russian/English only; Play 0.5.28 is
staged at 20%; no ratings or download counts are claimed anywhere in
this change.

Guard: any future Settings link goes through the native allowlist —
add the exact URL to `ALLOWED_URLS` in `ShareChannel.kt` and the
matching T1b assertion in the same PR; never widen `openUrl` to
arbitrary URLs, and never add a support/feedback label that promises
a channel that does not exist.
