# StoryCam funnel-grade checklist — Dec 18+ read

CEO decision 2026-12-16: no new SEO article, no new listing locale until this
read grades the Dec 15–16 lever batch (SEO #6–#22, ASO EN/RU text, slot-3
screenshot, es/pt/hi/id/de locales + localized cards) against the baseline.
Grade first, then decide the next lever. Do not ship a new surface before the
grade is recorded on #139.

## Baseline (parent Console read 2026-12-16 02:45 PST; data through Dec 13
acquisitions / Dec 14 impressions; Last 28 days Nov 18–Dec 15)

| Metric | Baseline | Source / read route |
|---|---|---|
| Installs (lifetime toward #139) | 14 / 100 | Play Console statistics — Console browser route (parent-only; Publisher API has no statistics surface) |
| Impressions (28d) | 4,726, cooling to ~131–174/day | Play Console statistics — Console browser route |
| Store-listing visitors (28d) | 81 | Play Console statistics — Console browser route |
| Store-listing acquisitions (28d) | 12 | Play Console statistics — Console browser route |
| Period conversion | 14.8% | Play Console statistics — Console browser route |
| Reviews | 0 | verify-play-listing workflow (API readback) |
| Listing locales live | 7 (en-US, ru-RU, es-ES, pt-BR, hi-IN, id, de-DE) | verify-play-listing workflow |
| Production track | vc34 (0.5.27) inProgress 0.2 | verify-play-listing workflow |

## Read procedure (on/after 2026-12-18)

1. Play Console statistics read (parent browser route): same Last-28-days
   window definition; record installs, impressions + daily rate, visitors,
   acquisitions, conversion, with the data-through dates Play shows. Play
   statistics lag ~2 days — a read before Dec 18 cannot contain post-lever
   rows for the Dec 16 batch.
2. verify-play-listing run: reviews count, locales, production fraction.
3. Sentry read: vc34 sessions (step-up criteria separate, #176/#182).
4. Record the grade on #139: each metric vs baseline, verdict per surface
   (ASO text / SEO cluster / locales / cards) as moved / flat / cooled, with
   small-n caveat stated where counts are single digits.

## Decision rules after the grade

- Impressions still cooling (daily rate below the 131–174/day baseline band)
  → execute the prepared non-SEO channel (below) before any new SEO/locale.
- Conversion below 14.8% on a larger visitor denominator → listing-surface
  iteration (screenshots/short description) before new traffic surfaces.
- Reviews still 0 with installs up → review-prompt path check (shipped
  v0.5.21/#143) before new discovery spend.

## Prepared non-SEO channel candidate (lever 27)

**pcqpcq/open-source-android-apps** — curated list, 10,670 stars, pushed
2026-12-17, 669 apps. Contribution route: pull request (or their Add App
workflow) adding one row to `categories/multi_media.md` (85 apps) per
CONTRIBUTING.md row format. Free; agent-executable with the gh CLI already in
hand; no new account, password, or payment. Eligibility: dzianisv/dual_cameras
is public and MIT-licensed (LICENSE in repo root), matching the list's
open-source criterion. Honest row text: dual front+back recording, on-device
captions Russian/English only, Play link + repo link; no ratings/downloads
claims. Execute only if the Dec 18 grade shows impressions still cooling;
record the PR URL on #139 either way.

Rejected for now (evidence on #139 history): APKPure/Uptodown/AlternativeTo
(password/Authenticator not in hand), Product Hunt (person-bound), F-Droid
(Sentry/PostHog SDKs), IzzyOnDroid (rejected size/trackers).
