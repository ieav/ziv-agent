#!/usr/bin/env python3
"""Assemble a fresh ShopLite sandbox for one bench task variant.

Sources live in sandbox_src/ (plain files, no escaping games); this script
copies them, applies the variant's planted changes and commits the result.

Variants
  base  clean code, all tests pass
  t1    two bugs planted (pricing time bound, reporting sort) -> 2 failing tests
  t2    clean code; parse_orders is O(n^2) (benchmark.py is slow)
  t3    clean code + test_discounts.py acceptance tests (module missing)
"""
import argparse
import os
import shutil
import subprocess
import sys

SRC = os.path.join(os.path.dirname(os.path.abspath(__file__)), "sandbox_src")

MONTHS = ["january", "february", "march", "april", "may", "june",
          "july", "august", "september", "october", "november", "december"]
CHANNELS = ["web", "app", "phone", "store", "partner"]
REGIONS = ["north", "south", "east", "west", "central", "alpine", "coastal",
           "delta", "highland", "island", "lakeside", "metro", "capitol",
           "oasis", "prairie", "riverland", "steppe", "summit", "valley",
           "harbor", "forest", "bay", "canyon", "glacier"]

MONTH_TEMPLATE = '''def month_report_${m}(orders, year: int) -> SummaryRow:
    """Orders and revenue of ${Month} ``year``, all regions."""
    rows = [
        o for o in orders
        if _created(o).year == year and _created(o).month == ${i}
    ]
    return _summary("${Month} " + str(year), rows)


'''

CHANNEL_TEMPLATE = '''def channel_report_${c}(orders, year: int = 2025) -> SummaryRow:
    """Orders and revenue of the ${c} channel in ``year``."""
    rows = [o for o in orders if o.get("channel") == "${c}" and _created(o).year == year]
    return _summary("channel ${c}", rows)


'''

REGION_TEMPLATE = '''def region_card_${r}(orders, year: int = 2025) -> dict:
    """Snapshot of the ${r} region in ``year``."""
    rows = [
        o for o in orders
        if o.get("region") == "${r}" and _created(o).year == year
    ]
    revenue = sum(o["total_cents"] for o in rows if _is_revenue(o))
    return {
        "region": "${r}",
        "orders": len(rows),
        "revenue_cents": revenue,
        "average_cents": average_order_value(rows),
        "top_status": top_status(rows),
        "skus": summarize_region(rows, "${r}"),
    }


'''

REGION_PREV_TEMPLATE = '''def region_card_${r}_previous(orders, year: int = 2025) -> dict:
    """The ${r} region one year earlier (for the year-over-year tiles)."""
    card = region_card_${r}(orders, year - 1)
    card["label"] = "${r} " + str(year - 1)
    return card


'''

TIME_BOUND_OK = (
    "    if ends_at is not None and at >= ends_at:\n"
    "        return base_price_cents\n"
)
TIME_BOUND_BUG = (
    "    if ends_at is not None and at > ends_at:\n"
    "        return base_price_cents\n"
)

BENCH_ROWS = 30_000
BENCH_TARGET_SECONDS = 0.4

TASKS = {
    "t1": "运行 python3 -m unittest 会看到 2 个失败的测试。修复 shoplite 包里的实现，让全部测试通过；不要改测试文件。修完再跑一遍测试确认。",
    "t2": (
        "shoplite/orders.py 的 parse_orders 处理 3 万行要 2 秒多（运行 python3 benchmark.py 可以复现，现在退出码是 1）。"
        "把它优化到 0.4 秒以内，对外行为必须不变（现有单元测试要全部通过）。不要改测试文件和 benchmark.py。"
    ),
    "t3": (
        "给 ShopLite 加折扣码功能。新建 shoplite/discounts.py，实现 apply_discount_code(cart, code)（把折扣记到 cart 上）和异常 DiscountError。规则：\n"
        "1. 折扣码 SAVE10 = 小计减 10%，FIVE = 小计减 5%；金额按分计算，四舍五入到分。\n"
        "2. 同一个购物车只能用一个折扣码，已经有折扣码时再调用抛 DiscountError。\n"
        "3. 未知折扣码抛 DiscountError。\n"
        "4. Cart 增加 discount_cents（默认 0）和 discount_code（默认 None）两个属性。\n"
        "5. checkout() 在计税前扣掉折扣码的折扣（税按折后金额算），收据里增加 discount_cents 字段，subtotal_cents 仍是折前小计；没有折扣码时行为和现在完全一样。\n"
        "test_discounts.py 是验收测试，写完让 python3 -m unittest 全部通过。不要改已有测试。"
    ),
}


def read_src(rel: str) -> str:
    with open(os.path.join(SRC, rel), encoding="utf-8") as handle:
        return handle.read()


def build(dest: str, variant: str) -> None:
    if os.path.exists(dest):
        shutil.rmtree(dest)
    os.makedirs(os.path.join(dest, "shoplite"))

    def write(rel: str, text: str) -> None:
        with open(os.path.join(dest, rel), "w", encoding="utf-8") as handle:
            handle.write(text)

    write(os.path.join("shoplite", "__init__.py"), read_src("shoplite/__init__.py"))
    write(os.path.join("shoplite", "orders.py"), read_src("shoplite/orders.py"))
    write(os.path.join("shoplite", "cart.py"), read_src("shoplite/cart.py"))

    pricing = read_src("shoplite/pricing.py")
    if variant == "t1":
        assert TIME_BOUND_OK in pricing
        pricing = pricing.replace(TIME_BOUND_OK, TIME_BOUND_BUG)
    write(os.path.join("shoplite", "pricing.py"), pricing)

    reporting = [read_src("reporting_head.py")]
    for index, month in enumerate(MONTHS, start=1):
        reporting.append(MONTH_TEMPLATE.replace("${m}", month).replace("${Month}", month.capitalize()).replace("${i}", str(index)))
    reporting.append("\n# ---------------------------------------------------------------- channels\n")
    for channel in CHANNELS:
        reporting.append(CHANNEL_TEMPLATE.replace("${c}", channel))
    reporting.append("\n# ---------------------------------------------------------------- regions\n")
    for region in REGIONS:
        reporting.append(REGION_TEMPLATE.replace("${r}", region))
    reporting.append("\n# ------------------------------------------------- year-over-year tiles\n")
    for region in REGIONS:
        reporting.append(REGION_PREV_TEMPLATE.replace("${r}", region))
    reporting.append(read_src("reporting_tail.py").replace("__SORT__", "True" if variant == "t1" else "False"))
    write(os.path.join("shoplite", "reporting.py"), "".join(reporting))

    for name in ("test_orders.py", "test_pricing.py", "test_reporting.py", "test_cart.py"):
        write(name, read_src(name))
    if variant == "t3":
        write("test_discounts.py", read_src("test_discounts.py"))

    bench = read_src("benchmark.py")
    assert "ROWS = 10_000" in bench and "TARGET_SECONDS = 0.2" in bench
    bench = bench.replace("ROWS = 10_000", "ROWS = %d" % BENCH_ROWS)
    bench = bench.replace("TARGET_SECONDS = 0.2", "TARGET_SECONDS = %s" % BENCH_TARGET_SECONDS)
    bench = bench.replace("(10 000 rows)", "(30 000 rows)")
    write("benchmark.py", bench)
    write("README.md", read_src("README.md"))
    write(".gitignore", ".ziv/\n__pycache__/\n*.pyc\n")

    subprocess.run(["git", "init", "-q"], cwd=dest, check=True)
    subprocess.run(["git", "-C", dest, "add", "-A"], check=True)
    subprocess.run(["git", "-C", dest, "-c", "user.name=bench", "-c", "user.email=bench@local",
                    "commit", "-q", "-m", "baseline " + variant], check=True)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--dest", required=True)
    parser.add_argument("--variant", default="base", choices=["base", "t1", "t2", "t3"])
    parser.add_argument("--print-task", action="store_true")
    args = parser.parse_args()
    build(args.dest, args.variant)
    if args.print_task:
        print(TASKS.get(args.variant, ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
