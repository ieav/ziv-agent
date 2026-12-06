import unittest

from shoplite.cart import Cart
from shoplite.discounts import DiscountError, apply_discount_code


class DiscountCodeTests(unittest.TestCase):
    def setUp(self):
        self.cart = Cart()
        self.cart.add("SKU-1", 1000, 2)  # subtotal 2000

    def test_percentage_code(self):
        apply_discount_code(self.cart, "SAVE10")
        self.assertEqual(self.cart.discount_cents, 200)
        self.assertEqual(self.cart.discount_code, "SAVE10")

    def test_second_percentage_code(self):
        apply_discount_code(self.cart, "FIVE")
        self.assertEqual(self.cart.discount_cents, 100)

    def test_fractional_discount_rounds_half_up(self):
        self.cart.add("SKU-2", 999)  # subtotal 2999
        apply_discount_code(self.cart, "SAVE10")
        self.assertEqual(self.cart.discount_cents, 300)

    def test_codes_do_not_stack(self):
        apply_discount_code(self.cart, "SAVE10")
        with self.assertRaises(DiscountError):
            apply_discount_code(self.cart, "FIVE")
        self.assertEqual(self.cart.discount_cents, 200)

    def test_unknown_code_raises(self):
        with self.assertRaises(DiscountError):
            apply_discount_code(self.cart, "WELCOME20")

    def test_empty_cart_has_no_discount(self):
        empty = Cart()
        apply_discount_code(empty, "SAVE10")
        self.assertEqual(empty.discount_cents, 0)


class DiscountCheckoutTests(unittest.TestCase):
    def test_checkout_applies_discount_before_tax(self):
        cart = Cart()
        cart.add("SKU-1", 1000)
        apply_discount_code(cart, "SAVE10")
        receipt = cart.checkout("unknown")
        self.assertEqual(receipt["subtotal_cents"], 1000)
        self.assertEqual(receipt["discount_cents"], 100)
        self.assertEqual(receipt["tax_cents"], 171)        # 19% of 900
        self.assertEqual(receipt["shipping_cents"], 495)
        self.assertEqual(receipt["total_cents"], 1000 - 100 + 171 + 495)

    def test_carts_without_discount_check_out_as_before(self):
        cart = Cart()
        cart.add("SKU-1", 1000)
        receipt = cart.checkout("unknown")
        self.assertEqual(receipt["discount_cents"], 0)
        self.assertEqual(receipt["total_cents"], 1685)


if __name__ == "__main__":
    unittest.main()
