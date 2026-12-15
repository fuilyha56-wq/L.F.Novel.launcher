# Flutter build setup

This action pins Flutter, enforces the repository lockfile and generates the
current checkout's localizations and Dart sources. Only the SDK and Pub
dependencies may be cached. The action does not restore a build graph, Flutter
AOT intermediates, CMake outputs or application bundles. This keeps validation
files out of portable and release jobs.

```yaml
- uses: ./.github/actions/prepare-flutter-build
  with:
    flutter-version: ${{ env.FLUTTER_VERSION }}
    cache-namespace: lfn-portable

- run: flutter build windows --release --no-pub
```

Workflows pin `PUB_HOSTED_URL` to `https://pub.dev` and verify official sources
with [verify_flutter_sources.ps1](../../../scripts/verify_flutter_sources.ps1).
The portable job rebuilds the application and MCP, stages the runtime and checks
the ZIP before uploading that file alone.

## Prewarmed runners

The manual portable workflow uses `windows-2022` by default. A configured
`WINDOWS_FLUTTER_RUNNER` is reserved for `main` and `v*` refs. Set
`WINDOWS_FLUTTER_SDK_CACHE` or `WINDOWS_PUB_CACHE` to `false` if the runner
already maintains that cache. Pull-request jobs stay on GitHub-hosted runners.
