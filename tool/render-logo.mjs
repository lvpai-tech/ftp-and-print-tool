import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { Resvg } from '@resvg/resvg-js';
import sharp from 'sharp';
import toIco from 'to-ico';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(__dirname, '..');
const brandingDir = path.join(root, 'assets', 'branding');
const brandSvg = path.join(brandingDir, 'logo-zhen.svg');
const desktopOnly = process.argv.includes('--desktop');
const srcSvg = path.resolve(desktopOnly ? brandSvg : process.argv[2] || brandSvg);

if (!fs.existsSync(srcSvg)) {
  console.error(`SVG not found: ${srcSvg}`);
  process.exit(1);
}

const svg = fs.readFileSync(srcSvg);
const printingDir = path.join(root, 'assets', 'printing');
const winIcon = path.join(root, 'windows', 'runner', 'resources', 'app_icon.ico');
const macIconDir = path.join(root, 'macos', 'Runner', 'Assets.xcassets', 'AppIcon.appiconset');
fs.mkdirSync(brandingDir, { recursive: true });
fs.mkdirSync(printingDir, { recursive: true });
if (srcSvg !== brandSvg) fs.copyFileSync(srcSvg, brandSvg);

async function raster(size) {
  const resvg = new Resvg(svg, {
    fitTo: { mode: 'width', value: size },
    background: 'transparent',
  });
  return Buffer.from(resvg.render().asPng());
}

// Stack the two halves of the miniapp wordmark, omitting its tiny tagline.
const wordmark = path.join(brandingDir, 'wordmark.png');
const rows = await Promise.all([30, 450].map(left => sharp(wordmark)
  .extract({ left, top: 18, width: 420, height: 246 })
  .resize(802).toBuffer()));
const square = await sharp(Buffer.from(
  '<svg width="1024" height="1024"><rect width="1024" height="1024" rx="222" fill="white"/></svg>'
)).composite(rows.map((input, i) => ({input, left: 111, top: 42 + i * 470})))
  .png().toBuffer();

// Thicken fine strokes before downsampling for the system tray.
const small = await sharp(square).dilate(4).png().toBuffer();

async function pngAt(size, background) {
  const buf = background ? await raster(Math.max(size, 128)) : size <= 64 ? small : square;
  return sharp(buf)
    .resize(size, size, {
      fit: 'contain',
      background: background ?? { r: 0, g: 0, b: 0, alpha: 0 },
    })
    .png()
    .toBuffer();
}

await sharp(square)
  .resize(256, 256, {
    fit: 'contain',
    background: { r: 0, g: 0, b: 0, alpha: 0 },
  })
  .png()
  .toFile(path.join(brandingDir, 'zhenji-brand.png'));

await sharp(small)
  .resize(64, 64, {
    fit: 'contain',
    background: { r: 0, g: 0, b: 0, alpha: 0 },
  })
  .png()
  .toFile(path.join(printingDir, 'tray.png'));

const icoSizes = [16, 32, 48, 64, 128, 256];
const icoPngs = [];
for (const size of icoSizes) {
  icoPngs.push(await pngAt(size));
}
const ico = await toIco(icoPngs);
fs.writeFileSync(path.join(printingDir, 'tray.ico'), ico);
fs.writeFileSync(winIcon, ico);

for (const size of [16, 32, 64, 128, 256, 512, 1024]) {
  fs.writeFileSync(path.join(macIconDir, `app_icon_${size}.png`), await pngAt(size));
}

const android = [
  ['mipmap-mdpi', 48],
  ['mipmap-hdpi', 72],
  ['mipmap-xhdpi', 96],
  ['mipmap-xxhdpi', 144],
  ['mipmap-xxxhdpi', 192],
];
for (const [folder, size] of desktopOnly ? [] : android) {
  const dir = path.join(root, 'android', 'app', 'src', 'main', 'res', folder);
  if (!fs.existsSync(dir)) continue;
  await sharp(
    await pngAt(size, { r: 255, g: 255, b: 255, alpha: 1 }),
  ).toFile(path.join(dir, 'ic_launcher.png'));
}

console.log('logo assets updated');
