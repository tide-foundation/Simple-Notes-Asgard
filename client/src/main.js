import { IAMService } from "@tidecloak/js";
import config from "./tidecloak.json"; // written by scripts/init.sh: the public client's adapter config

const $ = (id) => document.getElementById(id);
let currentId = null;

// Keep the token fresh while the page is open.
IAMService.on("tokenExpired", () => IAMService.updateToken().catch(() => IAMService.doLogin()));

// Log in with a DPoP-bound token. Started once, at load.
// The realm only allows these redirect URIs for the client: /auth/redirect and /silent-check-sso.html.
// Log in and come back through /auth/redirect, then move the address bar back to the app root.
const login = IAMService.init(config, {
  onLoad: "login-required",
  checkLoginIframe: false,
  setupRequestEnclave: false,
  redirectUri: `${window.location.origin}/auth/redirect`,
  dpopConfig: { mode: "strict", alg: "EdDSA" },
});

function showAlert(text) {
  $("alert").textContent = text;
  $("alert").hidden = !text;
}

// Calls the backend with the token and a DPoP proof. IAMService.fetch handles the resource delegation step.
async function api(path, options = {}) {
  return IAMService.fetch(`/api/notes${path}`, {
    ...options,
    headers: {
      Authorization: `Bearer ${IAMService.getToken()}`,
      "Content-Type": "application/json",
      ...(options.headers || {}),
    },
  });
}

async function explain(response) {
  const code = response.headers.get("Asgard-Exception");
  const text = await response.text();
  return `${response.status} ${response.statusText}${code ? ` (${code})` : ""}${text ? `: ${text}` : ""}`;
}

async function loadList() {
  const response = await api("");
  if (!response.ok) return showAlert(await explain(response));
  const notes = await response.json();
  const list = $("notes");
  list.replaceChildren();
  for (const note of notes) {
    const item = document.createElement("li");
    const link = document.createElement("button");
    link.type = "button";
    link.className = "link";
    link.textContent = `Note from ${new Date(note.createdAt).toLocaleString()}`;
    link.addEventListener("click", () => openNote(note.id));
    item.append(link);
    list.append(item);
  }
  $("list-section").hidden = notes.length === 0;
}

async function openNote(id) {
  showAlert("");
  $("status").textContent = "Unlocking...";
  const response = await api(`/${id}`);
  $("status").textContent = `Logged in as ${IAMService.getName()}`;
  if (!response.ok) return showAlert(await explain(response));
  const note = await response.json();
  currentId = note.id;
  $("view-title").textContent = note.title;
  $("view-meta").textContent = new Date(note.createdAt).toLocaleString();
  $("view-body").textContent = note.body;
  $("viewer").hidden = false;
}

$("new-note").addEventListener("submit", async (event) => {
  event.preventDefault();
  showAlert("");
  $("save").disabled = true;
  $("status").textContent = "Locking on the Tide network...";
  try {
    const response = await api("", {
      method: "POST",
      body: JSON.stringify({ title: $("title").value, body: $("body").value }),
    });
    if (response.status === 202) {
      showAlert(await response.text());
    } else if (!response.ok) {
      showAlert(await explain(response));
    } else {
      $("title").value = "";
      $("body").value = "";
      await loadList();
      await openNote((await response.json()).id);
    }
  } catch (error) {
    showAlert(error.message);
  } finally {
    $("save").disabled = false;
    $("status").textContent = `Logged in as ${IAMService.getName()}`;
  }
});

$("delete").addEventListener("click", async () => {
  if (!currentId || !confirm("Delete this note? This cannot be undone.")) return;
  const response = await api(`/${currentId}`, { method: "DELETE" });
  if (!response.ok) return showAlert(await explain(response));
  currentId = null;
  $("viewer").hidden = true;
  await loadList();
});

login.then(
  async () => {
    history.replaceState(null, "", "/");
    $("status").textContent = `Logged in as ${IAMService.getName()}`;
    $("new-note").hidden = false;
    await loadList();
  },
  (error) => {
    $("status").textContent = "Login failed";
    showAlert(error.message);
  },
);
