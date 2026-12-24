#!/usr/bin/env ucode
// Entry point for the cfip-common module (ucode only allows exports in modules).
import * as common from "./cfip-common.uc";

let rc = common.cli(ARGV);
if (rc != null) exit(rc);
