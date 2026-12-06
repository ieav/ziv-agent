"""Pricing rules for ShopLite.

Everything works on integer cents.  The helpers here cover time-bound
promotional prices, bulk discounts, tax and the display formatting used on
the receipts.
"""
from __future__ import annotations

import math
import re
from dataclasses import dataclass, field
from datetime import datetime

DEFAULT_TAX_RATE = 0.19
REGION_TAX_RATES = {
    "north": 0.19,
    "south": 0.07,
    "east": 0.21,
    "west": 0.19,
    "central": 0.20,
    "unknown": DEFAULT_TAX_RATE,
}
CURRENCY_SYMBOLS = {"EUR": "€", "USD": "$", "GBP": "£"}

# (minimum quantity, discount fraction) — the highest matching tier wins
BULK_TIERS = ((50, 0.05), (100, 0.10), (250, 0.15))


def round_half_up(value: float) -> int:
    """Round half away from zero: receipts never use banker's rounding."""
    if value >= 0:
        return int(math.floor(value + 0.5))
    return -int(math.floor(-value + 0.5))


def apply_time_bound(base_price_cents, at, starts_at=None, ends_at=None, promo_price_cents=None):
    """Return the promotional price when ``at`` lies inside the window.

    The window is ``starts_at <= at < ends_at``: it starts inclusive and
    ends exclusive, so a promotion ending at midnight is already over at
    midnight sharp.  A missing bound opens the window on that side (no
    ``starts_at`` means "from the beginning", no ``ends_at`` means "open
    ended").  Without a promotional price the base price is returned.
    """
    if promo_price_cents is None:
        return base_price_cents
    if starts_at is not None and at < starts_at:
        return base_price_cents
    if ends_at is not None and at >= ends_at:
        return base_price_cents
    return promo_price_cents


@dataclass
class PriceBook:
    """SKU price list with optional promotional windows."""

    base: dict = field(default_factory=dict)
    promos: dict = field(default_factory=dict)

    def set_base(self, sku: str, price_cents: int) -> None:
        if price_cents < 0:
            raise ValueError("price cannot be negative")
        self.base[sku] = price_cents

    def add_promo(self, sku: str, starts_at: datetime, ends_at, promo_price_cents: int) -> None:
        if sku not in self.base:
            raise KeyError(sku)
        if promo_price_cents > self.base[sku]:
            raise ValueError("a promotion cannot be more expensive than the base price")
        self.promos[sku] = (starts_at, ends_at, promo_price_cents)

    def price_for(self, sku: str, at: datetime) -> int:
        """Price of ``sku`` at ``at`` (base price when no promotion applies)."""
        base = self.base[sku]
        promo = self.promos.get(sku)
        if promo is None:
            return base
        starts_at, ends_at, promo_price = promo
        return apply_time_bound(base, at, starts_at, ends_at, promo_price)

    def is_on_promo(self, sku: str, at: datetime) -> bool:
        return self.price_for(sku, at) != self.base[sku]


def bulk_discount_rate(quantity: int) -> float:
    """Discount fraction for buying ``quantity`` of one SKU."""
    rate = 0.0
    for minimum, fraction in BULK_TIERS:
        if quantity >= minimum:
            rate = fraction
    return rate


def bulk_price(unit_price_cents: int, quantity: int) -> int:
    """Unit price after the bulk discount, rounded half up to cents."""
    return round_half_up(unit_price_cents * (1.0 - bulk_discount_rate(quantity)))


def price_for_quantity(book: PriceBook, sku: str, quantity: int, at: datetime) -> int:
    """Line total: time-bound unit price times quantity, bulk discount applied."""
    unit = book.price_for(sku, at)
    return bulk_price(unit, quantity) * quantity


def tax_rate_for(region) -> float:
    """Tax rate of ``region``; unknown regions use the default rate."""
    return REGION_TAX_RATES.get(normalize_region_key(region), DEFAULT_TAX_RATE)


def normalize_region_key(region) -> str:
    if region is None:
        return "unknown"
    return str(region).strip().lower() or "unknown"


def tax_cents(net_cents: int, region="unknown") -> int:
    """Tax on a net amount."""
    return round_half_up(net_cents * tax_rate_for(region))


def gross_from_net(net_cents: int, region="unknown") -> int:
    """Net plus tax."""
    return net_cents + tax_cents(net_cents, region)


def net_from_gross(gross_cents: int, region="unknown") -> int:
    """Net part of a gross amount (tax included)."""
    rate = tax_rate_for(region)
    return round_half_up(gross_cents / (1.0 + rate))


def format_money(cents: int, currency: str = "EUR") -> str:
    """``12345`` -> ``"123.45 EUR"`` (two decimals, thousands separated)."""
    sign = "-" if cents < 0 else ""
    units, rem = divmod(abs(int(cents)), 100)
    return f"{sign}{units:,}.{rem:02d} {currency}"


def parse_money(text) -> int | None:
    """Inverse of :func:`format_money`; ``None`` when ``text`` is not money."""
    if text is None:
        return None
    cleaned = str(text).strip().replace(" ", "").replace(",", "")
    cleaned = re.sub(r"[A-Za-z]+$", "", cleaned)
    parts = cleaned.split(".")
    if not 1 <= len(parts) <= 2 or not all(p.isdigit() for p in parts) or not parts[0]:
        return None
    units = int(parts[0])
    cents = int((parts[1] + "00")[:2]) if len(parts) == 2 else 0
    return units * 100 + cents


def discount_cents(amount_cents: int, fraction: float) -> int:
    """Discount part of ``amount_cents`` (rounded half up)."""
    return round_half_up(amount_cents * fraction)
