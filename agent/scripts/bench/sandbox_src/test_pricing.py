import unittest
from datetime import datetime, timedelta, timezone

from shoplite.pricing import (
    PriceBook,
    apply_time_bound,
    bulk_discount_rate,
    bulk_price,
    format_money,
    gross_from_net,
    net_from_gross,
    parse_money,
    price_for_quantity,
    round_half_up,
    tax_cents,
    tax_rate_for,
)


class RoundingTests(unittest.TestCase):
    def test_round_half_up_rounds_away_from_zero(self):
        self.assertEqual(round_half_up(2.5), 3)
        self.assertEqual(round_half_up(3.5), 4)
        self.assertEqual(round_half_up(-2.5), -3)
        self.assertEqual(round_half_up(2.4), 2)


class TimeBoundTests(unittest.TestCase):
    def setUp(self):
        self.start = datetime(2025, 4, 1, tzinfo=timezone.utc)
        self.end = self.start + timedelta(days=7)
        self.at = self.start + timedelta(days=3)

    def test_inside_window_returns_promo_price(self):
        self.assertEqual(apply_time_bound(1000, self.at, self.start, self.end, 800), 800)

    def test_before_start_returns_base_price(self):
        before = self.start - timedelta(seconds=1)
        self.assertEqual(apply_time_bound(1000, before, self.start, self.end, 800), 1000)

    def test_start_is_inclusive(self):
        self.assertEqual(apply_time_bound(1000, self.start, self.start, self.end, 800), 800)

    def test_end_is_exclusive(self):
        self.assertEqual(apply_time_bound(1000, self.end, self.start, self.end, 800), 1000)

    def test_open_ended_window(self):
        after = self.end + timedelta(days=30)
        self.assertEqual(apply_time_bound(1000, after, self.start, None, 800), 800)

    def test_without_promo_price_returns_base(self):
        self.assertEqual(apply_time_bound(1000, self.at, self.start, self.end, None), 1000)


class PriceBookTests(unittest.TestCase):
    def setUp(self):
        self.book = PriceBook()
        self.book.set_base("SKU-1", 1000)
        self.book.set_base("SKU-2", 500)
        start = datetime(2025, 6, 1, tzinfo=timezone.utc)
        self.book.add_promo("SKU-1", start, start + timedelta(days=1), 900)

    def test_price_for_follows_the_window(self):
        inside = datetime(2025, 6, 1, 12, 0, tzinfo=timezone.utc)
        outside = datetime(2025, 7, 1, tzinfo=timezone.utc)
        self.assertEqual(self.book.price_for("SKU-1", inside), 900)
        self.assertEqual(self.book.price_for("SKU-1", outside), 1000)
        self.assertTrue(self.book.is_on_promo("SKU-1", inside))
        self.assertFalse(self.book.is_on_promo("SKU-2", inside))

    def test_promo_cannot_exceed_base_price(self):
        with self.assertRaises(ValueError):
            self.book.add_promo("SKU-2", datetime(2025, 6, 1, tzinfo=timezone.utc), None, 600)

    def test_negative_base_price_is_rejected(self):
        with self.assertRaises(ValueError):
            self.book.set_base("SKU-3", -1)


class BulkTests(unittest.TestCase):
    def test_tiers(self):
        self.assertEqual(bulk_discount_rate(1), 0.0)
        self.assertEqual(bulk_discount_rate(50), 0.05)
        self.assertEqual(bulk_discount_rate(100), 0.10)
        self.assertEqual(bulk_discount_rate(250), 0.15)

    def test_bulk_price_rounds_half_up(self):
        self.assertEqual(bulk_price(999, 100), 899)  # 899.1 -> 899
        self.assertEqual(bulk_price(990, 10), 990)

    def test_price_for_quantity(self):
        book = PriceBook()
        book.set_base("SKU-1", 1000)
        at = datetime(2025, 6, 1, tzinfo=timezone.utc)
        self.assertEqual(price_for_quantity(book, "SKU-1", 100, at), 90000)


class TaxTests(unittest.TestCase):
    def test_region_rates(self):
        self.assertEqual(tax_rate_for("south"), 0.07)
        self.assertEqual(tax_rate_for("NORTH"), 0.19)
        self.assertEqual(tax_rate_for("nowhere"), 0.19)
        self.assertEqual(tax_rate_for(None), 0.19)

    def test_tax_cents_round_half_up(self):
        self.assertEqual(tax_cents(900, "unknown"), 171)   # 171.0
        self.assertEqual(tax_cents(950, "unknown"), 181)   # 180.5 -> 181
        self.assertEqual(tax_cents(1000, "south"), 70)

    def test_gross_and_net(self):
        self.assertEqual(gross_from_net(1000, "unknown"), 1190)
        self.assertEqual(net_from_gross(1190, "unknown"), 1000)


class MoneyFormatTests(unittest.TestCase):
    def test_format_money(self):
        self.assertEqual(format_money(12345), "123.45 EUR")
        self.assertEqual(format_money(5, "USD"), "0.05 USD")
        self.assertEqual(format_money(123456789), "1,234,567.89 EUR")
        self.assertEqual(format_money(-250), "-2.50 EUR")

    def test_parse_money(self):
        self.assertEqual(parse_money("123.45 EUR"), 12345)
        self.assertEqual(parse_money("1,234,567.89 EUR"), 123456789)
        self.assertEqual(parse_money("7"), 700)
        self.assertIsNone(parse_money("cheap"))


if __name__ == "__main__":
    unittest.main()
