#!/usr/bin/env ucode
// Entry point for the cfip-validation module (ucode only allows exports in modules).
import * as mod from "./cfip-validation.uc";

let rc = mod.cli(ARGV);
if (rc != null) exit(rc);
