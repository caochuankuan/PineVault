/**
 * context-menus.js 导出契约与点击处理测试。
 * 通过 bindNativeRequester 注入 fake native 请求，不依赖真实 chrome / Native Host。
 */
import { test, before, after } from 'node:test';
import assert from 'node:assert/strict';

const tabsSent = [];
const createdMenus = [];

const chromeMock = {
  storage: {
    local: { get: async () => ({ inlineMenuEnabled: true }) },
  },
  tabs: {
    sendMessage: async (tabId, msg) => tabsSent.push({ tabId, msg }),
  },
  contextMenus: {
    removeAll(cb) { if (typeof cb === 'function') cb(); },
    create(props) { createdMenus.push(props); },
  },
};

let menus;
let responder;

before(async () => {
  globalThis.chrome = chromeMock;
  menus = await import('../src/background/context-menus.js');
  menus.bindNativeRequester(async (req) => responder(req));
});

after(() => {
  menus.bindNativeRequester(null);
  delete globalThis.chrome;
});

test('导出契约：固定菜单 id、注册与点击处理函数均存在', () => {
  assert.ok(menus.MENU_IDS);
  assert.equal(menus.MENU_IDS.ROOT, 'pinevault-root');
  assert.equal(menus.MENU_IDS.USERNAME, 'pinevault-fill-username');
  assert.equal(menus.MENU_IDS.PASSWORD, 'pinevault-fill-password');
  assert.equal(menus.MENU_IDS.TOTP, 'pinevault-fill-totp');
  assert.equal(typeof menus.registerContextMenus, 'function');
  assert.equal(typeof menus.handleContextMenuClick, 'function');
  assert.equal(typeof menus.bindNativeRequester, 'function');
});

test('registerContextMenus：先 removeAll 再创建四个菜单项', async () => {
  createdMenus.length = 0;
  await menus.registerContextMenus();
  const ids = createdMenus.map((m) => m.id);
  assert.deepEqual(ids, [
    menus.MENU_IDS.ROOT,
    menus.MENU_IDS.USERNAME,
    menus.MENU_IDS.PASSWORD,
    menus.MENU_IDS.TOTP,
  ]);
});

test('handleContextMenuClick：未知菜单 id 返回 false', async () => {
  const ok = await menus.handleContextMenuClick(
    { menuItemId: 'some-other-menu' },
    { id: 1, url: 'https://example.com' },
  );
  assert.equal(ok, false);
});

test('handleContextMenuClick：标签页缺少 id 返回 false', async () => {
  const ok = await menus.handleContextMenuClick(
    { menuItemId: menus.MENU_IDS.PASSWORD },
    { url: 'https://example.com' },
  );
  assert.equal(ok, false);
});

test('handleContextMenuClick：安全站点匹配成功，返回 true 并推送填充消息', async () => {
  responder = async () => ({
    entries: [{ id: 'e1', urls: ['https://example.com/'], username: 'alice', password: 's3cret' }],
  });
  tabsSent.length = 0;

  const ok = await menus.handleContextMenuClick(
    { menuItemId: menus.MENU_IDS.PASSWORD },
    { id: 1, url: 'https://example.com/login' },
  );
  assert.equal(ok, true);
  const pushed = tabsSent.find((t) => t.msg.type === 'PV_FILL_CREDENTIAL');
  assert.ok(pushed);
  assert.equal(pushed.tabId, 1);
  assert.equal(pushed.msg.payload.username, 'alice');
  assert.equal(pushed.msg.payload.password, 's3cret');
  assert.equal(pushed.msg.payload.field, 'password');
});

test('handleContextMenuClick：Native 返回锁定状态，返回 false 并推送提示', async () => {
  responder = async () => ({ status: 'locked' });
  tabsSent.length = 0;

  const ok = await menus.handleContextMenuClick(
    { menuItemId: menus.MENU_IDS.USERNAME },
    { id: 1, url: 'https://example.com/login' },
  );
  assert.equal(ok, false);
  const notice = tabsSent.find((t) => t.msg.type === 'PV_SAVE_FEEDBACK');
  assert.ok(notice);
  assert.equal(notice.msg.payload.ok, false);
});

test('handleContextMenuClick：不安全 HTTP 站点拒绝填充并提示', async () => {
  responder = async () => ({ entries: [] });
  tabsSent.length = 0;

  const ok = await menus.handleContextMenuClick(
    { menuItemId: menus.MENU_IDS.PASSWORD },
    { id: 1, url: 'http://example.com/login' },
  );
  assert.equal(ok, false);
  const notice = tabsSent.find((t) => t.msg.type === 'PV_SAVE_FEEDBACK');
  assert.ok(notice);
  assert.match(notice.msg.payload.message, /https|本机/);
});

test('handleContextMenuClick：Native 请求抛错时返回 false 并提示', async () => {
  responder = async () => { throw new Error('host down'); };
  const ok = await menus.handleContextMenuClick(
    { menuItemId: menus.MENU_IDS.TOTP },
    { id: 1, url: 'https://example.com/login' },
  );
  assert.equal(ok, false);
});
