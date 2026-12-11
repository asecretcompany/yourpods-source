# What's New in Version 26.11.0

> **There is no 26.10.** Version 26.10 was folded into 26.11 and never shipped on its own, so 26.11.0 is the first update after 26.9.0 and these notes cover everything since then.

**December 2026** — YourPods is now a free download, with a one-time Sync Unlock for your own server. Plus a native Mac app, transcripts made on your device, translation, playlists you build, a download manager, and imports from other podcast apps.

> **What changed about paying for YourPods.** Until now the App Store app cost money up front. From 26.11 it is **free to download**, and Vault Mode — everything on your device — needs no account and no purchase, with every listening feature included. Syncing with your own **gPodder or Nextcloud** server (or gpodder.net) is a **one-time Sync Unlock**, never a subscription, at the price the app used to cost. **If you bought YourPods before, sync is included** and there is nothing to do; if you were already syncing when you updated, you keep syncing too. The Mac app has a separate, optional one-time **Mac Extras** unlock, because Mac development takes its own time and money. You can still build YourPods yourself from this repository under the GPL.

### ✨ New Features
*   **YourPods for Mac** — A native Mac app with your library, Up Next and sync, a Dock menu, a full menu bar with keyboard shortcuts, its own Settings window, and background refresh. Closing the last window keeps playback going, like Music.
*   **Mac Extras (optional, one time)** — A menu bar player, Live Captions, transcript search and export on the Mac, and Local Agent Access.
*   **Local Agent Access (Mac Extras)** — Let a trusted desktop AI agent read your library, Up Next and what's playing, over a local MCP connection that never leaves your Mac. Controlling playback and editing Up Next are separate grants you give per agent, and any connection can be revoked. Off until you turn it on, and it needs no YourPods account.
*   **Transcripts Made on Your Device** — On iOS 26 and later, and on the Mac, YourPods can make a transcript for any episode using Apple's on-device speech model, alongside publisher transcripts. Speaker names, search and export included. Free, and the audio never leaves your device.
*   **Translate an Episode** — Translate a transcript into your language on your device.
*   **Notes in the Transcript** — Your notes now appear at their moment in the transcript, and Add Note opens straight away. Share a note, or **export a whole episode as Markdown** with its notes, chapters and transcript.
*   **Select and Copy Text** — In show notes, descriptions and transcripts. Plain web addresses become links.
*   **Playlists You Build Yourself** — Make your own lists of episodes, separate from Up Next.
*   **A Download Manager** — Every download in one place, with a storage limit.
*   **Skip Distances per Show** — Set how far skip forward and back move for each show; everything else uses the defaults.
*   **Import from Another App** — Bring your podcasts from Apple Podcasts, or from an OPML file exported by AntennaPod, Overcast, Pocket Casts, Castro or gpodder.net, folders included.
*   **Password-Protected Podcasts on Apple Watch** — Private and premium feeds now play on the watch too.
*   **Top Shows and Genre Groups** — Browse top shows for discovery, and new podcasts file themselves into groups by genre.
*   **Every Screen, One Touch Away** — Touch and hold Home to reach every screen, including the ones not in your tab bar. A Getting Started card and tips help new listeners along.
*   **iPhone Duo and iPad** — Episode notes sit under the player controls on iPad, the unfolded iPhone Duo and the Mac.
*   **Who's Speaking, and Who Hosts** — When a transcript names its speakers, each name appears where the speaker changes, and VoiceOver reads it. Shows that list their hosts and guests show them on the show's and each episode's page.
*   **Play From a Chapter or Transcript Line** — Tap a chapter or a transcript line on an episode's page to start it from there. A YourPods link with a time, such as one in an exported note, offers a Play from button for an episode you already have.
*   **Archive on Complete on iPhone, iPad and Mac** — An episode you play to the end is hidden, as on the web player. Marking it played doesn't hide it.
*   **Settings Opens on Categories** — Your account and sync status first, then General, Playback, Sync & Account, Notifications, Apple Watch & CarPlay and Advanced, the same grouping as the Mac's Settings window.
*   **The Library Remembers Its Filter** — and Wi-Fi Only now asks before a download uses cellular; automatic downloads wait for Wi-Fi instead of being skipped.
*   **Check a Feed From Apple Watch** — When your iPhone is out of reach, a podcast's episode list on the watch offers Check Feed, which reads the newest episodes straight from the podcast's own feed. Nothing goes through a YourPods server.

### 🐛 Bug Fixes
*   Downloads that finished but never appeared now show up
*   Switching accounts no longer mixes up playback positions
*   Lock Screen widgets update when playback starts or stops
*   Cache Duration in Settings now does what it says
*   Now Playing artwork always follows the episode that is playing
*   A bad time reading from the player, or shutting the player down on a background thread, can no longer crash the app

### ☁️ YourPods Cloud (optional)
*   **Nothing here is needed for gPodder, Nextcloud or Vault Mode.**
*   **YourPods Ultra** (optional subscription) — Everything in Pro, plus AI-enhanced transcripts, chapters for shows that don't publish them, and topics, key points and summaries for the episodes you choose. Every Ultra purchase card says what Ultra sends and that it is an AI feature. **Private and paid feeds never leave your device for Ultra.**
*   **Pro** syncs your Up Next, settings, podcast groups (now including which group each show is in) and playlists through our servers, and adds the web player.

### 📱 Platform & Requirements
*   **iOS 18, watchOS 10 and macOS 26** — Unchanged. On-device transcripts need iOS 26 or later.
*   **Building from source needs Xcode 27** (Swift 6 language mode).

---

# What's New in Version 26.9.0

**October 2026** — A Home screen and tab bar you arrange yourself, favorite episodes, per-show speed with three new audio effects, CarPlay controls you choose, and gPodder and Nextcloud sync that finally hears what your other podcast apps did.

> **gPodder and Nextcloud sync are subscription-free — and always will be.** So is local Vault Mode. Everything YourPods does with your own server is free, in this release and in every release after it. There is no account to create, no trial, and no feature behind a paywall on that path.

### ✨ New Features
*   **Your Home Screen, Your Way** — Settings → Appearance → Home Screen lets you drag Home's sections into any order and switch off the ones you don't use. New sections show your Downloaded, Unplayed, In Progress, or Favorite episodes, or the latest from any podcast group. Nothing new is switched on for you: after updating, Home looks exactly as it did. iPhone and iPad.
*   **Your Tab Bar, Your Way** — Settings → Appearance → Tab Bar reorders the tabs, switches off ones you don't use, and adds Notes, Downloads, History, Favorites, or the full-screen Player as tabs of their own. iPhone keeps a five-tab limit; iPad has none. If Siri or a link sends you to a screen you've hidden, it opens as a panel instead of failing.
*   **Quick Actions You Pick** — Home's Quick Actions row now takes any of eleven buttons in any order: Refresh & Sync, Add Podcast, Search, Import, Resume, Sleep Timer, Shuffle Up Next, Notes, Downloads, History, and Stats. Resume and Shuffle Up Next are new. Your current two buttons stay as they are.
*   **Recently Updated, Bigger or Denser** — Show one to four rows of new episodes, with Default or Small artwork. Small fits about twice as many episodes per row. Settings → Appearance.
*   **Favorite Episodes** — Tap the star on any episode. Favorites appear as an optional tab, a Home section, a Library filter, and a swipe action. A star survives marking the episode played, hiding it, or unsubscribing from the show. Episodes no longer in your library are listed under "Not in Your Library". Favorites stay on the device unless you use YourPods Pro.
*   **Episode Order per Show** — Each show's page has a sort button: Newest First, Oldest First, Season & Episode, or Unplayed First. A serial can run from the beginning while your daily news stays newest first. Season & Episode follows the show's own numbering and puts trailers and bonus episodes at the end.
*   **Select Several Episodes** — Select on a show's page turns the list into checkboxes. Mark any set Played or Unplayed, or Hide or Unhide them together. Select All respects the filters you have on.
*   **Undo for Bulk Actions** — Every bulk and multi-select action leaves an Undo on the show's page for 30 days, even after you close the app. Undo puts each episode back exactly as it was, partial positions included. **Unhide All Episodes** restores a show's hidden back catalogue in one step. "Hide Older Episodes" is now called **Hide All Unplayed Episodes**, because that is what it always did. Confirmations now count only the episodes that will actually change.
*   **Hiding Is No Longer Playing** — Hiding an episode used to mark it played, so a new 360-episode subscription said "357 played" straight away. Those episodes showed up as played in counts, the app badge, filters, and stats. Hiding now only hides. Affected libraries are repaired once, automatically. The repair only clears played marks you provably never made.
*   **A Real Downloads Screen** — Downloaded episodes can finally be played from Downloads. Group them by show, by download date, or by size. Total size and Delete All are in the toolbar menu. Open Downloads from the Library toolbar or add it as a tab.
*   **Library Sort** — Sort your podcasts Custom, A–Z, Recently Updated, or Most Unplayed. Your hand-arranged Custom order is never overwritten by trying the others.
*   **Play from Any Row** — Every episode row has a play button next to download: it picks up where you left off, and starts a finished episode from the beginning. A new button in the full player opens Up Next without leaving it.
*   **Clip Links** — A shared link with both a start and an end time opens with a Play Clip button. Playback pauses by itself at the end, then you can replay the clip or keep listening. Finishing a clip never marks the episode played or moves Up Next along.
*   **Group Icons** — Renaming a podcast group opens a sheet with eighteen icons to choose from. VoiceOver names each icon.
*   **Floating Mini Player** — The mini player is now a rounded bar floating above the tab bar, on every iOS version and on the Mac.
*   **Liquid Glass on iOS 27** — Glass Style now works with iOS 27's Liquid Glass tint slider instead of competing with it. On iPhones running iOS 27 it offers Classic, Glass, and High Contrast Glass, and the mini player drops its extra dimming layer so it matches the tab bar. iOS 26 and the Mac are unchanged.

### 🎚️ Playback & Audio
*   **Per-Show Playback Speed** — Set a show's speed in its Listening Profile; every other show uses the new **Default Playback Speed** in Settings → Playback, which keeps your current speed. Changing speed from the player only affects what's playing now. Before, nudging one show to 1.5× changed every show. The player always shows the speed you're actually hearing.
*   **Trim Silence That Trims** — In earlier versions the switch did nothing you could hear. Pauses longer than about half a second now play at three times your speed, up to 5×, and your speed returns as soon as speech resumes. The ordinary gaps between phrases are left alone.
*   **Volume Boost** — For shows where one voice is much quieter than the other. It brings quiet passages up toward loud ones rather than turning everything up. It has a hard ceiling, so it can't distort.
*   **Voice Boost** — Makes voices clearer. It cuts low rumble such as traffic or air conditioning, lifts the range where consonants sit, and evens out speech slightly. Subtle by design, and it can't clip.
*   **Normalize Loudness** — Keeps the volume steady between a quiet show and a loud one, and between a quiet guest and the host. It adjusts gradually over seconds, so speech never pumps, and holds its level through pauses.
*   **Where the Effects Apply** — Each effect can be set per show in its Listening Profile, with a default in Settings → Playback. They aren't available on Apple Watch, in the web player, or on live or HLS streams, which play normally without processing.
*   **When an Episode Counts as Finished** — A new setting under Skip Outro sets how close to the end counts as finished. The default is one minute; set it to zero to turn it off. It never shortens the audio. Pressing next past that point now marks the episode played, on every account type, though never before 80% of the episode. Skip Outro on the last episode in Up Next also counts, and History's "episodes finished" uses the same rule.

### 🔄 Sync & Reliability
*   **Episodes Finished in Other Apps Leave Up Next** — On Nextcloud and gpodder.net, an episode finished in another app is now removed from Up Next: when the app opens, when the episode changes, and after every sync. Before, it stayed until you played it, played a few seconds, and skipped. The episode that's playing is never removed. **After updating, Up Next episodes already marked played leave on the first sync.**
*   **Finishes Show Up Sooner** — Other apps' listening history is fetched before feeds refresh, so their finishes appear within moments of opening YourPods, and a new episode you already finished elsewhere isn't auto-queued. On Nextcloud, YourPods also checks the last 72 hours, because apps like AntennaPod upload in batches hours later. On iPhone and iPad, reopening the app now runs a quick played-state check.
*   **YourPods Stops Overwriting Other Apps** — A paused episode used to re-send its position about once a minute, each time stamped as new. On Nextcloud and gpodder.net that beat a later finish from another app. A pause is now sent once, stamped with the moment you paused, and nothing is sent after an episode is marked played. One trade-off: if the app is closed mid-listen, up to the last minute of progress waits on the device until you next play, pause, or seek.
*   **Mark as Unplayed, Both Ways** — Nextcloud's gPodder Sync app doesn't keep the standard "unplayed" signal, so YourPods now sends one it does keep. A mark-unplayed made in another app now clears the episode here too, unless Conflict Resolution is Always Device. Pressing Play on a finished episode takes its finished mark off and tells your other devices.
*   **Old History Can't Beat New Progress** — Nextcloud and gpodder.net send times without a time zone, and YourPods read them as "right now". A position from years ago could overwrite one from a minute ago, or raise a false conflict. Those times are now read as UTC, and an unreadable time counts as oldest.
*   **No More Skipped Changes** — YourPods now only uses the sync checkpoint the server sends. Before, it guessed — sometimes from another device's fast clock — and skipped subscription changes and listening progress from other devices. A podcast the server no longer lists now leaves your library, with its downloads and positions kept. Settings → Force Pull from Server re-reads your whole history.
*   **gpodder.net Device Fix** — If you'd changed your Device ID, playing something before the first sync could register a device named `yourpods-ios` and stop subscriptions from syncing for that session. Before removing a `yourpods-ios` device on gpodder.net, check your Device ID: if it reads `yourpods-ios`, that device is yours and holds your subscriptions.
*   **Partly Played Stays Partly Played** — An episode paused partway through no longer flips to played after a sync because its stored length was too short. A finish from another app now counts even when the feed overstates the episode's length. Leaving an episode records where you left it. Marking an episode played on a show that publishes no length no longer resets its position to zero on your other devices.
*   **Fewer Conflicts, Answers That Stick** — The conflict sheet no longer asks you to choose between this device and itself, or labels your own position "Other Device". Your answer is now queued and retried until the server confirms it. With Server Wins, a nearly finished episode from another app no longer jumps to its last seconds. Pull-to-refresh on All Recent Episodes and Siri's "Check for new episodes" now follow your Conflict Resolution setting.
*   **Sync That Doesn't Stall** — A sync cut short by leaving the app, or by iOS ending a background refresh, no longer counts as done and blocks the next one for five minutes. The sync error banner names the real problem instead of "cancelled".
*   **Your Library Is Never Thrown Away by Mistake** — If YourPods couldn't open its library at launch, for example when iOS started it in the background before the first unlock after a restart, it deleted the library as corrupt. Now only a library that is provably corrupt is ever reset.
*   **Notes Save Safely** — Notes are written with the same crash protection as the rest of the library. If a note can't be saved, the sheet stays open and says so, and Siri's Bookmark This Moment tells you instead of confirming. Deleted notes no longer come back.
*   **OPML Import Keeps Your Folders** — Importing an OPML file only put the first podcast of each folder into its group; every other podcast landed outside. All of them go in their folder now, and nested folders become groups of their own. To fix an earlier import, import the same file again. Nothing is duplicated, but the file's per-show speed and skip settings are applied again.
*   **Moved Feeds Keep Working** — A podcast whose feed moved no longer stops updating, or disappears from your library for good when a save is interrupted.

### 🚗 CarPlay & Apple Watch
*   **Choose Your CarPlay Controls** — Pick three controls for CarPlay's Now Playing screen, in your own order, from eight: playback speed, previous and next chapter, mark played, Trim Silence, Volume Boost, favorite, and sleep timer. Speed is one button that shows the current rate and steps through speeds. CarPlay's More button lists the rest, with a back button. Settings → Appearance → CarPlay.
*   **New in the Car** — Mark Played advances to the next episode just as it does on the phone. Favorite, Volume Boost, and a sleep timer (5, 15, 30, or 60 minutes) are reachable while driving for the first time. Tapping the podcast name on Now Playing opens the show.
*   **CarPlay in Your Language** — Every CarPlay tab, heading, status line, empty state, and button label was English whatever your phone's language. All of it is now translated, with button labels shortened to fit where needed.
*   **CarPlay Stays Where You Left It** — Auto-advancing or a background sync no longer throws you back to the tab bar. Up Next shows reorders and positions synced from other devices. Tapping an Up Next row resumes from the live position, not one captured when the list was drawn.
*   **CarPlay Lists Match the Phone** — CarPlay now honours Hide Played and leaves out hidden episodes. Hides and unhides reach CarPlay and Apple Watch straight away.
*   **CarPlay Fixes** — Tapping two episodes in quick succession no longer quits the app mid-drive. Replaying a finished episode starts it from the beginning instead of marking it finished again a second later. Chapter buttons are disabled on episodes without chapters. List artwork loads at row size, with an 8-second limit on weak connections.
*   **Watch Artwork** — Episodes without their own image now show the podcast's artwork on Apple Watch, and a broken image falls back to it instead of a blank square. Now Playing keeps its artwork when the next episode starts. Covers are decoded at display size, so a huge one can't exhaust the watch's memory.
*   **Watch Downloads** — A failed download, such as a server's "not found" page, was saved and played in place of the episode from then on. Now only a successful download is kept. Progress and mark-as-played from the watch keep the time they actually happened, even when they reach the iPhone hours later.

### 🛡️ Privacy & Security
*   **Private Feed Passwords Stay Private** — The username and password for a private feed were sent on to any server the feed or its audio redirected to, often several tracking companies per episode. YourPods now sends them only to the server you gave them to, never over a downgraded unencrypted connection. If a feed's audio is hosted elsewhere and that host refuses to serve it, you get a retryable playback error instead.
*   **One Fixed User-Agent** — Streaming used to identify as generic AppleCoreMedia, while downloads carried a string that changed with every build. Every request now sends the same fixed identifier, `YourPods/1.0 (+https://yourpods.app/; iOS podcast app)`, with macOS and Apple Watch variants. The app's version is never sent to podcast hosts, so they can't use it to single you out.
*   **P3 Strips More** — Privacy Preserving Playback now also removes a family of per-request advertising parameters left on the final audio address.
*   **P3 Says What It Does** — The P3 screen, the per-show Privacy setting, and the App Store description no longer claim P3 bypasses dynamic ad insertion. It never did. P3 removes tracking redirects; it is not an ad blocker.
*   **P3 on Handed-Over Episodes** — On YourPods Cloud accounts, an episode picked up from another device, or rebuilt by Up Next sync, played with P3 off and without its chapters. Both are now kept, using your per-show or global setting.

### 🚀 Performance
*   **Faster Feed Refresh** — Ten feeds load at once continuously, so one slow feed no longer holds up the rest, and a dead host is dropped after 30 seconds instead of 60. Background refreshes and cold launches skip feeds that haven't changed, because YourPods now remembers them across restarts.
*   **Nextcloud Notes Sync Sends Only What Changed** — Each sync used to upload every note you'd ever written, one request at a time. Now only edited notes go up, matched by content rather than timestamp.
*   **No More Whole-Library Scans** — Saving your position during playback, opening shared links, Siri's play commands, Apple Watch progress updates, and the post-sync Up Next cleanup each read your whole library. Now each one finds just the episode it needs. That also stops iOS killing long background listening sessions.
*   **Smoother Screens** — A podcast's page sorts its episodes once per update instead of eighteen times. Download progress redraws just its row, and the mini player and Up Next no longer rebuild on every playback tick.
*   **Artwork Off the Main Thread** — Artwork is read and decoded in the background at a bounded size, so scrolling past huge covers doesn't hitch. Skipping quickly no longer leaves a placeholder or the previous episode's image in the mini player.
*   **Snappier Launch and Play** — Claiming the audio system no longer blocks the interface at launch, on play, or between episodes.
*   **Now Playing Widget Battery** — The widget prepared 24 copies of itself, each with its own artwork, every time an episode played. It now prepares one, and its progress bar moves continuously instead of in 30-second steps.

### ♿ Accessibility & Localization
*   **VoiceOver Hears the Selection** — The playback speed grid, the Library filter row, and the Glass Style picker now announce which option is selected. Six icon-only toolbar buttons now have names: Add Podcast, View Options, Close Player, Refresh, New Group, and Export Notes. In Icon Only mode, tabs announce their real names.
*   **More of the App in Your Language** — 66 pieces of text that skipped translation now appear in German, Spanish, French, Italian, and Dutch, including bulk-select controls, the Siri command list, swipe actions, and download menus. Playback, account, and sync errors are translated too, including on the Lock Screen and in CarPlay. New-episode notifications use each language's plural rules.

### 🖥️ Mac
*   **Mac Stability** — Opening Chapters or the Transcript on the Mac quit the app every time. So did opening the full player, first-run setup, profile switching, adding a profile, and the sync-conflict prompt. All of them open normally now.
*   **iPad App on a Mac** — Every switch back to the window ran a full sync. Now a full sync runs at most once a minute, and other switches just ask what's playing, so handoff from your iPhone stays instant.
*   **Narrow Windows** — Recently Updated no longer draws over the section below it in a narrow Mac window, Split View, or Stage Manager.

### 🐛 Bug Fixes
*   "Remove downloads after 1 week / 1 month" now actually removes them; it never worked in any earlier version. To avoid emptying your library at once, every existing download gets its full week or month from this update
*   Playback recovers by itself when iOS restarts its audio system, which often happens around Siri or a spoken notification. You no longer have to force-quit to get sound back
*   A dead stream stops after five attempts with "Playback failed" instead of retrying forever, and a single dropout shows "Reconnecting…" instead of failing early. A pending retry no longer restarts audio you paused, stopped, or switched away from, or that the sleep timer ended
*   Tapping an episode while another is loading always plays the one you tapped, and starting an episode during a sync can no longer mix two episodes' audio and details
*   Skip forward and back no longer jump to the start of an episode whose length isn't known yet
*   A failed download offers Retry Download instead of spinning forever
*   Password-protected feeds: Up Next downloads and playback keep the sign-in after a relaunch, and an interrupted download resumes at next launch. A refused download is never saved as the episode, and earlier ones repair themselves
*   Episodes shorter than a show's Skip Outro setting play instead of being skipped and marked played instantly
*   In Progress shows only started, unfinished episodes. Downloaded and In Progress no longer list shows that open to an empty page, and Unplayed includes episodes from feeds without usable dates
*   Play Next on an episode already in Up Next moves it to the top, and marking the playing episode played from the Library's Episodes view advances like everywhere else
*   Episodes added from search keep their feed identity, so their downloads, played state, and Up Next entries are recognised
*   Episodes synced from another device show their chapters in the player, not only in Episode Details. A chapters or transcript server's error page is no longer cached for a day
*   Titles from hosts such as libsyn no longer show "&amp;"; existing titles correct themselves when the feed next changes
*   A feed with an impossibly long duration or chapter time no longer crashes every refresh
*   Episode rows on small iPhones no longer break their date line into a column of single letters
*   The "Queue Sync Strategy" setting, which was never connected to anything, has been removed

### ☁️ YourPods Cloud (optional)
*   **Nothing here affects gPodder, Nextcloud, or Vault Mode** — These are fixes for the optional YourPods Cloud account. Everything above works without one.
*   **Requests That Now Arrive** — On Free Sync and Pro alike, several requests were sent in a form the server didn't read. Hides and unhides, iPhone listening for Stats, Change Password, sync-profile renames, and the listening history uploaded when you first connect an existing library all arrive now. Server times with fractional seconds are read correctly, so old positions no longer overwrite new ones.
*   **Up Next and Handoff (Pro)** — Play Next keeps its place on your other devices. A fresh install can no longer empty the account's queue. When another device takes over, the episode you were paused on goes back to the top of Up Next instead of vanishing, and a paused episode no longer jumps to one from days ago.
*   **Notes and Groups (Pro)** — Notes written on iPhone no longer appear twice, and libraries of more than 50, 200, or 1,000 notes now sync in full. The newer edit or delete wins. Podcast groups are no longer wiped by sync, and keep their order and icons on other devices.
*   **Settings (Pro)** — Resetting a show's setting to Default now sticks on other devices. Settings sync no longer stops entirely when it meets a setting this version doesn't know. A Free account no longer repeatedly uploads what only Pro syncs.
*   **What Pro Syncs This Release** — Arranging Home, the tab bar, Quick Actions, and CarPlay controls is free on every device. Pro also carries them, plus favorites, per-show audio effects, and episode order, between your devices.

### 📱 Platform & Requirements
*   **macOS 26 or later** — The Mac app now needs macOS 26, up from macOS 14. Macs on macOS 14 or 15 keep the version they have.
*   **iOS 18 and watchOS 10** — Unchanged.
*   **Home, tab bar, Quick Actions, and CarPlay layouts** — Arranged on iPhone and iPad.

---

# What's New in Version 26.8.0

**August 2026** — Timestamped episode notes you can export anywhere, chapters read straight from the audio file, a Now Playing widget with real controls, five new languages, and sync that stops losing your place.

> **gPodder and Nextcloud sync are subscription-free — and always will be.** So is local Vault Mode. Everything YourPods does with your own server is free, in this release and in every release after it. There is no account to create, no trial, and no feature behind a paywall on that path.

**Version numbers changed.** YourPods now uses calendar versioning — `yy.mm.vv`, for the year, the month, and the release's index within that month. This release is 26.8.0; it's what 2.0.5 would have been.

### ✨ New Features
*   **Episode Notes** — Save a timestamped note at any point in an episode, from the player, the mini player, or episode detail. Give a note a colour and comma-separated tags, then browse everything you've written from the Notes button in the Library toolbar, grouped by episode and filterable by tag. Free for everyone, on iPhone, iPad, and Mac.
*   **Notes from Chapters and Transcripts** — Long-press a chapter or a transcript line and choose Add Note. The note is stamped at that exact position and keeps the chapter title, or the quoted transcript line, as context.
*   **Markdown Export** — Export your notes as a single Markdown file with YAML frontmatter, grouped by episode, with timestamps, chapter titles, quoted transcript lines, and hashtags. Send it anywhere through the share sheet.
*   **Obsidian Export** — Send notes straight into an Obsidian vault. Set your vault name and mode in Settings → Notes: write a note under "YourPods Notes/&lt;Podcast&gt;", append to today's daily note (needs the Advanced URI plugin), or hand a `.md` file to the share sheet. iPhone and iPad.
*   **Nextcloud Notes** — If you sync with your own Nextcloud server, your notes can go there too: as Markdown files in a folder you choose, or as real notes in the Nextcloud Notes app, filed under a YourPods category per podcast. Sync on demand or automatically on every sync, using the credentials you already saved.
*   **Now Playing Widget** — A Home Screen widget in small, medium, and large. Artwork, episode and show title, and a progress bar with a live-counting elapsed time. Medium and large add play/pause, skip back, and skip forward buttons; large also lists the next four episodes in your Up Next queue.
*   **Liquid Glass** — On iOS 26 the mini player, player controls, Home cards, search cards, and stat cards render with Apple's Liquid Glass material. A new Glass Style setting (Settings → Appearance) picks between Classic, Clear Glass, Glass, and High Contrast Glass. Reduce Transparency and Increase Contrast override the choice automatically, and before iOS 26 the app keeps its classic materials.
*   **Library Episodes View** — The Library's overflow menu now switches between Podcasts and Episodes. Episodes is one flat list across every show that honours the All, Downloaded, Unplayed, and In Progress filters, arranged Newest First, By Date (Today / This Week / Earlier), or By Show. Each row gets an add-or-remove-from-queue button.
*   **Episode Search** — Library search now searches episode titles across every subscription, not just show names. Matches appear in their own Episodes section, and a Search Details pill extends the search to episode descriptions with the matching text shown as a snippet.
*   **Auto-Hide Unplayed Episodes** — Optionally hide unplayed episodes published more than 7 to 90 days ago, on launch and on every refresh. Downloaded and part-listened episodes are left alone, and a per-podcast override can raise or disable the threshold. Settings keeps a per-podcast log with Undo All for 30 days.
*   **Episode Swipe Actions** — Swipe an episode row to run an action. Settings → Episode Swipe Actions assigns Add to Queue, Play Next, Mark as Played, Hide, or Play Now to the left and right swipe (defaults: right is Play Next, left is Add to Queue). Works in podcast detail, the Library Episodes view, and the full Recently Updated list.
*   **Share Links** — Share Episode, Share Podcast, and Share Position now produce a share.yourpods.app link instead of pasting the show's website or the raw audio URL. Share Position bakes in your current timestamp, and the caption reads "Episode at 5:42 — Podcast". Links are minted with Apple's device attestation (App Attest on iPhone and iPad, DeviceCheck on Mac), so no account is required — and if a link can't be created, the share still goes out as plain text.
*   **Opening a Share** — A YourPods episode or podcast link now opens in the app. If you already follow the show you land on the episode sheet, or on the show in your Library. If you don't, a preview sheet shows the artwork, title, and description with Play, Play from the shared timestamp, Add to Queue, and Follow Show.
*   **Sign in with Nextcloud** — Connect a Nextcloud server by logging in through your browser instead of hand-creating an app password. Your credentials stay in the browser, and a "Re-authenticate with Nextcloud" button in the profile editor refreshes access when it expires. Manual app-password entry is still there for servers that don't support it.
*   **AirPlay in the Mini Player** — An output picker now sits beside the skip-forward button. Tap it to send audio to AirPlay speakers or a Bluetooth device; the icon highlights while an external route is active.
*   **Pause on Disconnect** — Playback pauses when your headphones are unplugged or a Bluetooth or AirPlay device drops, instead of continuing on the speaker. Switching from headphones to another output doesn't pause.
*   **Control Center Media Suggestions** — Episodes you play are donated to the system, so YourPods can appear in Control Center and Lock Screen media suggestions with the episode's title, show, and artwork.

### 🎧 Chapters & Transcripts
*   **Embedded Chapters** — YourPods now reads chapters embedded in the audio file itself — ID3 chapters in MP3, chapter atoms in MP4 and M4A — so mainstream shows that ship chapters in the file finally show them. Embedded chapters win over feed chapters because they stay aligned with the audio actually playing, including after dynamic ad insertion.
*   **Chapter Artwork** — Chapter images now show while you listen. The full player and mini-player artwork switch to the current chapter's image, and the lock screen, Control Center, and CarPlay Now Playing image update at every chapter boundary. Chapter thumbnails appear in the chapter list too.
*   **One Chapter List Everywhere** — Chapters are resolved once for the playing episode and shared by the full player, mini player, Home now-playing card, chapter list, CarPlay chapter buttons, and Siri, instead of each screen fetching its own copy. Chapters for a restored episode load at launch, before you press play.
*   **Transcript Search** — Search inside a transcript from the transcript sheet. Matches are highlighted, the toolbar shows "3 of 12" with up and down buttons to jump between them, and auto-scroll pauses while you're searching. Tapping a match still seeks there.
*   **More Transcript Formats** — Transcripts published as Markdown or RTF now render as readable text, alongside SRT, VTT, JSON, plain text, and HTML. Format is decided from the type the feed declares, then the URL, then the file's contents — and a mislabeled transcript falls back to plain text instead of the Transcript button quietly disappearing.
*   **Late-Published Transcripts** — An episode queued before its transcript was published now shows the transcript once the feed has it.
*   **Cleaner HTML Transcripts** — HTML transcripts no longer leak page titles, stylesheet, or script text into the body, and curly quotes, dashes, and numeric character codes decode correctly instead of showing as raw entities.

### 🗣️ Siri & Shortcuts
*   **32 Shortcuts Actions** — Up from 13. New ones include next and previous chapter, restart episode, extend the sleep timer, check for new episodes, download your queue or a show's latest episode, mark played and play next, clear the queue with a confirmation prompt, open a show or your queue, and bookmark the moment you're listening to. Ten of them carry "Hey Siri" voice phrases — Apple's cap.
*   **Actions That Return Values** — Get Current Episode, Get Queue, Get Podcasts, What's Next, Get Listening Stats, and Get Share Link hand back real values you can chain into your own automations. Episodes carry title, show, position, remaining time, played state, and a deep link.
*   **Pick a Show, Don't Type It** — Play Podcast and Play Latest Episode now take a real show from your library instead of typed text, with a picker showing each show's artwork and author, and match what you say against your subscriptions.
*   **Siri That Actually Answers** — Every voice command runs the real action and waits for it to finish before Siri replies, so playback controls work even when the app was suspended. Siri reads back what actually happened: the episode and show it started, how many episodes are in your queue, "Up next is …", your listening minutes, or an honest reason when it can't help. "What's playing?" now names the episode instead of telling you to open the app.
*   **Bookmark This Moment** — Ask Siri or run a shortcut to save a timestamped note on whatever is playing, with optional dictated text. It works without opening the app, so it can hang off a Back Tap or an automation.
*   **Get Share Link** — Ask Siri or run a Shortcut to get a link to what you're playing, stamped at the current moment, without opening the app.
*   **Siri & Shortcuts Settings** — A new Settings screen lists every voice phrase with an example of what to say, shows tips for bookmarking, playing your queue, and checking for new episodes, and opens the Shortcuts app straight to YourPods' actions.

### 🌍 Localization
*   **Five New Languages** — YourPods is now available in German, Spanish, French, Italian, and Dutch alongside English, with over 1,080 strings translated in each. The app follows the language you set for it in iOS Settings or macOS System Settings.
*   **Every Surface Translated** — The Apple Watch app is translated too, including its player, queue, chapter list, sleep timer, and download screens, as are the Home Screen widgets, the Lock Screen Live Activity, and the watch complication.
*   **Siri in Your Language** — The voice phrases for playback, your queue, skipping, playback speed, and the sleep timer are translated, and everything Siri says back is translated too.
*   **Localized VoiceOver** — VoiceOver labels, hints, and actions are translated as well, so screen-reader users hear the app in their own language on iPhone, iPad, Mac, Apple Watch, and in widgets.
*   **Grammar and Formatting That Fits** — Episode counts and durations use each language's own plural rules, so you get "1 Folge" and "12 Folgen" rather than one shape for both, and durations read naturally per language — a two-and-a-half-hour episode shows as "2 Std. 30 Min." in German instead of "2h 30m".
*   **Translation Notice** — The first time YourPods opens in a language other than English, it explains that the translations are AI-assisted and may read a little off, and links to support so you can report anything wrong. Settings gains a Language & Translation section with the resolved language, a shortcut to where iOS or macOS lets you change it, and a link to report a problem.

### ⌚ Apple Watch & CarPlay
*   **Sleep Timer on Apple Watch** — 15 minutes, 30 minutes, an hour, or end of episode, from the watch player. The button shows the time remaining, and the timer still stops playback if the episode is buffering when it expires.
*   **Playback Speed on Apple Watch** — Tap the speed button to cycle 0.75× through 2×. The choice is remembered on the watch; long-press to go back to matching your iPhone.
*   **Now Playing Page on the Watch** — The watch app now includes the system Now Playing page alongside the player, for Digital Crown volume, transport controls, and the output-device picker.
*   **Watch Skip Buttons Match Your iPhone** — Skip back and skip forward use your configured intervals instead of a fixed 15 and 30 seconds, on the watch player, the iPhone remote screen, and the watch's Now Playing controls.
*   **Watch Library Browsing** — Opening a podcast on the watch returned a list that spun on "Loading episodes…" forever, because the iPhone and the watch disagreed on the payload field names. Episode lists load now, and the screen shows a real "No Episodes", "Couldn't Load Episodes" (tap to retry), or "iPhone Not Reachable" state instead of spinning.
*   **Watch Complications** — Complications now show what's playing, what's up next, and your queue count. Nothing ever wrote that data before, so they were always empty. Playing, pausing, or a queue change on your phone updates them, and identical state is skipped so the watch's refresh budget isn't wasted.
*   **Watch Background Refresh** — The watch's scheduled refresh never ran: the task was scheduled without the identifier the handler matches on, and any fresh queue the iPhone replied with was discarded. The watch queue updates in the background now.
*   **Watch Progress Survives an Unreachable iPhone** — Position updates, mark-as-played, and queue removals from the watch are queued and delivered when the iPhone comes back, instead of being dropped when it was asleep or out of range.
*   **Watch Downloads** — Re-downloading an episode after relaunching the watch app created a second copy of the same file; filenames are deterministic now, so it doesn't. Audio no episode references anymore is cleaned up automatically, while episodes you downloaded yourself are kept until you delete them. Downloads started from Recently Updated or a podcast's episode list correctly show as downloaded.
*   **Watch Battery** — Auto-advancing with the screen off no longer restarts the once-per-second progress timer for the rest of the session. Artwork is decoded at a bounded size, downloads no longer hold the radio open indefinitely, and the iPhone stops re-sending the whole queue on every position tick.
*   **Watch Playback Errors** — Starting playback with no headphones connected says "Connect Bluetooth headphones and try again" instead of a raw error, and a failed stream releases the player instead of leaving the watch stuck. Chapter times past an hour show as 1:05:00 rather than 65:00.
*   **Watch Accessibility** — Queue rows, Now Playing on iPhone, Library, chapters, and the speed and sleep-timer buttons on the watch have spoken VoiceOver labels and values, with times read as durations rather than digits.
*   **CarPlay Chapters** — The CarPlay chapter-skip buttons only recognized chapters from a separate chapters file or the episode description, so shows with chapters embedded in the audio or inline in the feed did nothing. CarPlay uses the same chapter list as the rest of the app now.
*   **CarPlay Offline Now Playing** — Tapping an episode in the car with no signal used to show a black Now Playing screen with a creeping progress bar. It now shows the title, your saved position, the episode length, cover art (cached, or a YourPods placeholder instead of the system grey note), and a paused state with an honest "No connection" message.

### 🛡️ P3 Privacy Preserving Playback
*   **More Trackers Blocked** — P3 now removes 39 tracking prefixes covering 25 analytics services, up from 31 hardcoded patterns. The list ships with the app as a snapshot of the OPAWG public prefix registry plus a curated supplement, adding Blubrry, Podkite, Podder, Podcards, Glystn, Voxalyze, and Médiamétrie, plus extra hosts for services already covered.
*   **P3 Keeps Working When Trackers Change Their URLs** — Instead of one hardcoded path pattern per service, P3 recognises a tracker by its host and then finds the real audio URL by scanning the path. URLs that were silently missed because a service used a different path shape are stripped now, and any subdomain of gum.fm or proxycast.org is covered rather than just one.
*   **More Tracking Parameters Removed** — Alongside `utm_*`, P3 strips AdsWizz attribution parameters (`awCollectionId`, `awEpisodeId`), while signed playback parameters such as `token` and `expires` are left untouched so playback still works.
*   **P3 No Longer Rewrites Dynamic Ad-Insertion URLs** — Hosts such as Megaphone and AdsWizz serve the audio themselves with ads stitched in, so there is no inner URL to reveal, and rewriting them risked pointing playback at something that isn't the episode. P3 passes those URLs through untouched. P3 is a privacy tool, not an ad blocker.

### 🔄 Sync & Reliability
*   **Cross-Device Played State** — Finishing or marking an episode played on one device marks it played on the others, and un-marking it somewhere else clears the played state here instead of it coming back on the next sync.
*   **Mark as Played Survives Everything** — Marking an episode played goes into a durable outbox that retries on every sync until the server confirms it, so a dropped connection, a background kill, or an expired token no longer silently loses it. It also no longer produces a sync conflict against your own action moments later.
*   **Positions Can't Overwrite Each Other** — Playback positions are pushed with a per-episode version check, so two devices can't quietly overwrite each other's place in an episode. If both are playing it, each keeps its own position; if only one is, that one wins; if neither is, your conflict setting decides — and you're only asked when there's a real standoff.
*   **Clearer Sync Conflicts** — The conflict sheet says whose position each side is, and shows "Played" instead of a bogus end-of-episode timestamp when the server holds the episode as finished. Buttons read "All Local" and "All from Server", a recurring conflict says how many times it has come back, an "Always use this choice" toggle saves the side you pick, and every row and button has a full VoiceOver description.
*   **Conflict Resolutions That Stick** — Choosing a position writes it authoritatively to the server, so picking the earlier of two positions is no longer quietly refused and re-offered on the next sync. A conflict the server has already retired refreshes the list instead of leaving a dead prompt, and resolving while offline still applies on this device.
*   **Duplicate Conflicts After Re-Sync** — Re-syncing after dismissing a conflict no longer invents a second one with the device and server positions swapped.
*   **Positions When Switching Episodes** — Switching episodes records the exact position you left the previous one at. Before, the position reported was the one it had when it started playing, so anything you listened to in that session could be lost to other devices.
*   **Positions from Apple Watch** — Positions sent from Apple Watch are saved even when that episode isn't loaded on the phone, so resuming on iPhone picks up where the watch left off and never rewinds.
*   **Feed Address Changes** — When a show moves to a new feed address, your Accept or Keep decision is confirmed with the server before the library changes, so a failure leaves the prompt in place to retry instead of losing the decision. Declining stops the prompt reappearing on every sync.
*   **Positions Stay in Their Profile** — Listening positions, pending actions, and sync baselines are stored per sync profile, so switching between accounts — a gPodder server and a YourPods account, say — can't carry one profile's positions into another's conflict detection or push them to the wrong server. Existing data is migrated to the active profile on first launch.
*   **Export My Data** — Download everything a YourPods Cloud account has synced — subscriptions, playback history, settings — as a JSON file from the profile editor, and share or save it anywhere. Free and Pro accounts alike. (gPodder, Nextcloud, and Vault Mode libraries already export as OPML.)

### 🚀 Performance
*   **Faster, Lighter Sync** — YourPods Cloud accounts pull only what changed since the last sync instead of re-fetching the whole listening history; hidden and played state arrive in the same request as positions, one fewer call per sync; and independent steps run in parallel. A sync with nothing new writes almost nothing to the database instead of rewriting every unchanged episode, and the heavy writes moved off the main thread.
*   **Background Sync Priorities** — Background refresh now syncs playback positions, played state, and the queue before refreshing feeds, so the roughly 30 seconds iOS allows are spent on what you notice first. It stops cleanly at step boundaries when time runs out, and a window of changes is only marked received once it has actually been applied, so an interrupted sync re-delivers instead of dropping.
*   **Refresh Skips Feeds That Haven't Changed** — YourPods sends ETag and If-Modified-Since with each feed request and understands a 304 Not Modified reply, so a refresh only re-downloads feeds that actually published something.
*   **iPad App on a Mac** — Switching back to the window pulls the latest state after about two seconds instead of waiting out a five-minute debounce, and an in-progress sync is no longer cancelled every time the window loses focus — which is why it could sit on stale now-playing and queue state.
*   **Stability** — Database writes are held open by a background-task assertion so iOS can't kill the app mid-write when it suspends, and a save is skipped rather than risked when the system grants no background time. A corrupt WAL index file left by an earlier crash is cleared at launch, breaking the crash-on-launch loop it caused.

### 🐛 Bug Fixes
*   Downloaded episodes play in airplane mode — a downloaded episode could still try to stream and stall when the queue advanced with no network
*   Marking the episode you're listening to as played from Home or an episode list now advances to the next episode in Up Next, or stops when Up Next is empty
*   A new date parser handles date-only pubDates, timestamps without seconds, asctime, full month names, "Sept", slash-separated dates, European time zone names, trailing zone comments, and fractional seconds — episodes from those feeds now show the correct date, sort correctly, and are no longer skipped by Recently Updated
*   Episode lists no longer reshuffle when episodes share a publish timestamp or have none — ties break by season, episode number, and the feed's own document order, consistently on the podcast screen, in CarPlay, and when picking the next episode
*   Recently Updated gives every show a slot before a prolific show fills the rest; the window widened from two to three months, a "+N more" card opens a full All Recent Episodes list, and how many episodes it shows is now a setting (9 to 36, default 27, up from a fixed 12)
*   Hide and Unhide are now in the context menus and VoiceOver actions of Home's episode cards, the mini player, Up Next rows including the currently playing episode, and the podcast preview sheet
*   Episode rows show a Queued badge when the episode is already in Up Next, and offer Remove from Queue instead of Add to Queue
*   The sleep timer sheet scrolls and can be dragged to full height, so its controls stay reachable at large text sizes
*   The watch complication and Lock Screen widgets no longer paint a solid blue block behind their content
*   The Your Data & Privacy screen lists episode notes among the data stored for a YourPods Cloud account

### ☁️ YourPods Cloud (optional)
*   **Free Sync and Pro** — The optional YourPods Cloud account is now two tiers. **YourPods Free Sync stays free** and keeps your subscriptions and listen positions in sync. **YourPods Pro** adds the web player, cross-device Up Next handoff, and notes sync. Pro is tied to your account rather than the device you bought it on, so a subscription started on the web unlocks the app and the other way round; Restore Purchase brings it back on a new device. Pricing lives on the App Store listing.
*   **This changes nothing for self-hosters** — gPodder, Nextcloud, and Vault Mode are free, complete, and always will be. Episode notes, notes export to Markdown and Obsidian, notes sync to your own Nextcloud, P3, transcripts, chapters, CarPlay, and the Apple Watch app all work without any YourPods account at all.
*   **Up Next handoff is the one Pro-only sync** — gPodder and Nextcloud servers sync your subscriptions and listening positions, which is what the gPodder protocol carries; they don't carry a queue. If you want Up Next to follow you between devices, that's what Pro adds.

### 📱 Platform & Requirements
*   **iOS 18 or later** — This release raises the minimum iPhone and iPad requirement from iOS 17 to iOS 18. macOS 14 and watchOS 10 are unchanged.
*   **Liquid Glass needs iOS 26** — Before that the app keeps its previous materials.
*   **Calendar versioning** — Version numbers move from the 2.0.x semver line to `yy.mm.vv`.

---

# What's New in Version 2.0.4

**June 2026** — P3 strips trackers before playback. New episode alerts land on time. Background sync finally works. Plus 50+ fixes.

### ✨ New Features
*   **P3 (Privacy Preserving Playback)** — Strips known tracking redirects from episode URLs before playback even starts, so your device never contacts them. Enable globally or per-podcast. Your P3 preference syncs across all devices. Green shield icon on Now Playing when active.
*   **New Episode Notifications** — Local push notifications when background refresh discovers new episodes. Per-podcast controls: notify for all or pick your favorites. Stale episode delivery ensures you never miss an episode, even when iOS skips a background refresh. 100% local — nothing sent to any push notification server.*
*   **Hidden Episodes** — Hide episodes to declutter your feed without affecting listening stats. "Hide Older Episodes" for batch cleanup on large back catalogs. Hidden state syncs across devices via YourPods Sync.
*   **Clear Queue** — One-tap clear from the Up Next overflow menu. "Clear Up Next" keeps the current episode playing, "Clear Everything" stops playback. Respects your queue removal preference.
*   **Episode Activity** — Chronological list of your played episodes with progress, timestamp, and device. Sort by Recent or By Podcast. Available for YourPods Sync users.
*   **App Icon Badge** — Show unplayed episode count on the app icon. Independent from notifications — configure each separately.
*   **Custom gpodder.net Server Address** — Point at your own gpodder.net-compatible instance. Self-host your sync with any server that speaks the gPodder protocol.
*   **Download from Any Context Menu** — Long-press episodes anywhere in the app to download. No need to navigate to the episode detail screen first.
*   **watchOS: Recently Updated** — The 10 most recent unplayed episodes right on your Apple Watch home screen. Tap to play directly on your wrist.

\* *Due to iOS background limitations, notifications might not always fire. Data never leaves your device.*

### 🔄 Sync & Reliability
*   Background refresh actually works now — respects your toggle, uses your refresh interval, re-schedules on every background entry
*   Incremental sync — only fetches changes since your last sync, not the entire history
*   Batched per-podcast settings sync — one HTTP call instead of one per podcast
*   Fixed mark-as-played not syncing across devices
*   Fixed episodes showing wrong position after cross-device sync
*   Fixed subscription drift — podcasts deleted on another device are now properly removed
*   Fixed replayed episodes finishing instantly
*   AutoPilot global settings now sync to server
*   Per-podcast settings (speed, skip, privacy) sync bidirectionally

### 🚀 Performance
*   6× faster feed refresh (concurrent fetching with real-time progress display)
*   95% reduction in disk I/O during playback — progress, action map, and queue persistence all throttled and batched
*   Faster initial playback on slow networks (10s buffer)
*   Eliminated audio engine data races with compile-time MainActor isolation

### 🐛 Bug Fixes
*   Skip outro actually works during playback now
*   Per-podcast speed no longer leaks between episodes during auto-advance
*   Episode count now matches the actual RSS feed
*   Fixed watchOS freezing, background crashes, and watchdog kills
*   CarPlay: instant metadata display, offline artwork, network-aware recovery
*   Eliminated multiple crash vectors — data races, SwiftData corruption, WAL checkpoints
*   Stale episodes rotated out of RSS feeds are flagged and hidden from counts
*   50+ additional sync, stability, and crash fixes

---

# What's New in Version 2.0.3

**April 2026** — Podcast Groups, comprehensive VoiceOver support, true watch background audio, and 6× faster feed refresh.

### ✨ New Features
*   **Podcast Groups** — Organize your subscriptions into named folders (like "Tech" or "Comedy"), seamlessly bulk-move shows, and browse your groups right from your car dashboard in CarPlay.
*   **VoiceOver Excellence** — Comprehensive VoiceOver support across the entire app. Navigate episodes instantly using custom rotor actions, scrub through audio with adjustable seek bars, and hear dynamic, descriptive labels on all playback controls.
*   **True Watch Background Audio** — Play episodes directly from your Apple Watch and navigate the interface freely without your audio stopping. When an episode ends, your watch automatically advances to the next track.
*   **Enriched OPML Export** — When you export your subscriptions, your custom Podcast Groups and personalized Listening Profiles are now perfectly preserved.
*   **Smarter Chapters** — Expanded smart extraction engine recognizes even more timestamp formats from show notes, automatically generating chapters for you to navigate.
*   **Redesigned Now Playing Card** — The Now Playing card on your Home screen has been beautifully redesigned to feature larger artwork and clearer chapter displays.
*   **Streamlined Onboarding** — A brand-new welcome flow puts Vault Mode and gPodder Sync front and center, making it easier than ever for new users to get started.
*   **Download Network Setting** — Choose exactly when AutoPilot is allowed to download new episodes: Wi-Fi Only, Cellular Only, or both.
*   **Watch-Specific Data Saver** — Toggle Wi-Fi-only downloads specifically for your Apple Watch, independent of your iPhone, to help preserve your watch's battery.
*   **Intelligent Offline Feedback** — Beautiful new offline banners and one-tap retry buttons appear seamlessly when you lose your signal or a stream drops.
*   **Vault to Sync Upgrade** — Started local but ready for the cloud? Easily upgrade your local Vault Mode library to a gPodder sync server without losing a single subscription.
*   **Lightning Fast Sync** — Feed refreshing is now up to 6× faster, complete with a real-time progress display for massive libraries.

### 🐛 Polish & Performance
*   Added a preflight integrity check to gracefully recover from SQLite database corruption
*   Fixed an issue that could cause a gray screen when opening episode details
*   Fixed an issue where duplicate episodes could appear in your Up Next queue
*   Resolved crashes related to large-library syncing and watchOS launches

---

# What's New in Version 2.0.2

**February 2026** — Stability and reliability improvements built on the 2.0 foundation.

*   **SQLite corruption recovery** — Automatic detection and recovery from store corruption, including crash-sentinel protection for signal-level failures.
*   **Sleep timer: end of episode** — Stop playback automatically at the end of the current episode.
*   **Podlove chapter sync** — Chapters now refresh correctly for episodes synced before chapter support was added.
*   **Watch playback resolution** — Prioritizes local downloads for on-watch playback with streaming fallback.
*   **Battery optimizations** — Configurable watch sync intervals and reduced background timer overhead on iPhone.
*   **Improved download cleanup** — Time-based policies (1 week / 1 month) with per-podcast overrides.

---

# What's New in Version 2.0.1

**March 2026** — Quality-of-life improvements and 17 bug fixes.

### ✨ New Features
*   **Podcast Author on Bluetooth Displays** — The "Artist" field on car dashboards, Bluetooth speakers, and headphones with displays now shows the podcast creator name. The podcast name is shown as the "Album" field.
*   **Password-Protected Feed Badge** — Private feeds now show a padlock badge on their artwork in the Library and episode list, making protected feeds easy to identify at a glance.
*   **Editable Feed Credentials** — Feed credentials (username/password) can be edited from Podcast Settings for any protected feed. Credentials are stored securely on-device and never synced to any server.
*   **Queue Removal Preference** — Choose to just remove, remove and mark as played, or always ask when swiping to remove from Up Next.
*   **Long Press Context Menus** — Context menus on episodes in the library (Play, Play Next, Add to Queue, Download, Mark as Played, Details) and on Up Next queue items.
*   **Pull-to-Refresh** — Pull down on Library and Up Next views to refresh all podcast feeds for the latest episodes.
*   **Customizable Headphone Controls** — Choose what AirPods double-tap and triple-tap do: skip forward/back, jump to the next episode, or restart the current one.
*   **Download Cleanup Policy** — Choose when downloaded episodes are automatically deleted: once played, after 1 week, after 1 month, or never. Set a global default and override per-podcast.

### 🐛 Bug Fixes
*   Fix per-podcast AutoPilot setting silently overriding global default when opening Listening Profile sheet
*   Fix per-podcast download cleanup policy silently overriding global default when opening Listening Profile sheet
*   Fix downloads not being automatically removed when an episode finishes playing
*   Fix sync conflict popup appearing every time an episode finishes playing
*   Fix skip-outro putting the completed episode back in Up Next
*   Fix skip-outro draining the entire queue — periodic time observer could call skipToNext() multiple times
*   Migrate gPodder sync passwords from plain UserDefaults to iOS Keychain for secure storage
*   Fix playback position reverting to an earlier point when quitting the app
*   Wire the Conflict Resolution setting to actually control sync behavior
*   Fix sync conflict wizard reappearing on every app launch
*   Fix sync conflict wizard showing duplicate conflicts for the same episode
*   Fix completed episodes triggering spurious sync conflicts
*   Fix queue race condition where finishing an episode could mark all remaining queue episodes as "finished"
*   Fix password-protected podcast feeds failing to authenticate
*   Fix per-podcast skip intro/outro and playback speed settings (Listening Profile) not applying during auto-advance
*   Fix priority AutoPilot episodes not always appearing at the top of Up Next
*   Fix race condition where finishing one episode could auto-complete the entire Up Next queue

---

# What's New in Version 2.0

YourPods 2.0 is a **complete rewrite** in native Swift and SwiftUI.

### 🚀 Complete Native Rewrite
*   **100% Swift and SwiftUI** — Fully native app with faster launch times, smoother animations, and reduced memory usage.
*   **SwiftData** for local storage — Modern, Apple-native persistence layer replacing Hive/SQLite.
*   **Automatic migration** — Existing users seamlessly migrate subscriptions, queue, playback positions, profiles, and settings on first launch.

### 🚗 CarPlay Enhancements
*   **Recently Updated tab** — Browse new, unplayed episodes directly from CarPlay.
*   **Chapter navigation** — Prev/Next Chapter buttons on the Now Playing screen.
*   **Speed & silence controls** — Adjust playback speed and toggle trim-silence from CarPlay.
*   **Artwork placeholders** — Artwork always displays immediately with a placeholder while full images load.

### 🗣️ Siri & App Intents
*   **10 native Siri commands** — Play, pause, stop, resume, skip forward/backward, next episode, play latest, play specific podcast, set playback speed.
*   **Shortcuts integration** — All intents work as Shortcuts and can be added to automations.

### ⏱️ Per-Podcast Settings
*   **Auto-queue mode** (off / normal / priority), **auto-download**, **remove after playing**, and **archive on complete** — configurable per podcast and as global defaults.

### 🔐 Account & Sync
*   **Profile deletion** — Fully delete profiles and all associated data.
*   **Per-profile sync timestamps** — Switching profiles no longer causes stale syncs.
*   **Episode Activity view** — Inspect recent sync actions in Settings.

### ⌚ Apple Watch
*   **Standalone playback** with offline episode transfer.
*   **Watch complications** showing playback status.
*   **Configurable sync** — Choose how many podcasts sync to the watch.

### 🎵 Playback
*   **Native AVFoundation audio engine** — Rebuilt for Bluetooth reliability, Siri interruption recovery, and background auto-advance.
*   **Sleep timer** with configurable durations.
*   **Skip intro/outro** with per-second precision (0–120s).
*   **Trim silence** toggle.

### 🎨 Appearance
*   **Theme support** — System, light, or dark mode.
*   **Tab bar customization** — Text only, icon only, or both.
*   **Configurable start page** — Choose Home, Library, or Up Next as your default tab.

### Core Carried Forward from 1.x.x
*   Cross-Device Queue Sync via gPodder server
*   OPML Import & Export
*   Password-Protected Feeds (Patreon, premium)
*   Local Accounts (no server required)
*   Live Transcripts
*   Smart Chapters (RSS + ID3)
*   Dynamic Island & Live Activities
*   Listening Stats dashboard
*   Background Refresh
*   Unified Search (iTunes / PodcastIndex)
*   Bluetooth & Car Display Metadata

---

# What's New in Version 1.3.1

This update brings major new features, sync improvements, and playback reliability fixes.

### New Features
*   **Cross-Device Queue Sync:** Your queue now syncs across devices via your gPodder server. Pick up right where you left off on any device — no extra setup needed.
*   **OPML Import & Export:** Easily migrate your podcast subscriptions to or from other apps, or back up your library.
*   **Password-Protected Feeds:** Subscribe to private RSS feeds (Patreon, premium podcasts). Credentials are stored securely on-device and never sent to your sync server.
*   **Local Accounts:** Use YourPods without a sync server for fully offline, on-device podcast management. Convert between Local and Sync accounts at any time.
*   **Last Synced Indicator:** Settings now shows when your last sync occurred so you can quickly confirm your data is up-to-date.

### Improvements
*   **Bluetooth & Car Display Metadata:** Podcast author name now appears on Bluetooth car dashboards, speakers, and headphones (including Tesla). Previously the "Artist" line was blank.
*   **Background Auto-Advance:** Episodes now reliably advance to the next queued episode while the app is backgrounded.
*   **Streaming Resilience:** Playback recovers gracefully from network drops instead of silently stopping. Improved handling for tunnels, subway, and low-connectivity areas.
*   **User-Visible Error Messages:** Clear feedback when network issues occur — no more silent failures.

### Bug Fixes
*   Fixed playback position loss when restarting the app.
*   Fixed mini player showing the wrong episode after relaunch.
*   Fixed account switcher briefly showing the "add account" screen on launch.
*   Fixed issues with marking episodes as read.
*   Fixed Apple Watch library sync and download problems.
*   Fixed excessive battery and CPU usage.
*   Fixed data leaking between account profiles (queue, settings, positions).

---

# What's New in Version 1.3.0

This update focuses on polishing the CarPlay experience:

*   **CarPlay Progress Bar:** Fixed an issue where the progress bar would freeze or fail to update.
*   **Playback Stability:** Resolved crashes and UI glitches when opening the Now Playing screen.
*   **Reliable Resuming:** Tapping an episode now consistently resumes playback exactly where you left off.

*   **Listening Stats:** Gain insights into your listening habits with our new stats dashboard. Track your listening time, streaks, and favorite shows.
*   **Podcast Search:** Discover new content easily! You can now search for podcasts using either iTunes or the open-source PodcastIndex directory.
*   **Enhanced Privacy:** Securely store your API keys and manage your data preferences.
*   **Performance & Stability:** Various bug fixes and performance improvements for a smoother experience.

# What's New in Version 1.2.1

YourPods is now available in your car and on your wrist!

*   **CarPlay Support:** Browse your library, see what's playing, and control playback safely while you drive.
*   **Apple Watch App:** Keep track of your podcasts and control playback directly from your wrist.
*   **Dynamic Island & Live Activities:** See episode progress and controls at a glance on your Lock Screen or Dynamic Island.
*   **Chapters:** Easily skip to the parts you want with full chapter support.
*   **Priority Queue:** Use the new "Queue New" options to prioritize episodes and play them next.
*   **Smarter Sync:** Improved background downloads and sync reliability for a seamless experience across devices.
