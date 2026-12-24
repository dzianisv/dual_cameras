# Blog feed audit — lever 58 (issue #139)

Date: 2026-12-23. Main audited: `456074a`. Play: 0.5.28 (vc35) staged 20%.

## Surface

Website blog feed (Atom autodiscovery) — not covered by levers 1–57
(lever 48 favicon/manifest, lever 56 native install prompt; sitemap,
robots.txt, and llms.txt covered earlier).

## Proven gap

The site has 22 blog articles plus the blog hub, but at `456074a`:

- zero feed files in the repo tree (no `feed.xml` / `rss.xml` / `atom.xml`);
- zero `<link rel="alternate" type="application/atom+xml">` autodiscovery
  tags on the live blog hub.

Feed readers and AI agents therefore have no subscription or discovery
path to new guides; the only machine-readable indexes were the sitemap
and llms.txt.

## Fix

- `website/feed.xml`: Atom feed with all 22 articles. Every entry's
  title, summary, URL, language, and date come from that article's own
  BlogPosting JSON-LD (`headline`, `description`, `url`, `inLanguage`,
  `datePublished`) — no invented dates or claims. Feed `<updated>` is
  the newest article date (2026-12-16).
- Autodiscovery `<link rel="alternate" type="application/atom+xml">`
  added to the unified head block (after the manifest link) on the blog
  hub, all 22 articles, `index.html`, and `storycam.html` (25 pages).

Honesty held: captions stated as Russian and English only in the feed
subtitle; no ratings or download counts anywhere in the feed.

## Rejected candidates (evidence)

- Per-app language (`locales_config`): app UI is English-only (no
  localization in `main.dart`); declaring languages would be a no-op
  claim.
- Notification channel name: already named/described
  (`CaptionJobNotifications.kt`, channel "Adding captions").
- Widget picker preview: `previewImage` already set (lever 55).
- Quick Settings tile / App Links: rejected in lever 56.

## Maintenance

When a new article ships, add its entry to `website/feed.xml` (newest
first) and bump the feed `<updated>` to its `datePublished`.
