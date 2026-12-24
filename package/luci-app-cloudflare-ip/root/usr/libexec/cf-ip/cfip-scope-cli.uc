#!/usr/bin/env ucode
// Entry point for the cfip-scope module (ucode only allows exports in modules).
import * as scope from "./cfip-scope.uc";

let rc = scope.cli(ARGV);
if (rc != null) exit(rc);
