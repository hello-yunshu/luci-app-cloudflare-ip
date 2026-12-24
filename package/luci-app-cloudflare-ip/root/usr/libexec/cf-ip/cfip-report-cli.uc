#!/usr/bin/env ucode
// Entry point for the cfip-report module (ucode only allows exports in modules).
import * as report from "./cfip-report.uc";

let rc = report.cli(ARGV);
if (rc != null) exit(rc);
