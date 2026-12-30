#!/usr/bin/env python3
"""UI-, Mobile-/Desktop- und PWA-Bestandscheck für Rybbit (Playwright/Chromium).

Prüft eine laufende, eingeloggte Instanz:
  - Login-Seite (ausgeloggt), Home und Site-Dashboard
  - Mobile 320/360/375/390/414/430 px + Tablet 768 + Desktop 1024/1280/1440/1920:
    kein horizontales Scrollen, keine Überläufer, Inputs/Touch-Ziele (Upstream-UI)
  - Browser-Konsole/Netzwerk: keine 404/JS-Fehler
  - PWA-Bestand: Manifest/Service Worker (Upstream liefert keine PWA-Bausteine)

Usage:
  BASE_URL=http://10.120.1.105:8779 RB_EMAIL=admin@rybbit.local RB_PASS=… \
    SITE_ID=1 python3 harness/ui_check.py
"""
from __future__ import annotations

import json
import os
import sys
import urllib.error
import urllib.request

from playwright.sync_api import sync_playwright

BASE = os.environ.get("BASE_URL", "http://127.0.0.1:8779").rstrip("/")
EMAIL = os.environ.get("RB_EMAIL", "")
PASS = os.environ.get("RB_PASS", "")
SITE_ID = os.environ.get("SITE_ID", "1")
SHOTS = os.environ.get("SHOTS_DIR", "")
MOBILE_WIDTHS = [320, 360, 375, 390, 414, 430]
DESKTOP_WIDTHS = [768, 1024, 1280, 1440, 1920]
HEIGHT = 900
CHROME_ARGS = ["--use-gl=swiftshader", "--enable-webgl", "--ignore-gpu-blocklist"]

PASSED = 0
ISSUES: list[str] = []
UPSTREAM: list[str] = []
VERBOSE = bool(os.environ.get("UI_VERBOSE"))


def ok(msg: str) -> None:
    global PASSED
    PASSED += 1
    if VERBOSE:
        print(f"  ✔ {msg}")


def issue(msg: str) -> None:
    ISSUES.append(msg)
    print(f"  ✘ {msg}")


def upstream(msg: str) -> None:
    if msg not in UPSTREAM:
        UPSTREAM.append(msg)
    if VERBOSE:
        print(f"  ℹ Upstream: {msg}")


def http_status(url: str) -> tuple[int, str]:
    try:
        req = urllib.request.Request(url)
        with urllib.request.urlopen(req, timeout=15) as resp:
            return resp.status, resp.headers.get("Content-Type", "")
    except urllib.error.HTTPError as e:
        return e.code, ""
    except Exception:
        return 0, ""


def browser_login(browser):
    ctx = browser.new_context(viewport={"width": 1280, "height": 900}, locale="en-US")
    page = ctx.new_page()
    page.goto(BASE + "/login", wait_until="domcontentloaded", timeout=30000)
    page.wait_for_timeout(2500)
    page.fill("#email", EMAIL)
    page.fill("#password", PASS)
    page.click("button[type=submit]")
    for _ in range(45):
        page.wait_for_timeout(1000)
        if "/login" not in page.url:
            break
    if "/login" in page.url:
        raise SystemExit("Login im Browser fehlgeschlagen (URL blieb /login)")
    page.wait_for_timeout(1500)
    state = ctx.storage_state()
    ctx.close()
    return state


AUDIT_JS = r"""
() => {
  const de = document.documentElement, body = document.body;
  const winW = window.innerWidth;
  const overflow = Math.max(de.scrollWidth, body.scrollWidth) - winW;
  const sx0 = window.scrollX;
  window.scrollTo(200, 0);
  const scrolledX = window.scrollX;
  window.scrollTo(sx0, window.scrollY);
  const visible = el => {
    const r = el.getBoundingClientRect();
    if (r.width <= 0 || r.height <= 0) return false;
    const s = getComputedStyle(el);
    return s.display !== 'none' && s.visibility !== 'hidden' && s.opacity !== '0';
  };
  const clippedByAncestor = el => {
    for (let p = el.parentElement; p && p !== body && p !== de; p = p.parentElement) {
      const s = getComputedStyle(p);
      if (['auto', 'scroll', 'hidden', 'clip'].includes(s.overflowX)) return true;
      if (s.clipPath && s.clipPath !== 'none') return true;
    }
    return false;
  };
  const overflowers = [];
  for (const el of document.querySelectorAll('body *')) {
    if (!visible(el)) continue;
    const r = el.getBoundingClientRect();
    if ((r.right > winW + 1 || r.left < -1) && !clippedByAncestor(el)) {
      overflowers.push(el.tagName.toLowerCase() + '.' + String(el.className || '').slice(0, 40) + ' right=' + Math.round(r.right));
    }
  }
  const inputs = [...document.querySelectorAll('input, select, textarea')].filter(visible).map(el => ({
    name: el.name || el.id || el.type || '',
    fs: parseFloat(getComputedStyle(el).fontSize) || 0,
    h: Math.round(el.getBoundingClientRect().height),
  }));
  const targets = [...document.querySelectorAll('button, a[href], input, select, textarea')]
    .filter(visible)
    .map(el => ({ tag: el.tagName.toLowerCase(), name: el.name || el.id || (el.innerText || '').trim().slice(0, 20), h: Math.round(el.getBoundingClientRect().height) }));
  const smallTargets = targets.filter(t => t.h < 40);
  return {
    overflow, scrolledX,
    overflowX: getComputedStyle(de).overflowX,
    overflowers: overflowers.slice(0, 10),
    inputs, smallTargets: smallTargets.slice(0, 12), smallCount: smallTargets.length,
    bodyText: body.innerText.slice(0, 300),
  };
}
"""


def make_ctx(browser, width: int, mobile: bool, state):
    kwargs = dict(viewport={"width": width, "height": HEIGHT}, locale="en-US")
    if mobile:
        kwargs.update(is_mobile=True, has_touch=True, device_scale_factor=3)
    if state:
        kwargs["storage_state"] = state
    return browser.new_context(**kwargs)


def shot(page, name: str) -> None:
    if not SHOTS:
        return
    os.makedirs(SHOTS, exist_ok=True)
    page.screenshot(path=os.path.join(SHOTS, name), full_page=False)


def wait_dashboard(page) -> None:
    """Wartet auf die hydratisierte UI inkl. geladener Metrik-Karten.

    Die serverseitig gerenderte Seite enthält bereits die Sidebar-Texte
    ("Sessions"), aber noch Platzhalter ("—") und keine Chart-/Tab-Interaktion.
    Deshalb auf echte Client-Bausteine warten: NumberFlow (Metrikkarten) und
    die Rolle=tab-Leiste (Referrers/Channels)."""
    page.wait_for_timeout(800)
    hydrated = False
    for _ in range(45):
        try:
            hydrated = bool(page.evaluate(
                """() => document.querySelectorAll('number-flow-react').length >= 6 &&
                         [...document.querySelectorAll('[role=tab]')].some(e => e.textContent.trim() === 'Channels')"""
            ))
            if hydrated:
                break
        except Exception:
            pass
        page.wait_for_timeout(1000)
    if not hydrated:
        issue("Dashboard-Hydration nach 45 s nicht abgeschlossen (Metrikkarten/Tabs fehlen)")
    page.wait_for_timeout(1500)


def check_layout(page, label: str, mobile: bool) -> None:
    a = page.evaluate(AUDIT_JS)
    if a["overflow"] > 1:
        issue(f"{label}: horizontaler Overflow {a['overflow']}px – {a['overflowers'][:3]}")
    else:
        ok(f"{label}: kein horizontaler Overflow")
    if a["scrolledX"] != 0:
        issue(f"{label}: Seite lässt sich horizontal schieben (scrollX={a['scrolledX']})")
    else:
        ok(f"{label}: scrollX bleibt 0")
    if a["overflowers"]:
        issue(f"{label}: Überläufer – {a['overflowers'][:3]}")
    else:
        ok(f"{label}: keine Überläufer")
    if mobile:
        bad_fs = [i for i in a["inputs"] if i["fs"] < 16]
        for i in bad_fs:
            upstream(f"{label}: Input '{i['name']}' hat {i['fs']:.0f}px (<16px, iOS-Auto-Zoom)")
        if a["inputs"] and not bad_fs:
            ok(f"{label}: alle Inputs ≥16px")
        for t in a["smallTargets"][:6]:
            upstream(f"{label}: Touch-Ziel '{t['name'] or t['tag']}' {t['h']}px hoch (<40px)")
        if a["smallCount"] == 0:
            ok(f"{label}: alle Touch-Ziele ≥40px")
    print(f"    {label}: Text={a['bodyText'][:90]!r}")


def check_pwa(page) -> None:
    href = page.evaluate("() => { const l = document.querySelector('link[rel=\"manifest\"]'); return l ? l.getAttribute('href') : null; }")
    if not href:
        upstream("PWA: Upstream liefert kein <link rel=manifest> – keine PWA-Bausteine vorhanden")
        for p in ("/manifest.webmanifest", "/manifest.json", "/sw.js"):
            st, _ = http_status(BASE + p)
            print(f"    PWA-Check {p} → HTTP {st}")
        return
    ok(f"PWA: Manifest-Link vorhanden ({href})")
    man_url = href if href.startswith("http") else BASE + ("" if href.startswith("/") else "/") + href
    st, ct = http_status(man_url)
    if st != 200:
        issue(f"PWA: Manifest {man_url} → HTTP {st}")
        return
    ok(f"PWA: Manifest HTTP 200 ({ct})")


def main() -> int:
    if not EMAIL or not PASS:
        raise SystemExit("RB_EMAIL und RB_PASS müssen gesetzt sein")
    console_errors: list[str] = []
    with sync_playwright() as pw:
        browser = pw.chromium.launch(args=CHROME_ARGS)
        state = browser_login(browser)
        print(f"Login OK ({EMAIL}) – prüfe {BASE} / Site {SITE_ID}")

        print("\n── Desktop/Tablet (eingeloggt, Dashboard)")
        for w in DESKTOP_WIDTHS:
            ctx = make_ctx(browser, w, False, state)
            page = ctx.new_page()
            page.on("console", lambda m: console_errors.append(m.text[:140]) if m.type == "error" else None)
            page.on("pageerror", lambda e: console_errors.append("pageerror: " + str(e)[:140]))
            page.on("response", lambda r: console_errors.append(f"HTTP {r.status} {r.url[:100]}") if r.status >= 400 else None)
            page.goto(BASE + f"/{SITE_ID}/main", wait_until="domcontentloaded", timeout=30000)
            wait_dashboard(page)
            check_layout(page, f"Desktop {w}px", False)
            if w == 1440:
                shot(page, "dash-1440.png")
                check_pwa(page)
            if w == 768:
                shot(page, "dash-768.png")
            ctx.close()

        print("\n── Home (eingeloggt)")
        for w, mob in ((1440, False), (390, True)):
            ctx = make_ctx(browser, w, mob, state)
            page = ctx.new_page()
            page.goto(BASE + "/", wait_until="domcontentloaded", timeout=30000)
            page.wait_for_timeout(3000)
            check_layout(page, f"Home {w}px", mob)
            if w == 390:
                shot(page, "home-390.png")
            ctx.close()

        print("\n── Mobile (eingeloggt, Dashboard)")
        for w in MOBILE_WIDTHS:
            ctx = make_ctx(browser, w, True, state)
            page = ctx.new_page()
            page.goto(BASE + f"/{SITE_ID}/main", wait_until="domcontentloaded", timeout=30000)
            wait_dashboard(page)
            check_layout(page, f"Mobile {w}px", True)
            if w == 390:
                shot(page, "dash-390.png")
            ctx.close()

        print("\n── Login-Seite (ausgeloggt)")
        for w, mob in ((1440, False), (390, True), (320, True)):
            ctx = make_ctx(browser, w, mob, None)
            page = ctx.new_page()
            page.goto(BASE + "/login", wait_until="domcontentloaded", timeout=30000)
            page.wait_for_timeout(2000)
            check_layout(page, f"Login {w}px", mob)
            if w == 1440:
                shot(page, "login-1440.png")
            if w == 390:
                shot(page, "login-390.png")
            ctx.close()

        browser.close()

    if console_errors:
        real_errors = []
        for e in sorted(set(console_errors)):
            if any(pat in e for pat in ("app.rybbit.io", "demo.rybbit.com")):
                upstream("CSP blockiert Upstream-Cloud-Aufruf (app.rybbit.io/demo.rybbit.com) – gewünscht im LAN-Modus")
            elif "js.stripe.com" in e or "Failed to load Stripe.js" in e or "Please call Stripe()" in e:
                upstream("Stripe.js wird durch die CSP blockiert (Billing im Selfhost nicht benötigt)")
            elif "/api/favicon" in e and ("404" in e or "HTTP 404" in e):
                upstream("Favicon-404 für Demo-Domain (Upstream-Anfrage /api/favicon?domain=demo.example)")
            elif "Expected moveto path command" in e:
                upstream("Upstream-Chart zeichnet bei leerer Zeitreihe einen SVG-Pfad 'null' (Konsolenfehler, UI bleibt nutzbar)")
            elif e.startswith("Failed to load resource") and "404" in e:
                upstream("Generischer 404-Hinweis der Konsole (zugehörige Anfrage siehe Netzwerk-/Favicon-Hinweis)")
            else:
                real_errors.append(e)
        if real_errors:
            issue(f"Browser-Konsole/Netzwerk: {len(real_errors)} Fehler – {real_errors[:8]}")
        else:
            ok(f"Browser-Konsole/Netzwerk: nur erwartete Upstream-/CSP-Meldungen ({len(set(console_errors))} eindeutige)")
    else:
        ok("Browser-Konsole/Netzwerk: keine Fehler/404")

    print("\n════════════════════════════════════════════════════════════")
    print(f"UI-CHECK: {PASSED} grün, {len(ISSUES)} Probleme, {len(UPSTREAM)} Upstream-Hinweise")
    if UPSTREAM:
        print("Upstream-Hinweise (nicht durch Installer änderbar):")
        for u in UPSTREAM:
            print(f"  ℹ {u}")
    if ISSUES:
        print("Probleme:")
        for i in ISSUES:
            print(f"  ✘ {i}")
        return 1
    print("ERGEBNIS: UI-CHECK GRÜN")
    return 0


if __name__ == "__main__":
    sys.exit(main())
