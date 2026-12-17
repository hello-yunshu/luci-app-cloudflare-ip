#!/bin/sh
# A start-stop-daemon style dropper that cannot start the child. It must stop
# probe-exec before the measurement client runs.
exit 125
