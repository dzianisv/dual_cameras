# Lever 69 — Play listing contact-details audit (design)

Date: 2026-12-24. Issue: #139 (first 100 installs). Main at audit:
`b3af4b1`. Play production: 0.5.28 (vc35) staged 20%.

## Surface and criterion

The Play listing's contact details — contact email, contact
website, contact phone, default language (`edits.details` in the
Android Publisher API) — plus each locale listing's promo-video
presence (`listings[].video`).

Criterion: contact email/website are shown on the Play listing at
the trust-check moment before install, and Play requires a
working contact email for every app. A missing or stale contact
email/website is a support dead end for exactly the users most
likely to report the bugs and leave the reviews this project
needs (reviews are still 0). This is a conversion/trust surface,
not SEO.

## Proven gap

At main `b3af4b1` no tool has ever read these fields back:

- `tools/verify_play_listing.py` reads listings text
  (title/short/full lengths), phone screenshots, icon +
  featureGraphic per locale (lever 68), the production track,
  and reviews. It never calls `edits.details().get`, and the
  listings loop never prints the `video` field.
- `tools/update_play_listing.py` only calls
  `edits.listings().update`; it cannot read or set contact
  details either.

So whether the live listing carries a correct contact email and
website is currently unverified — the same verification-gap
shape lever 68 closed for icon/feature graphic.

## Rejected candidates (evidence)

- minSdk device coverage: `minSdk = flutter.minSdkVersion`
  (Flutter default) in
  `packages/dual_cameras/example/android/app/build.gradle.kts`;
  lowering below the Flutter default is unsupported. No gap.
- Promo-video upload: needs a YouTube account route we do not
  hold; read presence only, do not attempt upload.
- Play tags and the data-safety form: not exposed by the
  Android Publisher API; cannot verify or fix via the service
  account route. Out of scope.

## Design

Extend `tools/verify_play_listing.py`, following the lever 68
pattern exactly (informational readback, exit-code contract
unchanged: exit 0/4 still governed by screenshot sha1 order,
exit 3 on API error, exit 2 on missing env/cards):

1. Inside the existing read-only edit (inserted, always
   discarded, never committed), after the production-track
   block (Stage 2 condition, PR comment 8038076036: an
   HttpError here must not suppress gating evidence), call
   `service.edits().details().get(packageName, editId)` and
   print a `CONTACT DETAILS` block: `contactEmail`,
   `contactPhone`, `contactWebsite`, `defaultLanguage`
   (empty string when absent, so absence is visible, not
   silent).
2. In the listings loop, append `video=<url or ->` per locale
   so promo-video presence is read back too.
3. Update the module docstring flow description to name the
   new reads.
4. No workflow change: `verify-play-listing.yml` already
   dispatches the script with the service-account secret.

Then dispatch `verify-play-listing.yml` on the PR branch to
read the live values before merge, and again on main after
merge as live proof.

## Fix path if values are wrong

If the readback shows a missing/stale contact email or website,
extend `tools/update_play_listing.py` with a details update and
run it before merging this lever. Binding Stage 2 conditions
(PR comment 8038076036): `edits.details().update` is a
full-body PUT, so the update must GET-merge-preserve
`contactPhone`/`defaultLanguage` (naming only email+website
would clear them); and `update-play-listing.yml` unconditionally
re-pushes all 7 locales, so a contact-only fix needs a gated
details-only path, not the existing workflow route. Same
preservation hazard noted for listings bodies omitting `video`:
if the readback shows a promo video, the next text update must
preserve it. Correct values: contact email
`vibeteaichnologies@gmail.com` (the Play Console account) and
contact website `https://dzianisv.github.io/dual_cameras/`
(the live landing page). If the live values are already
correct, no write happens and the lever settles as verified
with permanent readback in tooling.

## Honesty constraints

Captions Russian/English only; no invented ratings/downloads;
Play state stated as 0.5.28 staged 20%. No SEO article/locale;
pcqpcq/fluttergems channels stay held (Total impressions
~188/day, above the 131–174/day cooling band). Tools/docs
only — no app code, no release cut; test-count delta 0.

## Live readback (2026-12-24)

Verify run 51616314155 on the PR branch (head `8ce0fb6`),
SUCCESS. Live values:

- `contactEmail: 'vibeteaichnologies@gmail.com'` — correct.
- `contactPhone: ''` — empty (optional, left as is).
- `contactWebsite: ''` — **empty: proven gap.** The listing
  shows no website link at the trust-check moment.
- `defaultLanguage: 'en-US'` — correct.
- Promo video: absent in all 7 locales (`video=-`).
- Same run: screenshots match bundle in 7 locales, production
  0.5.28 vc35 inProgress userFraction 0.2, reviews 0.

Fix executed under the Stage 2 binding conditions:
`tools/update_play_listing.py --details-only
--contact-website https://dzianisv.github.io/dual_cameras/`
(GET-merge-preserve of email/phone/defaultLanguage, validate,
commit, readback asserting website set and other fields
unchanged), dispatched via the gated `mode=details` input on
`update-play-listing.yml` (default `listings` behavior
unchanged). Readback result recorded in the verdict comment
on #139.
