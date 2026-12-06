"""Timing harness for shoplite.orders.parse_orders (10 000 rows).

Exit code 0 when the parse stays under the target, 1 otherwise.
"""
import random
import time
from datetime import datetime, timedelta

from shoplite.orders import parse_orders

ROWS = 10_000
TARGET_SECONDS = 0.2
REGIONS = ("north", "south", "east", "west", "central", "unknown")
STATUSES = ("pending", "paid", "shipped", "cancelled", "refunded")


def make_rows(n=ROWS, seed=7):
    """A deterministic export: every fifth row duplicates an earlier order id."""
    rng = random.Random(seed)
    base = datetime(2025, 1, 1)
    rows = []
    for _ in range(n):
        order_id = "ORD-{:06d}".format(rng.randrange(n * 4 // 5))
        rows.append(
            {
                "order_id": order_id,
                "customer_id": "C-{:04d}".format(rng.randrange(500)),
                "status": rng.choice(STATUSES),
                "created_at": (base + timedelta(minutes=rng.randrange(500_000))).isoformat(),
                "region": rng.choice(REGIONS),
                "lines": [
                    {
                        "sku": "SKU-{:03d}".format(rng.randrange(200)),
                        "quantity": rng.randrange(1, 4),
                        "unit_price_cents": rng.randrange(199, 9900),
                    }
                    for _ in range(rng.randrange(1, 4))
                ],
            }
        )
    return rows


def main() -> int:
    rows = make_rows()
    start = time.perf_counter()
    orders = parse_orders(rows)
    elapsed = time.perf_counter() - start
    print("parse_orders: {} orders from {} rows in {:.3f}s (target < {}s)".format(
        len(orders), len(rows), elapsed, TARGET_SECONDS))
    return 0 if elapsed < TARGET_SECONDS else 1


if __name__ == "__main__":
    raise SystemExit(main())
