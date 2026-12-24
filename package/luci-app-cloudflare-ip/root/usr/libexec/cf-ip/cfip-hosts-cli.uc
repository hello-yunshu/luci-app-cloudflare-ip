#!/usr/bin/env ucode
// Entry point for the cfip-hosts module (ucode only allows exports in modules).
import * as mod from "./cfip-hosts.uc";

let rc = mod.cli(ARGV);
if (rc != null) exit(rc);
