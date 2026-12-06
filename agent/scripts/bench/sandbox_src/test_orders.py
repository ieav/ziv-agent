import os
import tempfile
import unittest
from datetime import datetime, timezone

from shoplite.orders import (
    RowProblem,
    canonical_region,
    canonical_status,
    compare_exports,
    dedupe_rows,
    import_directory,
    read_csv_rows,
    rename_legacy_fields,
    rows_from_json,
    rows_to_json,
    validate_row,
    validate_rows,
    write_csv_rows,
    Order,
    merge_order_fragments,
    normalize_sku,
    normalize_status,
    orders_by_customer,
    parse_orders,
    parse_timestamp,
    revenue_by_region,
    revenue_cents,
    top_customers,
)


def make_row(order_id="ORD-1", customer="C-1", status="paid", created="2025-03-01T10:00:00", lines=None, region="north"):
    return {
        "order_id": order_id,
        "customer_id": customer,
        "status": status,
        "created_at": created,
        "region": region,
        "lines": lines if lines is not None else [{"sku": "SKU-1", "quantity": 2, "unit_price_cents": 500}],
    }


class ParseOrdersTests(unittest.TestCase):
    def test_parse_orders_basic(self):
        (order,) = parse_orders([make_row()])
        self.assertEqual(order.order_id, "ORD-1")
        self.assertEqual(order.customer_id, "C-1")
        self.assertEqual(order.status, "paid")
        self.assertEqual(order.created_at.year, 2025)
        self.assertEqual(order.region, "north")
        self.assertEqual(order.total_cents, 1000)
        self.assertTrue(order.is_revenue)

    def test_duplicate_ids_first_wins(self):
        orders = parse_orders([make_row("ORD-1", customer="C-1"), make_row("ORD-1", customer="C-2")])
        self.assertEqual(len(orders), 1)
        self.assertEqual(orders[0].customer_id, "C-1")

    def test_invalid_rows_are_skipped(self):
        rows = [
            {"customer_id": "C-1", "status": "paid", "created_at": "2025-03-01"},
            make_row("ORD-2", status="weird"),
            make_row("ORD-3", created="not a date"),
        ]
        self.assertEqual(parse_orders(rows), [])

    def test_lines_are_sorted_by_sku(self):
        row = make_row(
            lines=[
                {"sku": "SKU-9", "quantity": 1, "unit_price_cents": 100},
                {"sku": "SKU-2", "quantity": 1, "unit_price_cents": 100},
            ]
        )
        (order,) = parse_orders([row])
        self.assertEqual([line.sku for line in order.lines], ["SKU-2", "SKU-9"])

    def test_string_quantities_and_prices_are_accepted(self):
        row = make_row(lines=[{"sku": "sku a", "quantity": "3", "unit_price_cents": "250"}])
        (order,) = parse_orders([row])
        self.assertEqual(order.lines[0].sku, "SKUA")
        self.assertEqual(order.lines[0].quantity, 3)
        self.assertEqual(order.total_cents, 750)

    def test_unusable_lines_are_dropped(self):
        row = make_row(
            lines=[
                {"sku": "", "quantity": 1, "unit_price_cents": 100},
                {"sku": "SKU-1", "quantity": 0, "unit_price_cents": 100},
                {"sku": "SKU-2", "quantity": 1, "unit_price_cents": "free"},
                {"sku": "SKU-3", "quantity": 1, "unit_price_cents": 100},
            ]
        )
        (order,) = parse_orders([row])
        self.assertEqual([line.sku for line in order.lines], ["SKU-3"])

    def test_as_dict_shape(self):
        (order,) = parse_orders([make_row()])
        data = order.as_dict()
        self.assertEqual(data["order_id"], "ORD-1")
        self.assertEqual(data["total_cents"], 1000)
        self.assertEqual(data["lines"][0]["sku"], "SKU-1")


class NormalizationTests(unittest.TestCase):
    def test_normalize_status(self):
        self.assertEqual(normalize_status(" Paid "), "paid")
        self.assertIsNone(normalize_status("returned"))
        self.assertIsNone(normalize_status(None))

    def test_normalize_sku(self):
        self.assertEqual(normalize_sku(" sku-1 "), "SKU-1")
        self.assertEqual(normalize_sku("sku a"), "SKUA")
        self.assertIsNone(normalize_sku("sku#1"))
        self.assertIsNone(normalize_sku("   "))

    def test_parse_timestamp_treats_naive_as_utc(self):
        parsed = parse_timestamp("2025-03-01 10:00:00")
        self.assertEqual(parsed.tzinfo, timezone.utc)
        zoned = parse_timestamp("2025-03-01T10:00:00+02:00")
        self.assertEqual(zoned.utcoffset().total_seconds(), 7200)
        self.assertIsNone(parse_timestamp("yesterday"))


class QueryTests(unittest.TestCase):
    def setUp(self):
        self.orders = parse_orders(
            [
                make_row("ORD-1", customer="C-1", status="paid", lines=[{"sku": "SKU-1", "quantity": 1, "unit_price_cents": 300}], region="north"),
                make_row("ORD-2", customer="C-1", status="cancelled", lines=[{"sku": "SKU-1", "quantity": 1, "unit_price_cents": 900}], region="north"),
                make_row("ORD-3", customer="C-2", status="shipped", lines=[{"sku": "SKU-2", "quantity": 2, "unit_price_cents": 400}], region="south"),
                make_row("ORD-4", customer="C-3", status="pending", lines=[{"sku": "SKU-3", "quantity": 1, "unit_price_cents": 100}], region="east"),
                make_row("ORD-5", customer="C-2", status="paid", lines=[{"sku": "SKU-1", "quantity": 1, "unit_price_cents": 100}], region="south"),
            ]
        )

    def test_orders_by_customer(self):
        grouped = orders_by_customer(self.orders)
        self.assertEqual(sorted(grouped), ["C-1", "C-2", "C-3"])
        self.assertEqual(len(grouped["C-2"]), 2)

    def test_revenue_cents_ignores_non_revenue(self):
        self.assertEqual(revenue_cents(self.orders), 300 + 800 + 100)

    def test_revenue_by_region(self):
        self.assertEqual(revenue_by_region(self.orders), {"north": 300, "south": 900})

    def test_top_customers_richest_first(self):
        self.assertEqual(top_customers(self.orders), [("C-2", 900), ("C-1", 300)])

    def test_filter_by_period_is_end_exclusive(self):
        from shoplite.orders import filter_by_period

        start = datetime(2025, 3, 1, tzinfo=timezone.utc)
        end = datetime(2025, 3, 2, tzinfo=timezone.utc)
        self.assertEqual(len(filter_by_period(self.orders, start, end)), 5)
        self.assertEqual(filter_by_period(self.orders, start, start), [])


class ImportExportTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.rows = [
            make_row("ORD-1", lines=[{"sku": "SKU-1", "quantity": 2, "unit_price_cents": 500}]),
            make_row("ORD-2", status="pending", created="2025-03-02 08:30:00"),
        ]

    def test_csv_round_trip(self):
        path = os.path.join(self.tmp.name, "export.csv")
        self.assertEqual(write_csv_rows(self.rows, path), 2)
        loaded = read_csv_rows(path)
        self.assertEqual(len(loaded), 2)
        self.assertEqual(loaded[0]["order_id"], "ORD-1")
        self.assertEqual(loaded[0]["lines"][0]["quantity"], 2)
        self.assertEqual([o.order_id for o in parse_orders(loaded)], ["ORD-1", "ORD-2"])

    def test_json_round_trip(self):
        path = os.path.join(self.tmp.name, "export.json")
        rows_to_json(self.rows, path)
        self.assertEqual(rows_from_json(path), self.rows)

    def test_rows_from_json_rejects_non_list(self):
        path = os.path.join(self.tmp.name, "bad.json")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write('{"rows": []}')
        with self.assertRaises(ValueError):
            rows_from_json(path)

    def test_import_directory_merges_fragments(self):
        write_csv_rows([self.rows[0]], os.path.join(self.tmp.name, "a.csv"))
        split = make_row("ORD-1", lines=[{"sku": "SKU-2", "quantity": 1, "unit_price_cents": 300}])
        write_csv_rows([split, self.rows[1]], os.path.join(self.tmp.name, "b.csv"))
        orders = import_directory(self.tmp.name)
        self.assertEqual([o.order_id for o in orders], ["ORD-1", "ORD-2"])
        self.assertEqual([line.sku for line in orders[0].lines], ["SKU-1", "SKU-2"])


class ComparisonTests(unittest.TestCase):
    def test_dedupe_rows_keeps_first_copy(self):
        rows = [make_row("ORD-1"), make_row("ORD-1"), make_row("ORD-2")]
        self.assertEqual([r["order_id"] for r in dedupe_rows(rows)], ["ORD-1", "ORD-2"])

    def test_compare_exports(self):
        before = [make_row("ORD-1"), make_row("ORD-2", status="paid"), make_row("ORD-3")]
        after = [make_row("ORD-2", status="cancelled"), make_row("ORD-3"), make_row("ORD-4")]
        self.assertEqual(compare_exports(before, after), {"added": ["ORD-4"], "removed": ["ORD-1"], "changed": ["ORD-2"]})


class ValidationTests(unittest.TestCase):
    def test_validate_row_reports_every_problem(self):
        row = {"order_id": "ORD-1", "status": "lost", "created_at": "soon", "lines": [{"sku": "?"}, "junk"]}
        problems = validate_row(row)
        self.assertEqual([p.field for p in problems], ["status", "created_at", "lines", "lines"])

    def test_validate_rows_skips_clean_rows(self):
        report = validate_rows([make_row("ORD-1"), make_row("ORD-2", status="nope")])
        self.assertEqual(list(report), ["ORD-2"])
        self.assertEqual(report["ORD-2"][0].message, "unknown status 'nope'")


class AliasTests(unittest.TestCase):
    def test_canonical_status_aliases(self):
        self.assertEqual(canonical_status("Completed"), "paid")
        self.assertEqual(canonical_status(" canceled "), "cancelled")
        self.assertEqual(canonical_status("pending"), "pending")
        self.assertIsNone(canonical_status("lost"))

    def test_canonical_region_aliases(self):
        self.assertEqual(canonical_region("N"), "north")
        self.assertEqual(canonical_region("South Region"), "south")
        self.assertEqual(canonical_region("Bay"), "bay")
        self.assertEqual(canonical_region(None), "unknown")

    def test_parse_orders_accepts_aliases(self):
        (order,) = parse_orders([make_row(status="completed", region="N")])
        self.assertEqual((order.status, order.region), ("paid", "north"))

    def test_rename_legacy_fields(self):
        legacy = [{"orderno": "ORD-1", "cust": "C-1", "state": "sent", "order_date": "2025-03-01", "items": []}]
        (order,) = parse_orders(rename_legacy_fields(legacy))
        self.assertEqual((order.order_id, order.customer_id, order.status), ("ORD-1", "C-1", "shipped"))
        self.assertEqual(order.created_at.year, 2025)


class MergeFragmentsTests(unittest.TestCase):
    def test_lines_of_split_orders_are_reattached(self):
        first = [make_row("ORD-1", lines=[{"sku": "SKU-1", "quantity": 1, "unit_price_cents": 100}])]
        second = [
            make_row("ORD-1", lines=[{"sku": "SKU-2", "quantity": 1, "unit_price_cents": 200}]),
            make_row("ORD-2", lines=[{"sku": "SKU-3", "quantity": 1, "unit_price_cents": 300}]),
        ]
        orders = merge_order_fragments([first, second])
        self.assertEqual([o.order_id for o in orders], ["ORD-1", "ORD-2"])
        self.assertEqual([line.sku for line in orders[0].lines], ["SKU-1", "SKU-2"])
        self.assertEqual(orders[0].total_cents, 300)


if __name__ == "__main__":
    unittest.main()
