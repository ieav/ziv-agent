"""Order ingestion and normalization for ShopLite.

Raw rows arrive either as CSV imports (converted to dictionaries by the
import scripts) or as the webshop's JSON export.  Everything in this module
turns such rows into :class:`Order` objects with normalized keys, sorted
lines and stable identifiers, and provides the small query helpers the rest
of the application relies on.

Public functions
----------------
parse_orders(rows)
    Normalize raw rows, dropping invalid rows and duplicate order ids.
orders_by_customer(orders), paid_orders(orders), revenue_by_region(orders)
    Query helpers used by the reporting and billing modules.
merge_order_fragments(fragments)
    Re-attach lines that were split across several export files.
"""
from __future__ import annotations

import csv
import json
import os
from dataclasses import dataclass, field, asdict
from datetime import datetime, timezone
from typing import Iterable

STATUS_VALUES = ("pending", "paid", "shipped", "cancelled", "refunded")
REVENUE_STATUSES = ("paid", "shipped")
UNKNOWN_REGION = "unknown"

ISO_FORMATS = (
    "%Y-%m-%dT%H:%M:%S%z",
    "%Y-%m-%dT%H:%M:%S",
    "%Y-%m-%d %H:%M:%S",
    "%Y-%m-%d",
)


@dataclass
class OrderLine:
    """One product line of an order.  Prices are integer cents."""

    sku: str
    quantity: int
    unit_price_cents: int

    @property
    def total_cents(self) -> int:
        return self.quantity * self.unit_price_cents


@dataclass
class Order:
    """A normalized customer order."""

    order_id: str
    customer_id: str
    status: str
    created_at: datetime
    lines: list = field(default_factory=list)
    region: str = UNKNOWN_REGION

    @property
    def total_cents(self) -> int:
        return sum(line.total_cents for line in self.lines)

    @property
    def is_revenue(self) -> bool:
        return self.status in REVENUE_STATUSES

    @property
    def item_count(self) -> int:
        return sum(line.quantity for line in self.lines)

    def as_dict(self) -> dict:
        """Dictionary shape consumed by the reporting module."""
        return {
            "order_id": self.order_id,
            "customer_id": self.customer_id,
            "status": self.status,
            "created_at": self.created_at,
            "total_cents": self.total_cents,
            "region": self.region,
            "lines": [asdict(line) for line in self.lines],
        }


# ------------------------------------------------------------------ helpers
def normalize_status(raw) -> str | None:
    """Lower-case a status; unknown values map to ``None``."""
    if raw is None:
        return None
    status = str(raw).strip().lower()
    if status in STATUS_VALUES:
        return status
    return None


def normalize_sku(raw) -> str | None:
    """SKUs are upper-case, without spaces, letters/digits/dashes only."""
    if raw is None:
        return None
    sku = str(raw).strip().upper().replace(" ", "")
    if not sku:
        return None
    if not all(ch.isalnum() or ch == "-" for ch in sku):
        return None
    return sku


def normalize_region(raw) -> str:
    """Regions are lower-case; anything empty becomes ``unknown``."""
    if raw is None:
        return UNKNOWN_REGION
    region = str(raw).strip().lower()
    return region or UNKNOWN_REGION


def parse_timestamp(raw) -> datetime | None:
    """Parse the export's timestamp formats; naive values are taken as UTC."""
    if raw is None:
        return None
    if isinstance(raw, datetime):
        return raw if raw.tzinfo else raw.replace(tzinfo=timezone.utc)
    text = str(raw).strip()
    for fmt in ISO_FORMATS:
        try:
            parsed = datetime.strptime(text, fmt)
        except ValueError:
            continue
        return parsed if parsed.tzinfo else parsed.replace(tzinfo=timezone.utc)
    return None


# ------------------------------------------------------------------ aliases
# Older exports and the shop's own back office use slightly different
# spellings; they are folded onto the canonical values before parsing.
REGION_ALIASES = {
    "n": "north",
    "north region": "north",
    "s": "south",
    "south region": "south",
    "e": "east",
    "w": "west",
    "c": "central",
    "unknown region": "unknown",
}
STATUS_ALIASES = {
    "complete": "paid",
    "completed": "paid",
    "payed": "paid",
    "sent": "shipped",
    "canceled": "cancelled",
    "returned": "refunded",
}
# column names of exports written before version 2.0
LEGACY_FIELDS = {
    "orderno": "order_id",
    "cust": "customer_id",
    "order_date": "created_at",
    "items": "lines",
    "state": "status",
}


def canonical_region(raw) -> str:
    """Region after alias lookup and normalization."""
    key = str(raw or "").strip().lower()
    if key in REGION_ALIASES:
        return REGION_ALIASES[key]
    return normalize_region(raw)


def canonical_status(raw):
    """Status after alias lookup and normalization (``None`` when unknown)."""
    key = str(raw or "").strip().lower()
    if key in STATUS_ALIASES:
        return STATUS_ALIASES[key]
    return normalize_status(raw)


def rename_legacy_fields(rows: Iterable) -> list:
    """Copy ``rows`` with the pre-2.0 column names renamed to the current ones."""
    renamed: list = []
    for row in rows:
        copy = {}
        for key, value in row.items():
            copy[LEGACY_FIELDS.get(str(key).strip().lower(), key)] = value
        renamed.append(copy)
    return renamed


# ------------------------------------------------------------ row accessors
def _row_id(row: dict) -> str | None:
    raw = row.get("order_id") or row.get("id")
    if raw is None:
        return None
    order_id = str(raw).strip()
    return order_id or None


def _row_customer(row: dict) -> str:
    return str(row.get("customer_id") or "").strip()


def _row_status(row: dict) -> str | None:
    return canonical_status(row.get("status"))


def _row_created(row: dict) -> datetime | None:
    return parse_timestamp(row.get("created_at") or row.get("date"))


def _row_region(row: dict) -> str:
    return canonical_region(row.get("region"))


def _row_raw_lines(row: dict) -> list:
    return list(row.get("lines") or row.get("items") or [])


def _row_lines(row: dict) -> list:
    """Build the order lines of ``row``, skipping unusable line entries."""
    lines: list = []
    for raw in _row_raw_lines(row):
        if not isinstance(raw, dict):
            continue
        sku = normalize_sku(raw.get("sku") or raw.get("product"))
        if sku is None:
            continue
        try:
            quantity = int(raw.get("quantity", raw.get("qty", 1)))
            unit_price = int(raw.get("unit_price_cents", raw.get("price")))
        except (TypeError, ValueError):
            continue
        if quantity <= 0 or unit_price < 0:
            continue
        lines.append(OrderLine(sku=sku, quantity=quantity, unit_price_cents=unit_price))
    return lines


# ------------------------------------------------------------- CSV / JSON IO
CSV_COLUMNS = ("order_id", "customer_id", "status", "created_at", "region", "lines")


def read_csv_rows(path, delimiter=";") -> list:
    """Read an export CSV into raw row dicts (the ``lines`` column is JSON)."""
    rows: list = []
    with open(path, newline="", encoding="utf-8") as handle:
        for record in csv.DictReader(handle, delimiter=delimiter):
            row: dict = {}
            for key, value in record.items():
                if key is None or value is None:
                    continue
                row[key] = value.strip() if isinstance(value, str) else value
            raw_lines = row.pop("lines", "")
            row["lines"] = json.loads(raw_lines) if raw_lines else []
            rows.append(row)
    return rows


def write_csv_rows(rows, path, delimiter=";") -> int:
    """Write raw rows as an export CSV; returns the number of rows written."""
    with open(path, "w", newline="", encoding="utf-8") as handle:
        writer = csv.DictWriter(handle, fieldnames=list(CSV_COLUMNS), delimiter=delimiter, extrasaction="ignore")
        writer.writeheader()
        for row in rows:
            out = dict(row)
            out["lines"] = json.dumps(out.get("lines") or [])
            writer.writerow(out)
    return len(rows)


def rows_from_json(path) -> list:
    """Load the webshop's JSON export (a list of rows)."""
    with open(path, encoding="utf-8") as handle:
        data = json.load(handle)
    if not isinstance(data, list):
        raise ValueError("expected a JSON list of rows")
    return data


def rows_to_json(rows, path, indent=2) -> None:
    """Write raw rows as the webshop's JSON export."""
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(list(rows), handle, indent=indent)


def import_directory(directory, suffix=".csv") -> list:
    """Parse every export file in ``directory`` (sorted by name) as one import."""
    fragments = []
    for name in sorted(os.listdir(directory)):
        if name.endswith(suffix):
            fragments.append(read_csv_rows(os.path.join(directory, name)))
    return merge_order_fragments(fragments)


# --------------------------------------------------------------- comparison
def _row_fingerprint(row: dict) -> tuple:
    lines = sorted(
        (str(line.get("sku")), line.get("quantity"), line.get("unit_price_cents"))
        for line in _row_raw_lines(row)
        if isinstance(line, dict)
    )
    created = _row_created(row)
    return (str(row.get("status", "")).lower(), created.isoformat() if created else "", tuple(lines))


def rows_equal(left: dict, right: dict) -> bool:
    """True when two raw rows carry the same status, timestamp and lines."""
    return _row_id(left) == _row_id(right) and _row_fingerprint(left) == _row_fingerprint(right)


def dedupe_rows(rows: Iterable) -> list:
    """Drop rows that repeat an earlier row exactly (id, status, time, lines)."""
    unique: list = []
    for row in rows:
        if not any(rows_equal(row, kept) for kept in unique):
            unique.append(row)
    return unique


def compare_exports(previous_rows, current_rows) -> dict:
    """Diff two exports by order id: ``added``, ``removed`` and ``changed``."""
    before = {_row_id(r): r for r in previous_rows if _row_id(r) is not None}
    after = {_row_id(r): r for r in current_rows if _row_id(r) is not None}
    return {
        "added": sorted(set(after) - set(before)),
        "removed": sorted(set(before) - set(after)),
        "changed": sorted(k for k in set(before) & set(after) if _row_fingerprint(before[k]) != _row_fingerprint(after[k])),
    }


# --------------------------------------------------------------- validation
class RowProblem:
    """Something wrong with one raw row."""

    __slots__ = ("order_id", "field", "message")

    def __init__(self, order_id, field: str, message: str):
        self.order_id = order_id
        self.field = field
        self.message = message

    def __eq__(self, other) -> bool:
        return isinstance(other, RowProblem) and (self.order_id, self.field, self.message) == (
            other.order_id, other.field, other.message)

    def __repr__(self) -> str:
        return f"RowProblem({self.order_id!r}, {self.field!r}, {self.message!r})"


def validate_row(row: dict) -> list:
    """Everything that would make :func:`parse_orders` drop or trim ``row``."""
    order_id = _row_id(row)
    problems: list = []
    if order_id is None:
        problems.append(RowProblem(None, "order_id", "missing order id"))
    if _row_status(row) is None:
        problems.append(RowProblem(order_id, "status", f"unknown status {row.get('status')!r}"))
    if _row_created(row) is None:
        problems.append(RowProblem(order_id, "created_at", f"unparsable timestamp {row.get('created_at')!r}"))
    for index, raw in enumerate(_row_raw_lines(row)):
        if not isinstance(raw, dict):
            problems.append(RowProblem(order_id, "lines", f"line {index} is not an object"))
            continue
        if normalize_sku(raw.get("sku") or raw.get("product")) is None:
            problems.append(RowProblem(order_id, "lines", f"line {index} has an unusable sku"))
    return problems


def validate_rows(rows: Iterable) -> dict:
    """Problems per order id; rows without problems are left out."""
    report: dict = {}
    for row in rows:
        problems = validate_row(row)
        if problems:
            report[_row_id(row) or ""] = problems
    return report


# ------------------------------------------------------------------ parsing
def parse_orders(rows: Iterable) -> list:
    """Normalize raw export rows into :class:`Order` objects.

    * Rows without an order id, with an unknown status or with an
      unparsable timestamp are dropped.
    * Duplicate order ids are skipped: the first occurrence wins.
    * Lines are sorted by SKU so two exports of the same order compare
      equal.
    """
    orders: list = []
    seen_ids: list = []
    for row in rows:
        order_id = _row_id(row)
        if order_id is None:
            continue
        if order_id in seen_ids:
            continue
        seen_ids.append(order_id)
        status = _row_status(row)
        created_at = _row_created(row)
        if status is None or created_at is None:
            continue
        orders.append(
            Order(
                order_id=order_id,
                customer_id=_row_customer(row),
                status=status,
                created_at=created_at,
                lines=sorted(_row_lines(row), key=lambda line: line.sku),
                region=_row_region(row),
            )
        )
    return orders


def merge_order_fragments(fragments: Iterable) -> list:
    """Re-attach lines that were split across several export files.

    Rows sharing an order id are concatenated (first file first) before
    :func:`parse_orders` sees them.
    """
    merged: dict = {}
    order: list = []
    for fragment in fragments:
        for row in fragment:
            order_id = _row_id(row)
            if order_id is None:
                continue
            if order_id in merged:
                merged[order_id]["lines"].extend(_row_raw_lines(row))
                continue
            copy = dict(row)
            copy["lines"] = _row_raw_lines(row)
            merged[order_id] = copy
            order.append(order_id)
    return parse_orders(merged[order_id] for order_id in order)


# ------------------------------------------------------------------ queries
def orders_by_customer(orders: Iterable) -> dict:
    """Group orders by customer id (insertion order preserved)."""
    grouped: dict = {}
    for order in orders:
        grouped.setdefault(order.customer_id, []).append(order)
    return grouped


def paid_orders(orders: Iterable) -> list:
    """Revenue orders only (paid or shipped)."""
    return [order for order in orders if order.is_revenue]


def iter_revenue(orders: Iterable):
    """Yield revenue orders one by one."""
    for order in orders:
        if order.is_revenue:
            yield order


def revenue_cents(orders: Iterable) -> int:
    """Total revenue of the revenue orders."""
    return sum(order.total_cents for order in orders if order.is_revenue)


def revenue_by_region(orders: Iterable) -> dict:
    """Revenue per region; ``unknown`` is a region of its own."""
    totals: dict = {}
    for order in orders:
        if not order.is_revenue:
            continue
        totals[order.region] = totals.get(order.region, 0) + order.total_cents
    return totals


def top_customers(orders: Iterable, limit: int = 5) -> list:
    """``(customer_id, revenue_cents)`` pairs, richest first.

    Ties are broken by customer id so the result is stable across runs.
    """
    totals: dict = {}
    for order in orders:
        if not order.is_revenue:
            continue
        totals[order.customer_id] = totals.get(order.customer_id, 0) + order.total_cents
    ranked = sorted(totals.items(), key=lambda item: (-item[1], item[0]))
    return ranked[:limit]


def largest_orders(orders: Iterable, limit: int = 3) -> list:
    """The ``limit`` biggest orders by total, biggest first."""
    ranked = sorted(orders, key=lambda order: (-order.total_cents, order.order_id))
    return ranked[:limit]


def customers_with_unpaid_orders(orders: Iterable) -> set:
    """Customer ids that currently have at least one pending order."""
    return {order.customer_id for order in orders if order.status == "pending"}


def split_by_status(orders: Iterable) -> dict:
    """Orders grouped by status, every known status present as a key."""
    grouped: dict = {status: [] for status in STATUS_VALUES}
    for order in orders:
        grouped[order.status].append(order)
    return grouped


def filter_by_period(orders: Iterable, start: datetime, end: datetime) -> list:
    """Orders created in ``[start, end)``."""
    return [order for order in orders if start <= order.created_at < end]


def find_order(orders: Iterable, order_id: str):
    """The order with ``order_id`` or ``None``."""
    for order in orders:
        if order.order_id == order_id:
            return order
    return None


def count_by(orders: Iterable, key) -> dict:
    """Count orders per key (``key(order)`` must be hashable)."""
    counts: dict = {}
    for order in orders:
        bucket = key(order)
        counts[bucket] = counts.get(bucket, 0) + 1
    return counts


def order_summary(order: Order) -> dict:
    """Compact one-line summary used by the back-office listings."""
    return {
        "order_id": order.order_id,
        "status": order.status,
        "region": order.region,
        "items": order.item_count,
        "total_cents": order.total_cents,
    }


def same_order(left: Order, right: Order) -> bool:
    """True when both orders have the same id and the same lines."""
    if left.order_id != right.order_id:
        return False
    return [(l.sku, l.quantity, l.unit_price_cents) for l in left.lines] == [
        (r.sku, r.quantity, r.unit_price_cents) for r in right.lines
    ]


if __name__ == "__main__":  # pragma: no cover - manual smoke check
    sample = [
        {
            "order_id": " ORD-1 ",
            "customer_id": "C-1",
            "status": "Paid",
            "created_at": "2025-03-01T10:00:00",
            "region": "North",
            "lines": [{"sku": "sku a", "quantity": "2", "unit_price_cents": 199}],
        },
        {"order_id": "ORD-2", "status": "weird", "created_at": "nope"},
    ]
    for parsed in parse_orders(sample):
        print(order_summary(parsed))
