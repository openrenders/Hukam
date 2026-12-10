"use strict";

const state = { config: null, previous_backend: "vosk", next_id: 1, pending: new Map() };
const by_id = (id) => document.getElementById(id);

function request(action, payload = {}) {
	return new Promise((resolve, reject) => {
		const id = String(state.next_id++);
		state.pending.set(id, { resolve, reject });
		window.webkit.messageHandlers.hukam.postMessage({ id, action, payload });
	});
}

window.hukam_response = (id, response) => {
	const pending = state.pending.get(String(id));
	if (!pending) return;
	state.pending.delete(String(id));
	if (response.ok) pending.resolve(response.data);
	else pending.reject(new Error(response.error || "Request failed."));
};

function feedback(message, kind = "") {
	const element = by_id("feedback");
	element.textContent = message;
	element.className = kind;
}

function render_commands() {
	const container = by_id("commands");
	container.replaceChildren();
	const commands = state.config.commands;
	if (!commands.length) {
		const empty = document.createElement("div");
		empty.className = "empty";
		empty.textContent = "No commands yet. Add one to get started.";
		container.append(empty);
		return;
	}
	commands.forEach((item, index) => {
		const card = document.createElement("article");
		card.className = "command-card";
		const top = document.createElement("div");
		top.className = "command-top";
		const name = document.createElement("span");
		name.className = "command-name";
		name.textContent = "Command " + (index + 1);
		const remove = document.createElement("button");
		remove.className = "button remove";
		remove.textContent = "Remove";
		remove.addEventListener("click", () => {
			sync_commands();
			state.config.commands.splice(index, 1);
			render_commands();
		});
		top.append(name, remove);
		const label = document.createElement("label");
		label.className = "field-label";
		label.textContent = "Command to run";
		const command = document.createElement("input");
		command.className = "command-input";
		command.value = Array.isArray(item.command) ? item.command.map((part) => {
			const text = String(part);
			return /[\s"']/u.test(text) ? "'" + text.replaceAll("'", "'\\''") + "'" : text;
		}).join(" ") : "";
		command.placeholder = "/usr/bin/notify-send Hukam 'Command received'";
		const phrases_heading = document.createElement("div");
		phrases_heading.className = "phrase-heading";
		const phrase_title = document.createElement("span");
		phrase_title.textContent = "Spoken trigger phrases";
		const add_phrase = document.createElement("button");
		add_phrase.className = "button secondary";
		add_phrase.textContent = "+ Add phrase";
		add_phrase.addEventListener("click", () => {
			sync_commands();
			item.phrases.push("");
			render_commands();
		});
		phrases_heading.append(phrase_title, add_phrase);
		const phrase_list = document.createElement("div");
		phrase_list.className = "phrase-list";
		(item.phrases || []).forEach((phrase, phrase_index) => {
			const row = document.createElement("div");
			row.className = "phrase-row";
			const input = document.createElement("input");
			input.value = phrase;
			input.placeholder = "e.g. open my editor";
			input.addEventListener("input", () => { item.phrases[phrase_index] = input.value; });
			const remove_phrase = document.createElement("button");
			remove_phrase.className = "button secondary remove";
			remove_phrase.textContent = "×";
			remove_phrase.title = "Remove phrase";
			remove_phrase.addEventListener("click", () => {
				sync_commands();
				item.phrases.splice(phrase_index, 1);
				render_commands();
			});
			row.append(input, remove_phrase);
			phrase_list.append(row);
		});
		command.addEventListener("input", () => { item._command_text = command.value; });
		card.append(top, label, command, phrases_heading, phrase_list);
		card._command_input = command;
		container.append(card);
	});
}

function split_command(input) {
	const args = [];
	let value = "";
	let quote = null;
	let escaped = false;
	let started = false;
	for (const character of input) {
		if (escaped) {
			value += character;
			escaped = false;
			started = true;
		} else if (character === "\\" && quote !== "'") {
			escaped = true;
			started = true;
		} else if (quote) {
			if (character === quote) quote = null;
			else value += character;
		} else if (character === "'" || character === '"') {
			quote = character;
			started = true;
		} else if (/\s/u.test(character)) {
			if (started) args.push(value);
			value = "";
			started = false;
		} else {
			value += character;
			started = true;
		}
	}
	if (escaped) value += "\\";
	if (quote) throw new Error("Unclosed quote in command.");
	if (started) args.push(value);
	return args;
}

function sync_commands() {
	[...by_id("commands").querySelectorAll(".command-card")].forEach((card, index) => {
		const item = state.config.commands[index];
		item.command = split_command(card.querySelector(".command-input").value.trim());
		item.phrases = [...card.querySelectorAll(".phrase-row input")].map((input) => input.value.trim()).filter(Boolean);
	});
}

function update_backend_ui() {
	const sherpa = by_id("backend").value === "sherpa";
	by_id("confidence-setting").hidden = sherpa;
	by_id("sherpa-setting").hidden = !sherpa;
	by_id("download-sherpa").hidden = !sherpa || state.backend_installed;
}

function set_config(data, backend_installed) {
	state.config = data;
	state.previous_backend = data.recognition?.backend || "vosk";
	state.backend_installed = backend_installed;
	by_id("backend").value = state.previous_backend;
	by_id("debug").checked = Boolean(data.debug);
	by_id("confidence").value = data.recognition?.confidence_threshold ?? 0.65;
	by_id("sherpa-threshold").value = data.recognition?.sherpa_threshold ?? 0.25;
	by_id("confidence-value").value = Number(by_id("confidence").value).toFixed(2);
	by_id("sherpa-value").value = Number(by_id("sherpa-threshold").value).toFixed(2);
	update_backend_ui();
	render_commands();
}

async function refresh_status() {
	try {
		const result = await request("status");
		const active = result.state === "active";
		by_id("service-state").textContent = "Service: " + result.state;
		by_id("status-dot").className = active ? "active" : "inactive";
		document.querySelector('[data-service="start"]').disabled = active;
		document.querySelector('[data-service="stop"]').disabled = !active;
		document.querySelector('[data-service="restart"]').disabled = !active;
	} catch (error) { by_id("service-state").textContent = error.message; }
}

async function refresh_logs() {
	try { by_id("logs").textContent = (await request("logs")).text; }
	catch (error) { by_id("logs").textContent = "Log refresh failed: " + error.message; }
}

async function initialize() {
	try {
		const result = await request("load");
		set_config(result.config, result.backend_installed);
		feedback("Configuration loaded.");
		await Promise.all([refresh_status(), refresh_logs()]);
	} catch (error) { feedback("Could not load Hukam: " + error.message, "error"); }
}

document.querySelectorAll("[data-window]").forEach((button) => {
	button.addEventListener("click", async () => {
		try { await request("window", { command: button.dataset.window }); }
		catch (error) { feedback(error.message, "error"); }
	});
});
document.querySelectorAll("[data-service]").forEach((button) => {
	button.addEventListener("click", async () => {
		button.disabled = true;
		try {
			const result = await request("service", { command: button.dataset.service });
			feedback(result.message, "success");
			await refresh_status();
			await refresh_logs();
		} catch (error) { feedback(error.message, "error"); }
		finally { button.disabled = false; }
	});
});
by_id("backend").addEventListener("change", update_backend_ui);
by_id("confidence").addEventListener("input", () => { by_id("confidence-value").value = Number(by_id("confidence").value).toFixed(2); });
by_id("sherpa-threshold").addEventListener("input", () => { by_id("sherpa-value").value = Number(by_id("sherpa-threshold").value).toFixed(2); });
by_id("add-command").addEventListener("click", () => {
	sync_commands();
	state.config.commands.push({ command: [], phrases: [""] });
	render_commands();
});
by_id("save").addEventListener("click", async () => {
	try {
		sync_commands();
		const seen = new Set();
		state.config.commands.forEach((item, index) => {
			if (!item.command.length) throw new Error("Command " + (index + 1) + ": enter a command.");
			if (!item.phrases.length) throw new Error("Command " + (index + 1) + ": add a trigger phrase.");
			item.phrases.forEach((phrase) => {
				const key = phrase.toLocaleLowerCase().replace(/\s+/gu, " ").trim();
				if (seen.has(key)) throw new Error("Duplicate trigger phrase: " + phrase);
				seen.add(key);
			});
		});
		state.config.debug = by_id("debug").checked;
		state.config.recognition = {
			...(state.config.recognition || {}),
			backend: by_id("backend").value,
			confidence_threshold: Number(by_id("confidence").value),
			sherpa_threshold: Number(by_id("sherpa-threshold").value)
		};
		const result = await request("save", { config: state.config, previous_backend: state.previous_backend });
		state.previous_backend = state.config.recognition.backend;
		feedback(result.message, "success");
	} catch (error) { feedback(error.message, "error"); }
});
by_id("download-sherpa").addEventListener("click", async () => {
	const button = by_id("download-sherpa");
	button.disabled = true;
	button.textContent = "Installing…";
	feedback("Installing the optional Sherpa-ONNX runtime and model…");
	try {
		const result = await request("install_sherpa");
		state.backend_installed = true;
		update_backend_ui();
		feedback(result.message + " Save to switch backends.", "success");
	} catch (error) { feedback(error.message, "error"); }
	finally { button.disabled = false; button.textContent = "Install Sherpa"; }
});
by_id("toggle-logs").addEventListener("click", () => {
	const panel = by_id("logs-panel");
	panel.hidden = !panel.hidden;
	by_id("toggle-logs").textContent = panel.hidden ? "Show logs" : "Hide logs";
	if (!panel.hidden) refresh_logs();
});
by_id("refresh-logs").addEventListener("click", refresh_logs);
initialize();
setInterval(refresh_status, 3000);
setInterval(() => { if (!by_id("logs-panel").hidden) refresh_logs(); }, 2500);
