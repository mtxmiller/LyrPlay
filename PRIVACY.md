# Privacy Policy for LyrPlay

**Last updated:** December 24, 2026

## Overview

LyrPlay is a player for your own Lyrion Music Server (LMS), on iPhone, iPad, CarPlay and Apple TV. This policy says what the app keeps on your device, what it sends over the network, and what the developer receives.

## What the Developer Collects

The app itself sends nothing to the developer. LyrPlay has no analytics, advertising, tracking or crash-reporting SDK, and it does not send usage data, listening history, device information or diagnostics to the developer.

The developer can receive information in two other ways:

- **From you**, when you choose to send it, for example a diagnostic log you paste into a GitHub issue or an email (see "Diagnostic Logs" below).
- **From Apple.** Apple may give the developer crash reports and usage statistics for the app. Crash reports describe individual crashes and are shared when you have chosen to share analytics with app developers in your device settings. If you use a TestFlight (beta) build, crash data and any feedback you submit are shared with the developer as part of TestFlight. This is run by Apple and controlled by your device settings, not by the app.

## Information Stored on Your Device

- **Settings** (app preferences storage): server addresses and ports, player name, a randomly generated player ID, your app preferences, the last playback position, and on Apple TV your recent searches.
- **Server logins** (Keychain): if your LMS server needs a username and password, they are stored in the device Keychain. They are not synced to iCloud by the app.
- **Offline music** (optional, off by default): if you turn on "Keep Playing Offline", the app downloads copies of the songs coming up in your queue, and their cover art, from your LMS server so playback can continue when the connection drops. They are stored in the app's cache folder and removed as the queue moves on. Turning the setting off removes the saved copies and cover art.
- **Web interface data**: the app shows your server's web interface (Material Skin) in a web view, which keeps its own cache and site data on the device. You can clear it in the app's settings.
- **Diagnostic notes**: a small file of app state changes (for example "loading screen: Retry pressed") from the current and the previous launch. See below.

Deleting the app removes all of this. Keychain items may be kept by iOS after the app is deleted.

## Diagnostic Logs

LyrPlay writes technical log entries to the system log on your device and keeps the small diagnostic notes file described above. Neither is sent anywhere by the app.

In Settings on iPhone and iPad you can copy a diagnostic log to the system clipboard. If you use Apple's Universal Clipboard, the clipboard can also be available on your other Apple devices. The app does not send the log anywhere else; it reaches other people only if you paste it somewhere.

The copied log holds recent log entries from the current run of the app (about the last 30 minutes, not guaranteed to be complete) and the diagnostic notes from this launch and the previous one. It can include your server address, username, player name and ID, track and station names, stream and web addresses, and technical details such as timing values and free storage. Logins that appear in addresses are masked. Read the log before you post it publicly.

## Network Connections

LyrPlay connects to:

- **Your LMS server**, at the address you configure (or the one found on your local network), to stream music, control playback and show your library. The app sends the server what a player and remote control need to send: its player name and ID, playback status and timing, playback commands, search terms and player preferences. If you have set a login for the server, it is sent with these requests. If you set up a backup server, the same applies to it.
- **Your local network**, to find LMS servers (a discovery broadcast).
- **Hosts your LMS server points to.** Cover art and icons for online sources such as radio stations and streaming services can have addresses outside your server, and the server's web interface can load content from other sites. The app fetches these directly, so those hosts see your device's IP address and the request, as with any web image. The app does not attach your LMS login to the cover art and icon requests it sends to these hosts.
- **Apple**, for the optional in-app purchase (see below) and for Siri requests on iPhone and iPad if you enable Siri for LyrPlay.

How your LMS server and its plugins handle data is up to the server and the services you add to it.

## In-App Purchases

The optional icon pack is sold through Apple's App Store (StoreKit), and Apple handles the purchase. The app receives Apple's transaction information for its own product (which product, and whether the purchase is complete, pending or no longer valid) so it can unlock it. It never sees your payment details.

## Third-Party Services

LyrPlay does not integrate with any third-party analytics, advertising or tracking services.

## Children's Privacy

The developer does not collect personal information through the app, from children or anyone else.

## Changes to This Policy

We may update this privacy policy from time to time. Any changes will be posted in this document in the LyrPlay GitHub repository.

## Contact

If you have questions about this privacy policy, please open an issue at:
https://github.com/mtxmiller/LyrPlay/issues

---

**Repository:** https://github.com/mtxmiller/LyrPlay  
**Support:** https://github.com/mtxmiller/LyrPlay/issues
