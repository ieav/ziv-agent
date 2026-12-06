import os
import tempfile
import unittest
from datetime import datetime, timedelta, timezone

from shoplite.cart import (
    Cart,
    Promotion,
    ShippingPolicy,
    cart_diff,
    estimate_shipping,
)


class CartContentsTests(unittest.TestCase):
    def test_add_and_subtotal(self):
        cart = Cart()
        cart.add("SKU-1", 500, 2)
        cart.add("SKU-2", 250)
        self.assertEqual(cart.subtotal_cents(), 1250)
        self.assertEqual(cart.item_count, 3)
        self.assertEqual(len(cart), 2)

    def test_adding_the_same_sku_merges_lines(self):
        cart = Cart()
        cart.add("SKU-1", 500, 1)
        cart.add("SKU-1", 500, 2)
        self.assertEqual(len(cart), 1)
        self.assertEqual(cart.get("SKU-1").quantity, 3)

    def test_add_rejects_bad_input(self):
        cart = Cart()
        with self.assertRaises(ValueError):
            cart.add("SKU-1", 500, 0)
        with self.assertRaises(ValueError):
            cart.add("SKU-1", -5)

    def test_set_quantity_zero_removes_the_line(self):
        cart = Cart()
        cart.add("SKU-1", 500)
        cart.set_quantity("SKU-1", 0)
        self.assertNotIn("SKU-1", cart)
        with self.assertRaises(KeyError):
            cart.set_quantity("SKU-404", 1)

    def test_lines_are_sorted_by_sku(self):
        cart = Cart()
        cart.add("SKU-9", 100)
        cart.add("SKU-2", 100)
        self.assertEqual([line["sku"] for line in cart.lines()], ["SKU-2", "SKU-9"])

    def test_remove_ignores_unknown_skus(self):
        cart = Cart()
        cart.remove("SKU-404")
        cart.add("SKU-1", 100)
        cart.remove("SKU-1")
        self.assertTrue(cart.is_empty)


class PromotionTests(unittest.TestCase):
    def test_promotions_reduce_the_net_amount(self):
        cart = Cart()
        cart.add("SKU-1", 1000)
        cart.apply_promotion("spring", 150)
        cart.apply_promotion("coupon", 50)
        self.assertTrue(cart.has_promotion("spring"))
        self.assertEqual(cart.promotion_cents(), 200)
        self.assertEqual(cart.net_cents(), 800)

    def test_sku_promotion_only_applies_when_the_sku_is_in_the_cart(self):
        cart = Cart()
        cart.add("SKU-1", 1000)
        cart.apply_promotion("bundle", 100, sku="SKU-2")
        self.assertEqual(cart.promotion_cents(), 0)
        cart.add("SKU-2", 500)
        self.assertEqual(cart.promotion_cents(), 100)

    def test_promotions_never_exceed_the_subtotal(self):
        cart = Cart()
        cart.add("SKU-1", 300)
        cart.apply_promotion("big", 1000)
        self.assertEqual(cart.promotion_cents(), 300)
        self.assertEqual(cart.net_cents(), 0)

    def test_promotion_amount_must_be_positive(self):
        with self.assertRaises(ValueError):
            Cart().apply_promotion("odd", 0)


class CartMoneyTests(unittest.TestCase):
    def test_shipping_is_free_above_the_threshold(self):
        cart = Cart()
        cart.add("SKU-1", 4999)
        self.assertEqual(cart.shipping_cents(), 495)
        cart.add("SKU-2", 1)
        self.assertEqual(cart.shipping_cents(), 0)

    def test_shipping_adds_weight_below_the_threshold(self):
        cart = Cart()
        cart.add("SKU-1", 1000)
        cart.weight_grams = 2500
        self.assertEqual(cart.shipping_cents(), 495 + 225)
        self.assertEqual(estimate_shipping(1000, 1000), 495 + 90)

    def test_tax_uses_the_region_rate(self):
        cart = Cart()
        cart.add("SKU-1", 1000)
        self.assertEqual(cart.tax_cents("unknown"), 190)
        self.assertEqual(cart.tax_cents("south"), 70)

    def test_total_is_net_shipping_tax(self):
        cart = Cart()
        cart.add("SKU-1", 1000)
        self.assertEqual(cart.total_cents("unknown"), 1000 + 495 + 190)

    def test_tax_is_calculated_after_promotions(self):
        cart = Cart()
        cart.add("SKU-1", 1000)
        cart.apply_promotion("spring", 200)
        self.assertEqual(cart.tax_cents("unknown"), 152)   # 19% of 800
        self.assertEqual(cart.total_cents("unknown"), 800 + 495 + 152)


class LoyaltyAndNoteTests(unittest.TestCase):
    def test_loyalty_points_and_tier(self):
        cart = Cart()
        cart.add("SKU-1", 9999)
        self.assertEqual(cart.loyalty_points(), 99)
        self.assertEqual(cart.loyalty_tier(), "bronze")
        cart.add("SKU-2", 1)
        self.assertEqual(cart.loyalty_tier(), "silver")
        cart.add("SKU-3", 40000)
        self.assertEqual(cart.loyalty_tier(), "gold")

    def test_notes(self):
        cart = Cart()
        cart.add_note("  deliver in the morning ")
        cart.add_note("   ")
        self.assertEqual(cart.notes, ["deliver in the morning"])
        cart.add_note("second")
        cart.remove_note(-1)
        self.assertEqual(cart.notes, ["deliver in the morning"])


class PersistenceTests(unittest.TestCase):
    def test_save_and_load_round_trip(self):
        cart = Cart(customer_id="C-5")
        cart.add("SKU-1", 500, 2)
        cart.apply_promotion("spring", 100)
        cart.add_note("gift")
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "cart.json")
            cart.save(path)
            restored = Cart.load(path)
        self.assertEqual(restored.customer_id, "C-5")
        self.assertEqual(restored.subtotal_cents(), 1000)
        self.assertEqual(restored.promotion_cents(), 100)
        self.assertEqual(restored.notes, ["gift"])

    def test_validate(self):
        cart = Cart()
        self.assertEqual(cart.validate(), ["cart is empty"])
        cart.add("SKU-1", 100)
        cart.add("SKU-2", 100)
        self.assertEqual(cart.validate({"SKU-1"}), ["unknown sku SKU-2"])
        self.assertEqual(cart.validate({"SKU-1", "SKU-2"}), [])


class PriceBookIntegrationTests(unittest.TestCase):
    def test_set_unit_price(self):
        cart = Cart()
        cart.add("SKU-1", 500)
        cart.set_unit_price("SKU-1", 400)
        self.assertEqual(cart.subtotal_cents(), 400)
        with self.assertRaises(KeyError):
            cart.set_unit_price("SKU-404", 100)
        with self.assertRaises(ValueError):
            cart.set_unit_price("SKU-1", -1)

    def test_apply_price_book(self):
        from shoplite.pricing import PriceBook

        book = PriceBook()
        book.set_base("SKU-1", 1000)
        book.set_base("SKU-2", 500)
        start = datetime(2025, 6, 1, tzinfo=timezone.utc)
        book.add_promo("SKU-1", start, start + timedelta(days=1), 800)
        cart = Cart()
        cart.add("SKU-1", 1000)
        cart.add("SKU-2", 500)
        self.assertEqual(cart.apply_price_book(book, start + timedelta(hours=1)), 1)
        self.assertEqual(cart.subtotal_cents(), 1300)
        self.assertEqual(cart.apply_price_book(book, start + timedelta(hours=1)), 0)


class HistoryTests(unittest.TestCase):
    def test_undo_last_walks_back_through_the_changes(self):
        cart = Cart()
        self.assertFalse(cart.undo_last())
        cart.add("SKU-1", 500, 2)
        cart.set_quantity("SKU-1", 5)
        self.assertEqual(cart.get("SKU-1").quantity, 5)
        self.assertTrue(cart.undo_last())
        self.assertEqual(cart.get("SKU-1").quantity, 2)
        cart.remove("SKU-1")
        self.assertNotIn("SKU-1", cart)
        self.assertTrue(cart.undo_last())
        self.assertEqual((cart.get("SKU-1").quantity, cart.get("SKU-1").unit_price_cents), (2, 500))
        self.assertTrue(cart.undo_last())
        self.assertTrue(cart.is_empty)
        self.assertFalse(cart.undo_last())

    def test_undo_an_add_that_filled_a_new_line_removes_it(self):
        cart = Cart()
        cart.add("SKU-1", 500, 3)
        cart.add("SKU-1", 500, 1)
        cart.undo_last()
        self.assertEqual(cart.get("SKU-1").quantity, 3)
        cart.undo_last()
        self.assertNotIn("SKU-1", cart)


class GiftWrapTests(unittest.TestCase):
    def test_gift_wrap_marks_lines_and_lands_on_the_receipt(self):
        cart = Cart()
        cart.add("SKU-1", 500)
        cart.add("SKU-2", 300)
        cart.set_gift_wrap(["SKU-2"])
        self.assertEqual(cart.gift_wrapped_skus(), ["SKU-2"])
        with self.assertRaises(KeyError):
            cart.set_gift_wrap(["SKU-404"])
        cart.remove("SKU-2")
        self.assertEqual(cart.gift_wrapped_skus(), [])
        cart.add("SKU-2", 300)
        cart.set_gift_wrap(["SKU-2"])
        receipt = cart.checkout()
        self.assertEqual(receipt["gift_wrapped"], ["SKU-2"])
        self.assertEqual(cart.gift_wrapped_skus(), [])


class CheckoutTests(unittest.TestCase):
    def test_checkout_returns_receipt_and_empties_the_cart(self):
        cart = Cart(customer_id="C-7")
        cart.add("SKU-1", 1000)
        receipt = cart.checkout("unknown")
        self.assertEqual(receipt["customer_id"], "C-7")
        self.assertEqual(receipt["subtotal_cents"], 1000)
        self.assertEqual(receipt["promotion_cents"], 0)
        self.assertEqual(receipt["shipping_cents"], 495)
        self.assertEqual(receipt["tax_cents"], 190)
        self.assertEqual(receipt["total_cents"], 1685)
        self.assertEqual(receipt["status"], "paid")
        self.assertEqual(receipt["item_count"], 1)
        self.assertTrue(cart.is_empty)

    def test_checkout_with_a_promotion(self):
        cart = Cart()
        cart.add("SKU-1", 1000)
        cart.apply_promotion("spring", 200)
        receipt = cart.checkout("unknown")
        self.assertEqual(receipt["subtotal_cents"], 1000)
        self.assertEqual(receipt["promotion_cents"], 200)
        self.assertEqual(receipt["tax_cents"], 152)
        self.assertEqual(receipt["total_cents"], 1000 - 200 + 495 + 152)
        self.assertEqual(cart.promotions, [])

    def test_checkout_empty_cart_raises(self):
        with self.assertRaises(ValueError):
            Cart().checkout()

    def test_apply_coupon_freeship(self):
        cart = Cart()
        cart.add("SKU-1", 1000)
        self.assertTrue(cart.apply_coupon("freeship"))
        self.assertEqual(cart.shipping_cents(), 0)
        self.assertFalse(cart.apply_coupon("NOPE"))


class CartHelperTests(unittest.TestCase):
    def test_merge_moves_lines(self):
        target = Cart()
        target.add("SKU-1", 500, 1)
        other = Cart()
        other.add("SKU-1", 500, 2)
        other.add("SKU-2", 100, 1)
        target.merge(other)
        self.assertEqual(target.get("SKU-1").quantity, 3)
        self.assertTrue(other.is_empty)

    def test_snapshot_round_trip(self):
        cart = Cart(customer_id="C-1")
        cart.add("SKU-1", 500, 2)
        restored = Cart.from_snapshot(cart.snapshot())
        self.assertEqual(restored.subtotal_cents(), 1000)
        self.assertEqual(restored.customer_id, "C-1")

    def test_from_order(self):
        order = {"customer_id": "C-2", "lines": [{"sku": "SKU-1", "quantity": 2, "unit_price_cents": 300}]}
        cart = Cart.from_order(order)
        self.assertEqual(cart.subtotal_cents(), 600)

    def test_cart_diff(self):
        left = Cart()
        left.add("SKU-1", 100)
        right = Cart()
        right.add("SKU-1", 100, 3)
        right.add("SKU-2", 100)
        self.assertEqual(cart_diff(left, right), {"SKU-1": 2, "SKU-2": 1})

    def test_shipping_policy_cost(self):
        policy = ShippingPolicy(flat_cents=100, free_threshold_cents=1000, per_kilogram_cents=50)
        self.assertEqual(policy.cost(999, 2000), 200)
        self.assertEqual(policy.cost(1000, 2000), 0)

    def test_promotion_dataclass(self):
        promotion = Promotion(name="x", amount_cents=10)
        self.assertIsNone(promotion.sku)


if __name__ == "__main__":
    unittest.main()
