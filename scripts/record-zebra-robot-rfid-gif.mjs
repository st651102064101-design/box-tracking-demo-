#!/usr/bin/env node
/**
 * Record Zebra robot + pallet (3 boxes) driving through dual RFID posts → GIF
 *
 *   node scripts/record-zebra-robot-rfid-gif.mjs          # inbound
 *   node scripts/record-zebra-robot-rfid-gif.mjs out      # outbound
 */
import { createServer } from 'node:http';
import { readFile, mkdir, writeFile, copyFile, unlink, readdir } from 'node:fs/promises';
import { existsSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawn } from 'node:child_process';
import { createRequire } from 'node:module';

const DIR = process.argv[2] === 'out' ? 'out' : 'in';
const LABEL = DIR === 'out' ? 'outbound' : 'inbound';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(__dirname, '..');
const frontend = path.join(root, 'frontend');
const publicDir = path.join(frontend, 'public');
const threeRoot = path.join(frontend, 'node_modules/three');
const outDir = '/opt/cursor/artifacts';
const mediaDir = path.join(root, 'docs/presentation/media');
const framesDir = path.join(outDir, `zebra-robot-rfid-${LABEL}-frames`);
const mp4Path = path.join(outDir, `demo-zebra-robot-rfid-${LABEL}.mp4`);
const gifPath = path.join(outDir, `demo-zebra-robot-rfid-${LABEL}.gif`);

const require = createRequire('/tmp/node_modules/puppeteer-core/package.json');
const puppeteer = require('puppeteer-core');

const MIME = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'text/javascript',
  '.mjs': 'text/javascript',
  '.css': 'text/css',
  '.glb': 'model/gltf-binary',
  '.png': 'image/png',
};

async function startServer() {
  const server = createServer(async (req, res) => {
    try {
      const url = new URL(req.url, 'http://127.0.0.1');
      let filePath;
      if (url.pathname.startsWith('/vendor/three/')) {
        filePath = path.join(threeRoot, url.pathname.slice('/vendor/three/'.length));
      } else {
        const rel = decodeURIComponent(url.pathname.slice(1) || 'zebra-robot-rfid-capture.html');
        filePath = path.join(publicDir, rel);
      }
      if (!filePath.startsWith(publicDir) && !filePath.startsWith(threeRoot)) {
        res.writeHead(403); res.end(); return;
      }
      const body = await readFile(filePath);
      res.writeHead(200, { 'Content-Type': MIME[path.extname(filePath)] || 'application/octet-stream', 'Cache-Control': 'no-store' });
      res.end(body);
    } catch {
      res.writeHead(404); res.end('not found');
    }
  });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  return { server, origin: `http://127.0.0.1:${server.address().port}` };
}

function run(cmd, args) {
  return new Promise((resolve, reject) => {
    const child = spawn(cmd, args, { stdio: 'inherit' });
    child.on('close', (code) => (code === 0 ? resolve() : reject(new Error(`${cmd} exit ${code}`))));
  });
}

async function main() {
  await mkdir(framesDir, { recursive: true });
  await mkdir(outDir, { recursive: true });
  await mkdir(mediaDir, { recursive: true });
  for (const f of await readdir(framesDir).catch(() => [])) {
    if (f.endsWith('.png')) await unlink(path.join(framesDir, f)).catch(() => {});
  }

  const { server, origin } = await startServer();
  console.log('serve', origin);

  // Prefer headed X display for reliable WebGL
  const useDisplay = existsSync('/tmp/.X11-unix/X1') || process.env.DISPLAY;
  const browser = await puppeteer.launch({
    executablePath: process.env.CHROME_PATH || '/usr/local/bin/google-chrome',
    headless: useDisplay ? false : 'new',
    env: { ...process.env, DISPLAY: process.env.DISPLAY || ':1' },
    args: [
      '--no-sandbox',
      '--disable-dev-shm-usage',
      '--use-gl=angle',
      '--enable-webgl',
      '--ignore-gpu-blocklist',
      '--window-size=1280,720',
    ],
    defaultViewport: { width: 1280, height: 720 },
  });

  try {
    const page = await browser.newPage();
    page.on('pageerror', (e) => console.error('pageerror', e.message));
    page.on('console', (m) => {
      if (m.type() === 'error') console.error('console', m.text());
    });
    const pageUrl = DIR === 'out'
      ? `${origin}/zebra-robot-rfid-capture.html?dir=out`
      : `${origin}/zebra-robot-rfid-capture.html`;
    console.log('mode', LABEL, pageUrl);
    await page.goto(pageUrl, { waitUntil: 'networkidle0', timeout: 120000 });
    await page.waitForFunction(() => window.captureReady === true || window.captureError, { timeout: 60000 });
    const err = await page.evaluate(() => window.captureError);
    if (err) throw new Error(err);

    // Flush a couple frames for GPU
    await page.evaluate(() => new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r))));
    await page.evaluate(() => window.advanceCapture(0));

    const dt = 1 / 12;
    const endTime = 7.2;
    let frame = 0;
    let meta = await page.evaluate(() => window.getCaptureMeta());
    console.log('start', meta);

    while (meta.time < endTime - 0.001) {
      await page.evaluate(() => new Promise((r) => requestAnimationFrame(r)));
      const png = await page.screenshot({ type: 'png', captureBeyondViewport: false });
      await writeFile(path.join(framesDir, `frame-${String(frame).padStart(4, '0')}.png`), png);
      frame += 1;
      meta = await page.evaluate((step) => window.advanceCapture(step), dt);
      if (frame % 12 === 0) console.log('frame', frame, meta);
    }
    for (let i = 0; i < 6; i += 1) {
      await page.evaluate(() => new Promise((r) => requestAnimationFrame(r)));
      const png = await page.screenshot({ type: 'png' });
      await writeFile(path.join(framesDir, `frame-${String(frame).padStart(4, '0')}.png`), png);
      frame += 1;
    }
    console.log('captured', frame, 'frames');

    // Verify frames differ
    const { createHash } = await import('node:crypto');
    const a = createHash('sha1').update(await readFile(path.join(framesDir, 'frame-0000.png'))).digest('hex');
    const b = createHash('sha1').update(await readFile(path.join(framesDir, 'frame-0036.png'))).digest('hex');
    console.log('hash0', a.slice(0, 8), 'hash36', b.slice(0, 8), a === b ? 'SAME(bad)' : 'DIFF(ok)');
    if (a === b) throw new Error('frames identical — WebGL capture failed');

    await run('ffmpeg', ['-y', '-framerate', '12', '-i', path.join(framesDir, 'frame-%04d.png'), '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-crf', '20', mp4Path]);
    await run('ffmpeg', ['-y', '-i', mp4Path, '-vf', 'fps=10,scale=960:-1:flags=lanczos', '-loop', '0', gifPath]);
    await copyFile(mp4Path, path.join(mediaDir, `demo-zebra-robot-rfid-${LABEL}.mp4`));
    await copyFile(gifPath, path.join(mediaDir, `demo-zebra-robot-rfid-${LABEL}.gif`));
    await copyFile(path.join(framesDir, 'frame-0040.png'), path.join(outDir, `frame-zebra-robot-rfid-${LABEL}.png`));
    console.log('DONE', gifPath);
  } finally {
    await browser.close();
    await new Promise((r) => server.close(r));
  }
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
