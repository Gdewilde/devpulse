// Rules of the DevPulse Tabs extension. Run: node --test DevPulse/Tests/chrome-extension.test.mjs
import test from "node:test";
import assert from "node:assert/strict";
import { fromText, groupTabs, isIdle, pickTabs, realUrl, search, toText } from "../Resources/ChromeExtension/lib.js";

const tab = (id, more = {}) => ({ id, index: id, windowId: 1, groupId: -1, url: `https://x.test/${id}`, title: `Tab ${id}`, ...more });
const ids = (tabs) => tabs.map((t) => t.id);

test("each scope picks the right tabs", () => {
  const tabs = [tab(1, { pinned: true }), tab(2), tab(3, { groupId: 7 }), tab(4, { groupId: 7, highlighted: true }), tab(5),
    tab(6, { windowId: 2 }), tab(7, { url: "chrome://settings/" }), tab(8, { incognito: true })];
  const pick = (scope, current = tabs[2]) => ids(pickTabs(tabs, scope, current));
  assert.deepEqual(pick("tab"), [3]);
  assert.deepEqual(pick("tab", tabs[0]), [1]);
  assert.deepEqual(pick("window"), [2, 3, 4, 5]);
  assert.deepEqual(pick("others"), [2, 4, 5]);
  assert.deepEqual(pick("left"), [2]);
  assert.deepEqual(pick("right"), [4, 5]);
  assert.deepEqual(pick("group"), [3, 4]);
  assert.deepEqual(pick("group", tabs[1]), []);
  assert.deepEqual(pick("selected"), [4]);
  assert.deepEqual(pick("all"), [2, 3, 4, 5, 6]);
  assert.throws(() => pick("nonsense"));
});

test("windows and tab groups become groups, the same page is saved once", () => {
  const g = groupTabs([tab(1), tab(2, { groupId: 7 }), tab(3, { url: "https://x.test/1" }), tab(4, { windowId: 2 })], new Map([[7, { name: "Work", color: "cyan" }]]), 1000);
  assert.deepEqual(g.map((x) => [x.name, x.color, x.tabs.map((t) => t.url)]), [
    ["", undefined, ["https://x.test/1"]], ["Work", "cyan", ["https://x.test/2"]], ["", undefined, ["https://x.test/4"]]]);
  assert.ok(g[0].createdAt > g[1].createdAt);
});

test("a suspended tab gives its real address", () => {
  assert.equal(realUrl("chrome-extension://abc/park.html?tabId=1&title=T&url=https%3A%2F%2Fx.test%2Fa%3Fb%3D1%26c%3D2&sessionId=3"), "https://x.test/a?b=1&c=2");
  assert.equal(realUrl("chrome-extension://abc/suspended.html#ttl=T&uri=https://x.test/a?b=1&c=2"), "https://x.test/a?b=1&c=2");
  assert.equal(realUrl("chrome-extension://abc/options.html"), "chrome-extension://abc/options.html");
  assert.equal(realUrl("https://x.test/?url=https://y.test"), "https://x.test/?url=https://y.test");
});

test("search needs every word, in the title, address or group name", () => {
  const groups = [{ name: "Travel", tabs: [{ title: "Hotel Vegas", url: "https://a.test" }, { title: "News", url: "https://b.test/vegas" }] }];
  assert.equal(search(groups, "travel VEGAS")[0].tabs.length, 2);
  assert.equal(search(groups, "hotel vegas")[0].tabs.length, 1);
  assert.deepEqual(search(groups, "nothing"), []);
});

test("text export and import keep the groups", () => {
  const groups = [{ tabs: [{ url: "https://a.test", title: "A | with bar" }, { url: "https://b.test", title: "B" }] }, { tabs: [{ url: "https://c.test", title: "C" }] }];
  assert.deepEqual(fromText(toText(groups), 5).map((g) => g.tabs), groups.map((g) => g.tabs));
  assert.deepEqual(fromText("hello\n\njavascript:alert(1)", 5), []);
});

test("idle tabs: the same rule as TabSuspend.candidates", () => {
  const now = 1e12, old = { lastAccessed: now - 3 * 3600e3 };
  assert.equal(isIdle(tab(1, old), now), true);
  for (const more of [{ active: true }, { pinned: true }, { audible: true }, { discarded: true }, { autoDiscardable: false },
    { status: "unloaded" }, { url: "chrome://settings/" }, { lastAccessed: now - 3600e3 }, { lastAccessed: 0 }]) {
    assert.equal(isIdle(tab(1, { ...old, ...more }), now), false, JSON.stringify(more));
  }
});
