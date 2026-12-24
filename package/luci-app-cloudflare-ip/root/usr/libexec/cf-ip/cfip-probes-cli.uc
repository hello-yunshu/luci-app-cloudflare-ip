#!/usr/bin/env ucode
// Entry point for the cfip-probes module (ucode only allows exports in modules).
import * as mod from "./cfip-probes.uc";

let rc = mod.cli(ARGV);
if (rc != null) exit(rc);
