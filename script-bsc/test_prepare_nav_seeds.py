import importlib.util
import pathlib
import re
import unittest
from datetime import datetime, timezone

spec = importlib.util.spec_from_file_location(
    "prepare_nav_seeds", pathlib.Path(__file__).with_name("prepare-nav-seeds.py")
)
seeds = importlib.util.module_from_spec(spec)
spec.loader.exec_module(seeds)

NOW = 1_750_000_000
IDS = {
    "CAT": "11111111-1111-4111-8111-111111111111",
    "C": "22222222-2222-4222-8222-222222222222",
    "KO": "33333333-3333-4333-8333-333333333333",
}


def iso(epoch):
    return datetime.fromtimestamp(epoch, timezone.utc).isoformat().replace("+00:00", "Z")


def body(tag, nav, as_of=NOW - 30, instrument_id=None, cusip=None):
    return {
        "instrument_id": instrument_id or IDS[tag],
        "cusip": cusip or seeds.SERIES[tag]["cusip"],
        "current": {"nav": nav, "price_as_of": iso(as_of) if isinstance(as_of, int) else as_of},
    }


def fetcher(navs, **overrides):
    by_id = {IDS[t]: overrides.get(t, body(t, nav)) for t, nav in navs.items()}
    return lambda instrument_id: by_id[instrument_id]


GOOD = {"CAT": "0.975", "C": "1.0125", "KO": "0.9"}


class PrepareNavSeedsTest(unittest.TestCase):
    def test_scales_each_series_from_its_own_market_nav(self):
        out = seeds.prepare(fetcher(GOOD), IDS, NOW)
        self.assertEqual(out["NAV_MARKET_8DP_CAT"], "97500000")
        self.assertEqual(out["NAV_MARKET_8DP_C"], "101250000")
        self.assertEqual(out["NAV_MARKET_8DP_KO"], "90000000")
        self.assertEqual(out["NAV_MARKET_ISIN_KO"], "US191216DP21")
        self.assertEqual(out["NAV_MARKET_AS_OF_KO"], str(NOW - 30))

    def test_rounds_half_even_at_eight_decimals_like_the_gateway(self):
        navs = dict(GOOD, KO="0.123456785", C="0.123456775")
        out = seeds.prepare(fetcher(navs), IDS, NOW)
        self.assertEqual(out["NAV_MARKET_8DP_KO"], "12345678")
        self.assertEqual(out["NAV_MARKET_8DP_C"], "12345678")

    def test_refuses_a_response_for_another_instrument(self):
        wrong = body("KO", "0.9", instrument_id=IDS["C"])
        with self.assertRaisesRegex(seeds.SeedError, "KO: response is for instrument"):
            seeds.prepare(fetcher(GOOD, KO=wrong), IDS, NOW)

    def test_refuses_a_response_with_another_cusip(self):
        wrong = body("KO", "0.9", cusip="14913UBF6")
        with self.assertRaisesRegex(seeds.SeedError, "KO: response cusip"):
            seeds.prepare(fetcher(GOOD, KO=wrong), IDS, NOW)

    def test_refuses_a_null_nav(self):
        with self.assertRaisesRegex(seeds.SeedError, "KO: current.nav is null"):
            seeds.prepare(fetcher(dict(GOOD, KO=None)), IDS, NOW)

    def test_refuses_malformed_or_non_positive_nav(self):
        for raw in ["abc", "NaN", "Infinity", "0", "-0.5", "1e9"]:
            with self.assertRaises(seeds.SeedError, msg=raw):
                seeds.prepare(fetcher(dict(GOOD, KO=raw)), IDS, NOW)

    def test_refuses_a_stale_quote_but_accepts_the_limit(self):
        stale = body("KO", "0.9", as_of=NOW - seeds.MAX_AGE_SECS - 1)
        with self.assertRaisesRegex(seeds.SeedError, "KO: market quote is 1801s old"):
            seeds.prepare(fetcher(GOOD, KO=stale), IDS, NOW)
        edge = body("KO", "0.9", as_of=NOW - seeds.MAX_AGE_SECS)
        self.assertEqual(seeds.prepare(fetcher(GOOD, KO=edge), IDS, NOW)["NAV_MARKET_8DP_KO"], "90000000")

    def test_refuses_a_quote_from_the_future(self):
        future = body("KO", "0.9", as_of=NOW + 1)
        with self.assertRaisesRegex(seeds.SeedError, "in the future"):
            seeds.prepare(fetcher(GOOD, KO=future), IDS, NOW)

    def test_refuses_a_missing_or_zoneless_quote_time(self):
        for raw in [None, "", "yesterday", "2026-09-23T09:52:48"]:
            with self.assertRaises(seeds.SeedError, msg=str(raw)):
                seeds.prepare(fetcher(GOOD, KO=body("KO", "0.9", as_of=raw)), IDS, NOW)

    def test_refuses_a_bad_instrument_id_without_fetching(self):
        fetched = []
        good = fetcher(GOOD)

        def record(instrument_id):
            fetched.append(instrument_id)
            return good(instrument_id)

        with self.assertRaisesRegex(seeds.SeedError, "CAT: NAV_INSTRUMENT_ID_CAT is not a UUID"):
            seeds.prepare(record, dict(IDS, CAT="not-a-uuid"), NOW)
        self.assertNotIn("not-a-uuid", fetched)

    def test_reports_every_failing_series_and_returns_no_partial_exports(self):
        stale = body("C", "1.0", as_of=NOW - 4000)
        with self.assertRaises(seeds.SeedError) as ctx:
            seeds.prepare(fetcher(dict(GOOD, KO=None), C=stale), IDS, NOW)
        self.assertIn("C: market quote is 4000s old", str(ctx.exception))
        self.assertIn("KO: current.nav is null", str(ctx.exception))

    def test_series_table_matches_the_recipe_bonds(self):
        source = pathlib.Path(__file__).with_name("BscKmsStack.s.sol").read_text()
        bonds = re.findall(r'Bond\("[^"]*", "(\w+)", "(\w+)", \d[\d_]*, "(\w+)"\)', source)
        self.assertEqual(
            {tag: {"cusip": cusip, "isin": isin} for cusip, isin, tag in bonds}, seeds.SERIES
        )

    def test_plain_http_is_refused_except_for_a_local_gateway(self):
        with self.assertRaises(seeds.SeedError):
            seeds.http_fetch("http://gateway.example", "t")
        seeds.http_fetch("https://gateway.example", "t")
        seeds.http_fetch("http://127.0.0.1:8080", "t")


if __name__ == "__main__":
    unittest.main()
