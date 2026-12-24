#!/usr/bin/env ucode
// Exclusive runtime entry for the CFI legacy JSON tool -> ucode migration.
import * as common from "./cfip-runtime-common.uc";
import * as source_rt from "./cfip-runtime-source.uc";
import * as dp_rt from "./cfip-runtime-dp.uc";
import * as v2_rt from "./cfip-runtime-v2.uc";

let rc = common.cli(ARGV);
if (rc == null) rc = source_rt.cli(ARGV);
if (rc == null) rc = dp_rt.cli(ARGV);
if (rc == null) rc = v2_rt.cli(ARGV);
if (rc != null) exit(rc);
exit(0);
