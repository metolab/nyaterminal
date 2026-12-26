import fs from 'node:fs';
import path from 'node:path';
import { describe, expect, it, vi, beforeEach } from 'vitest';
import {
  buildMermaidConfig,
  generateRenderNonce,
  handleDelegatedLinkClick,
  isSafeForHighlight,
  renderMarkdownToSanitizedHTML,
  sanitizeMermaidSVG,
} from '../viewer';

describe('preview-web viewer security & rendering hardening', () => {
  beforeEach(() => {
    document.body.innerHTML = '<main id="nya-root" class="nya-markdown"></main>';
  });

  it('generates cryptographic 128-bit hex render nonces', () => {
    const a = generateRenderNonce();
    const b = generateRenderNonce();
    expect(a).toMatch(/^[0-9a-f]{32}$/);
    expect(b).toMatch(/^[0-9a-f]{32}$/);
    expect(a).not.toBe(b);
  });

  it('strips untrusted inline styles and XSS while preserving KaTeX & GFM table alignment', () => {
    const md = [
      '<div style="position:fixed;inset:0;background:url(https://evil.example/x.png)" onclick="alert(1)">hi</div>',
      '<span class="nya-math-inline" style="position:fixed;z-index:9999">spoof</span>',
      '<script>alert(1)</script>',
      '',
      '| Left | Center | Right |',
      '| :--- | :----: | ----: |',
      '| a | b | c |',
      '',
      'Inline math: $E = mc^2$',
    ].join('\n');

    const { html } = renderMarkdownToSanitizedHTML(md);
    const tpl = document.createElement('template');
    tpl.innerHTML = html;

    expect(tpl.content.querySelector('script')).toBeNull();
    const div = tpl.content.querySelector('div');
    expect(div?.getAttribute('style')).toBeNull();
    expect(div?.getAttribute('onclick')).toBeNull();

    const spoof = tpl.content.querySelector('span.nya-math-inline:not([data-nya-n])');
    expect(spoof?.getAttribute('style')).toBeNull();

    const ths = tpl.content.querySelectorAll('th');
    expect(ths.length).toBe(3);
    expect(ths[0].getAttribute('style')).toBe('text-align:left');
    expect(ths[1].getAttribute('style')).toBe('text-align:center');
    expect(ths[2].getAttribute('style')).toBe('text-align:right');

    const realMath = tpl.content.querySelector('span.nya-math-inline[data-nya-n]');
    expect(realMath).not.toBeNull();
    expect(realMath?.querySelector('.katex')).not.toBeNull();
  });

  it('guards KaTeX against macro expansion DoS via maxExpand/maxSize', () => {
    const bomb = '$$\\def\\a{\\a\\a}\\a$$';
    const { html } = renderMarkdownToSanitizedHTML(bomb);
    expect(html).toContain('nya-math-block');
  });

  it('skips highlight.js on huge or ultra-long code blocks', () => {
    expect(isSafeForHighlight('const x = 1;\nconst y = 2;')).toBe(true);
    expect(isSafeForHighlight('a'.repeat(4097))).toBe(false);
    expect(isSafeForHighlight(('x'.repeat(100) + '\n').repeat(1001))).toBe(false);

    const longLine = 'const a = "' + 'x'.repeat(5000) + '";';
    const { html } = renderMarkdownToSanitizedHTML('```js\n' + longLine + '\n```');
    expect(html).not.toContain('hljs-keyword');
    expect(html).toContain('const a =');
  });

  it('configures Mermaid 11 with htmlLabels=false and hardened secure keys', () => {
    const cfg = buildMermaidConfig(true);
    expect(cfg.securityLevel).toBe('strict');
    expect(cfg.htmlLabels).toBe(false);
    expect(cfg.flowchart).toEqual({ htmlLabels: false });
    expect(cfg.class).toEqual({ htmlLabels: false });
    const secure = cfg.secure as string[];
    expect(secure).toContain('securityLevel');
    expect(secure).toContain('htmlLabels');
    expect(secure).toContain('themeCSS');
    expect(secure).toContain('fontFamily');
    expect(secure).toContain('themeVariables');
  });

  it('sanitizes Mermaid SVG: strips foreignObject, multiple @import, CSS escapes, image-set, fixed pos, external url(), preserves local url(#id)', () => {
    const maliciousSvg = `
      <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink">
        <style>
          @import url("https://evil.example/a.css");
          @\\69mport url("https://evil.example/b.css");
          .bg { background: u/*x*/rl("https://evil.example/leak.png"); }
          .esc { background: \\75rl("https://evil.example/esc.png"); }
          .imgset { background-image: image-set("https://evil.example/set.png" 1x); }
          .wkset { background-image: -webkit-image-set("https://evil.example/wk.png" 1x); }
          .overlay { position: fixed; top: 0; }
          .overlay2 { position: sticky; bottom: 0; }
          .expr1 { width: expression(alert(1)); height: expression(alert(2)); }
          .edge { marker-end: url(#arrowhead); }
        </style>
        <foreignObject width="100" height="100"><div xmlns="http://www.w3.org/1999/xhtml"><img src="x" onerror="alert(1)"/></div></foreignObject>
        <a xlink:href="javascript:alert(1)"><text>bad</text></a>
        <a xlink:href="https://example.com/docs"><text>good</text></a>
        <path d="M0 0 L10 10" style="marker-end:url(#arrowhead);background:url(https://evil.example/p.png);background-image:image-set('https://evil.example/s.png' 1x)" />
      </svg>
    `;

    const clean = sanitizeMermaidSVG(maliciousSvg);
    expect(clean.toLowerCase()).not.toContain('foreignobject');
    expect(clean.toLowerCase()).not.toContain('@import');
    expect(clean.toLowerCase()).not.toContain('image-set');
    expect(clean.toLowerCase()).not.toContain('expression(');
    expect(clean.toLowerCase()).not.toMatch(/position\s*:\s*(fixed|sticky)/);
    expect(clean).not.toContain('evil.example');
    expect(clean).not.toContain('javascript:');
    expect(clean).toContain('url(#arrowhead)');
    expect(clean).toContain('https://example.com/docs');
  });

  it('intercepts clicks on HTML a[href] and SVG a[xlink:href] via delegation', () => {
    const postMessage = vi.fn();
    window.webkit = { messageHandlers: { nyaPreview: { postMessage } } };

    const root = document.getElementById('nya-root')!;
    root.innerHTML = `
      <a id="html-link" href="https://example.com/page">Page</a>
      <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink">
        <a id="svg-link" xlink:href="https://example.com/diagram"><text id="svg-text">Node</text></a>
        <a id="js-link" href="javascript:alert(1)"><text id="js-text">Bad</text></a>
      </svg>
    `;
    root.addEventListener('click', (e) => handleDelegatedLinkClick(e, root), true);

    const htmlLink = root.querySelector<HTMLElement>('#html-link')!;
    const e1 = new MouseEvent('click', { bubbles: true, cancelable: true });
    htmlLink.dispatchEvent(e1);
    expect(e1.defaultPrevented).toBe(true);
    expect(postMessage).toHaveBeenCalledWith({ type: 'openLink', href: 'https://example.com/page' });

    const svgText = root.querySelector('#svg-text')!;
    const e2 = new MouseEvent('click', { bubbles: true, cancelable: true });
    svgText.dispatchEvent(e2);
    expect(e2.defaultPrevented).toBe(true);
    expect(postMessage).toHaveBeenCalledWith({ type: 'openLink', href: 'https://example.com/diagram' });

    postMessage.mockClear();
    const jsText = root.querySelector('#js-text')!;
    const e3 = new MouseEvent('click', { bubbles: true, cancelable: true });
    jsText.dispatchEvent(e3);
    expect(e3.defaultPrevented).toBe(true);
    expect(postMessage).not.toHaveBeenCalled();
  });

  it('markdown.html sets no-referrer and omits plaintext http: from CSP', () => {
    const htmlPath = path.resolve(import.meta.dirname, '../markdown.html');
    const content = fs.readFileSync(htmlPath, 'utf8');
    expect(content).toContain('<meta name="referrer" content="no-referrer">');
    const cspMatch = content.match(/http-equiv="Content-Security-Policy"\s+content="([^"]+)"/);
    expect(cspMatch).not.toBeNull();
    expect(cspMatch![1]).not.toMatch(/\bhttp:/);
    expect(cspMatch![1]).toContain('https:');
  });
});
