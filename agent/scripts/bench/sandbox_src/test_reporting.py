import unittest
from datetime import datetime, timezone

from shoplite.reporting import (
    average_order_value,
    build_report,
    channel_report_web,
    daily_totals,
    median,
    month_over_month,
    month_report_february,
    percentile,
    region_card_north,
    region_card_south,
    summarize_region,
    totals_by_region,
    totals_by_status,
    top_status,
)


def make_order(order_id, status="paid", total=1000, region="north", created=None, skus=("SKU-1",), channel="web"):
    return {
        "order_id": order_id,
        "customer_id": "C-" + order_id,
        "status": status,
        "created_at": created or datetime(2025, 2, 10, tzinfo=timezone.utc),
        "total_cents": total,
        "region": region,
        "channel": channel,
        "lines": [{"sku": sku, "quantity": 1, "unit_price_cents": total} for sku in skus],
    }


class BasicTests(unittest.TestCase):
    def test_daily_totals(self):
        orders = [
            make_order("A", total=100, created=datetime(2025, 2, 10, 8, tzinfo=timezone.utc)),
            make_order("B", status="cancelled", total=900, created=datetime(2025, 2, 10, 9, tzinfo=timezone.utc)),
            make_order("C", total=300, created=datetime(2025, 2, 11, tzinfo=timezone.utc)),
        ]
        row = daily_totals(orders, orders[0]["created_at"].date())
        self.assertEqual(row.orders, 2)
        self.assertEqual(row.revenue_cents, 100)

    def test_totals_by_status(self):
        orders = [make_order("A"), make_order("B", status="pending"), make_order("C", status="pending")]
        self.assertEqual(totals_by_status(orders), {"paid": 1, "pending": 2})
        self.assertEqual(top_status(orders), "pending")

    def test_average_order_value_ignores_cancelled(self):
        orders = [make_order("A", total=100), make_order("B", status="cancelled", total=900), make_order("C", total=300)]
        self.assertEqual(average_order_value(orders), 200.0)
        self.assertEqual(average_order_value([]), 0.0)

    def test_totals_by_region_only_counts_revenue(self):
        orders = [make_order("A", total=100), make_order("B", status="refunded", total=50), make_order("C", total=40, region="south")]
        self.assertEqual(totals_by_region(orders), {"north": 100, "south": 40})

    def test_percentile_and_median(self):
        self.assertEqual(percentile([], 50), 0.0)
        self.assertEqual(percentile([10], 50), 10.0)
        self.assertEqual(percentile([1, 2, 3, 4], 50), 2.5)
        self.assertEqual(percentile([1, 2, 3, 4], 25), 1.75)
        self.assertEqual(median([5, 1, 3]), 3.0)


class ReportTests(unittest.TestCase):
    def test_month_report_february(self):
        orders = [
            make_order("A", total=100, created=datetime(2025, 2, 1, tzinfo=timezone.utc)),
            make_order("B", total=200, created=datetime(2025, 3, 1, tzinfo=timezone.utc)),
            make_order("C", total=50, created=datetime(2024, 2, 2, tzinfo=timezone.utc)),
        ]
        row = month_report_february(orders, 2025)
        self.assertEqual((row.label, row.orders, row.revenue_cents), ("February 2025", 1, 100))

    def test_month_over_month(self):
        orders = [
            make_order("A", total=100, created=datetime(2025, 1, 5, tzinfo=timezone.utc)),
            make_order("B", total=300, created=datetime(2025, 2, 5, tzinfo=timezone.utc)),
        ]
        self.assertAlmostEqual(month_over_month(orders, 2025, 2), 3.0)

    def test_channel_report_web(self):
        orders = [make_order("A", channel="web"), make_order("B", channel="app")]
        row = channel_report_web(orders)
        self.assertEqual((row.orders, row.revenue_cents), (1, 1000))

    def test_region_cards(self):
        orders = [
            make_order("A", region="north", skus=("SKU-2", "SKU-1")),
            make_order("B", status="cancelled", region="north", skus=("SKU-9",)),
            make_order("C", region="south", skus=("SKU-5",)),
        ]
        north = region_card_north(orders)
        south = region_card_south(orders)
        self.assertEqual((north["orders"], north["revenue_cents"]), (2, 1000))
        self.assertCountEqual(north["skus"], ["SKU-1", "SKU-2"])
        self.assertEqual(south["skus"], ["SKU-5"])

    def test_summarize_region_sorts_skus_ascending(self):
        rows = [make_order("A", skus=("SKU-9", "SKU-2", "SKU-20")), make_order("B", skus=("SKU-1",))]
        self.assertEqual(summarize_region(rows, "north"), ["SKU-1", "SKU-2", "SKU-20", "SKU-9"])

    def test_build_report_covers_every_month_and_region(self):
        report = build_report([make_order("A")], 2025)
        self.assertEqual(len(report["months"]), 12)
        self.assertEqual(len(report["regions"]), 24)
        self.assertEqual(report["regions"][0]["region"], "north")


if __name__ == "__main__":
    unittest.main()
