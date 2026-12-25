# Code Beacon

A small always-on-top panel for the Claude desktop app's **Code** tab. It floats above your other windows
and shows every Code chat at a glance, so you don't have to scroll the sidebar to find what's finished.

Created by [@rajeevkugan](https://www.instagram.com/rajeevkugan/)

## What's new

### 0.9 · December 25, 2026
- **Notch island** (Position menu): Code Beacon sits in the notch, opens when you hover and closes as soon as you move
  away.
- A small CPU, memory and free disk dashboard along the top of the open island.
- **Your call**: optional questions show in purple with a **Mark done** button.
- **Clear storage** button on a chat jumps to that chat's folder in the Storage tab. It deletes nothing by itself.
- Tidier cards and tabs, so more chats fit.
- Fixed: Compact no longer compacts before the handoff is written, and a stopped background task no longer shows as
  running.

<details>
<summary>Earlier versions</summary>

### 0.8 · December 8, 2026
- **Supabase Connections** window (gear or menu bar menu): one named connection per project or organization, all signed
  in at once, so you no longer disconnect and reconnect.
- Pick a chat for each connection; it opens with a line telling it which one to use.
- New connections are read-only until you allow writing.

### 0.7.1 · December 8, 2026
- A new version now sends one macOS notification (it appears as Script Editor), puts an orange dot beside the menu bar
  icon, and adds **Update to …** at the top of the menu.

### 0.7 · December 8, 2026
- **Compact** button on each chat: saves a handoff file, has Claude complete it, then compacts. You press Enter.
- **Auto-compact at** 600k, 1M or Claude's automatic setting, from the gear menu.
- **Clear media from finished projects** keeps your scripts, code and documents. New **Clear safe files only** option,
  and a separate tick box (with a second confirmation) to remove the project files too.
- The Storage tab also lists folders a chat wrote into from somewhere else.
- A **What's new** pop-up after each update, also in the menu as **What's New…**.
- Fixed: a chat no longer shows as running after it is compacted, or after reading text that mentions a background task.

### 0.6.2 · December 3, 2026
- Purge asks **what to look for** before it searches. Raw files, caches and finished projects are off unless you turn
  them on. (In 0.6 and 0.6.1, whole projects were ticked by default.)
- New **Test & old audio** type, and **Change file types** in the results.
- A folder of numbered images that also holds scripts is no longer treated as a frame dump.

### 0.6.1 · December 2, 2026
- New app icon, in the Dock and in the panel header.
- Dock-icon mode opens over the icon instead of from the middle of the screen.
- Purge lists finished projects, saving the final render and cover to the Desktop first.
- No more automatic System Settings pop-up when choosing the Dock-icon position.

### 0.6 · December 2, 2026
- More places to put it: bottom or top shelf, Dock icon, menu bar.
- New header buttons (gauge, pin, gear) and an open-delay slider.
- Pinned performance card, explanations for memory pressure and swap, and a button to quit a busy process.
- Much lighter on CPU.

### 0.5 · December 1, 2026
- Purge also finds older versions of videos delivered to Desktop or Downloads.

### 0.4 · December 1, 2026
- **Update now**: download, check and install a new version from inside the app.

### 0.3 · December 1, 2026
- Update notices, and the version number in the footer.

### 0.2 · December 1, 2026
- **Purge**: choose which kinds of leftovers to remove; finals and covers are kept.
- Floating and docked window, performance card, Liquid Glass on macOS 26 and newer.

### 0.1 · December 1, 2026
- First release.

</details>

Full notes for each version are on the [Releases](../../releases) page.

## What it does

**Chats tab**
- ⚡ **Running now**: chats that are working, with a progress bar and an estimate of time left.
- 🔔 **Pending action**: chats waiting on you (a question, a plan to approve, a button to click).
- ✅ **Last 10 completed**: finished chats, with a "NEW" dot on ones you haven't opened yet.
- Each card shows how long the last request took, tokens used, tools and files touched. Click a card to open that chat.
- 🧠 **Smart context** on a card builds a short brief of that whole chat, copies it, and opens a new Code session with
  the brief already typed in (not sent). Pick a different model, press Enter, and it carries on with far fewer tokens
  than dragging the full history along.

- 🟣 **Your call**: when the question is optional, the card turns purple. **Mark done** moves it to completed, and it
  comes back if Claude asks something new.
- **Clear storage** on a card opens the Storage tab at that chat's folder, where you choose what to remove.

- 🗜️ **Compact** on a card keeps a chat's knowledge when you compact it, in two steps. First it saves a handoff file in a
  `claude-handoffs` folder inside the chat's project (ignored by git) and puts a prompt in the chat asking Claude to
  complete it; you press Enter. Once Claude has done that, the button reads **Compact now** and puts the `/compact`
  command in the chat; you press Enter again. Code Beacon never presses Enter. With Accessibility permission it pastes
  for you, otherwise press ⌘V.
- **Auto-compact at** (gear or menu bar item): 600k tokens, 1M, or Claude's automatic setting. It edits
  `~/.claude/settings.json` for every model and keeps a backup.

**Performance (the gauge icon in the header)**
- Hover it for a live look at your Mac: CPU and memory with a short history graph, swap, disk space, memory pressure,
  and thermal state. The icon carries a small green, amber or red dot so you can tell at a glance.
- It also shows what Claude is costing you: how many Code sessions are running and their combined CPU and memory.
- A top-processes list (by CPU or memory) shows what else is busy. Click the icon, or the pin in the card, to keep it open.

**Supabase Connections (gear or menu bar menu)**
- Supabase sign-in covers one organization at a time. This window keeps a separate named connection for each project or
  organization (`supabase-<name>`), so they are all signed in together.
- **Add** a name and, if you like, a project ref (Supabase › Project Settings › General) to lock it to one project.
- **Sign in** opens Terminal and your browser; choose the matching organization there.
- **Read-only** is the default for new connections. Allowing writing asks first, and you sign in again.
- **Chat** selector: pick a chat and it opens with a line telling it to use only that connection. That is an
  instruction, not a lock: read-only is what prevents changes.
- Needs the `claude` command line tool. Chats opened before a connection was added need the Claude app restarted.

**Storage tab**
- Shows how much disk your project folders use, by chat or by folder, including folders a chat wrote into from
  somewhere else.
- Tap a folder to see what's inside; magnifier = show in Finder, trash = move to Trash (you confirm first).
- ✨ **Purge leftovers…** (on the Storage summary, or inside any project) opens a pop-up that first asks **what to look
  for**. Only the types you tick are searched, and your choice is remembered. It then shows how much each type would
  free and lets you open any of them to untick single files.
  - On by default, old and test media:
    - **Test videos**: drafts, previews and samples.
    - **Older versions**: earlier cuts (v1, v2, voice-only) once a newer or final render exists. This includes
      **delivered versions on Desktop / Downloads**: if Claude saved Day29-v1 … v8 there, the final (or highest version)
      is kept and the earlier cuts are listed. Only files named in a Claude chat are considered.
    - **Intermediate renders**: renders left by build tools such as Remotion.
    - **Test & old audio**: test takes and earlier versions of voice or music files.
    - **Test images**: check frames, previews, contact sheets and study screenshots.
    - **Frame dumps**: folders of numbered stills that can be pulled from the video again.
    - **Duplicate files**: identical copies (compared by content); the one in your delivery folder is kept.
  - Off unless you turn them on, because you may need them again:
    - **Raw video and raw audio**: downloads, source footage, voice takes and music used in the mix. They can't be
      re-created, so they start unticked in the results too.
    - **Caches & build folders**: `node_modules`, build output, temp folders, Python environments.
    - **Finished projects (media only)**: the videos, audio, images and build folders of sub-projects that are done
      (finished videos, nothing running, no chat working on them, untouched for 15+ minutes). Scripts, code and documents
      stay. They are only ever ticked by hand, and their final render and cover are copied to
      Desktop › Code Beacon Finals first.
  - **Change file types** in the results takes you back to the first screen.
  - Pick **Quick** (safe leftovers only), **Deep** (everything listed except finished projects) or **Custom**. Optionally
    back the finals up to the Desktop first. Everything goes to the Trash, so it is undoable.
  - **Only Claude's own files.** Purge reads your Claude chats to see which folders and files Claude created or
    worked on, and only ever lists those. Your own footage and files are never offered, even if they sit in a project
    folder.
  - **Always kept:** final renders and covers, app and site assets, anything changed in the last 2 hours, and any
    folder where a render or process is running right now. Code and documents are never listed, apart from what sits inside caches if you turn those on.
- **Clear media from finished projects** (inside a project) removes videos, audio, large images and rebuildable
  folders. Scripts, code, documents and app or site assets stay. Raw footage and audio stay unless you tick them.
  - **Clear safe files only** lists just the files it can justify, each with its reason: identical copies saved on the
    Desktop, Downloads or Movies, earlier audio stages, 16 kHz transcription copies and test renders.
  - **Clear the project files too** moves whole project folders to the Trash, after a second confirmation.
  - It warns when no final video is recognised. Always read the list before confirming: everything goes to the Trash.
- **Keeps your finals.** Before a project folder is trashed, Code Beacon looks for its final render and cover (the files
  in a `batch` delivery folder, anything named "final", or the newest render in `out`). It offers to copy them to
  Desktop › Code Beacon Finals › <readable name, e.g. gta6-purple-mclaren> first, checks every copy, then moves everything else to the Trash.

**Layout**
- A free-floating window: drag it by the header and leave it anywhere. It remembers where you put it, and you can
  resize its height from the bottom edge. The header button shrinks it to a small pill of status dots.
- Or put it somewhere else (gear button in the header, or the menu bar item › Position):
  - **Left or right edge**: auto-hides to a slim strip of status dots and flies out when you hover.
  - **Bottom or top edge**: a small shelf pill (just above the Dock at the bottom) that rises into the full panel on hover.
  - **Dock icon**: Code Beacon gets a Dock icon (the beacon-and-brackets icon, with running and needs-you counts) showing the running count and a red "needs you" badge. Hover the icon
    and the panel grows out of it. Click the icon once and Code Beacon remembers where it sits; Accessibility permission
    (optional, from the menu bar item) makes the tracking exact. Right-click the icon for a list of your chats; pick one to open it.
  - **Notch island**: a black island around the notch showing how many chats are running and waiting. Hover to open the
    full panel; move away and it closes. It also drops a short alert when a chat finishes or needs you. The CPU, memory
    and disk dashboard can be turned off in the menu. A screen without a notch gets a small pill in the same spot.
  - **Menu bar**: hover or click the menu bar item and the panel drops down. Right-click it for the menu.
- **Pin** (header) keeps it open: it stops an edge dock from auto-hiding, or keeps a Dock icon / menu bar pop-up up
  until you unpin it.
- **Open delay**: a slider in the menu bar item sets how long the pointer must rest on a docked edge or icon before
  it opens (Instant to 5 seconds, in 0.1 steps), so it doesn't pop open while you're just closing another window.

## Updates

Code Beacon shows its version in the footer. About once a day it looks at this project's public releases page and, if a
newer version exists, shows an **Update available** banner (or use **Check for Updates…** in the menu bar item). It also
sends one macOS notification for that version (shown as Script Editor), puts an orange dot beside the menu bar icon and
adds **Update to …** to the top of the menu. Nothing about you is sent.

Press **Update now** in the banner and Code Beacon asks you to confirm, then it:

1. downloads the release zip from this project's GitHub releases (and only from there),
2. checks it against the SHA-256 checksum GitHub publishes for that file,
3. checks that it is a real Mac app that fits your Mac, and signs it,
4. keeps your current version as `CodeBeacon.prev` (in `~/Library/Application Support/CodeBeacon`),
5. installs the new one and restarts. Your settings are kept.

If any check fails, nothing is changed and the banner says why. **Release notes** opens the release page if you would
rather download it yourself (then run `./install.sh` again). To go back to the previous version, quit Code Beacon and put
`CodeBeacon.prev` back as `CodeBeacon`.

To turn the automatic check off:

```
defaults write CodeBeacon checkForUpdates -bool false
```

## Install (about a minute)

Needs macOS 13 or newer and the Claude desktop app. Works on Apple silicon and Intel. On macOS 26 and newer the panel uses Apple's Liquid Glass; on older versions it uses the standard translucent material.

**Option A, the zip (no build tools needed).** Download the `CodeBeacon-v….zip` file from the [latest release](../../releases/latest), then:

1. Unzip the folder anywhere (Downloads is fine).
2. Open **Terminal**, type `cd ` (with a space), drag the unzipped `CodeBeacon` folder into the Terminal window, press Enter.
3. Run:

```
./install.sh
```

**Option B, from source.** Clone this repo and run `./install.sh` inside it. With no prebuilt app next to it, the script
compiles `CodeBeacon.swift` itself. You need Apple's command line tools once: `xcode-select --install`.

That's it. The panel appears at the top right of your screen (drag it wherever you like), and it starts automatically every time you log in.

If macOS says it can't verify the app, either run the install again from Terminal (the script clears that flag), or
go to System Settings → Privacy & Security and click **Open Anyway**.

When the Storage tab first scans your projects, macOS may ask whether CodeBeacon can access your Documents folder.
Click **Allow**. Nothing is ever uploaded: the app makes no network calls and only reads local files.

### Options

```
./install.sh --folder ~/Code     # tell it which folder holds your projects
./install.sh --build             # compile from source instead (needs: xcode-select --install)
```

By default it works out your projects folder from where your Claude chats run. If the Storage tab shows the wrong
folder, set it with `--folder`, or any time later:

```
defaults write CodeBeacon projectsRoot "/Users/you/Code"
pkill -x CodeBeacon
```

## Using it

- **Drag** the header to move the window. **Click** the small pill to expand it again.
- The header has three buttons: the gauge (live CPU and memory; pin it and it becomes part of the panel and pushes the
  chats down), the pin (floating: shrink to a pill; docked: keep it open) and the gear (every position).
- In the gauge card, the ⓘ next to Mem pressure and Swap explains what they mean, and the ✕ on a busy process quits it
  after a confirmation that says exactly what will happen.
- Under the Chats and Storage tabs a second line shows active / done counts, and the space Claude takes and what's free.
- Menu bar item (running and needs-you counts): shrink or expand, Position, show in the Dock, open delay, reset the window position, updates, or quit.
- The Storage tab rescans every 15 minutes, or press the refresh button.

## Uninstall

```
./uninstall.sh
```

## Good to know

- It reads Claude's local chat files and uses `claude://` links. Those are not an official, stable interface, so a
  Claude app update could change how some parts behave.
- It can't see tool-permission prompts ("Allow this command?"), so a chat waiting on one still shows as running.
- Progress and "time left" are estimates, based on the chat's earlier requests or its task list.
- Deleting only ever happens inside your projects folder, only after you confirm, and always goes to the Trash.

## Files

- `CodeBeacon`: the app (Apple silicon + Intel)
- `CodeBeacon.swift`: the full source (one file), for the curious
- `install.sh` / `uninstall.sh`
