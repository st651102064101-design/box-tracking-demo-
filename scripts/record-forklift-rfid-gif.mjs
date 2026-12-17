#!/usr/bin/env node
/**
 * Record inbound forklift (3-box pallet) through Zebra dual-antenna RFID gate → GIF
 *
 * Usage (from repo root, with frontend deps available):
 *   node scripts/record-forklift-rfid-gif.mjs
 */
import { createServer } from 'node:http';
import { readFile, mkdir, writeFile, copyFile, unlink } from 'node:fs/promises';
import { createWriteStream, existsSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { spawn } from 'node:child_process';
import { createRequire } from 'node:module';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(__dirname, '..');
const frontend = path.join(root, 'frontend');
const publicDir = path.join(frontend, 'public');
const outDir = '/opt/cursor/artifacts';
const mediaDir = path.join(root, 'docs/presentation/media');
const framesDir = path.join(outDir, 'forklift-rfid-frames');
const mp4Path = path.join(outDir, 'demo-forklift-rfid-inbound.mp4');
const gifPath = path.join(outDir, 'demo-forklift-rfid-inbound.gif');

const require = createRequire('/tmp/node_modules/puppeteer-core/package.json');
const puppeteer = require('puppeteer-core');

const MIME = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'text/javascript',
  '.mjs': 'text/javascript',
  '.css': 'text/css',
  '.json': 'application/json',
  '.glb': 'model/gltf-binary',
  '.wasm': 'application/wasm',
  '.png': 'image/png',
  '.jpg': 'image/jpeg',
  '.svg': 'image/svg+xml',
  '.mp3': 'audio/mpeg',
  '.wav': 'audio/wav',
};

async function startServer() {
  const threeRoot = path.join(frontend, 'node_modules/three');
  const server = createServer(async (req, res) => {
    try {
      const url = new URL(req.url, 'http://127.0.0.1');
      let filePath;
      if (url.pathname.startsWith('/vendor/three/')) {
        filePath = path.join(threeRoot, url.pathname.slice('/vendor/three/'.length));
      } else {
        filePath = path.join(publicDir, decodeURIComponent(url.pathname.slice(1) || 'forklift-rfid-capture.html'));
      }
      if (!filePath.startsWith(publicDir) && !filePath.startsWith(threeRoot)) {
        res.writeHead(403); res.end(); return;
      }
      const body = await readFile(filePath);
      res.writeHead(200, {
        'Content-Type': MIME[path.extname(filePath)] || 'application/octet-stream',
        'Cache-Control': 'no-store',
      });
      res.end(body);
    } catch {
      res.writeHead(404); res.end('not found');
    }
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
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
  // clean old frames
  const { readdirSync } = await import('node:fs');
  for (const f of readdirSync(framesDir)) {
    if (f.endsWith('.png')) await unlink(path.join(framesDir, f)).catch(() => {});
  }

  const { server, origin } = await startServer();
  console.log('serve', origin);

  const browser = await puppeteer.launch({
    executablePath: process.env.CHROME_PATH || '/usr/local/bin/google-chrome',
    headless: true,
    args: ['--no-sandbox', '--disable-gpu', '--use-gl=angle', '--enable-webgl', '--window-size=1280,720'],
    defaultViewport: { width: 1280, height: 720 },
  });

  try {
    const page = await browser.newPage();
    page.on('pageerror', (e) => console.error('pageerror', e.message));
    await page.goto(`${origin}/forklift-rfid-capture.html`, { waitUntil: 'networkidle0', timeout: 120000 });
    await page.waitForFunction(() => window.captureReady === true || window.captureError, { timeout: 120000 });
    const err = await page.evaluate(() => window.captureError);
    if (err) throw new Error(err);

    // Record from cargo+gate-open through portal to staging drop (~ t 2.4 → 13.0)
    const dt = 1 / 12;
    const endTime = 13.0;
    let frame = 0;
    let meta = await page.evaluate(() => window.getCaptureMeta());
    console.log('start', meta);

    while (meta.time < endTime) {
      const png = await page.screenshot({ type: 'png' });
      const name = `frame-${String(frame).padStart(4, '0')}.png`;
      await writeFile(path.join(framesDir, name), png);
      frame += 1;
      meta = await page.evaluate((step) => window.advanceCapture(step), dt);
      if (frame % 12 === 0) console.log('frame', frame, meta);
    }
    // hold last pose a moment
    for (let i = 0; i < 8; i += 1) {
      const png = await page.screenshot({ type: 'png' });
      await writeFile(path.join(framesDir, `frame-${String(frame).padStart(4, '0')}.png`), png);
      frame += 1;
    }
    console.log('captured', frame, 'frames');

    await run('ffmpeg', [
      '-y', '-framerate', '12',
      '-i', path.join(framesDir, 'frame-%04d.png'),
      '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-crf', '22',
      mp4Path,
    ]);
    await run('ffmpeg', [
      '-y', '-i', mp4Path,
      '-vf', 'fps=10,scale=960:-1:flags=lanczos',
      '-loop', '0',
      gifPath,
    ]);

    await copyFile(mp4Path, path.join(mediaDir, 'demo-forklift-rfid-inbound.mp4'));
    await copyFile(gifPath, path.join(mediaDir, 'demo-forklift-rfid-inbound.gif'));
    // mid-pass still
    const mid = path.join(framesDir, `frame-${String(Math.floor(frame / 2)).padStart(4, '0')}.png`);
    if (existsSync(mid)) await copyFile(mid, path.join(outDir, 'frame-forklift-rfid-inbound.png'));
    console.log('DONE', gifPath);
  } finally {
    await browser.close();
    await new Promise((resolve) => server.close(resolve));
  }
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
