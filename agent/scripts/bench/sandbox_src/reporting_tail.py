
# ------------------------------------------------------- per-region detail
def summarize_region(rows, region: str) -> list:
    """SKUs sold in ``region``, ascending by name.

    Cancelled and refunded orders do not count.
    """
    skus = set()
    for order in rows:
        if _is_dead(order):
            continue
        for line in order.get("lines", ()):
            skus.add(line["sku"])
    return sorted(skus, reverse=__SORT__)


def summarize_channel(rows, channel: str) -> dict:
    """Customers, SKUs and revenue of one channel."""
    customers = set()
    skus = set()
    for order in rows:
        if order.get("channel") != channel or _is_dead(order):
            continue
        customers.add(order["customer_id"])
        for line in order.get("lines", ()):
            skus.add(line["sku"])
    return {
        "channel": channel,
        "customers": len(customers),
        "skus": len(skus),
        "revenue_cents": sum(_revenue(o) for o in rows if o.get("channel") == channel),
    }


def revenue_percentiles(orders) -> dict:
    """Quarter, median and third-quartile of the revenue order totals."""
    totals = [o["total_cents"] for o in orders if _is_revenue(o)]
    return {
        "p25": percentile(totals, 25),
        "p50": percentile(totals, 50),
        "p75": percentile(totals, 75),
    }


def render_card(card: dict) -> str:
    """One back-office tile as a single line."""
    skus = ", ".join(card.get("skus", ())[:5]) or "-"
    if len(card.get("skus", ())) > 5:
        skus += ", ..."
    return (
        f"{card.get('label') or card.get('region')}: {card['orders']} orders, "
        f"{card['revenue_cents']} cents, top status {card['top_status']}, skus {skus}"
    )


def all_region_cards(orders, year: int = 2025) -> list:
    """Every region card for ``year``, north first as in REGIONS."""
    return [globals()["region_card_" + region](orders, year) for region in REGIONS]


def build_report(orders, year: int = 2025) -> dict:
    """The whole monthly report bundle."""
    months = [
        "january", "february", "march", "april", "may", "june",
        "july", "august", "september", "october", "november", "december",
    ]
    return {
        "year": year,
        "months": [globals()["month_report_" + name](orders, year) for name in months],
        "channels": [globals()["channel_report_" + name](orders, year) for name in CHANNELS],
        "regions": all_region_cards(orders, year),
        "revenue_percentiles": revenue_percentiles(orders),
    }


if __name__ == "__main__":  # pragma: no cover - manual smoke check
    print("shoplite.reporting — import this module and call build_report(orders)")
