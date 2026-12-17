# Website root version surface (lever 32, 2026-12-17)

Problem found 2026-12-17 on origin/main 08811cc: `website/index.html`
(the site root, linked from the GitHub repo homepage and the prepared
pcqpcq/fluttergems submissions) said "version 0.5.26 rolling out".
Play production is 0.5.27 (vc34), staged rollout at 20% since
2026-12-16T11:29Z; 0.5.26 (vc33) was superseded the same day.
A grep of `website/` excluding `daily-report/` and `blog/` showed
this was the only stale 0.5.2x claim: `storycam.html`, the blog
JSON-LD `softwareVersion` fields, and `latest.html` already say
0.5.27.

Fix: root install line now reads "version 0.5.27, staged rollout
at 20%". Captions Russian/English only was already stated on the
root; no ratings/downloads claims added.

Release-checklist guard (every version bump / rollout step-up):
run `git grep -n "0\.5\." -- website ':!website/daily-report'`
and confirm every version claim matches the Play production state
(version + staged percentage) before calling the release done.
