// DevPulse Tabs: the bridge between Chrome and the DevPulse menu bar app.
//
// DevPulse asks; this worker answers. It can list tabs, discard tabs with
// Chrome's own discard (the tab stays in the tab strip, its history and
// scroll position stay, a click reloads it), and add bookmarks for an
// import. It also saves tabs to a list in this extension and closes them.
// It has no host permissions and no content scripts: it cannot read or change
// any page.

import { groupTabs, listStats, pickTabs, realUrl, isSavable, newId } from "./lib.js";
import * as store from "./store.js";

const HOST = "com.devpulse.chrome";
let port = null;

function connect() {
  if (port) return;
  try {
    port = chrome.runtime.connectNative(HOST);
  } catch (e) {
    port = null;
    return;
  }
  port.onMessage.addListener((msg) => {
    handle(msg)
      .then((reply) => send({ id: msg.id, ...reply }))
      .catch((err) => send({ id: msg.id, error: String(err && err.message ? err.message : err) }));
  });
  // DevPulse not installed or not set up: lastError says so. Try again on the next alarm.
  port.onDisconnect.addListener(() => {
    void chrome.runtime.lastError;
    port = null;
  });
}

function send(obj) {
  if (port) port.postMessage(obj);
}

async function handle(msg) {
  switch (msg.cmd) {
    case "hello":
      return { ok: true, version: chrome.runtime.getManifest().version };
    case "list":
      return { tabs: (await chrome.tabs.query({})).map(describe) };
    case "discard":
      return discard(msg.ids || []);
    case "importBookmarks":
      return importBookmarks(msg.root, msg.groups || []);
    case "importGroups":
      return store.importGroups(msg.groups || []);
    case "exportGroups":
      return { groups: await store.allGroups(), profileId: await profileId() };
    case "savedStats":
      return listStats(await store.allGroups());
    case "openList":
      await openList();
      return { ok: true };
    default:
      throw new Error("unknown command " + msg.cmd);
  }
}

function describe(t) {
  return {
    id: t.id,
    windowId: t.windowId,
    title: t.title || "",
    url: t.url || t.pendingUrl || "",
    active: !!t.active,
    pinned: !!t.pinned,
    audible: !!t.audible,
    discarded: !!t.discarded,
    // "unloaded": restored after a restart and never opened. It has no process.
    status: t.status || "",
    autoDiscardable: t.autoDiscardable !== false,
    lastAccessed: t.lastAccessed || 0,
  };
}

async function discard(ids) {
  const done = [];
  const failed = [];
  for (const id of ids) {
    try {
      const t = await chrome.tabs.discard(id);
      (t ? done : failed).push(id);
    } catch (e) {
      failed.push(id);
    }
  }
  return { done, failed };
}

// Bookmarks go to "Other bookmarks" / <root> / <group>. Running the same
// import again adds to the same folders and skips URLs that are already there.
async function importBookmarks(root, groups) {
  const top = await chrome.bookmarks.getChildren("0");
  const other = top.find((n) => n.id === "2") || top[top.length - 1];
  const rootFolder = await folder(other.id, root);
  let created = 0;
  let skipped = 0;
  for (const g of groups) {
    const f = await folder(rootFolder.id, g.name);
    const have = new Set((await chrome.bookmarks.getChildren(f.id)).map((n) => n.url));
    for (const item of g.items) {
      if (have.has(item.url)) { skipped++; continue; }
      try {
        await chrome.bookmarks.create({ parentId: f.id, title: item.title || item.url, url: item.url });
        have.add(item.url);
        created++;
      } catch (e) {
        skipped++; // a URL Chrome does not accept as a bookmark
      }
    }
  }
  return { created, skipped, folderId: rootFolder.id };
}

async function folder(parentId, title) {
  const found = (await chrome.bookmarks.getChildren(parentId)).find((n) => !n.url && n.title === title);
  return found || chrome.bookmarks.create({ parentId, title });
}

// A name for this Chrome profile, for the backup files.
async function profileId() {
  const { profileId: have } = await chrome.storage.local.get("profileId");
  if (have) return have;
  const made = newId().slice(0, 8);
  await chrome.storage.local.set({ profileId: made });
  return made;
}

// MARK: saved tabs

const LIST = chrome.runtime.getURL("tabs.html");

async function openList(windowId) {
  const open = (await chrome.tabs.query(windowId ? { windowId } : {})).find((t) => (t.url || "").split(/[?#]/)[0] === LIST);
  if (open) {
    await chrome.tabs.update(open.id, { active: true });
    await chrome.windows.update(open.windowId, { focused: true });
    return open;
  }
  return chrome.tabs.create({ url: LIST, active: true, ...(windowId ? { windowId } : {}) });
}

// Save the tabs of a scope (see pickTabs), then close them. The list is
// written first: a tab closes only when it is in the list.
async function save(scope) {
  const all = await chrome.tabs.query({});
  const [current] = await chrome.tabs.query({ active: true, lastFocusedWindow: true });
  if (!current) return { saved: 0 };
  const picked = pickTabs(all, scope, current);
  if (!picked.length) return { saved: 0 };
  const names = new Map((await chrome.tabGroups.query({})).map((g) => [g.id, { name: g.title || "", color: g.color }]));
  await store.saveGroups(groupTabs(picked, names, Date.now()));

  // Show the list. It also keeps this window open when all its tabs go.
  if (scope !== "tab" && scope !== "selected") await openList(current.windowId);
  else if (picked.length === all.filter((t) => t.windowId === current.windowId).length) await openList(current.windowId);

  // A tab that went to another page since then is not in the list: keep it.
  const now = new Map((await chrome.tabs.query({})).map((t) => [t.id, t.url || t.pendingUrl]));
  const close = picked.filter((t) => now.get(t.id) === (t.url || t.pendingUrl)).map((t) => t.id);
  await chrome.tabs.remove(close);
  return { saved: picked.length };
}

const SCOPES = [
  ["window", "Save all tabs in this window"],
  ["tab", "Save this tab"],
  ["others", "Save all tabs except this one"],
  ["left", "Save the tabs to the left"],
  ["right", "Save the tabs to the right"],
  ["group", "Save this tab group"],
  ["all", "Save all tabs in all windows"],
];

function makeMenus() {
  chrome.contextMenus.removeAll(() => {
    const top = chrome.contextMenus.create({ id: "top", title: "DevPulse Tabs", contexts: ["page", "action"] });
    chrome.contextMenus.create({ id: "open", parentId: top, title: "Open the saved tabs", contexts: ["page", "action"] });
    for (const [id, title] of SCOPES) {
      chrome.contextMenus.create({ id: "save-" + id, parentId: top, title, contexts: ["page", "action"] });
    }
    chrome.contextMenus.create({ id: "link", title: "Save this link to DevPulse Tabs", contexts: ["link"] });
  });
}

function run(name) {
  const work = name === "open" || name === "open-list" ? openList() : save(name.replace("save-", ""));
  work.catch((e) => console.error("DevPulse Tabs:", e));
}

chrome.commands.onCommand.addListener(run);
chrome.contextMenus.onClicked.addListener((info) => {
  if (info.menuItemId !== "link") return run(String(info.menuItemId));
  const url = realUrl(info.linkUrl || "");
  if (!isSavable(url)) return;
  const title = info.selectionText || url;
  store.saveGroups([{ id: newId(), name: "", createdAt: Date.now(), tabs: [{ id: newId(), url, title }] }])
    .catch((e) => console.error("DevPulse Tabs:", e));
});
chrome.runtime.onMessage.addListener((msg, sender, reply) => {
  if (sender.id !== chrome.runtime.id) return false;
  const work = msg.cmd === "save" ? save(msg.scope) : msg.cmd === "openList" ? openList() : null;
  if (!work) return false;
  work.then((r) => reply({ ok: true, ...(msg.cmd === "save" ? r : {}) }), (e) => reply({ error: String(e.message || e) }));
  return true;
});

connect();
chrome.runtime.onStartup.addListener(connect);
chrome.runtime.onInstalled.addListener(() => {
  makeMenus();
  connect();
});
chrome.alarms.create("devpulse-connect", { periodInMinutes: 1 });
chrome.alarms.create("devpulse-trash", { periodInMinutes: 720 });
chrome.alarms.onAlarm.addListener((a) => {
  if (a.name === "devpulse-trash") store.purgeTrash().catch(() => {});
  else connect();
});
