# Mobile production releases

Push to android for Google Play or ios for App Store review with automatic release.
Branch creation only runs checks. Never push a test commit to a configured release branch.
Merge main into the desired branch to release its changes. Keep the workflow and
Fastfile on both branches. Changes to main alone do not publish.

## One-time setup

In GitHub Settings > Environments create android and ios, each restricted to
its matching branch. Limit pushes and workflow edits to trusted maintainers.
Use environment secrets, especially since the repository is public. No required
reviewers are needed for unattended deployment.

Both environments require CLIENT_ENV (multiline public Flutter config with
API_BASE_URL=https://attendance.mano.co.in/api and any public client keys)
and FIREBASE_BASE64 (base64 of the platform Firebase file below). The app
bundles these values. Exclude passwords, mail tokens and server keys.
For binary files use [Convert]::ToBase64String([IO.File]::ReadAllBytes((Resolve-Path .\file))) | Set-Clipboard
in PowerShell and paste directly into the matching GitHub secret.

### android

- FIREBASE_BASE64 from android/app/google-services.json
- ANDROID_KEYSTORE_BASE64 from the existing Play upload keystore
- ANDROID_KEY_PROPERTIES containing keyAlias, keyPassword and storePassword
  as separate Java properties lines from android/key.properties. Omit storeFile.
- PLAY_JSON raw service account JSON with Android Publisher API enabled
  and production release permission for co.mano.attendance.
- Use standard publishing in Play Console for automatic publication after review.

### ios

- FIREBASE_BASE64 from ios/Runner/GoogleService-Info.plist
- IOS_P12_BASE64 and IOS_P12_PASSWORD for the Apple Distribution certificate and private key
- IOS_PROFILE_BASE64 for the matching App Store distribution mobileprovision
  for team 9MHB422YK4 and co.in.attendance.manoattendance
- ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_BASE64 (base64 of the App Store Connect
  team API key .p8 with App Manager access)
- Set environment variable RELEASE_NOTES to accurate update text and APP_LOCALE
  to the listing locale (defaults to en-US). Update notes when needed.

## Before enabling production

Use existing store listings with agreements, privacy, compliance, review details
and first release setup complete. Verify no conflicting submission is pending.
Both branches share a workflow run counter. Build number = BUILD_OFFSET (environment
variable, default 26) + run number. Set offset at least as high as the largest
existing store build. Marketing version adds the run number to the pubspec patch
(e.g. 1.4.0 and run 3 gives 1.4.3). Keep the base version nondecreasing.
Skipped numbers are expected. Re-running a job reuses its version. After an
accepted upload, use a fresh push for a new binary. Check Actions logs and
store status separately. Store review and rejections remain outside CI.

Include [checks only] in the pushed tip commit message to run checks without publishing.
