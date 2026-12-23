# Flash

A Mac menu bar app that shows every Git worktree in your projects, what's running in each one, and how fast.

<img src="docs/screenshot.png" width="560" alt="Flash showing a project's worktrees as branches, with CPU, memory, ports and response times">

## What it does

- Draws each worktree as a branch off your main branch. Further left means further behind.
- Shows lines added and removed, uncommitted changes, and whether your main folder is clean.
- Shows CPU, memory, ports and response time for whatever is running in each worktree.
- Opens a worktree in your editor or terminal, and its server in your browser.
- Discards changes, deletes worktrees, and finds finished ones to clean up. It always asks first.
- Works with folders on other machines over SSH, with nothing to install there.

## Build

You need macOS 15 or later and a recent version of Xcode.

```sh
git clone https://github.com/afeefuddin/flash.git
cd flash
xcodebuild -project Flash.xcodeproj -scheme Flash -configuration Release -derivedDataPath build build
open build/Build/Products/Release/Flash.app
```

Or open `Flash.xcodeproj` in Xcode and press Run. Flash lives in the menu bar and has no Dock icon.

To run the tests:

```sh
xcodebuild -project Flash.xcodeproj -scheme Flash -destination 'platform=macOS' -derivedDataPath build test
```

## Folders over SSH

Click **+**, then **Folder over SSH…**, and pick a server from your SSH config or type `user@server`.

- Flash uses your own SSH keys and settings. It can't type passwords or accept a new host key, so connect once in a terminal first.
- The server needs `git`, and `curl` for response times.
- Servers are contacted only while the panel is open. A port you've opened in your browser keeps its tunnel until you close it or quit Flash.
