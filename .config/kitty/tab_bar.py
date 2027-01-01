"""Modernized charcoal Kitty tab bar with glowing '>' chevrons and dimmed inactive tabs."""

from __future__ import annotations

import contextlib
import re
import socket
import time
from collections.abc import Sequence

from kitty.boss import get_boss
from kitty.fast_data_types import Screen
from kitty.tab_bar import (
    DrawData,
    ExtraData,
    TabBarData,
    as_rgb,
)
from kitty.utils import color_as_int

try:
    from kitty.fast_data_types import wcswidth as _kitty_wcswidth
except ImportError:  # pragma: no cover - unit tests mocking kitty.fast_data_types
    _kitty_wcswidth = None

_LOCAL_HOSTNAME = socket.gethostname().split(".")[0]
_HOST_CACHE: dict[str, object] = {
    "win_id": None,
    "title": None,
    "ts": 0.0,
    "host": _LOCAL_HOSTNAME,
}
_HOST_CACHE_TTL_SEC = 0.5

# Palette tokens: high-contrast bright green highlight on neutral charcoal
_CHEVRON_DIM = as_rgb(0x3B3D40)
_ACTIVE_CHEVRON = as_rgb(0xA8E0B7)
_BELL_CHEVRON = as_rgb(0xE0A364)

_ACTIVE_HOST = as_rgb(0xFFFFFF)
_ACTIVE_CTX = as_rgb(0xC9F0D3)
_ACTIVE_DOT = as_rgb(0x7DB88E)

_INACTIVE_HOST = as_rgb(0x6B6D70)
_INACTIVE_CTX = as_rgb(0x4D4F52)
_INACTIVE_DOT = as_rgb(0x3F4144)
_INACTIVE_DIAMOND = as_rgb(0x57595C)

_BELL_GLYPH = as_rgb(0xE0A364)
_BELL_HOST = as_rgb(0xEFE3D3)
_BELL_CTX = as_rgb(0xC9AD88)
_ACTIVITY_GLYPH = as_rgb(0x79ABE0)

_CHIP_LOCAL_FG = as_rgb(0x909396)
_CHIP_LOCAL_ACCENT = as_rgb(0x5D6063)
_CHIP_REMOTE_FG = as_rgb(0xF2F5F3)

_MINERAL_COLORS: dict[str, int] = {
    "chaldecony": 0xA7C5E8,
    "chert": 0xE0A364,
    "chrysocolla": 0x84C7D0,
    "chrysoprase": 0x88C097,
}

_PLAIN_SSH_RE = re.compile(r"^[^@\s]+@([A-Za-z0-9._-]+):(.*)$")
_AGENT_WIN_RE = re.compile(r"^(?:jetski|agy|antigravity):(.*)$")
_SHELL_CMDS = {"zsh", "bash", "sh", "fish"}


def _cell_width(text: str) -> int:
    """Measure terminal display width in cells, falling back to len in mocks."""
    if _kitty_wcswidth is not None:
        w = _kitty_wcswidth(text)
        if isinstance(w, int) and w >= 0:
            return w
    return len(text)


def simplify_tab_title(raw_title: str) -> tuple[str | None, str]:
    """Parse tmux, SSH, and agent window titles into clean (host, context) pairs."""
    title = (raw_title or "").strip()
    if not title:
        return (None, "~")

    if " | " in title:
        left, right = title.split(" | ", 1)
        host = left.split("@")[-1].split(".")[0].strip() or None

        sess = ""
        rest = right.strip()
        if ": " in rest:
            candidate_sess, after_sess = rest.split(": ", 1)
            if " " not in candidate_sess:
                sess = candidate_sess.strip()
                rest = after_sess.strip()

        win = rest
        cmd = ""
        if " - " in rest:
            win, cmd = rest.rsplit(" - ", 1)
            win = win.strip()
            cmd = cmd.strip()

        sess_prefix = f"{sess}/" if sess and not sess.isdigit() else ""

        agent_match = _AGENT_WIN_RE.match(win)
        if agent_match:
            ws = agent_match.group(1).strip()
            ctx = f"{sess_prefix}{ws}" if ws else f"{sess_prefix}{win}"
            return (host, ctx)

        if cmd in _SHELL_CMDS and win:
            return (host, f"{sess_prefix}{win}")
        if not win or win == cmd:
            return (host, f"{sess_prefix}{cmd or win}")
        if win in ("~", "zsh", "bash") and cmd:
            return (host, f"{sess_prefix}{cmd}")
        return (host, f"{sess_prefix}{win}")

    ssh_match = _PLAIN_SSH_RE.match(title)
    if ssh_match:
        host = ssh_match.group(1).split(".")[0]
        path = ssh_match.group(2).strip() or "~"
        return (host, path)

    if title.startswith("Jetski [jetski] "):
        return (None, "jetski · " + title[len("Jetski [jetski] ") :].strip())

    return (None, title)


def extract_host_from_cmdline(cmdline: Sequence[str] | None) -> str | None:
    """Extract destination host from an SSH or kitten ssh process command line."""
    if not cmdline:
        return None

    ssh_idx = -1
    for idx, arg in enumerate(cmdline):
        if arg in ("ssh", "kitten") or arg.endswith(("/ssh", "/kitten")):
            ssh_idx = idx
            break

    if ssh_idx == -1:
        return None

    sub_cmdline = cmdline[ssh_idx + 1 :]

    if "--" in sub_cmdline:
        dash_idx = sub_cmdline.index("--")
        if dash_idx + 1 < len(sub_cmdline):
            candidate = sub_cmdline[dash_idx + 1]
            if (
                candidate
                and not candidate.startswith("-")
                and candidate not in ("exec", "sh", "bash", "zsh")
            ):
                return candidate.split("@")[-1].split(":")[0].split(".")[0]

    flags_with_val = {
        "-b",
        "-c",
        "-e",
        "-i",
        "-l",
        "-m",
        "-o",
        "-p",
        "-w",
        "-B",
        "-D",
        "-E",
        "-F",
        "-I",
        "-J",
        "-L",
        "-O",
        "-Q",
        "-R",
        "-S",
        "-W",
    }
    skip_next = False
    for arg in sub_cmdline:
        if skip_next:
            skip_next = False
            continue
        if arg in flags_with_val:
            skip_next = True
            continue
        if (
            arg.startswith("-")
            or "=" in arg
            or arg in ("ssh", "exec", "sh", "bash", "zsh")
        ):
            continue
        parts = arg.split("@")[-1].split(":")[0].split(".")[0].split()
        if parts:
            return parts[0]

    return None


def get_ssh_hostname() -> str:
    """Attempt to extract current hostname from active window process or title.

    Caches process-table lookups briefly so high-frequency tab-bar drag redraws
    do not repeatedly query child OS processes on every mouse-move event.
    """
    with contextlib.suppress(Exception):
        boss = get_boss()
        if boss is not None and boss.active_window is not None:
            win = boss.active_window
            win_id = getattr(win, "id", None)
            title = win.title.strip() if getattr(win, "title", None) else ""
            now = time.monotonic()

            if (
                win_id is not None
                and _HOST_CACHE.get("win_id") == win_id
                and _HOST_CACHE.get("title") == title
                and (now - float(_HOST_CACHE.get("ts", 0.0))) < _HOST_CACHE_TTL_SEC
            ):
                return str(_HOST_CACHE["host"])

            resolved: str | None = None

            if hasattr(win, "child") and win.child is not None:
                fg_procs = getattr(win.child, "foreground_processes", []) or []
                for proc in fg_procs:
                    cmdline = (
                        proc.get("cmdline", [])
                        if isinstance(proc, dict)
                        else getattr(proc, "cmdline", [])
                    )
                    host = extract_host_from_cmdline(cmdline)
                    if host:
                        resolved = host
                        break

            if not resolved and title and "@" in title:
                host_part = title.split("@", 1)[1].strip()
                cleaned = host_part.split(":")[0].split(".")[0].split()[0]
                if cleaned:
                    resolved = cleaned

            final_host = resolved or _LOCAL_HOSTNAME
            _HOST_CACHE["win_id"] = win_id
            _HOST_CACHE["title"] = title
            _HOST_CACHE["ts"] = now
            _HOST_CACHE["host"] = final_host
            return final_host

    return _LOCAL_HOSTNAME


def _is_real_bool_attr(obj: object, attr: str) -> bool:
    """Read a boolean attribute safely even when mocked in unit tests."""
    val = getattr(obj, attr, None)
    return isinstance(val, bool) and val


def _draw_spans_clipped(
    screen: Screen,
    spans: Sequence[tuple[str, int, bool]],
    max_cells: int,
) -> None:
    """Draw colored (text, fg, bold) spans within max_cells, appending '…' on clip."""
    if max_cells <= 0:
        return
    total_width = sum(_cell_width(text) for text, _, _ in spans)
    if total_width <= max_cells:
        for text, fg, bold in spans:
            if not text:
                continue
            screen.cursor.fg = fg
            screen.cursor.bold = bold
            screen.draw(text)
        screen.cursor.bold = False
        return

    remaining = max_cells - 1
    last_fg = spans[0][1] if spans else screen.cursor.fg
    for text, fg, bold in spans:
        if not text:
            continue
        last_fg = fg
        screen.cursor.fg = fg
        screen.cursor.bold = bold
        for ch in text:
            w = _cell_width(ch)
            if w > remaining:
                screen.cursor.fg = last_fg
                screen.cursor.bold = False
                screen.draw("…")
                return
            screen.draw(ch)
            remaining -= w
    screen.cursor.bold = False
    screen.draw("…")


def draw_tab(
    draw_data: DrawData,
    screen: Screen,
    tab: TabBarData,
    before: int,
    max_title_length: int,
    index: int,
    is_last: bool,
    extra_data: ExtraData,
) -> int:
    """Draw dimmed inactive tabs vs bright glowing '>' active tab."""
    body_bg = as_rgb(color_as_int(draw_data.inactive_bg))

    has_bell = bool(getattr(tab, "needs_attention", False))
    has_activity = bool(getattr(tab, "has_activity_since_last_focus", False))

    prev_tab = None if index == 1 else getattr(extra_data, "prev_tab", None)
    prev_active = (
        _is_real_bool_attr(prev_tab, "is_active") if prev_tab is not None else False
    )
    prev_bell = (
        _is_real_bool_attr(prev_tab, "needs_attention")
        if prev_tab is not None
        else False
    )

    hostname = get_ssh_hostname() if is_last else ""
    chip_cells = (_cell_width(f" ◆ {hostname} ") + 1) if hostname else 0
    if is_last and not extra_data.for_layout:
        chip_start = max(0, screen.columns - chip_cells)
        reserved_chip = max(0, (before + max_title_length) - chip_start)
    else:
        reserved_chip = chip_cells

    suffix_span: tuple[str, int] | None = None
    if has_bell:
        raw_bell = getattr(draw_data, "bell_on_tab", None)
        bell_sym = (
            raw_bell.strip() if isinstance(raw_bell, str) and raw_bell.strip() else "󰂞"
        )
        suffix_span = (f" {bell_sym}", _BELL_GLYPH)
    elif has_activity:
        raw_act = getattr(draw_data, "tab_activity_symbol", None)
        act_sym = raw_act.strip() if isinstance(raw_act, str) else ""
        if act_sym:
            suffix_span = (f" {act_sym}", _ACTIVITY_GLYPH)

    suffix_cells = _cell_width(suffix_span[0]) if suffix_span else 0
    trailing_cells = 1 + suffix_cells + reserved_chip

    screen.cursor.bold = False
    screen.cursor.bg = body_bg

    if index == 1:
        screen.cursor.fg = _ACTIVE_HOST if tab.is_active else _INACTIVE_HOST
        screen.draw("  ")
    else:
        if tab.is_active or prev_active:
            chev_fg = _ACTIVE_CHEVRON
        elif has_bell or prev_bell:
            chev_fg = _BELL_CHEVRON
        else:
            chev_fg = _CHEVRON_DIM
        screen.cursor.fg = chev_fg
        screen.draw(" ")

    # Multi-tone content spans: [◆ host] [ · ctx] (bell/activity renders on right)
    spans: list[tuple[str, int, bool]] = []

    if tab.is_active:
        host_fg, dot_fg, ctx_fg = _ACTIVE_HOST, _ACTIVE_DOT, _ACTIVE_CTX
    elif has_bell:
        host_fg, dot_fg, ctx_fg = _BELL_HOST, _BELL_GLYPH, _BELL_CTX
    else:
        host_fg, dot_fg, ctx_fg = _INACTIVE_HOST, _INACTIVE_DOT, _INACTIVE_CTX

    host, ctx = simplify_tab_title(getattr(tab, "title", ""))
    if host:
        if tab.is_active:
            mineral = as_rgb(_MINERAL_COLORS.get(host, 0x84C7D0))
        elif has_bell:
            mineral = _BELL_GLYPH
        else:
            mineral = _INACTIVE_DIAMOND
        spans.append(("◆ ", mineral, False))
        spans.append((host, host_fg, tab.is_active))
        if ctx:
            spans.append((" · ", dot_fg, False))
            spans.append((ctx, ctx_fg, False))
    else:
        if " · " in ctx:
            lead, tail = ctx.split(" · ", 1)
            spans.append((lead, host_fg, tab.is_active))
            spans.append((" · ", dot_fg, False))
            spans.append((tail, ctx_fg, False))
        else:
            spans.append((ctx, host_fg, tab.is_active))

    budget = max(0, (before + max_title_length) - screen.cursor.x - trailing_cells)
    screen.cursor.bg = body_bg
    _draw_spans_clipped(screen, spans, budget)

    if (
        suffix_span is not None
        and (before + max_title_length - screen.cursor.x) >= 1 + suffix_cells
    ):
        screen.cursor.bg = body_bg
        screen.cursor.bold = False
        screen.cursor.fg = suffix_span[1]
        screen.draw(suffix_span[0])

    screen.cursor.bg = body_bg
    screen.cursor.bold = False
    screen.draw(" ")

    end = screen.cursor.x

    if is_last:
        if extra_data.for_layout:
            screen.cursor.x += chip_cells
        else:
            end_chev = (
                _ACTIVE_CHEVRON
                if tab.is_active
                else (_BELL_CHEVRON if has_bell else _CHEVRON_DIM)
            )
            draw_right_status(
                screen,
                draw_data,
                end_chevron_fg=end_chev,
                hostname=hostname,
            )

    return end


def draw_right_status(
    screen: Screen,
    draw_data: DrawData,
    last_tab_is_active: bool = False,
    end_chevron_fg: int | None = None,
    hostname: str | None = None,
) -> None:
    """Close the last tab with '' and pin a glowing '< ◆ host' chip on the right."""
    bar_bg = as_rgb(color_as_int(draw_data.inactive_bg))
    if end_chevron_fg is None:
        end_chevron_fg = _ACTIVE_CHEVRON if last_tab_is_active else _CHEVRON_DIM
    if hostname is None:
        hostname = get_ssh_hostname()

    if not hostname:
        gap = screen.columns - screen.cursor.x
        if gap > 0:
            screen.cursor.fg = end_chevron_fg
            screen.cursor.bg = bar_bg
            screen.draw("" + " " * (gap - 1))
        return

    status_text = f" ◆ {hostname} "
    cells_needed = _cell_width(status_text) + 1
    start = screen.columns - cells_needed

    if start < 0:
        remaining = screen.columns - screen.cursor.x
        if remaining > 0:
            screen.cursor.bg = bar_bg
            screen.draw(" " * remaining)
        return

    if screen.cursor.x < start:
        gap = start - screen.cursor.x
        screen.cursor.fg = end_chevron_fg
        screen.cursor.bg = bar_bg
        screen.draw("" + " " * (gap - 1))
    else:
        screen.cursor.x = start

    is_remote = hostname != _LOCAL_HOSTNAME
    if is_remote:
        mineral = as_rgb(_MINERAL_COLORS.get(hostname, 0x84C7D0))
        accent = mineral
        chip_fg = _CHIP_REMOTE_FG
    else:
        mineral = _CHIP_LOCAL_FG
        accent = _CHIP_LOCAL_ACCENT
        chip_fg = _CHIP_LOCAL_FG

    screen.cursor.bold = False
    screen.cursor.fg = accent
    screen.cursor.bg = bar_bg
    screen.draw("")

    screen.cursor.fg = mineral
    screen.cursor.bg = bar_bg
    screen.draw(" ◆ ")

    screen.cursor.fg = chip_fg
    screen.cursor.bg = bar_bg
    screen.cursor.bold = is_remote
    screen.draw(f"{hostname} ")
    screen.cursor.bold = False
