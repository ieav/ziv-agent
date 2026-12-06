# ShopLite

A small order-management library used by the back office: order import,
pricing, a shopping cart and reporting.  Python 3.10+, standard library only.

## Layout

    shoplite/orders.py     import and normalization of raw order rows
    shoplite/pricing.py    time-bound prices, bulk discounts, tax, money formatting
    shoplite/cart.py       shopping cart and checkout
    shoplite/reporting.py  monthly / regional / channel reports
    test_*.py              unit tests (unittest)
    benchmark.py           timing harness for orders.parse_orders

## Commands

    python3 -m unittest            # run the tests
    python3 benchmark.py           # time parse_orders on 10 000 rows
