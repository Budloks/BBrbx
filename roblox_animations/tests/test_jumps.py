"""One-frame leaps export as Constant steps; smooth motion stays Linear."""
import math
import unittest

from mathutils import Matrix

from ..animation.ir import KeyframePayload, PoseEntry
from ..animation.jumps import mark_jumps_constant

FPS = 30.0


def cf(x=0.0, angle=0.0):
    r = Matrix.Rotation(angle, 3, "Z")
    return [x, 0.0, 0.0, *r[0], *r[1], *r[2]]


def track(values, name="Mag"):
    return [
        KeyframePayload(i / FPS, {name: PoseEntry(cf(*v), "Linear", "Out")})
        for i, v in enumerate(values)
    ]


def styles(keyframes, name="Mag"):
    return [k.poses[name].style for k in keyframes if name in k.poses]


class TestJumps(unittest.TestCase):
    def test_hand_to_gun_switch_is_a_step(self):
        # mag follows the hand slowly, then the influence switches to the gun
        kfs = track([(0.0,), (0.01,), (0.02,), (5.0,), (5.01,), (5.02,)])
        self.assertEqual(mark_jumps_constant(kfs, FPS), 1)
        self.assertEqual(styles(kfs), ["Linear", "Linear", "Constant", "Linear", "Linear", "Linear"])

    def test_rotation_snap_is_a_step(self):
        kfs = track([(0, 0.0), (0, 0.01), (0, math.radians(120)), (0, math.radians(121))])
        mark_jumps_constant(kfs, FPS)
        self.assertEqual(styles(kfs)[1], "Constant")

    def test_snap_out_and_back(self):
        kfs = track([(0.0,), (0.0,), (3.0,), (0.0,), (0.0,)])
        mark_jumps_constant(kfs, FPS)
        self.assertEqual(styles(kfs), ["Linear", "Constant", "Constant", "Linear", "Linear"])

    def test_fast_smooth_swing_stays_linear(self):
        kfs = track([(i * 3.0,) for i in range(8)])
        self.assertEqual(mark_jumps_constant(kfs, FPS), 0)

    def test_small_pop_stays_linear(self):
        # a 20 degree flick in one frame is a quick move, not a snap
        kfs = track([(0.0, 0.0), (0.0, 0.0), (0.0, math.radians(20)), (0.0, math.radians(20))])
        self.assertEqual(mark_jumps_constant(kfs, FPS), 0)

    def test_small_twitch_stays_linear(self):
        kfs = track([(0.0,), (0.0,), (0.7,), (0.7,)])
        self.assertEqual(mark_jumps_constant(kfs, FPS), 0)

    def test_sparse_keys_are_not_jumps(self):
        # 10 frames apart: Roblox blends over 10 frames, not one
        kfs = [
            KeyframePayload(0.0, {"Mag": PoseEntry(cf(0.0), "Linear", "Out")}),
            KeyframePayload(10 / FPS, {"Mag": PoseEntry(cf(5.0), "Linear", "Out")}),
        ]
        self.assertEqual(mark_jumps_constant(kfs, FPS), 0)

    def test_only_the_jumping_bone_changes(self):
        kfs = track([(0.0,), (0.0,), (5.0,), (5.0,)])
        for i, k in enumerate(kfs):
            k.poses["Arm"] = PoseEntry(cf(i * 0.01), "Linear", "Out")
        mark_jumps_constant(kfs, FPS)
        self.assertEqual(styles(kfs, "Arm"), ["Linear"] * 4)


if __name__ == "__main__":
    unittest.main()
