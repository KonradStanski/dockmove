# dockmove

`dockmove` is a small CLI for listing macOS applications, windows, and Mission
Control Spaces, and for moving a window to another Space.

On current macOS it performs the move from a normal user process through
SkyLight's bridged window-management operation. System Integrity Protection can
remain fully enabled. The older Dock payload remains as a runtime fallback for
systems where the bridge is unavailable.

## Build and install

Install Bazelisk, then build both artifacts:

```sh
brew install bazelisk
bazel build -c opt //:dockmove //:dockmove-payload.dylib
```

Install to your own bin directory:

```sh
bazel run -c opt //:install -- --prefix "$HOME/.local"
```

To install to `/usr/local/bin`, build as your user and elevate only the
copying step:

```sh
sudo ./scripts/install-bazel.sh bazel-bin/dockmove bazel-bin/dockmove-payload.dylib
```

The existing `make install` and `./build.sh` commands also use Bazel.

The existing release installer is also supported:

```sh
curl -fsSL https://raw.githubusercontent.com/KonradStanski/dockmove/main/install.sh | sh
```

## Usage

List running GUI applications, their process IDs, and movable window IDs:

```sh
dockmove list-apps
```

List individual windows and Spaces:

```sh
dockmove list-windows
dockmove list-spaces
dockmove window-space --window-id 12345
```

Move a specific window by its per-display, 1-based desktop index:

```sh
dockmove move-window --window-id 12345 --space-index 3
```

Or move it by the internal Space ID reported by `list-spaces`:

```sh
dockmove move-window --window-id 12345 --space-id 17
```

Move the frontmost window, which is convenient for global hotkeys:

```sh
dockmove move-frontmost --space-index 3
```

Move every movable window belonging to an application without bringing it to
the front:

```sh
dockmove move-app --bundle-id md.obsidian --space-index 3
```

`current` is accepted by every move command. It selects the current regular
desktop Space on the window's display:

```sh
dockmove move-app --bundle-id md.obsidian --space current
```

Add `--focus` to switch to and raise the moved window after the move:

```sh
dockmove move-app --bundle-id md.obsidian --space current --focus
```

`--open` launches a missing application in the background before waiting for
its window, moving it, and focusing it. It requires `--bundle-id`:

```sh
dockmove move-app --bundle-id md.obsidian --open --space current --focus
```

`toggle-app` is the hotkey-oriented subcommand: if the app is already
focused on the current Space, DockMove hides it. Otherwise it launches the app
if needed, moves it to the current Space, and focuses it:

```sh
dockmove toggle-app --bundle-id md.obsidian
```

Repeated invocations for the same app are coalesced while a toggle is running
and for 0.8 seconds afterward, so a held or repeated hotkey does not undo it.

`--pid` and `--name` are also available when a bundle identifier is not
convenient:

```sh
dockmove move-app --name "Obsidian" --space-id 17
```

## Hotkeys

For `skhd`, a direct binding looks like:

```text
alt + shift - 1 : /usr/local/bin/dockmove move-frontmost --space-index 1
alt + shift - 2 : /usr/local/bin/dockmove move-frontmost --space-index 2
alt + shift - 3 : /usr/local/bin/dockmove move-frontmost --space-index 3
```

Hammerspoon can pass the focused window ID explicitly:

```lua
local function moveFocusedWindowToSpace(index)
  local window = hs.window.focusedWindow()
  if not window then return end

  hs.task.new("/usr/local/bin/dockmove", nil, {
    "move-window",
    "--window-id", tostring(window:id()),
    "--space-index", tostring(index),
  }):start()
end

hs.hotkey.bind({"alt", "shift"}, "1", function()
  moveFocusedWindowToSpace(1)
end)

hs.hotkey.bind({"alt", "shift"}, "2", function()
  moveFocusedWindowToSpace(2)
end)
```

## How it works

The old client-side calls such as `SLSMoveWindowsToManagedSpace` stopped moving
arbitrary windows reliably on newer macOS releases. Current SkyLight contains
`SLSBridgedMoveWindowsToManagedSpaceOperation`, which asks WindowServer's window
management bridge to perform the operation on behalf of a normal process.
`dockmove` discovers that Objective-C class and its selectors at runtime, submits
the move, and verifies the window's resulting Space assignment.

This path was verified on macOS 26.5.2 with:

- full SIP enabled
- no root privileges
- no Dock injection
- no Accessibility permission for an explicit window ID

`move-frontmost` first tries Accessibility to identify the focused window and
falls back to the frontmost application's top on-screen Core Graphics window.
`move-app` uses Accessibility to enumerate the application's real windows
without activating it, then falls back to the Space-assigned Core Graphics
windows when Accessibility is unavailable. The move itself does not use
Accessibility.

## Legacy Dock fallback

If the bridged operation is absent, `move-window` falls back to the original
Dock payload. That path requires partial SIP relaxation, the arm64e preview ABI
boot argument, and injection with:

```sh
sudo dockmove inject
```

Do not weaken SIP on a current system just for `dockmove`; confirm that the
normal bridged move actually reports itself unavailable first.

## Recommended Mission Control settings

In `System Settings > Desktop & Dock > Mission Control`:

- turn on `Displays have separate Spaces`
- turn off `Automatically rearrange Spaces based on most recent use`

The second setting keeps numeric Space indexes stable.

## Current scope

- Apple Silicon
- current macOS releases; bridge capability is detected at runtime
- local GUI sessions, not SSH-only sessions
- regular desktop Spaces; native fullscreen Spaces are not move targets
- windows already assigned to multiple Spaces are sticky; DockMove reports them
  rather than pretending it restricted them to one Space

## Development

Build:

```sh
bazel build -c opt //:dockmove //:dockmove-payload.dylib
```

Stage an installation without modifying the host:

```sh
bazel run -c opt //:install -- --destdir /tmp/dockmove-stage --prefix /usr/local
```

Create a release archive:

```sh
./scripts/package.sh v0.2.0
```
