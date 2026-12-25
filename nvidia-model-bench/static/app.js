const SUGGESTED = [
  "nvidia/nemotron-3-nano-omni-30b-a3b-reasoning",
  "nvidia/nemotron-3.5-super-vl-120b-a12b",
  "nvidia/nemotron-3.5-lightning-30b-a3b",
  "thinkingmachines/inkling-2-mini",
  "poolside/laguna-xs-2.1",
  "z-ai/glm-5.3-flash",
  "qwen/qwen4-35b-a3b",
];

const HINTS = {
  "nvidia/nemotron-3-nano-omni-30b-a3b-reasoning": "Fastest live reasoning",
  "nvidia/nemotron-3.5-super-vl-120b-a12b": "120B MoE",
  "nvidia/nemotron-3.5-lightning-30b-a3b": "30B MoE",
  "poolside/laguna-xs-2.1": "Direct non-thinking chat",
};

const MODE_NOTES = {
  normal: "Two models at a time (30s timeout) with automatic 429 retry.",
  slow: "Sequential (1 at a time, 2.2s gap ≈ 24 RPM, 45s timeout). Safe for testing all models without hitting rate limits.",
  fast: "Four models at a time (20s timeout) for a quick check of warm endpoints.",
};

const DEAD_STATES = new Set(["decommissioned", "degraded"]);

const modelList = document.getElementById("modelList");
const modelSearch = document.getElementById("modelSearch");
const modelCount = document.getElementById("modelCount");
const refreshModelsBtn = document.getElementById("refreshModelsBtn");
const hideDeadToggle = document.getElementById("hideDeadToggle");
const deadCount = document.getElementById("deadCount");
const selectedCount = document.getElementById("selectedCount");
const resultList = document.getElementById("resultList");
const resultSearch = document.getElementById("resultSearch");
const sortSelect = document.getElementById("sort");
const runBtn = document.getElementById("runBtn");
const runNote = document.getElementById("runNote");
const runState = document.getElementById("runState");
const progress = document.getElementById("progress");
const progressText = document.getElementById("progressText");
const progressBar = document.getElementById("progressBar");
const meters = document.getElementById("meters");
const keyState = document.getElementById("keyState");
const keyBox = document.getElementById("keyBox");
const apiKey = document.getElementById("apiKey");
const promptBox = document.getElementById("prompt");
const configDialog = document.getElementById("configDialog");
const configCode = document.getElementById("configCode");
const configNote = document.getElementById("configNote");

let models = [];
let filter = "all";
let hideDead = localStorage.getItem("nvbench-hide-dead") === "1";
hideDeadToggle.checked = hideDead;
let selected = new Set();
let results = [];
let previous = loadHistory();
let running = false;
let maxTokens = 384;
let mode = "normal";
let userPickedMode = false;
let serverHasKey = false;

function loadHistory() {
  try {
    const saved = JSON.parse(localStorage.getItem("nvbench-last") || "null");
    return saved && typeof saved === "object" ? saved : {};
  } catch {
    return {};
  }
}

function saveHistory(rows) {
  const next = { ...previous };
  rows.forEach((row) => {
    if (row.ttft_ms != null) {
      next[row.model] = { ttft_ms: row.ttft_ms, answer_ms: row.answer_ms, tps: row.tps, at: Date.now() };
    }
  });
  localStorage.setItem("nvbench-last", JSON.stringify(next));
  previous = next;
}

function escapeHtml(value) {
  return String(value).replace(/[&<>"']/g, (char) => ({
    "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;",
  })[char]);
}

function isDeadModel(model) {
  const st = model && model.health && model.health.state;
  return Boolean(st && DEAD_STATES.has(st));
}

function healthBadgeHtml(model) {
  const h = model && model.health;
  if (!h || !h.state) return "";
  if (h.state === "decommissioned") {
    const code = h.statusCode ? ` · ${h.statusCode}` : "";
    return `<span class="flag dead" title="${escapeHtml(h.error || "Decommissioned / unprovisioned on NVIDIA Build")}">decommissioned${escapeHtml(code)}</span>`;
  }
  if (h.state === "degraded") {
    return `<span class="flag dead" title="${escapeHtml(h.error || "Upstream NVIDIA function degraded")}">degraded · 400</span>`;
  }
  if (h.state === "timeout") {
    return `<span class="flag slow" title="${escapeHtml(h.error || "Last test timed out in NVIDIA's queue")}">queue timeout</span>`;
  }
  if (h.state === "gateway_error") {
    return `<span class="flag slow" title="${escapeHtml(h.error || "Upstream gateway error")}">gateway ${escapeHtml(h.statusCode || "5xx")}</span>`;
  }
  if (h.state === "live") {
    const ms = h.ttft_ms != null ? ` · ${Math.round(h.ttft_ms)} ms` : "";
    return `<span class="flag ok" title="Verified responsive">live${escapeHtml(ms)}</span>`;
  }
  return "";
}

function applyResultToModelHealth(res) {
  if (!res || !res.model) return;
  const target = models.find((m) => m.id === res.model);
  if (!target) return;
  const st = res.healthState || (res.ok ? "live" : "error");
  if (st === "rate_limited" || st === "auth_error") return;
  target.health = {
    state: st,
    statusCode: res.statusCode,
    ttft_ms: res.ttft_ms,
    error: res.error || "",
    at: Math.floor(Date.now() / 1000),
  };
}

function setMode(nextMode, manual = false) {
  if (!MODE_NOTES[nextMode]) return;
  mode = nextMode;
  if (manual) userPickedMode = true;
  document.querySelectorAll("#modes .chip").forEach((chip) => {
    chip.classList.toggle("on", chip.dataset.mode === mode);
  });
  runNote.textContent = MODE_NOTES[mode];
}

function syncAutoMode() {
  if (userPickedMode) return;
  if (selected.size > 8 && mode !== "slow") {
    setMode("slow", false);
  } else if (selected.size <= 8 && mode === "slow") {
    setMode("normal", false);
  }
}

function visibleModels(includeDeadOverride = null) {
  const query = modelSearch.value.trim().toLowerCase();
  const shouldHideDead = includeDeadOverride === null ? hideDead : !includeDeadOverride;
  return models.filter((model) => {
    if (shouldHideDead && isDeadModel(model)) return false;
    if (filter !== "all" && model.category !== filter) return false;
    if (!query) return true;
    return model.id.toLowerCase().includes(query) || model.name.toLowerCase().includes(query);
  });
}

function updateSelectedSummary() {
  selectedCount.textContent = `${selected.size} selected`;
  syncAutoMode();
}

function renderModels() {
  const totalDead = models.filter(isDeadModel).length;
  const totalActive = models.length - totalDead;
  deadCount.textContent = String(totalDead);
  modelCount.textContent = totalDead ? `${totalActive} active · ${models.length} listed` : `${models.length} listed`;
  const rows = visibleModels();
  updateSelectedSummary();
  if (!rows.length) {
    modelList.innerHTML = `<p class="empty">No models match.</p>`;
    return;
  }
  modelList.innerHTML = rows.map((model) => {
    const dead = isDeadModel(model);
    const hint = HINTS[model.id] && !dead ? `<span class="hint">${escapeHtml(HINTS[model.id])}</span>` : "";
    const flag = healthBadgeHtml(model);
    const metaBits = [model.id, model.category];
    if (model.supports_thinking) metaBits.push("thinking");
    return `<label class="model${dead ? " is-dead" : ""}">
      <input type="checkbox" value="${escapeHtml(model.id)}" ${selected.has(model.id) ? "checked" : ""}>
      <span>
        <div class="model-title"><b>${escapeHtml(model.name)}</b>${flag}</div>
        <small>${escapeHtml(metaBits.join(" · "))}</small>
        ${hint}
      </span>
    </label>`;
  }).join("");
}

function pickSuggested() {
  const activeModels = models.filter((m) => !isDeadModel(m));
  selected = new Set(SUGGESTED.filter((id) => activeModels.some((model) => model.id === id)).slice(0, 5));
  if (!selected.size) {
    activeModels.filter((model) => model.category !== "other").slice(0, 5).forEach((model) => selected.add(model.id));
  }
}

function metric(value, suffix) {
  if (value == null) return "—";
  return `${value}${suffix || ""}`;
}

function deltaText(modelId, ttft) {
  const prior = previous[modelId];
  if (!prior || prior.ttft_ms == null || ttft == null) return "";
  const diff = Math.round(ttft - prior.ttft_ms);
  if (Math.abs(diff) < 30) return `<span class="delta">same as last run</span>`;
  const word = diff < 0 ? "faster" : "slower";
  return `<span class="delta">${Math.abs(diff)} ms ${word} than last run</span>`;
}

function ranked() {
  const query = resultSearch.value.trim().toLowerCase();
  const sort = sortSelect.value;
  const rows = results.filter((row) => !query || row.model.toLowerCase().includes(query) || (row.error || "").toLowerCase().includes(query));
  const score = (row) => {
    if (!row.ok) return Number.POSITIVE_INFINITY;
    if (sort === "answer") {
      const ans = row.answer_ms != null ? row.answer_ms : (row.thinking_only ? Number.POSITIVE_INFINITY - 1 : row.total_ms);
      return ans == null ? Number.POSITIVE_INFINITY : ans;
    }
    if (sort === "tps") return row.tps == null ? Number.POSITIVE_INFINITY : -row.tps;
    if (sort === "total") return row.total_ms == null ? Number.POSITIVE_INFINITY : row.total_ms;
    if (sort === "name") return row.model;
    return row.ttft_ms == null ? Number.POSITIVE_INFINITY : row.ttft_ms;
  };
  return rows.sort((a, b) => {
    const left = score(a);
    const right = score(b);
    if (typeof left === "string") return left.localeCompare(right);
    return left - right;
  });
}

function renderResults() {
  const rows = ranked();
  const ok = results.filter((row) => row.ok && row.ttft_ms != null);
  const fastest = ok.reduce((best, row) => (row.ttft_ms < best.ttft_ms ? row : best), ok[0]);
  const tpsRows = results.filter((row) => row.ok && row.tps != null);
  const richest = tpsRows.reduce((best, row) => (row.tps > best.tps ? row : best), tpsRows[0]);
  const failed = results.filter((row) => !row.ok).length;
  if (results.length) {
    meters.hidden = false;
    document.getElementById("bestTtft").textContent = fastest ? `${Math.round(fastest.ttft_ms)} ms` : "—";
    document.getElementById("bestTtftName").textContent = fastest ? fastest.model.split("/").pop() : "";
    document.getElementById("bestTps").textContent = richest ? `${richest.tps}` : "—";
    document.getElementById("bestTpsName").textContent = richest ? richest.model.split("/").pop() : "";
    document.getElementById("doneCount").textContent = `${ok.length} / ${results.length}`;
    document.getElementById("failCount").textContent = failed ? `${failed} failed` : "all answered";
  }
  if (!rows.length) {
    resultList.innerHTML = `<p class="empty">${results.length ? "No results match." : "Pick a few models and run a sample. Slow mode tests sequentially with 2.2s pacing so NVIDIA rate limits do not skew large sweeps."}</p>`;
    return;
  }
  const bestTtft = fastest ? fastest.ttft_ms : null;
  let place = 0;
  resultList.innerHTML = rows.map((row) => {
    const name = row.model.split("/").pop();
    const width = bestTtft && row.ttft_ms ? Math.max(8, Math.min(100, (bestTtft / row.ttft_ms) * 100)) : 0;
    const tokenNote = row.tokens == null ? "" : `${row.tokens} token${row.tokens === 1 ? "" : "s"}${row.tokens_estimated ? " est." : ""}`;
    const status = row.ok ? "Answered" : (row.error || "Failed");
    const rank = row.ok ? ++place : "";
    const badges = [];
    if (row.used_reasoning) {
      if (row.answer_ms != null) {
        badges.push(`<span class="badge">thinking · answer at ${Math.round(row.answer_ms)} ms</span>`);
      } else {
        badges.push(`<span class="badge warn">thinking only</span>`);
      }
    }
    if (row.healthState === "decommissioned") {
      badges.push(`<span class="badge dead">decommissioned</span>`);
    } else if (row.healthState === "degraded") {
      badges.push(`<span class="badge dead">degraded</span>`);
    }
    if (row.retries > 0) {
      badges.push(`<span class="badge warn">retried ×${row.retries}</span>`);
    }
    return `<article class="result${row.ok ? "" : " fail"}">
      <header>
        <span class="rank">${rank}</span>
        <div>
          <b>${escapeHtml(name)}</b>
          <div class="id">${escapeHtml(row.model)}</div>
          <div class="meta-line">${deltaText(row.model, row.ttft_ms)}${badges.join("")}</div>
        </div>
        <div class="metric${row.ttft_ms == null ? " bad" : ""}"><b>${metric(row.ttft_ms, " ms")}</b><span>first token</span></div>
        <div class="metric"><b>${metric(row.tps)}</b><span>tokens/s</span></div>
        <div class="metric"><b>${metric(row.total_ms, " ms")}</b><span>${escapeHtml(tokenNote || (row.ok ? "Answered" : `HTTP ${row.statusCode || "timeout"}`))}</span></div>
      </header>
      ${row.ok && width ? `<div class="bar"><span style="width:${width}%"></span></div>` : ""}
      ${row.snippet ? `<p class="snippet">${escapeHtml(row.snippet)}</p>` : ""}
      ${!row.ok ? `<p class="snippet err-text">${escapeHtml(status)}</p>` : ""}
    </article>`;
  }).join("");
}

async function loadModels(force = false) {
  refreshModelsBtn.disabled = true;
  modelCount.textContent = force ? "Refreshing…" : "Loading";
  try {
    const response = force
      ? await fetch("/api/models", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ apiKey: apiKey.value.trim() }),
        })
      : await fetch("/api/models", { cache: "no-store" });
    const data = await response.json();
    models = data.models || [];
    if (!force || !selected.size) {
      pickSuggested();
    } else {
      const valid = new Set(models.map((m) => m.id));
      selected = new Set(Array.from(selected).filter((id) => valid.has(id)));
      if (!selected.size) pickSuggested();
    }
    renderModels();
  } finally {
    refreshModelsBtn.disabled = false;
  }
}

async function loadStatus() {
  const response = await fetch("/api/status", { cache: "no-store" });
  const data = await response.json();
  serverHasKey = Boolean(data.key);
  const saved = localStorage.getItem("nvidia_api_key") || "";
  if (serverHasKey) {
    keyState.textContent = "Using the key on scratch-pc.";
    return;
  }
  keyBox.open = true;
  if (saved) apiKey.value = saved;
  keyState.textContent = saved
    ? "Using the key saved in this browser."
    : "Add an NVIDIA key. It stays in this browser.";
}

modelList.addEventListener("change", (event) => {
  const box = event.target;
  if (box.type !== "checkbox") return;
  if (box.checked) selected.add(box.value);
  else selected.delete(box.value);
  updateSelectedSummary();
});

hideDeadToggle.addEventListener("change", () => {
  hideDead = hideDeadToggle.checked;
  localStorage.setItem("nvbench-hide-dead", hideDead ? "1" : "0");
  renderModels();
});

refreshModelsBtn.addEventListener("click", () => {
  loadModels(true).catch(() => {
    modelCount.textContent = "Refresh failed";
  });
});

modelSearch.addEventListener("input", renderModels);
resultSearch.addEventListener("input", renderResults);
sortSelect.addEventListener("change", renderResults);

document.getElementById("chips").addEventListener("click", (event) => {
  const chip = event.target.closest(".chip");
  if (!chip) return;
  filter = chip.dataset.filter;
  document.querySelectorAll("#chips .chip").forEach((item) => item.classList.toggle("on", item === chip));
  renderModels();
});

document.getElementById("presets").addEventListener("click", (event) => {
  const chip = event.target.closest(".chip");
  if (!chip) return;
  promptBox.value = chip.dataset.prompt;
  maxTokens = Number(chip.dataset.tokens) || 384;
  document.querySelectorAll("#presets .chip").forEach((item) => item.classList.toggle("on", item === chip));
});

document.getElementById("modes").addEventListener("click", (event) => {
  const chip = event.target.closest(".chip");
  if (!chip || !chip.dataset.mode) return;
  setMode(chip.dataset.mode, true);
});

promptBox.addEventListener("input", () => {
  document.querySelectorAll("#presets .chip").forEach((item) => item.classList.remove("on"));
  maxTokens = promptBox.value.length > 180 ? 512 : 384;
});

document.getElementById("selectVisible").addEventListener("click", () => {
  visibleModels().filter((model) => !isDeadModel(model)).forEach((model) => selected.add(model.id));
  renderModels();
});
document.getElementById("selectAllRaw").addEventListener("click", () => {
  visibleModels().forEach((model) => selected.add(model.id));
  renderModels();
});
document.getElementById("selectRecommended").addEventListener("click", () => {
  pickSuggested();
  renderModels();
});
document.getElementById("selectNone").addEventListener("click", () => {
  selected.clear();
  renderModels();
});

document.addEventListener("keydown", (event) => {
  const typing = event.target && (event.target.tagName === "INPUT" || event.target.tagName === "TEXTAREA");
  if (event.key === "/" && !typing) {
    event.preventDefault();
    modelSearch.focus();
  }
});

runBtn.addEventListener("click", async () => {
  if (running) return;
  const chosen = Array.from(selected);
  if (!chosen.length) {
    runState.textContent = "Select at least one model.";
    return;
  }
  if (!serverHasKey && !apiKey.value.trim()) {
    keyBox.open = true;
    apiKey.focus();
    runState.textContent = "Add an API key for this run.";
    return;
  }
  if (!serverHasKey && apiKey.value.trim()) localStorage.setItem("nvidia_api_key", apiKey.value.trim());
  running = true;
  runBtn.disabled = true;
  results = [];
  renderResults();
  meters.hidden = true;
  progress.hidden = false;
  progressBar.style.width = "4%";
  const modeLabel = mode === "slow" ? "Slow mode" : (mode === "fast" ? "Fast mode" : "Normal mode");
  progressText.textContent = `Testing ${chosen.length} (${modeLabel})`;
  runState.textContent = `Running · ${modeLabel}`;
  let doneSoFar = 0;
  try {
    const response = await fetch("/api/probe", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        models: chosen,
        prompt: promptBox.value.trim(),
        maxTokens,
        mode,
        apiKey: apiKey.value.trim(),
      }),
    });
    if (!response.ok || !response.body) throw new Error(`HTTP ${response.status}`);
    const reader = response.body.getReader();
    const decoder = new TextDecoder();
    let buffer = "";
    while (true) {
      const chunk = await reader.read();
      if (chunk.done) break;
      buffer += decoder.decode(chunk.value, { stream: true });
      const parts = buffer.split("\n\n");
      buffer = parts.pop() || "";
      parts.forEach((part) => {
        const line = part.split("\n").find((item) => item.startsWith("data:"));
        if (!line) return;
        const event = JSON.parse(line.slice(5).trim());
        if (event.type === "testing" && event.model) {
          const shortName = event.model.split("/").pop();
          progressText.textContent = `${doneSoFar} of ${event.total} back · testing ${shortName}…`;
        }
        if (event.type === "result" && event.result) {
          doneSoFar = event.done;
          results.push(event.result);
          applyResultToModelHealth(event.result);
          progressText.textContent = `${event.done} of ${event.total} back`;
          progressBar.style.width = `${Math.round((event.done / event.total) * 100)}%`;
          renderModels();
          renderResults();
        }
        if (event.type === "end") runState.textContent = `Finished ${event.timestamp || ""} (${modeLabel})`.trim();
      });
    }
    saveHistory(results);
    renderModels();
    renderResults();
  } catch (error) {
    runState.textContent = "The sample did not finish.";
    resultList.insertAdjacentHTML("afterbegin", `<p class="empty">${escapeHtml(error.message || "Request failed")}</p>`);
  } finally {
    running = false;
    runBtn.disabled = false;
    progress.hidden = true;
  }
});

document.getElementById("configBtn").addEventListener("click", async () => {
  const responsiveSelected = results.filter((r) => r.ok).map((r) => r.model);
  const chosen = responsiveSelected.length
    ? responsiveSelected
    : Array.from(selected).filter((id) => {
        const m = models.find((item) => item.id === id);
        return !isDeadModel(m);
      });
  configCode.textContent = "Building…";
  configDialog.showModal();
  const response = await fetch("/api/opencode-config", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ models: chosen }),
  });
  const data = await response.json();
  configNote.textContent = responsiveSelected.length
    ? `Built from the ${responsiveSelected.length} responsive model(s) in your last run. ${data.note || ""}`.trim()
    : (data.note || configNote.textContent);
  configCode.textContent = JSON.stringify(data.config, null, 2);
});

document.getElementById("copyConfig").addEventListener("click", async () => {
  await navigator.clipboard.writeText(configCode.textContent);
  document.getElementById("copyConfig").textContent = "Copied";
  setTimeout(() => {
    document.getElementById("copyConfig").textContent = "Copy";
  }, 1200);
});

apiKey.addEventListener("change", () => {
  const value = apiKey.value.trim();
  if (!serverHasKey && value) localStorage.setItem("nvidia_api_key", value);
});

loadStatus().catch(() => {
  keyState.textContent = "Could not read the key status.";
});
loadModels().catch(() => {
  modelCount.textContent = "Catalogue failed";
  modelList.innerHTML = `<p class="empty">The model list did not load.</p>`;
});
