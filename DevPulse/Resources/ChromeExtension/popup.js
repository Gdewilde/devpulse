// The same rule as DevPulse (TabSuspend.candidates): a web page tab that is
// loaded, not the tab you see, not pinned, not playing sound, not kept active
// by Chrome, and not used for 2 hours.
const IDLE_MS = 2 * 3600 * 1000;

function isIdle(t, now) {
  return !t.active && !t.pinned && !t.audible && !t.discarded && t.autoDiscardable !== false &&
    t.status !== "unloaded" && /^https?:\/\//.test(t.url || "") &&
    t.lastAccessed && now - t.lastAccessed >= IDLE_MS;
}

async function refresh() {
  const tabs = await chrome.tabs.query({});
  const idle = tabs.filter((t) => isIdle(t, Date.now()));
  document.getElementById("total").textContent = tabs.length;
  document.getElementById("sleeping").textContent = tabs.filter((t) => t.discarded || t.status === "unloaded").length;
  document.getElementById("idle").textContent = idle.length;
  const b = document.getElementById("suspend");
  b.disabled = idle.length === 0;
  b.textContent = idle.length ? `Suspend ${idle.length} idle tab${idle.length === 1 ? "" : "s"}` : "No idle tabs";
  return idle;
}

document.getElementById("suspend").addEventListener("click", async () => {
  const idle = await refresh();
  let done = 0;
  for (const t of idle) {
    try { if (await chrome.tabs.discard(t.id)) done++; } catch (e) { /* Chrome refused this tab */ }
  }
  document.getElementById("done").textContent = `Suspended ${done} tab${done === 1 ? "" : "s"}.`;
  refresh();
});

refresh();
