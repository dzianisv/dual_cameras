# Lever 35 — storycam.html footer audit (2026-12-17)

Bounded non-SEO surface audit at main 220a890: meta/OG/Twitter/JSON-LD/canonical/favicon
on website root, storycam.html, privacy.html, blog hub, plus latest.html and internal links.
Surfaces already covered by levers 27–34 (website secondary pages, llms, sitemap, GitHub
repo/releases, Play listing) were not repeated. No new SEO article/locale/listing change
(CEO decision 2026-12-16); pcqpcq + fluttergems execution held for the Dec 18+ funnel grade.

## Clean

- storycam.html and blog hub: meta/OG/Twitter/JSON-LD current (version 0.5.27, captions
  Russian/English only, Play installUrl, no aggregateRating/download claims). Root index.html:
  meta/OG/Twitter/JSON-LD current for the plugin (no installUrl; StoryCam section links Play).
  privacy.html: title/description/canonical only — no OG/Twitter/JSON-LD/favicon, which is
  acceptable for a policy page; its description is current.
- og:image assets exist: assets/banner.png (root), assets/demo-back-primary.jpg (storycam.html).
- Canonicals correct on root, storycam.html, privacy.html, blog hub.
- latest.html redirects to the v0.5.27 APK and links Google Play.
- Root JSON-LD softwareVersion 0.1.2 is the legacy plugin version (known, no action).
- IndexNow key file present at website root; nominatim.json is a config flag, harmless.
- index.html has no blog links (plugin page) — nothing stale there.

## Stale, fixed in this PR

- storycam.html footer: "All guides (English, Russian, Spanish, Portuguese, Indonesian,
  Hindi)" omitted German, the 7th guide language since the German how-to (lever 26).
  Lever 34 fixed the same omission in llms/hub/articles and missed this list.
- Footer guide list had 18 article links; 22 articles exist. Missing: short-form
  TikTok/Reels/Shorts, compatibility check, map overlay, German how-to. Added with
  their exact blog-hub titles (German entry tagged (DE), matching the footer pattern).

## Guard

When a blog article ships, update the storycam.html footer list and its language list
in the same PR. Check: `grep -c 'href="blog/' website/storycam.html` should equal
articles + 2 (hub link + nav Story link).
