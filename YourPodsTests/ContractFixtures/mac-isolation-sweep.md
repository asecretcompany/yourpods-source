# Getting Started isolation note: the Mac sweep

The Getting Started card on the Mac may tell a listener that nothing in the app contacts a server run by YourPods.
`GetStartedIsolationNote.macSweepClean` turns that note on, and
`GetStartedIsolationNoteTests.test_macSweepClean_matchesTheRecordedSweep` holds the constant to the result recorded
below. Re-run the sweep and update this record before changing either.

#### Isolation check — Mac

A static code sweep of the Mac app (`YourPodsMac`, `YourPodsMenuBarKit`, `YourPodsAgentKit` and the embedded
`yourpods-mcp` helper) for the profile the note is shown to: Vault, or a gPodder / gpodder.net profile on the
listener's own server, with no YourPods sync profile active, no stored Ultra-only mode and no Firebase user signed in.
Each request site was followed back to its trigger, and each trigger forward to its request, with every guard checked
for that profile.

- Requests to a `yourpods.app` host come only from `YourPodsProClient` (built only for a YourPods sync profile or
  Ultra-only mode, or by a listener's action), from `ShareClient.createURL` (a share link the listener asks for), and
  from Ultra file reads whose addresses only those clients can supply. None of them is automatic for this profile.
- Launch session checks, Ultra polling and showcase reads, sync-unlock proof submission and the now-playing
  reconcile all return early for this profile: each is gated on a YourPods client, a YourPods profile or Ultra-only
  mode.
- Foreground and background refresh reach only the feeds' own hosts and the listener's own gPodder server.
- Local Agent Access uses a Unix-domain socket and a sandboxed stdio helper with no network entitlement; nothing in
  it makes an outbound request.
- The Mac Extras purchase talks only to RevenueCat and Apple, anonymously unless a Firebase user is signed in.
- Every other string naming our host is a browser link the listener taps (`OwnHostCallSiteGuardTests`).

Mac sweep result: clean
