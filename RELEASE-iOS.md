# Releasing YourBeat on the App Store

YourBeat is published by **Stubborn Goat Studios LLC**. No Mac is needed: GitHub Actions builds, signs and uploads the app (`.github/workflows/ios-release.yml`). The sideload build (`ios.yml`, `INSTALL-iOS.md`) is unchanged and keeps working alongside it.

## One-time setup (after Apple approves the developer enrollment)

### 1. Make an App Store Connect API key
1. Sign in at [appstoreconnect.apple.com](https://appstoreconnect.apple.com) → **Users and Access** → **Integrations** → **App Store Connect API** → **Team Keys**.
2. Click **+**. Name it `GitHub Actions`, role **Admin**, then **Generate**.
   Admin is needed because signing is cloud-managed: Xcode creates the certificates and profiles itself, and only Admin keys may do that.
3. Note the **Key ID** and the **Issuer ID** (above the list), and **Download API Key**. The `.p8` file can be downloaded once only.

### 2. Find the Team ID
[developer.apple.com/account](https://developer.apple.com/account) → **Membership details** → **Team ID** (10 characters).

### 3. Add four repository secrets
GitHub → this repository → **Settings** → **Secrets and variables** → **Actions** → **New repository secret**:

| Name | Value |
|---|---|
| `ASC_KEY_ID` | the Key ID |
| `ASC_ISSUER_ID` | the Issuer ID |
| `ASC_KEY_P8` | the whole text of the `.p8` file, including the BEGIN and END lines |
| `APPLE_TEAM_ID` | the Team ID |

Then delete the `.p8` from Downloads. GitHub holds the only copy you need, and a new key can always be made.

### 4. Create the app in App Store Connect
**Apps** → **+** → **New App**:
- Platforms: **iOS**
- Name: **YourBeat: Practice Any Song** ("YourBeat" alone was taken). Created 2026-12-23, Apple ID 6851475953.
- Primary language: English (U.S.)
- Bundle ID: **app.yourbeat.YourBeat**. If it isn't in the list yet, run the release workflow once first: automatic signing registers it.
- SKU: `yourbeat-ios`
- User access: Full access

## Each release
1. Raise `MARKETING_VERSION` in `ios/project.yml` when the version changes (it starts at `1.0`, which must match the version on the App Store tab). The build number is set by the workflow (100 + run number) and always goes up.
2. GitHub → **Actions** → **iOS release (App Store Connect)** → **Run workflow**, or push a tag named `ios-release-<version>-<n>`.
3. About 10–30 minutes after it finishes, the build appears under the app's **TestFlight** tab. Install it with the TestFlight app on your iPhone and check it.
4. On the app's **App Store** tab, pick that build, fill in what's new, and **Add for Review**.

## The App Store listing (first submission)

| Field | What to enter |
|---|---|
| Privacy Policy URL | https://stubborngoat.dev/yourbeat/privacy |
| Support URL | https://stubborngoat.dev/yourbeat/support |
| Category | Music (secondary: Education) |
| App Privacy | **Data Not Collected**. Songs, stems, lyrics and scores stay on the device; the only network requests download the separation and lyrics models. |
| Age rating | Answer the questionnaire; nothing in the app itself is mature. Lyrics come from the user's own songs. |
| Encryption | Already answered in the app (`ITSAppUsesNonExemptEncryption = NO`), so App Store Connect won't ask. |
| Screenshots | 6.9" iPhone and 13" iPad are required. The `ios.yml` screenshot job makes iPhone ones from demo songs; the demo songs are invented, so no real artists appear. |
| Copyright | 2026 Stubborn Goat Studios LLC |

**EU storefronts:** Apple asks whether you are a trader under the EU Digital Services Act. A business is, and Apple then shows its address, phone and email on the EU App Store pages. Until there is a business address and phone that aren't a home, leave the EU countries out under **Pricing and Availability**.

## Things App Review may notice
- Game Center is not in the app yet. Add it once the developer account exists, and don't mention leaderboards with other players in the listing until it ships.
- Models download on first use from this repository's releases: the separation model (about 250 MB, `models-v1`) and, only if the user writes lyrics with Whisper, the lyrics model (about 900 MB, `whisper-v1`), or the larger one if they choose Cohere in Settings (about 1.4 GB, `cohere-v1`, Cohere Transcribe 2.0, Apache 2.0). They are data, not code, so that's allowed; say in the review notes that they need Wi-Fi.
- **Before the public release: replace or license the separation model.** The Demucs code is MIT, but its author says the trained weights are not covered by it and are "provided only for scientific purposes" (facebookresearch/demucs issue 327).
- **Background audio** (`UIBackgroundModes: audio`) is used for playback. Reviewers check that audio keeps playing when the app is in the background.

## If the release workflow fails
- **Missing repository secrets**: step 3 above.
- **No profiles / cloud signing permission**: the API key isn't Admin. Make a new key with the Admin role and replace `ASC_KEY_ID`, `ASC_ISSUER_ID` and `ASC_KEY_P8`.
- **No app record / bundle ID**: step 4 above.
- **Build number already used**: rerun the workflow; each run gets a new number.
