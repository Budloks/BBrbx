"""Turn one-frame jumps into steps.

A pose's EasingStyle drives the segment towards that bone's next pose. When a
bone leaps between two adjacent frames (a Child Of influence switching, a
magazine handed from the hand to the gun), Roblox still blends across that one
frame, so at 60 Hz the part is seen flying through the in-between. Marking the
pose before the leap Constant makes Roblox hold it and cut to the next pose.

A step counts as a jump when it is large on its own and much larger than the
bone's motion on the frames around it, so fast but smooth motion stays Linear.
"""

import math
from typing import Dict, List, Sequence, Tuple

from mathutils import Matrix

from .ir import KeyframePayload, PoseEntry

MIN_MOVE = 2.0  # studs
MIN_TURN = math.radians(60.0)
RATIO = 8.0


def _rotation(c: Sequence[float]):
    return Matrix(((c[3], c[4], c[5]), (c[6], c[7], c[8]), (c[9], c[10], c[11]))).to_quaternion()


def _step(a: Sequence[float], b: Sequence[float]) -> Tuple[float, float]:
    move = math.dist(a[:3], b[:3])
    turn = _rotation(a).rotation_difference(_rotation(b)).angle
    return move, min(turn, 2 * math.pi - turn)


def mark_jumps_constant(collected: List[KeyframePayload], fps: float) -> int:
    """Make the pose before every one-frame jump Constant. Returns the count."""
    if not collected or fps <= 0:
        return 0
    frame = 1.0 / fps
    tracks: Dict[str, List[Tuple[KeyframePayload, PoseEntry]]] = {}
    for keyframe in collected:
        for name, entry in keyframe.poses.items():
            if len(entry.components) >= 12:
                tracks.setdefault(name, []).append((keyframe, entry))

    marked = 0
    for name, track in tracks.items():
        if len(track) < 2:
            continue
        # per-frame motion of every segment
        speeds = []
        for (ka, ea), (kb, eb) in zip(track, track[1:]):
            frames = max((kb.time - ka.time) / frame, 1e-6)
            move, turn = _step(ea.components, eb.components)
            speeds.append((frames, move, turn, move / frames, turn / frames))
        big = [
            abs(s[0] - 1.0) <= 0.01 and (s[1] > MIN_MOVE or s[2] > MIN_TURN) for s in speeds
        ]
        for i, (frames, move, turn, _, _) in enumerate(speeds):
            if not big[i]:
                continue
            ka, ea = track[i]
            if ea.style == "Constant":
                continue
            # the surrounding motion; a neighbour that undoes this step is the
            # other half of a snap out and back, not motion to compare with
            near = []
            for j in (i - 1, i + 1):
                if not 0 <= j < len(speeds):
                    continue
                lo, hi = min(i, j), max(i, j)
                back_move, back_turn = _step(track[lo][1].components, track[hi + 1][1].components)
                if big[j] and back_move < 0.5 * move and back_turn < 0.5 * max(turn, MIN_TURN):
                    continue
                near.append(speeds[j])
            move_near = max((s[3] for s in near), default=0.0)
            turn_near = max((s[4] for s in near), default=0.0)
            jumps = (move > MIN_MOVE and move > RATIO * move_near) or (
                turn > MIN_TURN and turn > RATIO * turn_near
            )
            if jumps:
                ka.poses[name] = PoseEntry(list(ea.components), "Constant", "Out")
                marked += 1
    return marked
