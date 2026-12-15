// Node.js 24, no network or writes. Run only with a reviewed local reference checkout.
// From Launcher: node docs/lfn-offline-evidence.mjs ../love-for-nai
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { resolve } from 'node:path';
import { DatabaseSync } from 'node:sqlite';
import { fileURLToPath, pathToFileURL } from 'node:url';

const root = process.argv[2] ?? fileURLToPath(new URL('../../love-for-nai/', import.meta.url));
const reviewed = {
  'image-tile-upscale.ts': '7cc8922d329e7de4119d6b5e3598b6f7dc5a893b18c618b2e9e5098ebf1e51e0',
  'nai-stealth-metadata.ts': '068a85d9a0a3b239eaaec89b2f8f776023f33859e2335837988967e8763d325c',
};
const sourceHashes = {};
async function reference(file) {
  const url = pathToFileURL(resolve(root, 'src', 'lib', file));
  sourceHashes[file] = createHash('sha256').update(await readFile(url)).digest('hex');
  assert.equal(sourceHashes[file], reviewed[file], `Baseline changed: ${file}. Review the source and expected results before replay.`);
  return import(url.href);
}
const { describeImageTileUpscale: describe, imageUpscaleTileAt: tileAt } =
  await reference('image-tile-upscale.ts');
const { eraseNaiStealthMetadata: erase } = await reference('nai-stealth-metadata.ts');

function checkAxis(t, axis, side, source, scale, expectedStart) {
  const start = t[`source${axis}`], length = t[`source${side}`];
  const sample = t[`sample${axis}`], input = t[`input${axis}`];
  const span = t[`input${side}`], crop = t[`crop${axis}`];
  const core = t[`core${axis}`], size = t[`core${side}`];
  assert.equal(t[`request${side}`], 1024);
  assert.equal(core, expectedStart);
  assert(start >= 0 && length > 0 && start + length <= source);
  assert(sample >= 0 && sample < scale && length * scale >= sample + span);
  assert.equal(input, Math.floor((1024 - span) / 2));
  assert(input >= 0 && input + span <= 1024 && size > 0);
  assert(crop >= input && crop - input <= 32);
  const after = input + span - crop - size;
  assert(after >= 0 && after <= 32);
  assert.equal(start * scale + sample + crop - input, core);
  return core + size;
}

function layouts() {
  const sides = [1, 2, 6, 17, 255, 511, 512, 513, 777, 832, 1001, 1023, 1024, 1025, 1216, 1920, 4096];
  let count = 0, tiles = 0;
  for (const w of sides) for (const h of sides) for (let k = 2; k <= 6; k++) {
    const plan = describe(w, h, k);
    assert.equal(plan.layoutVersion, 2);
    const { rows, columns } = plan;
    const nextY = new Array(columns).fill(0);
    for (let r = 0; r < rows; r++) {
      let nextX = 0;
      for (let c = 0; c < columns; c++) {
        const i = r * columns + c;
        const t = tileAt(plan, i);
        assert.deepEqual([t.index, t.row, t.column], [i, r, c]);
        nextX = checkAxis(t, 'X', 'Width', w, k, nextX);
        nextY[c] = checkAxis(t, 'Y', 'Height', h, k, nextY[c]);
        if (c) {
          const previous = tileAt(plan, i - 1);
          assert.deepEqual([t.coreY, t.coreHeight], [previous.coreY, previous.coreHeight]);
        }
        tiles++;
      }
      assert.equal(nextX, w * k);
    }
    assert(nextY.every(y => y === h * k));
    count++;
  }
  const golden = tileAt(describe(832, 1216, 2), 3);
  assert.deepEqual([golden.sourceX, golden.sourceY, golden.sourceWidth, golden.sourceHeight,
    golden.sampleX, golden.sampleY, golden.inputX, golden.inputY, golden.inputWidth,
    golden.inputHeight, golden.cropX, golden.cropY, golden.coreX, golden.coreY,
    golden.coreWidth, golden.coreHeight], [400, 389, 432, 438, 0, 1, 80, 74, 864, 875, 112, 106, 832, 811, 832, 811]);
  assert.deepEqual([count, tiles], [1445, 36654]);
  for (const [w, h, k, total] of [[832, 1216, 6, 48], [1024, 1024, 2, 4],
    [1025, 1025, 2, 9], [4096, 4096, 6, 576]]) {
    const plan = describe(w, h, k);
    assert.equal(plan.rows * plan.columns, total);
    assert.throws(() => tileAt(plan, -1), RangeError);
    assert.throws(() => tileAt(plan, total), RangeError);
  }
  for (const args of [[0, 1, 2], [1, 1, 1], [1, 1, 7], [1, 1, 2, 3],
    [Number.MAX_SAFE_INTEGER, 1, 2]]) assert.throws(() => describe(...args), RangeError);
  return { count, tiles, golden };
}

function carriers() {
  const data = Uint8Array.from({ length: 256 * 4 }, (_, i) => i >> 2);
  assert.equal(erase(data, 16, 16, 4, true), true);
  for (let i = 0; i < 256; i++) {
    const rgb = i & 254;
    assert.deepEqual([...data.subarray(4 * i, 4 * i + 4)], [rgb, rgb, rgb, i | 1]);
  }
  return data.length / 4;
}

async function gallery() {
  // Read the exact SQL example, so drift between the document and the replay is visible.
  const markdown = await readFile(new URL('./LFN-Launcher-performance-and-image-workflows.md', import.meta.url), 'utf8');
  const sql = /```sql\r?\n([\s\S]*?)\r?\n```/.exec(markdown)?.[1];
  assert(sql && sql.includes('gallery_root_entries'));
  const cut = sql.indexOf('SELECT i.id');
  assert(cut > 0);
  const next = sql.slice(cut);
  const first = next.replace('AND (e.modified_at, e.image_id)<(?,?)', '');
  assert.notEqual(first, next);
  const db = new DatabaseSync(':memory:');
  try {
    db.exec(`CREATE TABLE gallery_images(id INTEGER PRIMARY KEY, file_path TEXT, is_deleted INTEGER NOT NULL);
      ${sql.slice(0, cut)}
      WITH RECURSIVE seq(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM seq WHERE i<100000)
      INSERT INTO gallery_images SELECT i, 'test/'||i, i%31=0 FROM seq;
      INSERT INTO gallery_root_entries SELECT 'A', id, id/17 FROM gallery_images;
      INSERT INTO gallery_root_entries SELECT 'B', id, id/17 FROM gallery_images WHERE id%3=0;`);
    const plans = [first, next].map((q, i) => {
      const args = i ? ['A', 1000, 17005, 60] : ['A', 60];
      const details = db.prepare('EXPLAIN QUERY PLAN ' + q).all(...args).map(x => x.detail);
      assert(details.some(d => d.includes('COVERING INDEX gallery_seek')));
      assert(details.every(d => !d.includes('TEMP B-TREE')));
      return details;
    });
    const head = db.prepare(first), tail = db.prepare(next);
    const counts = {};
    for (const key of ['A', 'B', 'C']) {
      const expected = [];
      for (let i = 100000; i > 0; i--) {
        if (i % 31 && (key === 'A' || (key === 'B' && i % 3 === 0))) expected.push(i);
      }
      let page = head.all(key, 60), pos = 0;
      while (page.length) {
        for (const item of page) {
          assert.equal(item.id, expected[pos++]);
          assert.equal(item.modified_at, Math.floor(item.id / 17));
          assert.equal(item.file_path, `test/${item.id}`);
        }
        const cursor = page.at(-1);
        page = tail.all(key, cursor.modified_at, cursor.id, 60);
      }
      assert.equal(pos, expected.length);
      counts[key] = pos;
    }
    assert.deepEqual(counts, { A: 96775, B: 32258, C: 0 });
    return { sqlite: db.prepare('SELECT sqlite_version() AS v').get().v, counts, plans };
  } finally {
    db.close();
  }
}

console.log(JSON.stringify({ node: process.version, sourceHashes, layouts: layouts(),
  rgbaSamples: carriers(), gallery: await gallery() }, null, 2));
