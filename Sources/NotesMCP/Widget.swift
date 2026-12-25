import CryptoKit
import Foundation
import NotesCore

// The resource travels with the executable. Only this exact script can run in the frame.
enum NotesMCPWidget {
    static let html: String = {
        let script = javascript.replacingOccurrences(of: "__NOTESCLI_VERSION__", with: notesCLIVersion)
        let hash = Data(SHA256.hash(data: Data(script.utf8))).base64EncodedString()
        return #"""
<!doctype html>
<html lang="en"><head>
<meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'sha256-\#(hash)'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; connect-src 'none'">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover,interactive-widget=resizes-content">
<title>Apple Notes</title>
<style>
:root {
  color-scheme: light dark;
  font: 100%/1.4 -apple-system,BlinkMacSystemFont,system-ui,sans-serif;
  --paper: light-dark(#fff,#202022); --side: light-dark(#f5f5f7,#29292c);
  --ink: light-dark(#1d1d1f,#f5f5f7); --muted: light-dark(#68686e,#b0b0b7);
  --rule: light-dark(#e4e4e7,#404043); --fill: light-dark(#0000000d,#ffffff12);
  --gold: light-dark(#cc9000,#ffcc38); --accent: light-dark(#805600,#ffda61);
  --selected: light-dark(#ffedab,#69551e); --yellow:#ffcf38;
  --danger: light-dark(#ae2922,#ff9289); --focus: light-dark(#8c6000,#ffda61);
  --bar: 3.5rem; --rail: clamp(12rem,19vw,15rem); --list: clamp(14.5rem,25vw,20rem);
  -webkit-tap-highlight-color: transparent; -webkit-text-size-adjust: 100%;
}
* { box-sizing:border-box }
[hidden] { display:none !important }
body { margin:0; background:var(--paper); color:var(--ink); font-size:.875rem; overscroll-behavior:none }
button,input,select,textarea { color:inherit; font:inherit; border:0; min-width:0; background:transparent }
button,select { cursor:pointer; touch-action:manipulation }
button { display:inline-flex; align-items:center; justify-content:center; gap:.42rem; min-height:2.125rem; padding:.38rem .65rem; border-radius:.52rem; font-weight:500; -webkit-user-select:none; user-select:none }
button:disabled { cursor:default; opacity:.48 }
:focus-visible { outline:2px solid var(--focus); outline-offset:-2px }
input,textarea,select { accent-color:var(--gold); caret-color:var(--accent) }
input::placeholder,textarea::placeholder { color:var(--muted) }
svg { width:1.16rem; height:1.16rem; flex:none; vertical-align:middle }
h1,h2,h3,h4,p,pre,blockquote { margin:0 }
h1,h2,h3,h4,strong,b { font-weight:650 }
pre { white-space:pre-wrap; overflow-wrap:anywhere; font: .84rem/1.55 ui-monospace,monospace }
.row,.bar { display:flex; align-items:center; gap:.38rem; min-width:0 }
.bar { height:3rem; flex:none; padding:0 .85rem }
.grow { flex:1; min-width:0 }
.clip { display:block; min-width:0; white-space:nowrap; overflow:hidden; text-overflow:ellipsis }
.scroll { overflow:auto; min-height:0; overscroll-behavior:contain; scrollbar-width:thin }
.column { display:flex; flex-direction:column; min-height:0; min-width:0 }
.muted,.sub { color:var(--muted) }
.sub { font-size:.775rem; font-variant-numeric:tabular-nums }
.icon { width:2.125rem; padding:0; flex:none }
.textAction { color:var(--accent); font-weight:550 }
.secondary { background:var(--fill) }
.primary { background:var(--yellow); color:#302400; font-weight:600 }
.problem { color:var(--danger); overflow-wrap:anywhere }
.blank { display:flex; flex-direction:column; align-items:center; justify-content:center; padding:2rem 1.15rem; gap:.8rem; min-height:10rem; color:var(--muted); text-align:center; overflow-wrap:anywhere }
.blank svg { width:2.1rem; height:2.1rem; stroke-width:1.22 }
.blank p { max-width:30em }
#app { position:relative; height:var(--height,680px); overflow:hidden; padding:env(safe-area-inset-top) env(safe-area-inset-right) env(safe-area-inset-bottom) env(safe-area-inset-left) }
#toolbar { flex:none; height:var(--bar); padding:0 .82rem; gap:.6rem; border-bottom:1px solid var(--rule) }
#brand { width:calc(var(--rail) - 1.55rem); gap:.62rem; font-size:1.07rem; letter-spacing:-.025em }
.paperIcon { display:block; width:1.52rem; height:1.52rem; border-radius:.36rem; flex:none; background:linear-gradient(#ffcf33 0 32%,#fff 32% 51%,#ddd 51% 55%,#fff 55% 72%,#ddd 72% 76%,#fff 76%); box-shadow:0 1px 3px #0002,inset 0 0 0 .5px #0001 }
#searchBox { position:relative; flex:1; max-width:35rem; min-width:0 }
#searchField { gap:.25rem; padding:0 .2rem 0 .65rem; background:var(--fill); border-radius:.66rem; height:2.16rem; color:var(--muted) }
#searchField:focus-within { box-shadow:inset 0 0 0 2px var(--gold) }
#searchField input { outline:none; color:var(--ink); width:100%; padding:.32rem .15rem }
#suggestions { position:absolute; z-index:4; left:0; top:calc(100% + .42rem); width:max(100%,min(21rem,85vw)); max-height:min(23rem,65dvh); background:var(--paper); border:1px solid var(--rule); padding:.35rem; box-shadow:0 7px 28px #0002; border-radius:.85rem }
.choice { display:flex; gap:.65rem; align-items:center; padding:.53rem .65rem; border-radius:.52rem; cursor:pointer }
.choice[aria-selected=true] { background:var(--selected) }
.choice svg { color:var(--accent) }
#share { margin-left:auto; white-space:nowrap }
#status { flex:none; gap:.5rem; padding:.24rem 1rem; background:var(--side); font-size:.83rem; border-bottom:1px solid var(--rule) }
#statusText { white-space:pre-wrap; overflow-wrap:anywhere; max-height:6rem; overflow:auto }
#panes { position:relative; display:flex; flex:1; min-height:0 }
#sidebar { width:var(--rail); flex:none; background:var(--side); border-right:1px solid var(--rule) }
#nav { padding:.7rem .55rem }
.navItem { width:100%; gap:.56rem; text-align:left; justify-content:flex-start; font-weight:450; font-size:.86rem; min-height:1.95rem; padding:.3rem .58rem }
.navItem svg { color:var(--gold) }
.navItem[aria-current=true] { font-weight:600; background:var(--fill) }
.navItem.drop { box-shadow:inset 0 0 0 2px var(--gold); background:var(--selected) }
.section { color:var(--muted); font-size:.76rem; padding:.73rem .62rem .2rem; font-weight:600; flex:none }
.section button { padding:0; font-size:inherit; min-height:1.4rem; text-align:left; justify-content:flex-start }
.section svg { width:.87rem; height:.87rem }
.tags { display:flex; flex-wrap:wrap; gap:.32rem; padding:.32rem .48rem .55rem }
.tags button { font-size:.79rem; min-height:1.75rem; background:var(--fill); padding:.22rem .5rem; border-radius:.42rem; max-width:100% }
.tags [aria-current=true] { background:var(--selected) }
#activity { padding:.24rem 1.16rem .94rem; border-top:1px solid var(--rule); flex:none }
#activity .section { padding:.26rem 0 .4rem }
#activity .icon { width:1.45rem; justify-content:center }
.heat { display:grid; grid-auto-flow:column; grid-template-rows:repeat(7,1fr); grid-template-columns:repeat(18,1fr); gap:2px }
.heat button { width:100%; aspect-ratio:1; min-height:0; padding:0; border-radius:2px; background:var(--fill) }
.heat [data-level="1"] { background:light-dark(#f8e9ad,#645328) }
.heat [data-level="2"] { background:light-dark(#ffda6a,#a57b16) }
.heat [data-level="3"] { background:light-dark(#ffbf1e,#e9aa17) }
.heat [data-level="4"] { background:light-dark(#d48d00,#ffda53) }
#heatLabel { margin-top:.45rem; min-height:1.1rem; font-size:.73rem }
#library { width:var(--list); flex:none; border-right:1px solid var(--rule) }
#library h1 { font-size:1.17rem; letter-spacing:-.025em }
#library .bar { padding:0 .55rem 0 1rem; height:3.28rem }
#notes { padding:0 .45rem .8rem }
.group { padding:.68rem .61rem .35rem; font-size:.79rem; font-weight:600; color:var(--muted) }
.group:first-child { padding-top:.13rem }
.noteRow { display:block; position:relative; text-align:left; width:100%; border-radius:.67rem; padding:.69rem .66rem; font-size:.82rem; font-weight:400; line-height:1.48 }
.noteRow + .noteRow::before { content:""; position:absolute; top:0; left:.66rem; right:.66rem; height:1px; background:var(--rule) }
.noteRow[aria-current=true] { background:var(--selected) }
.noteRow[aria-current=true]::before,.noteRow[aria-current=true] + .noteRow::before { display:none }
.noteRow .title { font-size:.94rem; font-weight:610; letter-spacing:-.014em }
.noteRow svg { width:.9rem; height:.9rem }
.noteRow .pin { color:var(--accent); fill:currentColor }
.noteRow .date { flex:none; font-variant-numeric:tabular-nums }
.noteRow .location { font-size:.75rem; margin-top:.2rem; gap:.28rem }
.noteRow[aria-current=true] .muted { color:light-dark(#65572f,#f1e5c3) }
#coverage { border-top:1px solid var(--rule); padding:.5rem 1rem; font-size:.77rem; flex:none }
#more { margin:.4rem .65rem; flex:none }
#reader { flex:1; min-width:0 }
#actions { border-bottom:1px solid var(--rule); padding:0 .72rem 0 1.2rem }
#actions button { font-size:.825rem; gap:.32rem }
#actions svg { width:1.1rem; height:1.1rem }
#location { font-size:.82rem; color:var(--muted); gap:.4rem }
#actions button[aria-pressed=true] { background:var(--selected) }
#page { flex:1; padding:0 clamp(1rem,3.1vw,3.1rem) 2.3rem }
#page>.blank { height:100% }
#document { max-width:46rem; margin:auto; font-size:.982rem; line-height:1.54; overflow-wrap:anywhere; padding-top:1.1rem }
#stamp { text-align:center; margin-bottom:1.05rem }
#document h1 { font-size:clamp(1.55rem,2.65vw,1.92rem); line-height:1.17; font-weight:700; letter-spacing:-.036em; margin-bottom:.82rem }
#document h2 { font-size:1.22rem; line-height:1.28; letter-spacing:-.02em }
#document h3 { font-size:1.08rem; letter-spacing:-.014em }
#document .heading { margin:1.32rem 0 .52rem }
.block { display:flex; align-items:flex-start; gap:.54rem; margin:.52rem 0; border-radius:.4rem }
.block.compact { margin:.26rem 0 }
.block>div { flex:1; min-width:0 }
.block.chosen { background:var(--selected); box-shadow:0 0 0 3px var(--selected) }
.block input { width:1.04rem; height:1.04rem; margin:.23rem 0 0; flex:none; cursor:pointer }
.picking .block { cursor:pointer; padding:.18rem .15rem }
.check { display:flex; gap:.57rem; align-items:flex-start }
.check .circle { display:inline-grid; place-items:center; flex:none; width:1.19rem; height:1.19rem; min-height:0; padding:0; margin-top:.17rem; border-radius:50%; border:1.5px solid var(--muted); color:transparent }
.check .circle svg { width:.88rem; height:.88rem; stroke-width:2.9 }
.check.done { color:var(--muted) }
.done .circle { color:#513600; background:var(--yellow); border-color:var(--yellow) }
.check .circle:disabled { opacity:1 }
blockquote { border-left:3px solid var(--gold); padding:.15rem .85rem; color:var(--muted) }
code { font: .9em ui-monospace,monospace; background:var(--fill); padding:.12em .28em; border-radius:.25rem }
.code { background:var(--side); padding:.78rem 1rem; border-radius:.55rem }
.link { color:var(--accent); text-decoration:underline; text-underline-offset:.12em }
mark { color:var(--ink); background:var(--selected) }
.tableWrap { overflow:auto; margin:.28rem 0 }
table { border-collapse:collapse; width:100%; font-size:.9rem; line-height:1.42 }
td,th { border:1px solid var(--rule); padding:.48rem .7rem; text-align:start; vertical-align:top; min-width:5rem }
th { background:var(--side); font-weight:600 }
#selection { border-top:1px solid var(--rule); padding:.45rem .85rem; font-size:.81rem }
#selection .primary { margin-left:auto }
#shade { position:absolute; inset:0; z-index:2; background:#0003; border-radius:0 }
dialog { width:min(35rem,96vw); max-width:calc(100vw - 1rem); max-height:calc(100dvh - 1.2rem); padding:0; border:1px solid var(--rule); border-radius:1rem; background:var(--paper); color:var(--ink); box-shadow:0 20px 62px #0003; overflow:hidden }
dialog[open] { display:flex; flex-direction:column }
dialog::backdrop { background:#0004 }
dialog .bar { border-bottom:1px solid var(--rule); padding:0 .6rem 0 1.2rem; height:3.35rem }
dialog h2 { font-size:1.06rem; letter-spacing:-.017em }
dialog h3 { font-size:.96rem }
#fields { padding:1rem 1.2rem; overflow-wrap:anywhere }
#fields>*+* { margin-top:.86rem }
#fields label { display:block; font-size:.84rem; font-weight:550 }
#fields :is(input,select,textarea) { display:block; width:100%; border:1px solid var(--rule); background:var(--side); border-radius:.6rem; padding:.62rem .72rem; margin-top:.34rem; font-weight:400 }
#fields textarea { resize:vertical; min-height:8rem; height:24dvh; line-height:1.5 }
#fields option { color:var(--ink); background:var(--paper) }
#fields .results { max-height:10rem; margin-top:.34rem }
#fields .results button { width:100%; text-align:left; justify-content:flex-start }
#commands { flex:none; justify-content:flex-end; flex-wrap:wrap; border-top:1px solid var(--rule); padding:.74rem 1.05rem }
#issue { padding:0 1.2rem .7rem; max-height:6rem; overflow:auto; font-size:.84rem }
.diff,.proposal,.raw { white-space:pre-wrap; line-height:1.55; overflow-wrap:anywhere; unicode-bidi:plaintext }
.raw { font-size:.9rem; margin:1rem 0; font-family:inherit }
.diff ins,.diff del { border-radius:.2em; padding:.06em .12em }
.diff ins+del,.diff del+ins { margin-left:.25em }
.diff del { background:light-dark(#ffe0df,#703430); text-decoration:line-through }
.diff ins { background:light-dark(#d9f4da,#285737); text-decoration:underline }
.proposal { padding:.72rem; background:var(--side); border-radius:.55rem; max-height:14rem; overflow:auto; font-size:.86rem }
.part { border-top:1px solid var(--rule); padding:.55rem 0 }
.part:first-child { border:0 }
.filters { display:flex; flex-wrap:wrap; gap:.44rem }
summary { cursor:pointer; color:var(--accent); font-weight:500 }
@media (hover:hover) and (pointer:fine) {
  button:enabled:hover,.choice:hover,.picking .block:hover { background-color:var(--fill) }
  .primary:enabled:hover { background:#ffc313 }
  .heat button:hover,.circle:enabled:hover { outline:2px solid var(--gold) }
}
button:enabled:active { opacity:.68 }
@media (max-width:940px) {
  #brand { width:auto }
  #sidebar { z-index:3; position:absolute; inset:0 auto 0 0; width:min(18rem,84vw); box-shadow:6px 0 26px #0001 }
  #activity { padding-inline:1.5rem }
  #listBack { display:none }
}
@media (min-width:641px) { #listBack { display:none } }
@media (max-width:760px) {
  #toolbar { padding:0 .45rem; gap:.36rem }
  #brand .brandName,.paperIcon,#share .wide,.optional { display:none }
  #actions { padding:0 .5rem }
  #actions button { padding-inline:.45rem }
  #suggestions { left:auto; right:auto; width:min(23rem,calc(100vw - 4rem)) }
}
@media (max-width:640px) {
  #library { width:100%; border:0 }
  #panes[data-screen=list] #reader,#panes[data-screen=note] #library { display:none }
  #listBack { display:inline-flex }
  #page { padding-inline:1.15rem }
  #document { font-size:1rem }
  #document h1 { font-size:1.68rem }
  .noteRow { padding:.65rem 1rem }
  .noteRow .title { font-size:1.01rem }
  #actions #location svg { display:none }
  #actions { gap:.08rem }
  #share { padding-inline:.42rem }
  #selection { flex-wrap:wrap }
}
@media (max-width:380px) {
  #toolbar { gap:.1rem }
  #actions button span { display:none }
  #actions button { min-width:2.25rem }
  #fields { padding:.85rem }
}
@media (max-height:480px) { #activity { max-height:32%; overflow:auto } :root { --bar:3rem } }
@media (pointer:coarse) {
  input,textarea,select { font-size:1rem }
  button,.choice,.navItem { min-height:2.65rem }
  #searchField button { min-height:2.1rem }
  .block.compact { margin:.55rem 0 }
  .check .circle { position:relative }
  .check .circle::after { content:""; position:absolute; inset:-.51rem }
}
@media (prefers-contrast:more) { :root { --muted:var(--ink); --rule:light-dark(#888,#999) } }
</style>
</head><body>
<template id="symbol"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path></path></svg></template>
<main id="app" class="column" aria-label="Apple Notes">
  <header id="toolbar" class="row">
    <div class="row" id="brand"><button class="icon" id="toggle" aria-controls="sidebar" aria-label="Folders" title="Folders"></button><span class="paperIcon" aria-hidden="true"></span><b class="brandName">Notes</b></div>
    <div id="searchBox" role="search">
      <div class="row" id="searchField">
        <input type="search" id="search" placeholder="Search notes" aria-label="Search notes" role="combobox" aria-autocomplete="list" aria-controls="suggestions" aria-expanded="false" autocomplete="off" autocapitalize="none" spellcheck="false" enterkeyhint="search" maxlength="2000">
        <button class="icon" id="filter" title="Search filters" aria-label="Search filters"></button>
      </div>
      <div class="scroll" id="suggestions" role="listbox" aria-label="Search suggestions" hidden></div>
    </div>
    <button id="share" title="Share selections or @ notes with chat" aria-label="Share with chat"><span class="wide">Share with chat</span><span id="amount" hidden></span></button>
    <button class="icon" id="expand" title="Full screen" aria-label="Full screen" hidden></button>
  </header>
  <div id="status" class="row" hidden><span id="statusText" class="grow" role="status"></span><button class="icon" id="dismiss" aria-label="Dismiss"></button></div>
  <div id="panes" data-screen="list">
    <button id="shade" aria-label="Close folders" tabindex="-1" hidden></button>
    <aside id="sidebar" class="column" aria-label="Folders and searches">
      <nav id="nav" class="scroll grow" aria-label="Browse notes"></nav>
      <section id="activity" aria-label="Notes modified by day" hidden></section>
    </aside>
    <section class="column" id="library" aria-label="Notes list">
      <div class="bar"><h1 class="grow clip" id="listTitle">All Notes</h1><span id="count" class="sub"></span><button class="icon" id="save" title="Save search" aria-label="Save search" hidden></button><button class="icon muted" id="refresh" title="Refresh notes" aria-label="Refresh notes"></button></div>
      <div id="notes" class="scroll grow" aria-label="Notes"></div>
      <div id="coverage" class="muted" hidden></div>
      <button id="more" class="textAction" hidden>Load more notes</button>
    </section>
    <section class="column" id="reader" aria-label="Note">
      <div id="actions" class="bar"><button class="textAction" id="listBack" aria-label="Back to notes"></button><div id="location" class="row grow"></div><div id="tools" class="row"></div></div>
      <div id="page" class="scroll" tabindex="0"><div class="blank">Connecting to Notes…</div></div>
      <div id="selection" class="row" hidden></div>
    </section>
  </div>
</main>
<dialog id="sheet" aria-labelledby="sheetTitle">
  <div class="bar"><h2 id="sheetTitle" class="grow"></h2><button id="cancel" class="icon" aria-label="Cancel"></button></div>
  <div id="fields" class="scroll"></div>
  <div id="issue" class="problem" role="alert" hidden></div>
  <div id="commands" class="row"></div>
</dialog>
<script>\#(script)</script>
</body></html>
"""#
    }()

    static var descriptor: [String: Any] {
        [
            "uri": MCPProtocol.widgetURI,
            "name": "Apple Notes",
            "description": "Browse and search notes, share selections, and review proposed changes.",
            "mimeType": MCPProtocol.appsMIMEType,
        ]
    }

    static var contentMetadata: [String: Any] {
        [
            "ui": [
                "csp": ["connectDomains": [String](), "resourceDomains": [String]()],
                "permissions": [String: Any](),
            ],
        ]
    }

    private static let javascript = #"""
'use strict';
(() => {
const $ = id => document.getElementById(id);
const text = x => typeof x === 'string' ? x : '';
const array = x => Array.isArray(x) ? x : [];
const record = x => x !== null && typeof x === 'object' && !Array.isArray(x);
const entries = x => record(x) ? Object.entries(x) : [];
const idOf = n => text(n?.id?.uuid) || text(n?.noteID) || text(n?.id);
const pathOf = n => array(n?.folderPath || n?.path).filter(x => typeof x === 'string');
const folderName = n => pathOf(n).join(' › ') || text(n?.folder);
const isoDay = d => [d.getFullYear(),String(d.getMonth()+1).padStart(2,'0'),String(d.getDate()).padStart(2,'0')].join('-');
function label(x){return x.title || x.name || folderName(x) || 'Untitled'}
function el(tag,cls,value) {
  const node = document.createElement(tag);
  if (cls) node.className=cls;
  if (value!==undefined) node.textContent=value;
  return node;
}
const symbols = {
  sidebar:'M5 3.5h14a2.5 2.5 0 0 1 2.5 2.5v12a2.5 2.5 0 0 1-2.5 2.5H5A2.5 2.5 0 0 1 2.5 18V6A2.5 2.5 0 0 1 5 3.5ZM9 4v16M5.3 7h.9m-.9 3h.9m-.9 3h.9',
  notes:'M6 2.5h12a2.5 2.5 0 0 1 2.5 2.5v14a2.5 2.5 0 0 1-2.5 2.5H6A2.5 2.5 0 0 1 3.5 19V5A2.5 2.5 0 0 1 6 2.5Zm-2.5 5h17M7 12h10M7 16h7',
  folder:'M2 6a2 2 0 0 1 2-2h5l2.5 2.5H20a2 2 0 0 1 2 2V18a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2ZM2 10h20',
  pin:'M14 2l8 8-2 1-2-1-5 5 .5 3.5-1.5 1.5-8-8 1.5-1.5L9 11l5-5-1-2ZM8 16l-5.5 5.5',
  recent:'M22 12a10 10 0 1 1-20 0 10 10 0 1 1 20 0ZM12 6v6l4 2.5',
  tasks:'M3 6.5l2 2 4-5M12 6.5h9M12 16.5h9M8.2 16.5a2.7 2.7 0 1 1-5.4 0 2.7 2.7 0 1 1 5.4 0Z',
  tag:'M9 3 6 21M18 3l-3 18M3 8h18M2 16h18',
  bookmark:'M5 5a2 2 0 0 1 2-2h10a2 2 0 0 1 2 2v16l-7-5-7 5Z',
  search:'M17.5 10a7.5 7.5 0 1 1-15 0 7.5 7.5 0 1 1 15 0ZM16 16l5.5 5.5',
  filter:'M22 12a10 10 0 1 1-20 0 10 10 0 1 1 20 0ZM6.5 9h11M8.5 12.4h7M10.5 15.8h3',
  at:'M16.5 8.5v6c0 3 5.5 2.4 5.5-3A10 10 0 1 0 17 20.7M16.5 12a4.5 4.5 0 1 0-9 0 4.5 4.5 0 1 0 9 0Z',
  edit:'M13 4H6a3 3 0 0 0-3 3v11a3 3 0 0 0 3 3h11a3 3 0 0 0 3-3v-7M9 15l1-4 9-9 3 3-9 9-4 1ZM17 4l3 3',
  select:'M22 12a10 10 0 1 1-20 0 10 10 0 1 1 20 0ZM7 12l3.5 3.5 7-7',
  check:'M5 12l4.5 4.5L19 7', back:'M15.5 4 7 12l8.5 8', close:'M6 6l12 12M18 6 6 18',
  expand:'M4 10V4h6M4 4l6 6m4 10h6v-6m0 6-6-6', collapse:'M4 4l6 6M4 10h6V4m4 16v-6h6m0 6-6-6',
  refresh:'M19 8a8.5 8.5 0 1 0 .9 6M19 3v5h-5',
  lock:'M6.5 10H18a2 2 0 0 1 2 2v7a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2v-7a2 2 0 0 1 2-2ZM7 10V7a5 5 0 1 1 10 0v3m-5 4v3',
  attachment:'M8.5 13.5l6.8-6.8a2.1 2.1 0 0 1 3 3l-8.8 8.8a4 4 0 0 1-5.7-5.7l9.4-9.4a6 6 0 0 1 8.5 8.5L12 21.5',
  down:'M5 9l7 7 7-7', right:'M9 5l7 7-7 7'
};
function icon(name) {
  const svg=$('symbol').content.firstElementChild.cloneNode(true);
  svg.firstElementChild.setAttribute('d',symbols[name]);
  return svg;
}
function button(title,fn,cls='',symbol) {
  const b=el('button',cls); b.type='button'; b.onclick=fn;
  b.setAttribute('aria-label',title);
  if (symbol) b.append(icon(symbol));
  if (cls.split(' ').includes('icon')) b.title=title;
  else b.append(el('span','clip',title));
  return b;
}
function blank(message,symbol='notes',retry) {
  const box=el('div','blank'); box.append(icon(symbol),el('p','',message));
  if (retry) box.append(button('Try again',retry,'secondary'));
  return box;
}
function notice(message='',bad=false) {
  $('statusText').textContent=message;
  $('statusText').classList.toggle('problem',bad);
  $('status').hidden=!message;
}
function issue(message='') { $('issue').textContent=message; $('issue').hidden=!message }
const sheet=$('sheet'), fields=$('fields'), commands=$('commands'), search=$('search');
let dialogID=0, sending=false, reviewing=false;
function modal(title,write=false) {
  reviewing=write;
  $('sheetTitle').textContent=title;
  fields.replaceChildren(); commands.replaceChildren(); issue();
  if (!sheet.open) sheet.showModal();
  fields.scrollTop=0;
  return ++dialogID;
}
function active(token) { return sheet.open && token===dialogID }
function busy(value) {
  sending=value; $('cancel').disabled=value; fields.inert=value; commands.inert=value;
  sheet.setAttribute('aria-busy',String(value));
}
function close() { if (!sending) sheet.close() }
function field(title,control) { const l=el('label','',title); l.append(control); return l }
function options(list) {
  const select=el('select');
  for (const [key,name] of list) select.add(new Option(name,key));
  return select;
}

// One channel to the embedding host. Bind to the origin that answered initialize;
// sandboxed parents may have an opaque origin. Never use a tool result as a method.
const pending=new Map();
let origin=null, ready=false, ended=false, serial=0, host={}, capabilities={}, input={};
let workspaceReady, sizeObserver, lastSize='';
function post(message) {
  if (!ended && parent!==window) parent.postMessage({jsonrpc:'2.0',...message},origin && origin!=='null' ? origin : '*');
}
function rpc(method,params,id='notes-'+(++serial)) {
  return new Promise((resolve,reject)=>{
    if (ended || (method!=='ui/initialize' && !ready)) return reject(Error('The connection to Notes is closed.'));
    const timer=setTimeout(()=>{
      pending.delete(id); reject(Error('The host did not reply. Check Notes before trying again.'));
    },method==='ui/initialize' ? 10000 : 45000);
    pending.set(id,{resolve,reject,timer}); post({id,method,params});
  });
}
function plainResult(r) {
  const txt=array(r?.content).filter(x=>x?.type==='text').map(x=>text(x.text)).join('\n');
  if (txt) return txt;
  try { return JSON.stringify(r?.structuredContent ?? r,null,2) || 'No result.' }
  catch { return 'The result could not be displayed.' }
}
function unpack(result) {
  const data=result?.structuredContent ?? result;
  if (result?.isError || data?.error) {
    const e=Error(text(data?.error?.message) || text(data?.result?.message) || text(data?.message) || plainResult(result));
    e.code=text(data?.error?.code); throw e;
  }
  if (!record(data)) throw Error('Notes returned an unexpected result.');
  return data;
}
const reads=new Set(['workspace_overview','get_write_policy','list_accounts','list_folders','list_tags','list_notes','search_notes','query_notes','get_note']);
const allowedWrites=['update_note','append_to_note','move_note'];
async function call(name,args={}) {
  if (!reads.has(name)) {
    if (!canWrite(name) || (name!=='save_search' && (!allowedWrites.includes(name) || !text(args.expect_revision)))) {
      throw Error('This change is not allowed.');
    }
  }
  const result=await rpc('tools/call',{name,arguments:args});
  const value=unpack(result);
  if (value.truncated && value.message && !value.summary && !value.notes && !value.hits) throw Error(text(value.message));
  return value;
}
function resize() {
  const rect=$('app').getBoundingClientRect(), height=Math.ceil(rect.height), width=Math.ceil(rect.width);
  if (ready && lastSize!==`${width}x${height}`) {
    lastSize=`${width}x${height}`;
    post({method:'ui/notifications/size-changed',params:{width,height}});
  }
}
function applyHost(changes={}) {
  host={...host,...changes};
  if (['light','dark'].includes(host.theme)) document.documentElement.style.colorScheme=host.theme;
  const full=host.displayMode==='fullscreen';
  const dimensions=host.containerDimensions || {};
  const h=Number.isFinite(dimensions.height) ? dimensions.height : Math.min(680,dimensions.maxHeight || 680);
  $('app').style.height=full ? '100dvh' : Math.max(1,h)+'px';
  $('expand').hidden=!full && !array(host.availableDisplayModes).includes('fullscreen');
  $('expand').replaceChildren(icon(full?'collapse':'expand'));
  $('expand').title=full?'Exit full screen':'Full screen';
  $('expand').setAttribute('aria-label',$('expand').title);
  resize();
}
addEventListener('message',e=>{
  const m=e.data;
  if (ended || e.source!==parent || parent===window || (origin!==null && e.origin!==origin) || !record(m) || m.jsonrpc!=='2.0') return;
  if (!m.method) {
    const request=pending.get(m.id);
    if (!request || (!('result' in m) && !m.error)) return;
    if (m.id==='notescli-init') origin=e.origin;
    pending.delete(m.id); clearTimeout(request.timer);
    if (m.error) request.reject(Object.assign(Error(text(m.error.message)||'The host declined the request.'),{code:m.error.code}));
    else request.resolve(m.result);
    return;
  }
  if (!ready) return;
  const p=m.params || {};
  switch (m.method) {
    case 'ui/notifications/host-context-changed': applyHost(p); break;
    case 'ui/notifications/tool-input': input=record(p.arguments)?p.arguments:{}; break;
    case 'ui/notifications/tool-result': receive(p); break;
    case 'ui/notifications/tool-cancelled': notice('The request was cancelled.'); break;
    case 'ui/resource-teardown':
      post({id:m.id,result:{}}); ended=true; ready=false; sizeObserver?.disconnect();
      for (const task of pending.values()) clearTimeout(task.timer);
      pending.clear(); shares.clear(); sheet.close(); document.body.replaceChildren(); break;
    default: if (m.id!=null) post({id:m.id,error:{code:-32601,message:'Method not found'}});
  }
});
async function initialize() {
  const init=await rpc('ui/initialize',{
    protocolVersion:'2026-01-26',appInfo:{name:'notescli-widget',version:'__NOTESCLI_VERSION__'},
    appCapabilities:{availableDisplayModes:['inline','fullscreen']}
  },'notescli-init');
  if (!record(init) || (init.protocolVersion && init.protocolVersion!=='2026-01-26')) throw Error('This host uses an unsupported version of MCP Apps.');
  ready=true; capabilities=init.hostCapabilities || {};
  post({method:'ui/notifications/initialized',params:{}});
  applyHost(init.hostContext);
  sizeObserver=new ResizeObserver(resize); sizeObserver.observe($('app'));
  refresh();
}

// Workspace and permissions. A missing or incomplete overview never enables writes.
const defaults=()=>({accounts:[],folders:[],tags:{},activity:{},saved:{},tools:[],read_only:true});
let info=defaults(), policy=null, workspaceSeq=0, listSeq=0, noteSeq=0, readOnlyNotice=false;
const canWrite=name=>!readOnlyNotice && info.read_only===false && info.next_offset==null && policy?.read_only===false &&
  (policy.write_folders===null || typeof policy.write_folders==='string') && info.tools.includes(name);
function allowedPath(path) {
  const spec=policy?.write_folders;
  if (spec===null || (typeof spec==='string' && !spec.trim())) return true;
  if (typeof spec!=='string') return false;
  const roots=spec.split(',').map(part=>part.split('>').map(s=>s.trim().normalize().toLowerCase()));
  return roots.every(root=>root.every(Boolean)) && roots.some(root=>root.every((part,i)=>path[i]?.normalize().toLowerCase()===part));
}
function eligible(n) {
  return !!idOf(n) && !n.isLocked && !n.isShared && !n.isDeleted && allowedPath(pathOf(n));
}
function destination(f,n) {
  return !!text(f.id) && !f.isSmartFolder && !f.isRecentlyDeleted && f.id!==n.folderID && allowedPath(pathOf(f));
}
const accountName=id=>text(info.accounts.find(a=>a.id===id)?.name);
const fullPath=(n,account=n.accountID)=>[accountName(account),folderName(n)].filter(Boolean).join(' › ');
function adopt(value) {
  info={...defaults(),...value};
  info.accounts=array(info.accounts).filter(a=>text(a?.id));
  info.folders=array(info.folders).filter(f=>text(f?.id));
  info.tools=array(info.tools).filter(x=>typeof x==='string');
}
function overviewPage(value) {
  return Array.isArray(value?.tools) && Array.isArray(value.accounts) && Array.isArray(value.folders) &&
    record(value.tags) && record(value.saved) && typeof value.read_only==='boolean';
}
async function loadWorkspace() {
  const seq=++workspaceSeq;
  policy=null; updateAccess();
  const [overview,rules]=await Promise.all([
    call('workspace_overview').catch(()=>null),call('get_write_policy').catch(()=>null)
  ]);
  if (seq!==workspaceSeq) return;
  if (overviewPage(overview)) {
    const merged={...overview};
    let offset=0;
    for (let page=1;page<12 && merged.next_offset!=null;page++) {
      if (!Number.isSafeInteger(merged.next_offset) || merged.next_offset<=offset) break;
      offset=merged.next_offset;
      const next=await call('workspace_overview',{offset}).catch(()=>null);
      if (seq!==workspaceSeq) return;
      if (!overviewPage(next)) break;
      for (const k of ['accounts','folders']) merged[k]=array(merged[k]).concat(array(next[k]));
      for (const k of ['saved','tags']) merged[k]={...merged[k],...next[k]};
      if (next.read_only) merged.read_only=true;
      merged.tools=merged.tools.filter(name=>next.tools.includes(name));
      merged.next_offset=next.next_offset;
    }
    adopt(merged);
  } else {
    const [accounts,folders,tags]=await Promise.all(['list_accounts','list_folders','list_tags'].map(name=>call(name).catch(()=>({}))));
    if (seq!==workspaceSeq) return;
    adopt({accounts:accounts.accounts,folders:folders.folders,tags:tags.tags});
  }
  policy=rules; drawNav(); updateAccess();
}
function refresh() {
  readOnlyNotice=false;
  workspaceReady=loadWorkspace();
  loadList(view,false,idOf(current?.summary));
}
const narrow=matchMedia('(max-width:940px)'), phone=matchMedia('(max-width:640px)');
function sidebar(open) {
  $('sidebar').hidden=!open; $('toggle').setAttribute('aria-expanded',String(open));
  $('shade').hidden=!(open && narrow.matches);
  $('reader').inert=$('library').inert=!$('shade').hidden;
  if (open && narrow.matches) $('nav').querySelector('button')?.focus();
}
function screen(name) {
  if (narrow.matches) sidebar(false);
  $('panes').dataset.screen=name;
}
function arrows(container,selector,step=1) {
  container.onkeydown=e=>{
    const buttons=[...container.querySelectorAll(selector)], i=buttons.indexOf(e.target);
    const next={ArrowDown:i+1,ArrowUp:i-1,Home:0,End:buttons.length-1};
    if (step>1) { next.ArrowRight=i+step; next.ArrowLeft=i-step }
    if (i<0 || !Object.hasOwn(next,e.key)) return;
    e.preventDefault(); const target=buttons[Math.max(0,Math.min(buttons.length-1,next[e.key]))];
    if (step>1) { buttons[i].tabIndex=-1; target.tabIndex=0 }
    target.focus();
  };
}
const allNotes={key:'all',title:'All Notes',tool:'list_notes',args:{sort:'modified'}};
const queryView=(query,title='Search Results',key='query')=>({key,title,tool:'query_notes',args:{query}});
let view=allNotes, dragged=null, rows=[], current=null, selectedID='', nextPage=null, selecting=false;
function browse(v) {
  search.value=text(v.args.query); dismissSuggestions(); screen('list');
  notice(); loadList(v);
}
function navItem(v,symbol,count) {
  const b=button(v.title,()=>browse(v),'navItem',symbol);
  b.lastChild.classList.add('grow'); b.title=v.title;
  b.setAttribute('aria-current',String(view.key===v.key));
  if (Number.isFinite(count)) b.append(el('span','sub',count.toLocaleString()));
  return b;
}
function drawNav() {
  const nav=$('nav'), y=nav.scrollTop;
  nav.replaceChildren(navItem(allNotes,'notes',info.total),
    navItem(queryView('pinned:true','Pinned','pinned'),'pin'),
    navItem({key:'recent',title:'Recent',tool:'list_notes',args:{sort:'modified',since:'7d'}},'recent'),
    navItem(queryView('checklist:open','Open Checklists','open'),'tasks'));
  if (info.next_offset!=null) nav.append(el('p','section','Some folders, tags or searches are missing. Refresh to recheck access.'));
  const groups=new Map(info.accounts.map(a=>[a.id,[]]));
  for (const f of info.folders) {
    if (f.isSmartFolder || f.isRecentlyDeleted) continue;
    if (!groups.has(f.accountID)) groups.set(f.accountID,[]);
    groups.get(f.accountID).push(f);
  }
  for (const [id,folders] of groups) {
    const name=accountName(id)||'Folders', header=el('div','section row');
    const b=button(name,()=>browse({key:'account:'+id,title:name,tool:'list_notes',args:{account:id}}),'grow');
    header.append(b); nav.append(header);
    folders.sort((a,b)=>folderName(a).localeCompare(folderName(b)));
    for (const f of folders) {
      const item=navItem({key:'folder:'+f.id,title:label(f),tool:'list_notes',args:{folder:f.id}},'folder',f.noteCount);
      item.style.paddingLeft=(.58+Math.min(4,Math.max(0,pathOf(f).length-1))*.78)+'rem';
      item.title=fullPath(f);
      item.ondragover=e=>{
        if (!dragged || !canWrite('move_note') || !destination(f,dragged)) return;
        e.preventDefault(); e.dataTransfer.dropEffect='move'; item.classList.add('drop');
      };
      item.ondragleave=()=>item.classList.remove('drop');
      item.ondrop=e=>{
        e.preventDefault(); item.classList.remove('drop');
        const n=dragged; dragged=null;
        if (n && canWrite('move_note') && destination(f,n)) proposeMove(n,f);
      };
      nav.append(item);
    }
  }
  const saved=entries(info.saved).filter(([,q])=>text(q));
  if (saved.length) nav.append(el('div','section','Saved Searches'));
  for (const [name,query] of saved) {
    const line=el('div','row'), b=navItem(queryView(query,name,'saved:'+name),'bookmark');
    b.classList.add('grow'); b.title=query; line.append(b);
    if (canWrite('save_search')) line.append(button('Remove '+name,()=>saveSearch(name,query),'icon muted','close'));
    nav.append(line);
  }
  const tags=entries(info.tags).sort((a,b)=>b[1]-a[1]);
  if (tags.length) {
    const box=el('div','tags'); nav.append(el('div','section','Tags'),box);
    for (const [name,count] of tags) {
      const tag=name.replace(/^#/,'');
      const b=button('#'+tag,()=>browse(queryView(predicate('tag',tag),'#'+tag,'tag:'+tag)));
      b.title=`#${tag} (${count})`; b.setAttribute('aria-current',String(view.key==='tag:'+tag)); box.append(b);
    }
  }
  nav.scrollTop=y; drawHeat();
}
let heatPage=0;
function drawHeat() {
  const activity=$('activity'); activity.hidden=!entries(info.activity).length;
  if (activity.hidden) return;
  const heat=el('div','heat'), label=el('div','sub clip'); label.id='heatLabel';
  const today=new Date(), earliest=new Date(today), day=new Date(today);
  earliest.setDate(today.getDate()-365);
  day.setDate(day.getDate()-119-(day.getDay()+6)%7-heatPage*126);
  const end=new Date(day); end.setDate(day.getDate()+125);
  const title=el('div','section row'); title.append(el('span','grow','Activity'));
  for (const [name,step,symbol] of [['Earlier dates',1,'back'],['Later dates',-1,'right']]) {
    const b=button(name,()=>{ heatPage+=step; drawHeat(); $('activity').querySelector('button:not(:disabled)')?.focus() },'icon',symbol);
    b.disabled=step===1?day<=earliest:!heatPage; title.append(b);
  }
  if (day<earliest) day.setTime(earliest.getTime());
  const start=day.toLocaleDateString(undefined,{month:'short',day:'numeric'});
  const range=`${start} to ${heatPage?end.toLocaleDateString(undefined,{month:'short',day:'numeric'}):'today'}`;
  label.textContent=range;
  for (;day<=today && day<=end;day.setDate(day.getDate()+1)) {
    const key=isoDay(day), count=Number(info.activity[key])||0;
    const name=day.toLocaleDateString(undefined,{month:'short',day:'numeric'});
    const title=`${name}: ${count} ${count===1?'note':'notes'}`;
    const cell=el('button'); cell.setAttribute('aria-label',title); cell.title=title;
    cell.dataset.level=count>=8?4:count>=4?3:count>=2?2:count?1:0;
    cell.tabIndex=(key===isoDay(today) || key===isoDay(end))?0:-1;
    cell.onfocus=cell.onpointerenter=()=>label.textContent=title;
    cell.onblur=cell.onpointerleave=()=>label.textContent=range;
    cell.onclick=()=>browse(queryView('modified:'+key,name,'day:'+key));
    heat.append(cell);
  }
  arrows(heat,'button',7);
  activity.replaceChildren(title,heat,label);
}

// Search and note list.
const filters=[['Pinned','pinned:true','pin'],['Open checklists','checklist:open','tasks'],['Modified yesterday','modified:yesterday','recent'],
  ['More than 250 words','words:>250','notes'],['Modified today','modified:today','recent'],['Locked','locked:true','lock'],
  ['With images','has:image','attachment'],['With PDFs','has:pdf','attachment'],['Completed checklists','checklist:complete','tasks']];
function predicate(kind,value) {
  const v=value.replaceAll('"',' ').trim();
  return kind+':'+(/[\s()]/.test(v)?'"'+v+'"':v);
}
function submitSearch(query=search.value) {
  const q=query.trim(); browse(q?queryView(q):allNotes); search.blur();
}
const suggestions=$('suggestions');
let choices=[], highlight=-1;
function dismissSuggestions() {
  suggestions.hidden=true; search.setAttribute('aria-expanded','false');
  search.removeAttribute('aria-activedescendant'); choices=[]; highlight=-1;
}
function suggest() {
  dismissSuggestions(); suggestions.replaceChildren();
  const value=search.value, tail=value.match(/(?:^|[\s(])((?:folder:|tag:|#)?(?:"[^"]*|[^\s()]*))$/i)?.[1] || '';
  const prefix=value.slice(0,value.length-tail.length);
  const part=tail.toLowerCase().replace(/^(?:tag:|folder:|#)"?/,'');
  function add(name,token,symbol) {
    if (choices.length>8) return;
    const idx=choices.length, option=el('div','choice');
    option.id='option'+idx; option.setAttribute('role','option'); option.setAttribute('aria-selected','false');
    option.append(icon(symbol),el('span','clip grow',name));
    if (symbol!=='search') option.append(el('span','sub clip',token));
    choices.push(()=>submitSearch(token));
    option.onpointerdown=e=>e.preventDefault(); option.onclick=choices[idx]; suggestions.append(option);
  }
  if (value.trim()) add('Search for “'+value.trim()+'”',value,'search');
  if (!/^(tag:|#)/i.test(tail)) {
    let count=0;
    for (const f of info.folders) {
      if (f.isRecentlyDeleted || f.isSmartFolder || !folderName(f).toLowerCase().includes(part)) continue;
      add(folderName(f),prefix+predicate('folder',pathOf(f).join(' > ')||f.name),'folder');
      if (++count===3) break;
    }
  }
  if (!/^folder:/i.test(tail)) {
    let count=0;
    for (const [tag] of entries(info.tags)) {
      if (!tag.toLowerCase().includes(part)) continue;
      add('#'+tag.replace(/^#/,''),prefix+predicate('tag',tag.replace(/^#/,'')),'tag');
      if (++count===3) break;
    }
  }
  if (!/^(folder:|tag:|#)/i.test(tail)) for (const [name,token,symbol] of filters) {
    if ((name+' '+token).toLowerCase().includes(part)) add(name,prefix+token,symbol);
  }
  search.setAttribute('aria-expanded',String(!!choices.length)); suggestions.hidden=!choices.length;
}
search.oninput=()=>{ if (!search.value) browse(allNotes); else suggest() };
search.onfocus=suggest;
search.onblur=dismissSuggestions;
search.onkeydown=e=>{
  if (e.isComposing) return;
  if (e.key==='Escape' && !suggestions.hidden) { e.preventDefault(); e.stopPropagation(); dismissSuggestions(); return }
  if (e.key==='Enter') { e.preventDefault(); if (choices[highlight]) choices[highlight](); else submitSearch(); return }
  if (!['ArrowDown','ArrowUp'].includes(e.key)) return;
  e.preventDefault(); if (suggestions.hidden) suggest();
  if (!choices.length) return;
  highlight=highlight<0 && e.key==='ArrowUp'?choices.length-1:(highlight+(e.key==='ArrowDown'?1:-1)+choices.length)%choices.length;
  for (const [i,c] of [...suggestions.children].entries()) c.setAttribute('aria-selected',String(i===highlight));
  search.setAttribute('aria-activedescendant','option'+highlight);
  suggestions.children[highlight].scrollIntoView({block:'nearest'});
};
function showFilters() {
  modal('Search filters');
  const q=el('input'); q.value=search.value; q.placeholder='Search all notes'; q.spellcheck=false;
  const box=el('div','filters');
  function append(term) { if (term) q.value=q.value.trim()?`(${q.value.trim()}) AND ${term}`:term }
  for (const [name,term] of filters) box.append(button(name,()=>append(term),'secondary'));
  fields.append(field('Search',q),box);
  const fs=info.folders.filter(f=>!f.isRecentlyDeleted && !f.isSmartFolder);
  const tags=entries(info.tags);
  if (fs.length) {
    const select=options([['','Choose a folder'],...fs.map(f=>[f.id,fullPath(f)])]);
    select.onchange=()=>{ const f=fs.find(f=>f.id===select.value); if (f) append(predicate('folder',pathOf(f).join(' > ') || f.name)); select.value='' };
    fields.append(field('Folder',select));
  }
  if (tags.length) {
    const select=options([['','Choose a tag'],...tags.map(([t])=>[t,'#'+t.replace(/^#/,'')])]);
    select.onchange=()=>{ if (select.value) append(predicate('tag',select.value.replace(/^#/,''))); select.value='' };
    fields.append(field('Tag',select));
  }
  fields.append(el('p','sub','Combine terms with AND, OR or NOT. Use quotes to search for a phrase.'));
  const run=()=>{ close(); submitSearch(q.value) };
  commands.append(button('Clear',()=>{ q.value=''; q.focus() }),button('Search',run,'primary'));
  q.onkeydown=e=>{ if (e.key==='Enter' && !e.isComposing) run() }; q.focus();
}
function saveSearch(name='',query=view.args.query) {
  if (!canWrite('save_search') || !text(query)) return;
  modal(name?'Remove saved search?':'Save search',true);
  const input=el('input'); input.maxLength=100; input.placeholder='Search name';
  fields.append(name?el('h3','',name):field('Name',input),el('p','proposal',query));
  if (name) fields.append(el('p','muted','The notes in this search will stay in their folders.'));
  const save=button(name?'Remove search':'Save search',async()=>{
    const key=name || input.value.trim();
    if (!key || sending || !canWrite('save_search')) return;
    if (!name && Object.hasOwn(info.saved,key)) { issue('Choose a different name. This search already exists.'); return }
    busy(true); issue();
    try {
      const result=await call('save_search',name?{name,remove:true}:{name:key,query});
      if (result.dry_run || !record(result.saved) || (name?Object.hasOwn(result.saved,key):result.saved[key]!==query)) {
        throw Error('Check your saved searches. Notes did not confirm the change.');
      }
      info.saved=result.saved; drawNav(); sheet.close(); notice(name?'Search removed.':'Search saved.');
    } catch (e) { issue(e.message) } finally { busy(false) }
  },name?'secondary problem':'primary');
  save.disabled=!name;
  input.oninput=()=>{ issue(); save.disabled=!input.value.trim() };
  commands.append(button('Cancel',close),save); if (!name) input.focus();
}
function dateInfo(value) {
  const d=new Date(value || ''), today=new Date(), yesterday=new Date(); yesterday.setDate(today.getDate()-1);
  if (!Number.isFinite(d.getTime())) return {group:'Earlier',short:'',full:''};
  const isToday=isoDay(d)===isoDay(today), prev=isoDay(d)===isoDay(yesterday);
  const group=isToday?'Today':prev?'Yesterday':d.toLocaleDateString(undefined,{month:'long',year:'numeric'});
  const short=isToday?d.toLocaleTimeString(undefined,{hour:'numeric',minute:'2-digit'}):d.toLocaleDateString(undefined,{month:'short',day:'numeric'});
  return {group,short,full:d.toLocaleString(undefined,{dateStyle:'long',timeStyle:'short'})};
}
function noteRow(x) {
  const b=el('button','noteRow'), title=el('span','title clip grow'), top=el('span','row');
  title.textContent=label(x); top.append(title);
  if (x.isLocked) top.append(icon('lock'));
  if (x.isPinned || view.key==='pinned') { const pin=icon('pin'); pin.classList.add('pin'); top.append(pin) }
  const summary=el('span','row'), snippet=el('span','muted clip');
  if (x.isLocked) snippet.textContent='Locked note';
  else if (x.snippet) snippet.textContent=String(x.snippet);
  else snippet.textContent='No additional text';
  const when=dateInfo(x.modified);
  if (when.short) summary.append(el('span','date',when.short));
  summary.append(snippet); b.append(top,summary);
  if (folderName(x)) {
    const location=el('span','location muted row');
    location.append(icon('folder'),el('span','clip grow',folderName(x)));
    if (x.hasChecklist) location.append(icon('tasks'));
    if (x.attachmentCount>0) location.append(icon('attachment'));
    b.append(location);
  }
  b.dataset.id=idOf(x); b.title=label(x); b.setAttribute('aria-current',String(selectedID===idOf(x)));
  b.onclick=()=>openNote(x,true);
  b.ondragstart=e=>{
    if (!b.draggable || !canWrite('move_note')) { e.preventDefault(); return }
    dragged=x; e.dataTransfer.effectAllowed='move'; e.dataTransfer.setData('application/x-notescli','move');
  };
  b.ondragend=()=>{ dragged=null; for (const node of $('nav').querySelectorAll('.drop')) node.classList.remove('drop') };
  return b;
}
function listAppearance() {
  const buttons=$('notes').querySelectorAll('.noteRow');
  for (const [i,b] of buttons.entries()) {
    b.setAttribute('aria-current',String(b.dataset.id===selectedID));
    b.draggable=canWrite('move_note') && eligible(rows[i]);
  }
  $('save').hidden=!(canWrite('save_search') && view.tool==='query_notes' && text(view.args.query) && !view.key.startsWith('saved:'));
  if (view.key==='all' && Number.isFinite(info.total)) $('count').textContent=info.total.toLocaleString();
}
function showList(data,append=false,preferred='',autoOpen=true) {
  const items=data.hits || data.notes;
  if (!Array.isArray(items)) throw Error(text(data.message)||'Notes did not return a list.');
  const seen=new Set(append?rows.map(idOf):[]);
  const fresh=items.map(n=>n?.summary||n).filter(n=>{
    const id=idOf(n); if (!id || seen.has(id)) return false;
    seen.add(id); return true;
  });
  rows=append?rows.concat(fresh):fresh;
  const grouped=view.tool==='list_notes';
  if (grouped && view.args.sort==='modified' && view.key==='all') rows.sort((a,b)=>Number(!!b.isPinned)-Number(!!a.isPinned));
  const list=$('notes'), y=append?list.scrollTop:0;
  list.replaceChildren(); let lastGroup='';
  for (const n of rows) {
    const group=n.isPinned && view.key==='all'?'Pinned':dateInfo(n.modified).group;
    if (grouped && group!==lastGroup) list.append(el('h2','group',group));
    lastGroup=group; list.append(noteRow(n));
  }
  if (!rows.length) list.append(blank(view.tool==='query_notes'?'No notes match your search.':'No notes here.','notes'));
  list.scrollTop=y;
  nextPage=text(data.next_cursor) && data.next_cursor!==nextPage ? data.next_cursor : null;
  $('more').hidden=!nextPage; $('more').disabled=false;
  const c=data.coverage || {}, warnings=[];
  if (c.usedTypoFallback) warnings.push('Showing close matches.');
  if (c.lockedBodies || c.unavailableBodies) warnings.push(`${c.indexedNotes} indexed. Bodies skipped: ${c.lockedBodies||0} locked, ${c.unavailableBodies||0} unavailable.`);
  $('coverage').hidden=!warnings.length; $('coverage').textContent=warnings.join(' ');
  $('count').textContent=c.matchingNotes ?? (nextPage?rows.length+'+':rows.length);
  listAppearance();
  if (!append && !selectedID && autoOpen) {
    const first=rows.find(n=>idOf(n)===preferred)||rows[0];
    if (first && (!phone.matches || $('panes').dataset.screen==='note')) openNote(first);
    else clearNote(rows.length?'Choose a note.':'No note selected.');
  }
}
function beginList(v) {
  view=v; rows=[]; nextPage=null; clearNote('Choose a note.');
  $('listTitle').textContent=v.title; $('listTitle').title=v.title; $('count').textContent='';
  $('more').hidden=$('coverage').hidden=true; $('notes').replaceChildren(blank('Loading notes…'));
  drawNav(); listAppearance();
}
async function loadList(v,append=false,preferred='') {
  const seq=++listSeq;
  if (!append) beginList(v); else $('more').disabled=true;
  const previousNote=noteSeq;
  const args={...v.args,limit:24}; if (append) args.cursor=nextPage;
  try {
    let data;
    try { data=await call(v.tool,args) }
    catch (error) {
      if (v.tool!=='query_notes' || ![-32601,-32602].includes(error.code) || append) throw error;
      if (v.key==='pinned') v={...v,tool:'list_notes',args:{pinned:true}};
      else if (!v.args.query.includes(':')) v={...v,tool:'search_notes'};
      else throw error;
      if (seq!==listSeq) return;
      view=v; data=await call(v.tool,{...v.args,limit:24});
    }
    if (seq===listSeq) showList(data,append,preferred,previousNote===noteSeq);
  } catch (error) {
    if (seq!==listSeq) return;
    if (append) { $('more').disabled=false; notice(error.message,true) }
    else $('notes').replaceChildren(blank(error.message,'search',()=>loadList(v)));
  }
}

// Reader.
function clearNote(message) {
  noteSeq++; selectedID=''; current=null; selecting=false;
  $('tools').replaceChildren(); $('location').replaceChildren(); $('selection').hidden=true;
  $('page').replaceChildren(blank(message));
}
const reference=n=>'id:'+idOf(n);
async function readNote(n,offset=0,attachments=true) {
  const page=await call('get_note',{ref:reference(n),format:'markdown',offset,limit:16000,attachments});
  if (idOf(page.summary)!==idOf(n) || typeof page.body!=='string' || page.offset!==offset || page.format!=='markdown' ||
      (page.next_offset!=null && (!Number.isSafeInteger(page.next_offset) || page.next_offset<=offset || page.next_offset>offset+page.body.length))) {
    throw Error('Notes returned a different note or page. Refresh the note.');
  }
  return page;
}
async function openNote(n,reveal=false) {
  clearNote('Loading note…'); const seq=noteSeq;
  selectedID=idOf(n); listAppearance();
  if (reveal) { screen('note'); if (phone.matches) $('listBack').focus() }
  try {
    const result=n.isLocked?{summary:n,body:''}:await readNote(n);
    if (seq===noteSeq) displayNote(result);
  } catch (error) {
    if (seq===noteSeq) $('page').replaceChildren(blank(error.message,'notes',()=>openNote(n)));
  }
}
function partial(doc) { return doc.truncated!==false || doc.next_offset!=null || doc.offset!==0 || doc.incomplete===true }
const isMarkdown=doc=>!doc.format || doc.format==='markdown';
const locked=doc=>!!doc.summary.isLocked || doc.body==='[Locked note]';
function writable(doc,tool) {
  if (!doc || !canWrite(tool) || !eligible(doc.summary) || !text(doc.revision) || locked(doc)) return false;
  if (tool==='move_note') return true;
  if (!isMarkdown(doc) || partial(doc)) return false;
  return tool==='append_to_note' || (tool==='update_note' && !doc.has_attachments && !doc.summary.attachmentCount && !doc.body.includes('\ufffc'));
}
async function moreBody(doc,b) {
  b.disabled=true;
  try {
    const extra=await readNote(doc.summary,doc.next_offset,doc.attachments!==false);
    if (doc!==current) return;
    if (extra.revision!==doc.revision || locked(extra) || (extra.next_offset!=null && extra.next_offset<=doc.next_offset)) {
      throw Error('The note changed while loading. Refresh to read the latest version.');
    }
    displayNote({...doc,body:doc.body+extra.body,summary:extra.summary,truncated:extra.truncated,next_offset:extra.next_offset},true);
  } catch (error) { if (doc===current) { b.disabled=false; notice(error.message,true) } }
}

// Markdown tokens become fixed DOM elements. Links and images are inert text;
// neither note data nor tool output is ever parsed by the browser as markup.
function inline(node,source) {
  const tokens=/\\([\\`*_{}[\]()#+.!|>-])|`([^`]+)`|\*\*([^*]+)\*\*|~~([^~]+)~~|\*([^*]+)\*|_([^_]+)_|!?\[([^\]\n]{1,512})\]\(([^)\n]{1,2048})\)/g;
  let end=0;
  for (const m of source.matchAll(tokens)) {
    node.append(source.slice(end,m.index)); end=m.index+m[0].length;
    if (m[1]) node.append(m[1]);
    else if (m[7]) node.append(el('span','link',m[7]));
    else node.append(el(m[2]?'code':m[3]?'strong':m[4]?'del':'em','',m[2]||m[3]||m[4]||m[5]||m[6]));
  }
  node.append(source.slice(end));
}
function cells(line) {
  return line.trim().replace(/^\||\|$/g,'').split(/(?<!\\)\|/).map(c=>c.trim().replaceAll('\\|','|').replaceAll('<br>','\n'));
}
function markdown(doc,article) {
  const lines=doc.body.replace(/\r\n?/g,'\n').split('\n');
  let i=0;
  if (lines[0]?.replace(/^#\s+/,'').trim()===label(doc.summary)) i++;
  while (i<lines.length) {
    const start=i, raw=lines[i++], line=raw.trim();
    if (!line) continue;
    const block=document.createElement('div'), content=el('div');
    block.className='block'; block.append(content);
    let selected='', match;
    if ((match=line.match(/^(`{3,}|~{3,})/))) {
      const fence=match[1], from=i;
      while (i<lines.length && !lines[i].trim().startsWith(fence)) i++;
      content.append(el('pre','code',lines.slice(from,i).join('\n'))); i++;
    } else if (line.includes('|') && lines[i]?.includes('|') && cells(lines[i]).every(c=>/^:?-{3,}:?$/.test(c))) {
      const wrap=el('div','tableWrap'), table=el('table');
      wrap.tabIndex=0; wrap.setAttribute('aria-label','Table');
      const row=(value,head)=>{
        const tr=el('tr');
        for (const valueCell of cells(value)) {
          const cell=el(head?'th':'td'); inline(cell,valueCell); tr.append(cell);
        }
        table.append(tr); selected+=(selected?'\n':'')+[...tr.cells].map(c=>c.textContent).join(' | ');
      };
      row(line,true); i++;
      while (i<lines.length && lines[i].includes('|')) row(lines[i++],false);
      wrap.append(table); content.append(wrap);
    } else if ((match=line.match(/^(-|\*|\+) \[([ xX])\]\s*(.*)$/))) {
      const done=match[2]!==' ', labelNode=el('span'); inline(labelNode,match[3]);
      content.className='check'+(done?' done':'');
      const circle=button((done?'Mark incomplete: ':'Mark complete: ')+labelNode.textContent,()=>{
        if (doc!==current || selecting || !writable(doc,'update_note')) return;
        const changed=lines.slice(); changed[start]=raw.replace(/\[[ xX]\]/,done?'[ ]':'[x]');
        editNote(doc,'update_note',changed.join('\n'));
      },'icon circle','check');
      circle.setAttribute('role','checkbox'); circle.setAttribute('aria-checked',String(done));
      content.append(circle,labelNode); selected=(done?'[x] ':'[ ] ')+labelNode.textContent;
      block.classList.add('compact');
    } else if ((match=line.match(/^(#{1,6})\s+(.+)$/))) {
      const heading=el('h'+Math.min(4,match[1].length+1));
      inline(heading,match[2]); content.append(heading); block.classList.add('heading');
    } else if ((match=line.match(/^>\s?(.*)$/))) {
      const q=el('blockquote'); inline(q,match[1]); content.append(q);
    } else if ((match=line.match(/^([-*+]|\d+[.)])\s+(.*)$/))) {
      const item=el('span'); inline(item,match[2]); content.className='check';
      content.append(el('span','',match[1].length===1?'•':match[1]),item); block.classList.add('compact');
      selected=match[1]+' '+item.textContent;
    } else inline(content,line);
    if (block.classList.contains('compact')) content.style.paddingInlineStart=Math.min(5,Math.floor((raw.length-raw.trimStart().length)/2))+'rem';
    const key=JSON.stringify([idOf(doc.summary),doc.revision,start]);
    const paragraph=selected||content.textContent;
    const pick=el('input'); pick.type='checkbox'; pick.checked=shares.has(key);
    pick.setAttribute('aria-label','Select paragraph: '+paragraph.slice(0,96));
    pick.onchange=()=>{
      if (!selecting || current!==doc) return;
      if (pick.checked) shares.set(key,{title:label(doc.summary),body:paragraph}); else shares.delete(key);
      block.classList.toggle('chosen',pick.checked); shareCount();
    };
    block.onclick=e=>{ if (selecting && e.target!==pick && !window.getSelection()?.toString()) pick.click() };
    block.classList.toggle('chosen',pick.checked); block.prepend(pick); article.append(block);
  }
}
function displayNote(doc,preserveScroll=false) {
  const y=preserveScroll?$('page').scrollTop:0;
  current=doc; selectedID=idOf(doc.summary);
  if (!preserveScroll) selecting=false;
  const n=doc.summary, article=el('article'); article.id='document';
  const stamp=el('div','sub',dateInfo(n.modified).full); stamp.id='stamp';
  article.append(stamp,el('h1','',label(n)));
  if (locked(doc)) article.append(blank('This note is locked or its text is unavailable.','lock'));
  else if (!isMarkdown(doc)) article.append(el('pre','raw',doc.body));
  else markdown(doc,article);
  if (!locked(doc) && partial(doc)) {
    const banner=el('div','blank');
    banner.append(el('p','','Only part of this note is loaded.'));
    if (isMarkdown(doc) && Number.isSafeInteger(doc.next_offset) && doc.next_offset>(doc.offset??0) && text(doc.revision)) {
      banner.append(button('Load more text',e=>moreBody(doc,e.currentTarget),'secondary'));
    } else banner.append(button('Open full note',()=>openNote(n),'secondary'));
    article.append(banner);
  }
  $('page').replaceChildren(article); $('page').scrollTop=y; updateAccess();
}
function updateAccess() {
  listAppearance();
  const doc=current; if (!doc) return;
  const n=doc.summary, actions=$('tools'), location=$('location');
  location.replaceChildren(icon('folder'),el('span','clip',folderName(n)||'Notes')); location.title=fullPath(n);
  const replace=writable(doc,'update_note'), append=writable(doc,'append_to_note'), move=writable(doc,'move_note');
  actions.replaceChildren();
  if (!replace && !append && !move) {
    const message=el('span','sub clip','Read only');
    message.title=n.isShared?'Shared notes can only be read here.':!allowedPath(pathOf(n))?'Changes are not allowed in this folder.':'Changes are unavailable for this note.';
    actions.append(message);
  }
  if (!locked(doc) && isMarkdown(doc) && $('document')?.querySelector('.block')) {
    const pick=button(selecting?'Done':'Select',()=>{
      selecting=!selecting; updateAccess(); $('pick')?.focus();
    },'','select');
    pick.id='pick'; pick.setAttribute('aria-pressed',String(selecting)); actions.append(pick);
  }
  if (move && !selecting) actions.append(button('Move',()=>moveDialog(n),'','folder'));
  if ((replace || append) && !selecting) actions.append(button(replace?'Edit':'Append',()=>editNote(doc,replace?'update_note':'append_to_note'),'','edit'));
  $('document')?.classList.toggle('picking',selecting);
  for (const box of $('page').querySelectorAll('.block>input')) box.hidden=!selecting;
  for (const circle of $('page').querySelectorAll('.circle')) {
    circle.disabled=!replace || selecting;
    if (selecting) circle.style.pointerEvents='none'; else circle.style.removeProperty('pointer-events');
  }
  shareCount();
}

// Sharing.
// No model context updates on focus, navigation, or selection. Only the button in
// the review dialog sends the displayed text. Whole notes omit attachment paths.
const shares=new Map();
let hasContext=false;
function resetShares() {
  shares.clear();
  for (const box of $('page').querySelectorAll('.block>input')) {
    box.checked=false; box.parentNode.classList.remove('chosen');
  }
  shareCount();
}
function shareCount() {
  $('amount').textContent=shares.size; $('amount').hidden=!shares.size;
  const bar=$('selection'); bar.hidden=!selecting;
  bar.replaceChildren(el('span','grow',shares.size?`${shares.size} selected`:'Select paragraphs to share.'));
  if (shares.size) bar.append(button('Clear',resetShares),button('Review',shareDialog,'primary'));
}
function shareDialog() {
  const token=modal('Share with chat');
  const mention=el('input'), results=el('div','results scroll'), parts=el('div'), prompt=el('textarea');
  mention.type='search'; mention.autocomplete='off'; mention.placeholder='@ Search by title';
  prompt.placeholder='What would you like to ask?'; prompt.style.minHeight='4rem'; prompt.style.height='4rem';
  const noteHint=el('p','muted','Use Select in a note to choose paragraphs, or add a whole note by title.');
  fields.append(field('Add a note',mention),results,noteHint,parts,field('Message (optional)',prompt));
  let attempt=0, timer;
  const supportsMessage=capabilities.message!==false && (capabilities.message || !capabilities.updateModelContext);
  const send=button('Send to chat',()=>deliver(false),'primary');
  const context=button('Add to context',()=>deliver(true),'secondary');
  const clear=button('Clear context',()=>deliver(true,true));
  if (capabilities.updateModelContext) {
    fields.append(el('p','sub','Adding to context replaces the notes the chat can use on your next message.'));
    if (hasContext) commands.append(clear);
    commands.append(context);
  }
  if (supportsMessage) commands.append(send);
  else if (!capabilities.updateModelContext) issue('This host does not support sharing.');
  function draw() {
    parts.replaceChildren();
    for (const [key,part] of shares) {
      const section=el('div','part'), header=el('div','row');
      header.append(el('b','grow clip',part.title),button('Remove '+part.title,()=>{
        shares.delete(key); if (current) displayNote(current,true); shareCount(); draw();
      },'icon','close'));
      section.append(header,el('div','proposal',part.body)); parts.append(section);
    }
    noteHint.hidden=!!shares.size;
    send.disabled=context.disabled=!shares.size;
    shareCount();
  }
  async function deliver(toContext,clearOnly=false) {
    if (!active(token) || sending || (!shares.size && !clearOnly)) return;
    const notes=[...shares.values()].map(part=>`@${part.title}\n${part.body}`).join('\n\n');
    const value=[prompt.value.trim(),'Quoted from Apple Notes:',notes].filter(Boolean).join('\n\n');
    if (!clearOnly && value.length>32000) { issue('Select fewer paragraphs or notes to share up to 32,000 characters.'); return }
    const content=clearOnly?[]:[{type:'text',text:value}];
    busy(true); issue();
    try {
      const reply=await (toContext?rpc('ui/update-model-context',{content}):rpc('ui/message',{role:'user',content}));
      if (reply?.isError) throw Error('The host declined the request.');
      if (toContext) hasContext=!clearOnly;
      if (!clearOnly) { selecting=false; resetShares(); updateAccess() }
      sheet.close(); notice(clearOnly?'Context cleared.':toContext?'Selection added to chat context.':'Selection sent to chat.');
    } catch (error) { issue(error.message) } finally { busy(false) }
  }
  async function attach(n) {
    const seq=++attempt; clearTimeout(timer); issue();
    results.replaceChildren(el('p','sub','Loading note…'));
    try {
      const doc=await readNote(n,0,false);
      if (seq!==attempt || !active(token) || sending) return;
      if (locked(doc)) throw Error('This note is locked.');
      if (partial(doc)) throw Error('This note is too long to add in full. Open it and select paragraphs.');
      shares.set('note:'+idOf(n),{title:label(doc.summary),body:doc.body});
      mention.value=''; results.replaceChildren(); draw();
    } catch (error) { if (seq===attempt && active(token)) { results.replaceChildren(); issue(error.message) } }
  }
  function matches(items) {
    results.replaceChildren();
    const seen=new Set();
    for (const n of items) {
      const id=idOf(n);
      if (!id || n.isLocked || seen.has(id) || shares.has('note:'+id)) continue;
      seen.add(id);
      const b=button(label(n),()=>attach(n),'','notes'); b.lastChild.classList.add('grow');
      b.append(el('span','sub clip',folderName(n))); results.append(b);
      if (seen.size===5) break;
    }
    if (!seen.size) results.append(el('p','sub','No matching notes.'));
  }
  mention.oninput=()=>{
    const q=mention.value.trim().replace(/^@\s*/,''); clearTimeout(timer); issue(); const seq=++attempt;
    if (!q) { matches([current?.summary,...rows]); return }
    results.replaceChildren(el('p','sub','Searching…'));
    timer=setTimeout(async()=>{
      if (!active(token)) return;
      try {
        const page=await call('query_notes',{query:predicate('title',q),limit:8});
        if (seq===attempt && active(token)) matches(array(page.hits));
      } catch (e) { if (seq===attempt && active(token)) { results.replaceChildren(); issue(e.message) } }
    },240);
  };
  mention.onkeydown=e=>{ if (e.key==='ArrowDown') { e.preventDefault(); results.querySelector('button')?.focus() } };
  arrows(results,'button'); draw();
  if (!shares.size) { matches([current?.summary,...rows]); mention.focus() } else prompt.focus();
}

// Change review.
// Trim identical ends before aligning words. Bound the matrix even if the user
// pastes a large replacement; show the entire changed span in that case.
function wordDiff(before,after) {
  const split=s=>s.match(/[\p{L}\p{N}\p{M}_]+|\s+|[^\s]/gu)||[];
  const a=split(before), b=split(after), diff=el('div','diff');
  let start=0, endA=a.length, endB=b.length;
  while (start<endA && start<endB && a[start]===b[start]) start++;
  while (endA>start && endB>start && a[endA-1]===b[endB-1]) { endA--; endB-- }
  diff.append(a.slice(0,start).join(''));
  const m=endA-start, n=endB-start;
  if (!m || !n || m*n>600000) {
    if (m) diff.append(el('del','',a.slice(start,endA).join('')));
    if (n) diff.append(el('ins','',b.slice(start,endB).join('')));
  } else {
    const stride=n+1, lengths=new Uint32Array((m+1)*stride);
    for (let i=m-1;i>=0;i--) for (let j=n-1;j>=0;j--) {
      const k=i*stride+j;
      lengths[k]=a[start+i]===b[start+j]?1+lengths[k+stride+1]:Math.max(lengths[k+stride],lengths[k+1]);
    }
    let i=0,j=0,kind='',chunk='';
    function flush() { if (chunk) diff.append(kind?el(kind,'',chunk):chunk); chunk='' }
    while (i<m || j<n) {
      const k=i*stride+j;
      const op=i<m && j<n && a[start+i]===b[start+j]?'':i<m && (j===n || lengths[k+stride]>=lengths[k+1])?'del':'ins';
      if (op!==kind) { flush(); kind=op }
      chunk+=op==='ins'?b[start+j]:a[start+i];
      if (op!=='del') j++; if (op!=='ins') i++;
    }
    flush();
  }
  diff.append(a.slice(endA).join(''));
  return diff;
}
function afterEdit(tool,before,body) {
  if (tool!=='append_to_note') return body;
  const separator=!before || before.endsWith('\n') || !body?'':'\n';
  return before+separator+body;
}
function target(n) {
  const details=el('div'); details.append(el('h3','',label(n)),el('p','sub',fullPath(n)));
  return details;
}
function changeError(error,doc,commit=false) {
  if (error.code==='stale_folder') {
    issue('The destination folder changed. Refresh the folders and review the move again.');
    commands.replaceChildren(button('Close',close),button('Refresh folders',()=>{ close(); workspaceReady=loadWorkspace() },'secondary'));
    return;
  }
  const stale=error.code==='stale_note' || /stale|revision|note (has )?changed/i.test(error.message);
  issue(stale?'This note changed. Reload it and review your changes again.':error.message+(commit?' Check Notes before trying again.':''));
  if (stale || commit) commands.replaceChildren(button('Close',close),button('Reload note',()=>{ close(); openNote(doc.summary,true) },'secondary'));
}
function editNote(doc,tool,initial) {
  if (!writable(doc,tool)) return;
  const token=modal('Edit note',true), body=el('textarea'), diff=el('div');
  const drafts={update_note:doc.body,append_to_note:''};
  if (initial!==undefined) drafts[tool]=initial;
  const modes=[['update_note','Replace body'],['append_to_note','Append text']].filter(([name])=>writable(doc,name));
  const mode=options(modes); mode.value=tool;
  body.value=drafts[tool]; body.spellcheck=false;
  const review=button('Review changes',()=>previewChange(doc,tool,body.value,token),'primary');
  const redraw=()=>{
    const after=afterEdit(tool,doc.body,body.value);
    review.disabled=after===doc.body || (tool==='append_to_note' && !body.value.trim());
    diff.replaceChildren();
    if (!review.disabled) diff.append(el('h3','','Changes'),wordDiff(doc.body,after));
  };
  mode.onchange=()=>{ drafts[tool]=body.value; tool=mode.value; body.value=drafts[tool]; redraw() };
  body.oninput=redraw;
  fields.append(target(doc.summary),field('Change',mode),field('Markdown',body),diff);
  commands.append(button('Cancel',close),review); redraw(); body.focus();
}
function moveDialog(n) {
  if (!eligible(n) || !canWrite('move_note')) return;
  modal('Move note',true); fields.append(target(n));
  const folders=info.folders.filter(f=>destination(f,n));
  if (!folders.length) { fields.append(el('p','muted','No other writable folders are available.')); return }
  const choose=options([['','Choose a folder'],...folders.map(f=>[f.id,fullPath(f)])]);
  const next=button('Review move',()=>proposeMove(n,folders.find(f=>f.id===choose.value)),'primary');
  next.disabled=true; choose.onchange=()=>next.disabled=!choose.value;
  fields.append(field('Move to',choose)); commands.append(button('Cancel',close),next); choose.focus();
}
async function proposeMove(n,f) {
  if (!f || !canWrite('move_note') || !destination(f,n)) return;
  const token=modal('Review move',true); fields.append(target(n),el('p','muted','Checking this note…'));
  try {
    const doc=idOf(current?.summary)===idOf(n)?current:await readNote(n);
    if (!active(token)) return;
    if (!writable(doc,'move_note') || !destination(f,doc.summary)) throw Error('You cannot move this note to that folder.');
    await previewChange(doc,'move_note',f.id,token);
  } catch (error) { if (active(token)) { fields.replaceChildren(target(n)); issue(error.message) } }
}
function matchesMoveDestination(f,expected) {
  return record(expected) && expected.id===f.id && text(expected.accountID) && expected.accountID===f.accountID &&
    Array.isArray(f.path) && f.path.length>0 && Array.isArray(expected.path) && expected.path.length===f.path.length &&
    f.path.every((part,i)=>typeof part==='string' && part===expected.path[i]);
}
function changeArgs(doc,tool,value,reviewedFolder) {
  if (!allowedWrites.includes(tool) || !writable(doc,tool) || typeof value!=='string') throw Error('This change is not allowed.');
  const args={ref:reference(doc.summary),expect_revision:doc.revision};
  if (tool==='move_note') {
    const f=info.folders.find(x=>x.id===value);
    if (!f || !destination(f,doc.summary)) throw Error('This folder is unavailable for moves.');
    const expected=reviewedFolder || f;
    if (!matchesMoveDestination(f,expected)) throw Object.assign(Error('The destination folder changed.'),{code:'stale_folder'});
    const {id,accountID,path}=expected;
    args.folder=id;
    args.expect_destination={id,accountID,path};
  } else {
    args.body=value;
    args.preserve_line_breaks=true;
  }
  return args;
}
async function previewChange(doc,tool,value,token) {
  if (!active(token) || sending) return;
  busy(true); issue();
  try {
    const result=await call(tool,{...changeArgs(doc,tool,value),dry_run:true});
    if (!active(token)) return;
    const proposal=await validateProposal(result,doc,value);
    if (!active(token)) return;
    if (proposal.tool!==tool || proposal.value!==value) throw Error('Notes returned a different change.');
    reviewChange(doc,proposal);
  } catch (e) { if (active(token)) changeError(e,doc) } finally { busy(false) }
}
async function draftHash(source) {
  if (!globalThis.crypto?.subtle) throw Error('This client cannot verify a long edit. Use a secure connection to review it.');
  const digest=await crypto.subtle.digest('SHA-256',new TextEncoder().encode(source));
  return Array.from(new Uint8Array(digest),byte=>byte.toString(16).padStart(2,'0')).join('');
}
// A host notification can contain any tool's output. Resolve it against a fresh
// note, pin the destination ID, and reconstruct arguments without policy overrides.
async function validateProposal(result,doc,draft) {
  const {tool,revision,preview}=result, a=result.arguments, n=doc.summary;
  const move=tool==='move_note', invalid=Error('This proposal cannot be confirmed here.');
  if (result.dry_run!==true || !allowedWrites.includes(tool) || !record(a) || !text(revision) || !idOf(n) ||
      idOf(n)!==idOf(result.summary) || Object.keys(a).some(k=>k!=='ref' && (move?!['folder','expect_destination'].includes(k):!['body','preserve_line_breaks'].includes(k)))) throw invalid;
  if (doc.revision!==revision) throw Object.assign(Error('This proposal is stale.'),{code:'stale_note'});
  const refs=[idOf(n),reference(n),n.id?.shortID,n.id?.coreDataID,text(n.title),'title:'+text(n.title)];
  if (Number.isSafeInteger(n.number)) refs.push(String(n.number),'#'+n.number);
  if (!text(a.ref) || !refs.includes(a.ref)) throw invalid;
  if (move) {
    const expected=a.expect_destination;
    if (!text(a.folder) || !record(expected) || expected.id!==a.folder || Object.keys(expected).length!==3) throw invalid;
    const matches=info.folders.filter(f=>f.id===a.folder);
    if (matches.length!==1 || !matchesMoveDestination(matches[0],expected)) {
      throw Object.assign(Error('The destination folder changed.'),{code:'stale_folder'});
    }
    if (matches[0].isRecentlyDeleted || matches[0].isSmartFolder) throw invalid;
    return {tool,value:expected.id,folder:{...matches[0],...expected},revision};
  }
  if (locked(doc) || !isMarkdown(doc) || (draft!==undefined || 'preserve_line_breaks' in a) && a.preserve_line_breaks!==true) throw invalid;
  if (partial(doc)) throw Error('Load the whole note before reviewing a change.');
  // Compare both sides with our own read so a preview cannot hide a deletion.
  let value=a.body;
  if (value===undefined && record(preview) && 'body_sha256' in preview) {
    if (typeof draft!=='string') throw Error('Open the note and review the complete draft in the editor.');
    const [beforeHash,bodyHash]=await Promise.all([draftHash(doc.body),draftHash(draft)]);
    if (Object.keys(preview).length!==2 || preview.before_sha256!==beforeHash || preview.body_sha256!==bodyHash) throw invalid;
    value=draft;
  } else {
    if (typeof value!=='string' || !record(preview) || preview.before!==doc.body || preview.after!==afterEdit(tool,doc.body,value)) throw invalid;
  }
  return {tool,value,before:doc.body,after:afterEdit(tool,doc.body,value),revision};
}
function reviewChange(doc,proposal) {
  const {tool,value,folder,before,after,revision}=proposal;
  const token=modal(folder?'Review move':tool==='append_to_note'?'Review addition':'Review replacement',true);
  fields.append(target(doc.summary));
  if (folder) {
    fields.append(el('p','muted','Move to'),el('h3','',fullPath(folder)));
  } else {
    const summary=el('details');
    summary.append(el('summary','',tool==='append_to_note'?'Text to append':'New body'),el('div','proposal',value));
    fields.append(wordDiff(before,after),summary);
    if (tool==='update_note' && !value.trim()) fields.append(el('b','problem','This will clear the entire note body.'));
  }
  commands.append(button('Cancel',close));
  if (!writable(doc,tool) || (folder && !destination(folder,doc.summary))) {
    issue('Read only. You cannot apply this change here.'); return;
  }
  commands.append(button(folder?'Change folder':'Edit proposal',()=>folder?moveDialog(doc.summary):editNote(doc,tool,value),'secondary'));
  const confirm=button(folder?'Confirm move':tool==='append_to_note'?'Confirm addition':'Confirm replacement',async()=>{
    if (!active(token) || sending || doc.revision!==revision) return;
    busy(true); issue();
    try {
      const result=await call(tool,changeArgs(doc,tool,value,folder));
      if (result.dry_run || result.result?.outcome!=='verified') throw Error(text(result.result?.message)||'Notes could not verify the change.');
      sheet.close(); notice(folder?'Note moved.':'Changes saved.');
      screen('note'); workspaceReady=loadWorkspace(); loadList(view,false,idOf(doc.summary));
    } catch (e) { if (active(token)) changeError(e,doc,true) } finally { busy(false) }
  },'primary');
  if (!folder && before===after) { confirm.disabled=true; issue('There are no changes to save.') }
  commands.append(confirm);
}

// Host-supplied tool results and controls.
function showPlain(result,title='Tool result') {
  clearNote(''); screen('note'); listAppearance();
  const article=el('article'); article.id='document';
  article.append(el('h2','',title),el('pre','raw',plainResult(result)),button('Browse notes',()=>browse(allNotes),'secondary'));
  $('page').replaceChildren(article);
}
function incomingList(v,name) {
  const indexed=Array.isArray(v.hits), args={};
  const tool=indexed?'query_notes':name==='search_notes'?'search_notes':'list_notes';
  const keys=tool==='list_notes'?['account','folder','has','tag','since','until','pinned','sort','include_deleted']:
    indexed?['query','folder']:['query','folder','has'];
  for (const key of keys) if (['string','boolean'].includes(typeof input[key])) args[key]=input[key];
  const incoming={key:'results',tool,args,title:args.query?'Search Results':'Notes'};
  ++listSeq; beginList(incoming); screen('list'); search.value=text(args.query);
  // Cursors are meaningful only with the original query and sort order.
  const pageKnown=tool==='list_notes'||!!text(args.query);
  showList(pageKnown?v:{...v,next_cursor:null});
}
async function receive(params) {
  const r=params.result?.structuredContent?params.result:params;
  const name=text(host.toolInfo?.tool?.name)||text(params.name)||text(r.structuredContent?.tool);
  // A read-only notification can revoke access even during review. Only a fresh,
  // independently requested overview and policy can restore it.
  if ((r.structuredContent??r).read_only===true && (!name || name==='workspace_overview' || name==='get_write_policy')) {
    readOnlyNotice=true; drawNav(); updateAccess(); notice('This workspace is read only.');
    if (sheet.open && reviewing && !sending) { issue('This workspace is read only.'); commands.replaceChildren(button('Close',close)) }
    return;
  }
  if (sheet.open) { notice('A new result arrived during review. Reopen it when you finish.'); return }
  try {
    const v=unpack(r);
    if (v.dry_run===true) {
      if (!allowedWrites.includes(v.tool) || !idOf(v.summary) || !text(v.revision) || (name && v.tool!==name)) {
        showPlain(r,'Proposed change'); return;
      }
      const token=modal('Review proposed change',true);
      fields.append(target(v.summary),el('p','muted','Checking this note…'));
      try {
        const [doc]=await Promise.all([readNote(v.summary),workspaceReady]);
        if (!active(token)) return;
        const proposal=await validateProposal(v,doc);
        if (!active(token)) return;
        ++noteSeq; displayNote(doc); screen('note'); reviewChange(doc,proposal);
      } catch (error) {
        if (!active(token)) return;
        fields.replaceChildren(el('pre','raw',plainResult(r)));
        changeError(error,{summary:v.summary});
      }
      return;
    }
    if ((!name || name==='get_note') && idOf(v.summary) && typeof v.body==='string') {
      ++noteSeq; screen('note');
      displayNote({...v,incomplete:input.attachments===false || (input.offset??0)>0,attachments:input.attachments});
    } else if ((!name || ['query_notes','search_notes','list_notes','get_notes','recent_notes','today_notes','pinned_notes','list_deleted','list_backlinks','related_notes'].includes(name)) && (Array.isArray(v.hits) || Array.isArray(v.notes))) {
      incomingList(v,name);
    } else if (name==='workspace_overview' || (!name && Array.isArray(v.tools) && Array.isArray(v.folders))) {
      return; // The independent request already loads and pages this view.
    } else if (['list_folders','list_accounts','list_tags'].includes(name) || (!name && (Array.isArray(v.folders) || Array.isArray(v.accounts) || record(v.tags)))) {
      sidebar(true);
    } else showPlain(r);
  } catch (error) { showPlain({content:[{type:'text',text:error.message}]},'Notes could not finish the request') }
}
for (const [id,name] of Object.entries({toggle:'sidebar',filter:'filter',refresh:'refresh',save:'bookmark',dismiss:'close',cancel:'close',share:'at',listBack:'back'})) $(id).prepend(icon(name));
$('searchField').prepend(icon('search')); $('listBack').append(el('span','','Notes'));
$('toggle').onclick=()=>sidebar($('sidebar').hidden);
$('shade').onclick=()=>{ sidebar(false); $('toggle').focus() };
$('listBack').onclick=()=>{ screen('list'); $('notes').querySelector('[aria-current=true]')?.focus() };
$('refresh').onclick=()=>{ if (ready) { notice(); refresh() } };
$('more').onclick=()=>loadList(view,true);
$('dismiss').onclick=()=>notice(); $('filter').onclick=showFilters;
$('save').onclick=()=>saveSearch(); $('share').onclick=shareDialog;
$('cancel').onclick=close; sheet.oncancel=e=>{ if (sending) e.preventDefault() };
$('expand').onclick=async()=>{
  const mode=host.displayMode==='fullscreen'?'inline':'fullscreen';
  try {
    const reply=await rpc('ui/request-display-mode',{mode});
    if (reply?.mode) applyHost({displayMode:reply.mode});
  } catch (error) { notice(error.message,true) }
};
arrows($('notes'),'.noteRow'); arrows($('nav'),'button');
addEventListener('keydown',e=>{
  if (sheet.open || e.isComposing) return;
  if ((e.key==='/' && e.target!==search) || ((e.metaKey || e.ctrlKey) && e.key.toLowerCase()==='k')) {
    e.preventDefault(); search.focus(); search.select();
  } else if (e.key==='Escape') {
    if (!$('shade').hidden) $('shade').click();
    else if (selecting) { selecting=false; updateAccess() }
    else if (phone.matches && $('panes').dataset.screen==='note') $('listBack').click();
  }
});
narrow.addEventListener('change',()=>sidebar(!narrow.matches)); sidebar(!narrow.matches);
phone.addEventListener('change',()=>{ if (!phone.matches && !current && rows.length && !selectedID) openNote(rows[0]) });
initialize().catch(error=>{
  $('notes').replaceChildren(blank(error.message)); $('page').replaceChildren(blank('Reopen Notes in your chat.'));
});
})();
"""#
}
