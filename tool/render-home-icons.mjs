import { readFile } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import sharp from 'sharp';

// Sample the two V2 SVGs' linear SMIL tracks for Flutter's animated WebP codec.
const side = 192;
const delay = 40;
const source = name => readFile(new URL(`home-icons/${name}.svg`, import.meta.url), 'utf8');
const output = name => fileURLToPath(new URL(`../assets/icons/home-${name}.webp`, import.meta.url));
const render = svg => sharp(Buffer.from(svg), { density: 216 });

for (const name of ['upload', 'print']) {
  await render(await source(name + '-static')).webp({ lossless: true }).toFile(output(name + '-static'));
  const svg = await source(name + '-active');
  const [, start, end, seconds] = svg.match(/values="0 ([-\d]+);0 ([-\d]+)" dur="([\d.]+)s"/);
  const [, opacity, keys] = svg.match(/attributeName="opacity" values="([^"]+)" keyTimes="([^"]+)"/);
  const times = keys.split(';').map(Number);
  const values = opacity.split(';').map(Number);
  const template = svg.replace(/<style>.*?<\/style>/s, '')
    .replace(/<g class="motion-static".*?<\/g>/s, '')
    .replace(/<animate[^>]*\/>/g, '');
  const frames = [];
  const count = Number(seconds) * 1000 / delay;
  for (let frame = 0; frame < count; frame++) {
    const t = frame / count;
    const i = times.findIndex(time => time > t);
    const local = (t - times[i - 1]) / (times[i] - times[i - 1]);
    const alpha = values[i - 1] + local * (values[i] - values[i - 1]);
    const y = Number(start) + t * (end - start);
    const snapshot = template.replace(/transform="[^"]+" opacity="1"/,
      `transform="translate(0 ${y})" opacity="${alpha}"`);
    frames.push(await render(snapshot).ensureAlpha().raw().toBuffer());
  }
  await sharp(Buffer.concat(frames), {
    raw: { width: side, height: side * count, pageHeight: side, channels: 4 },
  }).webp({ lossless: true, loop: 0, delay: Array(count).fill(delay) }).toFile(output(name + '-active'));
}
