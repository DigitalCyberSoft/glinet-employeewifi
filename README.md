# Employee WiFi

A dead-simple page that lets staff connect a GL.iNet travel router to guest WiFi — at a
hotel, conference, cafe, anywhere — **no admin password, no advanced settings**. They scan,
tap a network, type its password, and they're online.

The employee page (`/wifi`):

<p align="center">
  <img src="docs/screenshots/wifi-login.png" width="32%" alt="Password gate" />
  <img src="docs/screenshots/wifi-networks.png" width="32%" alt="Pick a network, or type a hidden one under Other network" />
  <img src="docs/screenshots/wifi-connect.png" width="32%" alt="Connect, with a show-password button" />
</p>

In dark mode, connected to a network that still wants its web sign-in: the page says so and
links to it. The connected network is marked and pinned to the top, saved networks are
flagged, signal shows in dBm, the admin's message sits on top, and live device status
(temperature, CPU load, battery) is in the header:

<p align="center">
  <img src="docs/screenshots/wifi-status.png" width="66%" alt="Employee page in dark mode: admin message banner, web sign-in notice, the connected network marked and pinned, saved networks flagged, signal in dBm, Disconnect and Other network buttons, and the device-status widget" />
</p>

The admin page — a native entry in the GL.iNet admin (Applications → Employee WiFi):

<p align="center">
  <img src="docs/screenshots/admin-page.png" width="92%" alt="Admin settings page inside the GL.iNet admin UI: generated employee password, no-password switch, camouflage, open-automatically switch, message banner" />
</p>

## What it does

- Adds a public page at **`/wifi`** for employees: scan → pick → password → connected.
  Networks show their signal in **dBm**, the connected one is marked and pinned to the top,
  and a **Disconnect** button drops the uplink.
- **Remembers networks you join.** A network you've connected to shows a **Saved** badge,
  sorts to the top, and reconnects in one tap — no re-entering its password. (Saving happens
  only after the connection actually succeeds, so a wrong password is never stored.) If a
  saved password stops working, the page asks for the new one.
- **Opens by itself when the router is offline.** Join the router's WiFi while it has no
  internet and your phone or laptop shows "Sign in to network", which opens the employee page.
  No address to remember. It stops the moment the router is online, so a hotel's or venue's
  own sign-in page still comes up normally. See [Auto-open](#auto-open-the-sign-in-to-network-prompt).
- **Says what happened.** A join that doesn't go through shows an error instead of
  "Connecting…" forever, with the reason where the router reports one (wrong password, out
  of range, no address); a wrong password brings the password prompt straight back. When the
  network you joined needs a web sign-in, the page says so and offers a button to open it.
- **Hidden networks:** "Other network…" lets you type the name of a network that doesn't
  broadcast it.
- Long network lists get a filter box, and the password field has a show-password button.
- Shows live **device status** on that page: temperature, battery level and charging state,
  and CPU load (each appears only where the hardware reports it).
- Adds an **Employee WiFi** page in the router admin (Applications) where you set the
  employee password, turn the password off, toggle camouflage, switch the automatic opening
  off, and set an optional **message banner** for the employee page.
- Joins the chosen network as the router's uplink (repeater) with camouflage on.
- That's the whole feature. No band selection, no channels, no advanced WiFi settings.

## Auto-open: the "Sign in to network" prompt

When the router has no internet connection, staff don't need to know any address. They join
the router's WiFi, and their phone or laptop opens the employee page by itself:

1. While joining a network, phones and laptops check whether it has internet. It's the same
   check that brings up a hotel's or an airport's login page. While the router is offline,
   the router answers that check itself.
2. The device shows its sign-in prompt: Android posts a "Sign in to Wi-Fi network"
   notification, iPhone, iPad and Mac open a sign-in sheet, and Windows and Firefox show their
   own "sign in to the network" prompt.
3. The prompt opens the employee page. Staff enter the employee password, pick the guest
   network, and they're connected.
4. As soon as the router has an internet connection, it stops answering those checks. The
   prompt goes away, and if the guest network has its own sign-in page (hotel, conference),
   that page comes up the normal way.

On Android: the notification, and the employee page it opens in Android's sign-in window.

<p align="center">
  <img src="docs/screenshots/android-signin-notification.png" width="44%" alt="Android notification shade: Android System, Sign in to Wi-Fi network" />
  <img src="docs/screenshots/android-signin-page.png" width="44%" alt="Android's sign-in window, served by the router at 192.168.8.1, showing the employee page's password prompt" />
</p>

Captured on Android 14 in the Android emulator (its test network is named AndroidWifi), with
the router serving the page. For the capture, the emulator's connectivity check was pointed at
the router's `/wifi` page, which answers with the same redirect that auto-open sends.

Details:

- **On by default.** Switch it off under **Applications → Employee WiFi → Open the employee
  page automatically**.
- **Only while offline.** It's active only while none of the router's internet connections
  (repeater, ethernet, USB tethering, cellular) has an address.
- **What it touches.** While active, the router's DNS answers the connectivity-check names
  that Apple, Android, Windows and Firefox use with the router's own address, and the
  router's web server sends those checks to the employee page. Nothing else is redirected,
  and the employee page keeps its password.
- **When the prompt won't appear.** Devices set to a fixed private-DNS or DNS-over-HTTPS
  provider never ask the router, and a device that was already connected may not check again
  until it reconnects (turn its WiFi off and on). `http://<router address>/wifi` always works.
- **Check it on the router.** `sh /usr/share/empwifi/autoopen.sh status` shows whether it's
  enabled, whether the router counts as online, and whether the redirect is active.

## Install (the easy way)

It's a normal plug-in, served from this repo's GitHub Pages feed. On the router, open
**Plug-ins**, add a software source, then install:

- Name: `empwifi`
- URL: `https://digitalcybersoft.github.io/glinet-employeewifi`

<p align="center">
  <img src="docs/screenshots/add-source.png" width="72%" alt="Add Custom Software Source dialog (Plug-ins -> Manage Sources)" />
</p>

Refresh the list, find `gl-employee-wifi`, and click **install**:

<p align="center">
  <img src="docs/screenshots/install-step.png" width="88%" alt="gl-employee-wifi in the Plug-ins list with an install button" />
</p>

That's it. (Same thing from SSH if you prefer:
`echo 'src/gz empwifi https://digitalcybersoft.github.io/glinet-employeewifi' >> /etc/opkg/customfeeds.conf; opkg update --force-signature; opkg install --force-signature gl-employee-wifi`.
The feed is unsigned and GL firmware ships opkg with signature checking on, so both commands
need `--force-signature`: a plain `opkg update` deletes this feed's package list and the
install then finds nothing. The forced update still exits non-zero, which is why the commands
are joined with `;`, not `&&`.)

> The feed is built and published automatically by `.github/workflows/publish.yml` (GitHub
> Pages, Source: GitHub Actions). Bump the version in `pkg/control` and push to republish.

## For the admin

Open **Applications → Employee WiFi**:

- A **random employee password is generated on install** and shown on this page. Hand it
  to staff, or replace it with your own.
- **No password required** for trusted setups (this also skips the generated password).
- **Camouflage** on by default (hidden behind a disguised MAC), where the device supports it.
- **Open the employee page automatically** on by default; switch it off if you'd rather
  staff always type the address.
- An optional **message banner**: type a short note and choose who sees it on the employee
  page (everyone, only before login, or only after login).

## Requirements

- GL.iNet firmware **4.x** (the current web UI). Tested on the GL-XE3000 (fw 4.8.3) and the
  GL-MT1300 Beryl (fw 4.3.19); built architecture-independent (`Architecture: all`), so it
  runs on the wider 4.x family (Opal, Slate, Flint, …). The installer stops cleanly on a
  device that can't run it.

## Built to stay small and simple

- **No build toolchain.** Lua + a little hand-written JS + JSON, packaged with `tar`/`gzip`.
  Rebuild with `./pkg/build.sh` — no npm, no webpack, no cross-compiler.
- A **~43 KB** package, **no background process** (auto-open runs only when a network
  interface changes).
- **Survives firmware updates**: the package keeps its own files and settings across a
  "keep settings" flash, and the networks you've saved stay saved (they live in the router's
  own repeater settings, which a "keep settings" flash carries over).

## Security in one paragraph

The employee page is reachable by anyone on the router's LAN, so all enforcement lives in
the backend and the page is never trusted: a password check (a random one is set at
install, minimum 8 characters), a short-lived token, login rate-limiting, a CSRF guard, and
strict input validation. Employee actions can only scan and join a network, never the
router's advanced settings or admin RPC. The page also reads basic device status
(temperature, battery, CPU load) for display only; this exposes no settings and no
credentials. Use "no password required" only on networks you trust. Auto-open only changes
DNS while the router has no uplink: it answers the operating systems' connectivity-check
hostnames with the router's own address, and removes that answer as soon as any uplink has an
address. Nothing else is redirected, and the employee page keeps its password gate.
