"""Reporting helpers for ShopLite.

Every function takes *order dictionaries* — the shape produced by
``shoplite.orders.Order.as_dict()``:

    {"order_id": "ORD-1", "customer_id": "C-1", "status": "paid",
     "created_at": datetime(...), "total_cents": 1234, "region": "north",
     "lines": [{"sku": "SKU-1", "quantity": 2, "unit_price_cents": 617}]}

The module is deliberately flat: one function per report, each returning
plain data so the back office can render it however it likes.
"""
from __future__ import annotations

from dataclasses import dataclass
from datetime import date, datetime

REVENUE_STATUSES = ("paid", "shipped")
DEAD_STATUSES = ("cancelled", "refunded")
REGIONS = (
    "north", "south", "east", "west", "central", "alpine", "coastal",
    "delta", "highland", "island", "lakeside", "metro", "capitol",
    "oasis", "prairie", "riverland", "steppe", "summit", "valley",
    "harbor", "forest", "bay", "canyon", "glacier",
)
CHANNELS = ("web", "app", "phone", "store", "partner")


@dataclass
class SummaryRow:
    """Orders and revenue of one slice of the order list."""

    label: str
    orders: int
    revenue_cents: int
    average_cents: float


def _is_revenue(order: dict) -> bool:
    return order.get("status") in REVENUE_STATUSES


def _is_dead(order: dict) -> bool:
    return order.get("status") in DEAD_STATUSES


def _revenue(order: dict) -> int:
    return order["total_cents"] if _is_revenue(order) else 0


def _created(order: dict) -> datetime:
    return order["created_at"]


def average_order_value(orders) -> float:
    """Mean total of the revenue orders; ``0.0`` when there are none."""
    totals = [o["total_cents"] for o in orders if _is_revenue(o)]
    return sum(totals) / len(totals) if totals else 0.0


def _summary(label: str, rows) -> SummaryRow:
    return SummaryRow(
        label=label,
        orders=len(rows),
        revenue_cents=sum(_revenue(o) for o in rows),
        average_cents=average_order_value(rows),
    )


def daily_totals(orders, day: date) -> SummaryRow:
    """Orders and revenue of one calendar day."""
    return _summary(day.isoformat(), [o for o in orders if _created(o).date() == day])


def totals_by_status(orders) -> dict:
    """Order count per status (only statuses that occur are keys)."""
    counts: dict = {}
    for order in orders:
        counts[order["status"]] = counts.get(order["status"], 0) + 1
    return counts


def totals_by_region(orders) -> dict:
    """Revenue per region; cancelled and refunded orders do not count."""
    totals: dict = {}
    for order in orders:
        if _is_revenue(order):
            totals[order["region"]] = totals.get(order["region"], 0) + order["total_cents"]
    return totals


def top_status(orders) -> str:
    """The most frequent status (alphabetically first on ties)."""
    counts = totals_by_status(orders)
    if not counts:
        return "none"
    return max(sorted(counts), key=lambda status: counts[status])


def percentile(values, pct: float) -> float:
    """Linear-interpolated percentile (``pct`` in 0..100) of ``values``."""
    if not values:
        return 0.0
    ordered = sorted(values)
    if len(ordered) == 1:
        return float(ordered[0])
    rank = (len(ordered) - 1) * pct / 100.0
    low = int(rank)
    high = min(low + 1, len(ordered) - 1)
    fraction = rank - low
    return ordered[low] + (ordered[high] - ordered[low]) * fraction


def median(values) -> float:
    """The 50th percentile."""
    return percentile(values, 50)


def _month_revenue(orders, year: int, month: int) -> int:
    return sum(
        _revenue(o)
        for o in orders
        if _created(o).year == year and _created(o).month == month
    )


def _previous_month(year: int, month: int) -> tuple:
    return (year, month - 1) if month > 1 else (year - 1, 12)


def month_over_month(orders, year: int, month: int) -> float:
    """Revenue growth factor against the previous month (``1.0`` = flat)."""
    current = _month_revenue(orders, year, month)
    previous = _month_revenue(orders, *_previous_month(year, month))
    if previous == 0:
        return 1.0 if current == 0 else float("inf")
    return current / previous


# ------------------------------------------------------------------ months
