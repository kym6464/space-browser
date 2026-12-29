# SpaceBrowser

A tiny, zero-dependency macOS default browser shim that routes `http`/`https` links to Google Chrome with **macOS Space awareness** and **temporary profile switching**.

- **Configurable default profile** (stored in `~/.config/space-browser/config.json`, defaults to Chrome’s `Default` profile).
- **No Chrome window on current Space:** opens the link in a **new Chrome window** on the current Space instead of jumping to another Space.
- **Auto-tiling for new Chrome windows:** when opening a new Chrome window next to a split app, automatically snaps Chrome to **1/2** or **2/3** width on the side with more horizontal space (never moves existing Chrome windows; disable via `"autoTile": false` in `~/.config/space-browser/config.json`).
- **Chrome window exists on current Space:** if the URL is already open in a tab on the current Space, focuses that window and selects that tab instead of opening a duplicate, jumping in place when the clicked link carries a different `#fragment` (disable via `"focusExistingTab": false` in `~/.config/space-browser/config.json`); otherwise opens the link as a new tab in your default profile.
- **Temporary profile override:** switch to another profile (e.g. a personal or service account) for one link (`--once`) or a short window (`--for 10m`)—opening a new window in that profile on the current Space, then automatically reverting to your default.
- **Direct Slack deep links:** intercepts `*.slack.com/archives/...` and `app.slack.com/client/...` links and opens them straight in Slack.app via `slack://` (no throwaway Chrome redirect tab). Auto-discovers signed-in workspaces from Slack’s local state; pairs nicely with setting Slack’s Dock option to **Assign To → All Desktops**.
- **Direct T3 Code deep links:** intercepts `app.t3.codes/threads/...`, `app.t3.codes/new...`, and thread prompt links and opens them straight in T3 Code via `t3code://` (no throwaway Chrome redirect tab; disable via `"t3CodeDeepLinks": false` in `~/.config/space-browser/config.json`).
- **Routing logs:** writes routing decisions, deep-link rewrites, and errors to `~/Library/Logs/SpaceBrowser.log` with automatic 1 MB rotation (`space-browser logs`; disable via `"logging": false` in `~/.config/space-browser/config.json`).

## Install

### Homebrew (recommended)

```sh
brew install --cask kym6464/tap/space-browser
xattr -dr com.apple.quarantine /Applications/SpaceBrowser.app
```

This installs `/Applications/SpaceBrowser.app` and the `space-browser` CLI. *(The `xattr` step clears the macOS Gatekeeper quarantine flag since the app is ad-hoc signed.)*

Then configure your default browser and Chrome profile:

1. Set **SpaceBrowser** as your default browser in **System Settings → Desktop & Dock → Default web browser**:
   ```sh
   open "x-apple.systempreferences:com.apple.Desktop-Settings.extension"
   ```
2. Set your default Chrome profile:
   ```sh
   space-browser profiles
   space-browser default work
   ```

### Build from source

```sh
./build.sh
```

Compiles and installs `~/Applications/SpaceBrowser.app`, registers it with LaunchServices, and symlinks `~/scripts/space-browser`.

## Usage (`space-browser`)

```sh
space-browser profiles                   # list all Chrome profiles
space-browser default work               # set your default profile (saved in ~/.config/space-browser)
space-browser status                     # show default profile and active override

space-browser use personal --once        # open next link in Personal, then auto-reset
space-browser use personal --for 10m     # route links to Personal for 10 minutes (default TTL)
space-browser reset                      # immediately revert to default profile
space-browser logs [-n 50] [-f]          # view or follow routing logs
```

## Related

- [tinycast-extensions](https://github.com/kym6464/tinycast-extensions) — Space-aware Ghostty, Finder, Chrome, and Slack extensions for Tinycast.
