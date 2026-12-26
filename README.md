# AfterTalk

AfterTalk connects macOS and Linux computers to Macs running System 7 through Mac OS 9.
Share a folder with a PowerBook, mount a Quadra’s hard disk in Finder, or print a
SimpleText document to a PDF.

[Website](https://codebutler.github.io/AfterTalk/) ·
[Installation](https://codebutler.github.io/AfterTalk/docs/start/) ·
[Guides](website/src/content/docs/docs/) ·
[Test matrix](https://codebutler.github.io/AfterTalk/test-matrix/) ·
[CLI and protocol reference](Documentation/REFERENCE.md)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="website/public/gui/dark/hero-finder.png">
  <img src="website/public/gui/light/hero-finder.png" width="620" alt="Macintosh HD open in AfterTalk’s icon view">
</picture>

## File sharing

AfterTalk is an AppleShare client and server. It speaks AFP over AppleTalk and TCP/IP.
Open a Mac’s shared disks in AfterTalkGUI, or mount them in your file manager
with FSKit on macOS 26 or FUSE 3 on Linux.

Copy applications with their resource forks, icons and Finder information intact.
AfterTalk can decode MacBinary and BinHex files on upload. Export an application
as MacBinary before storing it on a filesystem that drops Mac metadata.

[Share a folder](https://codebutler.github.io/AfterTalk/docs/file-sharing/) ·
[Mount a volume](https://codebutler.github.io/AfterTalk/docs/mounts/)

## Get started

Use Swift 6.2 or later on macOS 14+ or Linux.
The Linux GUI also needs SDL3, OpenGL and libpng development files.
Install FUSE 3 if you want to mount volumes on Linux.

```sh
git clone https://github.com/codebutler/AfterTalk.git
cd AfterTalk
swift run AfterTalkGUI
```

Setup Assistant lets you choose which services to run.
To open it again, choose **File → Setup Assistant**.

For a headless machine, including a Raspberry Pi, build just the command-line tool.

```sh
swift build --product aft
export PATH="$PWD/.build/debug:$PATH"
aft --help
```

See [GitHub Releases](https://github.com/codebutler/AfterTalk/releases) for packaged builds
when available. Finder integration requires the signed macOS app, its helper and the
FSKit extension. The standalone Swift package runs the browser without that extension.

## Try a read-only share

On a private Ethernet network, create a folder and put a few test files in it.
Replace `en0` with the interface connected to your Classic Mac.
Raw Ethernet may require extra permissions. See the [network setup guide](https://codebutler.github.io/AfterTalk/docs/start/).

```sh
mkdir -p "$HOME/Exchange"
aft afp serve --interface en0 --name Studio --read-only \
  --volume "$HOME/Exchange:Exchange"
```

1. On the Classic Mac, select Ethernet in the AppleTalk control panel.
2. Choose **Apple menu → Chooser → AppleShare**.
3. Select **Studio**, connect as **Guest** and open **Exchange**.
4. Copy a file to the Mac. Eject the network disk and press Control-C on the host.

<img src="docs/test-matrix/artifacts/20261226-m68k-rootless-l2/afps-mounted-sys761.png" width="620" alt="A shared disk open in System 7.6.1 Finder">

## Browse a Classic Mac

Start **Sharing Setup** on System 7 or **File Sharing** on Mac OS 8 or 9.
Grant your account access to a folder. Open **Chooser → AppleShare** in AfterTalk
and select the Mac, or find it from a terminal.

```sh
aft talk discover --interface en0
```

For an AFP server with TCP/IP enabled, substitute its IP address and your account name.
Supply the password on standard input.

```sh
aft afp connect --host 192.168.1.50 --user alex --password-stdin --list-volumes
```

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="website/public/gui/dark/hero-chooser.png">
  <img src="website/public/gui/light/hero-chooser.png" width="620" alt="AfterTalk Chooser showing three servers in the Engineering zone">
</picture>

## More guides

| Task | Guide |
| --- | --- |
| Capture a print job, use a CUPS queue or print to a LaserWriter | [Vintage printing](https://codebutler.github.io/AfterTalk/docs/printing/) |
| Observe a Mac’s screen or use its mouse and keyboard | [Apple Network Assistant](https://codebutler.github.io/AfterTalk/docs/remote/) |
| Send Apple events to a running application | [Program Linking](https://codebutler.github.io/AfterTalk/docs/linking/) |
| Browse HTTPS pages from Internet Explorer 4 or 5 | [Retro Proxy and MacIP](https://codebutler.github.io/AfterTalk/docs/web/) |
| Connect Ethernet, LocalTalk and emulator networks | [Router, zones and AURP](https://codebutler.github.io/AfterTalk/docs/routing/) |
| Connect two AfterTalk hosts | [Trusted peers](https://codebutler.github.io/AfterTalk/docs/peers/) |
| Answer Apple Remote Access calls | [ARAP](https://codebutler.github.io/AfterTalk/docs/dial-in/) |
| Start a PowerPC Mac from a network image | [NetBoot 2.0](https://codebutler.github.io/AfterTalk/docs/netboot/) |
| Set the clock over AppleTalk or IP | [Time service](https://codebutler.github.io/AfterTalk/docs/time/) |
| Automate a transfer or inspect a network | [CLI](https://codebutler.github.io/AfterTalk/docs/cli/) · [MCP](https://codebutler.github.io/AfterTalk/docs/mcp/) |
| Run an AppleTalk station in an emulator | [WebAssembly](https://codebutler.github.io/AfterTalk/docs/embed/) |

## Development

- [Apps](Apps/) contains the command-line and desktop applications.
- [Libraries](Libraries/) contains the shared protocol and service implementations.
- [Embed](Embed/) contains the WASI module and station tests.
- [Documentation](Documentation/) contains the protocol notes and [full reference](Documentation/REFERENCE.md).
- [Website](website/) contains the guides and generates [llms.txt](https://codebutler.github.io/AfterTalk/llms.txt) and [llms-full.txt](https://codebutler.github.io/AfterTalk/llms-full.txt).

Run `swift test` for the Swift tests. For Classic Mac testing, see the
[VM lab setup](Documentation/Testing/VM_LAB_SETUP.md) and [test matrix](docs/test-matrix/).
To preview the website, run `cd website && npm ci && npm run dev`.

## Privacy and license

AfterTalkGUI sends anonymous usage data to TelemetryDeck in release builds.
Turn off **Send anonymous telemetry** in **Settings → Application → General**
or set `DO_NOT_TRACK=1`. See the [privacy details](Documentation/REFERENCE.md#telemetry--privacy).

AfterTalk is available under the [MIT License](LICENSE).
