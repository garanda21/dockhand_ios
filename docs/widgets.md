# Widgets

Both widgets are read-only and support the circular, rectangular and inline Lock Screen sizes.

- `EnvironmentStatusWidget` (small, medium) shows one environment. It can be configured with a server and environment. Without a choice it follows the environment selected in the app.
- `EnvironmentsOverviewWidget` (small, medium, large) sums up every environment of all servers, or of one chosen server. Environments with problems come first, and the list shows as many as fit. The age shown is that of the oldest data.

## Data flow

- The app writes servers, the current selection and the latest dashboard result to the App Group `group.garanda.dockhand.mobile`, and reloads the widgets when the state changes. Resource usage alone reloads them at most every five minutes.
- The extension calls `/api/dashboard/stats` itself. It asks iOS for a refresh every 30 minutes, or 15 after a failure. iOS decides the actual time.
- When a request fails, the widget keeps the last known data, dimmed and with its age, and says that it cannot connect instead of showing the old health. Without earlier data it only shows that message. It never shows sample data outside the widget gallery. An environment that was deleted on the server is reported as such.
- A status less than a minute old is reused instead of requested again.
- The overview asks each server for its environments and then loads their statuses in parallel, at most six at a time per server. An environment that fails keeps its own last known data. When a server does not answer, its environments are not tried one by one.
- A server that does not answer within five seconds, for example because it is behind a VPN that is off, is skipped so it does not hold back the others. The environments of a reachable server get up to 20 seconds in total, because remote hosts can be slow. Those that do not arrive in time keep their last known data. The overview only asks for the earlier retry when nothing could be updated.
- Both widgets share the saved statuses.

## Credentials

Tokens and custom headers are never written to `UserDefaults`. `WidgetPublisher` keeps a device-only copy in the Keychain, using the App Group as its access group. The app's own Keychain items are not moved or changed.

The server address is stored inside the same item. The extension only sends credentials to that address, and the copy is deleted when the server is removed or is waiting for its synced credentials.

## Opening the app

Widgets open `dockhand-mobile://environment?server=<profile id>&environment=<id>`. The link can only select an environment of a server that already exists. It is ignored while a sheet or alert is open, because editors and confirmations act on the selected environment.

## App lock

The link does not bypass the app lock. Widgets keep showing their data while the app is locked. On the Lock Screen, content is marked as privacy sensitive, so iOS hides it when widgets are not allowed while the device is locked.

## Signing

Both targets need the App Group capability. The extension's bundle identifier is `garanda.dockhand.mobile.widgets`, and its version must match the app's.
