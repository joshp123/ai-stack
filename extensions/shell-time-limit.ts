import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";

// pi's bash tool has no time limit unless the model sets one, so a command that
// never ends (a search that opens a named pipe, a prompt nobody sees) holds the
// session until a person notices. When this runs out, the model is told how long
// the command had, and can ask for longer with the tool's own `timeout`.
const TIME_LIMIT_SECONDS_WHEN_THE_MODEL_SETS_NONE = 600;

export default function (pi: ExtensionAPI) {
	pi.on("tool_call", (event) => {
		if (event.toolName !== "bash") return;
		const input = event.input as { timeout?: number };
		input.timeout ??= TIME_LIMIT_SECONDS_WHEN_THE_MODEL_SETS_NONE;
	});
}
