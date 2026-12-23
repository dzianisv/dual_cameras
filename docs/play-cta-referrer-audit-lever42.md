# Website → Play CTA audit (lever 42, 2026-12-22)

Surface: every Google Play call-to-action on dzianisv.github.io/dual_cameras
(website/ at main 955da36). Not covered by levers 1–41 (root/secondary/
footer/privacy/community/Play-ops/review-prompt/vc35-sync audits checked
version claims and copy, not the CTA link path).

## Audit result

- All 94 Play URLs point at the correct canonical listing
  `https://play.google.com/store/apps/details?id=app.storycam`.
- Every page except privacy.html carries 1–8 Play CTAs (64 anchor CTAs;
  the rest are JSON-LD `installUrl` x24 and llms.txt/llms-full.txt x6).
- Internal links and in-page anchors: clean. Anchor text localized and
  honest (free, captions Russian/English only where stated).
- **Proven gap:** zero CTA carried an install referrer, so installs driven
  by the website are unattributable in Play Console (Ads and referrals /
  utm_source + utm_campaign filters). The Dec 22 funnel grade therefore
  could not attribute the Dec 15–16 SEO/ASO batch.

## Fix

Anchor CTA hrefs only (64 anchors, 26 files) now carry the Play-supported
encoded referrer:

`&referrer=utm_source%3Dwebsite%26utm_medium%3Dcta%26utm_campaign%3D<page-slug>`

(`&` written as `&amp;` in HTML source.) Campaign = page slug
(`home`, `storycam`, `blog-hub`, `latest`, or the article slug), so the
next funnel grade can split website installs by landing page.
JSON-LD `installUrl` and llms canonical URLs stay plain canonical.

Guard for future pages: every new Play CTA anchor must include
`referrer=utm_source%3Dwebsite` with its page slug as utm_campaign;
canonical/metadata URLs stay untagged.

Channels pcqpcq/fluttergems remain held: impressions ~187/day, above the
131–174/day cooling band (funnel grade #139, 2026-12-22).
