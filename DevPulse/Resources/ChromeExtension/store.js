// The saved tabs, in this extension's IndexedDB. The worker and the list page
// both write: each change reads and writes in one transaction, so that no
// change is lost.
//
//   groups: { id, name, createdAt, color?, tabs: [{ id, url, title }] }
//   trash:  { id, deletedAt, group (without tabs), tabs: [{ …tab, index }] }

import { newId, realUrl } from "./lib.js";

export const TRASH_DAYS = 30;
const channel = typeof BroadcastChannel === "undefined" ? null : new BroadcastChannel("saved-tabs");
export const onChange = (fn) => channel?.addEventListener("message", fn);

let opening = null;
function open() {
  opening ??= new Promise((resolve, reject) => {
    const r = indexedDB.open("saved-tabs", 1);
    r.onupgradeneeded = () => {
      r.result.createObjectStore("groups", { keyPath: "id" });
      r.result.createObjectStore("trash", { keyPath: "id" });
    };
    r.onsuccess = () => resolve(r.result);
    r.onerror = () => { opening = null; reject(r.error); };
  });
  return opening;
}

const got = (req) => new Promise((resolve, reject) => {
  req.onsuccess = () => resolve(req.result);
  req.onerror = () => reject(req.error);
});

// Run `work` in one transaction. Resolves when the data is on disk.
async function change(work) {
  const db = await open();
  const tx = db.transaction(["groups", "trash"], "readwrite", { durability: "strict" });
  const done = new Promise((resolve, reject) => {
    tx.oncomplete = resolve;
    tx.onabort = () => reject(tx.error || new Error("the change was not saved"));
  });
  let result;
  try {
    result = await work(tx.objectStore("groups"), tx.objectStore("trash"));
  } catch (e) {
    try { tx.abort(); } catch {}
    done.catch(() => {});
    throw e;
  }
  await done;
  channel?.postMessage("changed");
  return result;
}

const newestFirst = (a, b) => b.createdAt - a.createdAt;

export async function allGroups() {
  const db = await open();
  return (await got(db.transaction("groups").objectStore("groups").getAll())).sort(newestFirst);
}

export async function allTrash() {
  const db = await open();
  return (await got(db.transaction("trash").objectStore("trash").getAll())).sort((a, b) => b.deletedAt - a.deletedAt);
}

/** Add groups. A page can be in more than one group, as in OneTab. */
export const saveGroups = (added) => change(async (groups) => {
  for (const g of added) groups.put(g);
});

const pages = (tabs) => [...new Set(tabs.map((t) => t.url))].sort().join("\n");

/**
 * Add imported groups. A group with the same pages as one in the list is
 * skipped, so the same import can run again. A group that comes in two parts
 * (same id) is one group.
 */
export const importGroups = (added) => change(async (groups) => {
  const byId = new Map((await got(groups.getAll())).map((g) => [g.id, g]));
  const have = new Set([...byId.values()].map((g) => pages(g.tabs)));
  let tabs = 0, skipped = 0;
  const touched = new Set();
  for (const g of added) {
    const id = g.id || newId();
    const old = byId.get(id);
    const urls = new Set(old?.tabs.map((t) => t.url));
    const fresh = [];
    for (const t of g.tabs || g.items || []) {
      const url = realUrl(t.url);
      if (!url || urls.has(url)) { skipped++; continue; }
      urls.add(url);
      fresh.push({ id: newId(), url, title: t.title || url });
    }
    if (!fresh.length) continue;
    if (!old && have.has(pages(fresh))) { skipped += fresh.length; continue; }
    tabs += fresh.length;
    const next = old ? { ...old, tabs: [...old.tabs, ...fresh] }
      : { id, name: g.name || "", createdAt: g.createdAt || Date.now(), tabs: fresh, ...(g.color ? { color: g.color } : {}) };
    byId.set(id, next);
    have.add(pages(next.tabs));
    touched.add(id);
    groups.put(next);
  }
  return { groups: touched.size, tabs, skipped };
});

/** Move tabs from a group to the trash. Returns the trash id, for undo. */
export const removeTabs = (groupId, tabIds) => change(async (groups, trash) => {
  const g = await got(groups.get(groupId));
  if (!g) return null;
  const ids = new Set(tabIds);
  const gone = g.tabs.map((t, index) => ({ ...t, index })).filter((t) => ids.has(t.id));
  if (!gone.length) return null;
  const keep = g.tabs.filter((t) => !ids.has(t.id));
  if (keep.length) groups.put({ ...g, tabs: keep });
  else groups.delete(g.id);
  const { tabs, ...group } = g;
  const entry = { id: newId(), deletedAt: Date.now(), group, tabs: gone };
  trash.put(entry);
  return entry.id;
});

/** Put a trash entry back in its group, or make the group again. */
export const restoreTrash = (trashId) => change(async (groups, trash) => {
  const e = await got(trash.get(trashId));
  if (!e) return;
  const g = (await got(groups.get(e.group.id))) || { ...e.group, tabs: [] };
  const tabs = [...g.tabs];
  for (const { index, ...t } of e.tabs) tabs.splice(Math.min(index, tabs.length), 0, t);
  groups.put({ ...g, tabs });
  trash.delete(trashId);
});

export const purgeTrash = (olderThan = Date.now() - TRASH_DAYS * 86_400_000) => change(async (_, trash) => {
  for (const e of await got(trash.getAll())) if (e.deletedAt <= olderThan) trash.delete(e.id);
});

export const renameGroup = (id, name) => change(async (groups) => {
  const g = await got(groups.get(id));
  if (g) groups.put({ ...g, name });
});

/** Move a tab in front of `beforeId`, or to the end of the group. */
export const moveTab = (tabId, fromId, toId, beforeId) => change(async (groups) => {
  if (tabId === beforeId) return;
  const from = await got(groups.get(fromId));
  const to = fromId === toId ? from : await got(groups.get(toId));
  const tab = from?.tabs.find((t) => t.id === tabId);
  if (!tab || !to) return;
  const rest = from.tabs.filter((t) => t.id !== tabId);
  const target = fromId === toId ? rest : [...to.tabs];
  const i = target.findIndex((t) => t.id === beforeId);
  target.splice(i < 0 ? target.length : i, 0, tab);
  if (fromId !== toId) {
    if (rest.length) groups.put({ ...from, tabs: rest });
    else groups.delete(fromId);
  }
  groups.put({ ...to, tabs: target });
});
