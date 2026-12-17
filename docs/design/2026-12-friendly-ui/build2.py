#!/usr/bin/env python3
"""MacGet app redesign, revision 2: calm, native, plain-language, real logo. Seven boards."""
import os
from string import Template
from icon import icon, refined

ROOT = os.path.dirname(os.path.abspath(__file__))

DAY = dict(
    paper="#f3f2ee", paper2="#faf9f6", sheet="#ffffff", sheet2="#f6f5f1",
    fg="#0f0f10", fg2="#3e3e44", fg3="#55555a", hair="#cfcdc5", hair2="#d9d7d0",
    rule="#e9e7e0", dot="#d6d4cc", blueink="#2440e6", blue="#2440e6",
    alarmink="#b8321a", warnink="#7a4a00", grey="#8d8c86", cell="#e4e2db", tint="#eef1fe", sel="#e6eafd",
    shadow="0 30px 80px rgba(15,15,16,.14), 0 2px 6px rgba(15,15,16,.07)",
    pop="0 18px 48px rgba(15,15,16,.18), 0 1px 3px rgba(15,15,16,.10)",
)
NIGHT = dict(
    paper="#0f0f10", paper2="#18181b", sheet="#1e1e22", sheet2="#141416",
    fg="#f3f2ee", fg2="#cfcec8", fg3="#a9a8a2", hair="#3d3d44", hair2="#2c2c31",
    rule="#2a2a2f", dot="#232327", blueink="#8fa2ff", blue="#2440e6",
    alarmink="#ff8f76", warnink="#e6b35c", grey="#77766f", cell="#34343a", tint="#1a1f3d", sel="#232a52",
    shadow="0 30px 80px rgba(0,0,0,.55), 0 2px 6px rgba(0,0,0,.4)",
    pop="0 18px 48px rgba(0,0,0,.6), 0 1px 3px rgba(0,0,0,.5)",
)

SYS = "-apple-system, BlinkMacSystemFont, 'SF Pro Text', 'Helvetica Neue', Helvetica, Arial, sans-serif"

HELMET = """<style>
body{margin:0;-webkit-font-smoothing:antialiased}
a{color:$blueink;text-decoration:none}a:hover{text-decoration:underline}
button{font:inherit;color:inherit;cursor:pointer;margin:0}
p{margin:0}
.num{font-variant-numeric:tabular-nums}
.cmd::placeholder{color:$fg3;opacity:1}
.map{display:grid;grid-template-columns:repeat(64,6px);gap:2px}
.map i{display:block;height:6px;border-radius:1px;background:$cell}
.map .w,.bw{background:$blueink}
.map .p{background:$grey}
</style>"""


def svg(d, size=16, sw=1.8, extra=""):
    if "h.01" in d and "linecap" not in extra:
        extra += ' stroke-linecap="round"'
        if d.count("h.01") >= 3:
            sw = max(sw, 2.6)
    return (f'<svg width="{size}" height="{size}" viewBox="0 0 24 24" fill="none" stroke="currentColor" '
            f'stroke-width="{sw}" stroke-linejoin="round" aria-hidden="true" style="flex: none" {extra}><path d="{d}"></path></svg>')

I_WIFI = "M2 9a15 15 0 0 1 20 0M5.5 12.5a10 10 0 0 1 13 0M9 16a5 5 0 0 1 6 0M12 19h.01"
I_PHONE = "M8 3h8a1 1 0 0 1 1 1v16a1 1 0 0 1-1 1H8a1 1 0 0 1-1-1V4a1 1 0 0 1 1-1zM11 18h2"
I_PLUS = "M12 5v14M5 12h14"
I_PAUSE = "M9 5v14M15 5v14"
I_MORE = "M5 12h.01M12 12h.01M19 12h.01"
I_BOOK = "M5 4h11a3 3 0 0 1 3 3v13H8a3 3 0 0 1-3-3zM5 17a3 3 0 0 1 3-3h11"
I_DOWN = "M12 4v11M7 11l5 5 5-5M5 20h14"
I_LINK = "M10 14a4 4 0 0 0 5.7 0l3-3a4 4 0 0 0-5.7-5.7l-1 1M14 10a4 4 0 0 0-5.7 0l-3 3a4 4 0 0 0 5.7 5.7l1-1"
I_CHECK = "M5 12.5l4.5 4.5L19 7.5"
I_CHEV = "M9 6l6 6-6 6"
I_CHEVD = "M6 9l6 6 6-6"
I_FOLDER = "M3 7a1 1 0 0 1 1-1h5l2 2h8a1 1 0 0 1 1 1v9a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1z"
I_PLUG = "M9 3v5M15 3v5M6 8h12v3a6 6 0 0 1-12 0zM12 17v4"
I_CLOCK = "M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18zM12 7v5l3 2"
I_WARN = "M12 4l9 16H3zM12 10v4M12 17h.01"
I_INFO = "M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18zM12 11v5M12 8h.01"
I_FILM = "M4 5h16v14H4zM10 9.5v5l4.5-2.5z"
I_SEARCH = "M11 4a7 7 0 1 0 0 14 7 7 0 0 0 0-14zM20 20l-4-4"
I_CLIP = "M9 4h6v3H9zM9 5H6v15h12V5h-3"

LIGHTS = ('<span aria-hidden="true" style="display: flex; gap: 8px; flex: none"><span style="width: 12px; height: 12px; border-radius: 50%; background: #ff5f57"></span>'
          '<span style="width: 12px; height: 12px; border-radius: 50%; background: #febc2e"></span>'
          '<span style="width: 12px; height: 12px; border-radius: 50%; background: #28c840"></span></span>')


def wordmark(size=22, fs=15):
    return (f'<span style="display: flex; align-items: center; gap: 8px">{refined(size)}'
            f'<span style="font-size: {fs}px; font-weight: 700; letter-spacing: -.02em">MacGet</span></span>')


def btn(label, primary=False, icon_=None, h=28):
    ic = svg(icon_, 14, 2) if icon_ else ""
    st = ("background: $blue; color: #ffffff; border: 1px solid $blue" if primary
          else "background: $sheet; color: $fg; border: 1px solid $hair")
    return (f'<button type="button" style="flex: none; display: inline-flex; align-items: center; gap: 6px; height: {h}px; padding: 0 12px; '
            f'border-radius: 7px; font-size: 13px; font-weight: 500; white-space: nowrap; {st}">{ic}{label}</button>')


def iconbtn(icon_, label):
    return (f'<button type="button" aria-label="{label}" style="flex: none; display: grid; place-items: center; width: 28px; height: 28px; '
            f'border: 1px solid $hair; border-radius: 7px; background: $sheet; color: $fg2">{svg(icon_, 15)}</button>')


def kbd(t):
    return (f'<kbd style="flex: none; padding: 0 6px; border: 1px solid $hair; border-radius: 5px; background: $sheet2; '
            f"font-family: {SYS}; font-size: 11px; line-height: 18px; color: $fg3\">{t}</kbd>")


def fileicon(ext, size=36):
    return (f'<span aria-hidden="true" style="flex: none; display: flex; align-items: flex-end; justify-content: center; box-sizing: border-box; width: {size - 4}px; height: {size}px; '
            f'padding-bottom: {5 if size > 32 else 4}px; border: 1px solid $hair; border-radius: 5px 9px 5px 5px; background: $sheet; font-size: {8.5 if size > 32 else 7.5}px; font-weight: 700; letter-spacing: 0; color: $fg3">{ext}</span>')


def bar(pct, color="$blueink", h=6):
    return (f'<div role="progressbar" aria-valuenow="{pct}" aria-valuemin="0" aria-valuemax="100" style="height: {h}px; border-radius: {h // 2}px; background: $cell; overflow: hidden">'
            f'<div style="width: {pct}%; height: {h}px; border-radius: {h // 2}px; background: {color}"></div></div>')


def switch(on, label):
    bg, j = ("$blue", "flex-end") if on else ("$grey", "flex-start")
    return (f'<button type="button" role="switch" aria-checked="{"true" if on else "false"}" aria-label="{label}" style="flex: none; width: 38px; height: 22px; padding: 2px; border: 0; '
            f'border-radius: 999px; background: {bg}; display: flex; justify-content: {j}"><span style="width: 18px; height: 18px; border-radius: 50%; background: #ffffff; box-shadow: 0 1px 2px rgba(0,0,0,.25)"></span></button>')


def heading(t, count=None, right=""):
    c = f' <span class="num" style="font-weight: 400; color: $fg3">{count}</span>' if count is not None else ""
    return (f'<div style="display: flex; align-items: baseline; justify-content: space-between; gap: 12px; padding: 0 2px">'
            f'<h2 style="margin: 0; font-size: 15px; font-weight: 600; letter-spacing: -.01em">{t}{c}</h2>'
            f'<span style="font-size: 12px; color: $fg3">{right}</span></div>')


def group(rows):
    return f'<div style="flex: none; display: flex; flex-direction: column; border: 1px solid $hair2; border-radius: 12px; background: $sheet; overflow: hidden">{rows}</div>'


# ---------- sidebar + toolbar ----------
def side_item(icon_, label, count=None, on=False, alert=False):
    st = "background: $sel; color: $fg; font-weight: 600" if on else "color: $fg2; font-weight: 400"
    ic = "$blueink" if on else "$fg3"
    c = ""
    if count is not None:
        if alert:
            c = (f'<span class="num" style="display: inline-flex; align-items: center; gap: 5px; font-size: 12px; font-weight: 500; color: $alarmink">'
                 f'{svg(I_WARN, 13, 2)}{count}</span>')
        else:
            c = f'<span class="num" style="font-size: 12px; font-weight: 400; color: $fg3">{count}</span>'
    cur = ' aria-current="page"' if on else ""
    return (f'<a href="#"{cur} style="display: flex; align-items: center; gap: 9px; height: 32px; padding: 0 10px; border-radius: 7px; font-size: 13px; text-decoration: none; {st}">'
            f'<span style="display: flex; color: {ic}">{svg(icon_, 16)}</span><span style="flex: 1">{label}</span>{c}</a>')


def sidebar(empty=False):
    if empty:
        items = (side_item(I_DOWN, "Downloads", on=True) + side_item(I_CHECK, "Finished"))
        foot = "Nothing downloading"
    else:
        items = (side_item(I_DOWN, "Downloads", 5, on=True) + side_item(I_CHECK, "Finished", 10)
                 + side_item(I_WARN, "Needs a look", 1, alert=True))
        foot = '<span class="num">2 downloading · 50.9 MB/s</span>'
    return f'''<nav aria-label="Sections" style="flex: none; display: flex; flex-direction: column; width: 208px; box-sizing: border-box; background: $sheet2; border-right: 1px solid $hair2">
  <div style="display: flex; align-items: center; height: 52px; padding: 0 16px">{LIGHTS}</div>
  <div style="padding: 2px 16px 16px">{wordmark()}</div>
  <div style="display: flex; flex-direction: column; gap: 2px; padding: 0 8px">{items}</div>
  <p style="padding: 20px 18px 6px; font-size: 11.5px; font-weight: 600; color: $fg3">Discover</p>
  <div style="display: flex; flex-direction: column; gap: 2px; padding: 0 8px">{side_item(I_BOOK, "Free books")}</div>
  <div style="flex: 1"></div>
  <p style="padding: 14px 18px; border-top: 1px solid $hair2; font-size: 12px; color: $fg3">{foot}</p>
</nav>'''


def addfield(typing=False, width="360px"):
    if typing:
        return (f'<label style="flex: 1; display: flex; align-items: center; gap: 8px; height: 32px; padding: 0 6px 0 10px; border: 1.5px solid $blueink; '
                f'border-radius: 8px; background: $sheet; box-shadow: 0 0 0 3px color-mix(in srgb, $blueink 20%, transparent); color: $blueink">'
                f'{svg(I_LINK, 15)}<span style="flex: 1; min-width: 0; overflow: hidden; white-space: nowrap; text-overflow: ellipsis; font-size: 13px; color: $fg">'
                f'https://releases.ubuntu.com/26.04/ubuntu-26.04-desktop-arm64.iso</span></label>')
    return (f'<label style="flex: none; display: flex; align-items: center; gap: 8px; width: {width}; height: 32px; box-sizing: border-box; padding: 0 6px 0 10px; '
            f'border: 1px solid $hair; border-radius: 8px; background: $sheet; color: $blueink">{svg(I_PLUS, 15, 2)}'
            f'<input class="cmd" type="text" aria-label="Paste a link to download, or search" placeholder="Paste a link to download, or search" '
            f"style=\"flex: 1; min-width: 0; border: 0; outline: 0; padding: 0; background: transparent; font-family: {SYS}; font-size: 13px; color: $fg\">"
            f'{kbd("⌘L")}</label>')


def conn_button(open_=False):
    st = "border: 1px solid $blueink; background: $tint" if open_ else "border: 1px solid $hair; background: $sheet"
    return (f'<button type="button" aria-expanded="{"true" if open_ else "false"}" style="flex: none; display: inline-flex; align-items: center; gap: 7px; height: 28px; padding: 0 10px; '
            f'border-radius: 7px; font-size: 13px; font-weight: 500; white-space: nowrap; color: $fg; {st}">'
            f'<span style="display: flex; color: $blueink">{svg(I_WIFI, 15)}</span>Wi-Fi + iPhone<span style="display: flex; color: $fg3">{svg(I_CHEVD, 12, 2.2)}</span></button>')


def toolbar(title, sub, empty=False):
    right = conn_button() + ("" if empty else btn("Pause all", icon_=I_PAUSE))
    return (f'<header style="flex: none; display: flex; align-items: center; gap: 12px; height: 52px; padding: 0 16px 0 24px; border-bottom: 1px solid $hair2; background: $sheet2">'
            f'<div style="flex: 1; min-width: 0; display: flex; flex-direction: column; gap: 1px"><h1 style="margin: 0; font-size: 15px; font-weight: 600; letter-spacing: -.01em">{title}</h1>'
            f'<span class="num" style="font-size: 11.5px; color: $fg3">{sub}</span></div>{addfield()}{right}</header>')


# ---------- main window ----------
def seg_map():
    out = []
    for i in range(256):
        wifi = ((i * 37 + (i // 7) * 11) % 100) < 63
        out.append(('<i class="w"></i>' if wifi else '<i class="p"></i>') if i < 159 else '<i></i>')
    return "".join(out)


def speed_chart():
    hs = [13, 15, 14, 17, 19, 18, 20, 22, 20, 23, 25, 23, 24, 27, 25, 24, 26, 28, 26, 27, 29, 27, 28, 30, 28, 29, 30, 29, 30, 29, 30, 30]
    return "".join(f'<i class="bw" style="flex: 1; display: block; height: {h}px; border-radius: 1px; opacity: {0.45 if i < 31 else 1}"></i>' for i, h in enumerate(hs))


def figure(value, label, size=22):
    return (f'<div style="display: flex; flex-direction: column; gap: 2px"><span class="num" style="font-size: {size}px; font-weight: 600; letter-spacing: -.02em; line-height: 1.1; white-space: nowrap">{value}</span>'
            f'<span style="font-size: 12px; color: $fg3">{label}</span></div>')


def hero():
    return f'''<article aria-label="ubuntu-26.04-desktop-arm64.iso, 62 percent downloaded" style="display: flex; flex-direction: column; gap: 14px; padding: 16px 20px 18px">
  <div style="display: flex; align-items: center; gap: 14px">
    {fileicon("ISO", 40)}
    <div style="flex: 1; min-width: 0; display: flex; flex-direction: column; gap: 3px">
      <h3 style="margin: 0; font-size: 15px; font-weight: 600; letter-spacing: -.01em; white-space: nowrap; overflow: hidden; text-overflow: ellipsis">ubuntu-26.04-desktop-arm64.iso</h3>
      <span style="font-size: 12.5px; color: $fg3">From releases.ubuntu.com · Using Wi-Fi + iPhone</span>
    </div>
    {btn("Pause", icon_=I_PAUSE)}
    {iconbtn(I_MORE, "More actions")}
  </div>
  <div style="display: flex; flex-direction: column; gap: 12px">
    <div style="display: flex; align-items: flex-end; gap: 44px">
      {figure("62%", "downloaded", 30)}
      {figure("41.6 MB/s", "speed")}
      {figure("About 1 min", "left")}
      <span style="flex: 1"></span>
      <span class="num" style="font-size: 12.5px; color: $fg3; padding-bottom: 1px">3.87 of 6.25 GB</span>
    </div>
    {bar(62, h=8)}
  </div>
  <div style="display: flex; flex-direction: column; gap: 12px; padding: 12px 14px 14px; border-radius: 10px; background: $paper2; border: 1px solid $rule">
    <div style="display: flex; align-items: center; justify-content: space-between; gap: 12px">
      <button type="button" aria-expanded="true" style="display: inline-flex; align-items: center; gap: 5px; padding: 0; border: 0; background: transparent; font-size: 12.5px; font-weight: 600; color: $fg2">{svg(I_CHEVD, 13, 2.2)}Details</button>
      <button type="button" aria-expanded="false" style="display: inline-flex; align-items: center; gap: 4px; padding: 0; border: 0; background: transparent; font-size: 12.5px; color: $fg2">Show connections <span class="num" style="color: $fg3">(16)</span>{svg(I_CHEV, 13, 2.2)}</button>
    </div>
    <div style="display: flex; align-items: flex-start; justify-content: space-between; gap: 32px">
      <div style="display: flex; flex-direction: column; gap: 8px">
        <div class="map" role="img" aria-label="Map of the file: the first 62 percent is downloaded, about two thirds of it over Wi-Fi and the rest over iPhone">{seg_map()}</div>
        <span style="font-size: 12px; color: $fg3">Each square is a part of the file.&ensp;<span aria-hidden="true" style="color: $blueink">■</span> Blue: Wi-Fi&ensp;<span aria-hidden="true" style="color: $grey">■</span> Grey: iPhone&ensp;<span aria-hidden="true" style="color: $hair">■</span> Empty: still to come</span>
      </div>
      <div style="flex: 1; min-width: 0; display: flex; flex-direction: column; gap: 8px">
        <div role="img" aria-label="Speed over the last minute, rising to 41.6 megabytes per second" style="display: flex; align-items: flex-end; gap: 2px; height: 30px">{speed_chart()}</div>
        <span style="font-size: 12px; color: $fg3">Speed over the last minute</span>
      </div>
    </div>
  </div>
</article>'''


def active_row(ext, name, pct, meta):
    return f'''<article style="display: flex; align-items: center; gap: 14px; padding: 14px 20px; border-top: 1px solid $rule">
  {fileicon(ext, 40)}
  <div style="flex: 1; min-width: 0; display: flex; flex-direction: column; gap: 7px">
    <div style="display: flex; align-items: baseline; justify-content: space-between; gap: 12px">
      <h3 style="margin: 0; font-size: 13.5px; font-weight: 600; white-space: nowrap; overflow: hidden; text-overflow: ellipsis">{name}</h3>
      <span class="num" style="flex: none; font-size: 12.5px; color: $fg2">{meta}</span>
    </div>
    {bar(pct)}
  </div>
  <span class="num" style="flex: none; width: 40px; text-align: right; font-size: 15px; font-weight: 600">{pct}%</span>
  {btn("Pause", icon_=I_PAUSE)}
</article>'''


def list_row(ext, name, meta, right, first=False, h=44):
    bt = "" if first else "border-top: 1px solid $rule; "
    return f'''<div style="{bt}display: flex; align-items: center; gap: 12px; min-height: {h}px; padding: 0 12px 0 20px">
  {fileicon(ext, 30)}
  <span style="flex: 1; min-width: 0; font-size: 13px; font-weight: 500; white-space: nowrap; overflow: hidden; text-overflow: ellipsis">{name}</span>
  <span class="num" style="flex: none; font-size: 12.5px; color: $fg3">{meta}</span>
  {right}
</div>'''


def textbtn(label):
    return (f'<button type="button" style="flex: none; height: 26px; min-width: 80px; padding: 0 10px; border: 1px solid $hair; border-radius: 7px; background: $sheet; '
            f'font-size: 12.5px; font-weight: 500; color: $fg">{label}</button>')


def main_window():
    done = f'<span style="display: inline-flex; align-items: center; gap: 4px">{svg(I_CHECK, 13, 2.4)}'
    content = f'''<main style="flex: 1; min-height: 0; display: flex; flex-direction: column; gap: 10px; padding: 20px 24px 0; background: $paper2">
  {heading("Downloading", 2)}
  {group(hero() + active_row("MP4", "keynote-talk-4k.mp4", 21, "9.3 MB/s · about 2 min left"))}
  <div style="height: 6px"></div>
  {heading("Up next", 3, "Starts on its own when a download finishes")}
  {group(list_row("DMG", "blender-5.2-macos-arm64.dmg", "412 MB", textbtn("Start now"), True)
         + list_row("ZST", "imagenet-val.tar.zst", "12 GB", textbtn("Start now"))
         + list_row("BT", "Sintel 4K (torrent)", "4.3 GB", textbtn("Start now")))}
  <div style="height: 6px"></div>
  {heading("Recently finished", None, '<a href="#">Show all 10</a>')}
  {group(list_row("XIP", "xcode-26.4.xip", done + "7.1 GB · 2:02 PM</span>", textbtn("Open"), True)
         + list_row("EPUB", "Moby Dick - Herman Melville.epub", done + "1.2 MB · 1:40 PM</span>", textbtn("Open")))}
</main>'''
    right = (f'<div style="flex: 1; min-width: 0; display: flex; flex-direction: column">'
             f'{toolbar("Downloads", "2 downloading · 3 up next")}{content}</div>')
    return window(sidebar() + right, 1280, 800)


def window(inner, w, h, col=False):
    d = "column" if col else "row"
    return (f'<div style="width: {w}px; height: {h}px; box-sizing: border-box; display: flex; flex-direction: {d}; overflow: hidden; '
            f'border: 1px solid $hair2; border-radius: 14px; background: $sheet; box-shadow: $shadow">{inner}</div>')


def board(inner, w, h):
    return (f'<div style="width: {w}px; height: {h}px; box-sizing: border-box; display: flex; align-items: center; justify-content: center; '
            f'background-color: $paper; background-image: radial-gradient($dot 1px, transparent 1px); background-size: 22px 22px; '
            f"color: $fg; font-family: {SYS}\">{inner}</div>")


# ---------- add link ----------
def command_board():
    def opt(label, value, extra="", first=False):
        bt = "" if first else " border-top: 1px solid $rule;"
        return (f'<div style="display: flex; align-items: center; gap: 12px; min-height: 44px;{bt}">'
                f'<span style="width: 110px; flex: none; font-size: 13px; color: $fg3">{label}</span>'
                f'<span style="flex: 1; min-width: 0; font-size: 13px">{value}</span>{extra}</div>')

    def also(icon_, a, b, first=False):
        bt = "" if first else " border-top: 1px solid $rule;"
        return (f'<div style="display: flex; align-items: center; gap: 10px; min-height: 36px;{bt} font-size: 13px"><span style="display: flex; color: $fg3">{svg(icon_, 15)}</span>'
                f'<span style="font-weight: 500">{a}</span><span style="color: $fg3">{b}</span></div>')
    bar_ = (f'<header style="flex: none; display: flex; align-items: center; gap: 16px; height: 52px; padding: 0 16px; border-bottom: 1px solid $hair2; background: $sheet2">'
            f'{LIGHTS}{wordmark()}<span style="width: 2px"></span>{addfield(True)}</header>')
    panel = f'''<div role="dialog" aria-label="Download this file" style="width: 610px; margin: 8px 0 0 193px; box-sizing: border-box; display: flex; flex-direction: column; border: 1px solid $hair; border-radius: 12px; background: $sheet; box-shadow: $pop; overflow: hidden">
  <div style="display: flex; align-items: center; gap: 14px; padding: 16px 18px">
    {fileicon("ISO", 40)}
    <div style="flex: 1; min-width: 0; display: flex; flex-direction: column; gap: 3px">
      <span style="font-size: 15px; font-weight: 600; letter-spacing: -.01em; white-space: nowrap; overflow: hidden; text-overflow: ellipsis">ubuntu-26.04-desktop-arm64.iso</span>
      <span class="num" style="font-size: 12.5px; color: $fg3">6.25 GB · from releases.ubuntu.com</span>
    </div>
  </div>
  <div style="display: flex; flex-direction: column; padding: 0 18px; border-top: 1px solid $rule">
    {opt("Save to", f'<span style="display: inline-flex; align-items: center; gap: 7px"><span style="display: flex; color: $blueink">{svg(I_FOLDER, 16)}</span>Downloads</span>', btn("Change…"), True)}
    {opt("Download using", "Wi-Fi + iPhone together")}
    <div style="border-top: 1px solid $rule"><button type="button" aria-expanded="false" style="display: inline-flex; align-items: center; gap: 5px; height: 40px; padding: 0; border: 0; background: transparent; font-size: 13px; color: $fg2">{svg(I_CHEV, 13, 2.2)}More options</button></div>
  </div>
  <div style="display: flex; align-items: center; justify-content: space-between; gap: 12px; padding: 12px 18px; border-top: 1px solid $rule; background: $sheet2">
    <span style="font-size: 12.5px; color: $fg3">You can quit anytime. It picks up where it left off.</span>
    <span style="display: flex; gap: 8px">{btn("Add to Up next")}{btn("Download", True, icon_=I_DOWN)}</span>
  </div>
</div>
<div style="width: 610px; margin: 14px 0 0 193px; box-sizing: border-box; padding: 12px 18px 6px; border: 1px solid $hair2; border-radius: 12px; background: $sheet">
  <p style="padding-bottom: 6px; font-size: 12.5px; font-weight: 600; color: $fg2">You can also paste</p>
  {also(I_FILM, "A video page", "to save the video", True)}
  {also(I_LINK, "A torrent or magnet link", "to download the torrent")}
  {also(I_SEARCH, "A book title", "to search free libraries")}
</div>'''
    inner = bar_ + f'<div style="flex: 1; min-height: 0; background: $paper2">{panel}</div>'
    return board(window(inner, 820, 496, col=True), 900, 560)


# ---------- connections ----------
def connections_board():
    def link(icon_, color, name, sub, speed, on, dim=False, first=False):
        bt = "" if first else "border-top: 1px solid $rule; "
        nc = "$fg3" if dim else "$fg"
        sp = (f'<span class="num" style="flex: none; font-size: 13px; font-weight: 600">{speed}</span>' if speed else "")
        return f'''<div style="{bt}display: flex; align-items: center; gap: 12px; min-height: 54px; padding: 0 14px">
      <span style="flex: none; display: flex; color: {color}">{svg(icon_, 20)}</span>
      <div style="flex: 1; min-width: 0; display: flex; flex-direction: column; gap: 1px">
        <span style="font-size: 13px; font-weight: 500; color: {nc}">{name}</span>
        <span style="font-size: 12px; color: $fg3">{sub}</span>
      </div>
      {sp}
      {switch(on, name)}
    </div>'''
    pop = f'''<div role="dialog" aria-label="Connections" style="position: relative; width: 400px; box-sizing: border-box; display: flex; flex-direction: column; gap: 14px; padding: 18px; border: 1px solid $hair; border-radius: 14px; background: $paper2; box-shadow: $pop">
  <span aria-hidden="true" style="position: absolute; top: -7px; right: 174px; width: 12px; height: 12px; background: $paper2; border-left: 1px solid $hair; border-top: 1px solid $hair; transform: rotate(45deg)"></span>
  <h3 style="margin: 0; font-size: 15px; font-weight: 600; letter-spacing: -.01em">Connections</h3>
  <div style="display: flex; align-items: center; gap: 14px; padding: 12px 14px; border: 1px solid $hair2; border-radius: 10px; background: $sheet">
    <div style="flex: 1; display: flex; flex-direction: column; gap: 3px">
      <span style="font-size: 13px; font-weight: 600">Use Wi-Fi and iPhone together</span>
      <span style="font-size: 12px; line-height: 1.45; color: $fg3">Downloads go faster by using both at once.</span>
    </div>
    {switch(True, "Use Wi-Fi and iPhone together")}
  </div>
  <div style="display: flex; flex-direction: column; gap: 9px; padding: 0 2px">
    <div style="display: flex; align-items: baseline; justify-content: space-between"><span style="font-size: 12.5px; color: $fg3">Right now</span><span class="num" style="font-size: 20px; font-weight: 600; letter-spacing: -.02em">41.6 MB/s</span></div>
    <div role="img" aria-label="Wi-Fi is carrying about two thirds, iPhone one third" style="display: flex; gap: 2px; height: 8px"><span style="flex: 63; border-radius: 4px 0 0 4px; background: $blueink"></span><span style="flex: 37; border-radius: 0 4px 4px 0; background: $grey"></span></div>
    <div class="num" style="display: flex; justify-content: space-between; font-size: 12px; color: $fg2"><span><span aria-hidden="true" style="color: $blueink">■</span> Wi-Fi 26.4 MB/s</span><span>iPhone 15.2 MB/s <span aria-hidden="true" style="color: $grey">■</span></span></div>
  </div>
  <div style="display: flex; flex-direction: column; border: 1px solid $hair2; border-radius: 10px; background: $sheet; overflow: hidden">
    {link(I_WIFI, "$blueink", "Wi-Fi", "Connected", "26.4 MB/s", True, first=True)}
    {link(I_PHONE, "$fg2", "iPhone (USB)", "Connected · uses mobile data", "15.2 MB/s", True)}
    {link(I_PLUG, "$fg3", "USB-C Ethernet", "No internet on this one right now", "", False, dim=True)}
  </div>
  <div style="display: flex; align-items: center; justify-content: space-between; padding: 0 2px">
    <span style="font-size: 12px; color: $fg3">Turn a connection off to stop using it.</span>
    <a href="#" style="font-size: 12.5px">Network settings…</a>
  </div>
</div>'''
    anchor = (f'<div style="display: flex; flex-direction: column; align-items: flex-end; gap: 12px">'
              f'<div style="display: flex; align-items: center; gap: 8px; padding: 8px 10px; border: 1px solid $hair2; border-radius: 12px; background: $sheet2; margin-right: 12px">'
              f'{conn_button(True)}{btn("Pause all", icon_=I_PAUSE)}</div>{pop}</div>')
    return board(anchor, 480, 660)


# ---------- needs a look ----------
def states_board():
    def status(icon_, color, text):
        return (f'<span style="flex: none; display: inline-flex; align-items: center; gap: 6px; font-size: 12.5px; font-weight: 600; color: {color}; white-space: nowrap">'
                f'{svg(icon_, 15, 2)}{text}</span>')

    def row(ext, name, st, msg, doing, actions, first=False):
        bt = "" if first else "border-top: 1px solid $rule; "
        d = f'<span class="num" style="font-size: 12.5px; font-weight: 500; color: $fg">{doing}</span>' if doing else ""
        return f'''<article style="{bt}display: flex; align-items: flex-start; gap: 14px; padding: 18px 20px">
    {fileicon(ext, 40)}
    <div style="flex: 1; min-width: 0; display: flex; flex-direction: column; gap: 6px">
      <div style="display: flex; align-items: center; justify-content: space-between; gap: 12px">
        <h3 style="margin: 0; font-size: 14px; font-weight: 600; white-space: nowrap; overflow: hidden; text-overflow: ellipsis">{name}</h3>{st}
      </div>
      <p style="max-width: 500px; font-size: 13px; line-height: 1.5; color: $fg2">{msg}</p>
      <div style="display: flex; align-items: center; justify-content: space-between; gap: 12px; padding-top: 6px">{d}<span style="flex: 1"></span><span style="display: flex; gap: 8px">{actions}</span></div>
    </div>
  </article>'''
    rows = (
        row("TAR", "llama-weights-part3.tar", status(I_CLOCK, "$warnink", "Waiting"),
            "Nothing is coming through from this website right now. MacGet keeps trying on its own, and the 7.4 GB you already have is safe.",
            "Trying again in 1:12", btn("Pause") + btn("Try now", True), True)
        + row("ZIP", "broken-mirror.zip", status(I_WARN, "$alarmink", "Couldn’t download"),
              "The server refused this link. It may have expired. Paste a new link and MacGet will try again.",
              "", btn("Remove") + btn("Paste new link", True))
        + row("PKG", "sdk-tools-26.4.pkg", status(I_INFO, "$blueink", "Downloading slowly"),
              "This website limits how fast you can download from it. MacGet is going as fast as it allows.",
              "6.8 MB/s · about 3 min left", btn("Details"))
        + row("BT", "Sintel 4K (torrent)", status(I_INFO, "$blueink", "Getting torrent info…"),
              "MacGet can’t reach other people sharing this file very well, so it may be slow. You can fix this with port forwarding.",
              "", btn("Pause") + btn("Learn how", True))
    )
    card = (f'<div style="width: 720px; box-sizing: border-box; display: flex; flex-direction: column; border: 1px solid $hair2; border-radius: 14px; background: $sheet; '
            f'box-shadow: $shadow; overflow: hidden"><div style="display: flex; align-items: baseline; justify-content: space-between; padding: 16px 20px 14px; border-bottom: 1px solid $hair2; background: $sheet2">'
            f'<h2 style="margin: 0; font-size: 15px; font-weight: 600; letter-spacing: -.01em">Needs a look <span class="num" style="font-weight: 400; color: $fg3">4</span></h2>'
            f'<span style="font-size: 12px; color: $fg3">Nothing here loses what you’ve already downloaded</span></div>{rows}</div>')
    return board(card, 840, 700)


# ---------- empty ----------
def empty_board():
    zone = f'''<main style="flex: 1; min-height: 0; display: flex; padding: 24px; background: $paper2">
  <div style="flex: 1; display: flex; flex-direction: column; align-items: center; justify-content: center; gap: 22px; border: 1.5px dashed $hair; border-radius: 16px">
    {refined(72)}
    <div style="display: flex; flex-direction: column; align-items: center; gap: 8px">
      <h2 style="margin: 0; font-size: 26px; font-weight: 600; letter-spacing: -.02em">Paste or drop a link to start</h2>
      <p style="max-width: 420px; text-align: center; font-size: 14px; line-height: 1.5; color: $fg2">Files, videos and torrents all work. You can quit anytime, and your downloads pick up where they left off.</p>
    </div>
    <div style="display: flex; align-items: center; gap: 12px; width: 480px; box-sizing: border-box; padding: 10px 10px 10px 14px; border: 1px solid $hair2; border-radius: 12px; background: $sheet">
      <span style="display: flex; color: $blueink">{svg(I_CLIP, 20)}</span>
      <div style="flex: 1; min-width: 0; display: flex; flex-direction: column; gap: 2px">
        <span style="font-size: 12px; color: $fg3">You copied a link</span>
        <span style="font-size: 13px; font-weight: 500; white-space: nowrap; overflow: hidden; text-overflow: ellipsis">ubuntu-26.04-desktop-arm64.iso</span>
      </div>
      {btn("Download", True, icon_=I_DOWN, h=32)}
    </div>
    <div style="display: flex; align-items: center; gap: 10px; font-size: 13px; color: $fg3">
      <span>Nothing to download yet?</span>{btn("Browse free books", icon_=I_BOOK)}
    </div>
  </div>
</main>'''
    right = (f'<div style="flex: 1; min-width: 0; display: flex; flex-direction: column">'
             f'{toolbar("Downloads", "Nothing downloading", empty=True)}{zone}</div>')
    return board(window(sidebar(True) + right, 1080, 680), 1200, 800)


# ---------- app icon ----------
def icon_board():
    N = NIGHT

    def sizes(kind, label, fg, sub):
        def one(px, shown):
            ic = icon(kind, shown) if kind == "c" else refined(shown)
            return (f'<div style="display: flex; flex-direction: column; align-items: center; gap: 8px">{ic}'
                    f'<span class="num" style="font-size: 11.5px; color: {sub}">{px}</span></div>')
        return (f'<div style="display: flex; align-items: flex-end; gap: 32px"><span style="width: 64px; align-self: center; font-size: 13px; font-weight: 600; color: {fg}">{label}</span>'
                f'{one("1024, shown small", 160)}{one("128", 128)}{one("32", 32)}{one("16", 16)}</div>')

    def panel(bg, border, fg, sub, name):
        return (f'<div style="display: flex; flex-direction: column; gap: 18px; padding: 20px 28px 22px; border: 1px solid {border}; border-radius: 16px; background: {bg}">'
                f'<span style="font-size: 12px; color: {sub}">{name}</span>{sizes("c", "Current", fg, sub)}{sizes("r", "Refined", fg, sub)}</div>')

    def dock(bg, glass, border, tile, dotc, name, sub):
        tiles = "".join(f'<span style="width: 44px; height: 44px; border-radius: 10px; background: {tile}"></span>' for _ in range(2))
        mine = (f'<span style="position: relative; display: flex">{refined(44)}<span style="position: absolute; left: 20px; bottom: -8px; width: 4px; height: 4px; border-radius: 50%; background: {dotc}"></span></span>')
        return (f'<div style="flex: 1; display: flex; flex-direction: column; align-items: center; gap: 10px; padding: 16px 16px 14px; border-radius: 14px; background: {bg}">'
                f'<div style="display: flex; align-items: center; gap: 10px; padding: 8px 10px 12px; border: 1px solid {border}; border-radius: 18px; background: {glass}">{tiles}{mine}{tiles}</div>'
                f'<span style="font-size: 11.5px; color: {sub}">{name}</span></div>')

    def usage(bg, border, fg, sub, name):
        return (f'<div style="flex: 1; display: flex; flex-direction: column; align-items: center; justify-content: space-between; gap: 10px; padding: 16px 16px 14px; border: 1px solid {border}; border-radius: 14px; background: {bg}; color: {fg}">'
                f'<div style="flex: 1; display: flex; align-items: center; gap: 22px"><span style="display: flex; align-items: center; gap: 10px">{refined(40)}<span style="font-size: 26px; font-weight: 700; letter-spacing: -.03em">MacGet</span></span>'
                f'<span style="display: flex; align-items: center; gap: 8px">{refined(22)}<span style="font-size: 15px; font-weight: 700; letter-spacing: -.02em">MacGet</span></span></div>'
                f'<span style="font-size: 11.5px; color: {sub}">{name}</span></div>')
    body = f'''<div style="width: 1288px; display: flex; flex-direction: column; gap: 20px">
  <div style="display: flex; align-items: flex-end; justify-content: space-between; gap: 48px">
    <h2 style="margin: 0; font-size: 26px; font-weight: 600; letter-spacing: -.02em">App icon: refined</h2>
    <p style="max-width: 800px; font-size: 13px; line-height: 1.55; color: $fg2">Same arrow, same three streams, same rounded square. The ground moves from moon-haze slate to the new ink, and the one blue appears as the glow at the top right and on the leading stream. The arrowhead’s shoulders are rounded to match the stream ends and the arrow sits a little higher so it looks centred. At 32 px and below the streams are slightly wider apart so all three stay visible.</p>
  </div>
  <div style="display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 20px">
    {panel("$paper2", "$hair2", "$fg", "$fg3", "On a light desktop")}
    {panel(N["paper"], N["hair2"], N["fg"], N["fg3"], "On a dark desktop")}
  </div>
  <div style="display: grid; grid-template-columns: repeat(4, minmax(0, 1fr)); gap: 20px">
    {dock("#dcdad3", "rgba(255,255,255,.55)", "rgba(255,255,255,.7)", "rgba(15,15,16,.14)", "#3e3e44", "In the Dock, light", "$fg3")}
    {dock("#060607", "rgba(255,255,255,.10)", "rgba(255,255,255,.16)", "rgba(255,255,255,.14)", "#cfcec8", "In the Dock, dark", N["fg3"])}
    {usage("$sheet", "$hair2", "$fg", "$fg3", "Wordmark and sidebar, light")}
    {usage(N["sheet2"], N["hair2"], N["fg"], N["fg3"], "Wordmark and sidebar, dark")}
  </div>
</div>'''
    return board(body, 1400, 920)


BOARDS = {
    "Main.dc.html": ("MacGet main window, Day", 1400, 920, lambda: board(main_window(), 1400, 920), DAY),
    "Night.dc.html": ("MacGet main window, Night", 1400, 920, lambda: board(main_window(), 1400, 920), NIGHT),
    "AddLink.dc.html": ("Adding a pasted link", 900, 560, command_board, DAY),
    "Connections.dc.html": ("Connections popover", 480, 660, connections_board, DAY),
    "Empty.dc.html": ("Empty window, first run", 1200, 800, empty_board, DAY),
    "States.dc.html": ("Downloads that need a look", 840, 700, states_board, DAY),
    "AppIcon.dc.html": ("App icon, current and refined", 1400, 920, icon_board, DAY),
}

DC = """<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>%(title)s</title>
<script src="./support.js"></script>
</head>
<body>
<x-dc>
<helmet>
%(helmet)s
</helmet>
%(body)s
</x-dc>
<script type="text/x-dc" data-dc-script data-props='{"$preview":{"width":%(w)d,"height":%(h)d}}'>
class Component extends DCLogic {
  renderVals() {
    return {};
  }
}
</script>
</body>
</html>
"""

PREVIEW = """<!doctype html><html lang="en"><head><meta charset="utf-8"><title>%(title)s</title>
%(helmet)s
</head><body>%(body)s</body></html>
"""

for name, (title, w, h, fn, theme) in BOARDS.items():
    body = Template(fn()).substitute(theme)
    helmet = Template(HELMET).substitute(theme)
    assert "{{" not in body
    args = dict(title=title, helmet=helmet, body=body, w=w, h=h)
    with open(os.path.join(ROOT, "project", name), "w") as f:
        f.write(DC % args)
    with open(os.path.join(ROOT, "preview", name.replace(".dc.html", ".html")), "w") as f:
        f.write(PREVIEW % args)
    print(name, len(body))
