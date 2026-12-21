local M = {}

function M.html(opts)
  opts = opts or {}
  local theme = opts.theme or "auto"
  if theme ~= "auto" and theme ~= "dark" and theme ~= "light" then
    theme = "auto"
  end
  local sync_scroll = opts.sync_scroll ~= false
  local token = tostring(opts.token or ""):gsub('[^A-Za-z0-9_%-]', "")

  return [===[<!DOCTYPE html>
<html lang="en" data-theme-pref="]===]
    .. theme
    .. [===[" data-token="]===]
    .. token
    .. [===[">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>mdw live preview</title>
  <style>
    :root {
      --bg: #eff1f5;
      --bg-elev: #ffffff;
      --bg-subtle: #e6e9ef;
      --bg-code: #e6e9ef;
      --border: #ccd0da;
      --text: #4c4f69;
      --text-muted: #6c6f85;
      --heading: #2c2e3e;
      --accent: #1e66f5;
      --accent-soft: rgba(30, 102, 245, 0.12);
      --mauve: #8839ef;
      --green: #40a02b;
      --yellow: #df8e1d;
      --red: #d20f39;
      --teal: #179299;
      --peach: #fe640b;
      --mark-bg: rgba(223, 142, 29, 0.25);
      --cursor-bg: rgba(30, 102, 245, 0.06);
      --shadow: 0 1px 2px rgba(24, 24, 37, 0.06);
      --font-sans: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Oxygen, Ubuntu, Cantarell, "Helvetica Neue", sans-serif;
      --font-mono: ui-monospace, SFMono-Regular, "SF Mono", Menlo, Consolas, "Liberation Mono", monospace;
    }

    html[data-theme="dark"] {
      --bg: #1e1e2e;
      --bg-elev: #181825;
      --bg-subtle: #313244;
      --bg-code: #181825;
      --border: #313244;
      --text: #cdd6f4;
      --text-muted: #a6adc8;
      --heading: #f5f7ff;
      --accent: #89b4fa;
      --accent-soft: rgba(137, 180, 250, 0.15);
      --mauve: #cba6f7;
      --green: #a6e3a1;
      --yellow: #f9e2af;
      --red: #f38ba8;
      --teal: #94e2d5;
      --peach: #fab387;
      --mark-bg: rgba(249, 226, 175, 0.24);
      --cursor-bg: rgba(137, 180, 250, 0.08);
      --shadow: 0 1px 3px rgba(0, 0, 0, 0.3);
    }

    * {
      box-sizing: border-box;
    }

    html {
      background: var(--bg);
      color: var(--text);
      font-family: var(--font-sans);
      font-size: 16px;
      line-height: 1.7;
      -webkit-font-smoothing: antialiased;
    }

    body {
      margin: 0;
      min-height: 100vh;
      background: var(--bg);
      color: var(--text);
    }

    .topbar {
      position: sticky;
      top: 0;
      z-index: 30;
      height: 50px;
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 12px;
      padding: 0 16px;
      background: var(--bg-elev);
      border-bottom: 1px solid var(--border);
      box-shadow: var(--shadow);
    }

    .topbar-left,
    .topbar-right {
      display: flex;
      align-items: center;
      gap: 8px;
      min-width: 0;
    }

    .doc-meta {
      display: flex;
      align-items: baseline;
      gap: 10px;
      min-width: 0;
      overflow: hidden;
    }

    .doc-title {
      font-weight: 650;
      font-size: 0.95rem;
      color: var(--heading);
      white-space: nowrap;
      overflow: hidden;
      text-overflow: ellipsis;
    }

    .doc-path {
      font-family: var(--font-mono);
      font-size: 0.78rem;
      color: var(--text-muted);
      white-space: nowrap;
      overflow: hidden;
      text-overflow: ellipsis;
    }

    .btn {
      appearance: none;
      border: 1px solid var(--border);
      background: transparent;
      color: var(--text);
      font: inherit;
      font-size: 0.8rem;
      line-height: 1;
      padding: 6px 10px;
      border-radius: 7px;
      cursor: pointer;
      display: inline-flex;
      align-items: center;
      gap: 6px;
      transition: background 0.15s ease, border-color 0.15s ease, color 0.15s ease;
    }

    .btn:hover {
      background: var(--bg-subtle);
    }

    .btn.is-active {
      border-color: var(--accent);
      background: var(--accent-soft);
      color: var(--accent);
    }

    .status-pill {
      display: inline-flex;
      align-items: center;
      gap: 6px;
      font-size: 0.78rem;
      font-weight: 500;
      padding: 5px 10px;
      border-radius: 999px;
      background: var(--bg-subtle);
      color: var(--text-muted);
      white-space: nowrap;
    }

    .status-dot {
      width: 7px;
      height: 7px;
      border-radius: 50%;
      background: var(--text-muted);
    }

    .status-pill[data-state="live"] {
      color: var(--green);
    }

    .status-pill[data-state="live"] .status-dot {
      background: var(--green);
      box-shadow: 0 0 0 3px rgba(166, 227, 161, 0.2);
    }

    .status-pill[data-state="reconnecting"] {
      color: var(--yellow);
    }

    .status-pill[data-state="reconnecting"] .status-dot {
      background: var(--yellow);
    }

    .status-pill[data-state="disconnected"] .status-dot {
      background: var(--red);
    }

    .layout {
      display: flex;
      align-items: flex-start;
      max-width: 1220px;
      margin: 0 auto;
    }

    .outline {
      position: sticky;
      top: 50px;
      width: 248px;
      flex: 0 0 248px;
      max-height: calc(100vh - 50px);
      overflow-y: auto;
      padding: 20px 14px 32px;
      border-right: 1px solid var(--border);
      font-size: 0.85rem;
    }

    body.outline-hidden .outline {
      display: none;
    }

    .outline-label {
      font-size: 0.72rem;
      text-transform: uppercase;
      letter-spacing: 0.08em;
      color: var(--text-muted);
      margin: 0 0 10px 8px;
      font-weight: 600;
    }

    .outline-empty {
      color: var(--text-muted);
      font-size: 0.82rem;
      margin: 4px 8px;
    }

    .outline-list {
      list-style: none;
      margin: 0;
      padding: 0;
      display: flex;
      flex-direction: column;
      gap: 2px;
    }

    .outline-link {
      display: block;
      padding: 4px 8px;
      border-radius: 6px;
      color: var(--text-muted);
      text-decoration: none;
      line-height: 1.4;
      white-space: nowrap;
      overflow: hidden;
      text-overflow: ellipsis;
      transition: background 0.12s ease, color 0.12s ease;
    }

    .outline-link:hover {
      background: var(--bg-subtle);
      color: var(--heading);
    }

    .outline-link.is-active {
      background: var(--accent-soft);
      color: var(--accent);
      font-weight: 600;
    }

    .reader {
      flex: 1;
      min-width: 0;
      padding: 32px 28px 120px;
    }

    #doc-content {
      max-width: 780px;
      margin: 0 auto;
    }

    #doc-content > [data-line-start],
    #doc-content li[data-line-start],
    #doc-content tr[data-line-start] {
      position: relative;
      border-radius: 6px;
      transition: background 0.15s ease;
    }

    .mdw-cursor-active {
      background: var(--cursor-bg);
      box-shadow: -3px 0 0 0 var(--accent);
    }

    .frontmatter {
      margin: 0 0 24px;
      padding: 14px 16px;
      background: var(--bg-elev);
      border: 1px solid var(--border);
      border-radius: 10px;
      font-size: 0.86rem;
    }

    .frontmatter.is-empty {
      display: none;
    }

    .fm-grid {
      margin: 0;
      display: flex;
      flex-direction: column;
      gap: 8px;
    }

    .fm-row {
      display: grid;
      grid-template-columns: minmax(90px, 140px) 1fr;
      gap: 12px;
      align-items: baseline;
    }

    .fm-key {
      color: var(--text-muted);
      font-family: var(--font-mono);
      font-size: 0.8rem;
      font-weight: 600;
    }

    .fm-data {
      margin: 0;
    }

    .fm-pills {
      display: flex;
      flex-wrap: wrap;
      gap: 6px;
    }

    .fm-pill,
    .mdw-tag {
      display: inline-block;
      padding: 1px 8px;
      border-radius: 999px;
      font-size: 0.82em;
      font-weight: 500;
      background: var(--accent-soft);
      color: var(--accent);
    }

    #doc-content h1,
    #doc-content h2,
    #doc-content h3,
    #doc-content h4,
    #doc-content h5,
    #doc-content h6 {
      color: var(--heading);
      line-height: 1.3;
      margin: 1.6em 0 0.6em;
      font-weight: 700;
      scroll-margin-top: 68px;
    }

    #doc-content h1 {
      font-size: 2rem;
      margin-top: 0.2em;
      padding-bottom: 0.3em;
      border-bottom: 1px solid var(--border);
    }

    #doc-content h2 {
      font-size: 1.45rem;
      padding-bottom: 0.22em;
      border-bottom: 1px solid var(--border);
    }

    #doc-content h3 { font-size: 1.2rem; }
    #doc-content h4 { font-size: 1.05rem; }

    #doc-content p {
      margin: 0 0 1em;
      padding: 2px 4px;
    }

    #doc-content a {
      color: var(--accent);
      text-decoration: none;
      border-bottom: 1px solid transparent;
    }

    #doc-content a:hover {
      border-bottom-color: currentColor;
    }

    #doc-content a.mdw-wikilink {
      color: var(--mauve);
      font-weight: 500;
      border-bottom: 1px solid rgba(203, 166, 247, 0.45);
    }

    #doc-content a.mdw-wikilink.is-missing {
      color: var(--text-muted);
      border-bottom: 1px dashed var(--text-muted);
    }

    #doc-content code {
      font-family: var(--font-mono);
      font-size: 0.88em;
      background: var(--bg-subtle);
      padding: 0.14em 0.38em;
      border-radius: 5px;
    }

    .code-block {
      margin: 1.2em 0;
      background: var(--bg-code);
      border: 1px solid var(--border);
      border-radius: 10px;
      overflow: hidden;
    }

    .code-header {
      display: flex;
      justify-content: flex-end;
      padding: 6px 12px;
      border-bottom: 1px solid var(--border);
      background: var(--bg-subtle);
    }

    .code-lang {
      font-family: var(--font-mono);
      font-size: 0.72rem;
      text-transform: lowercase;
      color: var(--text-muted);
    }

    .code-block pre {
      margin: 0;
      padding: 14px 16px;
      overflow-x: auto;
      line-height: 1.55;
    }

    .code-block pre code {
      background: transparent;
      padding: 0;
      font-size: 0.86rem;
    }

    .tok-comment { color: var(--text-muted); font-style: italic; }
    .tok-string { color: var(--green); }
    .tok-keyword { color: var(--mauve); font-weight: 600; }
    .tok-number { color: var(--peach); }

    #doc-content blockquote {
      margin: 1.1em 0;
      padding: 8px 16px;
      border-left: 3px solid var(--accent);
      background: var(--bg-elev);
      border-radius: 0 8px 8px 0;
      color: var(--text-muted);
    }

    #doc-content blockquote > :last-child {
      margin-bottom: 0;
    }

    .callout {
      margin: 1.2em 0;
      padding: 12px 16px;
      border-radius: 10px;
      border: 1px solid var(--border);
      border-left: 4px solid var(--accent);
      background: var(--bg-elev);
    }

    .callout-title {
      font-weight: 700;
      font-size: 0.9rem;
      margin-bottom: 6px;
      color: var(--accent);
    }

    .callout-body > :last-child {
      margin-bottom: 0;
    }

    .callout-tip, .callout-hint, .callout-success, .callout-check, .callout-done {
      border-left-color: var(--teal);
    }
    .callout-tip .callout-title,
    .callout-hint .callout-title,
    .callout-success .callout-title,
    .callout-check .callout-title,
    .callout-done .callout-title {
      color: var(--teal);
    }

    .callout-important {
      border-left-color: var(--mauve);
    }
    .callout-important .callout-title {
      color: var(--mauve);
    }

    .callout-warning, .callout-attention, .callout-question, .callout-faq {
      border-left-color: var(--yellow);
    }
    .callout-warning .callout-title,
    .callout-attention .callout-title,
    .callout-question .callout-title,
    .callout-faq .callout-title {
      color: var(--yellow);
    }

    .callout-caution, .callout-danger, .callout-error, .callout-bug, .callout-failure, .callout-fail {
      border-left-color: var(--red);
    }
    .callout-caution .callout-title,
    .callout-danger .callout-title,
    .callout-error .callout-title,
    .callout-bug .callout-title,
    .callout-failure .callout-title,
    .callout-fail .callout-title {
      color: var(--red);
    }

    #doc-content ul,
    #doc-content ol {
      margin: 0.4em 0 1em;
      padding-left: 1.6em;
    }

    #doc-content li {
      margin: 0.25em 0;
      padding: 1px 4px;
    }

    #doc-content li.task-item {
      list-style: none;
      margin-left: -1.35em;
    }

    #doc-content li.task-item.is-checked {
      color: var(--text-muted);
      text-decoration: line-through;
    }

    #doc-content li.task-item input[type="checkbox"] {
      accent-color: var(--accent);
      margin-right: 0.4em;
      vertical-align: middle;
    }

    .table-wrap {
      margin: 1.2em 0;
      overflow-x: auto;
      border: 1px solid var(--border);
      border-radius: 10px;
      background: var(--bg-elev);
    }

    #doc-content table {
      width: 100%;
      border-collapse: collapse;
      font-size: 0.92rem;
    }

    #doc-content th,
    #doc-content td {
      padding: 9px 14px;
      border-bottom: 1px solid var(--border);
      text-align: left;
    }

    #doc-content thead th {
      background: var(--bg-subtle);
      color: var(--heading);
      font-weight: 650;
    }

    #doc-content tbody tr:last-child td {
      border-bottom: none;
    }

    #doc-content hr {
      border: none;
      border-top: 1px solid var(--border);
      margin: 1.8em 0;
    }

    #doc-content mark {
      background: var(--mark-bg);
      color: inherit;
      padding: 0.05em 0.25em;
      border-radius: 4px;
    }

    .mdw-img {
      max-width: 100%;
      height: auto;
      border-radius: 8px;
      display: block;
      margin: 1em 0;
    }

    @media (max-width: 900px) {
      .outline {
        display: none;
      }
      body.outline-mobile-open .outline {
        display: block;
        position: fixed;
        left: 0;
        top: 50px;
        bottom: 0;
        background: var(--bg-elev);
        z-index: 25;
        box-shadow: 4px 0 18px rgba(0, 0, 0, 0.25);
      }
      .reader {
        padding: 20px 16px 96px;
      }
      .doc-path {
        display: none;
      }
    }
  </style>
</head>
<body>
  <header class="topbar">
    <div class="topbar-left">
      <button id="btn-outline" class="btn" type="button" title="Toggle outline">Outline</button>
      <div class="doc-meta">
        <span id="doc-title" class="doc-title">mdw live preview</span>
        <span id="doc-path" class="doc-path"></span>
      </div>
    </div>
    <div class="topbar-right">
      <span id="status-pill" class="status-pill" data-state="reconnecting">
        <span class="status-dot"></span>
        <span id="status-text">Connecting</span>
      </span>
      <button id="btn-sync" class="btn" type="button" title="Toggle Neovim scroll sync">Sync</button>
      <button id="btn-theme" class="btn" type="button" title="Toggle dark/light theme">Theme</button>
    </div>
  </header>

  <div class="layout">
    <aside class="outline" aria-label="Document outline">
      <div class="outline-label">Outline</div>
      <ul id="outline-list" class="outline-list"></ul>
      <div id="outline-empty" class="outline-empty">No headings</div>
    </aside>
    <main class="reader">
      <article id="doc-content"></article>
    </main>
  </div>

  <script>
    (function () {
      const rootEl = document.documentElement;
      const docTitleEl = document.getElementById("doc-title");
      const docPathEl = document.getElementById("doc-path");
      const docContentEl = document.getElementById("doc-content");
      const outlineListEl = document.getElementById("outline-list");
      const outlineEmptyEl = document.getElementById("outline-empty");
      const statusPillEl = document.getElementById("status-pill");
      const statusTextEl = document.getElementById("status-text");
      const btnOutline = document.getElementById("btn-outline");
      const btnSync = document.getElementById("btn-sync");
      const btnTheme = document.getElementById("btn-theme");

      let syncScroll = ]===]
    .. (sync_scroll and "true" or "false")
    .. [===[;
      const sessionToken = rootEl.getAttribute("data-token") || "";
      let currentRelpath = null;
      let lastScroll = null;
      let lastScrollAt = 0;
      let closedByServer = false;
      let activeCursorEl = null;

      function resolveTheme(pref) {
        if (pref === "dark" || pref === "light") return pref;
        return window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches
          ? "dark"
          : "light";
      }

      function applyTheme(pref) {
        const effective = resolveTheme(pref);
        rootEl.setAttribute("data-theme", effective);
        btnTheme.textContent = effective === "dark" ? "Light" : "Dark";
      }

      const storedTheme = (function () {
        try { return localStorage.getItem("mdw-live-theme"); } catch (_) { return null; }
      })();
      applyTheme(storedTheme || rootEl.getAttribute("data-theme-pref") || "auto");

      if (window.matchMedia) {
        const mq = window.matchMedia("(prefers-color-scheme: dark)");
        if (mq.addEventListener) {
          mq.addEventListener("change", function () {
            try {
              if (!localStorage.getItem("mdw-live-theme")) {
                applyTheme(rootEl.getAttribute("data-theme-pref") || "auto");
              }
            } catch (_) {}
          });
        }
      }

      btnTheme.addEventListener("click", function () {
        const next = rootEl.getAttribute("data-theme") === "dark" ? "light" : "dark";
        try { localStorage.setItem("mdw-live-theme", next); } catch (_) {}
        applyTheme(next);
      });

      function updateSyncButton() {
        btnSync.classList.toggle("is-active", syncScroll);
        btnSync.textContent = syncScroll ? "Sync: On" : "Sync: Off";
      }
      updateSyncButton();

      btnSync.addEventListener("click", function () {
        syncScroll = !syncScroll;
        updateSyncButton();
        if (syncScroll && lastScroll) {
          applyScroll(lastScroll, true);
        }
      });

      btnOutline.addEventListener("click", function () {
        if (window.innerWidth <= 900) {
          document.body.classList.toggle("outline-mobile-open");
        } else {
          document.body.classList.toggle("outline-hidden");
        }
      });

      function setStatus(state, label) {
        statusPillEl.setAttribute("data-state", state);
        statusTextEl.textContent = label;
      }

      function escapeHtml(str) {
        return str
          .replace(/&/g, "&amp;")
          .replace(/</g, "&lt;")
          .replace(/>/g, "&gt;");
      }

      const KEYWORDS = new Set([
        "local", "function", "return", "if", "then", "else", "elseif", "end",
        "for", "while", "do", "in", "and", "or", "not", "true", "false", "nil",
        "const", "let", "var", "async", "await", "import", "export", "from",
        "class", "new", "try", "catch", "throw", "switch", "case", "break",
        "def", "fn", "pub", "struct", "enum", "impl", "match", "use", "mod",
        "mut", "self", "type", "interface", "null", "undefined", "None", "True", "False"
      ]);

      function highlightCodeBlock(codeEl) {
        const text = codeEl.textContent || "";
        if (!text || text.length > 40000) return;
        const tokenRe = /(\/\/[^\n]*|--[^\n]*|#[^\n]*|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|`(?:\\.|[^`\\])*`|\b\d+(?:\.\d+)?\b|\b[A-Za-z_][A-Za-z0-9_]*\b)/g;
        let out = "";
        let lastIndex = 0;
        let match;
        while ((match = tokenRe.exec(text)) !== null) {
          if (match.index > lastIndex) {
            out += escapeHtml(text.slice(lastIndex, match.index));
          }
          const tok = match[0];
          if (tok.startsWith("//") || tok.startsWith("--") || tok.startsWith("#")) {
            out += '<span class="tok-comment">' + escapeHtml(tok) + "</span>";
          } else if (tok[0] === '"' || tok[0] === "'" || tok[0] === "`") {
            out += '<span class="tok-string">' + escapeHtml(tok) + "</span>";
          } else if (/^\d/.test(tok)) {
            out += '<span class="tok-number">' + escapeHtml(tok) + "</span>";
          } else if (KEYWORDS.has(tok)) {
            out += '<span class="tok-keyword">' + escapeHtml(tok) + "</span>";
          } else {
            out += escapeHtml(tok);
          }
          lastIndex = tokenRe.lastIndex;
        }
        if (lastIndex < text.length) {
          out += escapeHtml(text.slice(lastIndex));
        }
        codeEl.innerHTML = out;
      }

      function renderOutline(headings) {
        outlineListEl.innerHTML = "";
        const list = Array.isArray(headings) ? headings : [];
        outlineEmptyEl.style.display = list.length === 0 ? "block" : "none";
        for (const h of list) {
          const li = document.createElement("li");
          const a = document.createElement("a");
          a.className = "outline-link";
          a.href = "#" + h.id;
          a.textContent = h.text;
          a.dataset.line = String(h.line || 1);
          a.style.paddingLeft = String(8 + Math.max(0, (h.level || 1) - 1) * 12) + "px";
          a.addEventListener("click", function (ev) {
            ev.preventDefault();
            const target = document.getElementById(h.id);
            if (target) {
              target.scrollIntoView({ behavior: "smooth", block: "start" });
            }
            if (h.line) {
              postJson("/api/jump", { line: h.line });
            }
          });
          li.appendChild(a);
          outlineListEl.appendChild(li);
        }
      }

      function collectLineBlocks() {
        const all = Array.from(docContentEl.querySelectorAll("[data-line-start][data-line-end]"));
        return all.map(function (el) {
          return {
            el: el,
            start: Number(el.dataset.lineStart) || 1,
            end: Number(el.dataset.lineEnd) || 1
          };
        });
      }

      function findActiveBlock(blocks, line) {
        let best = null;
        let bestSpan = Infinity;
        for (const b of blocks) {
          if (line >= b.start && line <= b.end) {
            const span = b.end - b.start;
            if (span <= bestSpan) {
              best = b;
              bestSpan = span;
            }
          }
        }
        if (best) return best;
        let nearest = null;
        let bestDist = Infinity;
        for (const b of blocks) {
          const dist = Math.min(Math.abs(line - b.start), Math.abs(line - b.end));
          if (dist < bestDist) {
            bestDist = dist;
            nearest = b;
          }
        }
        return nearest;
      }

      function updateActiveOutline(cursorLine) {
        const links = outlineListEl.querySelectorAll(".outline-link");
        let active = null;
        for (const link of links) {
          const line = Number(link.dataset.line) || 0;
          if (line <= cursorLine) {
            active = link;
          }
          link.classList.remove("is-active");
        }
        if (active) {
          active.classList.add("is-active");
        }
      }

      function blockDocTop(el) {
        return el.getBoundingClientRect().top + window.scrollY;
      }

      function interpolateLineY(block, line) {
        const top = blockDocTop(block.el);
        const h = block.el.getBoundingClientRect().height;
        const span = block.end - block.start;
        const ratio = span > 0 ? Math.max(0, Math.min(1, (line - block.start) / span)) : 0;
        return top + ratio * h;
      }

      function computeTargetScrollY(blocks, targetLine) {
        if (!blocks.length || targetLine <= 1) return 0;

        let best = null;
        let bestSpan = Infinity;
        for (const b of blocks) {
          if (targetLine >= b.start && targetLine <= b.end) {
            const span = b.end - b.start;
            if (span <= bestSpan) {
              best = b;
              bestSpan = span;
            }
          }
        }
        if (best) {
          return Math.max(0, interpolateLineY(best, targetLine) - 66);
        }

        let prev = null;
        let next = null;
        for (const b of blocks) {
          if (b.end < targetLine) {
            if (!prev || b.end > prev.end || (b.end === prev.end && (b.end - b.start) < (prev.end - prev.start))) {
              prev = b;
            }
          } else if (b.start > targetLine) {
            if (!next || b.start < next.start || (b.start === next.start && (b.end - b.start) < (next.end - next.start))) {
              next = b;
            }
          }
        }
        if (prev && next) {
          const prevY = blockDocTop(prev.el) + prev.el.getBoundingClientRect().height;
          const nextY = blockDocTop(next.el);
          const span = Math.max(1, next.start - prev.end);
          const ratio = (targetLine - prev.end) / span;
          return Math.max(0, prevY + ratio * (nextY - prevY) - 66);
        }
        if (prev) {
          return Math.max(0, blockDocTop(prev.el) - 66);
        }
        return 0;
      }

      function applyScroll(payload, forceInstant) {
        if (!payload) return;
        lastScroll = payload;
        const blocks = collectLineBlocks();
        const cursorLine = Number(payload.cursor_line) || 1;
        const topLine = Number(payload.top_line) || cursorLine;

        if (activeCursorEl) {
          activeCursorEl.classList.remove("mdw-cursor-active");
          activeCursorEl = null;
        }
        const cursorBlock = findActiveBlock(blocks, cursorLine);
        if (cursorBlock) {
          cursorBlock.el.classList.add("mdw-cursor-active");
          activeCursorEl = cursorBlock.el;
        }
        updateActiveOutline(cursorLine);

        if (!syncScroll) return;
        const targetY = computeTargetScrollY(blocks, topLine);
        const now = Date.now();
        const behavior = forceInstant || now - lastScrollAt < 90 ? "auto" : "smooth";
        lastScrollAt = now;

        if (cursorBlock) {
          const rect = cursorBlock.el.getBoundingClientRect();
          const curDocTop = rect.top + window.scrollY;
          const curDocBot = rect.bottom + window.scrollY;
          const viewH = window.innerHeight;
          const usableH = Math.max(120, viewH - 110);
          let finalY = targetY;

          if (rect.height > usableH) {
            const cursorY = interpolateLineY(cursorBlock, cursorLine);
            if (cursorY < finalY + 72) {
              finalY = Math.max(0, cursorY - 96);
            } else if (cursorY > finalY + viewH - 64) {
              finalY = Math.max(0, cursorY - viewH + 96);
            }
          } else {
            if (curDocTop < finalY + 56) {
              finalY = Math.max(0, curDocTop - 80);
            } else if (curDocBot > finalY + viewH - 36) {
              finalY = Math.max(0, curDocBot - viewH + 72);
            }
          }
          window.scrollTo({ top: finalY, behavior: behavior });
        } else {
          window.scrollTo({ top: targetY, behavior: behavior });
        }
      }

      function applyDoc(doc) {
        if (!doc) return;
        const nextRel = doc.relpath || "";
        const switched = currentRelpath !== null && currentRelpath !== nextRel;
        currentRelpath = nextRel;
        if (switched) {
          lastScroll = null;
        }
        const title = doc.title || "mdw live preview";
        document.title = title + " — mdw";
        docTitleEl.textContent = title;
        docPathEl.textContent = nextRel;
        docContentEl.innerHTML = doc.html || "";
        activeCursorEl = null;

        const codeBlocks = docContentEl.querySelectorAll("pre code");
        for (const codeEl of codeBlocks) {
          highlightCodeBlock(codeEl);
        }
        renderOutline(doc.headings || []);
        if (lastScroll) {
          applyScroll(lastScroll, true);
        }
      }

      function postJson(path, body) {
        const headers = { "Content-Type": "application/json" };
        if (sessionToken) {
          headers["X-Mdw-Token"] = sessionToken;
        }
        return fetch(path, {
          method: "POST",
          headers: headers,
          body: JSON.stringify(body)
        }).catch(function () {});
      }

      docContentEl.addEventListener("click", function (ev) {
        const link = ev.target.closest("a.mdw-wikilink, a.mdw-link");
        if (!link) return;
        ev.preventDefault();
        postJson("/api/open", {
          syntax: link.dataset.linkSyntax || "wikilink",
          target: link.dataset.linkTarget || "",
          heading: link.dataset.linkHeading || null,
          block: link.dataset.linkBlock || null
        });
      });

      docContentEl.addEventListener("dblclick", function (ev) {
        const block = ev.target.closest("[data-line-start]");
        if (!block) return;
        const line = Number(block.dataset.lineStart);
        if (line >= 1) {
          postJson("/api/jump", { line: line });
        }
      });

      fetch("/api/state")
        .then(function (r) { return r.ok ? r.json() : null; })
        .then(function (data) {
          if (!data) return;
          if (data.doc) applyDoc(data.doc);
          if (data.scroll) applyScroll(data.scroll, true);
        })
        .catch(function () {});

      const es = new EventSource("/events");
      es.addEventListener("open", function () {
        if (!closedByServer) {
          setStatus("live", "Live");
        }
      });
      es.addEventListener("error", function () {
        if (!closedByServer) {
          setStatus("reconnecting", "Reconnecting");
        }
      });
      es.addEventListener("update", function (ev) {
        try {
          setStatus("live", "Live");
          applyDoc(JSON.parse(ev.data));
        } catch (_) {}
      });
      es.addEventListener("scroll", function (ev) {
        try {
          applyScroll(JSON.parse(ev.data), false);
        } catch (_) {}
      });
      es.addEventListener("close", function () {
        closedByServer = true;
        es.close();
        setStatus("disconnected", "Disconnected");
      });
    })();
  </script>
</body>
</html>
]===]
end

return M
