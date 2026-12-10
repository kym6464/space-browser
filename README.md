# SpaceBrowser

A tiny, zero-dependency macOS default browser shim that routes `http`/`https` links to Google Chrome with **macOS Space awareness** and **temporary profile switching**.

- **Configurable default profile** (stored in `~/.config/space-browser/config.json`, defaults to Chrome’s `Default` profile).
- **No Chrome window on current Space:** opens the link in a **new Chrome window** on the current Space instead of jumping to another Space.
- **Chrome window exists on current Space:** opens the link as a new tab in your default profile.
- **Temporary profile override:** switch to another profile (e.g. a personal or service account) for one link (`--once`) or a short window (`--for 10m`)—opening a new window in that profile on the current Space, then automatically reverting to your default.

## Build & Install

```sh
./build.sh
```

This compiles and installs `~/Applications/SpaceBrowser.app`, registers it with LaunchServices, and symlinks `~/scripts/space-browser`.

Then set **SpaceBrowser** as your default browser:
- **System Settings → Desktop & Dock → Default web browser → SpaceBrowser**

## Usage (`space-browser`)

```sh
space-browser profiles                   # list all Chrome profiles
space-browser default work               # set your default profile (saved in ~/.config/space-browser)
space-browser status                     # show default profile and active override

space-browser use personal --once        # open next link in Personal, then auto-reset
space-browser use personal --for 10m     # route links to Personal for 10 minutes (default TTL)
space-browser reset                      # immediately revert to default profile
```

## Related

- [tinycast-extensions](https://github.com/kym6464/tinycast-extensions) — Space-aware Ghostty and Finder extensions for Tinycast (focus or create windows/tabs on the current macOS Space, and open Finder folders in Ghostty without duplicate tabs or Dock icons).
