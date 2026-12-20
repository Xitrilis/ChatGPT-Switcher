<p align="center">
  <img src="../src/Switcher.iconset/icon_128x128@2x.png" width="96" height="96" alt="">
</p>

<h1 align="center">ChatGPT Switcher</h1>

<p align="center">
  <strong>Your ChatGPT profiles and Codex limits in one macOS window.</strong><br>
  Compare remaining usage and start signing in with one click.
</p>

<p align="center">
  <strong><a href="https://github.com/Xitrilis/ChatGPT-Switcher/releases/download/v0.3.12/ChatGPT-Switcher-0.3.12.zip">Download for macOS</a></strong>
  &nbsp; · &nbsp; <a href="https://github.com/Xitrilis/ChatGPT-Switcher/releases/tag/v0.3.12">Release 0.3.12</a>
    &nbsp; · &nbsp; <a href="../README.md">Watch demo</a>
  &nbsp; · &nbsp; <a href="../README.md">Русский</a>
</p>

![ChatGPT Switcher showing four sample profiles with five-hour and weekly Codex limits](overview.jpg)

## Get started

The app interface is in Russian. You need macOS 14 or later, Apple Command Line Tools, Python 3.10 or later, and a ChatGPT installation that includes the executable at `/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex`.

1. Download and extract [ChatGPT-Switcher-0.3.12.zip](https://github.com/Xitrilis/ChatGPT-Switcher/releases/download/v0.3.12/ChatGPT-Switcher-0.3.12.zip). If updating, quit Switcher first. Review and run [Install.command](../Install.command). It builds and signs the app locally, installs Playwright and Chromium, and places the app in `~/Applications`.
2. Select an empty row or press **⌘N** to add one of your own profiles. Enter your email, optionally add a name, and click **Сохранить** to save.
3. In Codex mode, pick a browser below the profile name. Click **Подключить лимиты** in the row to enable usage reporting. Click the profile name or number to start sign-in. The window grows with your list of profiles and scrolls when space runs out.

## Switching profiles

- **Browser choice.** Pick Safari, Safari Private Browsing (**Safari · инкогнито**), the regular Yandex Browser, an isolated Yandex profile, Chrome or Chrome Test. Web mode uses its own Chromium profiles.
- **Private Browsing.** You can select a private Safari window as soon as you save a profile, even before connecting usage reporting. Switcher needs macOS Accessibility permission to open a new private window. If it cannot verify the window, sign-in stops.
- **Usage.** See remaining five-hour and weekly allowances and reset times. Usage reporting is available for every configured profile from number 2 onward. Switcher checks up to three connected profiles at a time. Usage refreshes every five minutes or with **⌘R**.
- **Confirmation.** Switcher compares the email of the saved Codex session with the selected profile. Save your work first. You have ten seconds to cancel the optional ChatGPT restart. Check the account and workspace after switching.
- **Manual steps.** Keep the sign-in tab active. Site challenges, email codes and workspace selection may need your input. If the request times out after 4 minutes 30 seconds, close the old tab and try again.

## Privacy

Passwords and optional TOTP secrets are stored in macOS Keychain. Keeping both factors on a single Mac reduces their separation. Use a separate authenticator if you prefer. Autofill in Safari and regular Yandex requires macOS Accessibility permission. Grant it only after reviewing the app.

Browser profiles and Codex monitoring sessions may contain active tokens. Never post session files, sign-in URLs, auth codes or credentials in an issue. The app and the demo use separate data. Profile names and usage in the film are illustrative.

## Development

Run `make check` from the repository root in a macOS desktop session. It runs offline Python tests, Swift checks and type checking. The Yandex test briefly displays a demo panel. Run `bash Install.command` to install from a checkout.

[SwiftUI app](../src/Switcher.swift) · [Browser helper](../src/browser.py) · [Offline tests](../tests) · [Film credits](guide.md#о-ролике)

Independent macOS project. Not affiliated with OpenAI.
