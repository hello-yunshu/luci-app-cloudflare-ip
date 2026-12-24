#!/usr/bin/env ucode
// Entry point for the cfip-context module (ucode only allows exports in modules).
import * as mod from "./cfip-context.uc";
import * as j from "./cfip-json.uc";

let cmd = ARGV[0];
if (cmd == "policy") {
	printf("%s\n", j.json_compact(mod.policy_json()));
} else if (cmd == "policy-id") {
	printf("%s\n", mod.policy_id());
} else {
	printf("usage: cfip-context-cli.uc <policy|policy-id>\n");
	exit(2);
}
