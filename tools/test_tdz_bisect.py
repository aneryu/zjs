import unittest

from tdz_bisect import minimize, selector


class BisectTests(unittest.TestCase):
    def test_interacting_sites_in_different_halves(self):
        sites = list(range(23))
        necessary = {0, 7, 22}
        self.assertEqual(set(minimize(sites, lambda subset: necessary.issubset(subset))), necessary)

    def test_sparse_ranges_round_trip(self):
        sites = [f"{n:016x}" for n in (0, 5, 13, 35, 38)]
        for mask in range(1 << len(sites)):
            selected = [s for i, s in enumerate(sites) if (mask >> i) & 1]
            encoded = selector(sites, selected)
            ranges = [item.split("-") for item in encoded.split(",") if item]
            decoded = [s for s in sites if any(a <= s <= b for a, b in ranges)]
            self.assertEqual(decoded, selected)


if __name__ == "__main__":
    unittest.main()
