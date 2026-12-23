# Website 404 audit — lever 46 (issue #139)

Date: 2026-12-23. Lead agent 0d90d125.

## Surface

The website 404 page. Not covered by levers 1–45: code search for
`404` in dzianisv/dual_cameras returned 0 results, and no
`website/404.html` existed.

## Proven gap (live-verified 2026-12-23)

`GET https://dzianisv.github.io/dual_cameras/no-such-page-lever46`
returned HTTP 404 with the default GitHub Pages body ("Page not
found · GitHub Pages"): no StoryCam branding, no Play install path,
no link home. Any mistyped, old, or shared broken link dead-ended
with zero conversion path — the one website surface lever 42's CTA
audit could not tag, because the page was not ours.

## Fix

`website/404.html`. `.github/workflows/deploy-website.yml` uploads
`website/` as the Pages artifact root, so this file serves as the
custom 404 for the whole site. Contents:

- Honest one-liner: front + back at once, filters, on-device
  captions in Russian and English, free, no ads, no watermark.
- Play CTA with the lever 42 referrer scheme:
  `utm_source=website&utm_medium=cta&utm_campaign=404`, so
  404-driven installs are attributable in Play Console.
- Absolute-path links (`/dual_cameras/...`) to About, Guides, Home —
  a 404 is served at arbitrary depth, so relative links would break.
- `robots: noindex, follow`; no invented ratings or download counts.

## Guard for future pages

Any new website page keeps the lever 42 rule (anchor CTAs carry the
referrer, JSON-LD `installUrl` stays plain). The 404 page is the
catch-all: if the site ever moves off the `/dual_cameras/` path,
update its absolute links in the same change.
