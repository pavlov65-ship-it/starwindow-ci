# starwindow-ci

CI for the Starwindow iPhone app. The app source is private (`pavlov65-ship-it/starwindow`); this repo only holds
the build scripts, so GitHub's standard macOS runners stay free (they are free on public repos only).

- `sim.yml` (manual): simulator build + screenshots (`mode` iphone | duo | all | build).
- `testflight.yml` (manual): signed build → TestFlight, internal testing only. Nothing is submitted for review.
- Secrets: `STARWINDOW_KEY` (read-only deploy key of the app repo), `DIST_P12_BASE64`, `DIST_P12_PASSWORD`,
  `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_API_KEY_P8`.
- Logs are public: scripts never print secrets or source; failed builds show error lines only.

Scripts were copied from duo-ci on 2026-12-08 and are maintained here on their own. `ci/duo-kit` is MIT (see its LICENSE).
