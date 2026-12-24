#!/usr/bin/env ucode
// Entry point for the cfip-publish module (ucode only allows exports in modules).
import * as publish from "./cfip-publish.uc";

let rc = publish.cli(ARGV);
if (rc != null) exit(rc);
