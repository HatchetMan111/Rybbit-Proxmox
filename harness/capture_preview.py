#!/usr/bin/env python3
"""Erzeugt die README-Vorschaubilder (Desktop 1440×900, Mobil 390×844) von
einer laufenden Rybbit-Instanz (eingeloggt, Dashboard mit Demo-Daten).

Usage:
  BASE_URL=http://10.120.1.105:8779 RB_EMAIL=admin@rybbit.local RB_PASS=… OUT_DIR=docs \
    python3 harness/capture_preview.py
"""
from __future__ import annotations

import os
import sys

from PIL import Image
from playwright.sync_api import sync_playwright

BASE = os.environ.get("BASE_URL", "http://127.0.0.1:8779").rstrip("/")
EMAIL = os.environ.get("RB_EMAIL", "")
PASS = os.environ.get("RB_PASS", "")
SITE_PATH = os.environ.get("SITE_PATH", "/1/main")
OUT_DIR = os.environ.get("OUT_DIR", "docs")
ARGS = ["--use-gl=swiftshader", "--enable-webgl", "--ignore-gpu-blocklist"]


def optimize(path: str) -> None:
    im = Image.open(path).convert("RGB")
    im.save(path, "PNG", optimize=True)
    if os.path.getsize(path) > 500 * 1024:
        im.quantize(colors=256, method=Image.Quantize.MEDIANCUT).save(path, "PNG", optimize=True)
    print(f"{path}: {os.path.getsize(path) // 1024} KB")


def login(browser):
    ctx = browser.new_context(viewport={"width": 1280, "height": 900}, locale="en-US")
    page = ctx.new_page()
    page.goto(BASE + "/login", wait_until="domcontentloaded", timeout=30000)
    page.wait_for_timeout(2500)
    page.fill("#email", EMAIL)
    page.fill("#password", PASS)
    page.click("button[type=submit]")
    page.wait_for_url(lambda u: "/login" not in u, timeout=60000)
    page.wait_for_timeout(1200)
    state = ctx.storage_state()
    ctx.close()
    return state


def capture(browser, state, width: int, height: int, mobile: bool, out: str) -> None:
    kwargs = dict(viewport={"width": width, "height": height}, locale="en-US", storage_state=state)
    if mobile:
        kwargs.update(is_mobile=True, has_touch=True, device_scale_factor=2)
    ctx = browser.new_context(**kwargs)
    page = ctx.new_page()
    page.goto(BASE + SITE_PATH, wait_until="domcontentloaded", timeout=30000)
    page.wait_for_timeout(800)
    ready = False
    for _ in range(45):
        try:
            ready = bool(page.evaluate(
                """() => document.querySelectorAll('number-flow-react').length >= 6 &&
                         [...document.querySelectorAll('[role=tab]')].some(e => e.textContent.trim() === 'Channels') &&
                         [...document.querySelectorAll('.animate-pulse')].every(e => {
                           const r = e.getBoundingClientRect();
                           return r.width === 0 || r.height === 0;
                         })"""
            ))
            if ready:
                break
        except Exception:
            pass
        page.wait_for_timeout(1000)
    if not ready:
        raise SystemExit(f"Dashboard nicht rechtzeitig hydratisiert: {BASE}{SITE_PATH}")
    # Datenlisten/Charts nachladen lassen (die API-Antworten kommen ~1–2 s nach Hydration)
    page.wait_for_timeout(4000)
    page.evaluate("() => { window.scrollTo(0, 0); }")
    page.wait_for_timeout(500)
    page.screenshot(path=out, full_page=False)
    ctx.close()


def main() -> int:
    if not EMAIL or not PASS:
        raise SystemExit("RB_EMAIL und RB_PASS müssen gesetzt sein")
    os.makedirs(OUT_DIR, exist_ok=True)
    desktop = os.path.join(OUT_DIR, "preview.png")
    mobile = os.path.join(OUT_DIR, "preview-mobile.png")
    with sync_playwright() as pw:
        browser = pw.chromium.launch(args=ARGS)
        state = login(browser)
        capture(browser, state, 1440, 900, False, desktop)
        capture(browser, state, 390, 844, True, mobile)
        browser.close()
    optimize(desktop)
    optimize(mobile)
    print("Vorschaubilder erstellt:", desktop, mobile)
    return 0


if __name__ == "__main__":
    sys.exit(main())
