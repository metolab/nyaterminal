import { build } from 'esbuild';
import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';

const root = path.resolve(import.meta.dirname);
const outDir = path.resolve(root, '../apple/Packages/NyaTerminalKit/Sources/NyaFilesUI/Resources/PreviewWeb');

fs.rmSync(outDir, { recursive: true, force: true });
fs.mkdirSync(path.join(outDir, 'assets/fonts'), { recursive: true });

function writeRawDeflate(srcBuffer, destPath) {
  // Apple Foundation `NSData.decompressed(using: .zlib)` expects raw RFC 1951 deflate!
  const compressed = zlib.deflateRawSync(srcBuffer, { level: 9 });
  fs.writeFileSync(destPath, compressed);
  return { raw: srcBuffer.length, compressed: compressed.length };
}

// 1. Copy HTML shell
fs.copyFileSync(
  path.join(root, 'src/markdown.html'),
  path.join(outDir, 'markdown.html')
);

// 2. Bundle & compress markdown-viewer.js
const jsResult = await build({
  entryPoints: [path.join(root, 'src/viewer.ts')],
  bundle: true,
  minify: true,
  format: 'iife',
  target: ['safari17'],
  write: false,
  legalComments: 'none',
});
const viewerStats = writeRawDeflate(
  Buffer.from(jsResult.outputFiles[0].contents),
  path.join(outDir, 'assets/markdown-viewer.js.z')
);

// 3. Minify viewer.css
const cssResult = await build({
  entryPoints: [path.join(root, 'src/viewer.css')],
  bundle: false,
  minify: true,
  write: false,
});
fs.writeFileSync(path.join(outDir, 'assets/viewer.css'), cssResult.outputFiles[0].contents);

// 4. Copy KaTeX CSS (trimmed to woff2-only for lean offline bundle) + woff2 fonts
const katexDist = path.join(root, 'node_modules/katex/dist');
let katexCss = fs.readFileSync(path.join(katexDist, 'katex.min.css'), 'utf8');
// Keep only woff2 font sources so WebKit never requests stripped woff/ttf fallbacks
katexCss = katexCss.replace(
  /src:url\(fonts\/([^)]+\.woff2)\) format\("woff2"\),url\([^)]+\.woff\) format\("woff"\),url\([^)]+\.ttf\) format\("truetype"\)/g,
  'src:url(fonts/$1) format("woff2")'
);
fs.writeFileSync(path.join(outDir, 'assets/katex.min.css'), katexCss, 'utf8');

let totalFontBytes = 0;
for (const file of fs.readdirSync(path.join(katexDist, 'fonts'))) {
  if (!file.endsWith('.woff2')) continue;
  const src = path.join(katexDist, 'fonts', file);
  const dst = path.join(outDir, 'assets/fonts', file);
  fs.copyFileSync(src, dst);
  totalFontBytes += fs.statSync(dst).size;
}

// 5. Compress official single-file Mermaid bundle (loaded lazily only when mermaid blocks exist)
const mermaidMin = fs.readFileSync(path.join(root, 'node_modules/mermaid/dist/mermaid.min.js'));
const mermaidStats = writeRawDeflate(mermaidMin, path.join(outDir, 'assets/mermaid.min.js.z'));

const kb = (n) => `${(n / 1024).toFixed(1)} KB`;
console.log('Built PreviewWeb assets:');
console.log(`  markdown-viewer.js.z : ${kb(viewerStats.compressed)} (raw ${kb(viewerStats.raw)})`);
console.log(`  mermaid.min.js.z     : ${kb(mermaidStats.compressed)} (raw ${kb(mermaidStats.raw)})`);
console.log(`  katex woff2 fonts    : ${kb(totalFontBytes)}`);
