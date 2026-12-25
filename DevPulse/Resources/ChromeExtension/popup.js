import { isIdle, pickTabs } from "./lib.js";

const message = document.getElementById("message");

async function send(msg) {
  const r = await chrome.runtime.sendMessage(msg);
  if (r?.error) message.textContent = `Not saved: ${r.error}`;
  else window.close();
}

const all = await chrome.tabs.query({});
const [current] = await chrome.tabs.query({ active: true, currentWindow: true });
for (const b of document.querySelectorAll("[data-scope]")) {
  const n = current ? pickTabs(all, b.dataset.scope, current).length : 0;
  b.append(Object.assign(document.createElement("span"), { textContent: n, className: "count" }));
  b.disabled = n === 0;
  // One selected tab is "this tab"; no tab group: nothing to show.
  if ((b.dataset.scope === "selected" && n < 2) || (b.dataset.scope === "group" && n === 0)) b.hidden = true;
  b.addEventListener("click", () => send({ cmd: "save", scope: b.dataset.scope }));
}
document.getElementById("open").addEventListener("click", () => send({ cmd: "openList" }));

// MARK: suspend

const suspend = document.getElementById("suspend");

async function refresh() {
  const tabs = await chrome.tabs.query({});
  const idle = tabs.filter((t) => isIdle(t, Date.now()));
  const sleeping = tabs.filter((t) => t.discarded || t.status === "unloaded").length;
  suspend.disabled = idle.length === 0;
  suspend.replaceChildren("Suspend idle tabs", Object.assign(document.createElement("span"), { textContent: idle.length, className: "count" }));
  document.getElementById("memory").textContent = `${tabs.length} tabs, ${sleeping} suspended. Idle: not used for 2 hours. A click reloads a suspended tab; text you typed and did not send is lost.`;
  return idle;
}

suspend.addEventListener("click", async () => {
  let done = 0;
  for (const t of await refresh()) {
    try { if (await chrome.tabs.discard(t.id)) done++; } catch {} // Chrome refused this tab
  }
  message.textContent = `Suspended ${done} tab${done === 1 ? "" : "s"}.`;
  await refresh();
});

await refresh();
