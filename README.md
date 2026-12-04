# InkRoundtrip

**Write and draw to your coding agent on an iPad. It answers on the same page.**

Today you talk to a coding agent by typing, by voice, or by pasting a screenshot. InkRoundtrip adds a pen. Write or sketch with Apple Pencil, and your agent on your computer (Claude Code, Codex, or any agent that can look at an image and run a command) reads the saved page directly, then replies on it with circles, arrows, ticks and short notes right where they belong. No screenshots, no uploads, no copy-paste. The replies show up on the iPad a few seconds later, on a separate layer above your ink.

Use it for whatever is easier with a pen: a system sketch, a derivation, a plot you want to point at, or a question in your own handwriting.

Pages stay on your iPad and your computer. There is no account, no cloud service and no telemetry.

![A handwritten expansion of (a + b) squared. After the last line is written, a green tick appears beside each correct step and a red circle marks the wrong final line, with the note "missing 2ab".](docs/demo.gif)

<sub>The web board in a browser. The writing is replayed by a script; the marks come from a real `annotate.py` run, picked up by the board's normal polling.</sub>

> **Developer preview.** The idea came from revising for exams by hand and wanting the agent to answer on my page; it works end to end. The interface is in English and Chinese (it follows your system language; switch it in the app's settings or with the 中/EN button on the web board). The native app runs from source in Swift Playgrounds.

## Quick start

On your computer (macOS, Windows or Linux):

```bash
git clone https://github.com/PDGGK/InkRoundtrip.git
cd InkRoundtrip
python3 server.py --lan
```

On Windows, type `py` (or `python`) wherever this README says `python3`.

The server prints a pairing code and a link for the iPad:

```text
InkRoundtrip server   data=/…/InkRoundtrip/data
  Pairing code: ABCD-EFGH
  This computer: http://127.0.0.1:8765/#token=ABCDEFGH
  iPad:          http://192.168.1.20:8765/#token=ABCDEFGH
```

1. **Open the iPad link in Safari** on an iPad on the same Wi-Fi. That stores the pairing code and opens the web board. Write something and wait for **Saved**.
2. **Give your agent the skill** (once):
   ```bash
   cp -r skills/inkroundtrip ~/.claude/skills/   # Claude Code
   cp -r skills/inkroundtrip ~/.codex/skills/    # Codex
   ```
   On Windows the folders are `%USERPROFILE%\.claude\skills` and `%USERPROFILE%\.codex\skills`. Other agents: ask them to read `skills/inkroundtrip/SKILL.md` first.
3. **Talk to it** from this folder: *"look at page p001 and answer on the page"*. The agent reads `data/p001.png`, runs `annotate.py`, and its reply appears on the iPad.

No iPad at hand? Open `http://127.0.0.1:8765/?mouse=1#token=…` on the computer to draw with the mouse or trackpad and see the whole loop.

## How it works

```
iPad (Apple Pencil) ── saves each page over Wi-Fi ──▶ server.py on your computer
                                                        data/p001.png          your page, 1400 × 2000
                                                        data/p001-overlay.png  the agent's marks
iPad shows the marks ◀── checks every few seconds ─── agent runs annotate.py
```

- **Your ink stays yours.** Marks live on their own read-only layer. Your eraser cannot remove them, and `annotate.py` never changes your strokes.
- **Marks know which version they are about.** Every save bumps the page's revision, and each reply records the revision it was made for. If you edit the page afterwards, the native app labels the marks **Old marks**. `annotate.py` refuses to mix a new batch into marks made for an older version; start a fresh review with `--new`.
- **The native app writes offline.** It saves the page on the iPad first and uploads in the background, so you can keep writing on the current page while the computer is unreachable.

## What you need

| | |
|---|---|
| Computer | macOS, Windows or Linux with Python 3 (the server uses only the standard library). Pillow for `annotate.py`: `pip install pillow`, or run it with `uv run --with pillow`. Notes in the marks use a system font that covers Chinese when there is one (Arial Unicode on macOS, Microsoft YaHei on Windows, Noto Sans CJK or WenQuanYi on Linux); set `INKROUNDTRIP_FONT` to a `.ttf` or `.ttc` file to pick another. |
| iPad | Apple Pencil. Safari for the web board; Swift Playgrounds (iPadOS 17 or later) for the native app. |
| Network | iPad and computer on the same network that lets devices talk to each other. Campus and guest Wi-Fi often do not; see Troubleshooting. |
| Agent | Anything that can view a local PNG and run a shell command, such as Claude Code or Codex. |

## Web board or native app?

Both talk to the same server and show the same marks.

| | Web board | Native app |
|---|---|---|
| Install | none: open the link in Safari | open `ios/InkRoundtrip.swiftpm` in Swift Playgrounds |
| Ink | browser canvas, Pencil only | PencilKit with the system tool palette |
| Computer unreachable | not supported | keep writing the current page; it uploads later |
| Old-marks label | no | yes |
| Pages written by the other client | native pages are view-only | converts web pages into editable ink |

**Running the native app:** copy `ios/InkRoundtrip.swiftpm` to the iPad (AirDrop or iCloud Drive), open it in Swift Playgrounds and tap Run. Allow local network access when asked. Tap the gear, paste the `iPad:` link that `server.py --lan` printed into the address field (it carries the pairing code too), and tap **Save and connect**. The dot at the top right turns green (**Saved**) when the page has reached the computer; **Offline · saved on iPad** means the computer is unreachable but nothing is lost. The language setting is in the same screen.

## Writing marks yourself

The skill tells the agent all of this; you can also run it by hand. Coordinates are page pixels, `(0, 0)` at the top left, 1400 × 2000.

```bash
python3 annotate.py p001 --grid        # writes data/p001-grid.png and prints "rev N"
python3 annotate.py p001 --new --base-rev N \
  --circle 100 280 520 360 --arrow 700 500 520 360 --tick 900 300 --text 120 400 "check this step"
python3 annotate.py p001 --undo        # remove the last batch
python3 annotate.py p001 --clear       # remove all marks
```

Shapes: `--text`, `--circle`, `--rect`, `--line`, `--arrow`, `--tick`, `--cross`. Style: `--color red|green|blue|orange|#rrggbb`, `--size`, `--width`. For many shapes, `--json shapes.json`; the format is at the top of `annotate.py`. Use the same `--data DIR` for `server.py` and `annotate.py` if you keep pages elsewhere.

## Privacy and security

- Pages are stored in `data/` on your computer and, for the native app, inside the app on the iPad. Back up `data/` to keep them; it is in `.gitignore` so it never ends up in a commit.
- Your agent sends the page images it reads to its model provider, under that provider's terms. Local storage does not mean local inference.
- `server.py` listens only on this computer unless you pass `--lan`. Every request except the board page itself must carry the pairing code, and ten wrong codes within a minute lock that address out for the rest of the minute. Requests from other websites open in your browser are refused.
- Traffic is plain HTTP, not encrypted. The pairing code keeps other devices and web pages out, but someone capturing traffic on the same network could read it. Use a network you trust, and never expose the port to the internet. `python3 server.py --new-token` replaces the code.

## Troubleshooting

| Problem | What to try |
|---|---|
| The iPad cannot open the link | Was the server started with `--lan`? Are both on the same network? Is the computer's firewall blocking Python? (Windows asks the first time you run `--lan`: allow private networks.) Campus and guest Wi-Fi often isolate devices: use a network you control, or a VPN such as Tailscale and the computer's VPN address. |
| "Pairing code needed" / "Pairing code missing or wrong" | Reopen the link the server printed, or enter the code in the app's settings. |
| "Too many wrong codes" | Wait a minute, then try again. |
| Safari works but the native app does not | Allow local network access: Settings → Privacy & Security → Local Network, turn on InkRoundtrip (or Swift Playgrounds), then tap Retry. |
| The server answers 403 | Your address is outside the private ranges the server accepts (home networks, link-local and Tailscale are accepted; some other VPNs are not). |
| `annotate.py` says the existing annotations were made for another rev | The page changed since those marks. Start a fresh reply: `--grid`, then `--new --base-rev N`. |
| A page is view-only in Safari | It was written in the native app. Edit it there. |
| Chinese notes in the marks show as boxes | No font with Chinese was found. Install one (on Linux, `fonts-noto-cjk` or `fonts-wqy-microhei`) or set `INKROUNDTRIP_FONT`. |

## Limitations

- One writer per page. Two devices editing the same page at the same time are not merged.
- The server and `annotate.py` are tested on macOS and Linux. Windows uses the same code with Windows file locking, but has not been tried on a Windows machine yet; reports welcome.
- The native app cannot switch or create pages while the computer is unreachable, and needs the computer on first launch.
- No PDF import, LaTeX rendering, search or automatic server discovery. Marks are only as good as your agent's reading of the page.

## Similar projects

As of November 2026 these come closest. Corrections welcome.

| Project | What it does | Difference |
|---|---|---|
| [draw-mcp-connector](https://github.com/dnishi/draw-mcp-connector) | Browser canvas on the iPad plus a local MCP server; agents read the canvas and draw back. | Browser canvas rather than native Pencil ink; agent strokes join your own. |
| [noteful-mcp](https://github.com/openninoor/noteful-mcp) | Agents read Noteful notebooks and mark up pages, for example grading a quiz. | Works through iCloud; the marked-up copy is a new notebook file you open in Noteful. |
| [Penmentor](https://github.com/AbdullahAlhariri/penmentor) | Your agent marks handwritten maths in xournal++ like a teacher with coloured pens. | Linux and a pen tablet; marks are a screen overlay. |

## Contributing

Bug reports with a minimal reproduction are the most useful: your computer's operating system, your iPad version, which client, the exact command and what happened. Please use invented content, not your own notes, and leave out pairing codes and addresses you do not want public.

## License

[MIT](LICENSE). The web board's stroke renderer is adapted from [perfect-freehand](https://github.com/steveruizok/perfect-freehand) (MIT); see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

InkRoundtrip is an independent project and is not affiliated with Apple, Anthropic or OpenAI. Apple, iPad, Apple Pencil, PencilKit and Swift Playgrounds are trademarks of Apple Inc.
