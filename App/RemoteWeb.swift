import Foundation

/// Remote Chat's web page: one HTML page, its style and its script, served by `RemoteAccess`. No outside
/// libraries or fonts, so the page works with no internet and loads nothing from anywhere but this Mac.
enum RemoteWeb {
    /// Scripts only from this Mac; pictures from anywhere (web search results show them).
    static let policy = "Content-Security-Policy: default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob: https:; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"

    static var manifest: Data {
        let object: [String: Any] = [
            "name": "Nearloop", "short_name": "Nearloop", "start_url": "/", "scope": "/", "display": "standalone",
            "background_color": "#ffffff", "theme_color": "#ffffff",
            "icons": [["src": "/icon.png", "sizes": "180x180", "type": "image/png"], ["src": "/icon-512.png", "sizes": "512x512", "type": "image/png"]],
        ]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])) ?? Data()
    }

    static let html = #"""
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="default">
<meta name="apple-mobile-web-app-title" content="Nearloop">
<meta name="theme-color" content="#ffffff" media="(prefers-color-scheme: light)">
<meta name="theme-color" content="#1c1c1e" media="(prefers-color-scheme: dark)">
<meta name="referrer" content="no-referrer">
<link rel="manifest" href="/manifest.webmanifest">
<link rel="apple-touch-icon" href="/icon.png">
<link rel="stylesheet" href="/app.css">
<title>Nearloop</title>
</head>
<body>
<div id="pair" class="pair" hidden>
  <img src="/icon.png" alt="" class="pair-icon">
  <h1>Connect to Your Mac</h1>
  <p>On your Mac, open Nearloop, go to <b>Remote Chat</b> and click <b>Pair a Device</b>. Enter the code it shows.</p>
  <form id="pair-form">
    <input id="pair-code" inputmode="numeric" autocomplete="one-time-code" pattern="[0-9]*" maxlength="6" placeholder="000000" aria-label="Pairing code">
    <button type="submit" class="primary">Pair</button>
  </form>
  <p id="pair-error" class="error" hidden></p>
</div>

<div id="app" class="app" hidden>
  <aside id="drawer" class="drawer">
    <div class="drawer-head">
      <span class="drawer-title">Chats</span>
      <button class="icon" id="new-chat-2" aria-label="New Chat" data-icon="compose"></button>
    </div>
    <nav id="chat-list" class="chat-list"></nav>
  </aside>
  <div id="scrim" class="scrim"></div>
  <main class="main">
    <header class="top">
      <button class="icon" id="menu" aria-label="Chats" data-icon="menu"></button>
      <button class="model-button" id="model-button">
        <span id="chat-title" class="chat-title">Nearloop</span>
        <span class="model-line"><span id="lock" class="lock" hidden></span><i id="model-dot" class="dot"></i><span id="model-name">—</span></span>
      </button>
      <button class="icon" id="new-chat" aria-label="New Chat" data-icon="compose"></button>
    </header>
    <div id="banner" class="banner" hidden></div>
    <div id="scroller" class="scroller">
      <div id="thread" class="thread"></div>
    </div>
    <footer class="composer-wrap">
      <div class="composer">
        <div id="attachments" class="attachments" hidden></div>
        <textarea id="input" rows="1" placeholder="Message" enterkeyhint="enter"></textarea>
        <div class="tools">
          <label class="icon attach" aria-label="Attach" data-icon="plus">
            <input id="file" type="file" multiple accept="image/*,application/pdf,.pdf,.doc,.docx,.odt,.rtf,.txt,.md,.markdown,.csv,.json,.xml,.yaml,.yml,.html,.htm,.log,.py,.js,.ts,.swift,.java,.c,.cpp,.h,.go,.rs,.rb,.sh,.sql">
          </label>
          <button id="search" class="chip" aria-pressed="false"><span data-icon="globe"></span>Search</button>
          <label class="chip select"><span data-icon="bulb"></span><select id="thinking" aria-label="Thinking"></select></label>
          <span class="spacer"></span>
          <button id="send" class="send" aria-label="Send" data-icon="up" disabled></button>
          <button id="stop" class="send stop" aria-label="Stop" data-icon="stop" hidden></button>
        </div>
      </div>
    </footer>
  </main>
  <dialog id="sheet" class="sheet">
    <div class="sheet-head"><span>Mac and Model</span><button class="text" id="sheet-close">Done</button></div>
    <section id="link" class="link-box" hidden><div id="link-title" class="link-title"></div><p id="link-detail" class="mac-status"></p></section>
    <section id="mac" class="mac" hidden>
      <div id="mac-name" class="mac-title">This Mac</div>
      <p id="mac-status" class="mac-status"></p>
      <div id="notices"></div>
      <div id="awake-row" class="awake-row" hidden><span class="awake-label">Keep awake</span><div id="awake" class="seg"></div></div>
    </section>
    <p id="sheet-status" class="sheet-status"></p>
    <button class="text" id="unload" hidden>Unload Model</button>
    <div id="models" class="models"></div>
    <p class="sheet-note">Chats, images and files stay on your Mac. Web searches go out from the Mac.</p>
    <button class="danger text" id="unpair">Forget This Device</button>
  </dialog>
</div>
<script src="/app.js"></script>
</body>
</html>
"""#

    static let style = #"""
:root {
  --accent: #4a8cc2; --bg: #ffffff; --bg2: #f4f4f6; --bg3: #e9e9ee; --text: #1d1d1f; --text2: #6e6e73; --text3: #a1a1a6;
  --line: rgba(0,0,0,.09); --bubble: rgba(74,140,194,.16); --danger: #d93a32; --code: #f6f6f8; --warn: #b25f00; --warn-bg: rgba(255,159,10,.16);
  --safe-b: env(safe-area-inset-bottom); --safe-t: env(safe-area-inset-top);
  color-scheme: light dark;
}
@media (prefers-color-scheme: dark) {
  :root { --bg: #1c1c1e; --bg2: #2a2a2d; --bg3: #3a3a3d; --text: #f2f2f7; --text2: #a1a1a6; --text3: #6e6e73;
    --line: rgba(255,255,255,.1); --bubble: rgba(74,140,194,.3); --code: #232326; --warn: #ffb340; --warn-bg: rgba(255,159,10,.2); }
}
* { box-sizing: border-box; -webkit-tap-highlight-color: transparent; }
html, body { margin: 0; height: 100%; background: var(--bg); color: var(--text); }
body { font: 17px/1.5 -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", sans-serif; -webkit-text-size-adjust: 100%; overflow: hidden; }
button, input, select, textarea { font: inherit; color: inherit; }
button { cursor: pointer; }
[hidden] { display: none !important; }
svg { width: 22px; height: 22px; display: block; }

.pair { height: 100%; display: flex; flex-direction: column; align-items: center; justify-content: center; padding: 32px; text-align: center; }
.pair-icon { width: 84px; height: 84px; border-radius: 20px; }
.pair h1 { font-size: 26px; margin: 18px 0 6px; }
.pair p { color: var(--text2); max-width: 360px; margin: 6px 0 22px; }
.pair form { display: flex; gap: 10px; }
.pair input { width: 170px; font-size: 28px; letter-spacing: 6px; text-align: center; padding: 10px; border-radius: 12px; border: 1px solid var(--line); background: var(--bg2); }
.primary { background: var(--accent); color: #fff; border: 0; border-radius: 12px; padding: 0 22px; font-weight: 600; }
.error { color: var(--danger); }

.app { display: flex; height: 100%; }
.main { flex: 1; display: flex; flex-direction: column; min-width: 0; height: 100%; }
.top { display: flex; align-items: center; gap: 6px; padding: calc(var(--safe-t) + 6px) 8px 6px; border-bottom: 1px solid var(--line); background: var(--bg); }
.icon { background: none; border: 0; padding: 8px; border-radius: 10px; color: var(--text); display: inline-flex; align-items: center; justify-content: center; }
.icon:active { background: var(--bg2); }
.model-button { flex: 1; min-width: 0; background: none; border: 0; display: flex; flex-direction: column; align-items: center; padding: 2px 4px; }
.chat-title { font-weight: 600; font-size: 16px; max-width: 100%; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.model-line { font-size: 12.5px; color: var(--text2); display: flex; align-items: center; gap: 5px; max-width: 100%; }
.model-line span { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.dot { width: 7px; height: 7px; border-radius: 50%; background: var(--text3); flex: none; }
.lock { display: inline-flex; width: 12px; height: 12px; color: var(--text2); flex: none; }
.lock.open { color: var(--warn); }
.lock svg, .link-title svg { width: 100%; height: 100%; }
.link-box { margin: 0 16px 10px; padding: 10px 12px; background: var(--bg2); border-radius: 12px; }
.link-box.open { background: var(--warn-bg); }
.link-title { font-weight: 600; font-size: 15px; display: flex; align-items: center; gap: 6px; }
.link-title svg { width: 15px; height: 15px; flex: none; }
.dot.ready { background: #34c759; } .dot.starting { background: #ff9f0a; animation: pulse 1s infinite; }
@keyframes pulse { 50% { opacity: .3; } }
.banner { padding: 8px 16px; font-size: 14px; background: var(--bg2); color: var(--text2); text-align: center; }
.banner.warn { background: var(--warn-bg); color: var(--text); cursor: pointer; }
.mac { margin: 0 16px 10px; padding: 10px 12px; background: var(--bg2); border-radius: 12px; }
.mac-title { font-weight: 600; font-size: 15px; }
.mac-status { margin: 4px 0 0; font-size: 13.5px; color: var(--text2); }
.notice { margin: 8px 0 0; font-size: 13.5px; color: var(--text2); }
.notice.warn { color: var(--warn); }
.awake-row { display: flex; align-items: center; gap: 8px; margin-top: 10px; flex-wrap: wrap; }
.awake-label { font-size: 13.5px; color: var(--text2); }
.seg { display: inline-flex; border: 1px solid var(--line); border-radius: 999px; overflow: hidden; }
.seg button { border: 0; background: none; padding: 5px 11px; font-size: 13.5px; color: var(--text); }
.seg button.on { background: var(--accent); color: #fff; }
#unload { margin: 0 10px 6px; }

.drawer { width: 290px; flex: none; background: var(--bg2); border-right: 1px solid var(--line); display: flex; flex-direction: column; height: 100%; }
.drawer-head { display: flex; align-items: center; justify-content: space-between; padding: calc(var(--safe-t) + 10px) 10px 8px 18px; }
.drawer-title { font-weight: 700; font-size: 20px; }
.chat-list { overflow-y: auto; flex: 1; padding: 0 8px calc(var(--safe-b) + 12px); -webkit-overflow-scrolling: touch; }
.chat-row { display: flex; align-items: center; border-radius: 10px; }
.chat-row.active { background: var(--bg3); }
.chat-row a { flex: 1; min-width: 0; padding: 10px 10px; color: var(--text); text-decoration: none; font-size: 15.5px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.chat-row .more { opacity: .55; padding: 6px; }
.chat-row .origin { display: flex; padding-left: 10px; color: var(--text); opacity: .45; }
.chat-row .origin svg { width: 16px; height: 16px; }
.chat-row .origin + a { padding-left: 8px; }
.chat-group { font-size: 12.5px; font-weight: 600; color: var(--text2); padding: 14px 10px 4px; }
.scrim { display: none; }
@media (max-width: 899px) {
  .drawer { position: fixed; left: 0; top: 0; bottom: 0; z-index: 20; transform: translateX(-100%); transition: transform .25s ease; box-shadow: 0 0 30px rgba(0,0,0,.2); }
  .app.open .drawer { transform: none; }
  .app.open .scrim { display: block; position: fixed; inset: 0; background: rgba(0,0,0,.3); z-index: 10; }
}
@media (min-width: 900px) { #menu { visibility: hidden; } }

.scroller { flex: 1; overflow-y: auto; -webkit-overflow-scrolling: touch; overscroll-behavior: contain; }
.thread { max-width: 760px; margin: 0 auto; padding: 16px 16px 24px; }
.empty { text-align: center; margin-top: 22vh; color: var(--text2); }
.empty h2 { color: var(--text); font-size: 24px; margin: 0 0 6px; }
.msg { margin: 14px 0; }
.msg.user { display: flex; flex-direction: column; align-items: flex-end; gap: 6px; }
.bubble { background: var(--bubble); padding: 9px 14px; border-radius: 18px; max-width: 85%; white-space: pre-wrap; overflow-wrap: anywhere; }
.imgs { display: flex; gap: 6px; flex-wrap: wrap; justify-content: flex-end; }
.imgs img { width: 120px; height: 96px; object-fit: cover; border-radius: 12px; display: block; }
.files { display: flex; flex-direction: column; gap: 6px; align-items: flex-end; }
.file { display: flex; align-items: center; gap: 10px; padding: 8px 12px; background: var(--bg2); border-radius: 12px; color: var(--text); text-decoration: none; max-width: 280px; position: relative; }
.file .name { font-size: 14.5px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.file .kind { font-size: 12px; color: var(--text2); }
.file > div { min-width: 0; }
.file svg { color: var(--text2); flex: none; }

.md { overflow-wrap: anywhere; }
.md > :first-child { margin-top: 0; } .md > :last-child { margin-bottom: 0; }
.md p { margin: 0 0 12px; }
.md h1, .md h2, .md h3, .md h4 { line-height: 1.3; margin: 20px 0 8px; }
.md h1 { font-size: 22px; } .md h2 { font-size: 20px; } .md h3 { font-size: 18px; } .md h4, .md h5, .md h6 { font-size: 17px; }
.md ul, .md ol { padding-left: 24px; margin: 0 0 12px; }
.md li { margin: 3px 0; }
.md li > p, .md li > .code, .md li > .table { margin: 8px 0; }
.md a { color: var(--accent); text-decoration: none; }
.md code { font: 14.5px ui-monospace, "SF Mono", Menlo, monospace; background: var(--code); padding: 1px 5px; border-radius: 5px; }
.md blockquote { margin: 0 0 12px; padding-left: 12px; border-left: 3px solid var(--line); color: var(--text2); }
.md hr { border: 0; border-top: 1px solid var(--line); margin: 16px 0; }
.md-img { max-width: 100%; max-height: 300px; border-radius: 12px; display: inline-block; margin: 4px 4px 4px 0; vertical-align: top; }
.md a.img-link { display: inline-flex; align-items: center; gap: 6px; max-width: 100%; padding: 3px 10px; margin: 2px 4px 2px 0; border-radius: 999px; background: var(--bg2); color: var(--text2); font-size: 14px; vertical-align: middle; }
.img-link svg { width: 15px; height: 15px; flex: none; }
.img-link span { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.code { border: 1px solid var(--line); border-radius: 12px; margin: 0 0 12px; overflow: hidden; background: var(--code); }
.code-head { display: flex; justify-content: space-between; align-items: center; font-size: 12.5px; color: var(--text2); padding: 5px 10px; border-bottom: 1px solid var(--line); }
.code-head button { background: none; border: 0; color: var(--text2); font-size: 12.5px; }
.code pre { margin: 0; padding: 10px 12px; overflow-x: auto; }
.code pre code { background: none; padding: 0; font-size: 13.5px; line-height: 1.45; }
.table { overflow-x: auto; margin: 0 0 12px; }
.md table { border-collapse: collapse; font-size: 15px; }
.md th, .md td { border: 1px solid var(--line); padding: 6px 10px; text-align: left; vertical-align: top; }
.md th { background: var(--bg2); }

details summary { cursor: pointer; list-style: none; }
details summary::-webkit-details-marker { display: none; }
.step, .reasoning { margin: 0 0 8px; font-size: 14.5px; color: var(--text2); }
.step summary, .reasoning summary, .step-line { display: flex; gap: 6px; align-items: center; }
.step summary svg, .step-line svg, .reasoning summary svg { width: 16px; height: 16px; flex: none; }
.step .err { color: var(--danger); }
.step-body { padding: 6px 0 4px 22px; display: flex; flex-direction: column; gap: 4px; }
.step-body a { color: var(--accent); text-decoration: none; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.step-body .thumbs { display: flex; gap: 6px; overflow-x: auto; }
.step-body .thumbs img { height: 72px; border-radius: 8px; }
.reasoning-body { padding: 6px 0 2px 12px; border-left: 2px solid var(--line); margin: 4px 0 0 7px; font-size: 14.5px; }
.live-dot { width: 6px; height: 6px; border-radius: 50%; background: var(--accent); animation: pulse 1s infinite; display: inline-block; }
.typing { display: flex; gap: 4px; padding: 8px 0; }
.typing span { width: 7px; height: 7px; border-radius: 50%; background: var(--text3); animation: pulse 1.2s infinite; }
.typing span:nth-child(2) { animation-delay: .2s; } .typing span:nth-child(3) { animation-delay: .4s; }
.note { font-size: 13px; color: var(--text2); margin-top: 8px; }
.msg .error { font-size: 15px; margin-top: 6px; }
.sources { display: flex; flex-wrap: wrap; gap: 6px; margin-top: 10px; }
.sources a { font-size: 13px; color: var(--text2); background: var(--bg2); padding: 3px 10px; border-radius: 999px; text-decoration: none; max-width: 220px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.meta { display: flex; align-items: center; gap: 4px; margin-top: 6px; color: var(--text3); font-size: 13px; }
.meta button { background: none; border: 0; color: var(--text2); padding: 4px 6px; border-radius: 8px; display: inline-flex; align-items: center; gap: 4px; font-size: 13px; }
.meta button svg { width: 16px; height: 16px; }
.link { background: none; border: 0; color: var(--accent); padding: 6px 0; font-weight: 600; }

.composer-wrap { padding: 6px 12px calc(var(--safe-b) + 10px); background: var(--bg); }
.composer { max-width: 760px; margin: 0 auto; background: var(--bg2); border-radius: 22px; padding: 8px 8px 6px 14px; border: 1px solid var(--line); }
.composer textarea { width: 100%; border: 0; background: none; resize: none; outline: none; padding: 6px 2px; max-height: 40vh; font-size: 17px; line-height: 1.4; display: block; }
.tools { display: flex; align-items: center; gap: 6px; margin-left: -8px; }
.attach { position: relative; overflow: hidden; }
.attach input { position: absolute; inset: 0; opacity: 0; }
.chip { display: inline-flex; align-items: center; gap: 4px; border: 1px solid var(--line); background: none; border-radius: 999px; padding: 4px 10px; font-size: 14px; color: var(--text2); position: relative; }
.chip svg { width: 15px; height: 15px; }
.chip[aria-pressed="true"] { background: var(--accent); border-color: var(--accent); color: #fff; }
.chip.select select { border: 0; background: none; appearance: none; -webkit-appearance: none; font-size: 14px; color: var(--text2); padding: 0; outline: none; }
.spacer { flex: 1; }
.send { width: 34px; height: 34px; border-radius: 50%; border: 0; background: var(--accent); color: #fff; display: flex; align-items: center; justify-content: center; padding: 0; }
.send:disabled { background: var(--bg3); color: var(--text3); }
.send svg { width: 18px; height: 18px; }
.attachments { display: flex; gap: 8px; overflow-x: auto; padding: 4px 0 6px; }
.att { position: relative; flex: none; }
.att img { width: 56px; height: 56px; object-fit: cover; border-radius: 10px; display: block; }
.att .file { max-width: 200px; background: var(--bg); }
.att .x { position: absolute; top: -6px; right: -6px; width: 22px; height: 22px; border-radius: 50%; border: 0; background: rgba(0,0,0,.65); color: #fff; font-size: 13px; line-height: 22px; padding: 0; }
.att .spin { width: 16px; height: 16px; border: 2px solid var(--text3); border-top-color: transparent; border-radius: 50%; animation: spin .8s linear infinite; flex: none; }
@keyframes spin { to { transform: rotate(360deg); } }
.att.failed .file { color: var(--danger); }
.att-note { font-size: 13px; color: var(--text2); align-self: center; min-width: 180px; }

.sheet { border: 0; border-radius: 18px; padding: 0; width: min(440px, 94vw); max-height: 80vh; background: var(--bg); color: var(--text); box-shadow: 0 10px 40px rgba(0,0,0,.25); }
.sheet::backdrop { background: rgba(0,0,0,.35); }
.sheet-head { display: flex; justify-content: space-between; align-items: center; padding: 14px 16px 6px; font-weight: 700; font-size: 18px; }
.sheet-status { margin: 0 16px 8px; color: var(--text2); font-size: 14px; }
.text { background: none; border: 0; color: var(--accent); font-weight: 600; padding: 6px; }
.text.danger { color: var(--danger); margin: 4px 10px 14px; }
.models { padding: 0 8px; overflow-y: auto; max-height: 50vh; }
.model { width: 100%; display: flex; align-items: center; gap: 10px; text-align: left; background: none; border: 0; padding: 10px; border-radius: 10px; }
.model:active { background: var(--bg2); }
.model .name { flex: 1; min-width: 0; overflow-wrap: anywhere; line-height: 1.3; }
.model .size { color: var(--text2); font-size: 13px; }
.model .check { color: var(--accent); width: 20px; }
.sheet-note { color: var(--text2); font-size: 13px; margin: 10px 16px 4px; }
"""#

    static let script = #"""
'use strict';
const $ = (s, el = document) => el.querySelector(s);
const sleep = ms => new Promise(r => setTimeout(r, ms));
const ICONS = {
  menu: '<path d="M4 7h16M4 12h16M4 17h16"/>',
  compose: '<path d="M12 20h9"/><path d="M16.5 3.5a2.1 2.1 0 0 1 3 3L7 19l-4 1 1-4Z"/>',
  plus: '<path d="M12 5v14M5 12h14"/>',
  globe: '<circle cx="12" cy="12" r="9"/><path d="M3 12h18M12 3a14 14 0 0 1 0 18M12 3a14 14 0 0 0 0 18"/>',
  bulb: '<path d="M9 18h6M10 21h4M12 3a6 6 0 0 0-3.5 10.9c.6.4 1 1.1 1 1.8V16h5v-.3c0-.7.4-1.4 1-1.8A6 6 0 0 0 12 3Z"/>',
  up: '<path d="M12 19V5M5 12l7-7 7 7"/>',
  stop: '<rect x="7" y="7" width="10" height="10" rx="1.5" fill="currentColor"/>',
  search: '<circle cx="11" cy="11" r="7"/><path d="m20 20-4-4"/>',
  doc: '<path d="M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8Z"/><path d="M14 3v5h5M9 13h6M9 17h6"/>',
  photo: '<rect x="3" y="5" width="18" height="14" rx="2"/><circle cx="9" cy="10" r="2"/><path d="m21 16-5-5L5 19"/>',
  eye: '<path d="M2 12s3.5-7 10-7 10 7 10 7-3.5 7-10 7S2 12 2 12Z"/><circle cx="12" cy="12" r="3"/>',
  warn: '<path d="M12 3 2 21h20Z"/><path d="M12 10v5M12 18h.01"/>',
  copy: '<rect x="9" y="9" width="11" height="11" rx="2"/><path d="M5 15V5a2 2 0 0 1 2-2h10"/>',
  redo: '<path d="M21 12a9 9 0 1 1-3-6.7L21 8"/><path d="M21 3v5h-5"/>',
  chevron: '<path d="m9 6 6 6-6 6"/>',
  check: '<path d="m5 12 5 5 9-10"/>',
  lock: '<rect x="5" y="11" width="14" height="10" rx="2"/><path d="M8 11V7a4 4 0 0 1 8 0v4"/>',
  unlock: '<rect x="5" y="11" width="14" height="10" rx="2"/><path d="M8 11V7a4 4 0 0 1 7.5-2"/>',
  phone: '<rect x="7" y="2" width="10" height="20" rx="2"/><path d="M11 18h2"/>',
  tablet: '<rect x="4" y="2" width="16" height="20" rx="2"/><path d="M11 18h2"/>',
  laptop: '<rect x="4" y="5" width="16" height="11" rx="1.5"/><path d="M2 19h20"/>',
  desktop: '<rect x="3" y="4" width="18" height="12" rx="1.5"/><path d="M8 20h8M12 16v4"/>',
  more: '<circle cx="5" cy="12" r="1.3" fill="currentColor"/><circle cx="12" cy="12" r="1.3" fill="currentColor"/><circle cx="19" cy="12" r="1.3" fill="currentColor"/>',
};
const icon = n => `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">${ICONS[n] || ''}</svg>`;
document.querySelectorAll('[data-icon]').forEach(el => el.insertAdjacentHTML('afterbegin', icon(el.dataset.icon)));

const S = { state: null, chats: [], current: null, conv: null, liveFor: null, images: [], files: [], open: new Set(), nodes: new Map(), sending: false };
const desktop = matchMedia('(hover: hover) and (pointer: fine)').matches;

// ---------- Requests ----------
class Unpaired extends Error {}
async function api(path, options = {}) {
  const response = await fetch(path, { credentials: 'same-origin', ...options, headers: { 'X-Nearloop': '1', ...(options.headers || {}) } });
  let data = null;
  try { data = await response.json(); } catch (_) {}
  if (response.status === 401) { showPair(); throw new Unpaired(); }
  if (!response.ok) throw new Error((data && data.error) || `The Mac answered ${response.status}.`);
  return data;
}
const post = (path, body) => api(path, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body || {}) });

// ---------- Text ----------
function esc(s) { return String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;').replace(/'/g, '&#39;'); }
function unesc(s) { return s.replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&quot;/g, '"').replace(/&#39;/g, "'").replace(/&amp;/g, '&'); }
/** An escaped URL made safe for an attribute: web addresses and this Mac's own only. */
function safeURL(escaped) { const raw = unesc(escaped); return /^(https?:\/\/|\/api\/)/i.test(raw) ? esc(raw) : null; }

/** Whether a picture in a reply loads by itself: one of this Mac's own, or one this chat's image search found. Any
 *  other address is the model's own, and loading it would send whatever the model put in it to that site. */
function found(url) { return url.startsWith('/api/') || !!(S.conv && (S.conv.pictures || []).includes(url)); }

function inline(text) {
  const kept = [];
  const keep = html => { kept.push(html); return `\u0000${kept.length - 1}\u0000`; };
  let t = text.replace(/`([^`\n]+)`/g, (_, c) => keep(`<code>${c}</code>`));
  t = t.replace(/!\[([^\]]*)\]\(([^)\s]+)(?:\s+&quot;[^)]*&quot;)?\)/g, (m, alt, u) => {
    const s = safeURL(u);
    if (!s) return m;
    if (found(unesc(u))) return keep(`<a href="${s}" target="_blank" rel="noopener noreferrer"><img class="md-img" src="${s}" alt="${alt}" loading="lazy"></a>`);
    // Not found by a search: a link, which loads nothing until it's tapped.
    return keep(`<a class="img-link" href="${s}" target="_blank" rel="noopener noreferrer" title="${s}">${icon('photo')}<span>${alt || esc(host(unesc(u)))}</span></a>`);
  });
  t = t.replace(/\[([^\]]+)\]\(([^)\s]+)(?:\s+&quot;[^)]*&quot;)?\)/g, (m, label, u) => { const s = safeURL(u); return s ? keep(`<a href="${s}" target="_blank" rel="noopener noreferrer">${label}</a>`) : m; });
  t = t.replace(/(^|[\s(])(https?:\/\/[^\s<)\]]+)/g, (m, before, u) => { const s = safeURL(u); return s ? before + keep(`<a href="${s}" target="_blank" rel="noopener noreferrer">${u}</a>`) : m; });
  t = t.replace(/\*\*([^*\n]+)\*\*/g, '<strong>$1</strong>').replace(/__([^_\n]+)__/g, '<strong>$1</strong>');
  t = t.replace(/(^|[^*\w])\*([^*\s][^*\n]*?)\*(?!\w)/g, '$1<em>$2</em>').replace(/(^|[^\w])_([^_\s][^_\n]*?)_(?!\w)/g, '$1<em>$2</em>');
  t = t.replace(/~~([^~\n]+)~~/g, '<del>$1</del>');
  return t.replace(/\u0000(\d+)\u0000/g, (_, i) => kept[+i]);
}

const LIST = /^(\s*)([-*+]|\d+[.)])\s+(.*)$/;
const FENCE = /^(\s*)(```|~~~)\s*([\w+#.-]*)/;
const TABLE_RULE = /^\s*\|?\s*:?-{2,}:?\s*(\|\s*:?-{2,}:?\s*)*\|?\s*$/;
const outdent = (line, spaces) => line.slice(Math.min(spaces, line.length - line.trimStart().length));
function md(source) { return blocks(esc(source || '').split('\n')); }
function blocks(lines) {
  const out = [];
  let i = 0;
  while (i < lines.length) {
    const line = lines[i];
    const fence = line.match(FENCE);
    if (fence) {
      const code = []; i++;
      while (i < lines.length && !lines[i].trim().startsWith(fence[2])) code.push(outdent(lines[i++], fence[1].length));
      i++;
      out.push(`<div class="code"><div class="code-head"><span>${fence[3] || 'code'}</span><button data-copy>Copy</button></div><pre><code>${code.join('\n')}</code></pre></div>`);
      continue;
    }
    if (!line.trim()) { i++; continue; }
    const heading = line.match(/^\s*(#{1,6})\s+(.*?)\s*#*\s*$/);
    if (heading) { const n = heading[1].length; out.push(`<h${n}>${inline(heading[2])}</h${n}>`); i++; continue; }
    if (/^\s*([-*_])(\s*\1){2,}\s*$/.test(line)) { out.push('<hr>'); i++; continue; }
    if (/^\s*&gt;/.test(line)) {
      const quote = [];
      while (i < lines.length && /^\s*&gt;/.test(lines[i])) quote.push(lines[i++].replace(/^\s*&gt;\s?/, ''));
      out.push(`<blockquote>${blocks(quote)}</blockquote>`);
      continue;
    }
    if (line.includes('|') && i + 1 < lines.length && TABLE_RULE.test(lines[i + 1])) {
      const cells = l => l.trim().replace(/^\|/, '').replace(/\|$/, '').split('|').map(c => inline(c.trim()));
      const head = cells(line); i += 2;
      const rows = [];
      while (i < lines.length && lines[i].includes('|') && lines[i].trim()) rows.push(cells(lines[i++]));
      out.push(`<div class="table"><table><thead><tr>${head.map(c => `<th>${c}</th>`).join('')}</tr></thead><tbody>${rows.map(r => `<tr>${r.map(c => `<td>${c}</td>`).join('')}</tr>`).join('')}</tbody></table></div>`);
      continue;
    }
    if (LIST.test(line)) {
      const items = [];
      while (i < lines.length) {
        const m = lines[i].match(LIST);
        if (m) { items.push({ indent: m[1].length, ordered: /\d/.test(m[2]), number: parseInt(m[2], 10), text: m[3], more: [] }); i++; continue; }
        const item = items[items.length - 1];
        if (!lines[i].trim()) {
          // What follows an empty line is still the list's when it's another item, or indented under this one.
          let next = i + 1;
          while (next < lines.length && !lines[next].trim()) next++;
          if (next === lines.length || !(LIST.test(lines[next]) || /^\s{2,}\S/.test(lines[next]))) break;
          item.more.push('');
          i = next;
          continue;
        }
        if (!/^\s+\S/.test(lines[i])) break;
        const inner = lines[i].match(FENCE);
        if (inner) {
          // A code block in the step: whole, whatever its lines look like.
          item.more.push(lines[i++]);
          while (i < lines.length && !lines[i].trim().startsWith(inner[2])) item.more.push(lines[i++]);
          if (i < lines.length) item.more.push(lines[i++]);
          continue;
        }
        if (item.more.length || /^\s*(#{1,6}\s|&gt;)/.test(lines[i]) || TABLE_RULE.test(lines[i + 1] || '')) item.more.push(lines[i++]);
        else item.text += ' ' + lines[i++].trim();
      }
      let html = '';
      const stack = [];
      for (const item of items) {
        while (stack.length && item.indent < stack[stack.length - 1].indent) html += `</li></${stack.pop().tag}>`;
        let top = stack[stack.length - 1];
        const tag = item.ordered ? 'ol' : 'ul';
        // Bullets after numbers (or numbers after bullets) at the same depth are another list.
        if (top && item.indent === top.indent && tag !== top.tag) { html += `</li></${stack.pop().tag}>`; top = null; }
        // A list a code block or a paragraph cut in two goes on counting: it starts at its own first number.
        if (!top || item.indent > top.indent) { html += tag === 'ol' && item.number !== 1 ? `<ol start="${item.number}">` : `<${tag}>`; stack.push({ indent: item.indent, tag }); }
        else html += '</li>';
        html += `<li>${inline(item.text)}${blocks(item.more)}`;
      }
      while (stack.length) html += `</li></${stack.pop().tag}>`;
      out.push(html);
      continue;
    }
    const paragraph = [];
    while (i < lines.length && lines[i].trim() && !LIST.test(lines[i]) && !/^\s*(#{1,6}\s|```|~~~|&gt;)/.test(lines[i])
           && !(lines[i].includes('|') && i + 1 < lines.length && TABLE_RULE.test(lines[i + 1]))) paragraph.push(lines[i++].trim());
    if (!paragraph.length) { out.push(`<p>${inline(lines[i++])}</p>`); continue; }
    out.push(`<p>${paragraph.map(inline).join('<br>')}</p>`);
  }
  return out.join('');
}

function seconds(s) { return s < 60 ? `${Math.max(1, Math.round(s))}s` : `${Math.floor(s / 60)}m ${Math.round(s % 60)}s`; }
function host(url) { try { return new URL(url).host.replace(/^www\./, ''); } catch (_) { return url; } }
function bytes(n) { return n > 1e6 ? `${(n / 1e6).toFixed(1)} MB` : `${Math.max(1, Math.round(n / 1e3))} KB`; }
function copyText(text) {
  if (navigator.clipboard && window.isSecureContext) return navigator.clipboard.writeText(text);
  const area = document.createElement('textarea');
  area.value = text; area.style.position = 'fixed'; area.style.opacity = '0';
  document.body.appendChild(area); area.select(); document.execCommand('copy'); area.remove();
}

// ---------- Pairing ----------
function deviceName() {
  const ua = navigator.userAgent;
  if (/iPhone/.test(ua)) return 'iPhone';
  if (/iPad/.test(ua) || (/Macintosh/.test(ua) && navigator.maxTouchPoints > 1)) return 'iPad';
  if (/Android/.test(ua)) return 'Android';
  if (/Macintosh/.test(ua)) return 'Mac';
  if (/Windows/.test(ua)) return 'Windows PC';
  return 'Device';
}
function showPair() { $('#app').hidden = true; $('#pair').hidden = false; S.liveFor = null; }
async function pair(code) {
  $('#pair-error').hidden = true;
  try {
    await post('/api/pair', { code, name: deviceName() });
    history.replaceState(null, '', '/');
    await start();
  } catch (error) {
    $('#pair-error').textContent = error.message; $('#pair-error').hidden = false;
  }
}
$('#pair-form').addEventListener('submit', e => { e.preventDefault(); pair($('#pair-code').value.trim()); });

// ---------- State ----------
async function refreshState() {
  const state = await api('/api/state');
  S.state = state;
  const model = state.model || {};
  const dot = $('#model-dot');
  dot.className = 'dot ' + (model.phase === 'ready' || model.phase === 'external' ? 'ready' : model.phase === 'starting' ? 'starting' : '');
  $('#model-name').textContent = model.phase === 'starting' ? `Loading ${model.name || ''}…`
    : model.name ? model.name : model.phase === 'external' ? 'Server on the Mac' : state.defaultModel ? `${state.defaultModel} loads when you send` : 'No model';
  $('#search').setAttribute('aria-pressed', String(state.webSearch));
  const select = $('#thinking');
  if ([...select.options].map(o => o.value).join() !== state.thinkingLevels.map(l => l.id).join()) {
    select.innerHTML = state.thinkingLevels.map(l => `<option value="${esc(l.id)}">Think: ${esc(l.title)}</option>`).join('');
  }
  select.value = state.thinking;
  // What the Mac says needs attention shows above the chat; a tap opens the details.
  // How this device reached the Mac: a padlock when it's encrypted, a warning when it isn't.
  const link = state.link || { encrypted: true };
  const lock = $('#lock');
  lock.hidden = !state.link;
  lock.className = 'lock' + (link.encrypted ? '' : ' open');
  lock.innerHTML = icon(link.encrypted ? 'lock' : 'unlock');
  lock.title = link.title || '';
  const banner = $('#banner');
  const warnings = ((state.health || {}).notices || []).filter(n => n.attention);
  if (state.launching) {
    banner.hidden = false; banner.className = 'banner'; banner.textContent = state.launching;
  } else if (!link.encrypted && !link.chosen) {
    // Skipping Tailscale when it's on is worth a banner; with Wi-Fi Only chosen on the Mac, the open padlock says it.
    banner.hidden = false; banner.className = 'banner warn'; banner.textContent = 'Not encrypted: this connection skips Tailscale. Tap for details.';
  } else if (warnings.length) {
    banner.hidden = false; banner.className = 'banner warn';
    banner.textContent = warnings[0].text + (warnings.length > 1 ? ` (${warnings.length - 1} more)` : '');
  } else {
    banner.hidden = true; banner.textContent = '';
  }
  // A reply started on the Mac in the chat open here is followed live.
  if (state.generating && state.generating === S.current && S.liveFor !== S.current) { await openChat(S.current, true); }
  updateComposer();
  if ($('#sheet').open) renderModels();
}

async function loadChats() {
  const data = await api('/api/chats');
  S.chats = data.chats;
  renderChats();
}

// What this device is, so a chat started here says so on the Mac and in this list.
function platform() {
  const ua = navigator.userAgent;
  if (/iPhone|iPod/.test(ua)) return 'iphone';
  if (/iPad/.test(ua) || (/Macintosh/.test(ua) && navigator.maxTouchPoints > 1)) return 'ipad';
  if (/Android/.test(ua)) return 'android';
  if (/Macintosh|Mac OS X/.test(ua)) return 'mac';
  if (/Windows/.test(ua)) return 'windows';
  if (/Linux|CrOS/.test(ua)) return 'linux';
  return 'other';
}
const ORIGIN_ICONS = { iphone: 'phone', android: 'phone', ipad: 'tablet', mac: 'laptop', windows: 'desktop', linux: 'desktop', other: 'globe' };
function origin(c) {
  if (!c.origin) {
    const mac = (S.state && S.state.mac) || 'the Mac';
    return `<span class="origin" title="Started on ${esc(mac)}">${icon('desktop')}</span>`;
  }
  return `<span class="origin" title="Started on ${esc(c.origin.device)}">${icon(ORIGIN_ICONS[c.origin.platform] || 'globe')}</span>`;
}

function renderChats() {
  const list = $('#chat-list');
  const now = Date.now() / 1000, day = 86400;
  const groups = [['Today', c => now - c.updated < day], ['Last 7 Days', c => now - c.updated < 7 * day], ['Older', () => true]];
  const used = new Set();
  let html = '';
  for (const [name, test] of groups) {
    const chats = S.chats.filter(c => !used.has(c.id) && test(c));
    if (!chats.length) continue;
    chats.forEach(c => used.add(c.id));
    html += `<div class="chat-group">${name}</div>` + chats.map(c => `<div class="chat-row${c.id === S.current ? ' active' : ''}" data-id="${c.id}">${origin(c)}<a href="#" data-open="${c.id}">${esc(c.title)}</a><button class="icon more" data-more="${c.id}" aria-label="More">${icon('more')}</button></div>`).join('');
  }
  list.innerHTML = html || '<div class="chat-group">No chats yet</div>';
}

$('#chat-list').addEventListener('click', async e => {
  const open = e.target.closest('[data-open]');
  if (open) { e.preventDefault(); closeDrawer(); await openChat(open.dataset.open); return; }
  const more = e.target.closest('[data-more]');
  if (more) {
    const id = more.dataset.more, chat = S.chats.find(c => c.id === id);
    const choice = prompt(`Rename “${chat.title}”, or type DELETE to delete it.`, chat.title);
    if (choice === null) return;
    if (choice.trim() === 'DELETE') {
      await post(`/api/chats/${id}/delete`);
      if (S.current === id) newChat();
    } else if (choice.trim()) {
      await post(`/api/chats/${id}/rename`, { title: choice.trim() });
      if (S.current === id && S.conv) { S.conv.title = choice.trim(); $('#chat-title').textContent = S.conv.title; }
    }
    loadChats();
  }
});

// ---------- A conversation ----------
async function openChat(id, keepScroll) {
  S.current = id;
  const conv = await api(`/api/chats/${id}`);
  if (S.current !== id) return;
  if (!keepScroll || !S.conv || S.conv.id !== id) { S.nodes.clear(); $('#thread').innerHTML = ''; }
  S.conv = conv;
  $('#chat-title').textContent = conv.title;
  renderChats();
  renderThread(!keepScroll);
  updateComposer();
  if (conv.generating) follow(id);
}

function newChat() {
  S.current = null; S.conv = null; S.liveFor = null; S.nodes.clear();
  $('#chat-title').textContent = 'Nearloop';
  renderThread(true); renderChats(); updateComposer(); closeDrawer();
  if (desktop) $('#input').focus();
}

/** Follows a reply as it is written: each answer returns when the conversation changes. */
async function follow(id) {
  if (S.liveFor === id) return;
  S.liveFor = id;
  let sig = S.conv ? S.conv.sig : '';
  while (S.liveFor === id && S.current === id) {
    let data;
    try { data = await api(`/api/chats/${id}/live?sig=${encodeURIComponent(sig)}`); }
    catch (error) { if (error instanceof Unpaired) break; await sleep(1500); continue; }
    if (S.current !== id || !S.conv) break;
    sig = data.sig;
    S.conv.messages = S.conv.messages.slice(0, data.base).concat(data.messages);
    S.conv.generating = data.generating; S.conv.sig = data.sig; S.conv.title = data.title; S.conv.pictures = data.pictures;
    $('#chat-title').textContent = data.title;
    renderThread(false);
    updateComposer();
    if (!data.generating) break;
  }
  if (S.liveFor === id) S.liveFor = null;
  loadChats().catch(() => {});
  refreshState().catch(() => {});
}

function nearBottom() { const s = $('#scroller'); return s.scrollHeight - s.scrollTop - s.clientHeight < 120; }
function toBottom() { const s = $('#scroller'); s.scrollTop = s.scrollHeight; }

function renderThread(scroll) {
  const thread = $('#thread');
  if (!S.conv) {
    const mac = S.state ? esc(S.state.mac) : 'your Mac';
    thread.innerHTML = `<div class="empty"><h2>What can I help with?</h2><div>Running privately on ${mac}.</div></div>`;
    S.nodes.clear();
    return;
  }
  const stick = scroll || nearBottom();
  const messages = S.conv.messages;
  const wanted = new Set(messages.map(m => m.id));
  for (const [id, node] of S.nodes) if (!wanted.has(id)) { node.remove(); S.nodes.delete(id); }
  if (thread.querySelector('.empty')) thread.innerHTML = '';
  const lastUser = messages.map(m => m.role).lastIndexOf('user');
  let previous = null;
  messages.forEach((m, index) => {
    const last = index === messages.length - 1;
    const live = S.conv.generating && last;
    const key = JSON.stringify(m) + (live ? 'L' : '') + (last ? 'E' : '') + (index > lastUser ? 'T' : '');
    let node = S.nodes.get(m.id);
    if (!node || node.dataset.key !== key) {
      const fresh = renderMessage(m, { live, last, finalTurn: index > lastUser });
      fresh.dataset.key = key;
      if (node) node.replaceWith(fresh); else if (previous) previous.after(fresh); else thread.prepend(fresh);
      node = fresh;
      S.nodes.set(m.id, node);
    }
    previous = node;
  });
  if (stick) toBottom();
}

function fileChip(f, link = true) {
  const detail = [f.kind, f.pages ? `${f.pages} page${f.pages === 1 ? '' : 's'}` : null, f.scanned ? 'scanned' : null].filter(Boolean).join(' · ');
  const inner = `${icon('doc')}<div><div class="name">${esc(f.name)}</div><div class="kind">${esc(detail)}</div></div>`;
  return link && f.url ? `<a class="file" href="${f.url}" target="_blank">${inner}</a>` : `<div class="file">${inner}</div>`;
}

function stepHTML(step) {
  const verbs = { search: ['Searching', 'Searched'], read: ['Reading', 'Read'], images: ['Finding images of', 'Found images of'], describe: ['Describing the images with', 'Described the images with'], other: ['Using', 'Used'] };
  const verb = (verbs[step.kind] || verbs.other)[step.done ? 1 : 0];
  const subject = step.kind === 'read' ? host(step.subject) : step.kind === 'describe' ? step.subject : `“${step.subject}”`;
  const ico = step.error ? 'warn' : { search: 'search', read: 'doc', images: 'photo', describe: 'eye' }[step.kind] || 'search';
  let count = '';
  if (step.results) count = ` · ${step.results.length} results`;
  if (step.images) count = ` · ${step.images.length} images`;
  const line = `${icon(ico)}<span>${esc(verb)} ${esc(subject)}${count}</span>${step.done ? '' : '<i class="live-dot"></i>'}${step.error ? `<span class="err">· ${esc(step.error)}</span>` : ''}`;
  let body = '';
  if (step.results) body += step.results.map(r => { const u = safeURL(esc(r.url)); return u ? `<a href="${u}" target="_blank" rel="noopener noreferrer">${esc(r.title || r.url)}</a>` : ''; }).join('');
  if (step.images) body += `<div class="thumbs">${step.images.map(i => { const t = safeURL(esc(i.thumbnail)), p = safeURL(esc(i.page)); return t ? `<a href="${p || t}" target="_blank" rel="noopener noreferrer"><img src="${t}" alt="${esc(i.title || '')}" loading="lazy"></a>` : ''; }).join('')}</div>`;
  if (step.text) body += `<div>${md(step.text)}</div>`;
  if (!body) return `<div class="step step-line">${line}</div>`;
  return `<details class="step"><summary>${line}</summary><div class="step-body">${body}</div></details>`;
}

function renderMessage(m, { live, last, finalTurn }) {
  const el = document.createElement('div');
  el.dataset.id = m.id;
  if (m.role === 'user') {
    el.className = 'msg user';
    let html = '';
    if (m.files) html += `<div class="files">${m.files.map(f => fileChip(f)).join('')}</div>`;
    if (m.images) html += `<div class="imgs">${m.images.map(u => `<a href="${u}" target="_blank"><img src="${u}" alt="" loading="lazy"></a>`).join('')}</div>`;
    if (m.text) html += `<div class="bubble">${esc(m.text)}</div>`;
    el.innerHTML = html;
    return el;
  }
  el.className = 'msg assistant';
  let html = '';
  if (m.steps) html += m.steps.map(stepHTML).join('');
  if (m.reasoning) {
    const label = m.text || m.thinkingSeconds ? `Thought for ${seconds(m.thinkingSeconds || 1)}` : 'Thinking';
    html += `<details class="reasoning" data-open-key="${m.id}"${S.open.has(m.id) ? ' open' : ''}><summary>${icon('chevron')}<span>${label}</span>${live && !m.text ? '<i class="live-dot"></i>' : ''}</summary><div class="reasoning-body md">${md(m.reasoning)}</div></details>`;
  }
  if (m.text) html += `<div class="md">${md(m.text)}</div>`;
  else if (live && !m.error && !m.reasoning && !(m.steps || []).length) html += '<div class="typing"><span></span><span></span><span></span></div>';
  if (m.contextNote) html += `<div class="note">${esc(m.contextNote)}</div>`;
  if (m.error) html += `<div class="error">${esc(m.error)}</div>`;
  if (m.sources) html += `<div class="sources">${m.sources.map(s => { const u = safeURL(esc(s.url)); return u ? `<a href="${u}" target="_blank" rel="noopener noreferrer">${esc(s.host || s.title)}</a>` : ''; }).join('')}</div>`;
  if (!live && last && m.cutOff) html += '<button class="link" data-act="continue">Continue</button>';
  if (!live && m.text && !m.calls) {
    let meta = `<button data-act="copy">${icon('copy')}Copy</button>`;
    if (last) meta += `<button data-act="regenerate">${icon('redo')}Retry</button>`;
    if (m.tokensPerSecond) meta += `<span>${m.tokensPerSecond.toFixed(1)} tok/s</span>`;
    html += `<div class="meta">${meta}</div>`;
  } else if (!live && last && m.error) {
    html += `<div class="meta"><button data-act="regenerate">${icon('redo')}Try Again</button></div>`;
  }
  el.innerHTML = html;
  return el;
}

$('#thread').addEventListener('toggle', e => {
  const key = e.target.dataset && e.target.dataset.openKey;
  if (key) e.target.open ? S.open.add(key) : S.open.delete(key);
}, true);

$('#thread').addEventListener('click', async e => {
  const copy = e.target.closest('[data-copy]');
  if (copy) { copyText(copy.closest('.code').querySelector('code').textContent); copy.textContent = 'Copied'; setTimeout(() => copy.textContent = 'Copy', 1500); return; }
  const act = e.target.closest('[data-act]');
  if (!act || !S.conv) return;
  const id = S.conv.id;
  try {
    if (act.dataset.act === 'copy') {
      const message = S.conv.messages.find(m => m.id === act.closest('.msg').dataset.id);
      copyText(message ? message.text : '');
      act.lastChild.textContent = 'Copied';
      return;
    }
    await post(`/api/chats/${id}/${act.dataset.act}`);
    await openChat(id, true);
  } catch (error) { if (!(error instanceof Unpaired)) alert(error.message); }
});

// ---------- Composer ----------
const input = $('#input');
function grow() { input.style.height = 'auto'; input.style.height = Math.min(input.scrollHeight, innerHeight * 0.4) + 'px'; }
input.addEventListener('input', () => { grow(); updateComposer(); });
input.addEventListener('keydown', e => {
  if (desktop && e.key === 'Enter' && !e.shiftKey && !e.altKey && !e.isComposing) { e.preventDefault(); send(); }
});

function updateComposer() {
  const busy = !!(S.state && S.state.generating);
  const mine = busy && S.state.generating === S.current;
  const reading = S.files.some(f => f.pending);
  const ready = input.value.trim() || S.images.length || S.files.some(f => f.id);
  $('#send').disabled = S.sending || busy || reading || !ready || S.files.some(f => f.failed);
  $('#send').hidden = mine || (S.conv && S.conv.generating);
  $('#stop').hidden = !$('#send').hidden;
}

function renderAttachments() {
  const box = $('#attachments');
  const parts = S.images.map((img, i) => `<div class="att"><img src="data:image/jpeg;base64,${img}" alt=""><button class="x" data-remove-image="${i}" aria-label="Remove">✕</button></div>`)
    .concat(S.images.length && S.state && S.state.readsImages === false && !S.state.imageSidecar
      ? [`<div class="att-note">This model can’t read pictures. On the Mac, turn on the image sidecar in Settings › Images, or load a model that reads them.</div>`] : [])
    .concat(S.files.map((f, i) => `<div class="att${f.failed ? ' failed' : ''}">${f.pending ? `<div class="file"><span class="spin"></span><div><div class="name">${esc(f.name)}</div><div class="kind">Reading…</div></div></div>` : f.failed ? `<div class="file">${icon('warn')}<div><div class="name">${esc(f.name)}</div><div class="kind">${esc(f.failed)}</div></div></div>` : fileChip(f, false)}<button class="x" data-remove-file="${i}" aria-label="Remove">✕</button></div>`));
  box.innerHTML = parts.join('');
  box.hidden = !parts.length;
  updateComposer();
}

$('#attachments').addEventListener('click', e => {
  const image = e.target.closest('[data-remove-image]');
  if (image) { S.images.splice(+image.dataset.removeImage, 1); renderAttachments(); }
  const file = e.target.closest('[data-remove-file]');
  if (file) { S.files.splice(+file.dataset.removeFile, 1); renderAttachments(); }
});

/** A picture as a JPEG of at most 1600 pixels on its long side, in base64. */
async function jpeg(file) {
  const url = URL.createObjectURL(file);
  try {
    const img = new Image();
    img.src = url;
    await img.decode();
    const scale = Math.min(1, 1600 / Math.max(img.naturalWidth, img.naturalHeight));
    const canvas = document.createElement('canvas');
    canvas.width = Math.round(img.naturalWidth * scale); canvas.height = Math.round(img.naturalHeight * scale);
    const ctx = canvas.getContext('2d');
    ctx.fillStyle = '#fff'; ctx.fillRect(0, 0, canvas.width, canvas.height);
    ctx.drawImage(img, 0, 0, canvas.width, canvas.height);
    return canvas.toDataURL('image/jpeg', 0.85).split(',')[1];
  } finally { URL.revokeObjectURL(url); }
}

$('#file').addEventListener('change', async e => {
  const chosen = [...e.target.files];
  e.target.value = '';
  for (const file of chosen) {
    if (file.type.startsWith('image/')) {
      try { S.images.push(await jpeg(file)); renderAttachments(); } catch (_) { alert(`${file.name} couldn’t be read as a picture.`); }
      continue;
    }
    const entry = { name: file.name, pending: true };
    S.files.push(entry); renderAttachments();
    try {
      const read = await api(`/api/upload?name=${encodeURIComponent(file.name)}`, { method: 'POST', headers: { 'Content-Type': 'application/octet-stream' }, body: file });
      Object.assign(entry, read, { pending: false });
    } catch (error) {
      if (error instanceof Unpaired) return;
      Object.assign(entry, { pending: false, failed: error.message });
    }
    renderAttachments();
  }
});

async function send() {
  if ($('#send').disabled) return;
  S.sending = true; updateComposer();
  const body = { text: input.value, images: S.images, files: S.files.filter(f => f.id).map(f => f.id), platform: platform() };
  try {
    const { id } = await post(`/api/chats/${S.current || 'new'}/send`, body);
    input.value = ''; grow();
    S.images = []; S.files = []; renderAttachments();
    S.sending = false;
    await refreshState();
    await openChat(id, S.current === id);
    loadChats();
  } catch (error) {
    S.sending = false; updateComposer();
    if (!(error instanceof Unpaired)) alert(error.message);
  }
}
$('#send').addEventListener('click', send);
$('#stop').addEventListener('click', async () => {
  const id = (S.state && S.state.generating) || (S.conv && S.conv.id);
  if (id) await post(`/api/chats/${id}/stop`).catch(() => {});
});
$('#search').addEventListener('click', async () => {
  const on = $('#search').getAttribute('aria-pressed') !== 'true';
  $('#search').setAttribute('aria-pressed', String(on));
  await post('/api/settings', { webSearch: on }).catch(() => {});
});
$('#thinking').addEventListener('change', async e => { await post('/api/settings', { thinking: e.target.value }).catch(() => {}); });

// ---------- Drawer and model sheet ----------
function closeDrawer() { $('#app').classList.remove('open'); }
$('#menu').addEventListener('click', () => { $('#app').classList.add('open'); loadChats().catch(() => {}); });
$('#scrim').addEventListener('click', closeDrawer);
$('#new-chat').addEventListener('click', newChat);
$('#new-chat-2').addEventListener('click', newChat);

const AWAKE = [['off', 'Off'], ['1', '1 h'], ['3', '3 h'], ['8', '8 h'], ['always', 'Always']];
function clock(seconds) { return new Date(seconds * 1000).toLocaleTimeString([], { hour: 'numeric', minute: '2-digit' }); }

function renderMac() {
  const state = S.state, health = state.health || {}, status = health.status, awake = health.awake || {};
  const parts = [];
  if (status) {
    parts.push(status.power);
    parts.push(`${Math.round(status.memoryFreeGB)} of ${Math.round(status.memoryTotalGB)} GB memory free`);
    if (status.diskFreeGB != null) parts.push(`${Math.round(status.diskFreeGB)} GB disk free`);
  }
  parts.push(awake.mode === 'always' ? (awake.held ? 'Kept awake' : 'Keep awake is on, but not holding')
    : awake.mode === 'until' ? `Kept awake until ${clock(awake.until)}` + (awake.held ? '' : ', but not holding')
    : 'May sleep when idle');
  const link = state.link;
  $('#link').hidden = !link;
  if (link) {
    $('#link').className = 'link-box' + (link.encrypted ? '' : ' open');
    $('#link-title').innerHTML = icon(link.encrypted ? 'lock' : 'unlock') + esc(link.title);
    $('#link-detail').textContent = link.detail;
  }
  $('#mac-name').textContent = state.mac || 'This Mac';
  $('#mac-status').textContent = parts.join(' · ');
  $('#notices').innerHTML = (health.notices || []).map(n => `<p class="notice${n.attention ? ' warn' : ''}">${esc(n.text)}</p>`).join('');
  const controls = health.controls || {};
  $('#awake-row').hidden = !controls.awake;
  const current = awake.mode === 'always' ? 'always' : awake.mode === 'off' ? 'off' : '';
  $('#awake').innerHTML = AWAKE.map(([id, title]) => `<button data-awake="${id}" class="${id === current ? 'on' : ''}">${title}</button>`).join('');
  $('#mac').hidden = false;
  const model = state.model || {};
  $('#unload').hidden = !(controls.unload && (model.phase === 'ready' || model.phase === 'starting') && model.name);
}
$('#awake').addEventListener('click', async e => {
  const button = e.target.closest('[data-awake]');
  if (!button) return;
  const id = button.dataset.awake;
  const body = id === 'off' || id === 'always' ? { mode: id } : { mode: 'hours', hours: Number(id) };
  try { S.state = await post('/api/awake', body); } catch (error) { if (!(error instanceof Unpaired)) alert(error.message); }
  await refreshState().catch(() => {});
});
$('#unload').addEventListener('click', async () => {
  const name = (S.state.model || {}).name || 'the model';
  if (!confirm(`Unload ${name}? Its memory is freed on the Mac; sending a message loads a model again.`)) return;
  $('#sheet-status').textContent = 'Unloading…';
  try { await post('/api/unload'); } catch (error) { if (!(error instanceof Unpaired)) alert(error.message); }
  await refreshState().catch(() => {});
});
$('#banner').addEventListener('click', async () => {
  if (!$('#banner').classList.contains('warn')) return;
  await refreshState().catch(() => {}); renderModels(); $('#sheet').showModal();
});

function renderModels() {
  renderMac();
  const state = S.state;
  const model = state.model || {};
  $('#sheet-status').textContent = model.phase === 'starting' ? `Loading ${model.name}…`
    : model.phase === 'ready' ? `${model.name} is loaded on ${state.mac}.`
    : model.phase === 'external' ? `Another server is running on ${state.mac}; change models there.`
    : `No model is loaded. ${state.defaultModel ? `Sending a message loads ${state.defaultModel}, or pick one.` : 'Pick one to load.'}`;
  $('#models').innerHTML = state.models.map(m => `<button class="model" data-model="${esc(m.id)}"><span class="check">${m.id === model.id ? icon('check') : ''}</span><span class="name">${esc(m.name)}</span><span class="size">${m.gb.toFixed(1)} GB</span></button>`).join('')
    || '<p class="sheet-note">No models in the Library on the Mac.</p>';
}
$('#model-button').addEventListener('click', async () => { await refreshState().catch(() => {}); renderModels(); $('#sheet').showModal(); });
$('#sheet-close').addEventListener('click', () => $('#sheet').close());
$('#models').addEventListener('click', async e => {
  const button = e.target.closest('[data-model]');
  if (!button) return;
  $('#sheet-status').textContent = 'Loading…';
  try { await post('/api/model', { id: button.dataset.model }); } catch (error) { if (!(error instanceof Unpaired)) alert(error.message); }
  await refreshState().catch(() => {});
});
$('#unpair').addEventListener('click', async () => {
  if (!confirm('Forget this device? You’ll need a new code from the Mac to connect again.')) return;
  await post('/api/unpair').catch(() => {});
  $('#sheet').close(); showPair();
});

// ---------- Keyboard and start ----------
if (window.visualViewport) {
  const fit = () => { document.body.style.height = visualViewport.height + 'px'; if (nearBottom()) toBottom(); window.scrollTo(0, 0); };
  visualViewport.addEventListener('resize', fit);
}
document.addEventListener('visibilitychange', () => {
  if (document.visibilityState !== 'visible' || $('#app').hidden) return;
  refreshState().catch(() => {});
  if (S.current) openChat(S.current, true).catch(() => {});
});

async function start() {
  await refreshState();
  $('#pair').hidden = true; $('#app').hidden = false;
  await loadChats();
  newChat();
}

async function poll() {
  while (true) {
    await sleep(5000);
    if (document.visibilityState === 'visible' && !$('#app').hidden) await refreshState().catch(() => {});
  }
}

(async () => {
  const code = (location.hash.match(/pair=(\d{6})/) || [])[1];
  try {
    await start();
    if (code) history.replaceState(null, '', '/');
  } catch (error) {
    if (error instanceof Unpaired) { if (code) { $('#pair-code').value = code; await pair(code); } }
    else document.body.textContent = error.message;
  }
  poll();
})();
"""#
}
