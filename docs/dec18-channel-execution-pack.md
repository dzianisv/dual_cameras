# Dec 18 channel execution pack — held non-SEO channels (lever 33)

Prepared 2026-12-17 under the CEO decision of 2026-12-16: no new SEO
article, no new listing locale, and no channel execution until the Dec 18+
funnel read grades the Dec 15–16 batch against the 14/100 baseline
(`docs/funnel-grade-checklist-2026-12-18.md`). Levers 27–28 prepared the
two channels; lever 29 dry-ran the grade read route; levers 30–32 fixed
the GitHub repo, Releases, and website-root surfaces those submissions
link to. This pack re-verifies both channels live and freezes the exact
submission rows so execution after the grade takes minutes, not a new
research pass. **Do not execute before the Dec 18+ grade is recorded on
#139.** If impressions recovered, hold both and re-grade at the next read.

## Re-verification (2026-12-17, GitHub API)

### 1. pcqpcq/open-source-android-apps (execute first if cooling)

- 10,670 stars, not archived, pushed 2026-12-17T10:03Z.
- Intake is live today: PR #665 merged 2026-12-17T10:00Z, PR #664
  "Add Ondune to Multi-Media apps" merged 2026-12-17T06:16Z. Routes:
  pull request, or their Add App workflow (`.github/workflows/add-app.yml`).
- Not yet listed: code search in that repo returns 0 hits for both
  `StoryCam` and `dual_cameras`.
- `categories/multi_media.md` now has 87 app rows (85 at lever 27 — the
  list is growing; re-check neighbours at execution). Sorted
  alphabetically; StoryCam's slot today is after **StickerCamera** and
  before **StreamsPlayer**.
- Eligibility: dzianisv/dual_cameras is public, MIT-licensed, Dart
  (Flutter) — matches the open-source criterion. Free; gh CLI in hand;
  no new account, password, or payment.

Exact row (their column format: App Name | Description | Language |
License | Stars | Download; star count re-read at execution, 0 today):

```markdown
| [**StoryCam**](https://github.com/dzianisv/dual_cameras) | Record front and back cameras at the same time, with on-device captions (Russian/English only), filters, and a live map overlay. Free, no ads, no watermark. | `Dart` | `MIT` | 0 | [![Google Play](https://upload.wikimedia.org/wikipedia/commons/7/78/Google_Play_Store_badge_EN.svg)](https://play.google.com/store/apps/details?id=app.storycam) |
```

### 2. fluttergems/awesome-open-source-flutter-apps (same week)

- 3,215 stars, not archived. Add-app intake open: newest open issues
  #842/#841 "Add Listenjar to Music" (2026-12-12), #840–#838 (2026-12-10).
- Not yet listed: code search returns 0 hits for `StoryCam` and
  `dual_cameras`.
- `### Photo & Video` in README.md: 20 rows, slot after **Snap Saver**,
  before **Yaga** (unchanged since lever 28; re-check at execution).
- Full issue text and sequence: `docs/non-seo-channel-pack-fluttergems.md`
  (issue first, then star/fork/PR — do not skip the issue step).

Exact row (their column format: Project | Repo | Description):

```markdown
| StoryCam | [Link](https://github.com/dzianisv/dual_cameras) | Record front and back cameras simultaneously, with on-device captions (Russian/English only), filters, and a live map overlay. On Google Play (app.storycam), free, no ads, no watermark. |
```

## Execution sequence (only after the Dec 18+ grade)

1. Grade recorded on #139 per the checklist; decision rule met
   (impressions still cooling below the 131–174/day baseline band).
2. Re-run the two code searches (must still be 0) and re-check both
   alphabetical slots; update the pcqpcq star count.
3. pcqpcq first: fork, add the exact row, PR titled
   "Add StoryCam to Multi-Media apps". Record the PR URL on #139.
4. fluttergems same week: issue "Add StoryCam to Photo & Video" with the
   lever-28 body, wait for assignment/labels, then fork + row + PR
   referencing the issue. Record issue/PR URLs on #139.
5. Either channel stale after 14 days: one polite ping, then record the
   outcome on #139 either way (merged, rejected, or stale).

## Honesty constraints (both submissions)

- Captions are Russian/English only — stated in both rows.
- No ratings, download counts, or model-compatibility claims.
- Version state if mentioned anywhere: Google Play 0.5.27, staged
  rollout at 20% (re-check the fraction at execution; it may have
  stepped up).
- Free, no ads, no watermark — true today; re-check before submitting.
