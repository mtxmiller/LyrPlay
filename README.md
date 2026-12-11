# LyrPlay

<img width="2880" height="1100" alt="image" src="https://github.com/user-attachments/assets/eb77fa7f-3e40-4d72-af53-4840fa07e22b" />



A Squeezebox player that turns your iPhone, iPad or Apple TV into a high-quality network audio player for Lyrion Media Server (LMS).

---

## Features

- **Gapless Playback** - True gapless transitions between tracks using BASS push streams
- **Native FLAC / Opus Support** - High-quality lossless or efficiently compressed audio streaming with native decoding
- **Material Web Interface** - Embedded Material skin for full LMS control
- **Background Audio** - Continuous playback with lock screen integration and position recovery
- **Keep Playing Offline** *(1.7.9)* - Saves the next songs in your queue on the phone and plays them from there, so music keeps going through dead spots and the server picks up where you are. Settings → Offline: Off, On Wi-Fi or Always, with Download Ahead up to 120 minutes. Library music only, not radio
- **Rides Out Network Drops** *(1.7.9)* - A short drop no longer restarts the song; on a slow link the stream rebuffers instead of chopping, and saved-song downloads wait while the stream catches up
- **Interruption Handling** - Smart pause/resume for phone calls and other app interruptions
- **Server Discovery** - Automatic LMS server detection with failover support
- **iOS Optimized** - Native SwiftUI app with BASS-managed audio sessions
- **Custom CarPlay Interface** - Native CarPlay interface with album browsing, track lists, playback controls, Hits, and Go to Artist
- **Siri Voice Commands** - "Hey Siri, play [artist/album/song] on LyrPlay" with automatic LMS search
- **Player Synchronization** - Sync playback across multiple LMS players
- **HTTP Authentication** - Support for password-protected LMS servers
- **HTTPS** *(1.7.9)* - Works with HTTPS-only setups such as a reverse proxy in front of LMS (contributed by [@magicus](https://github.com/magicus))
- **DSD Playback** *(1.8.2, Apple TV 1.1)* - DSF and DFF files play with the Lossless (FLAC) or Lossless (WAV) format setting. LyrPlay converts them to PCM (88.2 kHz) on the device. On iPhone and iPad, Settings → Audio → DSD Gain adds 6 dB for quiet SACD music
- **Native Sample Rate Output for USB DACs** - Switches the DAC to each track's sample rate (no resampling). For an unaltered signal, turn on Fixed Output and set ReplayGain to Off in Settings → Audio, and control volume on your DAC
- **Apple TV App** - Native tvOS player with library browsing, search and a visualizer, in the same App Store listing as the iOS app. From 1.1 it can also control your other players and connect to servers with a password
- **Premium Icon Pack** - 11 alternate app icons available as optional in-app purchase

## Audio Format Support

- **FLAC, MP3, AAC, M4A, Opus, OGG Vorbis, WAV** - All formats supported with native BASS codecs
- **DSD (DSF, DFF)** - Converted to PCM in the app with the lossless format settings. With Opus, Ogg Vorbis or MP3 the server converts DSD files; this needs MobileTranscode 1.5.7 or later
- **ALAC** - Converted by the server: to FLAC with the Lossless (FLAC) setting, and to WAV, Opus or Ogg with MobileTranscode 1.5.6 or later
- **Gapless Playback** - Supported across all formats using push stream architecture
- **Maximum Bitrate Selection for Transcoding** - Adjustable in App Settings

## Requirements

- **iOS 15.6 or later** (iPad app also runs on macOS via "Designed for iPad")
- **tvOS 26 or later** for the Apple TV app
- **Lyrion Media Server** (LMS/Lyrion Music Server)
- **Material Skin plugin** (install from LMS Settings → Plugins)
- Network connection to your LMS server

## Remote Access

For remote access outside your home network, you'll need a secure VPN solution such as Tailscale.

1. Install Tailscale on your iOS device and your server.
2. Enable MagicDNS - ensure server and iOS device have MagicDNS enabled.
3. Enter the MagicDNS name of your server into LyrPlay during app setup.
4. Listen to LyrPlay on cellular!

If you already run LMS behind an HTTPS reverse proxy, turn on **Use HTTPS for web interface** in LyrPlay's server settings.

**Important**: Direct internet exposure of LMS servers is not recommended due to security risks.

## Enabling Mobile Transcode (Required for Opus / WAV)

LyrPlay can play MP3/AAC/WAV and FLAC without additional plugins, but the MobileTranscode Plugin makes app more capable. For full functionality, use the [Mobile Transcode](https://github.com/mtxmiller/MobileTranscode) plugin to convert FLAC to Opus.

**To install it go to Server Settings -> Manage Plugins -> 3rd Party -> Mobile Transcode**

**Mobile Transcode Plugin URL:** https://raw.githubusercontent.com/mtxmiller/MobileTranscode/main/repo.xml

**NOT REQ'd** with plugin but if you want to **manually** configure your custom-convert.conf please see reference here: https://github.com/mtxmiller/MobileTranscode/blob/main/custom-convert.conf

**Benefits:**
- **Opus 256kbps** - Bandwidth efficient modern codec with working seek/scrub support
- **Lower Data Usage** - Smaller file sizes for mobile streaming
- **Full Seeking** - For manual seek and auto position recovery on App-open
- **DSD and ALAC Libraries** - With MobileTranscode **1.5.7 or later**, DSD and ALAC files play on the Opus, Ogg Vorbis and MP3 settings too. DSD conversion is heavy work for the server; see the plugin's README
- **Small Offline Copies** - With MobileTranscode **1.4 or later**, songs saved by Keep Playing Offline download in the stream's format (Opus or Ogg) instead of full-size FLAC

### NOTE — Opus Tools (required for Opus transcoding):

The official Lyrion Docker image (`lmscommunity/lyrionmusicserver`) includes `opus-tools` since November 2025 — just use a current image. On older images or non-Docker installs, install `opus-tools` with your package manager (e.g. `apt-get install opus-tools`).

### NOTE — Leave "Prefer native format" on in LMS (LyrPlay 1.8.0 and later):

LMS's **Prefer native format (decoding on the player) whenever possible** (Settings → File Types) is on by default, and from LyrPlay 1.8.0 it should stay on. The Opus, Ogg Vorbis and Lossless (WAV) settings no longer advertise FLAC to the server, so FLAC files stream as Opus, Ogg or WAV with the MobileTranscode rules (as MP3 on a server without them) whatever the option says, and with the option on, files LyrPlay can play as they are (MP3, AAC, Opus, Ogg) reach it untouched. With the option **off**, LMS's stock rules transcode Opus, Ogg, AAC and ALAC files to FLAC for the Lossless (FLAC) setting, which costs bandwidth for nothing. If you turned it off for an earlier LyrPlay, turn it back on. Other players are not affected by LyrPlay's change: it only alters what LyrPlay says about itself.

Earlier LyrPlay versions listed FLAC among their formats, and with the option on LMS kept FLAC and skipped the Opus rule; that is why older instructions said to uncheck it. If you still run one of those versions, uncheck it under **File Format Conversion Setup** and the LMS log shows `Matched: flc->ops via: [flac] ... | [opusenc] ...` when playing FLAC tracks.

## Usage

### Material Skin Integration

LyrPlay is designed specifically for the **Material Skin** by [CDrummond](https://github.com/CDrummond/lms-material). Make sure you have installed the Material Skin plugin in LMS:

1. **Install Material Skin**: LMS Settings → Plugins → Material Skin → Install
2. **Access App Settings**: In Material web interface, go to Settings → Application
3. **LyrPlay Configuration**: App-specific settings appear in the Material settings menu under **‘Application’**

## Development

Built with:
- **SwiftUI** for iOS interface
- **BASS audio library** for streaming playback with gapless support - [Un4Seen](https://www.un4seen.com)
- **CocoaAsyncSocket** for SlimProto communication (via CocoaPods)
- **WebKit** for Material web interface integration
- **BASS integration** via Swift bridging header (libbass, libbassmix, libbassflac, libbassopus, libbassdsd)

## Support

Report issues or request features through [GitHub Issues](https://github.com/mtxmiller/LyrPlay/issues).

**App Store Support URL:** https://github.com/mtxmiller/LyrPlay/issues

## Support LyrPlay Development

LyrPlay is free and open source. If it's been useful to you, consider supporting continued development:

- ⭐ **Star this repository** (helps with visibility)
- 💖 **[Sponsor me on GitHub](https://github.com/sponsors/mtxmiller)** (monthly or one-time support)
- 🐛 **Report issues** and suggest features
- 🤝 **Contribute code** if you're a developer

[![Sponsor](https://img.shields.io/github/sponsors/mtxmiller?style=for-the-badge&logo=github&label=Sponsor)](https://github.com/sponsors/mtxmiller)

Your support helps maintain LyrPlay and add community-requested features!

### PayPal Donations

[![Donate with PayPal](https://www.paypalobjects.com/en_US/i/btn/btn_donateCC_LG.gif)](https://www.paypal.com/ncp/payment/WWXW56JQE4GR4)

## License

LyrPlay's own source code is released under the [MIT License](LICENSE). Copyright 2025 Eric Miller.

Third-party components keep their own licences; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). In particular, BASS is not open source: LyrPlay uses it under a commercial licence from un4seen developments, and the MIT License does not cover it.

---
