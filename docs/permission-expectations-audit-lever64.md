# Permission-expectation / privacy-claim accuracy audit (lever 64, 2026-12-24)

Website-only copy fix for #139, branched from main `7fd257c`
(merge of PR #262). No app code, listing, blog, or channel changes;
no release is cut by this PR. Play stays 0.5.28 staged at 20% where
stated; captions stay Russian/English only; no ratings or download
counts were added.

## Gap (proven at main 7fd257c)

The landing pages promised less data movement and fewer permissions
than the app actually has, and contradicted `website/privacy.html`:

- `website/storycam.html` install step 2 said StoryCam needs camera
  and microphone permission "— nothing else". The app also declares
  and requests two optional permissions (evidence below).
- Landing absolutes — "no cloud, no upload" (hero), "No account, no
  server, no audio upload — ever" (Private by design), FAQ "nothing
  is uploaded" (visible + JSON-LD), og:description "No account, no
  cloud", `website/index.html` StoryCam lead "no account, no cloud",
  and the Russian section "без интернета" (no internet) — contradict
  the privacy policy's own disclosures: anonymous PostHog usage
  events and Sentry crash reports in builds that enable them
  (`website/privacy.html` Analytics / Crash reports sections), and
  OpenStreetMap tile + coordinate requests when location is granted
  (Map section). The caption model also downloads once (~160 MB),
  so "no internet" was wrong even for captions.
- `website/privacy.html` "Permissions the app asks for" omitted
  location entirely, although the Map section above it describes
  location use.
- `website/privacy.html` itself had two unscoped absolutes:
  "sideload builds collect nothing" (short version + meta
  description) and "collect no data from anyone" (Children). A
  sideload build with location granted still sends coordinates to
  OpenStreetMap, and the model download exposes an IP address, both
  disclosed elsewhere on the same page — "collect nothing" read
  wider than the page's own facts.

What was already true and stays, now scoped to what it covers:
videos, audio, and captions never leave the phone; captioning runs
on-device; no account; no ads.

## Evidence

- `packages/dual_cameras/example/android/app/src/main/AndroidManifest.xml`
  — CAMERA (line 5), RECORD_AUDIO (6), ACCESS_FINE_LOCATION (8),
  ACCESS_COARSE_LOCATION (9), POST_NOTIFICATIONS (17).
- `packages/dual_cameras/example/lib/map/map_location.dart:66` —
  `Permission.location.request()`; denial leaves recording working
  (privacy Map section: map shows a default area).
- `packages/dual_cameras/example/lib/captions/notification_center.dart:23`
  — `Permission.notification.request`; used for download/caption
  progress notifications with a Stop button.
- `website/privacy.html` (pre-fix) — PostHog anonymous events
  (lines 38–48), OpenStreetMap tiles/coordinates (50–59), Sentry
  crash reports (77–84), caption model download (67–75); sideload
  builds ship with analytics and crash reporting disabled.

## Sweep

Command (run before and after the edit, on the three pages only):

```sh
grep -n -i -E "nothing else|no cloud|no upload|nothing is uploaded|never upload|no server|no account|no internet|offline|never leaves|stays on|on-device|on device|permission|location|notification|posthog|sentry|openstreetmap|anonymous|analytics|crash" \
  website/storycam.html website/index.html website/privacy.html
grep -n -i -E "never|nothing|ever\b|collect|no ads|без |не загруж|не отправ" \
  website/storycam.html website/index.html website/privacy.html
```

Hits that were inaccurate absolutes and are fixed in this PR:

| Page | Hit (pre-fix) | Fix |
| --- | --- | --- |
| storycam.html og:description | "No account, no cloud" | "No account, no ads; videos never upload" |
| storycam.html hero tagline | "No account, no cloud, no upload: your voice never leaves your phone" | "No account, no ads: your videos and voice never leave your phone" |
| storycam.html Private by design | "No account, no server, no audio upload — ever" | Videos/audio never leave; no account, no ads; optional map sends coordinates to OpenStreetMap only if location granted; some builds send anonymous usage events + crash reports; link to privacy.html |
| storycam.html Russian section | "без интернета и без загрузки аудио на сервер" | Audio is not uploaded; Whisper on-phone; captions offline after the one-time model download |
| storycam.html install step 2 | "needs camera and microphone permission — nothing else" | Camera+mic required to record; location (live map/place name) and notifications (download/caption progress + Stop) optional; denying either does not block recording |
| storycam.html FAQ + JSON-LD FAQ | "nothing is uploaded" | Videos/audio never uploaded; optional map + anonymous events in some builds are separate, see privacy policy (linked in visible FAQ) |
| index.html StoryCam lead | "no account, no cloud" | "no account, no ads, and videos never upload" |
| privacy.html meta + short version | "sideload builds collect nothing" | "sideload builds have analytics (and crash reporting) disabled/off" |
| privacy.html Children | "collect no data from anyone" | "send no usage data about anyone" |
| privacy.html Permissions | location missing | Location listed as optional (live map/place name, coordinates to OpenStreetMap only); denying location or notifications does not block recording |

Hits reviewed and kept as accurate (scoped claims, not absolutes):
"no audio leaves the device" / "no audio is uploaded" in the
captions context (JSON-LD description, Russian-captions FAQ);
"never uploaded anywhere by the app" for videos (privacy.html);
"never sends video, audio, captions, file paths, or location" for
analytics events; "never sent to us / stores nothing about it" for
map coordinates; notification Stop wording; on-device captions in
Russian and English throughout. `website/index.html` plugin FAQ
"add camera and microphone permissions in the host app" describes
the plugin integration, not the StoryCam app, and is unchanged.
Blog articles were out of scope and untouched, including their
"offline captions" titles, which describe captioning after the
model download.

Also added: a Privacy policy link in the storycam.html footer
(Project column) — the page previously linked the policy nowhere.

## Rejected alternatives

- **Delete the privacy claims entirely.** Rejected: the scoped
  claims (videos/audio/captions never leave, no account, no ads)
  are true and are the product's actual differentiator; accuracy
  needs scoping, not silence.
- **Keep "no cloud" and define it in a footnote.** Rejected: PostHog
  US servers, Sentry, and OpenStreetMap are clouds by any plain
  reading; a footnote does not fix a false headline.
- **List every permission in the hero.** Rejected: hero keeps the
  short true claim; the full required-vs-optional split belongs in
  install step 2, where the permission prompt actually happens,
  and in the privacy policy.
- **Change app behavior instead (drop location/notifications).**
  Out of scope: both are shipped, optional, and disclosed; the gap
  was copy, not behavior.
- **Rewrite blog articles with the same absolutes.** Out of scope
  for this lever; noted here so a later lever can sweep them.

## Honesty notes

- "Some builds" wording is deliberate: sideload builds ship with
  analytics and crash reporting disabled; the landing page serves
  both Play and APK installs, so it cannot claim either state for
  every reader. The privacy policy carries the per-build detail.
- The install-step copy says denying location/notifications does
  not block recording, matching the privacy Map section and the
  notification fallback (progress shown in-app). It does not claim
  the map works without location — it shows a default area.
- No new capability, rating, download count, or rollout claim was
  introduced; 0.5.28 / staged 20% / 178 countries wording is
  unchanged where it already appeared.
