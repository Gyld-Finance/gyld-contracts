#!/usr/bin/env python3
"""Read-only producer of the per-series market NAV inputs BscKmsStack run C needs.

For every series it asks the gateway operator API for the market-derived mid NAV
(GET /api/v1/admin/instruments/<uuid>/nav -> current.nav, current.price_as_of), checks the
response is for the requested series, fresh and well formed, scales it to the feed's 8 dp
(half-even, the gateway's own rounding) and prints `export` lines. Nothing is signed, sent or
written; on any problem it prints nothing to stdout and exits non-zero.

  NAV_GATEWAY_URL=https://... NAV_GATEWAY_TOKEN=<operator bearer token> \\
  NAV_INSTRUMENT_ID_CAT=<uuid> NAV_INSTRUMENT_ID_C=<uuid> NAV_INSTRUMENT_ID_KO=<uuid> \\
    eval "$(script-bsc/prepare-nav-seeds.py)"

The token is read from the environment only and never printed. There is no fallback value: if
the gateway cannot give a fresh NAV for a series, the deploy waits.
"""
import json
import os
import sys
import urllib.error
import urllib.request
import uuid
from datetime import datetime, timezone
from decimal import ROUND_HALF_EVEN, Decimal, InvalidOperation

SERIES = {
    "CAT": {"isin": "US14913UBF66", "cusip": "14913UBF6"},
    "C": {"isin": "US172967LD18", "cusip": "172967LD1"},
    "KO": {"isin": "US191216DP21", "cusip": "191216DP2"},
}
MAX_AGE_SECS = 1800
SCALE = Decimal(10) ** 8
CEILING_8DP = 10**15
FETCH_TIMEOUT_SECS = 15


class SeedError(Exception):
    pass


def parse_instant(raw):
    if not isinstance(raw, str) or not raw:
        raise SeedError("current.price_as_of is missing")
    try:
        parsed = datetime.fromisoformat(raw.replace("Z", "+00:00"))
    except ValueError as exc:
        raise SeedError(f"current.price_as_of {raw!r} is not RFC 3339") from exc
    if parsed.tzinfo is None:
        raise SeedError(f"current.price_as_of {raw!r} has no UTC offset")
    return int(parsed.timestamp())


def scale_nav(raw):
    if not isinstance(raw, str) or not raw:
        raise SeedError("current.nav is null: the gateway has no market NAV for this series")
    try:
        nav = Decimal(raw)
    except InvalidOperation as exc:
        raise SeedError(f"current.nav {raw!r} is not a decimal") from exc
    if not nav.is_finite() or nav <= 0:
        raise SeedError(f"current.nav {raw!r} is not a positive finite number")
    scaled = int((nav * SCALE).to_integral_value(rounding=ROUND_HALF_EVEN))
    if scaled < 1 or scaled > CEILING_8DP:
        raise SeedError(f"current.nav {raw!r} scales to {scaled} at 8 dp, outside 1..{CEILING_8DP}")
    return scaled


def series_inputs(tag, instrument_id, body, now_secs):
    spec = SERIES[tag]
    if not isinstance(body, dict):
        raise SeedError("response is not a JSON object")
    got_id = body.get("instrument_id")
    if not isinstance(got_id, str) or got_id.lower() != instrument_id.lower():
        raise SeedError(f"response is for instrument {got_id!r}, not {instrument_id}")
    if body.get("cusip") != spec["cusip"]:
        raise SeedError(f"response cusip {body.get('cusip')!r} is not {spec['cusip']}")
    current = body.get("current")
    if not isinstance(current, dict):
        raise SeedError("response has no current block")
    as_of = parse_instant(current.get("price_as_of"))
    if as_of > now_secs:
        raise SeedError(f"market quote is dated {as_of - now_secs}s in the future")
    age = now_secs - as_of
    if age > MAX_AGE_SECS:
        raise SeedError(f"market quote is {age}s old, over the {MAX_AGE_SECS}s limit")
    return {
        f"NAV_MARKET_ISIN_{tag}": spec["isin"],
        f"NAV_MARKET_8DP_{tag}": str(scale_nav(current.get("nav"))),
        f"NAV_MARKET_AS_OF_{tag}": str(as_of),
    }


def prepare(fetch, instrument_ids, now_secs):
    exports, errors = {}, []
    for tag in SERIES:
        instrument_id = instrument_ids.get(tag, "")
        try:
            uuid.UUID(instrument_id)
        except ValueError:
            errors.append(f"{tag}: NAV_INSTRUMENT_ID_{tag} is not a UUID")
            continue
        try:
            exports.update(series_inputs(tag, instrument_id, fetch(instrument_id), now_secs))
        except SeedError as exc:
            errors.append(f"{tag}: {exc}")
    if errors:
        raise SeedError("; ".join(errors))
    return exports


def http_fetch(base_url, token):
    if not base_url.startswith("https://") and not base_url.startswith("http://127.0.0.1"):
        raise SeedError("NAV_GATEWAY_URL must be https:// (or http://127.0.0.1 for a local gateway)")

    def fetch(instrument_id):
        request = urllib.request.Request(
            f"{base_url.rstrip('/')}/api/v1/admin/instruments/{instrument_id}/nav",
            headers={"Authorization": f"Bearer {token}", "Accept": "application/json"},
        )
        try:
            with urllib.request.urlopen(request, timeout=FETCH_TIMEOUT_SECS) as response:
                return json.load(response)
        except urllib.error.HTTPError as exc:
            raise SeedError(f"gateway answered HTTP {exc.code}") from exc
        except (urllib.error.URLError, TimeoutError, ValueError) as exc:
            raise SeedError(f"gateway unreachable or not JSON ({type(exc).__name__})") from exc

    return fetch


def main():
    base_url = os.environ.get("NAV_GATEWAY_URL", "")
    token = os.environ.get("NAV_GATEWAY_TOKEN", "")
    if not base_url or not token:
        print("prepare-nav-seeds: set NAV_GATEWAY_URL and NAV_GATEWAY_TOKEN", file=sys.stderr)
        return 2
    ids = {tag: os.environ.get(f"NAV_INSTRUMENT_ID_{tag}", "") for tag in SERIES}
    try:
        exports = prepare(http_fetch(base_url, token), ids, int(datetime.now(timezone.utc).timestamp()))
    except SeedError as exc:
        print(f"prepare-nav-seeds: refusing: {exc}", file=sys.stderr)
        return 1
    for key, value in exports.items():
        print(f"export {key}={value}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
