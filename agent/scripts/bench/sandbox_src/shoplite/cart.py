"""Shopping cart for ShopLite.

A cart holds :class:`CartItem` objects keyed by SKU and knows how to turn
its contents into the money summary printed on receipts (subtotal,
promotions, shipping, tax, total).  Checkout hands back the receipt as a
dictionary and empties the cart.
"""
from __future__ import annotations

import json
from dataclasses import dataclass
from datetime import datetime, timezone

from shoplite.pricing import round_half_up, tax_rate_for

FREE_SHIPPING_THRESHOLD_CENTS = 5000
FLAT_SHIPPING_CENTS = 495
PER_KILOGRAM_CENTS = 90
DEFAULT_CURRENCY = "EUR"
GOLD_TIER_POINTS = 500
SILVER_TIER_POINTS = 100


@dataclass
class CartItem:
    """One product line of a cart."""

    sku: str
    quantity: int
    unit_price_cents: int

    @property
    def total_cents(self) -> int:
        return self.quantity * self.unit_price_cents

    def as_dict(self) -> dict:
        return {
            "sku": self.sku,
            "quantity": self.quantity,
            "unit_price_cents": self.unit_price_cents,
            "total_cents": self.total_cents,
        }


@dataclass
class ShippingPolicy:
    """Shipping cost: free above a threshold, otherwise flat plus weight."""

    flat_cents: int = FLAT_SHIPPING_CENTS
    free_threshold_cents: int = FREE_SHIPPING_THRESHOLD_CENTS
    per_kilogram_cents: int = PER_KILOGRAM_CENTS

    def cost(self, subtotal_cents: int, weight_grams: int = 0) -> int:
        if subtotal_cents >= self.free_threshold_cents:
            return 0
        return self.flat_cents + round_half_up(weight_grams / 1000 * self.per_kilogram_cents)


@dataclass
class Promotion:
    """A fixed-amount reduction, for the whole cart or for one SKU."""

    name: str
    amount_cents: int
    sku: str | None = None


class Cart:
    """A customer's shopping cart."""

    def __init__(self, customer_id=None, currency: str = DEFAULT_CURRENCY, shipping_policy=None):
        self.customer_id = customer_id
        self.currency = currency
        self.shipping_policy = shipping_policy or ShippingPolicy()
        self.items: dict = {}
        self.weight_grams = 0
        self.coupon_code = None
        self.promotions: list = []
        self.notes: list = []
        self.gift_wrapped: set = set()
        self.history: list = []
        self.updated_at = datetime.now(timezone.utc)

    # ----------------------------------------------------------- contents
    def add(self, sku: str, unit_price_cents: int, quantity: int = 1) -> CartItem:
        """Add ``quantity`` of ``sku``; the same SKU is merged into one line."""
        if quantity <= 0:
            raise ValueError("quantity must be positive")
        if unit_price_cents < 0:
            raise ValueError("price cannot be negative")
        item = self.items.get(sku)
        if item is None:
            item = CartItem(sku=sku, quantity=0, unit_price_cents=unit_price_cents)
            self.items[sku] = item
        item.quantity += quantity
        item.unit_price_cents = unit_price_cents
        self._record("add", sku, quantity, unit_price_cents)
        self._touch()
        return item

    def remove(self, sku: str) -> None:
        """Drop ``sku`` from the cart; unknown SKUs are ignored."""
        item = self.items.pop(sku, None)
        if item is not None:
            self.gift_wrapped.discard(sku)
            self._record("remove", sku, item.quantity, item.unit_price_cents)
            self._touch()

    def set_quantity(self, sku: str, quantity: int) -> None:
        """Set the quantity of ``sku``; zero or less removes the line."""
        if sku not in self.items:
            raise KeyError(sku)
        if quantity <= 0:
            self.remove(sku)
            return
        item = self.items[sku]
        previous = item.quantity
        item.quantity = quantity
        event = self._record("set", sku, quantity, item.unit_price_cents)
        event["previous"] = previous
        self._touch()

    def clear(self) -> None:
        """Remove every line, promotion and note (the history is kept)."""
        self.items.clear()
        self.weight_grams = 0
        self.coupon_code = None
        self.promotions.clear()
        self.notes.clear()
        self.gift_wrapped.clear()
        self._touch()

    def get(self, sku: str):
        return self.items.get(sku)

    def lines(self) -> list:
        """The lines as dictionaries, sorted by SKU."""
        return [self.items[sku].as_dict() for sku in sorted(self.items)]

    def __len__(self) -> int:
        return len(self.items)

    def __contains__(self, sku: str) -> bool:
        return sku in self.items

    def __iter__(self):
        return iter(self.lines())

    @property
    def item_count(self) -> int:
        """Number of physical items (sum of the quantities)."""
        return sum(item.quantity for item in self.items.values())

    @property
    def is_empty(self) -> bool:
        return not self.items

    def _touch(self) -> None:
        self.updated_at = datetime.now(timezone.utc)

    # ---------------------------------------------------------- promotions
    def apply_promotion(self, name: str, amount_cents: int, sku=None) -> Promotion:
        """Add a fixed-amount reduction (whole cart, or one SKU when ``sku`` is given)."""
        if amount_cents <= 0:
            raise ValueError("promotion amount must be positive")
        promotion = Promotion(name=name, amount_cents=amount_cents, sku=sku)
        self.promotions.append(promotion)
        self._touch()
        return promotion

    def has_promotion(self, name: str) -> bool:
        return any(promotion.name == name for promotion in self.promotions)

    def promotion_cents(self) -> int:
        """Total of the applicable promotions, never more than the subtotal."""
        subtotal = self.subtotal_cents()
        total = 0
        for promotion in self.promotions:
            if promotion.sku is None or promotion.sku in self.items:
                total += promotion.amount_cents
        return min(total, subtotal)

    # -------------------------------------------------------------- loyalty
    def loyalty_points(self) -> int:
        """Points earned by this cart: one point per whole currency unit of subtotal."""
        return self.subtotal_cents() // 100

    def loyalty_tier(self) -> str:
        """Tier for the points this cart earns."""
        points = self.loyalty_points()
        if points >= GOLD_TIER_POINTS:
            return "gold"
        if points >= SILVER_TIER_POINTS:
            return "silver"
        return "bronze"

    # ---------------------------------------------------------------- notes
    def add_note(self, text) -> None:
        """Append a back-office note; blank notes are ignored."""
        text = str(text).strip()
        if text:
            self.notes.append(text)
            self._touch()

    def remove_note(self, index: int) -> None:
        """Remove the note at ``index`` (negative indices count from the end)."""
        self.notes.pop(index)
        self._touch()

    # --------------------------------------------------------- persistence
    def to_json(self, indent: int = 2) -> str:
        """The snapshot as JSON text."""
        return json.dumps(self.snapshot(), indent=indent, sort_keys=True, default=str)

    def save(self, path) -> None:
        """Write the snapshot to ``path``."""
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(self.to_json())

    @classmethod
    def load(cls, path) -> "Cart":
        """Rebuild a cart saved with :meth:`save`."""
        with open(path, encoding="utf-8") as handle:
            return cls.from_snapshot(json.load(handle))

    def validate(self, known_skus=None) -> list:
        """Problems that would block a checkout (empty cart, unknown SKUs)."""
        problems: list = []
        if self.is_empty:
            problems.append("cart is empty")
        for sku, item in self.items.items():
            if known_skus is not None and sku not in known_skus:
                problems.append(f"unknown sku {sku}")
            if item.quantity <= 0:
                problems.append(f"non-positive quantity for {sku}")
        return problems

    # -------------------------------------------------------------- prices
    def set_unit_price(self, sku: str, unit_price_cents: int) -> None:
        """Overwrite the unit price of a line (after a price change, for instance)."""
        if sku not in self.items:
            raise KeyError(sku)
        if unit_price_cents < 0:
            raise ValueError("price cannot be negative")
        self.items[sku].unit_price_cents = unit_price_cents
        self._touch()

    def apply_price_book(self, book, at) -> int:
        """Re-price every line from ``book`` at ``at``; returns the number of lines changed."""
        changed = 0
        for sku, item in self.items.items():
            price = book.price_for(sku, at)
            if price != item.unit_price_cents:
                item.unit_price_cents = price
                changed += 1
        if changed:
            self._touch()
        return changed

    # ------------------------------------------------------------- history
    def _record(self, action: str, sku, quantity: int, unit_price_cents: int) -> dict:
        event = {
            "action": action,
            "sku": sku,
            "quantity": quantity,
            "unit_price_cents": unit_price_cents,
            "at": datetime.now(timezone.utc),
        }
        self.history.append(event)
        return event

    def undo_last(self) -> bool:
        """Undo the most recent add / set-quantity / remove.

        Returns ``False`` when there is nothing left to undo.
        """
        if not self.history:
            return False
        event = self.history.pop()
        action, sku = event["action"], event["sku"]
        item = self.items.get(sku)
        if action == "add":
            if item is None:
                return self.undo_last()
            item.quantity -= event["quantity"]
            if item.quantity <= 0:
                del self.items[sku]
                self.gift_wrapped.discard(sku)
        elif action == "set":
            if item is None:
                item = CartItem(sku=sku, quantity=0, unit_price_cents=event["unit_price_cents"])
                self.items[sku] = item
            item.quantity = event["previous"]
        elif action == "remove":
            if item is None:
                self.items[sku] = CartItem(sku=sku, quantity=event["quantity"], unit_price_cents=event["unit_price_cents"])
            else:
                item.quantity += event["quantity"]
        self._touch()
        return True

    # ---------------------------------------------------------- gift wrap
    def set_gift_wrap(self, skus, enabled: bool = True) -> None:
        """Mark (or unmark) SKUs as gift wrapped; unknown SKUs raise ``KeyError``."""
        for sku in skus:
            if sku not in self.items:
                raise KeyError(sku)
        for sku in skus:
            if enabled:
                self.gift_wrapped.add(sku)
            else:
                self.gift_wrapped.discard(sku)
        self._touch()

    def gift_wrapped_skus(self) -> list:
        """SKUs currently marked as gift wrapped, sorted."""
        return sorted(self.gift_wrapped & set(self.items))

    # -------------------------------------------------------------- money
    def subtotal_cents(self) -> int:
        """Sum of the line totals, before promotions, shipping and tax."""
        return sum(item.total_cents for item in self.items.values())

    def net_cents(self) -> int:
        """Subtotal after the promotions — the amount tax is calculated on."""
        return self.subtotal_cents() - self.promotion_cents()

    def shipping_cents(self) -> int:
        """Shipping cost under the cart's policy (charged on the full subtotal)."""
        return self.shipping_policy.cost(self.subtotal_cents(), self.weight_grams)

    def tax_cents(self, region: str = "unknown") -> int:
        """Tax on the net amount for ``region``."""
        return round_half_up(self.net_cents() * tax_rate_for(region))

    def total_cents(self, region: str = "unknown") -> int:
        """What the customer pays: net + shipping + tax."""
        return self.net_cents() + self.shipping_cents() + self.tax_cents(region)

    # ---------------------------------------------------------- lifecycle
    def merge(self, other: "Cart") -> None:
        """Move every line of ``other`` into this cart and empty ``other``."""
        for item in other.items.values():
            self.add(item.sku, item.unit_price_cents, item.quantity)
        self.weight_grams += other.weight_grams
        other.clear()

    def snapshot(self) -> dict:
        """Everything needed to restore the cart later."""
        return {
            "customer_id": self.customer_id,
            "currency": self.currency,
            "weight_grams": self.weight_grams,
            "coupon_code": self.coupon_code,
            "promotions": [
                {"name": p.name, "amount_cents": p.amount_cents, "sku": p.sku}
                for p in self.promotions
            ],
            "notes": list(self.notes),
            "gift_wrapped": self.gift_wrapped_skus(),
            "lines": self.lines(),
        }

    @classmethod
    def from_snapshot(cls, snapshot: dict) -> "Cart":
        """Rebuild a cart from :meth:`snapshot` output."""
        cart = cls(snapshot.get("customer_id"), snapshot.get("currency", DEFAULT_CURRENCY))
        cart.weight_grams = snapshot.get("weight_grams", 0)
        cart.coupon_code = snapshot.get("coupon_code")
        for promotion in snapshot.get("promotions", ()):
            cart.promotions.append(Promotion(**promotion))
        cart.notes.extend(snapshot.get("notes", ()))
        cart.gift_wrapped.update(snapshot.get("gift_wrapped", ()))
        for line in snapshot.get("lines", ()):
            cart.add(line["sku"], line["unit_price_cents"], line["quantity"])
        return cart

    @classmethod
    def from_order(cls, order_dict: dict, customer_id=None) -> "Cart":
        """A cart holding the lines of an order dictionary."""
        cart = cls(customer_id or order_dict.get("customer_id"))
        for line in order_dict.get("lines", ()):
            cart.add(line["sku"], line["unit_price_cents"], line["quantity"])
        return cart

    def apply_coupon(self, code: str) -> bool:
        """Apply a legacy coupon.  Only ``FREESHIP`` (free shipping) exists."""
        code = (code or "").strip().upper()
        if code != "FREESHIP":
            return False
        self.coupon_code = code
        self.shipping_policy.free_threshold_cents = 0
        self._touch()
        return True

    def checkout(self, region: str = "unknown") -> dict:
        """Settle the cart and return the receipt.

        Promotions come off the subtotal before tax.  The receipt lists the
        lines, the money summary and the status; the cart is emptied
        afterwards so it cannot be checked out twice.
        """
        if not self.items:
            raise ValueError("cannot check out an empty cart")
        subtotal = self.subtotal_cents()
        promotion = self.promotion_cents()
        net = subtotal - promotion
        shipping = self.shipping_cents()
        tax = round_half_up(net * tax_rate_for(region))
        receipt = {
            "customer_id": self.customer_id,
            "currency": self.currency,
            "lines": self.lines(),
            "item_count": self.item_count,
            "subtotal_cents": subtotal,
            "promotion_cents": promotion,
            "shipping_cents": shipping,
            "tax_cents": tax,
            "total_cents": net + shipping + tax,
            "coupon_code": self.coupon_code,
            "gift_wrapped": self.gift_wrapped_skus(),
            "status": "paid",
        }
        self.items.clear()
        self.weight_grams = 0
        self.coupon_code = None
        self.promotions.clear()
        self.gift_wrapped.clear()
        self._touch()
        return receipt


def estimate_shipping(subtotal_cents: int, weight_grams: int = 0, policy=None) -> int:
    """Shipping cost without a cart (``policy`` defaults to the standard one)."""
    return (policy or ShippingPolicy()).cost(subtotal_cents, weight_grams)


def cart_diff(left: Cart, right: Cart) -> dict:
    """Quantities that differ between two carts, keyed by SKU."""
    diff: dict = {}
    for sku in set(left.items) | set(right.items):
        before = left.items[sku].quantity if sku in left.items else 0
        after = right.items[sku].quantity if sku in right.items else 0
        if before != after:
            diff[sku] = after - before
    return diff
