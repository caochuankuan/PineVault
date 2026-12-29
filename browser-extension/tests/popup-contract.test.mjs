/**
 * popup / manifest 契约测试：
 *  - 两个 manifest 均可被 JSON 解析，action.default_popup 指向存在的文件，
 *    action.default_icon 与顶层 icons 四档路径全部存在；
 *  - Firefox manifest 不含非标准下划线前缀字段（如 _notes）；
 *  - popup.html 相对路径引用 popup.css / popup.js，script 类型与 popup.js 匹配；
 *  - popup.js 导出的响应解析纯函数兼容顶层平铺与嵌套 data 两种信封。
 */
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, existsSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import path from 'node:path';

const extDir = fileURLToPath(new URL('..', import.meta.url));

const ICON_SIZES = ['16', '32', '48', '128'];
const ICON_FILES = {
  '16': 'icons/icon16.png',
  '32': 'icons/icon32.png',
  '48': 'icons/icon48.png',
  '128': 'icons/icon128.png',
};

function loadManifest(name) {
  const full = path.join(extDir, name);
  const raw = readFileSync(full, 'utf-8');
  return JSON.parse(raw);
}

for (const manifestName of ['manifest.json', 'manifest.firefox.json']) {
  test(`${manifestName}：合法 JSON，action.default_popup 与图标路径齐备且文件存在`, () => {
    const manifest = loadManifest(manifestName);

    assert.equal(manifest.action.default_popup, 'popup/popup.html');
    const popupPath = path.join(extDir, manifest.action.default_popup);
    assert.ok(existsSync(popupPath), `弹窗文件存在: ${manifest.action.default_popup}`);

    for (const size of ICON_SIZES) {
      const actionIcon = manifest.action.default_icon && manifest.action.default_icon[size];
      const topIcon = manifest.icons && manifest.icons[size];
      assert.equal(actionIcon, ICON_FILES[size], `action.default_icon[${size}] 路径正确`);
      assert.equal(topIcon, ICON_FILES[size], `icons[${size}] 路径正确`);
      assert.ok(existsSync(path.join(extDir, actionIcon)), `图标文件存在: ${actionIcon}`);
      assert.ok(existsSync(path.join(extDir, topIcon)), `图标文件存在: ${topIcon}`);
    }

    assert.ok(manifest.action.default_title, 'action.default_title 已配置');
  });
}

test('manifest.firefox.json：不残留非标准下划线前缀字段（_notes 等）', () => {
  const ff = loadManifest('manifest.firefox.json');
  const underscoreKeys = Object.keys(ff).filter((k) => k.startsWith('_'));
  assert.deepEqual(underscoreKeys, [], `Firefox manifest 不应含非标准字段: ${underscoreKeys.join(', ')}`);
  assert.ok(ff.browser_specific_settings, 'browser_specific_settings 保留');
});

test('popup.html：相对路径引用 popup.css / popup.js，script 标签有效', () => {
  const html = readFileSync(path.join(extDir, 'popup/popup.html'), 'utf-8');
  assert.match(html, /<link[^>]+href="popup\.css"/, '引用 popup.css');
  assert.ok(existsSync(path.join(extDir, 'popup/popup.css')), 'popup.css 文件存在');

  const scriptMatch = html.match(/<script[^>]+src="popup\.js"[^>]*>/);
  assert.ok(scriptMatch, '引用 popup.js');
  assert.ok(existsSync(path.join(extDir, 'popup/popup.js')), 'popup.js 文件存在');
  // popup.js 含顶层 export，必须以 module 方式加载
  assert.match(scriptMatch[0], /type="module"/, 'popup.js 以 module 加载');
});

// ---------- popup.js 响应解析纯函数 ----------

const { readEntries, readUnlocked, readCode, readError } = await import(
  '../popup/popup.js'
);

test('readEntries：顶层 entries 优先，回退嵌套 data.entries / data.items', () => {
  const top = [{ id: 'e1', title: 'GitHub', username: 'alice' }];
  assert.deepEqual(readEntries({ ok: true, entries: top }), top);
  assert.deepEqual(readEntries({ ok: true, data: { entries: top } }), top);
  const items = [{ id: 'e2', title: 'Google', username: 'bob' }];
  assert.deepEqual(readEntries({ ok: true, data: { items } }), items);
  assert.deepEqual(readEntries({ ok: true }), []);
  assert.deepEqual(readEntries(null), []);
  assert.deepEqual(readEntries(undefined), []);
});

test('readUnlocked：顶层 unlocked 优先，回退嵌套 data.unlocked', () => {
  assert.equal(readUnlocked({ ok: true, unlocked: true }), true);
  assert.equal(readUnlocked({ ok: true, data: { unlocked: true } }), true);
  assert.equal(readUnlocked({ ok: true, unlocked: false, data: { unlocked: true } }), true);
  assert.equal(readUnlocked({ ok: true, data: { unlocked: false } }), false);
  assert.equal(readUnlocked({ ok: true }), false);
  assert.equal(readUnlocked(null), false);
});

test('readCode：顶层 code 优先，回退嵌套 data.code', () => {
  assert.equal(readCode({ ok: false, code: 'LOCKED' }), 'LOCKED');
  assert.equal(readCode({ ok: false, data: { code: 'LOCKED' } }), 'LOCKED');
  assert.equal(readCode({ ok: true }), null);
  assert.equal(readCode(null), null);
});

test('readError：顶层 error 优先，回退嵌套 data.error；兼容字符串与 { message } 对象', () => {
  assert.equal(readError({ ok: false, error: '顶层错误' }), '顶层错误');
  assert.equal(readError({ ok: false, data: { error: '嵌套错误' } }), '嵌套错误');
  assert.equal(readError({ ok: false, error: { message: '对象错误' } }), '对象错误');
  assert.equal(readError({ ok: false, data: { error: { message: '嵌套对象错误' } } }), '嵌套对象错误');
  assert.equal(readError({ ok: true }), null);
  assert.equal(readError(null), null);
});
