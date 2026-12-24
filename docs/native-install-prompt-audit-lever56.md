# Native install prompt audit (lever 56)

## Surface

Chrome on Android, on the StoryCam website (`website/storycam.html` hero
and the `#storycam-app` section of `website/index.html`). When Chrome
decides the site is installable and the native app is not installed, it
fires `beforeinstallprompt`; with `prefer_related_applications` and a
Play `related_applications` entry in the web manifest, that prompt
offers the native StoryCam app (`app.storycam`) from Google Play instead
of installing the website as a web app.

## Proven gap

At base main `a17ca07a931c6e9c02a3926a1f500266a423ac26`,
`website/site.webmanifest` (added in lever 48) already carried
`name`/`short_name` `StoryCam`, the 192 and 512 icons (`purpose: any`),
`theme_color`/`background_color` `#0D0B35`, relative `start_url`/`scope`
(`.`), and `display: minimal-ui` — but no `prefer_related_applications`
and no `related_applications`, so Chrome had no pointer from the site to
the Play app. A code search for `beforeinstallprompt` under `website/`
returned zero handlers: even when Chrome offered an install, nothing on
the site captured the event or exposed it as a user action. The only
install path was the primary Google Play CTA link.

## Rejected alternatives

- **Quick Settings tile.** A QS tile is an in-app surface for people who
  already installed StoryCam; it does nothing for a website visitor who
  has not installed yet, and Android guidance reserves tiles for
  frequent, toggle-like actions rather than one-time installs. It also
  overlaps the in-app surfaces already covered by levers 50 and 55.
- **App Links (`assetlinks.json`).** Verified App Links require
  `/.well-known/assetlinks.json` at the host root. The site is a
  subdirectory (`dzianisv.github.io/dual_cameras/`) on a shared
  `github.io` host, so the host root is not ours to publish to. The
  manifest route needs no host-root file.

## Design

- `website/site.webmanifest` — add `"prefer_related_applications": true`
  and one `related_applications` entry (`platform: play`,
  `id: app.storycam`, the Play details URL). All existing fields are
  unchanged; the file stays valid JSON.
- `website/assets/install-prompt.js` — dependency-free IIFE, no
  tracking. It collects `[data-install-prompt]` buttons and returns if
  there are none. On `beforeinstallprompt` it calls `preventDefault()`,
  stashes the event, and unhides the buttons. On click it takes the
  stashed event, clears the stash, hides the buttons, and awaits
  `event.prompt()` and `event.userChoice` inside a try/catch. On
  `appinstalled` it clears the stash and hides the buttons.
- `website/storycam.html` and `website/index.html` — a hidden
  `Install StoryCam` ghost button as the second element of the CTA row
  (after the primary Google Play anchor), a `.btn[hidden] { display:
  none; }` rule so the class `display: inline-flex` does not override
  the `hidden` attribute, and
  `<script src="assets/install-prompt.js" defer></script>` before
  `</body>`. The button only appears when Chrome actually offers the
  prompt; visitors who never trigger it see the page exactly as before.

## Honesty limits

- Captions remain Russian and English only; this lever changes no app
  capability claim.
- Google Play is at 0.5.28 in a staged rollout at 20%; the prompt
  installs whatever Play serves that user, nothing more is claimed.
- Installs through the native prompt carry no install-referrer claim.
  The primary CTA keeps its `utm` referrer, so attributed installs
  still come through that link; prompt installs are unattributed.
- The prompt only fires when Chrome's installability criteria and
  engagement heuristics are met and the app is not already installed.
  No prompt is guaranteed for any given visitor, and no ratings or
  download counts are stated or implied anywhere in this change.

## Verification plan

- `site.webmanifest` parses as valid JSON and carries
  `prefer_related_applications: true` plus the Play
  `related_applications` entry, with all lever-48 fields intact.
- After deploy: the live manifest URL returns the new JSON, the live
  `assets/install-prompt.js` returns 200, and both live pages contain
  the hidden `data-install-prompt` button and the script tag.
- On an Android device with Chrome and StoryCam not installed, visit
  the site until Chrome offers installability, confirm the
  `Install StoryCam` button appears, and confirm tapping it opens the
  native Play install prompt for `app.storycam`; with StoryCam already
  installed, confirm the button stays hidden.
