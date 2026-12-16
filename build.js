// Builds the VPS copy of Office OS into dist/:
//   dist/index.html   the app, with every include inlined
//   dist/assets/      prebuilt Tailwind CSS, fonts, icons and JS libraries, all served from
//                     our own server (no outside CDNs: faster, and nothing third-party can
//                     inject code into the page)
// The Apps Script copy (clasp push) is not affected: it keeps the CDN tags in Index.html.
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { execFileSync } = require('child_process');

const root = __dirname;
const distDir = path.join(root, 'dist');
const assetsDir = path.join(distDir, 'assets');
fs.rmSync(assetsDir, { recursive: true, force: true });
fs.mkdirSync(assetsDir, { recursive: true });

// ------------------------------------------------------------------ inline includes
let html = fs.readFileSync(path.join(root, 'Index.html'), 'utf8');
const includeRegex = /<\?!=\s*include\(['"]([^'"]+)['"]\);\s*\?>/g;
html = html.replace(includeRegex, (match, filename) => {
  const filePath = path.join(root, `${filename}.html`);
  if (!fs.existsSync(filePath)) throw new Error(`Include not found: ${filename}.html`);
  return fs.readFileSync(filePath, 'utf8');
});

// ------------------------------------------------------------------ assets
const nm = (...p) => path.join(root, 'node_modules', ...p);
const version = file => crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex').slice(0, 10);
function copyAsset(src, rel) {
  const dest = path.join(assetsDir, rel);
  fs.mkdirSync(path.dirname(dest), { recursive: true });
  fs.copyFileSync(src, dest);
  return `/assets/${rel}?v=${version(dest)}`;
}

// Tailwind: compiled once here instead of in every browser on every load.
const tailwindBin = nm('tailwindcss', 'lib', 'cli.js');
execFileSync(process.execPath, [tailwindBin, '-c', path.join(root, 'tailwind.config.js'),
  '-i', path.join(root, 'tailwind.input.css'), '-o', path.join(assetsDir, 'app.css'), '--minify'], { stdio: 'inherit' });
const appCss = `/assets/app.css?v=${version(path.join(assetsDir, 'app.css'))}`;

// Font Awesome icons (CSS refers to ../webfonts/).
const faCss = copyAsset(nm('@fortawesome', 'fontawesome-free', 'css', 'all.min.css'), 'fa/css/all.min.css');
for (const f of fs.readdirSync(nm('@fortawesome', 'fontawesome-free', 'webfonts'))) {
  copyAsset(nm('@fortawesome', 'fontawesome-free', 'webfonts', f), `fa/webfonts/${f}`);
}

// Fonts: Inter 400-900 and Plus Jakarta Sans 600-800, latin only (same as the Google Fonts link).
let fontCss = '';
for (const [pkg, family, weights] of [['inter', 'Inter', [400, 500, 600, 700, 800, 900]],
                                       ['plus-jakarta-sans', 'Plus Jakarta Sans', [600, 700, 800]]]) {
  for (const w of weights) {
    const file = `${pkg}-latin-${w}-normal.woff2`;
    const url = copyAsset(nm('@fontsource', pkg, 'files', file), `fonts/${file}`);
    fontCss += `@font-face{font-family:'${family}';font-style:normal;font-weight:${w};font-display:swap;src:url(${url}) format('woff2');}\n`;
  }
}
fs.writeFileSync(path.join(assetsDir, 'fonts.css'), fontCss);
const fontsCss = `/assets/fonts.css?v=${version(path.join(assetsDir, 'fonts.css'))}`;

const vendor = {
  html2pdf: copyAsset(nm('html2pdf.js', 'dist', 'html2pdf.bundle.min.js'), 'vendor/html2pdf.bundle.min.js'),
  xlsx: copyAsset(nm('xlsx', 'dist', 'xlsx.full.min.js'), 'vendor/xlsx.full.min.js'),
  exceljs: copyAsset(nm('exceljs', 'dist', 'exceljs.min.js'), 'vendor/exceljs.min.js'),
  supabase: copyAsset(nm('@supabase', 'supabase-js', 'dist', 'umd', 'supabase.js'), 'vendor/supabase.js'),
  html2canvas: copyAsset(nm('html2canvas', 'dist', 'html2canvas.min.js'), 'vendor/html2canvas.min.js'),
  jspdf: copyAsset(nm('jspdf', 'dist', 'jspdf.umd.min.js'), 'vendor/jspdf.umd.min.js'),
  jszip: copyAsset(nm('jszip', 'dist', 'jszip.min.js'), 'vendor/jszip.min.js'),
};

// ------------------------------------------------------------------ rewrite the page
// Each rule must match exactly once, so a changed Index.html fails the build loudly.
const rules = [
  // Server address + public key for this server; must run before Logic_Core.
  // (the page's own <head> ends its line; the print frame's '<head><title>' does not)
  [/<head>(?=\r?\n)/i, '<head>\n    <script src="/officeos-config.js"></script>'],
  ['<script src="https://cdn.tailwindcss.com"></script>', `<link rel="stylesheet" href="${appCss}">`],
  ['<link href="https://cdnjs.cloudflare.com/ajax/libs/font-awesome/6.0.0/css/all.min.css" rel="stylesheet">',
   `<link rel="stylesheet" href="${faCss}">`],
  [/<link href="https:\/\/fonts\.googleapis\.com\/css2[^"]*" rel="stylesheet">/, `<link rel="stylesheet" href="${fontsCss}">`],
  // Export libraries are only used when someone clicks export/print: let the page show first.
  ['<script src="https://cdnjs.cloudflare.com/ajax/libs/html2pdf.js/0.10.1/html2pdf.bundle.min.js"></script>',
   `<script defer src="${vendor.html2pdf}"></script>`],
  ['<script src="https://cdnjs.cloudflare.com/ajax/libs/xlsx/0.18.5/xlsx.full.min.js"></script>',
   `<script defer src="${vendor.xlsx}"></script>`],
  ['<script src="https://cdnjs.cloudflare.com/ajax/libs/exceljs/4.3.0/exceljs.min.js"></script>',
   `<script defer src="${vendor.exceljs}"></script>`],
  // Logic_Core creates the client while the page loads, so this one stays blocking.
  ['<script src="https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2"></script>',
   `<script src="${vendor.supabase}"></script>`],
  // Bill PDF libraries loaded on demand in Logic_Billing.
  ["'https://cdnjs.cloudflare.com/ajax/libs/html2canvas/1.4.1/html2canvas.min.js'", `'${vendor.html2canvas}'`],
  ["'https://cdnjs.cloudflare.com/ajax/libs/jspdf/2.5.1/jspdf.umd.min.js'", `'${vendor.jspdf}'`],
  ["'https://cdnjs.cloudflare.com/ajax/libs/jszip/3.10.1/jszip.min.js'", `'${vendor.jszip}'`],
  // The print frame copies the page's stylesheets already; no runtime Tailwind needed.
  [`doc.write('<script src="https://cdn.tailwindcss.com"><\\/script>');`, ''],
];
for (const [find, replacement] of rules) {
  const count = typeof find === 'string' ? html.split(find).length - 1 : (html.match(new RegExp(find, 'g')) || []).length;
  if (count !== 1) throw new Error(`Build rule matched ${count} times (expected 1): ${find}`);
  html = html.replace(find, () => replacement);
}

// Nothing may still load from another website.
const leftovers = html.match(/(src|href)\s*=\s*["']https?:\/\/[^"']+/gi) || [];
const loaders = html.match(/loadScriptOnce\(\s*'https?:[^']+/g) || [];
if (leftovers.length || loaders.length) throw new Error('External resources left in build:\n' + [...leftovers, ...loaders].join('\n'));

fs.writeFileSync(path.join(distDir, 'index.html'), html, 'utf8');
const kb = f => Math.round(fs.statSync(f).size / 1024);
console.log(`Build complete: dist/index.html ${kb(path.join(distDir, 'index.html'))} KB, app.css ${kb(path.join(assetsDir, 'app.css'))} KB`);
