# Releasing Ledge

## Every release
1. Bump `CFBundleShortVersionString` and `CFBundleVersion` in `Resources/Info.plist`.
2. `bash scripts/make-dmg.sh` → `build/Ledge-<version>.dmg`.
3. Create a GitHub release tagged `v<version>` and attach the DMG.
4. Sign every release with the same "Ledge Local Signing" certificate. macOS ties a user's
   Accessibility permission to it: a different certificate means everyone has to grant it again.
   Back up the certificate and its private key (Keychain Access → export as .p12) somewhere safe.

## Google sign-in for the public (one time)

Google Cloud console → APIs & Services → OAuth consent screen (Google Auth Platform):

1. **Branding**
   - App name: Ledge
   - User support email: your email
   - App logo: `Resources/AppIcon.icns` exported as a 120x120 PNG (optional; adding it means the logo is reviewed too)
   - App home page: `https://atharvam2007.github.io/ledge/`
   - Privacy policy: `https://atharvam2007.github.io/ledge/privacy.html`
   - Authorized domain: `atharvam2007.github.io`
   - Developer contact: your email
2. **Domain ownership**: verify `https://atharvam2007.github.io/ledge/` in Google Search Console
   (HTML tag method: paste the `<meta name="google-site-verification" ...>` tag in place of the
   `GOOGLE_SITE_VERIFICATION` comment in `docs/index.html`, push, then click Verify).
3. **Data access** (scopes): `openid`, `.../auth/userinfo.email`, `.../auth/calendar.readonly`. Nothing else.
4. **Audience → Publish app** (Testing → In production). This alone stops sign-ins expiring
   after 7 days. Until verification is approved, up to 100 people can sign in, after clicking
   through Google's "unverified app" screen.
5. **Branding → Information and summary → Verify branding** (must be approved first).
6. **Verification center → Submit for verification**, with:

   Scope justification (calendar.readonly):
   > Ledge is a macOS menu bar utility that shows the user's upcoming calendar events next to the
   > MacBook notch and in a day view. It needs read-only access to the user's calendars and events
   > to list the calendars the user can choose from and to display their events. It never creates,
   > edits or deletes events, so a write scope is not needed, and narrower scopes such as
   > calendar.events.readonly do not include the calendar list the user picks from. Event data is
   > processed only on the user's Mac, kept in memory, and never sent to any server other than Google's.

   Demo video (unlisted YouTube, 1-2 minutes). Show, in order:
   1. The Ledge home page, then the app open on a Mac.
   2. Settings → Add account → Google's consent screen, with the browser's address bar visible
      showing the OAuth client ID, and the scopes listed.
   3. Picking calendars in Settings.
   4. The next event in the notch, and the calendar tab with the day view.
   5. Removing the account in Settings.

   Review for a sensitive scope usually takes a few days to a few weeks. No security assessment
   is needed (that's only for restricted scopes like Gmail).
