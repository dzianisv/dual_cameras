# Launcher icon audit (lever 47)

Date: 2026-12-23. Issue: #139 (first 100 installs).

## Audited, no gap

- Open Graph / Twitter meta: present on root, storycam.html, blog hub and
  articles (og:title/description/image, twitter:card summary_large_image).
- sitemap.xml: 26 URLs — root, blog hub, all 22 articles, storycam.html,
  privacy.html. robots.txt allows all crawlers incl. AI bots, links sitemap.
- Blog hub links all 22 articles; canonical + hreflang present on sampled
  EN/RU/DE articles.
- Captions-ready notification tap opens the app (content intent + auto-cancel).
- latest.html points at v0.5.28 with a Play CTA (referrer-tagged, lever 42).
- Public Play page: "10+ Downloads", category Video Players & Editors
  (settles the Photography-vs-Video category question), Everyone, no ads label.

## Proven gap

The launcher icon shipped only legacy `mipmap-*/ic_launcher.png` bitmaps:
no `mipmap-anydpi-v26` adaptive icon, no `android:roundIcon`, no monochrome
themed icon. Modern launchers mask/scale the legacy bitmap (often small or
boxed) and themed-icon mode has nothing to tint.

## Fix

Adaptive icon generated from the existing 512px art
(`docs/play-assets/storycam-icon-512.png`): background color sampled from the
art corners (#0D0B35), foreground art scaled to 76% so the gradient frame and
person inset stay inside the adaptive safe zone under circle/squircle masks,
monochrome silhouette from pixels far from the background color. Legacy PNGs
unchanged for API < 26. Manifest gains `android:roundIcon`.

Ships in the next release cut after 0.5.28. Guard for future icon changes:
regenerate foreground/monochrome from the new art and re-check circle-mask
preview before shipping.
