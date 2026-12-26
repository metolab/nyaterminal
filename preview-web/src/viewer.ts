import MarkdownIt from 'markdown-it';
import markdownItFootnote from 'markdown-it-footnote';
import DOMPurify, { type Config as DOMPurifyConfig } from 'dompurify';
import hljs from 'highlight.js/lib/common';
import katex from 'katex';

// MARK: - Types

interface RenderPayload {
  markdown: string;
  isDark: boolean;
  fontSize: number;
  fontFamily?: string;
  assetMap: Record<string, string>;
}

interface AppearancePayload {
  isDark: boolean;
  fontSize: number;
  fontFamily?: string;
}

declare global {
  interface Window {
    mermaid?: {
      initialize: (config: Record<string, unknown>) => void;
      render: (id: string, definition: string) => Promise<{ svg: string; bindFunctions?: (el: Element) => void }>;
    };
    webkit?: {
      messageHandlers?: {
        nyaPreview?: {
          postMessage: (msg: Record<string, unknown>) => void;
        };
      };
    };
    __nyaRender?: (payload: RenderPayload) => void;
    __nyaSetAppearance?: (payload: AppearancePayload) => void;
    __nyaCloseLightbox?: () => void;
    __nyaClear?: () => void;
    __nyaViewerReady?: boolean;
  }
}

// MARK: - Capture Shell DOM References at Bootstrap (Immune to Markdown DOM Clobbering)

const shellRootEl = document.getElementById('nya-root');
const lbOverlayEl = document.getElementById('nya-lightbox');
const lbStageEl = document.getElementById('nya-lightbox-stage');
const lbContentEl = document.getElementById('nya-lightbox-content');
const lbCloseEl = document.getElementById('nya-lightbox-close');
const lbControlsEl = document.getElementById('nya-lightbox-controls');
const lbZoomEl = document.getElementById('nya-lightbox-zoom');
const lbCopyEl = document.getElementById('nya-lightbox-copy');

// MARK: - Swift Bridge

function postToSwift(msg: Record<string, unknown>): void {
  try {
    window.webkit?.messageHandlers?.nyaPreview?.postMessage(msg);
  } catch {
    // Ignore when running standalone in a browser during dev
  }
}

function safeDecodeURIComponent(raw: string): string {
  try {
    return decodeURIComponent(raw);
  } catch {
    return raw;
  }
}

// MARK: - Media Extension Helpers

const VIDEO_EXTS = new Set(['mp4', 'm4v', 'mov', 'webm', 'ogv', 'mkv', 'avi', '3gp']);
const AUDIO_EXTS = new Set(['mp3', 'm4a', 'wav', 'aac', 'ogg', 'opus', 'flac', 'aif', 'aiff']);

function extractExtension(urlStr: string): string {
  const clean = urlStr.split(/[?#]/)[0] || '';
  const lastSlash = clean.lastIndexOf('/');
  const filename = lastSlash >= 0 ? clean.slice(lastSlash + 1) : clean;
  const dot = filename.lastIndexOf('.');
  return dot > 0 ? filename.slice(dot + 1).toLowerCase() : '';
}

function extractFilename(urlStr: string): string {
  const clean = urlStr.split(/[?#]/)[0] || '';
  const lastSlash = clean.lastIndexOf('/');
  const name = lastSlash >= 0 ? clean.slice(lastSlash + 1) : clean;
  return safeDecodeURIComponent(name || urlStr);
}

function isExternalOrDataURL(raw: string): boolean {
  return /^(https?:|data:|blob:|mailto:|tel:|#)/i.test(raw.trim());
}

function resolveAssetURL(raw: string, assetMap: Record<string, string>): string {
  const trimmed = raw.trim();
  if (!trimmed || isExternalOrDataURL(trimmed)) return trimmed;

  if (assetMap[trimmed]) return assetMap[trimmed];

  const hashIdx = trimmed.indexOf('#');
  const fragment = hashIdx >= 0 ? trimmed.slice(hashIdx) : '';
  const noHash = hashIdx >= 0 ? trimmed.slice(0, hashIdx) : trimmed;
  const qIdx = noHash.indexOf('?');
  const bare = qIdx >= 0 ? noHash.slice(0, qIdx) : noHash;

  const candidates = [noHash, bare];
  const decoded = safeDecodeURIComponent(bare);
  if (decoded !== bare) candidates.push(decoded);
  if (bare.startsWith('./')) {
    candidates.push(bare.slice(2));
  } else if (!bare.startsWith('/')) {
    candidates.push('./' + bare);
  }

  for (const key of candidates) {
    if (assetMap[key]) return assetMap[key] + fragment;
  }
  return trimmed;
}

function rewriteSrcset(srcset: string, assetMap: Record<string, string>): string {
  return srcset
    .split(',')
    .map((entry) => {
      const trimmed = entry.trim();
      if (!trimmed) return trimmed;
      const parts = trimmed.split(/\s+/);
      const url = resolveAssetURL(parts[0], assetMap);
      return parts.length > 1 ? `${url} ${parts.slice(1).join(' ')}` : url;
    })
    .join(', ');
}

function escapeHTML(str: string): string {
  return str
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

// Per-render cryptographic nonce so untrusted inline HTML in Markdown can never spoof internal viewer attributes.
let activeRenderNonce = '';

export function generateRenderNonce(): string {
  const bytes = new Uint8Array(16);
  if (typeof globalThis.crypto !== 'undefined' && typeof globalThis.crypto.getRandomValues === 'function') {
    globalThis.crypto.getRandomValues(bytes);
  } else {
    for (let i = 0; i < bytes.length; i++) {
      bytes[i] = Math.floor(Math.random() * 256);
    }
  }
  return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
}

const HLJS_MAX_CHARS = 100_000;
const HLJS_MAX_LINE_CHARS = 4_096;

export function isSafeForHighlight(raw: string): boolean {
  if (raw.length > HLJS_MAX_CHARS) return false;
  let lineStart = 0;
  while (lineStart < raw.length) {
    const nl = raw.indexOf('\n', lineStart);
    const lineEnd = nl === -1 ? raw.length : nl;
    if (lineEnd - lineStart > HLJS_MAX_LINE_CHARS) return false;
    if (nl === -1) break;
    lineStart = nl + 1;
  }
  return true;
}

const KATEX_SAFE_OPTIONS = {
  throwOnError: false,
  strict: false,
  trust: false,
  maxSize: 50,
  maxExpand: 500,
} as const;

// MARK: - Markdown-it Custom Plugins

// 1. KaTeX Math ($...$ inline and $$...$$ display)
function mathPlugin(md: MarkdownIt): void {
  // Inline math: $...$ (registered after `backticks` so code spans always take precedence)
  md.inline.ruler.after('backticks', 'math_inline', (state, silent) => {
    const start = state.pos;
    if (state.src.charCodeAt(start) !== 0x24 /* $ */) return false;
    if (start > 0 && state.src.charCodeAt(start - 1) === 0x5c /* \ */) return false;

    // Single-line inline $$...$$
    if (state.src.charCodeAt(start + 1) === 0x24) {
      const closeIdx = state.src.indexOf('$$', start + 2);
      if (closeIdx === -1) return false;
      const content = state.src.slice(start + 2, closeIdx).trim();
      if (!content || content.includes('\n')) return false;
      if (!silent) {
        const tok = state.push('math_inline_display', 'math', 0);
        tok.content = content;
        tok.markup = '$$';
      }
      state.pos = closeIdx + 2;
      return true;
    }

    // Standard Pandoc/GitHub inline math rules:
    // - No whitespace/backtick right after opening `$`
    // - No raw unescaped `$`, newline, or backtick inside math
    // - No whitespace right before closing `$`, and closing `$` not followed by digit
    // - Avoid shell-variable false positives like `$HOME/$USER` (opening `$` preceded by word char, or `$` inside path)
    if (start > 0) {
      const prev = state.src.charCodeAt(start - 1);
      if ((prev >= 0x30 && prev <= 0x39) || (prev >= 0x41 && prev <= 0x5a) || (prev >= 0x61 && prev <= 0x7a)) {
        return false;
      }
    }
    const nextChar = state.src.charCodeAt(start + 1);
    if (isNaN(nextChar) || nextChar === 0x20 || nextChar === 0x09 || nextChar === 0x0a || nextChar === 0x60) {
      return false;
    }

    let pos = start + 1;
    while (pos < state.posMax) {
      const ch = state.src.charCodeAt(pos);
      if (ch === 0x5c /* \ */) {
        pos += 2;
        continue;
      }
      if (ch === 0x0a /* \n */ || ch === 0x60 /* ` */) {
        return false;
      }
      if (ch === 0x24 /* $ */) {
        const beforeClose = state.src.charCodeAt(pos - 1);
        const afterClose = pos + 1 < state.posMax ? state.src.charCodeAt(pos + 1) : 0;
        const afterIsWord =
          (afterClose >= 0x30 && afterClose <= 0x39) ||
          (afterClose >= 0x41 && afterClose <= 0x5a) ||
          (afterClose >= 0x61 && afterClose <= 0x7a) ||
          afterClose === 0x5f;
        const validClose =
          beforeClose !== 0x20 &&
          beforeClose !== 0x09 &&
          beforeClose !== 0x0a &&
          !afterIsWord;
        if (!validClose) {
          // Raw `$` is never valid inside LaTeX math; abort immediately so `"Costs $5 and $E=mc^2$"`
          // doesn't swallow `$5` into the real math span!
          return false;
        }
        const content = state.src.slice(start + 1, pos);
        if (content.trim().length > 0) {
          if (!silent) {
            const tok = state.push('math_inline', 'math', 0);
            tok.content = content;
            tok.markup = '$';
          }
          state.pos = pos + 1;
          return true;
        }
        return false;
      }
      pos += 1;
    }
    return false;
  });

  // Block math: $$\n...\n$$ or $$expr$$
  md.block.ruler.after('blockquote', 'math_block', (state, startLine, endLine, silent) => {
    const startPos = state.bMarks[startLine] + state.tShift[startLine];
    const startMax = state.eMarks[startLine];
    if (startPos + 2 > startMax) return false;
    if (state.src.slice(startPos, startPos + 2) !== '$$') return false;

    const firstLineRest = state.src.slice(startPos + 2, startMax).trim();
    // Reject empty `$$$$` so it never swallows subsequent blocks
    if (firstLineRest === '$$') return false;

    // Single-line $$expr$$
    if (firstLineRest.endsWith('$$') && firstLineRest.length > 2) {
      const expr = firstLineRest.slice(0, -2).trim();
      if (!expr) return false;
      if (silent) return true;
      const tok = state.push('math_block', 'math', 0);
      tok.block = true;
      tok.content = expr;
      tok.map = [startLine, startLine + 1];
      tok.markup = '$$';
      state.line = startLine + 1;
      return true;
    }

    let nextLine = startLine + 1;
    let found = false;
    let lastContent = '';
    while (nextLine < endLine) {
      const pos = state.bMarks[nextLine] + state.tShift[nextLine];
      const max = state.eMarks[nextLine];
      const lineStr = state.src.slice(pos, max).trim();
      if (lineStr.endsWith('$$')) {
        lastContent = lineStr.slice(0, -2);
        found = true;
        break;
      }
      nextLine += 1;
    }
    if (!found) return false;
    if (silent) return true;

    const lines: string[] = [];
    if (firstLineRest) lines.push(firstLineRest);
    for (let l = startLine + 1; l < nextLine; l++) {
      lines.push(state.src.slice(state.bMarks[l], state.eMarks[l]));
    }
    if (lastContent.trim()) lines.push(lastContent);

    const tok = state.push('math_block', 'math', 0);
    tok.block = true;
    tok.content = lines.join('\n').trim();
    tok.map = [startLine, nextLine + 1];
    tok.markup = '$$';
    state.line = nextLine + 1;
    return true;
  }, { alt: ['paragraph', 'reference', 'blockquote', 'list'] });

  const renderKaTeX = (expr: string, displayMode: boolean): string => {
    try {
      return katex.renderToString(expr, {
        ...KATEX_SAFE_OPTIONS,
        displayMode,
      });
    } catch {
      return `<code class="nya-math-error">${escapeHTML(expr)}</code>`;
    }
  };

  md.renderer.rules.math_inline = (tokens, idx) =>
    `<span class="nya-math-inline" data-nya-n="${activeRenderNonce}">${renderKaTeX(tokens[idx].content, false)}</span>`;
  // Use `<span class="nya-math-block">` inside paragraphs (valid HTML5, styled `display: block`)
  md.renderer.rules.math_inline_display = (tokens, idx) =>
    `<span class="nya-math-block" data-nya-n="${activeRenderNonce}">${renderKaTeX(tokens[idx].content, true)}</span>`;
  md.renderer.rules.math_block = (tokens, idx) =>
    `<div class="nya-math-block" data-nya-n="${activeRenderNonce}">${renderKaTeX(tokens[idx].content, true)}</div>`;
}

// 2. GitHub Callouts: > [!NOTE], [!TIP], [!IMPORTANT], [!WARNING], [!CAUTION]
const CALLOUT_META: Record<string, { label: string; icon: string }> = {
  note: {
    label: 'NOTE',
    icon: '<svg viewBox="0 0 16 16" width="14" height="14" fill="currentColor"><path d="M0 8a8 8 0 1 1 16 0A8 8 0 0 1 0 8Zm8-6.5a6.5 6.5 0 1 0 0 13 6.5 6.5 0 0 0 0-13ZM6.5 7.75A.75.75 0 0 1 7.25 7h1a.75.75 0 0 1 .75.75v2.75h.25a.75.75 0 0 1 0 1.5h-2a.75.75 0 0 1 0-1.5h.25v-2h-.25a.75.75 0 0 1-.75-.75ZM8 6a1 1 0 1 1 0-2 1 1 0 0 1 0 2Z"/></svg>',
  },
  tip: {
    label: 'TIP',
    icon: '<svg viewBox="0 0 16 16" width="14" height="14" fill="currentColor"><path d="M8 1.5c-2.363 0-4 1.69-4 3.75 0 .984.424 1.625.984 2.304l.214.253c.223.264.47.556.673.848.284.411.537.896.621 1.49a.75.75 0 0 1-1.484.211c-.04-.282-.163-.547-.37-.847a8.456 8.456 0 0 0-.542-.68c-.084-.1-.173-.205-.268-.32C3.201 7.75 2.5 6.766 2.5 5.25 2.5 2.31 4.863 0 8 0s5.5 2.31 5.5 5.25c0 1.516-.701 2.5-1.328 3.259-.095.115-.184.22-.268.319-.207.245-.383.453-.541.681-.208.3-.33.565-.37.847a.751.751 0 0 1-1.485-.212c.084-.593.337-1.078.621-1.489.203-.292.45-.584.673-.848.075-.088.147-.173.213-.253.561-.679.985-1.32.985-2.304 0-2.06-1.637-3.75-4-3.75ZM5.75 12h4.5a.75.75 0 0 1 0 1.5h-4.5a.75.75 0 0 1 0-1.5ZM6 15.25a.75.75 0 0 1 .75-.75h2.5a.75.75 0 0 1 0 1.5h-2.5a.75.75 0 0 1-.75-.75Z"/></svg>',
  },
  important: {
    label: 'IMPORTANT',
    icon: '<svg viewBox="0 0 16 16" width="14" height="14" fill="currentColor"><path d="M0 1.75C0 .784.784 0 1.75 0h12.5C15.216 0 16 .784 16 1.75v9.5A1.75 1.75 0 0 1 14.25 13H8.06l-2.573 2.573A1.458 1.458 0 0 1 3 14.543V13H1.75A1.75 1.75 0 0 1 0 11.25Zm1.75-.25a.25.25 0 0 0-.25.25v9.5c0 .138.112.25.25.25h2a.75.75 0 0 1 .75.75v2.19l2.72-2.72a.749.749 0 0 1 .53-.22h6.5a.25.25 0 0 0 .25-.25v-9.5a.25.25 0 0 0-.25-.25Zm7 2.25v2.5a.75.75 0 0 1-1.5 0v-2.5a.75.75 0 0 1 1.5 0ZM9 9a1 1 0 1 1-2 0 1 1 0 0 1 2 0Z"/></svg>',
  },
  warning: {
    label: 'WARNING',
    icon: '<svg viewBox="0 0 16 16" width="14" height="14" fill="currentColor"><path d="M6.457 1.047c.659-1.234 2.427-1.234 3.086 0l6.082 11.378A1.75 1.75 0 0 1 14.082 15H1.918a1.75 1.75 0 0 1-1.543-2.575Zm1.763.707a.25.25 0 0 0-.44 0L1.698 13.132a.25.25 0 0 0 .22.368h12.164a.25.25 0 0 0 .22-.368Zm.53 3.996v2.5a.75.75 0 0 1-1.5 0v-2.5a.75.75 0 0 1 1.5 0ZM9 11a1 1 0 1 1-2 0 1 1 0 0 1 2 0Z"/></svg>',
  },
  caution: {
    label: 'CAUTION',
    icon: '<svg viewBox="0 0 16 16" width="14" height="14" fill="currentColor"><path d="M4.47.22A.749.749 0 0 1 5 0h6c.199 0 .389.079.53.22l4.25 4.25c.141.14.22.331.22.53v6a.749.749 0 0 1-.22.53l-4.25 4.25A.749.749 0 0 1 11 16H5a.749.749 0 0 1-.53-.22L.22 11.53A.749.749 0 0 1 0 11V5c0-.199.079-.389.22-.53Zm.84 1.28L1.5 5.31v5.38l3.81 3.81h5.38l3.81-3.81V5.31L10.69 1.5ZM8 4a.75.75 0 0 1 .75.75v3.5a.75.75 0 0 1-1.5 0v-3.5A.75.75 0 0 1 8 4Zm0 8a1 1 0 1 1 0-2 1 1 0 0 1 0 2Z"/></svg>',
  },
};

function calloutPlugin(md: MarkdownIt): void {
  md.core.ruler.after('block', 'nya_callouts', (state) => {
    const tokens = state.tokens;
    for (let i = 0; i < tokens.length; i++) {
      if (tokens[i].type !== 'blockquote_open') continue;
      if (i + 2 >= tokens.length) continue;
      if (tokens[i + 1].type !== 'paragraph_open' || tokens[i + 2].type !== 'inline') continue;

      const inline = tokens[i + 2];
      const match = inline.content.match(/^\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\][ \t]*(?:\n|$)/i);
      if (!match) continue;

      const kind = match[1].toLowerCase();
      tokens[i].attrJoin('class', `nya-callout nya-callout-${kind}`);
      tokens[i].attrSet('data-callout', kind);
      tokens[i].attrSet('data-nya-n', activeRenderNonce);
      inline.content = inline.content.slice(match[0].length);
    }
  });
}

// 3. GFM Task Lists
function taskListPlugin(md: MarkdownIt): void {
  md.core.ruler.after('inline', 'nya_task_lists', (state) => {
    const tokens = state.tokens;
    for (let i = 2; i < tokens.length; i++) {
      if (
        tokens[i].type === 'inline' &&
        tokens[i - 1].type === 'paragraph_open' &&
        tokens[i - 2].type === 'list_item_open'
      ) {
        const match = tokens[i].content.match(/^\[([ xX])\]\s+/);
        if (!match) continue;
        const checked = match[1].toLowerCase() === 'x';
        tokens[i - 2].attrJoin('class', 'nya-task-item');
        tokens[i - 2].attrSet('data-checked', checked ? 'true' : 'false');

        const children = tokens[i].children;
        if (children && children.length > 0 && children[0].type === 'text') {
          children[0].content = children[0].content.replace(/^\[([ xX])\]\s+/, '');
          const box = new state.Token('html_inline', '', 0);
          box.content = `<span class="nya-checkbox${checked ? ' is-checked' : ''}" aria-hidden="true">${checked ? '✓' : ''}</span>`;
          children.unshift(box);
        }
      }
    }
  });
}

// MARK: - Configure MarkdownIt Instance

const md = new MarkdownIt({
  html: true,
  linkify: true,
  typographer: false,
  breaks: false,
});

md.use(markdownItFootnote);
md.use(mathPlugin);
md.use(calloutPlugin);
md.use(taskListPlugin);

// Custom fence rendering (Mermaid, Math, Syntax-Highlighted Code Cards)
md.renderer.rules.fence = (tokens, idx) => {
  const token = tokens[idx];
  const info = token.info.trim();
  const lang = info.split(/\s+/)[0].toLowerCase();
  const raw = token.content;

  if (lang === 'mermaid') {
    const encoded = encodeURIComponent(raw);
    return `<div class="nya-mermaid-card" data-nya-n="${activeRenderNonce}" data-mermaid="${encoded}">
      <div class="nya-mermaid-toolbar">
        <span class="nya-mermaid-badge">mermaid</span>
        <div class="nya-mermaid-actions">
          <button type="button" class="nya-btn" data-mmd-action="zoom" title="Zoom &amp; Pan">Zoom</button>
          <button type="button" class="nya-btn" data-mmd-action="toggle-code" title="Toggle Source">Code</button>
          <button type="button" class="nya-btn" data-mmd-action="copy-source" title="Copy Mermaid Source">Copy</button>
          <button type="button" class="nya-btn" data-mmd-action="copy-svg" title="Copy SVG">SVG</button>
        </div>
      </div>
      <div class="nya-mermaid-viewport"><div class="nya-mermaid-loading">Rendering diagram…</div></div>
      <pre class="nya-mermaid-source" hidden><code>${escapeHTML(raw)}</code></pre>
      <div class="nya-mermaid-error" hidden></div>
    </div>`;
  }

  if (lang === 'math') {
    try {
      const rendered = katex.renderToString(raw.trim(), {
        ...KATEX_SAFE_OPTIONS,
        displayMode: true,
      });
      return `<div class="nya-math-block" data-nya-n="${activeRenderNonce}">${rendered}</div>`;
    } catch {
      return `<div class="nya-math-block"><code class="nya-math-error">${escapeHTML(raw)}</code></div>`;
    }
  }

  let highlighted: string;
  if (lang && hljs.getLanguage(lang) && isSafeForHighlight(raw)) {
    try {
      highlighted = hljs.highlight(raw, { language: lang, ignoreIllegals: true }).value;
    } catch {
      highlighted = escapeHTML(raw);
    }
  } else {
    highlighted = escapeHTML(raw);
  }

  const label = lang || 'code';
  return `<div class="nya-code-card" data-nya-n="${activeRenderNonce}">
    <div class="nya-code-header">
      <span class="nya-code-lang">${escapeHTML(label)}</span>
      <button type="button" class="nya-code-copy" data-copy-code="1">Copy</button>
    </div>
    <pre class="nya-code-pre"><code class="hljs">${highlighted}</code></pre>
  </div>`;
};

// Custom image rendering: auto-upgrade video & audio syntax sugar ![title](./demo.mp4)
const defaultImageRenderer = md.renderer.rules.image;
md.renderer.rules.image = (tokens, idx, options, env, self) => {
  const token = tokens[idx];
  const src = token.attrGet('src') || '';
  const alt = self.renderInlineAsText(token.children || [], options, env);
  const title = token.attrGet('title') || '';
  const ext = extractExtension(src);

  if (VIDEO_EXTS.has(ext)) {
    const caption = alt || title;
    const capHTML = caption ? `<figcaption>${escapeHTML(caption)}</figcaption>` : '';
    return `<figure class="nya-media-figure"><video controls playsinline preload="metadata" src="${escapeHTML(src)}"></video>${capHTML}</figure>`;
  }

  if (AUDIO_EXTS.has(ext)) {
    const label = alt || title || extractFilename(src);
    return `<figure class="nya-audio-figure"><div class="nya-audio-label">${escapeHTML(label)}</div><audio controls preload="metadata" src="${escapeHTML(src)}"></audio></figure>`;
  }

  token.attrSet('loading', 'lazy');
  if (defaultImageRenderer) {
    return defaultImageRenderer(tokens, idx, options, env, self);
  }
  return self.renderToken(tokens, idx, options);
};

// MARK: - DOMPurify Configuration & Style/SVG Defense-in-Depth

const PURIFY_CONFIG: DOMPurifyConfig = {
  USE_PROFILES: { html: true, svg: true, svgFilters: false, mathMl: true },
  ADD_TAGS: ['video', 'audio', 'source', 'track', 'picture', 'figure', 'figcaption', 'details', 'summary', 'mark', 'kbd', 'abbr'],
  ADD_ATTR: [
    'controls', 'playsinline', 'preload', 'poster', 'loop', 'muted', 'width', 'height', 'align',
    'open', 'loading', 'srcset', 'media', 'type', 'target', 'rel', 'hidden', 'preserveAspectRatio',
    'data-nya-n', 'data-mermaid', 'data-callout', 'data-checked', 'data-copy-code', 'data-mmd-action',
  ],
  FORBID_TAGS: ['script', 'iframe', 'object', 'embed', 'form', 'input', 'textarea', 'select', 'meta', 'base', 'link', 'style', 'foreignObject'],
  FORBID_ATTR: ['onerror', 'onload', 'onclick', 'onmouseover', 'onfocus', 'onblur', 'autoplay'],
};

const MERMAID_SVG_PURIFY_CONFIG: DOMPurifyConfig = {
  USE_PROFILES: { svg: true, svgFilters: false, html: false },
  ADD_TAGS: ['style'],
  ADD_ATTR: ['xlink:href', 'preserveAspectRatio'],
  FORBID_TAGS: ['foreignObject', 'script', 'iframe', 'object', 'embed', 'animate', 'set'],
  FORBID_ATTR: ['onerror', 'onload', 'onclick', 'onmouseover', 'onfocus', 'onblur', 'onanimationstart'],
};

const KATEX_ALLOWED_STYLE_PROPS = new Set([
  'width', 'min-width', 'max-width', 'height', 'min-height', 'max-height',
  'top', 'bottom', 'left', 'right',
  'margin', 'margin-top', 'margin-bottom', 'margin-left', 'margin-right',
  'padding', 'padding-top', 'padding-bottom', 'padding-left', 'padding-right',
  'border-top-width', 'border-bottom-width', 'border-left-width', 'border-right-width',
  'border-color', 'border-bottom-style', 'border-top-style', 'border-left-style', 'border-right-style',
  'vertical-align', 'font-size', 'font-style', 'font-weight', 'color', 'background-color',
  'display', 'position', 'text-align', 'transform',
]);

const DANGEROUS_CSS_VALUE_RE = /(@import|expression\s*\(|-moz-binding|behavior\s*:|javascript\s*:|vbscript\s*:|(?:-webkit-)?image-set\s*\(|cross-fade\s*\()/i;
const DANGEROUS_CSS_BLOCK_GLOBAL_RE = /(@import\b[^;]*(?:;|$)|expression\s*\([^)]*\)|-moz-binding\s*:[^;]*(?:;|$)|behavior\s*:[^;]*(?:;|$)|(?:javascript|vbscript)\s*:[^;)]*|(?:-webkit-)?image-set\s*\([^)]*\)|cross-fade\s*\([^)]*\)|position\s*:\s*(?:fixed|sticky)\b[^;]*(?:;|$))/gi;
const CSS_URL_CALL_RE = /url\s*\(([^)]*)\)/gi;
const CSS_ESCAPE_RE = /\\([0-9a-fA-F]{1,6})\s?|\\([^\n\r\f0-9a-fA-F])/g;

function decodeCSSBackslashEscapes(css: string): string {
  return css.replace(CSS_ESCAPE_RE, (_match, hex?: string, literal?: string) => {
    if (hex) {
      const cp = parseInt(hex, 16);
      if (Number.isFinite(cp) && cp > 0 && cp <= 0x10ffff) {
        try {
          return String.fromCodePoint(cp);
        } catch {
          return '';
        }
      }
      return '';
    }
    return literal ?? '';
  });
}

function sanitizeCSSUrls(css: string): string {
  let prev = '';
  let cur = decodeCSSBackslashEscapes(css.replace(/\/\*[\s\S]*?\*\//g, ''));
  for (let pass = 0; pass < 4 && cur !== prev; pass++) {
    prev = cur;
    cur = cur
      .replace(/\/\*[\s\S]*?\*\//g, '')
      .replace(DANGEROUS_CSS_BLOCK_GLOBAL_RE, '')
      .replace(CSS_URL_CALL_RE, (_match, rawArg: string) => {
        const inner = rawArg.trim().replace(/^['"]|['"]$/g, '').trim();
        if (/^#[A-Za-z0-9_-]+$/.test(inner)) {
          return `url(${inner})`;
        }
        return 'none';
      });
  }
  return cur;
}

function sanitizeInlineStyle(rawStyle: string, mode: 'katex' | 'table-cell' | 'mermaid-svg'): string {
  const cleaned = decodeCSSBackslashEscapes(rawStyle.replace(/\/\*[\s\S]*?\*\//g, ''));
  const kept: string[] = [];
  for (const decl of cleaned.split(';')) {
    const colonIdx = decl.indexOf(':');
    if (colonIdx <= 0) continue;
    const prop = decl.slice(0, colonIdx).trim().toLowerCase();
    const val = decl.slice(colonIdx + 1).trim();
    if (!prop || !val) continue;
    if (DANGEROUS_CSS_VALUE_RE.test(val)) continue;

    if (mode === 'table-cell') {
      if (prop === 'text-align' && /^(left|center|right)$/i.test(val)) {
        kept.push(`text-align:${val.toLowerCase()}`);
      }
      continue;
    }

    if (mode === 'katex') {
      if (!KATEX_ALLOWED_STYLE_PROPS.has(prop)) continue;
      if (/url\s*\(/i.test(val)) continue;
      if (prop === 'position' && !/^(relative|absolute|static)$/i.test(val)) continue;
      kept.push(`${prop}:${val}`);
      continue;
    }

    // mermaid-svg
    if (prop === 'position' && /^(fixed|sticky)$/i.test(val)) continue;
    const safeVal = sanitizeCSSUrls(val);
    kept.push(`${prop}:${safeVal}`);
  }
  return kept.join(';');
}

let activeSanitizeMode: 'markdown' | 'mermaid-svg' = 'markdown';

DOMPurify.addHook('uponSanitizeAttribute', (node, data) => {
  const attrName = data.attrName.toLowerCase();

  if (attrName === 'href' || attrName === 'xlink:href') {
    const trimmed = (data.attrValue || '').trim();
    if (/^(javascript|vbscript|data):/i.test(trimmed)) {
      data.keepAttr = false;
      data.attrValue = '';
    }
    return;
  }

  if (attrName !== 'style') return;

  if (activeSanitizeMode === 'mermaid-svg') {
    const safe = sanitizeInlineStyle(data.attrValue || '', 'mermaid-svg');
    if (!safe) {
      data.keepAttr = false;
      data.attrValue = '';
    } else {
      data.attrValue = safe;
    }
    return;
  }

  // Markdown mode: restrict `style` strictly to verified KaTeX math containers & GFM table alignment.
  if (node instanceof Element) {
    if (
      activeRenderNonce &&
      node.closest(
        `[data-nya-n="${activeRenderNonce}"].nya-math-inline, [data-nya-n="${activeRenderNonce}"].nya-math-block`
      )
    ) {
      const safe = sanitizeInlineStyle(data.attrValue || '', 'katex');
      if (!safe) {
        data.keepAttr = false;
        data.attrValue = '';
      } else {
        data.attrValue = safe;
      }
      return;
    }

    if (node.tagName === 'TH' || node.tagName === 'TD') {
      const safe = sanitizeInlineStyle(data.attrValue || '', 'table-cell');
      if (!safe) {
        data.keepAttr = false;
        data.attrValue = '';
      } else {
        data.attrValue = safe;
      }
      return;
    }
  }

  data.keepAttr = false;
  data.attrValue = '';
});

export function sanitizeMermaidSVG(rawSVG: string): string {
  const prevMode = activeSanitizeMode;
  activeSanitizeMode = 'mermaid-svg';
  let sanitized: string;
  try {
    sanitized = DOMPurify.sanitize(rawSVG, MERMAID_SVG_PURIFY_CONFIG);
  } finally {
    activeSanitizeMode = prevMode;
  }

  const tpl = document.createElement('template');
  tpl.innerHTML = sanitized;
  tpl.content.querySelectorAll('foreignObject, script, iframe, object, embed').forEach((el) => el.remove());
  tpl.content.querySelectorAll('style').forEach((styleEl) => {
    const rawCss = styleEl.textContent || '';
    styleEl.textContent = sanitizeCSSUrls(rawCss);
  });
  return tpl.innerHTML;
}

export function renderMarkdownToSanitizedHTML(markdown: string, nonce?: string): { html: string; nonce: string } {
  const renderNonce = nonce ?? generateRenderNonce();
  activeRenderNonce = renderNonce;
  const rawHTML = md.render(markdown || '');
  const prevMode = activeSanitizeMode;
  activeSanitizeMode = 'markdown';
  try {
    const cleanHTML = DOMPurify.sanitize(rawHTML, PURIFY_CONFIG);
    return { html: cleanHTML, nonce: renderNonce };
  } finally {
    activeSanitizeMode = prevMode;
  }
}

// MARK: - Mermaid Lazy Loader & Serialized Rendering Engine

let mermaidLoadPromise: Promise<typeof window.mermaid> | null = null;
let mermaidRenderQueue: Promise<void> = Promise.resolve();
let currentIsDark = true;
let renderGeneration = 0;
let mermaidObserver: IntersectionObserver | null = null;

function loadMermaid(): Promise<typeof window.mermaid> {
  if (window.mermaid) return Promise.resolve(window.mermaid);
  if (mermaidLoadPromise) return mermaidLoadPromise;

  mermaidLoadPromise = new Promise((resolve, reject) => {
    const script = document.createElement('script');
    script.src = '/assets/mermaid.min.js';
    script.async = true;
    script.onload = () => {
      if (window.mermaid) {
        resolve(window.mermaid);
      } else {
        mermaidLoadPromise = null;
        reject(new Error('Mermaid failed to register global object'));
      }
    };
    script.onerror = () => {
      mermaidLoadPromise = null;
      reject(new Error('Failed to load bundled mermaid.min.js'));
    };
    document.head.appendChild(script);
  });
  return mermaidLoadPromise;
}

export function buildMermaidConfig(isDark: boolean): Record<string, unknown> {
  const fontStack = '-apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", sans-serif';
  return {
    startOnLoad: false,
    securityLevel: 'strict',
    suppressErrorRendering: true,
    htmlLabels: false,
    flowchart: { htmlLabels: false },
    class: { htmlLabels: false },
    secure: [
      'secure',
      'securityLevel',
      'startOnLoad',
      'maxTextSize',
      'suppressErrorRendering',
      'maxEdges',
      'htmlLabels',
      'themeCSS',
      'fontFamily',
      'themeVariables',
    ],
    fontFamily: fontStack,
    theme: isDark ? 'dark' : 'default',
    themeVariables: isDark
      ? {
          darkMode: true,
          background: '#15171B',
          primaryColor: '#25324A',
          primaryTextColor: '#E8ECF2',
          primaryBorderColor: '#4F77B8',
          lineColor: '#7E8BA3',
          secondaryColor: '#222730',
          tertiaryColor: '#1B1F27',
          mainBkg: '#1E232C',
          nodeBorder: '#4F77B8',
          clusterBkg: '#191D24',
          clusterBorder: '#3B4659',
          titleColor: '#E8ECF2',
          edgeLabelBackground: '#1C1E22',
          actorBkg: '#1E232C',
          actorBorder: '#4F77B8',
          actorTextColor: '#E8ECF2',
          signalColor: '#9AA8C0',
          signalTextColor: '#E8ECF2',
          noteBkgColor: '#282C34',
          noteBorderColor: '#566074',
          noteTextColor: '#E8ECF2',
          fontFamily: fontStack,
        }
      : {
          darkMode: false,
          background: '#F4F4F2',
          primaryColor: '#E6F0FC',
          primaryTextColor: '#1D222B',
          primaryBorderColor: '#4A7BC8',
          lineColor: '#5B677B',
          secondaryColor: '#EFEFED',
          tertiaryColor: '#F8F8F6',
          mainBkg: '#FFFFFF',
          nodeBorder: '#4A7BC8',
          clusterBkg: '#F1F2F4',
          clusterBorder: '#C7CDD8',
          titleColor: '#1D222B',
          edgeLabelBackground: '#FBFBFA',
          fontFamily: fontStack,
        },
  };
}

function configureMermaid(isDark: boolean): void {
  if (!window.mermaid) return;
  window.mermaid.initialize(buildMermaidConfig(isDark));
}

function enqueueMermaidRender(card: HTMLElement, gen: number, index: number): void {
  mermaidRenderQueue = mermaidRenderQueue.then(() => renderMermaidCardSerialized(card, gen, index));
}

async function renderMermaidCardSerialized(card: HTMLElement, gen: number, index: number): Promise<void> {
  if (gen !== renderGeneration || !card.isConnected) return;
  const rawEncoded = card.getAttribute('data-mermaid') || '';
  const source = safeDecodeURIComponent(rawEncoded).trim();
  const viewport = card.querySelector<HTMLElement>('.nya-mermaid-viewport');
  const sourcePre = card.querySelector<HTMLElement>('.nya-mermaid-source');
  const errorBox = card.querySelector<HTMLElement>('.nya-mermaid-error');
  if (!viewport || !source) return;

  const themeForRender = currentIsDark;
  try {
    const mmd = await loadMermaid();
    if (gen !== renderGeneration || !mmd || !card.isConnected) return;
    configureMermaid(themeForRender);

    const svgId = `nya-mmd-${gen}-${index}-${generateRenderNonce().slice(0, 8)}`;
    const { svg } = await mmd.render(svgId, source);
    if (gen !== renderGeneration || !card.isConnected) return;

    const cleanSvg = sanitizeMermaidSVG(svg);
    viewport.innerHTML = cleanSvg;
    const svgEl = viewport.querySelector('svg');
    if (svgEl) {
      svgEl.removeAttribute('height');
      svgEl.style.maxWidth = '100%';
      svgEl.style.height = 'auto';
    }
    card.dataset.renderedTheme = themeForRender ? 'dark' : 'light';
    card.dataset.rendered = '1';
    if (errorBox) {
      errorBox.hidden = true;
      errorBox.textContent = '';
    }

    // If appearance switched while this diagram was rendering, re-queue in the new theme.
    if (themeForRender !== currentIsDark) {
      enqueueMermaidRender(card, gen, index);
    }
  } catch (err: unknown) {
    if (gen !== renderGeneration || !card.isConnected) return;
    const message = err instanceof Error ? err.message : String(err);
    viewport.innerHTML = '';
    viewport.hidden = true;
    if (errorBox) {
      errorBox.hidden = false;
      errorBox.innerHTML = `<strong>Mermaid syntax error</strong><span>${escapeHTML(message)}</span>`;
    }
    if (sourcePre) {
      sourcePre.hidden = false;
    }
    document.querySelectorAll('body > [id^="dnya-mmd-"], body > [id^="nya-mmd-"]').forEach((n) => n.remove());
  }
}

function scheduleMermaidRendering(root: HTMLElement, gen: number, nonce: string): void {
  if (mermaidObserver) {
    mermaidObserver.disconnect();
    mermaidObserver = null;
  }
  const cards = Array.from(root.querySelectorAll<HTMLElement>(`.nya-mermaid-card[data-nya-n="${nonce}"]`));
  if (cards.length === 0) return;

  if (cards.length <= 4) {
    cards.forEach((card, idx) => enqueueMermaidRender(card, gen, idx));
    return;
  }

  mermaidObserver = new IntersectionObserver(
    (entries) => {
      for (const entry of entries) {
        if (!entry.isIntersecting) continue;
        const el = entry.target as HTMLElement;
        mermaidObserver?.unobserve(el);
        const idx = cards.indexOf(el);
        enqueueMermaidRender(el, gen, idx >= 0 ? idx : 0);
      }
    },
    { rootMargin: '420px 0px' }
  );
  cards.forEach((card) => mermaidObserver?.observe(card));
}

// MARK: - Interactive Pan / Zoom Lightbox (Mouse + Wheel + Touch Pinch)

interface LightboxState {
  open: boolean;
  scale: number;
  tx: number;
  ty: number;
  dragging: boolean;
  startX: number;
  startY: number;
  startTx: number;
  startTy: number;
  kind: 'image' | 'svg';
  copyPayload: string;
  originalSrc?: string;
  pointers: Map<number, { x: number; y: number }>;
  pinchStartDist: number;
  pinchStartScale: number;
}

const lb: LightboxState = {
  open: false,
  scale: 1,
  tx: 0,
  ty: 0,
  dragging: false,
  startX: 0,
  startY: 0,
  startTx: 0,
  startTy: 0,
  kind: 'image',
  copyPayload: '',
  pointers: new Map(),
  pinchStartDist: 0,
  pinchStartScale: 1,
};

function updateLightboxTransform(): void {
  if (lbContentEl) {
    lbContentEl.style.transform = `translate(${lb.tx}px, ${lb.ty}px) scale(${lb.scale})`;
  }
  if (lbZoomEl) {
    lbZoomEl.textContent = `${Math.round(lb.scale * 100)}%`;
  }
}

function openLightboxImage(src: string, alt: string, originalSrc?: string): void {
  if (!lbOverlayEl || !lbContentEl) return;

  lbContentEl.innerHTML = '';
  const img = document.createElement('img');
  img.src = src;
  img.alt = alt;
  img.draggable = false;
  lbContentEl.appendChild(img);

  lb.open = true;
  lb.scale = 1;
  lb.tx = 0;
  lb.ty = 0;
  lb.kind = 'image';
  lb.copyPayload = src;
  lb.originalSrc = originalSrc || src;
  lb.pointers.clear();
  if (lbCopyEl) lbCopyEl.textContent = 'Copy Image';

  updateLightboxTransform();
  lbOverlayEl.hidden = false;
  postToSwift({ type: 'lightbox', open: true });
}

function openLightboxSVG(svgMarkup: string): void {
  if (!lbOverlayEl || !lbContentEl) return;

  const cleanSvg = sanitizeMermaidSVG(svgMarkup);
  lbContentEl.innerHTML = '';
  const holder = document.createElement('div');
  holder.className = 'nya-lightbox-svg-holder';
  holder.innerHTML = cleanSvg;
  const svgEl = holder.querySelector('svg');
  if (svgEl) {
    svgEl.style.maxWidth = '88vw';
    svgEl.style.maxHeight = '80vh';
    svgEl.style.width = 'auto';
    svgEl.style.height = 'auto';
  }
  lbContentEl.appendChild(holder);

  lb.open = true;
  lb.scale = 1;
  lb.tx = 0;
  lb.ty = 0;
  lb.kind = 'svg';
  lb.copyPayload = cleanSvg;
  lb.originalSrc = undefined;
  lb.pointers.clear();
  if (lbCopyEl) lbCopyEl.textContent = 'Copy SVG';

  updateLightboxTransform();
  lbOverlayEl.hidden = false;
  postToSwift({ type: 'lightbox', open: true });
}

function closeLightbox(): void {
  if (!lb.open) return;
  lb.open = false;
  lb.pointers.clear();
  if (lbOverlayEl) lbOverlayEl.hidden = true;
  if (lbContentEl) lbContentEl.innerHTML = '';
  postToSwift({ type: 'lightbox', open: false });
}

function computeActualScale(): number {
  const img = lbContentEl?.querySelector<HTMLImageElement>('img');
  if (img && img.naturalWidth > 0 && img.clientWidth > 0) {
    const dpr = window.devicePixelRatio || 1;
    const ratio = img.naturalWidth / (img.clientWidth * dpr);
    return Math.min(10, Math.max(0.25, ratio > 1.05 ? ratio : Math.max(1, img.naturalWidth / img.clientWidth)));
  }
  return 2;
}

function pointerDistance(a: { x: number; y: number }, b: { x: number; y: number }): number {
  return Math.hypot(a.x - b.x, a.y - b.y);
}

function initLightboxEvents(): void {
  if (!lbOverlayEl || !lbStageEl) return;

  lbCloseEl?.addEventListener('click', closeLightbox);

  lbStageEl.addEventListener('click', (e) => {
    if (e.target === lbStageEl) closeLightbox();
  });

  lbStageEl.addEventListener('dblclick', () => {
    if (Math.abs(lb.scale - 1) < 0.05 && lb.tx === 0 && lb.ty === 0) {
      lb.scale = computeActualScale();
    } else {
      lb.scale = 1;
      lb.tx = 0;
      lb.ty = 0;
    }
    updateLightboxTransform();
  });

  lbStageEl.addEventListener(
    'wheel',
    (e) => {
      if (!lb.open) return;
      e.preventDefault();
      const factor = e.ctrlKey ? Math.exp(-e.deltaY * 0.012) : Math.exp(-e.deltaY * 0.004);
      lb.scale = Math.min(10, Math.max(0.2, lb.scale * factor));
      updateLightboxTransform();
    },
    { passive: false }
  );

  lbStageEl.addEventListener('pointerdown', (e) => {
    if (e.pointerType === 'mouse' && e.button !== 0) return;
    if (e.target === lbStageEl && e.pointerType === 'mouse') return;
    lbStageEl.setPointerCapture(e.pointerId);
    lb.pointers.set(e.pointerId, { x: e.clientX, y: e.clientY });

    if (lb.pointers.size === 2) {
      const [p1, p2] = Array.from(lb.pointers.values());
      lb.pinchStartDist = Math.max(1, pointerDistance(p1, p2));
      lb.pinchStartScale = lb.scale;
      lb.dragging = false;
      lbStageEl.classList.remove('is-dragging');
    } else if (lb.pointers.size === 1) {
      lb.dragging = true;
      lb.startX = e.clientX;
      lb.startY = e.clientY;
      lb.startTx = lb.tx;
      lb.startTy = lb.ty;
      lbStageEl.classList.add('is-dragging');
    }
  });

  lbStageEl.addEventListener('pointermove', (e) => {
    if (!lb.pointers.has(e.pointerId)) return;
    lb.pointers.set(e.pointerId, { x: e.clientX, y: e.clientY });

    if (lb.pointers.size === 2) {
      const [p1, p2] = Array.from(lb.pointers.values());
      const dist = pointerDistance(p1, p2);
      if (lb.pinchStartDist > 0) {
        lb.scale = Math.min(10, Math.max(0.2, lb.pinchStartScale * (dist / lb.pinchStartDist)));
        updateLightboxTransform();
      }
      return;
    }

    if (lb.dragging) {
      lb.tx = lb.startTx + (e.clientX - lb.startX);
      lb.ty = lb.startTy + (e.clientY - lb.startY);
      updateLightboxTransform();
    }
  });

  const endPointer = (e: PointerEvent) => {
    lb.pointers.delete(e.pointerId);
    if (lb.pointers.size < 2) {
      lb.pinchStartDist = 0;
    }
    if (lb.pointers.size === 0) {
      lb.dragging = false;
      lbStageEl.classList.remove('is-dragging');
    }
  };
  lbStageEl.addEventListener('pointerup', endPointer);
  lbStageEl.addEventListener('pointercancel', endPointer);

  lbControlsEl?.addEventListener('click', (e) => {
    const btn = (e.target as HTMLElement).closest<HTMLButtonElement>('button[data-action]');
    if (!btn) return;
    const action = btn.dataset.action;
    if (action === 'zoom-in') {
      lb.scale = Math.min(10, lb.scale * 1.25);
      updateLightboxTransform();
    } else if (action === 'zoom-out') {
      lb.scale = Math.max(0.2, lb.scale / 1.25);
      updateLightboxTransform();
    } else if (action === 'reset') {
      lb.scale = 1;
      lb.tx = 0;
      lb.ty = 0;
      updateLightboxTransform();
    } else if (action === 'actual') {
      lb.scale = computeActualScale();
      lb.tx = 0;
      lb.ty = 0;
      updateLightboxTransform();
    } else if (action === 'copy') {
      if (lb.kind === 'svg') {
        postToSwift({ type: 'copyText', text: lb.copyPayload, toast: 'Copied SVG' });
      } else {
        postToSwift({ type: 'copyImage', src: lb.copyPayload, originalSrc: lb.originalSrc || '' });
      }
    }
  });

  window.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && lb.open) {
      e.preventDefault();
      closeLightbox();
    }
  });
}

// MARK: - Delegated Link Interception (Covers HTML `<a href>` and Mermaid SVG `<a xlink:href>`)

function extractAnchorHref(anchor: Element): string {
  return (
    anchor.getAttribute('href') ??
    anchor.getAttributeNS('http://www.w3.org/1999/xlink', 'href') ??
    anchor.getAttribute('xlink:href') ??
    ''
  ).trim();
}

export function handleDelegatedLinkClick(e: Event, rootEl: HTMLElement | null = shellRootEl): void {
  const target = e.target;
  if (!(target instanceof Element)) return;
  const anchor = target.closest('a');
  if (!anchor) return;
  const href = extractAnchorHref(anchor);
  if (!href) return;

  if (href.startsWith('#')) {
    const targetId = safeDecodeURIComponent(href.slice(1));
    const dest =
      (targetId ? rootEl?.querySelector(`[id="${CSS.escape(targetId)}"]`) : null) ||
      (targetId ? rootEl?.querySelector(`[name="${CSS.escape(targetId)}"]`) : null);
    if (dest) {
      e.preventDefault();
      dest.scrollIntoView({ behavior: 'smooth', block: 'start' });
    }
    return;
  }

  e.preventDefault();
  e.stopPropagation();
  if (/^(javascript|vbscript|data):/i.test(href)) return;
  postToSwift({ type: 'openLink', href });
}

function initDelegatedLinkInterception(): void {
  shellRootEl?.addEventListener('click', (e) => handleDelegatedLinkClick(e, shellRootEl), true);
  lbContentEl?.addEventListener('click', (e) => handleDelegatedLinkClick(e, shellRootEl), true);
}

// MARK: - Detached Fragment Hydration (Zero Spurious 404s, Full `<video><source>` Support)

function hydrateDetachedFragment(fragment: DocumentFragment, assetMap: Record<string, string>, nonce: string): void {
  // 0. Strip spoofed viewer attributes from untrusted raw HTML nodes lacking the active render nonce
  fragment.querySelectorAll<HTMLElement>('[data-mermaid], [data-callout], [data-copy-code], [data-mmd-action]').forEach((el) => {
    const owner = el.closest<HTMLElement>(`[data-nya-n="${nonce}"]`);
    if (!owner) {
      el.removeAttribute('data-mermaid');
      el.removeAttribute('data-callout');
      el.removeAttribute('data-copy-code');
      el.removeAttribute('data-mmd-action');
      el.classList.remove('nya-mermaid-card', 'nya-callout', 'nya-code-card');
    }
  });

  // 1. Insert callout headers on verified callouts
  fragment.querySelectorAll<HTMLElement>(`blockquote[data-callout][data-nya-n="${nonce}"]`).forEach((bq) => {
    const kind = bq.getAttribute('data-callout') || 'note';
    const meta = CALLOUT_META[kind];
    if (!meta) return;
    const title = document.createElement('div');
    title.className = 'nya-callout-title';
    title.innerHTML = `${meta.icon}<span>${meta.label}</span>`;
    bq.prepend(title);
    const firstP = title.nextElementSibling;
    if (firstP && firstP.tagName === 'P' && !firstP.textContent?.trim() && firstP.children.length === 0) {
      firstP.remove();
    }
  });

  // 2. Rewrite media URLs BEFORE connecting to live DOM so `<video><source>` & `<picture>` load cleanly!
  fragment.querySelectorAll<HTMLImageElement>('img').forEach((img) => {
    const orig = img.getAttribute('src') || '';
    if (orig) {
      img.setAttribute('data-original-src', orig);
      img.setAttribute('src', resolveAssetURL(orig, assetMap));
    }
    const srcset = img.getAttribute('srcset');
    if (srcset) {
      img.setAttribute('srcset', rewriteSrcset(srcset, assetMap));
    }
    img.addEventListener('error', () => {
      if (img.dataset.fallbackApplied) return;
      img.dataset.fallbackApplied = '1';
      const pill = document.createElement('span');
      pill.className = 'nya-broken-media';
      const label = img.alt ? `${img.alt} (${orig})` : orig;
      pill.textContent = `Image unavailable: ${label}`;
      img.replaceWith(pill);
    });

    if (!img.closest('a')) {
      img.classList.add('nya-zoomable-img');
      img.addEventListener('click', () => {
        openLightboxImage(img.currentSrc || img.src, img.alt || '', orig);
      });
    }
  });

  fragment.querySelectorAll<HTMLSourceElement>('source').forEach((srcEl) => {
    const raw = srcEl.getAttribute('src');
    if (raw) {
      srcEl.setAttribute('data-original-src', raw);
      srcEl.setAttribute('src', resolveAssetURL(raw, assetMap));
    }
    const srcset = srcEl.getAttribute('srcset');
    if (srcset) {
      srcEl.setAttribute('srcset', rewriteSrcset(srcset, assetMap));
    }
  });

  const wireMediaElement = (media: HTMLMediaElement, kind: 'video' | 'audio') => {
    const rawAttr = media.getAttribute('src') || '';
    const firstSourceOrig = media.querySelector('source')?.getAttribute('data-original-src') || '';
    const orig = rawAttr || firstSourceOrig;
    if (rawAttr) {
      media.setAttribute('data-original-src', rawAttr);
      media.setAttribute('src', resolveAssetURL(rawAttr, assetMap));
    }
    if (media instanceof HTMLVideoElement) {
      const poster = media.getAttribute('poster');
      if (poster) media.setAttribute('poster', resolveAssetURL(poster, assetMap));
      media.playsInline = true;
    }
    media.controls = true;
    if (!media.getAttribute('preload')) {
      media.setAttribute('preload', 'metadata');
    }

    const showFallback = () => {
      if (media.dataset.fallbackApplied) return;
      media.dataset.fallbackApplied = '1';
      const card = document.createElement('div');
      card.className = 'nya-media-fallback';
      const title = document.createElement('span');
      title.textContent = `${kind === 'video' ? 'Video' : 'Audio'} cannot play inline: ${extractFilename(orig)}`;
      card.appendChild(title);
      if (orig && !isExternalOrDataURL(orig)) {
        const btn = document.createElement('button');
        btn.type = 'button';
        btn.className = 'nya-btn';
        btn.textContent = 'Open File';
        btn.addEventListener('click', () => postToSwift({ type: 'openLink', href: orig }));
        card.appendChild(btn);
      }
      media.replaceWith(card);
    };

    media.addEventListener('error', showFallback);
    const lastSource = media.querySelector('source:last-of-type');
    lastSource?.addEventListener('error', showFallback);
  };

  fragment.querySelectorAll<HTMLVideoElement>('video').forEach((v) => wireMediaElement(v, 'video'));
  fragment.querySelectorAll<HTMLAudioElement>('audio').forEach((a) => wireMediaElement(a, 'audio'));

  // 3. Link clicks are intercepted via delegated capture listeners on `shellRootEl` and `lbContentEl`
  //    so dynamically rendered Mermaid SVG `<a href>` / `<a xlink:href>` nodes are covered as well.

  // 4. Wire verified code copy buttons
  fragment.querySelectorAll<HTMLButtonElement>(`.nya-code-card[data-nya-n="${nonce}"] button[data-copy-code]`).forEach((btn) => {
    btn.addEventListener('click', () => {
      const codeEl = btn.closest('.nya-code-card')?.querySelector('pre code');
      const text = codeEl?.textContent || '';
      postToSwift({ type: 'copyText', text, toast: 'Copied code' });
      btn.textContent = 'Copied';
      btn.classList.add('is-copied');
      window.setTimeout(() => {
        btn.textContent = 'Copy';
        btn.classList.remove('is-copied');
      }, 1400);
    });
  });

  // 5. Wire verified Mermaid card toolbar actions
  fragment.querySelectorAll<HTMLElement>(`.nya-mermaid-card[data-nya-n="${nonce}"]`).forEach((card) => {
    const raw = safeDecodeURIComponent(card.getAttribute('data-mermaid') || '');
    const viewport = card.querySelector<HTMLElement>('.nya-mermaid-viewport');
    const sourcePre = card.querySelector<HTMLElement>('.nya-mermaid-source');

    viewport?.addEventListener('dblclick', () => {
      const svg = viewport.querySelector('svg');
      if (svg) openLightboxSVG(svg.outerHTML);
    });

    card.querySelectorAll<HTMLButtonElement>('button[data-mmd-action]').forEach((btn) => {
      btn.addEventListener('click', () => {
        const action = btn.dataset.mmdAction;
        if (action === 'zoom') {
          const svg = viewport?.querySelector('svg');
          if (svg) openLightboxSVG(svg.outerHTML);
        } else if (action === 'toggle-code') {
          if (!viewport || !sourcePre) return;
          const showingCode = !sourcePre.hidden;
          sourcePre.hidden = showingCode;
          viewport.hidden = !showingCode;
          btn.textContent = showingCode ? 'Code' : 'Diagram';
          btn.classList.toggle('is-active', !showingCode);
        } else if (action === 'copy-source') {
          postToSwift({ type: 'copyText', text: raw, toast: 'Copied Mermaid source' });
        } else if (action === 'copy-svg') {
          const svg = viewport?.querySelector('svg');
          if (svg) {
            postToSwift({ type: 'copyText', text: svg.outerHTML, toast: 'Copied SVG' });
          }
        }
      });
    });
  });

  // 6. Add GitHub-compatible heading anchor IDs (avoid colliding with reserved shell IDs)
  const usedIds = new Map<string, number>();
  const reserved = new Set([
    'nya-root', 'nya-lightbox', 'nya-lightbox-stage', 'nya-lightbox-content',
    'nya-lightbox-close', 'nya-lightbox-controls', 'nya-lightbox-zoom', 'nya-lightbox-copy',
  ]);
  fragment.querySelectorAll<HTMLElement>('h1, h2, h3, h4, h5, h6').forEach((h) => {
    if (h.id && !reserved.has(h.id)) return;
    const base = (h.textContent || '')
      .trim()
      .toLowerCase()
      .replace(/[^\p{L}\p{N}\s-]/gu, '')
      .replace(/\s+/g, '-');
    if (!base) return;
    let candidate = reserved.has(base) ? `heading-${base}` : base;
    const count = usedIds.get(candidate) || 0;
    usedIds.set(candidate, count + 1);
    h.id = count === 0 ? candidate : `${candidate}-${count}`;
  });
}

// MARK: - Appearance Sync

function applyAppearance(payload: AppearancePayload): void {
  const themeChanged = currentIsDark !== payload.isDark;
  currentIsDark = payload.isDark;
  document.documentElement.setAttribute('data-theme', payload.isDark ? 'dark' : 'light');
  document.documentElement.style.setProperty('--nya-code-size', `${Math.max(10, payload.fontSize)}px`);
  if (payload.fontFamily) {
    document.documentElement.style.setProperty(
      '--nya-mono-font',
      `"${payload.fontFamily.replace(/"/g, '')}", ui-monospace, SFMono-Regular, Menlo, monospace`
    );
  }

  if (themeChanged && shellRootEl) {
    const cards = Array.from(shellRootEl.querySelectorAll<HTMLElement>(`.nya-mermaid-card[data-nya-n="${activeRenderNonce}"]`));
    if (cards.length > 0) {
      const gen = renderGeneration;
      cards.forEach((card, idx) => {
        if (card.dataset.rendered === '1') {
          enqueueMermaidRender(card, gen, idx);
        }
      });
    }
  }
}

function releaseActiveMedia(container: HTMLElement): void {
  container.querySelectorAll<HTMLMediaElement>('video, audio').forEach((m) => {
    try {
      m.pause();
      m.removeAttribute('src');
      m.querySelectorAll('source').forEach((s) => s.removeAttribute('src'));
      m.load();
    } catch {
      // ignore
    }
  });
}

// MARK: - Public Entrypoints Called by Swift

window.__nyaRender = (payload: RenderPayload) => {
  renderGeneration += 1;
  const gen = renderGeneration;
  closeLightbox();

  applyAppearance({
    isDark: payload.isDark,
    fontSize: payload.fontSize,
    fontFamily: payload.fontFamily,
  });

  if (!shellRootEl) return;
  releaseActiveMedia(shellRootEl);

  const { html: cleanHTML, nonce } = renderMarkdownToSanitizedHTML(payload.markdown || '');

  // Hydrate inside a detached template before mounting so media URLs are rewritten BEFORE WebKit fetches!
  const tpl = document.createElement('template');
  tpl.innerHTML = cleanHTML;
  hydrateDetachedFragment(tpl.content, payload.assetMap || {}, nonce);

  shellRootEl.replaceChildren(tpl.content);
  scheduleMermaidRendering(shellRootEl, gen, nonce);
  window.scrollTo({ top: 0, left: 0, behavior: 'instant' as ScrollBehavior });
};

window.__nyaSetAppearance = (payload: AppearancePayload) => {
  applyAppearance(payload);
};

window.__nyaCloseLightbox = () => {
  closeLightbox();
};

window.__nyaClear = () => {
  renderGeneration += 1;
  if (mermaidObserver) {
    mermaidObserver.disconnect();
    mermaidObserver = null;
  }
  closeLightbox();
  if (shellRootEl) {
    releaseActiveMedia(shellRootEl);
    shellRootEl.replaceChildren();
  }
};

// Bootstrap
initLightboxEvents();
initDelegatedLinkInterception();
window.__nyaViewerReady = true;
postToSwift({ type: 'ready' });
