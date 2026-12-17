import sharp from 'sharp';
import { fileURLToPath } from 'node:url';
import fs from 'node:fs';

// 24-unit paths shared with miniapp/application/lvpai-core.jsx, plus desktop tools.
const paths = {
  "camera": "M3.4 8.6a2 2 0 0 1 2-2H7l1.4-2h7L17 6.6h1.6a2 2 0 0 1 2 2v8.4a2 2 0 0 1-2 2H5.4a2 2 0 0 1-2-2zM12 16.4a3.4 3.4 0 1 0 0-6.8 3.4 3.4 0 0 0 0 6.8z",
  "refresh": "M19.5 11a7.5 7.5 0 1 0-1.6 5.4M19.5 11V5.6M19.5 11h-5.4",
  "search": "M10.8 17.6a6.8 6.8 0 1 0 0-13.6 6.8 6.8 0 0 0 0 13.6zM20 20l-4.4-4.4",
  "copy": "M8.5 8.5h9a1.5 1.5 0 0 1 1.5 1.5v9a1.5 1.5 0 0 1-1.5 1.5h-9A1.5 1.5 0 0 1 7 19v-9a1.5 1.5 0 0 1 1.5-1.5zM4.5 15.5A1.5 1.5 0 0 1 3 14V4.5A1.5 1.5 0 0 1 4.5 3H14a1.5 1.5 0 0 1 1.5 1.5",
  "chevR": "M9.5 5 16 11.5 9.5 18",
  "plus": "M12 5v14M5 12h14",
  "moreH": "M5.5 12a1.1 1.1 0 1 0 2.2 0 1.1 1.1 0 0 0-2.2 0zM10.9 12a1.1 1.1 0 1 0 2.2 0 1.1 1.1 0 0 0-2.2 0zM16.3 12a1.1 1.1 0 1 0 2.2 0 1.1 1.1 0 0 0-2.2 0z",
  "pin": "M12 20.8s6.4-5.4 6.4-10.4a6.4 6.4 0 1 0-12.8 0c0 5 6.4 10.4 6.4 10.4zM12 12.4a2.4 2.4 0 1 0 0-4.8 2.4 2.4 0 0 0 0 4.8z",
  "close": "M6 6l12 12M18 6L6 18",
  "download": "M12 4v11M8 11.2l4 4 4-4M5 19.4h14",
  "image": "M4 5.5h16v13H4zM4 16l4.5-4.5L12 15l3-3 5 5M8.5 10a1.4 1.4 0 1 0 0-2.8 1.4 1.4 0 0 0 0 2.8z",
  "back": "M20 12H4m7-7-7 7 7 7",
  "history": "M3 5v5h5M3.6 10a8.5 8.5 0 1 1 1.2 7M12 7v5l3 2",
  "pause": "M9 6v12m6-12v12",
  "play": "M7 4.5v15L19 12z",
  "addPhoto": "M13 4H5a2 2 0 0 0-2 2v12a2 2 0 0 0 2 2h14a2 2 0 0 0 2-2v-7M3 17l5-5 4 4 3-3 6 6M18 2v6m-3-3h6",
  "sliders": "M4 7h10M18 7h2M4 12h2M10 12h10M4 17h7M15 17h5M14 5.4v3.2M6 10.4v3.2M11 15.4v3.2",
  "upload": "M7 16H6a4.5 4.5 0 0 1-.2-9A6.5 6.5 0 0 1 18 7a4.5 4.5 0 0 1 0 9h-1M12 16V9m-3 3 3-3 3 3M8 19h8m-6 3h4",
  "printer": "M6 8V3h12v5M6 17H3V10a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2v7h-3M6 14h12v7H6zM17 11h.5",
  "folder": "M2 5a1 1 0 0 1 1-1h6l2 2h10a1 1 0 0 1 1 1v12a1 1 0 0 1-1 1H3a1 1 0 0 1-1-1z"
};
const dir = new URL('../assets/icons/', import.meta.url);
fs.mkdirSync(dir, {recursive: true});
for (const [name, d] of Object.entries(paths)) {
  const svg = `<svg width="120" height="120" viewBox="0 0 24 24" xmlns="http://www.w3.org/2000/svg">
    <path d="${d}" fill="none" stroke="black" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"/>
  </svg>`;
  await sharp(Buffer.from(svg)).png().toFile(fileURLToPath(new URL(name + '.png', dir)));
}
