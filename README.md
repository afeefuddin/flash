<img src="docs/hero.png" alt="Flash showing a project's worktrees as branches, with CPU, memory, ports and response times for the ones that are running">

# Flash

A Mac menu bar app that shows every Git worktree in your projects, what's running in each one, and how fast.

**[Website and demo video](https://afeefuddin.github.io/flash/)**

## What it does

- Draws each worktree as a branch off your main branch. Further left means further behind.
- Shows lines added and removed, uncommitted changes, and whether your main folder is clean.
- Shows CPU, memory, ports and response time for whatever is running in each worktree.
- Opens a worktree in your editor or terminal, and its server in your browser.
- Discards changes, deletes worktrees, and finds finished ones to clean up. It always asks first.
- Works with folders on other machines over SSH, with nothing to install there.

## Install

You need macOS 15 or later.

1. Download [`Flash.dmg`](https://github.com/afeefuddin/flash/releases/latest/download/Flash.dmg), open it, and drag Flash to Applications.
2. Open Flash. macOS will block it, because the app isn't notarized by Apple.
3. Go to **System Settings → Privacy & Security**, scroll down, and click **Open Anyway**. You only do this once per download.

Flash lives in the menu bar and has no Dock icon.

## Build

You need a recent version of Xcode.

```sh
git clone https://github.com/afeefuddin/flash.git
cd flash
xcodebuild -project Flash.xcodeproj -scheme Flash -configuration Release -derivedDataPath build build
open build/Build/Products/Release/Flash.app
```

Or open `Flash.xcodeproj` in Xcode and press Run.

To run the tests:

```sh
xcodebuild -project Flash.xcodeproj -scheme Flash -destination 'platform=macOS' -derivedDataPath build test
```

## Folders over SSH

Click **+**, then **Folder on a Server…**, and pick a server from your SSH config or type `user@server`.

- Flash uses your own SSH keys and settings. When ssh needs a passphrase, password, one-time code, or your OK to trust a new server, Flash asks you in the panel and never saves the answer.
- If a server only knows your password, Flash uses it once to add your public key there, as `ssh-copy-id` does.
- The server needs `git`, and `curl` for response times.
- Servers are contacted only while the panel is open. A port you've opened in your browser keeps its tunnel until you close it or quit Flash.
