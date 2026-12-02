# Play cards 2026-12-02 — critic record

Set: 5 cards EN + 5 RU, 1080x1920. Slots 1/2/4 rebuilt (the live
listing showed the emulator synthetic test pattern there); slots
3/5 refreshed for set consistency.

Method: preview content is the app's own real demo output frame
(demo-back-primary.jpg, public on the StoryCam site). Map circle,
place pill and OSM attribution are cropped from a genuine emulator
capture taken with a Sierra Nevada geo fix (CI run 46810248909,
branch screenshots/sierra-geo) so map, pill and alpine scene
cohere. Test Lab was rejected as a capture route on evidence: the
lab device's cameras see darkness (verify-ftl/frames/f25.jpg).
UI chrome (header, filter row, lens pill, record controls, status
text, bottom menu) is drawn at geometry measured from the genuine
captures (record center 0.824 of content height; menu band 0.941).

## Independent critic v1 — FAIL (fixable), 6 must-fixes
1. OSM attribution dropped by the pill crop.
2. Place/scene contradiction (Mendocino pill over alpine scene).
3. Moody selected in slots 1/2 but graded only in slot 4.
4. Slot 2 menu covered the filter row and duplicated slot 5's story.
5. Lower control cluster ~6-9% too low; status text crossed the ring.
6. Bottom-menu enabled/disabled styling flattened; lens pill missing;
   unselected filter labels too bright; map-circle outline ring added.

## v2 fixes
1. Pill crop extended to include "© OpenStreetMap contributors".
2. Sierra geo-fix re-capture: pill "Yosemite Village, California",
   map shows Northside Drive + trails.
3. Slot 1 Moody+warm grade; slot 2 Original ungraded (genuine launch
   state); slot 4 Vice City+its grade.
4. Slot 2 rebuilt as map-hero idle state, no menu.
5. Geometry to genuine fractions; status text clear of the ring.
6. Menu Map/Rear/Settings bright, Front/Captions faint (measured
   255/103/255/104/255 vs genuine 255/98/255/98/255); lens pill "1"
   restored; label alpha subdued; outline ring removed.

## Delta critic v2 — PASS, verdict: upload
All six fixes verified by measurement; thumbnail strips read
clearly; RU text correct. Residual note acted on: slots 3/5
backgrounds refreshed to the Sierra map/pill under the measured
0.30 scrim so the set is consistent (Yosemite everywhere).

Generators: build_screens_20261202.py, refresh_sheets_20261202.py,
build_cards_20261202.py (workspace play-cards/).
