# First-run / onboarding audit — lever 44

Audited at main 28ccd6a (vc35 0.5.28 staged 20%): first open, permission
flow, unsupported-device and empty states, install→core_action_done path.
Surfaces from levers 1–43 (website, listing, GitHub, docs, review prompt,
CTA referrers, share sheet) not re-audited.

Sound: camera auto-starts on open after probe+settings; camera/mic
permission requested once, only when not granted; unsupported device
explained in status with capture disabled; empty preview placeholder +
status; capture button retries start when supported but uninitialized;
captions model download explained in settings, originals kept.

Proven gap fixed: permanently-denied camera/mic was a dead end. Status
said "Allow access in device settings, then try again" but no control
opened settings (the notification/location denials in the settings sheet
both have openAppSettings buttons), tapping capture only re-ran a start
that cannot prompt and re-set the same status, and _resumeCamera no-ops
when the camera was never initialized — so even a user who found settings
manually and granted returned to the empty preview. A user who denied
twice (Android makes the second denial permanent) could never reach a
first recording without hunting through system settings.

Fix (main.dart): track _permissionPermanentlyDenied (set on the
permanent branch and when a request itself turns permanent, cleared on
grant); status now says "Tap Open camera to allow access in device
settings" and the capture tap opens app settings; on resume after real
backgrounding, a supported but never-initialized camera auto-starts
(grant-in-settings return). Plain denial status now says "Tap Open
camera to try again" (next tap re-prompts). Widget test extended:
tap opens settings with zero re-prompts, grant + pause/resume opens the
camera with no further tap.

Ships in the next release cut after 0.5.28. Captions Russian/English
only; no ratings/downloads claims. Guard: grep for
'Allow access in device settings, then try again' must stay zero hits;
any new permission denial state must ship with an actionable control.
