## Releasing

After verifying changes to the app or CLI, ship them without asking for confirmation:

1. Bump `CFBundleShortVersionString` and `CFBundleVersion` in `Info.plist`, commit, tag `v<version>`, and push to `main`.
2. Build `build/SpaceBrowser.app` (do not run `./build.sh` as-is — it installs to `~/Applications`, which shadows the Homebrew install in `/Applications`), package `SpaceBrowser.app` and `bin/space-browser` at the root of `SpaceBrowser-<version>.zip`, and publish the GitHub release.
3. Update `~/repos_personal/homebrew-tap/Casks/space-browser.rb` with the new version and SHA-256, commit, and push.
4. Upgrade locally with Homebrew (`kym6464/tap/space-browser`), clear the quarantine xattr on `/Applications/SpaceBrowser.app`, and re-register it with `lsregister`.
