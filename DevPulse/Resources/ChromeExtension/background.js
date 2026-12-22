// DevPulse Tabs: the bridge between Chrome and the DevPulse menu bar app.
//
// DevPulse asks; this worker answers. It can list tabs, discard tabs with
// Chrome's own discard (the tab stays in the tab strip, its history and
// scroll position stay, a click reloads it), and add bookmarks for an
// import. It has no host permissions and no content scripts: it cannot read
// or change any page.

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

connect();
chrome.runtime.onStartup.addListener(connect);
chrome.runtime.onInstalled.addListener(connect);
chrome.alarms.create("devpulse-connect", { periodInMinutes: 1 });
chrome.alarms.onAlarm.addListener(connect);
