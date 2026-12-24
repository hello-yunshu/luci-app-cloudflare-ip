// Common shell-side JSON helpers migrated off the legacy JSON tool executable.
// Kept dependency-free: only the shared JSON primitives from cfip-json.uc.
import * as j from "./cfip-json.uc";

let fs = require("fs");

// Mirrors: legacy JSON tool -cn --arg error "$1" '{success:false,error:$error}'
export function json_error(error) {
	return { success: false, error: error == null ? "" : "" + error };
};

// Mirrors: printf '%s' "$content" | legacy JSON tool -Rsc '{success:true,logs:.}'
// The raw stdin string (including internal newlines) is preserved verbatim;
// JSON escaping is applied by the serializer.
export function read_logs(raw) {
	return { success: true, logs: raw == null ? "" : raw };
};

function arg(argv, i) {
	return i < length(argv) ? argv[i] : null;
};

export function cli(argv) {
	let cmd = length(argv) > 0 ? argv[0] : "";

	if (cmd == "json-error") {
		j.emit(json_error(arg(argv, 1)));
		return 0;
	}
	if (cmd == "read-logs") {
		let raw = fs.stdin.read("all");
		j.emit(read_logs(raw == null ? "" : raw));
		return 0;
	}
	printf("cfip-common: unknown command: %s\n", cmd);
	return 2;
};
