# starwindow-ci

CI for the Starwindow iPhone app. The app source is private (`pavlov65-ship-it/starwindow`); this repo only holds
the build scripts, so GitHub's standard macOS runners stay free (they are free on public repos only).

- `sim.yml` (manual): simulator build + screenshots (`mode` iphone | duo | all | build).
- `testflight.yml` (manual): signed build → TestFlight, internal testing only. Nothing is submitted for review.
  Input `beta` (default false) compiles the app with `STARWINDOW_BETA`: Settings › Diagnostics gets a «Pro (test)» switch,
  because a TestFlight purchase needs the owner's Apple ID password. The log says `beta: ON`. **A beta build must never be
  submitted to App Review / the App Store**: a release upload runs with `beta` false. The app never decides this from the
  sandbox receipt or AppTransaction (App Review also runs in the sandbox).
- Secrets: `STARWINDOW_KEY` (read-only deploy key of the app repo), `DIST_P12_BASE64`, `DIST_P12_PASSWORD`,
  `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_API_KEY_P8`.
- Logs are public: scripts never print secrets or source; failed builds show error lines only.

Scripts were copied from duo-ci on 2026-12-08 and are maintained here on their own. `ci/duo-kit` is MIT (see its LICENSE).
