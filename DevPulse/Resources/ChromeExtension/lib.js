// Rules for the saved tabs. No Chrome APIs here, so `node --test` can run them.

export const newId = () => crypto.randomUUID();

/** Only web pages are saved. Chrome pages and files stay open. */
export const isSavable = (url) => /^https?:\/\//i.test(url || "");

/**
 * The page behind a tab-suspender placeholder. Suspenders show their own
 * page and keep the address in it ("park.html?url=…", "suspended.html#uri=…").
 */
export function realUrl(url) {
  if (!/^chrome-extension:\/\//.test(url || "")) return url || "";
  const uri = url.match(/[#&?]uri=(https?:\/\/.*)$/);
  if (uri) return uri[1];
  try {
    const u = new URL(url).searchParams.get("url");
    if (isSavable(u)) return u;
  } catch {}
  return url;
}

/**
 * The tabs to save for a scope: tab, selected, window, others, left, right,
 * group or all. Pinned tabs stay, except when you ask for that one tab.
 * Incognito tabs are never written to disk.
 */
export function pickTabs(tabs, scope, current) {
  const here = (t) => t.windowId === current.windowId;
  const inScope = {
    tab: (t) => t.id === current.id,
    selected: (t) => here(t) && t.highlighted,
    window: here,
    others: (t) => here(t) && t.id !== current.id,
    left: (t) => here(t) && t.index < current.index,
    right: (t) => here(t) && t.index > current.index,
    group: (t) => here(t) && current.groupId > -1 && t.groupId === current.groupId,
    all: () => true,
  }[scope];
  if (!inScope) throw new Error("unknown scope " + scope);
  return tabs.filter((t) => inScope(t) && !t.incognito && (!t.pinned || scope === "tab")
    && isSavable(realUrl(t.url || t.pendingUrl)));
}

/**
 * Saved groups for these tabs: one for each window, and one for each Chrome
 * tab group with its name and color. The same page twice is saved once.
 */
export function groupTabs(tabs, groupInfo, now) {
  const out = new Map();
  const seen = new Set();
  for (const t of [...tabs].sort((a, b) => a.windowId - b.windowId || a.index - b.index)) {
    const url = realUrl(t.url || t.pendingUrl);
    if (seen.has(url)) continue;
    seen.add(url);
    const inGroup = (t.groupId ?? -1) > -1;
    const key = inGroup ? "g" + t.groupId : "w" + t.windowId;
    if (!out.has(key)) {
      const info = (inGroup && groupInfo.get(t.groupId)) || {};
      // 1 ms apart, so that the order stays.
      out.set(key, { id: newId(), name: info.name || "", createdAt: now - out.size, tabs: [], ...(inGroup ? { color: info.color || "grey" } : {}) });
    }
    out.get(key).tabs.push({ id: newId(), url, title: t.title || url });
  }
  return [...out.values()];
}

const IDLE_MS = 2 * 3600 * 1000;

/**
 * The same rule as DevPulse (TabSuspend.candidates): a web page tab that is
 * loaded, not the tab you see, not pinned, not playing sound, not kept active
 * by Chrome, and not used for 2 hours.
 */
export const isIdle = (t, now) =>
  !t.active && !t.pinned && !t.audible && !t.discarded && t.autoDiscardable !== false &&
  t.status !== "unloaded" && isSavable(t.url) && !!t.lastAccessed && now - t.lastAccessed >= IDLE_MS;

/** Groups with the tabs that match every word of the search. */
export function search(groups, query) {
  const words = query.toLowerCase().split(/\s+/).filter(Boolean);
  if (!words.length) return groups;
  const out = [];
  for (const g of groups) {
    const name = (g.name || "").toLowerCase();
    const tabs = g.tabs.filter((t) => {
      const text = `${name}\n${t.title}\n${t.url}`.toLowerCase();
      return words.every((w) => text.includes(w));
    });
    if (tabs.length) out.push({ ...g, tabs });
  }
  return out;
}

/** "url | title" lines with a blank line between groups: OneTab's format. */
export const toText = (groups) =>
  groups.map((g) => g.tabs.map((t) => `${t.url} | ${t.title.replace(/\s+/g, " ")}`).join("\n")).join("\n\n") + "\n";

/** Read toText or a OneTab "Export URLs" text. */
export function fromText(text, now) {
  const groups = [];
  for (const block of text.split(/\r?\n[ \t]*\r?\n/)) {
    const tabs = [];
    for (const line of block.split(/\r?\n/)) {
      const m = line.trim().match(/^([a-z][a-z0-9+.-]*:\/\/\S+)(?:\s+\|\s?(.*))?$/i);
      if (m) tabs.push({ url: m[1], title: m[2] || m[1] });
    }
    if (tabs.length) groups.push({ name: "", createdAt: now - groups.length, tabs });
  }
  return groups;
}

export const listStats = (groups) => ({ groups: groups.length, tabs: groups.reduce((n, g) => n + g.tabs.length, 0) });
