# Testing on an iPhone

Nothing compiles on the server that writes this code: GitHub's Mac runner compiles every push (the Actions tab), and a
real phone is the only place a packet tunnel runs. This is the loop between the two: one command on the Mac, then the
logs pasted back.

## Once

1. Xcode on the Mac, signed in (Xcode → Settings → Accounts) with an Apple ID that belongs to team **SG5BT8WSLT**
   (ALLION LLC). Nothing else is needed for a development build: the project uses automatic signing.
2. `brew install xcodegen`.
3. Clone the repo, then in it: `scripts/fetch-libxray.sh` and `scripts/fetch-hev.sh` (the two native libraries; a few
   minutes the first time, cached after).
4. The iPhone plugged in, unlocked, trusting the Mac (or paired for wireless debugging). Developer Mode on
   (Settings → Privacy & Security → Developer Mode) on iOS 16+.

## Every build

```bash
scripts/deploy-device.sh                      # build, install, launch
scripts/deploy-device.sh -ImportLink 'https://fra.skyrayconfig.org/sub/<token>' -AutoConnect YES   # …and add a link, connect
scripts/pull-logs.sh                          # the app's, the tunnel's and Xray's logs → build/device-logs/, tails printed
```

The first run on a phone asks to allow the VPN configuration (the system prompt); after it, `-AutoConnect YES`
connects without a tap. `-Disconnect YES` disconnects. `DEVICE="<the phone's name>"` picks a phone when several are
known (`xcrun devicectl list devices`).

Paste the output of `pull-logs.sh` back into the chat: `tunnel.log` says which line came up, the probe results and the
memory footprint every 30 s (the number to watch: the extension dies above about 50 MiB); `xray.log` carries Xray's
warnings; `app.log` the imports and refreshes.

If the build fails, `build/device-build.log` has the full compiler output; the lines with `error:` are enough.

## What to check on the phone, in order

1. A link tapped in Telegram opens the app and adds the account (universal links need the server's
   `apple-app-site-association` file; until then the page's button and the clipboard import do it).
2. Connect → Connected within a second or two, with the line and its delay; the server sheet fills with every line's
   measurement over the next seconds, and the line may change once to a clearly faster one (a banner says so); browse a
   foreign site (proxied) and an Iranian one (direct); a Google search works; an Iranian banking app works while connected.
3. Wi-Fi ↔ cellular: the tunnel stays up; after airplane mode, it recovers within a minute.
4. Lock the phone for ten minutes, then use it: still connected. Since 3.1.2 this is a test of its own, **with the phone
   unplugged** (on power or attached to Xcode a phone does not sleep) and the tunnel's log read afterwards. It has said
   something only when the log holds a line "the phone slept under a measurement … nothing is read from it" (or "under a
   pull"): then no "did not answer its probe" stands for that same measurement. What follows it outside a search is a
   fresh probe of the line in use, made awake and believed as before (inside a search the search's next step follows).
   Since 4.0.0 a probe that fails in the wake's first seconds (the radio wakes with the phone) is no search by itself:
   nothing is called a search until every line has been silent at two looks three seconds apart — in the log "no line
   answered within 3000 ms (…); every line once more in 3 s before anything is called a search", and after it either a
   line that answers or, only then, "no line answers — searching". A look the phone slept under is taken again after
   the wake. Should "no line answers — searching" follow a wake on a phone whose internet works, note the lines around
   it for us.
   Twice more: the lock
   pressed a second or two after Connect (the first pass is cut), and the lock pressed while the app shows Searching
   (airplane mode on until it does, off just before the lock): picked up again, it is connected within seconds.
5. Test again re-picks the fastest line; picking a line pins it; Auto unpins.
6. Settings → Delete account: the VPN profile goes, the empty card is back, the clipboard does not re-add the link.
7. **4.0.0 — the subscription comes as its token, no address.** Only a phone shows these:
   - A new install (or after Delete account), the token copied in Telegram first: on opening, iOS asks "Allow Paste" —
     once — and after "Allow" the account is added by itself. "Don't Allow": nothing is added and the question does
     not come back until something else is copied; the Paste button and the box still work.
   - With something else on the clipboard (any word): the question comes once, nothing is added, no error is shown.
   - The Paste button with the token copied adds the account; with nothing of ours copied it opens the box, where
     the token (or a link from before) can be pasted or typed.
   - Scan QR code reads a QR that holds the token, and one that holds a link from before.
   - A phone whose subscription has ended: the next subscription's token, copied, is taken on opening the app, and
     the new subscription stands in the old one's place. A phone whose subscription works is asked nothing.
   - Settings → "Add a subscription" and "Scan QR code": each takes a token of another account, and the app is back
     on Home with the new subscription. A token nobody has leaves the subscription as it was and says so.
   - Nowhere does the app say "code" for it (Apple's rule on codes bought elsewhere): "Paste", "Add your subscription".
8. **4.0.0 — the app holds on to its line.** With the tunnel's log open afterwards (Settings → Share log), on mobile data:
   - **Leave fast, judge slow.** Use the phone as usual for an hour (a video, Instagram, a call). Every "new connections
     take … (failover after …)" in the log is followed, within a few seconds, by one line about the line that was left:
     "…, just left, answers its full window (… ms): a moment, nothing is held against it" or "…, just left, is silent
     through … ms while another line carries: it failed". After the first kind no fetch follows and the app shows
     nothing; after the second one quiet fetch may. Nothing you were doing stops at either.
   - **Nothing answers is looked at twice, and a search is said once it lasts.** Walk into a lift, or switch airplane
     mode on for a few seconds and off again, with the app on screen: the screen keeps saying Connected with its
     number. For such a moment the log holds at most "no line answered within 3000 ms (…); every line once more in 3 s
     before anything is called a search" — and then a line that stays or a move, not a search. With airplane mode left
     on, the log holds that line, then "no line answers — searching", and the screen says "Searching for a line…" some
     five seconds after that; Connected again soon after airplane mode is switched off.
   - **Other lines wait for a quiet moment — unless you asked.** With the phone on its charger (there it does not
     sleep), a video playing, and SkyRay last opened more than an hour ago: ask us to change this phone's lines on the
     server, then open SkyRay and touch nothing (opened after an hour it refetches by itself). The video goes on, and
     the log says "the app's own fetch: the box sent other lines of the same account: they wait for a quiet moment".
     Leave SkyRay (it must not be on screen), stop the video and leave the phone untouched for a minute: the log, read
     afterwards, says "the tunnel is to reload on the lines the box sent (nothing has moved for … s)" and "reload: xray
     restarted on … lines" — never in the first half minute after the phone woke. With SkyRay itself kept on screen the
     same takes five minutes. The other half: have the lines changed again and tap Refetch yourself — the reload is at
     once, as it always was ("reload: xray restarted on … lines" within a second or two). A change of country in the
     Servers box still takes effect at once, too.
   - **Every gap is a new one.** In the metro, or with airplane mode switched on and off for a few seconds several
     times within two minutes: the screen does not say Searching at the second or third short gap either.
   - **One answer is not a verdict** (only with the alarm switched on from the server, see below). After a line "bytes
     out and none back on …" the log now and then holds a second question: "… answers within 3000 ms (stall): staying"
     — the line in use was silent for a second and a half, one other line answered, and it was asked once more before
     anything moved. Nothing you were doing stops.
   - **The rescue.** Should the log hold "… of the set held answers and carries nothing" (or "…, and nothing can prove
     that it carries") during a search, the next lines are "the tunnel is to reload on the lines the box sent" and the
     reload: note the minute for us — that is a line the network had soft-killed, and the box's new lines taken at once.
   - **The alarm ships off.** With the server's row as it stands (`stallon=0`, no `alarm`) the log never says "bytes
     out and none back on …": this version's stall alarm waits for the server's `alarm=1`, which reaches a tunnel that
     stays up at its next fetch. Tell us before you test with it on; a failed probe of the line in use sets the failover
     off either way, as in every version.
