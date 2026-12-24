# Privacy Policy for LyrPlay

**Last updated:** December 24, 2026

## Overview

LyrPlay is a player for your own Lyrion Music Server (LMS), on iPhone, iPad, CarPlay and Apple TV. This policy says what the app keeps on your device, what it sends over the network, and what the developer receives.

## What the Developer Collects

Nothing. LyrPlay has no analytics, advertising, tracking or crash-reporting SDK, and it does not send usage data, listening history, device information or diagnostics to the developer.

The developer only sees what you choose to send yourself, for example a diagnostic log you paste into a GitHub issue or an email (see "Diagnostic Logs" below).

Apple may share aggregated, anonymous App Store and crash statistics with the developer if you have opted in to sharing them in your device settings. That is controlled by Apple and by you, not by the app.

## Information Stored on Your Device

- **Settings** (app preferences storage): server addresses and ports, player name, a randomly generated player ID, your app preferences, the last playback position, and on Apple TV your recent searches.
- **Server logins** (Keychain): if your LMS server needs a username and password, they are stored in the device Keychain. They are not synced to iCloud by the app.
- **Offline music** (optional, off by default): if you turn on "Keep Playing Offline", the app downloads copies of the songs coming up in your queue, and their cover art, from your LMS server so playback can continue when the connection drops. They are stored in the app's cache folder, removed as the queue moves on, and deleted when you turn the setting off.
- **Web interface data**: the app shows your server's web interface (Material Skin) in a web view, which keeps its own cache and site data on the device. You can clear it in the app's settings.
- **Diagnostic notes**: a small file of app state changes (for example "loading screen: Retry pressed") from the current and the previous launch. See below.

Deleting the app removes all of this. Keychain items may be kept by iOS after the app is deleted.

## Diagnostic Logs

LyrPlay writes technical log entries to the system log on your device and keeps the small diagnostic notes file described above. Neither is sent anywhere by the app.

In Settings you can copy a diagnostic log (the last 30 minutes of the app's log entries, plus the notes file) to the clipboard. It is shared only if you paste it somewhere. The log can contain your server address, player name, track titles and technical details such as timing values and free storage, so read it before you post it publicly.

## Network Connections

LyrPlay connects to:

- **Your LMS server**, at the address you configure (or the one found on your local network), to stream music, control playback and show your library. The app sends the server what a player needs to send: its player name and ID, playback status and timing, and your login if the server asks for one. If you set up a backup server, the same applies to it.
- **Your local network**, to find LMS servers (a discovery broadcast).
- **Hosts your LMS server points to.** Cover art and icons for online sources such as radio stations and streaming plugins can have addresses outside your server, and the server's web interface can load content from other sites. The app fetches these directly, so those hosts see your IP address, as with any web request.
- **Apple**, for the optional in-app purchase (see below) and for Siri requests on iPhone and iPad if you enable Siri for LyrPlay.

How your LMS server and its plugins handle data is up to the server and the services you add to it.

## In-App Purchases

The optional icon pack is sold through Apple's App Store (StoreKit). Apple processes the payment; LyrPlay only learns whether the purchase is owned, and never sees your payment details.

## Third-Party Services

LyrPlay does not integrate with any third-party analytics, advertising or tracking services.

## Children's Privacy

LyrPlay does not collect information from users of any age.

## Changes to This Policy

We may update this privacy policy from time to time. Any changes will be posted in this document in the LyrPlay GitHub repository.

## Contact

If you have questions about this privacy policy, please open an issue at:
https://github.com/mtxmiller/LyrPlay/issues

---

**Repository:** https://github.com/mtxmiller/LyrPlay  
**Support:** https://github.com/mtxmiller/LyrPlay/issues
