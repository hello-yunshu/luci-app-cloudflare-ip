#!/usr/bin/env ucode
// Entry point for the cfip-install module (ucode only allows exports in modules).
import * as mod from "./cfip-install.uc";

let rc = mod.cli(ARGV);
if (rc != null) exit(rc);
