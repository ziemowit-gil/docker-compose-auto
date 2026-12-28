"use strict";

const $ = (id) => document.getElementById(id);
const REFRESH_MS = 5000;
const SECRET_KEY = /PASS|SECRET|TOKEN|KEY|CREDENTIAL|DSN|DATABASE_URL/i;
const STATE_LABELS = {
  running: "Działa", exited: "Zatrzymana", created: "Utworzona", paused: "Wstrzymana",
  restarting: "Restartuje się", dead: "Awaria", missing: "Brak kontenera",
};
const BUSY_LABELS = { start: "Uruchamiam…", stop: "Zatrzymuję…", restart: "Restartuję…", env: "Odtwarzam kontener…", network: "Zmieniam sieć…", ports: "Zmieniam porty…", create: "Tworzę…", volumes: "Zmieniam wolumeny…", update: "Aktualizuję…", rollback: "Wracam do poprzedniej wersji…", backup: "Robię kopię…", restore: "Przywracam dane…", cloudflare: "Zmieniam ustawienia Cloudflare…", limits: "Zmieniam limity…", remove: "Usuwam…" };
const DONE_LABELS = { limits: "działa z nowymi limitami", cloudflare: "działa z nowymi ustawieniami Cloudflare", start: "uruchomiona", stop: "zatrzymana", restart: "zrestartowana", env: "działa z nowymi zmiennymi", network: "działa w nowej sieci", ports: "działa na nowych portach", create: "utworzona i działa", volumes: "działa z nową listą wolumenów", remove: "usunięta" };

const busy = new Map();
let services = [];
let networks = [];
let stacks = { adopted: [], found: [] };
let setupRequired = false;
let networkTarget = null;
let portTarget = null;
let removeTarget = "";
let registry = { configured: false };
let rendered = "";
let openerKey = "";
let confirmAction = null;
let usage = { services: {} };
let usageTimer = null;
const openRows = new Set();
let timer = null;
let env = null;
let logsName = "";
let logsKind = "services";

function el(tag, props = {}, ...children) {
  const node = Object.assign(document.createElement(tag), props);
  node.append(...children);
  return node;
}

// Zablokowany przycisk zostaje w kolejności tabulacji, więc fokus nie znika w trakcie operacji.
function lock(node, locked) {
  if (locked) node.setAttribute("aria-disabled", "true");
  else node.removeAttribute("aria-disabled");
}
const isLocked = (node) => node.getAttribute("aria-disabled") === "true";

async function api(path, method = "GET", body) {
  let response;
  try {
    response = await fetch(`/api/${path}`, {
      method,
      headers: { "X-Docker-Panel": "1", "Content-Type": "application/json" },
      body: body === undefined ? undefined : JSON.stringify(body),
    });
  } catch {
    throw new Error("Brak połączenia z panelem.");
  }
  const data = await response.json().catch(() => ({}));
  if (response.status === 401 && !["login", "setup"].includes(path)) await showLogin();
  if (!response.ok) throw new Error(data.error || `Błąd ${response.status}`);
  return data;
}

async function showLogin() {
  clearTimeout(timer);
  setupRequired = (await api("setup").catch(() => ({}))).required === true;
  $("setup-fields").hidden = $("repeat-field").hidden = !setupRequired;
  $("token").required = $("repeat").required = setupRequired;
  $("password").autocomplete = setupRequired ? "new-password" : "current-password";
  $("login-submit").textContent = setupRequired ? "Załóż konto" : "Zaloguj";
  document.querySelectorAll("dialog[open]").forEach((dialog) => dialog.close());
  $("app").hidden = true;
  $("login").hidden = false;
  document.title = `${setupRequired ? "Załóż konto" : "Logowanie"} – Panel Docker`;
  askForCode(false);
  $(setupRequired ? "token" : "username").focus();
}

function askForCode(required) {
  $("code-field").hidden = !required;
  $("login-code").required = required;
  $("login-code").value = "";
  if (required) $("login-code").focus();
}

function notify(message, bad = false) {
  $("notice").textContent = message;
  $("notice").classList.toggle("bad", bad);
}

async function refresh() {
  clearTimeout(timer);
  try {
    [{ services }, { networks }, stacks] = await Promise.all([api("services"), api("networks"), api("stacks")]);
    const opened = $("app").hidden;
    $("login").hidden = true;
    $("app").hidden = false;
    if (opened) showView();
    render();
  } catch (error) {
    if (!$("login").hidden) return;
    $("app").hidden = false;
    notify(error.message, true);
  }
  timer = setTimeout(refresh, REFRESH_MS);
}

function address(service) {
  if (service.mode === "internal") return "tylko wewnątrz";
  if (service.mode === "port") return `port ${service.externalPort} → ${service.port}`;
  return `${service.fqdn} → ${service.port}`;
}

function render() {
  const running = services.filter((service) => service.state === "running").length;
  $("summary").textContent = services.length ? `działa ${running} z ${services.length}` : "";
  $("empty").hidden = services.length > 0;
  // Bez zmian nie przebudowujemy list, bo czytnik ekranu gubiłby miejsce co kilka sekund.
  const snapshot = JSON.stringify([services.map((service) => ({ ...service, status: "" })), networks, stacks, [...busy], [...openRows]]);
  if (snapshot === rendered) return;
  rendered = snapshot;
  const focused = document.activeElement?.dataset?.focusKey;
  $("services").replaceChildren(...services.map(renderService));
  $("networks").replaceChildren(...networks.map(renderNetwork));
  renderLinks();
  renderStacks();
  if (focused) document.querySelector(`[data-focus-key="${CSS.escape(focused)}"]`)?.focus();
}

function renderService(service) {
  const { name, state } = service;
  const working = busy.get(name);
  const running = state === "running";
  const stateClass = running ? "running" : ["restarting", "dead"].includes(state) ? "failing" : "";
  const button = (key, label, handler, disabled) => {
    const node = el("button", { type: "button", textContent: label, onclick: () => { if (!isLocked(node)) handler(); } });
    lock(node, Boolean(working) || disabled);
    node.dataset.focusKey = `${name}:${key}`;
    node.setAttribute("aria-label", `${label}: ${name}`);
    return node;
  };
  return el("li", { className: "service" },
    el("div", {},
      el("strong", { textContent: name }),
      el("span", { className: `state ${stateClass}`, textContent: working ? BUSY_LABELS[working] : STATE_LABELS[state] || state })),
    el("div", { className: "detail" },
      el("div", { textContent: address(service) }),
      el("div", { className: "mono", textContent: service.image }),
      el("div", { className: "usage", textContent: usageText(service) }),
      service.pinned ? el("div", { textContent: `działa poprzednia wersja (${service.previousImage})` }) : "",
      service.network ? el("div", { textContent: `sieć ${service.network}` }) : "",
      service.links.length ? el("div", { textContent: `powiązana z: ${service.links.join(", ")}` }) : ""),
    renderActions(service, button, running));
}

/* ---- Zużycie ---- */

const formatMemory = (bytes) => (bytes < 1024 ** 3 ? `${Math.round(bytes / 1024 ** 2)} MB` : `${(bytes / 1024 ** 3).toFixed(1).replace(".", ",")} GB`);

function usageText({ name, memory, cpus, state }) {
  const current = state === "running" && usage.services[name];
  const limits = [memory ? `pamięć ${formatMemory(memory * 1024 ** 2)}` : "", cpus ? `procesor ${cpus.replace(".", ",")}` : ""].filter(Boolean);
  if (!current) return limits.length ? `limit: ${limits.join(", ")}` : "";
  return `pamięć ${formatMemory(current.memory)}${memory ? ` z ${formatMemory(memory * 1024 ** 2)}` : ""}, procesor ${current.cpu.replace(".", ",")}${cpus ? ` (limit ${cpus.replace(".", ",")} rdzenia)` : ""}`;
}

// Podmienia tylko tekst, bez przebudowy listy, więc fokus i czytnik ekranu zostają na miejscu.
async function loadUsage() {
  clearTimeout(usageTimer);
  if ($("app").hidden || document.querySelector('[data-view="uslugi"]').hidden) return;
  if (!document.hidden) {
    usage = await api("usage").catch(() => ({ services: {} }));
    const nodes = document.querySelectorAll("#services .usage");
    services.forEach((service, index) => { if (nodes[index]) nodes[index].textContent = usageText(service); });
    document.querySelectorAll("#stacks .usage").forEach((node, index) => { node.textContent = stackUsage(stacks.adopted[index]); });
    const { memory, disk } = usage.host || {};
    $("host-usage").textContent = disk ? `Serwer: ${memory ? `pamięć ${formatMemory(memory.used)} z ${formatMemory(memory.total)}, ` : ""}dysk ${formatMemory(disk.used)} z ${formatMemory(disk.total)}` : "";
  }
  clearTimeout(usageTimer);
  usageTimer = setTimeout(loadUsage, 10000);
}

/* ---- Zestawy z serwera ---- */

function stackUsage(stack) {
  const items = (stack?.containers || []).map(({ name }) => usage.containers?.[name]).filter(Boolean);
  if (!items.length) return "";
  const sum = (key) => items.reduce((total, item) => total + item[key], 0);
  return `pamięć ${formatMemory(sum("memory"))}, procesor ${sum("cpu").toFixed(2).replace(".", ",")}%`;
}

function renderStacks() {
  const { adopted, found } = stacks;
  $("stacks-section").hidden = adopted.length === 0;
  $("found-section").hidden = found.length === 0;
  $("stacks").replaceChildren(...adopted.map(renderStack));
  $("found").replaceChildren(...found.map((item) => {
    const add = el("button", { type: "button", textContent: "Dodaj", onclick: () => openAdopt(item) });
    add.dataset.focusKey = `found:${item.name}`;
    add.setAttribute("aria-label", `Dodaj do panelu: ${item.name}`);
    return el("li", { className: "network" }, el("strong", { textContent: item.name }),
      el("div", { className: "detail" }, el("div", { textContent: item.containers.join(", ") }),
        el("div", { textContent: `działa ${item.running} z ${item.containers.length}` })), add);
  }));
}

function renderStack(stack) {
  const { name, url, containers, running, total } = stack;
  const key = `stack:${name}`;
  const working = busy.get(key);
  const stateClass = running === 0 ? "" : running < total ? "failing" : "running";
  const button = (action, label, handler, disabled) => {
    const node = el("button", { type: "button", textContent: label, onclick: () => { if (!isLocked(node)) handler(); } });
    lock(node, Boolean(working) || Boolean(disabled));
    node.dataset.focusKey = `${key}:${action}`;
    node.setAttribute("aria-label", `${label}: zestaw ${name}`);
    return node;
  };
  const link = el("a", { className: "button", href: url, target: "_blank", rel: "noopener noreferrer", textContent: "Otwórz WWW" });
  link.setAttribute("aria-label", `Otwórz WWW: ${name} (nowa karta)`);
  return el("li", { className: "service" },
    el("div", {}, el("strong", { textContent: name }),
      el("span", { className: `state ${stateClass}`, textContent: working ? BUSY_LABELS[working] : running === 0 ? "Zatrzymany" : `Działa ${running} z ${total}` })),
    el("div", { className: "detail" },
      ...containers.map((item) => el("div", { className: "mono", textContent: `${item.name}${item.finished ? " (zakończone)" : item.state === "running" ? "" : ` (${STATE_LABELS[item.state] || item.state})`}` })),
      el("div", { className: "usage", textContent: stackUsage(stack) })),
    el("div", { className: "actions" },
      url ? link : "",
      running ? button("stop", "Stop", () => { if (confirm(`Zatrzymać cały zestaw ${name}?`)) actStack(name, "stop"); }) : button("start", "Start", () => actStack(name, "start")),
      button("restart", "Restart", () => actStack(name, "restart"), !running),
      button("logs", "Logi", () => openLogs(name, "stacks")),
      button("unadopt", "Ukryj", () => { if (confirm(`Ukryć zestaw ${name} w panelu? Będzie działał dalej.`)) actStack(name, "unadopt"); })));
}

async function actStack(name, action) {
  const key = `stack:${name}`;
  if (busy.has(key)) return;
  if (action !== "unadopt") busy.set(key, action);
  notify(BUSY_LABELS[action] ? `${name}: ${BUSY_LABELS[action]}` : "");
  render();
  try {
    const { healthy, output } = await api(`stacks/${name}/${action}`, "POST");
    notify(healthy ? lastInfo(output) : `Zestaw ${name} nie działa w pełni.\n${output}`, !healthy);
  } catch (error) {
    notify(error.message, true);
  } finally {
    busy.delete(key);
    refresh();
  }
}

let adoptTarget = "";

function openAdopt({ name, containers }) {
  adoptTarget = name;
  $("adopt-form").reset();
  $("adopt-title").textContent = `Dodaj do panelu: ${name}`;
  $("adopt-containers").textContent = `Kontenery: ${containers.join(", ")}`;
  $("adopt-error").textContent = "";
  $("adopt-dialog").showModal();
}

async function saveAdopt(event) {
  event.preventDefault();
  if (isLocked($("adopt-save"))) return;
  $("adopt-error").textContent = "";
  lock($("adopt-save"), true);
  try {
    notify(lastInfo((await api(`stacks/${adoptTarget}/adopt`, "POST", { url: $("adopt-url").value.trim() })).output));
    await refresh();
    $("adopt-dialog").close();
  } catch (error) {
    $("adopt-error").textContent = error.message;
  } finally {
    lock($("adopt-save"), false);
  }
}

// Rzadsze czynności są pod „Więcej”, żeby wiersz pozostał czytelny.
function renderActions(service, button, running) {
  const { name, state } = service;
  const open = openRows.has(name);
  const more = button("more", open ? "Mniej" : "Więcej", () => {
    if (open) openRows.delete(name);
    else openRows.add(name);
    render();
  });
  more.setAttribute("aria-expanded", String(open));
  lock(more, false);
  const link = el("a", { className: "button", href: service.url, target: "_blank", rel: "noopener noreferrer", textContent: "Otwórz WWW" });
  link.dataset.focusKey = `${name}:www`;
  link.setAttribute("aria-label", `Otwórz WWW: ${name} (nowa karta)`);
  return el("div", { className: "actions" },
    service.url ? link : "",
    running || state === "restarting" ? button("stop", "Stop", () => act(name, "stop")) : button("start", "Start", () => act(name, "start")),
    button("restart", "Restart", () => act(name, "restart"), !running),
    button("env", "Zmienne", () => openEnv(name)),
    more,
    ...(open ? [
      button("update", "Aktualizuj", () => openUpdate(service), state === "missing"),
      button("volumes", "Wolumeny", () => openVolumes(name)),
      button("compose", "Compose", () => openCompose(name)),
      button("network", "Sieć", () => openNetwork(service)),
      button("ports", "Porty", () => openPorts(service)),
      button("limits", "Limity", () => openLimits(service)),
      button("logs", "Logi", () => openLogs(name), state === "missing"),
      button("remove", "Usuń", () => openRemove(name)),
    ] : []));
}

async function track(name, action, request) {
  busy.set(name, action);
  notify(`${name}: ${BUSY_LABELS[action]}`);
  render();
  try {
    const result = await request();
    if (result.partial) notify(`Usługa ${name} działa, ale nie wszystko się udało.\n${result.output}`, true);
    else if (result.healthy) notify(DONE_LABELS[action] ? `Usługa ${name} ${DONE_LABELS[action]}.` : lastInfo(result.output));
    else notify(`Usługa ${name} nie działa stabilnie.\n${result.output}`, true);
  } catch (error) {
    notify("");
    throw error;
  } finally {
    busy.delete(name);
    refresh();
  }
}

// Ostatni komunikat skryptu, np. „Usługa ma już najnowszą wersję”.
const lastInfo = (output) => output.split("\n").filter((line) => line.startsWith("[INFO] ")).pop()?.slice(7) || "Gotowe.";

function act(name, action) {
  track(name, action, () => api(`services/${name}/${action}`, "POST")).catch((error) => notify(error.message, true));
}

/* ---- Zmienne środowiskowe ---- */

// Zwraca wartość albo null, gdy zapis (interpolacja, znaki specjalne, wiele linii) edytuje się tylko jako tekst.
function decodeValue(raw) {
  const value = raw.trim();
  if (value.startsWith("'")) {
    const match = /^'((?:[^'\\]|\\[^])*)'\s*(?:#.*)?$/.exec(value);
    return match ? match[1].replace(/\\'/g, "'") : null;
  }
  if (value.startsWith('"')) {
    const match = /^"([^"\\$]*)"\s*(?:#.*)?$/.exec(value);
    return match ? match[1] : null;
  }
  if (/[$\\]/.test(value)) return null;
  return value.replace(/\s+#.*$/, "");
}

function encodeValue(value) {
  if (/^[A-Za-z0-9_./:@%+,=-]*$/.test(value)) return value;
  if (/\\$|\\'/.test(value)) throw new Error("Ukośnika \\ na końcu wartości lub przed apostrofem nie da się zapisać w .env.");
  return `'${value.replace(/'/g, "\\'")}'`;
}

function parseEnv(text) {
  const lines = text === "" ? [] : text.replace(/\n$/, "").split("\n");
  const rows = [];
  for (const line of lines) {
    if (/^\s*(#.*)?$/.test(line)) { rows.push({ line }); continue; }
    const match = /^([A-Za-z_][A-Za-z0-9_]*)=(.*)$/.exec(line);
    const value = match && decodeValue(match[2]);
    if (!match || value === null) return null;
    rows.push({ line, key: match[1], value, original: { key: match[1], value } });
  }
  return rows;
}

function serializeEnv(rows) {
  const seen = new Set();
  const lines = [];
  for (const row of rows) {
    if (row.key === undefined) { lines.push(row.line); continue; }
    const key = row.key.trim();
    if (!key && !row.value) continue;
    if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(key)) throw new Error(`Nieprawidłowa nazwa zmiennej: „${key}”. Użyj liter, cyfr i _.`);
    if (seen.has(key)) throw new Error(`Zmienna ${key} występuje dwa razy.`);
    seen.add(key);
    const unchanged = row.original && row.original.key === key && row.original.value === row.value;
    lines.push(unchanged ? row.line : `${key}=${encodeValue(row.value)}`);
  }
  return lines.length ? `${lines.join("\n")}\n` : "";
}

function renderRow(row) {
  const key = el("input", { value: row.key, placeholder: "NAZWA", spellcheck: false, autocomplete: "off", oninput: () => { row.key = key.value; label(); } });
  const value = el("input", {
    value: row.value, placeholder: "wartość", spellcheck: false, autocomplete: "off",
    type: SECRET_KEY.test(row.key) ? "password" : "text", oninput: () => { row.value = value.value; },
  });
  key.setAttribute("aria-label", "Nazwa zmiennej");
  const reveal = el("button", { type: "button", textContent: value.type === "password" ? "Pokaż" : "Ukryj" });
  reveal.onclick = () => {
    const hide = value.type === "text";
    value.type = hide ? "password" : "text";
    reveal.textContent = hide ? "Pokaż" : "Ukryj";
    label();
  };
  const remove = el("button", { type: "button", textContent: "Usuń" });
  const label = () => {
    const name = row.key || "nowej zmiennej";
    value.setAttribute("aria-label", `Wartość ${name}`);
    reveal.setAttribute("aria-label", `${reveal.textContent} wartość ${name}`);
    remove.setAttribute("aria-label", `Usuń ${name}`);
  };
  label();
  const node = el("div", { className: "env-row" }, key, value, reveal, remove);
  remove.onclick = () => {
    env.rows = env.rows.filter((item) => item !== row);
    node.remove();
    $("env-add").focus();
  };
  return node;
}

function showEnvView(raw) {
  env.raw = raw;
  $("env-table").hidden = raw;
  $("env-raw").hidden = !raw;
  $("env-view").textContent = raw ? "Edytuj w tabeli" : "Edytuj jako tekst";
  if (raw) $("env-text").value = env.text;
  else $("env-rows").replaceChildren(...env.rows.filter((row) => row.key !== undefined).map(renderRow));
}

function toggleEnvView() {
  $("env-error").textContent = "";
  try {
    if (env.raw) {
      const rows = parseEnv($("env-text").value);
      if (!rows) throw new Error("Ten plik zawiera składnię, której tabela nie obsługuje (np. $, wiele linii). Edytuj go jako tekst.");
      env.text = $("env-text").value;
      env.rows = rows;
      showEnvView(false);
    } else {
      env.text = serializeEnv(env.rows);
      showEnvView(true);
    }
  } catch (error) {
    $("env-error").textContent = error.message;
  }
}

async function openEnv(name) {
  try {
    const data = await api(`services/${name}/env`);
    env = { name, version: data.version, text: data.text, rows: parseEnv(data.text) };
    $("env-title").textContent = `Zmienne: ${name}`;
    $("env-error").textContent = "";
    lock($("env-save"), false);
    showEnvView(env.rows === null);
    $("env-dialog").showModal();
  } catch (error) {
    notify(error.message, true);
  }
}

async function saveEnv(event) {
  event.preventDefault();
  if (isLocked($("env-save"))) return;
  const { name, version } = env;
  $("env-error").textContent = "";
  lock($("env-save"), true);
  try {
    const text = env.raw ? $("env-text").value : serializeEnv(env.rows);
    await track(name, "env", () => api(`services/${name}/env`, "PUT", { text, version }));
    $("env-dialog").close();
  } catch (error) {
    $("env-error").textContent = error.message;
  } finally {
    lock($("env-save"), false);
  }
}

/* ---- Sieci ---- */

function renderNetwork(network) {
  const { name, group, subnet, shared } = network;
  const used = network.services.length ? `usługi: ${network.services.join(", ")}` : "bez usług";
  const remove = el("button", { type: "button", textContent: "Usuń", onclick: () => { if (!isLocked(remove)) removeNetwork(group); } });
  lock(remove, network.services.length > 0);
  remove.dataset.focusKey = `net:${name}`;
  remove.setAttribute("aria-label", `Usuń sieć ${name}`);
  return el("li", { className: "network" },
    el("strong", { textContent: name }),
    el("div", { className: "detail" },
      el("div", { className: "mono", textContent: subnet || "bez podsieci" }),
      el("div", { textContent: shared ? "wspólna sieć HAProxy" : used })),
    group ? remove : "");
}

function renderLinks() {
  const pairs = services.flatMap(({ name, links }) => links.filter((other) => name < other).map((other) => [name, other]));
  $("links-empty").hidden = pairs.length > 0;
  $("links").replaceChildren(...pairs.map(([first, second]) => {
    const remove = el("button", { type: "button", textContent: "Usuń", onclick: () => removeLink(first, second) });
    remove.dataset.focusKey = `link:${first}:${second}`;
    remove.setAttribute("aria-label", `Usuń powiązanie ${first} i ${second}`);
    return el("li", { className: "network" }, el("strong", { textContent: first }), el("strong", { textContent: second }), remove);
  }));
}

async function removeLink(first, second) {
  if (!confirm(`Usunąć powiązanie usług ${first} i ${second}?`)) return;
  try {
    await api("links/remove", "POST", { first, second });
    notify(`Powiązanie ${first} i ${second} usunięte.`);
  } catch (error) {
    notify(error.message, true);
  }
  await refresh();
  $("links-title").focus();
}

function openLink() {
  for (const id of ["link-first", "link-second"]) $(id).replaceChildren(...services.map(({ name }) => new Option(name)));
  if (services.length > 1) $("link-second").selectedIndex = 1;
  $("link-error").textContent = "";
  $("link-dialog").showModal();
}

async function saveLink(event) {
  event.preventDefault();
  if (isLocked($("link-save"))) return;
  const [first, second] = [$("link-first").value, $("link-second").value];
  $("link-error").textContent = "";
  lock($("link-save"), true);
  try {
    await api("links", "POST", { first, second });
    notify(`Usługi ${first} i ${second} są powiązane.`);
    $("link-dialog").close();
    refresh();
  } catch (error) {
    $("link-error").textContent = error.message;
  } finally {
    lock($("link-save"), false);
  }
}

async function removeNetwork(group) {
  if (!confirm(`Usunąć sieć grupy ${group}?`)) return;
  try {
    await api(`networks/${group}/remove`, "POST");
    notify(`Sieć grupy ${group} usunięta.`);
  } catch (error) {
    notify(error.message, true);
  }
  refresh();
}

// service === null: nowa sieć bez przypisywania usługi
function openNetwork(service) {
  networkTarget = service;
  $("network-title").textContent = service ? `Sieć: ${service.name}` : "Nowa sieć";
  $("network-save").textContent = service ? "Zmień sieć" : "Utwórz sieć";
  $("network-choice").hidden = !service;
  $("network-group").value = $("network-subnet").value = $("network-error").textContent = "";
  lock($("network-save"), false);
  if (service) {
    const options = networks.filter((network) => !network.shared).map((network) => new Option(
      `${network.name} (${network.subnet || "bez podsieci"})`, network.group ? `group:${network.group}` : `network:${network.name}`));
    $("network-select").replaceChildren(...options, new Option("Nowa grupa…", "new"));
    $("network-select").value = service.group ? `group:${service.group}` : `network:${service.network}`;
    if ($("network-select").selectedIndex < 0) $("network-select").value = "new";
  }
  toggleNewNetwork();
  $("network-dialog").showModal();
}

function toggleNewNetwork() {
  const creating = !networkTarget || $("network-select").value === "new";
  $("network-new").hidden = !creating;
  $("network-group").required = creating;
}

async function saveNetwork(event) {
  event.preventDefault();
  if (isLocked($("network-save"))) return;
  const service = networkTarget;
  const choice = service ? $("network-select").value : "new";
  const separator = choice.indexOf(":");
  const body = choice === "new"
    ? { group: $("network-group").value.trim(), subnet: $("network-subnet").value.trim() }
    : { [choice.slice(0, separator)]: choice.slice(separator + 1) };
  $("network-error").textContent = "";
  lock($("network-save"), true);
  try {
    if (service) {
      await track(service.name, "network", () => api(`services/${service.name}/network`, "POST", body));
    } else {
      await api("networks", "POST", body);
      notify(`Sieć grp_${body.group} utworzona.`);
      refresh();
    }
    $("network-dialog").close();
  } catch (error) {
    $("network-error").textContent = error.message;
  } finally {
    lock($("network-save"), false);
  }
}

/* ---- Wolumeny i compose ---- */

let volumesTarget = { name: "", volumes: [] };

async function loadVolumes(name) {
  const { volumes, compose } = await api(`services/${name}/volumes`);
  volumesTarget = { name, volumes };
  return compose;
}

const saveVolumes = (volumes) => track(volumesTarget.name, "volumes", () => api(
  `services/${volumesTarget.name}/volumes`, "POST", { volumes, previous: volumesTarget.volumes }));

function renderVolumes() {
  $("volumes-empty").hidden = volumesTarget.volumes.length > 0;
  $("volumes-list").replaceChildren(...volumesTarget.volumes.map((volume) => {
    const name = volume.split(":")[0];
    const detach = el("button", { type: "button", textContent: "Odepnij", onclick: () => detachVolume(volume) });
    detach.setAttribute("aria-label", `Odepnij ${name}`);
    return el("li", { className: "volume" }, el("span", { className: "mono", textContent: volume }), detach);
  }));
}

async function openVolumes(name) {
  try {
    await loadVolumes(name);
    $("volumes-form").reset();
    $("volumes-title").textContent = `Wolumeny: ${name}`;
    $("volume-directory").textContent = `/opt/${name}/`;
    $("volumes-error").textContent = "";
    renderVolumes();
    $("volumes-dialog").showModal();
  } catch (error) {
    notify(error.message, true);
  }
}

async function changeVolumes(volumes) {
  if (isLocked($("volumes-save"))) return false;
  $("volumes-error").textContent = "";
  lock($("volumes-save"), true);
  try {
    await saveVolumes(volumes);
    await loadVolumes(volumesTarget.name);
    renderVolumes();
    return true;
  } catch (error) {
    $("volumes-error").textContent = error.message;
    return false;
  } finally {
    lock($("volumes-save"), false);
  }
}

async function detachVolume(volume) {
  if (!confirm(`Odpiąć ${volume}? Kontener zostanie odtworzony, a dane zostaną na dysku.`)) return;
  await changeVolumes(volumesTarget.volumes.filter((item) => item !== volume));
  $("volumes-title").focus();
}

async function addVolume(event) {
  event.preventDefault();
  const suffix = $("volume-readonly").checked ? ":ro" : "";
  const volume = `${$("volume-name").value.trim()}:${$("volume-path").value.trim()}${suffix}`;
  if (await changeVolumes([...volumesTarget.volumes, volume])) $("volumes-form").reset();
}

async function openCompose(name) {
  try {
    $("compose-preview").textContent = await loadVolumes(name);
    $("compose-title").textContent = `Modyfikuj docker-compose: ${name}`;
    $("compose-volumes").value = volumesTarget.volumes.join("\n");
    $("compose-error").textContent = "";
    $("compose-dialog").showModal();
  } catch (error) {
    notify(error.message, true);
  }
}

async function saveCompose(event) {
  event.preventDefault();
  if (isLocked($("compose-save"))) return;
  $("compose-error").textContent = "";
  lock($("compose-save"), true);
  try {
    await saveVolumes(nonEmptyLines($("compose-volumes").value));
    $("compose-dialog").close();
  } catch (error) {
    $("compose-error").textContent = error.message;
  } finally {
    lock($("compose-save"), false);
  }
}

/* ---- Porty ---- */

const PORT_KINDS = { proxy: "wspólny", service: "usługa", local: "lokalny", system: "system" };

async function loadPorts() {
  try {
    const { ports } = await api("ports");
    $("ports").replaceChildren(...ports.map(({ port, kind, owner, target }) => el("li", { className: "network" },
      el("strong", { textContent: port }),
      el("div", { className: "detail", textContent: kind === "service" || kind === "local" ? `${owner} → ${target}` : `${owner} (${target})` }),
      el("span", { className: "detail", textContent: PORT_KINDS[kind] || kind }))));
  } catch (error) {
    notify(error.message, true);
  }
}

function openPorts(service) {
  portTarget = service;
  const web = service.mode === "subdomain";
  $("port-internal-only-field").hidden = web;
  $("port-internal-only").checked = service.mode === "internal";
  $("port-title").textContent = `Porty: ${service.name}`;
  updatePortFields();
  $("port-external").value = service.externalPort;
  $("port-internal").value = service.port;
  $("port-error").textContent = "";
  lock($("port-save"), false);
  $("port-dialog").showModal();
}

function updatePortFields() {
  const internal = portTarget.mode !== "subdomain" && $("port-internal-only").checked;
  const external = portTarget.mode !== "subdomain" && !internal;
  $("port-external-field").hidden = !external;
  $("port-external").required = external;
  $("port-internal").closest(".field").hidden = internal;
  $("port-internal").required = !internal;
}

async function savePorts(event) {
  event.preventDefault();
  if (isLocked($("port-save"))) return;
  const { name, mode } = portTarget;
  const body = {};
  if (mode !== "subdomain" && $("port-internal-only").checked) body.mode = "internal";
  else body.port = Number($("port-internal").value);
  if (mode !== "subdomain" && !body.mode) Object.assign(body, { mode: "port", externalPort: Number($("port-external").value) });
  $("port-error").textContent = "";
  lock($("port-save"), true);
  try {
    await track(name, "ports", () => api(`services/${name}/ports`, "POST", body));
    $("port-dialog").close();
  } catch (error) {
    $("port-error").textContent = error.message;
  } finally {
    lock($("port-save"), false);
  }
}

/* ---- Tworzenie i usuwanie ---- */

const checked = (name) => document.querySelector(`input[name="${name}"]:checked`).value;
const nonEmptyLines = (text) => text.split("\n").map((line) => line.trim()).filter(Boolean);

function updateCreateMode() {
  const mode = checked("create-mode");
  const web = mode === "subdomain";
  $("create-domain-field").hidden = $("create-web-options").hidden = !web;
  $("create-cf-account-field").hidden = !createAccounts || !($("create-tls").checked || $("create-cloudflare").checked);
  $("create-external-field").hidden = mode !== "port";
  $("create-port-field").hidden = mode === "internal";
  $("create-port").required = mode !== "internal";
  $("create-domain").required = web;
  $("create-external").required = mode === "port";
}

let createAccounts = false;

async function loadCreateAccounts() {
  const { accounts = [] } = await api("cloudflare").catch(() => ({}));
  createAccounts = accounts.length > 0;
  $("create-cf-account").replaceChildren(...cfAccountOptions(accounts));
  updateCreateMode();
}

function openCreate() {
  // Po błędzie formularz zostaje wypełniony; czyści go dopiero udane utworzenie.
  $("create-groups").replaceChildren(...networks.filter((network) => network.group).map((network) => new Option(network.group)));
  $("create-error").textContent = "";
  loadRegistry();
  loadCreateAccounts();
  updateCreateMode();
  $("create-dialog").showModal();
}

async function createService(event) {
  event.preventDefault();
  if (isLocked($("create-save"))) return;
  const name = $("create-name").value.trim();
  const body = {
    name,
    image: $("create-image").value,
    mode: checked("create-mode"),
    domain: $("create-domain").value,
    externalPort: $("create-external").value,
    port: $("create-port").value,
    tls: $("create-tls").checked,
    cloudflare: $("create-cloudflare").checked,
    cfAccount: $("create-cf-account-field").hidden ? "" : $("create-cf-account").value,
    group: $("create-group").value,
    autoVolumes: $("create-auto-volumes").checked,
    volumes: nonEmptyLines($("create-volumes").value),
    env: $("create-env").value,
  };
  $("create-error").textContent = "";
  lock($("create-save"), true);
  $("create-save").textContent = "Pobieram obraz i uruchamiam…";
  try {
    await track(name, "create", () => api("services", "POST", body));
    $("create-form").reset();
    $("create-dialog").close();
  } catch (error) {
    if ($("create-dialog").open) $("create-error").textContent = error.message;
    else notify(`Nie udało się utworzyć usługi ${name}.\n${error.message}`, true);
  } finally {
    lock($("create-save"), false);
    $("create-save").textContent = "Utwórz usługę";
  }
}

function openRemove(name) {
  removeTarget = name;
  $("remove-form").reset();
  $("remove-title").textContent = `Usuń usługę: ${name}`;
  $("remove-label").textContent = `Wpisz „${name}”, aby potwierdzić`;
  $("remove-error").textContent = "";
  lock($("remove-save"), false);
  $("remove-dialog").showModal();
}

async function removeService(event) {
  event.preventDefault();
  if (isLocked($("remove-save"))) return;
  const name = removeTarget;
  const deleteData = checked("remove-data") === "delete";
  if ($("remove-confirm").value.trim() !== name) {
    $("remove-error").textContent = "Wpisana nazwa się nie zgadza.";
    return;
  }
  $("remove-error").textContent = "";
  lock($("remove-save"), true);
  try {
    await track(name, "remove", () => api(`services/${name}/remove`, "POST", { confirm: name, deleteData }));
    if (!deleteData) notify(`Usługa ${name} usunięta. Dane zostały na serwerze; wrócą, gdy utworzysz usługę o tej samej nazwie i wolumenach.`);
    $("remove-dialog").close();
  } catch (error) {
    $("remove-error").textContent = error.message;
  } finally {
    lock($("remove-save"), false);
  }
}

/* ---- Aktualizacje ---- */

let updateTarget = "";

function openUpdate({ name, image, previousImage, pinned }) {
  updateTarget = name;
  $("update-form").reset();
  $("update-title").textContent = `Aktualizacja: ${name}`;
  $("update-image").value = image;
  $("update-previous").hidden = !previousImage || pinned;
  $("update-previous-image").textContent = previousImage;
  $("update-error").textContent = "";
  $("update-dialog").showModal();
}

async function runUpdate(action, body) {
  if (isLocked($("update-save"))) return;
  $("update-error").textContent = "";
  lock($("update-save"), true);
  lock($("update-rollback"), true);
  try {
    await track(updateTarget, action, () => api(`services/${updateTarget}/${action}`, "POST", body));
    $("update-dialog").close();
  } catch (error) {
    $("update-error").textContent = error.message;
  } finally {
    lock($("update-save"), false);
    lock($("update-rollback"), false);
  }
}

/* ---- Limity ---- */

let limitsTarget = "";

function openLimits(service) {
  limitsTarget = service.name;
  const current = usage.services[service.name];
  $("limits-title").textContent = `Limity: ${service.name}`;
  $("limits-memory").value = service.memory ?? "";
  $("limits-cpus").value = service.cpus;
  $("limits-current").textContent = current ? `Teraz usługa zajmuje ${formatMemory(current.memory)}.` : "";
  $("limits-error").textContent = "";
  $("limits-dialog").showModal();
}

async function saveLimits(event) {
  event.preventDefault();
  if (isLocked($("limits-save"))) return;
  const number = (id) => ($(id).value === "" ? null : Number($(id).value));
  $("limits-error").textContent = "";
  lock($("limits-save"), true);
  try {
    await track(limitsTarget, "limits", () => api(`services/${limitsTarget}/limits`, "POST", { memory: number("limits-memory"), cpus: number("limits-cpus") }));
    $("limits-dialog").close();
  } catch (error) {
    $("limits-error").textContent = error.message;
  } finally {
    lock($("limits-save"), false);
  }
}

/* ---- Alerty ---- */

const WEBHOOK_NAMES = { ntfy: "ntfy", slack: "Slack", discord: "Discord", json: "JSON" };

async function loadAlerts() {
  let state;
  try {
    state = await api("notifications");
  } catch (error) {
    notify(error.message, true);
    return;
  }
  const { webhook, email, problems } = state;
  const enabled = Boolean(webhook || email);
  $("alerts-status").textContent = !enabled
    ? "Alerty są wyłączone. Ustaw komunikator lub e-mail, a serwer będzie co 2 minuty sprawdzał usługi, certyfikaty i miejsce na dysku."
    : problems.length ? "Obecne problemy:" : "Usługi są sprawdzane co 2 minuty. Teraz nie ma problemów.";
  $("alerts-problems").replaceChildren(...problems.map((text) => el("li", { textContent: text })));
  lock($("alerts-test"), !enabled);
  $("webhook-status").textContent = webhook ? `Włączony: ${WEBHOOK_NAMES[webhook.type]} (${webhook.host}).` : "Wyłączony.";
  $("webhook-remove").hidden = !webhook;
  if (webhook) $("webhook-type").value = webhook.type;
  $("email-status").textContent = email ? `Włączony, odbiorcy: ${email.to}.` : "Wyłączony.";
  $("email-remove").hidden = !email;
  if (email) for (const key of ["host", "port", "security", "user", "from", "to"]) $(`email-${key}`).value = email[key];
}

async function saveAlerts(changes, error, button) {
  if (isLocked(button)) return;
  error.textContent = "";
  lock(button, true);
  try {
    notify(lastInfo((await api("notifications", "POST", changes)).output));
    $("webhook-url").value = $("email-password").value = "";
  } catch (problem) {
    error.textContent = problem.message;
  }
  lock(button, false);
  loadAlerts();
}

$("webhook-form").onsubmit = (event) => {
  event.preventDefault();
  saveAlerts({ webhook: { type: $("webhook-type").value, url: $("webhook-url").value } }, $("webhook-error"), $("webhook-save"));
};
$("webhook-remove").onclick = () => saveAlerts({ webhook: null }, $("webhook-error"), $("webhook-save"));
$("email-form").onsubmit = (event) => {
  event.preventDefault();
  const email = Object.fromEntries(["host", "port", "security", "user", "password", "from", "to"].map((key) => [key, $(`email-${key}`).value]));
  saveAlerts({ email }, $("email-error"), $("email-save"));
};
$("email-remove").onclick = () => saveAlerts({ email: null }, $("email-error"), $("email-save"));
$("alerts-test").onclick = async () => {
  if (isLocked($("alerts-test"))) return;
  lock($("alerts-test"), true);
  notify("Wysyłam wiadomość próbną…");
  try {
    notify(lastInfo((await api("notifications/test", "POST")).output));
  } catch (error) {
    notify(error.message, true);
  }
  lock($("alerts-test"), false);
};

/* ---- Potwierdzenie nazwą ---- */

function confirmByName({ title, text, name, button, action }) {
  confirmAction = { name, action };
  $("confirm-form").reset();
  $("confirm-title").textContent = title;
  $("confirm-text").textContent = text;
  $("confirm-label").textContent = `Wpisz „${name}”, aby potwierdzić`;
  $("confirm-save").textContent = button;
  $("confirm-error").textContent = "";
  $("confirm-dialog").showModal();
}

async function runConfirmed(event) {
  event.preventDefault();
  if (isLocked($("confirm-save"))) return;
  if ($("confirm-input").value.trim() !== confirmAction.name) {
    $("confirm-error").textContent = "Wpisana nazwa się nie zgadza.";
    return;
  }
  $("confirm-error").textContent = "";
  lock($("confirm-save"), true);
  try {
    await confirmAction.action();
    $("confirm-dialog").close();
  } catch (error) {
    $("confirm-error").textContent = error.message;
  } finally {
    lock($("confirm-save"), false);
  }
}

/* ---- Kopie ---- */

const formatSize = (bytes) => (bytes < 1e6 ? `${Math.max(1, Math.round(bytes / 1e3))} kB`
  : bytes < 1e9 ? `${(bytes / 1e6).toFixed(1)} MB` : `${(bytes / 1e9).toFixed(1)} GB`).replace(".", ",");
const formatBackup = (id) => id.replace(/^(\d{4})(\d\d)(\d\d)-(\d\d)(\d\d)\d\d$/, "$3.$2.$1, $4:$5");

async function loadBackups() {
  try {
    const { services: groups, remote } = await api("backups");
    $("backups-hint").textContent = `Kopia obejmuje wolumeny i zmienne. Usługa zatrzymuje się na czas jej robienia. ${
      remote ? "Kopie trafiają też na drugi serwer." : "Kopie są tylko na tym serwerze, więc nie chronią przed awarią jego dysku."}`;
    $("backups-empty").hidden = groups.length > 0;
    $("backups").replaceChildren(...groups.map(renderBackupGroup));
  } catch (error) {
    notify(error.message, true);
  }
}

function renderBackupGroup({ name, exists, items }) {
  const make = el("button", { type: "button", textContent: "Zrób kopię", onclick: () => makeBackup(name) });
  make.dataset.focusKey = `backup:${name}`;
  make.setAttribute("aria-label", `Zrób kopię: ${name}`);
  return el("li", { className: "backup" },
    el("div", { className: "backup-head" },
      el("strong", { textContent: exists ? name : `${name} (usługa usunięta)` }), exists ? make : ""),
    items.length ? el("ul", {}, ...items.map(({ id, size }) => {
      const restore = el("button", { type: "button", textContent: "Przywróć", onclick: () => askRestore(name, id, exists) });
      restore.dataset.focusKey = `restore:${name}:${id}`;
      restore.setAttribute("aria-label", `Przywróć ${name} z ${formatBackup(id)}`);
      return el("li", { className: "volume" }, el("span", { textContent: `${formatBackup(id)} · ${formatSize(size)}` }), restore);
    })) : el("p", { className: "hint", textContent: "Brak kopii." }));
}

async function makeBackup(name) {
  try {
    await track(name, "backup", () => api(`services/${name}/backup`, "POST"));
  } catch (error) {
    notify(error.message, true);
  }
  await loadBackups();
  document.querySelector(`[data-focus-key="backup:${name}"]`)?.focus();
}

async function backupAll() {
  if (isLocked($("backup-all"))) return;
  lock($("backup-all"), true);
  notify("Robię kopie wszystkich usług. Każda na chwilę się zatrzyma…");
  try {
    const { partial, output } = await api("backups/all", "POST");
    notify(partial ? `Kopie są na serwerze, ale nie wszystkie udało się wysłać dalej.\n${output}` : "Kopie wszystkich usług gotowe.", partial);
  } catch (error) {
    notify(error.message, true);
  }
  lock($("backup-all"), false);
  loadBackups();
}

function askRestore(name, id, exists) {
  confirmByName({
    title: `Przywróć: ${name}`,
    text: exists
      ? `Dane i zmienne wrócą do stanu z ${formatBackup(id)}. Obecny stan zapiszemy najpierw jako nową kopię. Domena, porty i sieci się nie zmienią.`
      : `Usługa powstanie od nowa z danymi i ustawieniami z ${formatBackup(id)}.`,
    name,
    button: "Przywróć",
    action: async () => {
      await track(name, "restore", () => api("backups/restore", "POST", { service: name, id, confirm: name }));
      loadBackups();
    },
  });
}

/* ---- Cloudflare ---- */

let cloudflare = {};

async function loadCloudflare() {
  try {
    cloudflare = await api("cloudflare");
  } catch (error) {
    notify(error.message, true);
    return;
  }
  const { accounts, tunnelSupported, tunnelToken, tunnelEnabled, tunnelRunning } = cloudflare;
  $("cf-api-status").textContent = accounts.length ? "" : "Brak kont. Rekordy DNS ustawiasz ręcznie w Cloudflare.";
  $("cf-api-accounts").replaceChildren(...accounts.map(({ name }) => new Option(name)));
  $("cf-accounts").hidden = accounts.length === 0;
  $("cf-accounts").replaceChildren(...accounts.map(({ name, domains, globalKey }) => {
    const remove = el("button", { type: "button", textContent: "Usuń", onclick: () => removeCfAccount(name, remove) });
    remove.setAttribute("aria-label", `Usuń konto ${name}`);
    return el("li", { className: "volume" }, el("div", {}, el("strong", { textContent: name }), globalKey ? " (klucz globalny)" : "",
      el("div", { className: "detail", textContent: domains.join(", ") })), remove);
  }));
  $("cf-tunnel-body").hidden = !tunnelSupported;
  $("cf-tunnel-status").textContent = !tunnelSupported ? "Tunel do stron wymaga HAProxy w kontenerze. Tunel do samego panelu włączysz na serwerze: dks --panel-tunnel."
    : tunnelRunning ? "Tunel działa." : tunnelEnabled ? "Tunel jest włączony, ale nie działa. Sprawdź token." : "Tunel jest wyłączony.";
  $("cf-tunnel-switch").hidden = !tunnelToken;
  $("cf-tunnel-switch").textContent = tunnelEnabled ? "Wyłącz tunel" : "Włącz tunel";
  $("cf-tunnel-remove").hidden = !tunnelToken || tunnelEnabled;

  const web = services.filter((service) => service.mode === "subdomain");
  $("cf-services-empty").hidden = web.length > 0;
  $("cf-services").replaceChildren(...web.map((service) => {
    const { name, fqdn, cloudflare: enabled, cfAccount } = service;
    const several = accounts.length > 1;
    const button = (key, label, handler) => {
      const node = el("button", { type: "button", textContent: label, onclick: handler });
      node.dataset.focusKey = `${key}:${name}`;
      node.setAttribute("aria-label", `${label} Cloudflare: ${name}`);
      return node;
    };
    const buttons = enabled
      ? [several ? button("cf-change", "Zmień konto", () => openCfDialog(service)) : "", button("cf", "Wyłącz", () => toggleCloudflare(name, false))]
      : [button("cf", "Włącz", () => (several ? openCfDialog(service) : toggleCloudflare(name, true)))];
    return el("li", { className: "network cf" }, el("strong", { textContent: name }),
      el("div", { className: "detail" }, el("div", { textContent: fqdn }),
        el("div", { textContent: enabled ? `przez Cloudflare${cfAccount ? ` (konto ${cfAccount})` : ""}` : "bezpośrednio" })),
      el("div", { className: "actions" }, ...buttons));
  }));
}

const cfAccountOptions = (accounts) => [new Option("Automatycznie, według domeny", "auto"),
  ...accounts.map(({ name, domains }) => new Option(domains.length ? `${name} (${domains.join(", ")})` : name, name))];

let cfTarget = "";

function openCfDialog({ name, cfAccount, cloudflare: enabled }) {
  cfTarget = name;
  $("cf-dialog-title").textContent = `Cloudflare: ${name}`;
  $("cf-dialog-account").replaceChildren(...cfAccountOptions(cloudflare.accounts));
  $("cf-dialog-account").value = enabled && cfAccount ? cfAccount : "auto";
  $("cf-dialog-error").textContent = "";
  $("cf-dialog").showModal();
}

async function saveCfDialog(event) {
  event.preventDefault();
  if (isLocked($("cf-dialog-save"))) return;
  const name = cfTarget;
  $("cf-dialog-error").textContent = "";
  lock($("cf-dialog-save"), true);
  try {
    await track(name, "cloudflare", () => api(`services/${name}/cloudflare`, "POST", { enabled: true, cfAccount: $("cf-dialog-account").value }));
    await refresh();
    await loadCloudflare();
    $("cf-dialog").close();
  } catch (error) {
    $("cf-dialog-error").textContent = error.message;
  } finally {
    lock($("cf-dialog-save"), false);
  }
}

function removeCfAccount(name, button) {
  if (confirm(`Usunąć konto ${name}? Certyfikaty potwierdzane przez to konto przestaną się odnawiać.`)) {
    changeCloudflare("token", { account: name, token: "" }, $("cf-api-error"), button);
  }
}

async function toggleCloudflare(name, enabled) {
  try {
    await track(name, "cloudflare", () => api(`services/${name}/cloudflare`, "POST", { enabled }));
  } catch (error) {
    notify(error.message, true);
  }
  await refresh();
  await loadCloudflare();
  document.querySelector(`[data-focus-key="cf:${name}"]`)?.focus();
}

async function changeCloudflare(action, body, error, button) {
  if (isLocked(button)) return;
  error.textContent = "";
  lock(button, true);
  notify("Zmieniam ustawienia Cloudflare…");
  try {
    const { healthy, partial, output } = await api(`cloudflare/${action}`, "POST", body);
    notify(healthy && !partial ? lastInfo(output) : `Zapisano, ale nie wszystko się udało.\n${output}`, !healthy || partial);
    $("cf-api").reset();
    updateGlobalKeyWarning();
    $("cf-tunnel").reset();
  } catch (problem) {
    notify("");
    error.textContent = problem.message;
  }
  lock(button, false);
  loadCloudflare();
}

// Ostrzeżenie pojawia się, zanim klucz opuści przeglądarkę.
function updateGlobalKeyWarning() {
  const globalKey = /^[0-9a-f]{37}$/.test($("cf-api-token").value.trim());
  $("cf-global").hidden = !globalKey;
  $("cf-api-email").required = $("cf-api-accept").required = globalKey;
  if (!globalKey) $("cf-api-accept").checked = false;
}
$("cf-api-token").oninput = updateGlobalKeyWarning;
$("cf-api").onsubmit = (event) => {
  event.preventDefault();
  changeCloudflare("token", {
    account: $("cf-api-account").value.trim(), token: $("cf-api-token").value,
    email: $("cf-api-email").value.trim(), acceptGlobalKey: $("cf-api-accept").checked,
  }, $("cf-api-error"), $("cf-api-save"));
};
$("cf-tunnel").onsubmit = (event) => {
  event.preventDefault();
  changeCloudflare("tunnel-token", { token: $("cf-tunnel-token").value }, $("cf-tunnel-error"), $("cf-tunnel-save"));
};
$("cf-tunnel-remove").onclick = () => {
  if (confirm("Usunąć token tunelu?")) changeCloudflare("tunnel-token", { token: "" }, $("cf-tunnel-error"), $("cf-tunnel-remove"));
};
$("cf-tunnel-switch").onclick = () => {
  const enabled = !cloudflare.tunnelEnabled;
  if (!enabled && !confirm("Wyłączyć tunel? Usługi będą dostępne tylko przez otwarte porty 80 i 443.")) return;
  changeCloudflare("tunnel", { enabled }, $("cf-tunnel-error"), $("cf-tunnel-switch"));
};

/* ---- Grupa docker ---- */

async function loadUsers() {
  try {
    const { users } = await api("docker-users");
    $("users-empty").hidden = users.length > 0;
    $("users").replaceChildren(...users.map(({ name, member }) => {
      const change = el("button", { type: "button", textContent: member ? "Odbierz dostęp" : "Daj dostęp", onclick: () => (member ? removeUser(name) : askAddUser(name)) });
      change.dataset.focusKey = `user:${name}`;
      change.setAttribute("aria-label", `${change.textContent}: ${name}`);
      return el("li", { className: "network wide" }, el("strong", { textContent: name }),
        el("div", { className: "detail", textContent: member ? "ma dostęp do Dockera" : "bez dostępu" }), change);
    }));
  } catch (error) {
    notify(error.message, true);
  }
}

function askAddUser(name) {
  confirmByName({
    title: `Daj dostęp do Dockera: ${name}`,
    text: "Ta osoba będzie mogła w praktyce zrobić na serwerze wszystko, jak root. Zmiana zadziała po jej ponownym zalogowaniu.",
    name,
    button: "Daj dostęp",
    action: async () => {
      const { output } = await api("docker-users", "POST", { name, member: true, confirm: name });
      notify(lastInfo(output));
      await loadUsers();
    },
  });
}

async function removeUser(name) {
  if (!confirm(`Odebrać ${name} dostęp do Dockera?`)) return;
  try {
    notify(lastInfo((await api("docker-users", "POST", { name, member: false })).output));
  } catch (error) {
    notify(error.message, true);
  }
  await loadUsers();
  document.querySelector(`[data-focus-key="user:${name}"]`)?.focus();
}

/* ---- Rejestr ---- */

async function loadRegistry() {
  try {
    registry = await api("registry");
  } catch (error) {
    $("registry-error").textContent = error.message;
    return;
  }
  const { configured, domain, username, repositories = [], error } = registry;
  $("registry-setup").hidden = configured;
  $("registry-content").hidden = !configured;
  $("create-images").replaceChildren(...repositories.flatMap(({ name, tags }) => tags.map((tag) => new Option(`${domain}/${name}:${tag}`))));
  if (!configured) return;
  $("registry-commands").textContent =
    `docker login ${domain} -u ${username}\ndocker tag moj-obraz ${domain}/moj-obraz:1.0\ndocker push ${domain}/moj-obraz:1.0`;
  $("registry-error").textContent = error;
  $("registry-empty").hidden = Boolean(error) || repositories.length > 0;
  $("registry-list").replaceChildren(...repositories.map(({ name, tags }) => el("li", { className: "repository" },
    el("strong", { textContent: name }),
    el("div", { className: "tags" }, ...tags.map((tag) => {
      const remove = el("button", { type: "button", textContent: "Usuń", onclick: () => deleteImage(name, tag) });
      remove.setAttribute("aria-label", `Usuń ${name}:${tag}`);
      return el("span", { className: "tag" }, el("span", { className: "mono", textContent: tag }), remove);
    })))));
}

async function deleteImage(repository, tag) {
  if (!confirm(`Usunąć ${repository}:${tag}? Znikną też inne tagi wskazujące ten sam obraz.`)) return;
  try {
    await api("registry/delete", "POST", { repository, tag });
    notify(`Usunięto ${repository}:${tag}.`);
  } catch (error) {
    notify(error.message, true);
  }
  loadRegistry();
}

async function createRegistry(event) {
  event.preventDefault();
  if (isLocked($("registry-create"))) return;
  $("registry-setup-error").textContent = "";
  lock($("registry-create"), true);
  $("registry-create").textContent = "Uruchamiam…";
  try {
    await track("registry", "create", () => api("registry", "POST", { domain: $("registry-domain").value }));
  } catch (error) {
    $("registry-setup-error").textContent = error.message;
  }
  lock($("registry-create"), false);
  $("registry-create").textContent = "Uruchom rejestr";
  loadRegistry();
}

async function revealRegistryPassword() {
  const hidden = $("registry-reveal").textContent === "Pokaż";
  try {
    $("registry-password").textContent = hidden ? (await api("registry/credentials")).password : "••••••••";
    $("registry-reveal").textContent = hidden ? "Ukryj" : "Pokaż";
  } catch (error) {
    notify(error.message, true);
  }
}

async function cleanRegistry() {
  if (isLocked($("registry-gc"))) return;
  lock($("registry-gc"), true);
  notify("Czyszczę rejestr…");
  try {
    await api("registry/gc", "POST");
    notify("Miejsce po usuniętych obrazach zwolnione.");
  } catch (error) {
    notify(error.message, true);
  }
  lock($("registry-gc"), false);
}

/* ---- Konto i 2FA ---- */

function showTotpStep(step) {
  for (const id of ["totp-start", "totp-enable", "totp-recovery", "totp-disable"]) $(id).hidden = id !== step;
  $("totp-error").textContent = "";
  for (const form of ["totp-start", "totp-enable", "totp-disable"]) $(form).reset();
}

async function loadAccount() {
  try {
    const { username, twoFactor, recoveryLeft } = await api("account");
    $("account-name").textContent = username;
    $("totp-status").textContent = twoFactor
      ? `Włączone. Pozostałe kody zapasowe: ${recoveryLeft}.`
      : "Wyłączone. Po włączeniu logowanie wymaga hasła i kodu z telefonu.";
    showTotpStep(twoFactor ? "totp-disable" : "totp-start");
  } catch (error) {
    notify(error.message, true);
  }
}

const totpForm = (id, handler) => {
  $(id).onsubmit = async (event) => {
    event.preventDefault();
    $("totp-error").textContent = "";
    try {
      await handler();
    } catch (error) {
      $("totp-error").textContent = error.message;
    }
  };
};

totpForm("totp-start", async () => {
  const { secret, uri } = await api("account/2fa/start", "POST", { password: $("totp-password").value });
  showTotpStep("totp-enable");
  QR.draw($("totp-qr"), uri);
  $("totp-secret").textContent = secret.match(/.{4}/g).join(" ");
  $("totp-code").focus();
});
totpForm("totp-enable", async () => {
  const { recovery } = await api("account/2fa/enable", "POST", { code: $("totp-code").value });
  showTotpStep("totp-recovery");
  $("totp-status").textContent = "Włączone.";
  $("totp-codes").textContent = recovery.join("\n");
});
totpForm("totp-disable", async () => {
  await api("account/2fa/disable", "POST", { password: $("totp-off-password").value, code: $("totp-off-code").value });
  await loadAccount();
});
$("totp-saved").onclick = () => { $("totp-codes").textContent = ""; loadAccount(); };

/* ---- Menu ---- */

const VIEW_LOADERS = { uslugi: loadUsage, alerty: loadAlerts, kopie: loadBackups, cloudflare: loadCloudflare, dostep: loadUsers, porty: loadPorts, rejestr: loadRegistry, konto: loadAccount };

const VIEW_TITLES = { uslugi: "Usługi", kopie: "Kopie zapasowe", cloudflare: "Cloudflare", alerty: "Alerty", dostep: "Dostęp do Dockera", sieci: "Sieci", porty: "Porty", rejestr: "Rejestr", konto: "Konto" };

function showView(moveFocus = false) {
  const views = [...document.querySelectorAll("[data-view]")];
  const wanted = location.hash.slice(1);
  const current = views.some((view) => view.dataset.view === wanted) ? wanted : "uslugi";
  for (const view of views) view.hidden = view.dataset.view !== current;
  for (const link of document.querySelectorAll("nav a")) {
    if (link.hash === `#${current}`) link.setAttribute("aria-current", "page");
    else link.removeAttribute("aria-current");
  }
  document.title = `${VIEW_TITLES[current]} – Panel Docker`;
  if (moveFocus) document.querySelector(`[data-view="${current}"] h2`).focus();
  notify("");
  $("totp-codes").textContent = "";
  VIEW_LOADERS[current]?.();
}

/* ---- Logi ---- */

async function loadLogs() {
  try {
    const { text } = await api(`${logsKind}/${logsName}/logs`);
    $("logs-text").textContent = text || "Brak wpisów.";
    $("logs-text").scrollTop = $("logs-text").scrollHeight;
  } catch (error) {
    $("logs-text").textContent = error.message;
  }
}

function openLogs(name, kind = "services") {
  logsName = name;
  logsKind = kind;
  $("logs-title").textContent = `Logi: ${name}`;
  $("logs-text").textContent = "Wczytuję…";
  $("logs-dialog").showModal();
  loadLogs();
}

$("login-form").onsubmit = async (event) => {
  event.preventDefault();
  $("login-error").textContent = "";
  const credentials = { username: $("username").value.trim(), password: $("password").value };
  if (setupRequired && credentials.password !== $("repeat").value) {
    $("login-error").textContent = "Hasła się różnią.";
    return;
  }
  try {
    if (setupRequired) await api("setup", "POST", { ...credentials, token: $("token").value });
    else {
      const { codeRequired } = await api("login", "POST", { ...credentials, code: $("login-code").value });
      if (codeRequired) {
        askForCode(true);
        return;
      }
    }
    askForCode(false);
    $("login-form").reset();
    notify("");
    refresh();
  } catch (error) {
    $("login-error").textContent = error.message;
  }
};
$("logout").onclick = () => api("logout", "POST").then(showLogin, (error) => notify(error.message, true));
window.addEventListener("hashchange", () => { if (!$("app").hidden) showView(true); });
$("registry-setup").onsubmit = createRegistry;
$("registry-refresh").onclick = loadRegistry;
$("registry-reveal").onclick = revealRegistryPassword;
$("registry-gc").onclick = cleanRegistry;
$("create-open").onclick = openCreate;
$("create-form").onsubmit = createService;
document.querySelectorAll('input[name="create-mode"]').forEach((input) => { input.onchange = updateCreateMode; });
$("create-tls").onchange = $("create-cloudflare").onchange = updateCreateMode;
$("cf-dialog-form").onsubmit = saveCfDialog;
$("remove-form").onsubmit = removeService;
$("update-form").onsubmit = (event) => {
  event.preventDefault();
  runUpdate("update", { image: $("update-image").value.trim(), backup: $("update-backup").checked });
};
$("update-rollback").onclick = () => runUpdate("rollback");
$("adopt-form").onsubmit = saveAdopt;
$("limits-form").onsubmit = saveLimits;
$("confirm-form").onsubmit = runConfirmed;
$("backup-all").onclick = backupAll;
$("port-internal-only").onchange = updatePortFields;
$("port-form").onsubmit = savePorts;
$("ports-refresh").onclick = loadPorts;
$("volumes-form").onsubmit = addVolume;
$("compose-form").onsubmit = saveCompose;
$("link-form").onsubmit = saveLink;
$("link-add").onclick = openLink;
$("network-form").onsubmit = saveNetwork;
$("network-select").onchange = toggleNewNetwork;
$("network-add").onclick = () => openNetwork(null);
$("env-form").onsubmit = saveEnv;
$("env-view").onclick = toggleEnvView;
$("env-add").onclick = () => {
  const row = { key: "", value: "" };
  env.rows.push(row);
  const node = renderRow(row);
  $("env-rows").append(node);
  node.querySelector("input").focus();
};
$("logs-refresh").onclick = loadLogs;
// Lista mogła się przerysować pod oknem, więc fokus wraca do przycisku po kluczu, nie po elemencie.
document.addEventListener("click", (event) => {
  const key = event.target.closest?.("[data-focus-key]")?.dataset.focusKey;
  if (key) openerKey = key;
});
document.querySelectorAll("dialog").forEach((dialog) => dialog.addEventListener("close", () => {
  if ($("app").hidden || (document.activeElement && document.activeElement !== document.body)) return;
  const opener = document.querySelector(`[data-focus-key="${CSS.escape(openerKey)}"]`);
  (opener || document.querySelector("[data-view]:not([hidden]) h2")).focus();
}));
document.querySelector(".skip").onclick = (event) => {
  event.preventDefault();
  $("tresc").focus();
};
document.querySelectorAll("[data-close]").forEach((button) => { button.onclick = () => button.closest("dialog").close(); });

refresh();
