# Cloudflare IP 2.3 Docker evidence harness

This harness is bounded MacBook + Docker replay. It reuses the production
`adaptive-measurement.sh` scheduler and audit builder. It does not claim
physical OpenWrt coverage.

Run locally with `bash docker/2.3/run-experiments.sh` or with
`docker compose -f docker/2.3/compose.yaml run --rm adaptive-replay`.

Generated results are bounded and marked with `environment` and `timingMode`.
Replay or synthetic timings must not be presented as real network latency or
wall-clock savings. The replay summary uses `meanReplay*` fields for this
reason. The harness never writes UCI, tunes parameters automatically, uploads
network data, or trains a policy. Physical OpenWrt coverage remains separate
from this replay-only check.
