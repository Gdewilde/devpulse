import { fromText, isSavable, listStats, search, toText } from "./lib.js";
import * as store from "./store.js";

const $ = (id) => document.getElementById(id);
const PAGE = 40; // groups drawn at a time
const ASK_ABOVE = 25; // open more tabs than this only after a second click

let groups = [];
let shown = []; // the groups that match the search, or the trash
let drawn = 0;
let trashView = false;

function el(tag, props = {}, ...children) {
  const e = Object.assign(document.createElement(tag), props);
  e.append(...children);
  return e;
}
const plural = (n, word) => `${n.toLocaleString("en")} ${word}${n === 1 ? "" : "s"}`;
const date = (ms) => new Date(ms).toLocaleString("en-GB", { dateStyle: "medium", timeStyle: "short" });

// MARK: drawing

async function load() {
  // A change comes in while a name is edited: draw after the edit.
  if (document.activeElement?.matches?.("input.name")) return;
  groups = trashView ? (await store.allTrash()).map((e) => ({ ...e.group, tabs: e.tabs, trashId: e.id, deletedAt: e.deletedAt })) : await store.allGroups();
  draw(true);
}

function draw(keepPlace = false) {
  const count = keepPlace ? Math.max(drawn, PAGE) : PAGE;
  const y = window.scrollY;
  const query = $("search").value;
  shown = search(groups, query);
  const s = listStats(shown);
  $("stats").textContent = `${plural(s.tabs, "tab")} in ${plural(s.groups, "group")}${query.trim() ? " found" : trashView ? " in the trash" : ""}`;
  $("groups").replaceChildren();
  drawn = 0;
  if (!shown.length) {
    $("groups").append(el("p", { className: "empty", textContent:
      query.trim() ? "No saved tab matches." : trashView ? `The trash is empty. Deleted and opened tabs stay here for ${store.TRASH_DAYS} days.`
        : "No saved tabs yet. Click the DevPulse Tabs icon in the toolbar to save the tabs of this window." }));
  }
  drawMore(count);
  if (keepPlace) window.scrollTo(0, y);
}

function drawMore(count = PAGE) {
  $("groups").append(...shown.slice(drawn, drawn + count).map(groupView));
  drawn = Math.min(shown.length, drawn + count);
}
new IntersectionObserver((e) => { if (e[0].isIntersecting && drawn < shown.length) drawMore(); }, { rootMargin: "1200px" }).observe($("more"));

function groupView(g) {
  const section = el("section", { className: "group" });
  section.dataset.group = g.id;
  if (g.color) section.dataset.color = g.color;
  const head = el("div", { className: "head" });
  if (trashView) {
    head.append(el("strong", { textContent: g.name || plural(g.tabs.length, "tab") }),
      el("span", { className: "date", textContent: `removed ${date(g.deletedAt)}` }),
      button("Put back", () => store.restoreTrash(g.trashId).then(load)));
  } else {
    const name = el("input", { className: "name", value: g.name || "", placeholder: plural(g.tabs.length, "tab"), ariaLabel: "Group name" });
    name.addEventListener("keydown", (e) => { if (e.key === "Enter") name.blur(); });
    name.addEventListener("change", () => store.renameGroup(g.id, name.value.trim()).then(load));
    head.append(name, el("span", { className: "date", textContent: date(g.createdAt) }),
      confirmButton(g.tabs.length > ASK_ABOVE, "Open all", `Open ${g.tabs.length} tabs?`, () => openGroup(g)),
      button("Delete", () => remove(g, g.tabs)));
  }
  const list = el("ul", {}, ...g.tabs.map((t) => tabView(g, t)));
  section.append(head, list);
  if (!trashView) dropTarget(section, g.id, null);
  return section;
}

function tabView(g, t) {
  const icon = el("img", { alt: "", width: 16, height: 16, loading: "lazy" });
  const web = isSavable(t.url);
  if (web) icon.src = `/_favicon/?pageUrl=${encodeURIComponent(t.url)}&size=16`;
  // Only web addresses become links: an import can hold any text.
  const link = web ? el("a", { href: t.url, textContent: t.title, title: t.url, draggable: false })
    : el("span", { className: "plain", textContent: t.title, title: t.url });
  const row = el("li", {}, icon, link);
  if (trashView) return row;
  if (web) {
    link.addEventListener("click", (e) => { e.preventDefault(); openOne(g, t); });
    link.addEventListener("auxclick", (e) => { if (e.button === 1) { e.preventDefault(); openOne(g, t); } });
  }
  row.append(button("×", () => remove(g, [t]), `Delete ${t.title}`));
  row.draggable = true;
  row.addEventListener("dragstart", (e) => {
    e.dataTransfer.setData("application/x-devpulse-tab", JSON.stringify([t.id, g.id]));
    e.dataTransfer.setData("text/uri-list", t.url);
    e.dataTransfer.effectAllowed = "copyMove";
  });
  dropTarget(row, g.id, t.id);
  return row;
}

function button(text, onClick, label) {
  const b = el("button", { textContent: text, type: "button" });
  if (label) b.ariaLabel = label;
  b.addEventListener("click", () => Promise.resolve(onClick()).catch((e) => toast(`That did not work: ${e.message}`)));
  return b;
}

function confirmButton(ask, text, question, onClick) {
  let armed = !ask;
  const b = button(text, () => {
    if (armed) return onClick();
    armed = true;
    b.textContent = question;
    setTimeout(() => { armed = false; b.textContent = text; }, 4000);
  });
  return b;
}

function dropTarget(node, groupId, beforeId) {
  node.addEventListener("dragover", (e) => {
    if (!e.dataTransfer.types.includes("application/x-devpulse-tab")) return;
    e.preventDefault();
    e.stopPropagation();
    node.classList.add("over");
  });
  node.addEventListener("dragleave", () => node.classList.remove("over"));
  node.addEventListener("drop", (e) => {
    const data = e.dataTransfer.getData("application/x-devpulse-tab");
    node.classList.remove("over");
    if (!data) return;
    e.preventDefault();
    e.stopPropagation();
    const [tabId, fromId] = JSON.parse(data);
    store.moveTab(tabId, fromId, groupId, beforeId).then(load);
  });
}

// MARK: actions

async function remove(g, tabs) {
  const id = await store.removeTabs(g.id, tabs.map((t) => t.id));
  await load();
  if (id) toast(`Deleted ${plural(tabs.length, "tab")}.`, id);
}

// Opened tabs leave the list (they go to the trash), unless "Keep" is on.
async function opened(g, tabs) {
  if ($("keep").checked || !tabs.length) return;
  const id = await store.removeTabs(g.id, tabs.map((t) => t.id));
  await load();
  if (id) toast(`Opened ${plural(tabs.length, "tab")}.`, id);
}

async function openOne(g, t) {
  await chrome.tabs.create({ url: t.url, active: false });
  await opened(g, [t]);
}

async function openGroup(g) {
  const tabs = g.tabs.filter((t) => isSavable(t.url));
  if (!tabs.length) return;
  const w = await chrome.windows.create({ url: tabs[0].url, focused: true });
  const done = [tabs[0]];
  const ids = [w.tabs[0].id];
  for (const t of tabs.slice(1)) {
    try {
      ids.push((await chrome.tabs.create({ windowId: w.id, url: t.url, active: false })).id);
      done.push(t);
    } catch {} // Chrome refused this address: it stays in the list
  }
  if (g.color) {
    const groupId = await chrome.tabs.group({ tabIds: ids, createProperties: { windowId: w.id } });
    await chrome.tabGroups.update(groupId, { title: g.name || "", color: g.color });
  }
  await opened(g, done);
}

let toastTimer;
function toast(text, undoId) {
  const t = $("toast");
  t.firstElementChild.textContent = text;
  const undo = t.lastElementChild;
  undo.hidden = !undoId;
  undo.onclick = async () => { t.hidden = true; await store.restoreTrash(undoId); await load(); };
  t.hidden = false;
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => { t.hidden = true; }, 8000);
}

// MARK: header

let searchTimer;
$("search").addEventListener("input", () => { clearTimeout(searchTimer); searchTimer = setTimeout(draw, 120); });
$("show-trash").addEventListener("click", () => {
  trashView = !trashView;
  $("show-trash").ariaPressed = String(trashView);
  drawn = 0;
  load();
});
$("keep").checked = (await chrome.storage.local.get("keep")).keep === true;
$("keep").addEventListener("change", () => chrome.storage.local.set({ keep: $("keep").checked }));

$("show-io").addEventListener("click", () => { $("io-message").textContent = ""; $("io").showModal(); });
$("io-close").addEventListener("click", () => $("io").close());
$("io-export").addEventListener("click", async () => { $("io-text").value = toText(await store.allGroups()); $("io-text").select(); });
$("io-import").addEventListener("click", async () => {
  const found = fromText($("io-text").value, Date.now());
  if (!found.length) { $("io-message").textContent = "No links found in the text."; return; }
  const r = await store.importGroups(found);
  $("io-message").textContent = `Added ${plural(r.tabs, "tab")} in ${plural(r.groups, "group")}.` + (r.skipped ? ` Skipped ${r.skipped} already in the list.` : "");
  await load();
});
$("io-file").addEventListener("click", async () => {
  const blob = new Blob([JSON.stringify({ format: "devpulse-tabs", date: Date.now(), groups: await store.allGroups() })], { type: "application/json" });
  const a = el("a", { href: URL.createObjectURL(blob), download: `devpulse-tabs-${new Date().toISOString().slice(0, 10)}.json` });
  a.click();
  setTimeout(() => URL.revokeObjectURL(a.href), 10_000);
});

store.onChange(load);
await load();
