# Play-ops docs audit — lever 38 (2026-12-17, issue #139)

Non-SEO surface audit; no new SEO article/locale/listing change;
pcqpcq + fluttergems execution held for the Dec 18+ funnel grade.
Funnel: 14/100 installs (Dec 16 Console read), discovery binding.

Checked clean: `website/latest.html` (points at v0.5.27 APK, Play link
present), `website/robots.txt`, `.github/ISSUE_TEMPLATE/feature_request.md`,
`.github/ISSUE_TEMPLATE/config.yml`, `docs/play-listing.md` (current at
0.5.27), `docs/play-assets/README.md` (current bundle 2026-12-16-localized).

Proven stale, fixed in this PR:
- `docs/play-readiness.md` — "not ready to submit", "sideload-only
  build (v0.5.9, debug-signed)", Den-only gates. App is live on Play,
  0.5.27 staged 20%. Superseded banner added; history kept.
- `docs/play-data-safety.md` — DRAFT, "Den answers the form", "no
  Sentry DSN, no PostHog key" / collects-no-data answer. Shipped build
  has Sentry build-enabled and PostHog keyed since 0.5.17; reusing the
  draft would produce wrong form answers. Superseded banner added.
- `docs/aso-keywords.md` — "on-device multilingual captions"; captions
  are Russian and English only. Corrected inline.
