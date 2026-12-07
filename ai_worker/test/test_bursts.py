"""Windowed burst detection must group exactly like the original n x n version."""

from collections import defaultdict
from datetime import datetime, timedelta

import numpy as np
import pytest

from fineshyt_ai.domain import bursts
from fineshyt_ai.schemas.burst import (
    BurstDetectRequest,
    BurstDetectResponse,
    BurstGroup,
    BurstPhotoInput,
)


def _reference_detect(request: BurstDetectRequest) -> BurstDetectResponse:
    """The pre-windowing implementation, kept verbatim as the oracle."""
    if len(request.photos) < 2:
        return BurstDetectResponse(groups=[], n_singletons=len(request.photos))

    from scipy.sparse import csr_matrix
    from scipy.sparse.csgraph import connected_components

    ids = [p.id for p in request.photos]
    sharpness = {p.id: p.sharpness_score for p in request.photos}
    X = np.asarray([p.embedding for p in request.photos], dtype=np.float32)

    timestamps: list[datetime | None] = []
    for p in request.photos:
        if p.captured_at:
            try:
                timestamps.append(datetime.fromisoformat(p.captured_at))
            except ValueError:
                timestamps.append(None)
        else:
            timestamps.append(None)

    # Cosine similarity (X is already L2-normalized upstream).
    S = X @ X.T
    np.fill_diagonal(S, 0.0)

    visual_adj = S >= request.similarity_threshold

    n = len(request.photos)
    temporal_adj = np.ones((n, n), dtype=bool)
    max_gap = request.max_time_gap_seconds
    for i in range(n):
        if timestamps[i] is None:
            continue
        for j in range(i + 1, n):
            if timestamps[j] is None:
                continue
            gap = abs((timestamps[i] - timestamps[j]).total_seconds())
            if gap > max_gap:
                temporal_adj[i, j] = False
                temporal_adj[j, i] = False

    adj = csr_matrix(visual_adj & temporal_adj)
    _n_components, labels = connected_components(adj, directed=False)

    groups_map: dict[int, list[int]] = defaultdict(list)
    for idx, label in enumerate(labels):
        groups_map[int(label)].append(ids[idx])

    burst_groups: list[BurstGroup] = []
    group_id = 0
    for _label, member_ids in sorted(groups_map.items()):
        if len(member_ids) < 2:
            continue
        best_id = max(member_ids, key=lambda pid: sharpness.get(pid, 0))
        burst_groups.append(BurstGroup(
            group_id=group_id,
            photo_ids=member_ids,
            best_pick_id=best_id,
            best_pick_sharpness=sharpness.get(best_id, 0),
            size=len(member_ids),
        ))
        group_id += 1

    n_singletons = sum(1 for member_ids in groups_map.values() if len(member_ids) == 1)
    return BurstDetectResponse(groups=burst_groups, n_singletons=n_singletons)


def _make_request(seed, n, untimed_frac, threshold=0.9, max_gap=5.0):
    rng = np.random.default_rng(seed)
    n_centers = max(1, n // 4)
    centers = rng.normal(size=(n_centers, 768))
    base = datetime(2026, 6, 1, 12, 0, 0)
    center_time = rng.integers(0, 3600, size=n_centers)

    photos = []
    for i in range(n):
        c = int(rng.integers(n_centers))
        v = centers[c] + rng.normal(scale=rng.choice([0.05, 0.3, 0.6]), size=768)
        v = v / np.linalg.norm(v)
        r = rng.random()
        if r < untimed_frac:
            captured = None
        elif r < untimed_frac + 0.02:
            captured = "not a timestamp"
        else:
            # integer seconds so gaps land exactly on max_gap sometimes
            captured = (base + timedelta(seconds=int(center_time[c] + rng.integers(-8, 9)))).isoformat()
        photos.append(BurstPhotoInput(
            id=1000 + i,
            embedding=v.tolist(),
            sharpness_score=int(rng.integers(0, 100)),
            captured_at=captured,
        ))
    return BurstDetectRequest(photos=photos, similarity_threshold=threshold, max_time_gap_seconds=max_gap)


@pytest.mark.parametrize("block", [3, 7, 512])
@pytest.mark.parametrize("untimed_frac", [0.0, 0.1, 0.5, 1.0])
@pytest.mark.parametrize("seed", range(4))
def test_matches_reference(monkeypatch, block, untimed_frac, seed):
    monkeypatch.setattr(bursts, "_BLOCK", block)
    req = _make_request(seed, n=120, untimed_frac=untimed_frac)
    expected = _reference_detect(req)
    assert expected.groups, "fixture should produce at least one burst"
    assert bursts.detect_bursts(req) == expected


@pytest.mark.parametrize("max_gap", [0.0, 5.0, 300.0])
def test_matches_reference_across_gaps(max_gap):
    req = _make_request(99, n=200, untimed_frac=0.1, max_gap=max_gap)
    assert bursts.detect_bursts(req) == _reference_detect(req)


def test_trivial_inputs():
    assert bursts.detect_bursts(BurstDetectRequest(photos=[])).groups == []
    one = _make_request(0, n=1, untimed_frac=0.0)
    assert bursts.detect_bursts(one) == _reference_detect(one)
